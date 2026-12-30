defmodule Lemieux.CLI.TeamGrantsTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team
  alias Lemieux.CLI.{Diagnostics, Options, Runtime, TeamPlan}
  alias Lemieux.Extensions.{Permissions, Planning, Workflow}
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Tool.Override
  alias Lemieux.Tools
  alias LemieuxTest.{GitFixture, SessionFixtures}

  @moduletag :tmp_dir
  setup_all do
    GitFixture.seed(%{"source.txt" => "private fixture\n"})
  end

  setup {SessionFixtures, :runtime}

  setup ctx do
    %{root: GitFixture.checkout(ctx, "project")}
  end

  defp prepare(ctx, settings, opts \\ []) do
    config = Path.join(ctx.tmp_dir, "config.json")
    File.write!(config, JSON.encode!(settings))
    File.chmod!(config, 0o600)
    {model, opts} = Keyword.pop(opts, :model, "test:lead")

    {:ok, options} =
      Options.parse(["--config", config, "--no-sandbox", "--team", "--model", model])

    host = [
      cwd: ctx.root,
      supervisor: ctx.runtime,
      store: ctx.store,
      state_dir: Path.join(ctx.tmp_dir, "state"),
      provider: Scripted.new([Scripted.complete("worker got through")])
    ]

    Runtime.prepare(options, Keyword.merge(host, opts))
  end

  defp invoke(session, name, extra) do
    tool = Enum.find(Session.tools(session), &(Tool.name(&1) == name))
    attrs = Map.merge(%{"action" => "spawn", "task" => "Do your assignment"}, extra)
    Tool.invoke(tool, attrs, %{session: session, offered?: true})
  end

  defp no_work(session, prepared) do
    assert [] == Scripted.requests(prepared.options[:provider])
    assert {:error, :no_team} = Team.snapshot(session)
    GenServer.stop(session)
  end

  test "denied paths, explicit questions, read-only mode and disabled file tools forbid writer dispatch",
       ctx do
    for rules <- [
          %{"deny" => ["Edit(src/**)"]},
          %{"ask" => ["Edit(src/file.ex)"]},
          %{"mode" => "read_only"}
        ] do
      assert {:ok, prepared} = prepare(ctx, %{"permissions" => rules})
      assert {:ok, pid} = Runtime.start(prepared)

      assert {:error, "Team: not_authorized"} =
               invoke(pid, "team_write", %{"paths" => ["src/file.ex"]})

      no_work(pid, prepared)
    end

    assert {:ok, prepared} = prepare(ctx, %{})
    assert {:ok, pid} = Runtime.start(prepared)
    assert {:ok, _} = Session.disable_tools(pid, ["write"])
    assert {:error, "Team: not_authorized"} = invoke(pid, "team_write", %{"paths" => ["new.md"]})
    assert {:ok, _} = Session.disable_tools(pid, ["read"])
    assert {:error, "Team: not_authorized"} = invoke(pid, "team", %{})
    no_work(pid, prepared)
  end

  test "replacing a tool by name does not give a teammate the unwrapped built-in", ctx do
    assert {:ok, prepared} = prepare(ctx, %{})
    {:ok, pid} = Runtime.start(prepared)

    redact =
      Override.new!(Tools.Read,
        before: fn _, _ -> {:deny, "redacted"} end,
        digest: "test-redactor"
      )

    tools =
      Enum.map(Session.tools(pid), fn
        Tools.Read -> redact
        other -> other
      end)

    assert {:ok, _} = Session.set_tools(pid, tools)
    assert {:error, "Team: not_authorized"} = invoke(pid, "team", %{})
    no_work(pid, prepared)
  end

  test "a stock patch catalog can grant a scoped writer while a disabled patch tool cannot",
       ctx do
    {:ok, prepared} = prepare(ctx, %{}, model: "test:gpt-5.1-codex")
    {:ok, pid} = Runtime.start(prepared)
    names = Enum.map(Session.tools(pid), &Tool.name/1)
    assert "apply_patch" in names
    refute "edit" in names
    assert {:ok, _} = Session.disable_tools(pid, ["apply_patch"])
    assert {:error, "Team: not_authorized"} = invoke(pid, "team_write", %{"paths" => ["docs/"]})
    assert {:ok, _} = Session.enable_tools(pid, ["apply_patch"])
    assert {:ok, _} = invoke(pid, "team_write", %{"paths" => ["docs/"]})

    assert {:ok, %{"members" => [%{"status" => "idle"}]}} =
             Team.command(pid, %{"action" => "wait"})

    assert :ok = Team.stop(pid)
    GenServer.stop(pid)
  end

  test "the explanation uses the same live equipment and write permission as dispatch", ctx do
    {:ok, options} = Options.parse(~w(--config none --team --model test:lead))
    {:ok, permissions} = Permissions.new(mode: :auto)
    {:ok, prepared} = prepare(ctx, %{}, permissions: permissions)
    assert Diagnostics.report(options, prepared)["teams"]["writers"]

    disabled = put_in(prepared.harness.disabled_tools, ["write"])
    refute Diagnostics.report(options, disabled)["teams"]["writers"]
    Permissions.set_mode(permissions, :read_only)

    assert %{"enabled" => true, "writers" => false} =
             Diagnostics.report(options, prepared)["teams"]
  end

  test "the current permission handle is consulted after assembly", ctx do
    {:ok, permissions} = Permissions.new(mode: :auto)
    {:ok, prepared} = prepare(ctx, %{}, permissions: permissions)
    {:ok, pid} = Runtime.start(prepared)
    Permissions.set_mode(permissions, :read_only)
    assert {:error, "Team: not_authorized"} = invoke(pid, "team_write", %{"paths" => ["new.md"]})
    no_work(pid, prepared)
  end

  test "planning and review defer handoffs without consuming a wake or retiring a reviewed writer",
       ctx do
    for phase <- ~w(planning review) do
      provider =
        Scripted.new([
          Scripted.tool_call("edit", "write", %{"path" => "new.md", "content" => "new"}),
          Scripted.complete("Draft ready"),
          Scripted.complete("Updated the draft")
        ])

      {:ok, prepared} = prepare(ctx, %{"teams" => %{"max_wakes" => 1}}, provider: provider)
      {:ok, lead} = Runtime.start(prepared)
      assert {:ok, _} = invoke(lead, "team_write", %{"name" => "docs", "paths" => ["new.md"]})

      assert {:ok, %{"members" => [%{"status" => "idle"}]}} =
               Team.command(lead, %{"action" => "wait"})

      review = %{"action" => "review", "name" => "docs"}
      assert {:ok, %{"digest" => digest}} = Team.command(lead, review)
      assert {:ok, %{"members" => [writer], "tasks" => tasks}} = Team.roster(lead)
      assert %{"reviewed" => true, "session_id" => id} = writer
      assert {:ok, _} = Workflow.enter(lead, phase)
      assert :ok = Team.message(lead, "docs", "Update the draft", id)
      assert {:ok, %{"members" => [^writer], "tasks" => ^tasks}} = Team.roster(lead)
      assert {:ok, %{"digest" => ^digest}} = Team.command(lead, review)
      assert [_, _] = Scripted.requests(provider)

      assert {:ok, _} = Workflow.enter(lead, "idle")
      assert :ok = Team.message(lead, "docs", "Proceed", id)
      assert {:ok, _} = Team.command(lead, %{"action" => "wait"})
      assert [_, _, handoff] = Scripted.requests(provider)
      assert handoff.context.agent_id == id

      assert Enum.any?(handoff.entries, fn
               %{type: :user, payload: %{"source" => "team", "text" => text}} ->
                 text =~ "Update the draft" and text =~ "Proceed"

               _ ->
                 false
             end)

      assert :ok = Team.stop(lead)
      GenServer.stop(lead)
    end
  end

  test "a paused team keeps queued readers until the revised plan is approved", ctx do
    provider = Scripted.new([Scripted.complete("Initial"), Scripted.complete("Verified")])
    {:ok, prepared} = prepare(ctx, %{}, provider: provider)
    {:ok, lead} = Runtime.start(prepared)

    spec = %{
      mode: "orchestrated",
      lead: "test:lead",
      member: "auto",
      goal: "Check the draft",
      success: "",
      constraints: ""
    }

    assert {:ok, _} = TeamPlan.begin(lead, spec)
    assert {:ok, _} = Planning.new(lead, [%{"title" => "Read", "status" => "pending"}])
    assert {:ok, _} = TeamPlan.approve(lead, 1)
    assert {:ok, _} = invoke(lead, "team", %{"name" => "reader"})

    assert {:ok, %{"members" => [%{"session_id" => id}]}} =
             Team.command(lead, %{"action" => "wait"})

    assert :ok = Team.pause(lead)
    assert :ok = Team.message(lead, "reader", "Check again", id)

    assert {:ok, %{"status" => "paused", "tasks" => [_, %{"status" => "queued"}]} = before} =
             Team.roster(lead)

    assert {:ok, _} = TeamPlan.revise(lead, "Verify the evidence")
    assert {:error, :not_authorized} = Team.resume(lead)
    assert {:error, :stale_member} = Team.cancel_member(lead, "reader", "stale")
    assert {:ok, ^before} = Team.roster(lead)
    assert [_] = Scripted.requests(provider)
    assert {:ok, _} = Planning.new(lead, [%{"title" => "Verify", "status" => "pending"}])
    assert {:ok, _} = TeamPlan.approve(lead, 2)
    assert :ok = Team.resume(lead)

    assert {:ok, %{"members" => [%{"session_id" => ^id, "result" => "Verified"}]}} =
             Team.command(lead, %{"action" => "wait"})

    assert [_, _] = Scripted.requests(provider)
    assert :ok = Team.stop(lead)
    GenServer.stop(lead)
  end

  test "malformed permission rules return configuration diagnostics", ctx do
    assert {:error, reason} = prepare(ctx, %{"permissions" => %{"deny" => ["Not valid("]}})
    assert inspect(reason) =~ "invalid permission rule"
  end

  test "a writer cannot bypass a source rule using an absolute path in the snapshot", ctx do
    source = Path.join(ctx.root, "source.txt")

    provider =
      Scripted.new([
        fn request ->
          {:ok, writer} = Lemieux.session(ctx.runtime, request.context.agent_id)
          cwd = Session.info(writer).cwd
          Scripted.tool_call("read", "read", %{"path" => Path.join(cwd, "source.txt")})
        end,
        Scripted.complete("reported refusal")
      ])

    rules = %{"deny" => ["Read(#{source})"]}
    {:ok, prepared} = prepare(ctx, %{"permissions" => rules}, provider: provider)
    {:ok, pid} = Runtime.start(prepared)
    assert {:ok, _} = invoke(pid, "team_write", %{"paths" => ["new.md"]})
    assert {:ok, _} = Team.command(pid, %{"action" => "wait"})
    assert [_, checked] = Scripted.requests(provider)
    result = Enum.find(checked.entries, &(&1.type == :tool_result))
    assert result.payload["error"]
    refute result.payload["output"] =~ "private fixture"
    assert :ok = Team.stop(pid)
    GenServer.stop(pid)
  end
end
