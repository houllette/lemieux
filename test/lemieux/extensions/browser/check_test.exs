defmodule Lemieux.Extensions.Browser.CheckTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Browser
  alias LemieuxTest.BrowserDriver

  @moduletag :tmp_dir
  @origin "http://127.0.0.1:4000"
  @click %{"action" => "click", "label" => "Save"}
  @verify %{"action" => "verify", "text" => "Saved"}
  @plan %{"schema_version" => 1, "url" => @origin <> "/", "steps" => [@click, @verify]}

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})

    config = [
      origins: [@origin],
      input: true,
      driver: {BrowserDriver, self()},
      artifacts_dir: dir
    ]

    context = %{supervisor: __MODULE__, environment: Lemieux.Environment.local(), cwd: dir}
    %{config: config, context: context}
  end

  test "verifies through the ordinary tool path without inference and returns goal references",
       c do
    owner = self()

    hook = fn call, ctx ->
      send(owner, {:tool, call.name, ctx.tool_descriptor["effects"]["class"]})
      :allow
    end

    ctx = Map.put(c.context, :hooks, before_tool_call: hook)

    assert {:ok, %{"status" => "passed", "artifacts" => [_, _], "model_requests" => 0}} =
             Browser.verify(@plan, c.config, ctx)

    for name <- ~w(browser_open browser_snapshot browser_act browser_verify browser_close) do
      assert_receive {:tool, ^name, "external"}
    end

    check = Browser.goal_check(@plan, c.config)
    assert {:pass, [png, trace]} = check.(%{context: ctx})
    assert png =~ "sha256"
    assert trace =~ "sha256"
  end

  test "plans retain evidence from each assertion including the last failed attempt", c do
    check = %{"action" => "verify", "text" => "Ready"}
    plan = %{@plan | "steps" => [check, @click, @verify]}
    assert {:ok, report} = Browser.verify(plan, c.config, c.context)
    assert [%{"observed" => "Ready"}, %{"observed" => "Saved"}] = report["assertions"]
    assert length(report["artifacts"]) == 4
    assert report["completed_steps"] == 3

    assert {:error, failed} =
             Browser.verify(%{plan | "steps" => [check, @verify]}, c.config, c.context)

    assert [%{"passed" => true}, %{"passed" => false}] = failed["assertions"]
    assert length(failed["artifacts"]) == 4
    assert failed["completed_steps"] == 1
  end

  test "long plans retain full evidence without exceeding the Goal or document limits", c do
    plan = %{@plan | "steps" => [@click | List.duplicate(@verify, 9)]}

    assert {:ok, %{"artifacts" => [%{"kind" => "browser_report"} = ref]} = report} =
             Browser.verify(plan, c.config, c.context)

    assert report["status"] == "passed"
    full = JSON.decode!(File.read!(ref["locator"]))
    assert full["plan_sha256"] == report["plan_sha256"]
    assert length(full["assertions"]) == 9
    assert length(full["artifacts"]) == 18

    assert {:pass, ["browser_report:sha256:" <> _]} =
             Browser.goal_check(plan, c.config).(%{context: c.context})
  end

  test "stale input and a lost response are distinct from an observed failure", c do
    for {mode, status} <- [{:stale, "stale"}, {:uncertain, "uncertain"}] do
      opts = Keyword.put(c.config, :driver, {BrowserDriver, {self(), mode}})

      assert {:error, %{"status" => ^status, "completed_steps" => 0} = report} =
               Browser.verify(@plan, opts, c.context)

      assert report["engine"] == "blood"
      assert report["build"] == "Fixture/1"
      assert report["environment"] == "Lemieux.Environment.Local"
      assert [%{"kind" => "browser_trace"} = trace] = report["artifacts"]
      assert List.last(JSON.decode!(File.read!(trace["locator"]))["steps"])["status"] == status
      assert_receive {:input, _}
      refute_received {:input, _}
    end
  end

  test "failed evidence storage cannot mask uncertain input or prove a pass", c do
    path = Path.join(c.context.cwd, "unwritable")
    File.write!(path, "existing file")
    opts = Keyword.put(c.config, :artifacts_dir, path)

    assert {:error, %{"status" => "failed", "assertions" => [%{"passed" => true}]}} =
             Browser.verify(@plan, opts, c.context)

    unknown = Keyword.put(opts, :driver, {BrowserDriver, {self(), :uncertain}})

    assert {:error, %{"status" => "uncertain", "failures" => [reason, storage]}} =
             Browser.verify(@plan, unknown, c.context)

    assert reason =~ "Do not replay"
    assert storage =~ "directory"
  end

  test "a driver cannot prove a check with a truncated or wrong-size screenshot", c do
    for mode <- [:truncated, :wrong_viewport] do
      opts = Keyword.put(c.config, :driver, {BrowserDriver, {self(), mode}})

      assert {:error, %{"status" => "failed", "failures" => [reason], "artifacts" => [trace]}} =
               Browser.verify(@plan, opts, c.context)

      assert reason =~ "PNG"
      assert trace["kind"] == "browser_trace"
    end
  end

  test "invalid, over-budget or unauthorized plans fail before opening the app", c do
    for plan <- [
          nil,
          Map.put(@plan, "origins", [@origin]),
          %{@plan | "schema_version" => 2},
          %{@plan | "url" => "http://127.0.0.1:9999/"},
          %{@plan | "steps" => []},
          %{@plan | "steps" => [@click]},
          %{@plan | "steps" => [%{"action" => "verify"}]},
          %{@plan | "steps" => [Map.put(@click, "script", "oops"), @verify]}
        ] do
      assert {:error, %{"status" => "invalid"}} = Browser.verify(plan, c.config, c.context)
    end

    for opt <- [[input: false], [max_steps: 3]] do
      assert {:error, _} = Browser.verify(@plan, Keyword.merge(c.config, opt), c.context)
    end

    refute_received {:started, _, _}
  end

  test "denials and rewrites of assertions cannot produce a false pass", c do
    deny = fn
      %{name: "browser_act"}, _ -> {:deny, "no input"}
      _, _ -> :allow
    end

    ctx = Map.put(c.context, :hooks, before_tool_call: deny)
    assert {:error, %{"status" => "denied"}} = Browser.verify(@plan, c.config, ctx)
    refute_received {:input, _}
    assert_receive {:closed, _}

    rewrite = fn
      %{name: "browser_verify"}, _ -> {:rewrite, %{"text" => "Ready"}}
      _, _ -> :allow
    end

    plan = %{@plan | "steps" => [@verify]}

    assert {:error, _} =
             Browser.verify(plan, c.config, Map.put(ctx, :hooks, before_tool_call: rewrite))

    assert {:fail, _} = Browser.goal_check(plan, c.config).(%{context: ctx})
  end

  test "an incomplete list of controls is insufficient to pick a unique target", c do
    opts = Keyword.put(c.config, :driver, {BrowserDriver, {self(), :partial}})

    assert {:error, %{"failures" => [message]}} = Browser.verify(@plan, opts, c.context)
    assert message =~ "truncated"
    refute_received {:input, _}
  end

  test "missing or ambiguous labels never guess, failures retain screenshots and traces", c do
    plan = %{@plan | "steps" => [%{@click | "label" => "Remove"}, @verify]}

    assert {:error, %{"failures" => [message], "artifacts" => [_, _]}} =
             Browser.verify(plan, c.config, c.context)

    assert message =~ "unique"
    refute_received {:input, _}
    failed = %{@plan | "steps" => [@verify]}

    assert {:error, %{"status" => "failed", "assertions" => [%{"passed" => false}]}} =
             Browser.verify(failed, c.config, c.context)
  end
end
