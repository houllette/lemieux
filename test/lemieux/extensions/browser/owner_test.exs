defmodule Lemieux.Extensions.Browser.OwnerTest do
  use ExUnit.Case, async: true

  alias Lemieux.Evidence.ArtifactReference
  alias Lemieux.Extensions.Browser
  alias Lemieux.Harness
  alias Lemieux.Tools
  alias LemieuxTest.BrowserDriver
  alias LemieuxTest.GitFixture

  @moduletag :tmp_dir
  @url "http://127.0.0.1:4298/"
  @open %{"url" => @url}

  setup_all do
    GitFixture.seed(%{"index.html" => "Hello"})
  end

  setup context do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    cwd = GitFixture.checkout(context, "app")

    options = [
      origins: ["http://127.0.0.1:4298"],
      artifacts_dir: context.tmp_dir,
      driver: {BrowserDriver, self()},
      input: true,
      timeout_ms: 5000
    ]

    ctx = %{
      environment: Lemieux.Environment.local(),
      cwd: cwd,
      supervisor: __MODULE__,
      session: self(),
      call_id: "call",
      tool_output_bytes: 64_000
    }

    %{context: ctx, options: options, tools: tools(options)}
  end

  defp tools(opts) do
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Browser, opts}])
    harness.tools
  end

  defp run(c, name, args \\ %{}, hooks \\ []) do
    Tools.run(c.tools, hooks, %{id: "call", name: "browser_" <> name, arguments: args}, c.context)
  end

  test "installation spends the cold open allowance within the caller's deadline", c do
    parent = self()
    path = Path.join(c.tmp_dir, "missing-blood")

    provision = fn ->
      send(parent, {:install, self()})

      receive do
        :abort -> {:error, :stopped}
      after
        60_000 -> {:error, :unexpected}
      end
    end

    assert {:ok, config} = Browser.init(executable: path, provision: provision)
    registry = Lemieux.Supervisor.background_registry(__MODULE__)
    key = {Browser.Owner, parent, config.id}

    for {deadline, range} <- [{nil, 15_001..45_000}, {12_000, 1..12_000}] do
      context = Map.put(c.context, :deadline_ms, deadline)
      args = %{"url" => "https://example.org/"}
      task = Task.async(fn -> Browser.Owner.call(config, "browser_open", args, context) end)
      assert_receive {:install, worker}
      [{owner, _}] = Registry.lookup(registry, key)
      %{pending: %{timer: timer}} = :sys.get_state(owner)
      assert Process.read_timer(timer) in range
      send(worker, :abort)
      assert {:error, message} = Task.await(task)
      assert message =~ "browser install failed"
    end
  end

  test "public opens reuse a browser across sites, replacing controls and sharing the step limit",
       c do
    opts = c.options |> Keyword.delete(:origins) |> Keyword.put(:max_steps, 4)
    c = %{c | tools: tools(opts)}
    first = run(c, "open", %{"url" => "https://example.org/"})
    assert_receive {:started, worker, profile}
    [stale] = first.structured_content["actions"]
    second = run(c, "open", %{"url" => "https://another.test/help"})
    assert second.structured_content["url"] == "https://another.test/help"
    refute_received {:started, _, _}
    assert run(c, "act", stale).error?
    assert run(c, "open", @open).error?
    assert run(c, "snapshot").structured_content["url"] == "https://another.test/help"
    assert run(c, "open", %{"url" => "https://example.org/"}).output =~ "budget"
    refute File.exists?(profile)
    refute Process.alive?(worker)
  end

  test "validates rewritten arguments after policy and keeps live handles scoped to one session",
       c do
    assert run(c, "open", %{"url" => "http://localhost:4444"}).error?
    assert run(c, "open", Map.put(@open, "profile", "/private")).error?
    refute_received {:started, _, _}
    assert run(c, "snapshot").error?
    refute run(c, "open", @open).error?
    assert_receive {:started, worker, profile}
    assert File.dir?(profile)
    assert run(c, "open", @open).error?
    other = start_supervised!({Agent, fn -> :session end})
    assert run(put_in(c.context.session, other), "snapshot").error?
    assert run(c, "verify").error?
    assert run(c, "wait", %{"text" => ""}).error?
    assert run(c, "act", %{"ref" => "x", "operation" => "fill", "label" => "Save"}).error?

    assert run(c, "act", %{
             "ref" => "x",
             "operation" => "click",
             "label" => "Save",
             "text" => "secret"
           }).error?

    refute run(c, "close").error?
    assert_receive {:closed, ^worker}
    refute Process.alive?(worker)
    refute File.exists?(profile)
    refute run(c, "close").error?
  end

  test "a fresh assertion, screenshot and trace prove state, not the input receipt", c do
    first = run(c, "open", @open)
    refute first.error?
    assert first.output =~ "untrusted"
    assert [%{"ref" => old}] = first.structured_content["actions"]
    refute first.output =~ "guard"
    refute first.output =~ "opaque"
    second = run(c, "snapshot")
    assert [%{"ref" => ref}] = second.structured_content["actions"]
    refute old == ref
    assert run(c, "act", %{"ref" => old, "operation" => "click", "label" => "Save"}).error?

    assert run(c, "act", %{
             "ref" => ref,
             "operation" => "fill",
             "label" => "Save",
             "text" => "private"
           }).error?

    assert run(c, "act", %{"ref" => ref, "operation" => "click"}).error?
    assert run(c, "act", %{"ref" => ref, "operation" => "click", "label" => "Cancel"}).error?
    refute_received {:input, _}
    refute run(c, "act", %{"ref" => ref, "operation" => "click", "label" => "Save"}).error?
    assert_receive {:input, %{"ref" => ^ref}}
    assert run(c, "act", %{"ref" => ref, "operation" => "click", "label" => "Save"}).error?
    refute run(c, "wait", %{"text" => "Saved", "url" => @url, "control" => "Save"}).error?
    result = run(c, "verify", %{"text" => "Saved", "url" => @url})
    refute result.error?

    assert %{
             "status" => "passed",
             "assertions" => [_, _],
             "failures" => [],
             "revision" => %{"head" => head, "dirty" => false},
             "build" => "Fixture/1",
             "viewport" => [1280, 900]
           } = result.structured_content

    assert head == String.trim(GitFixture.git(c.context.cwd, ~w(rev-parse HEAD)))
    refute Map.has_key?(result, :attachments)
    assert [png, trace] = result.artifacts
    assert png["kind"] == "browser_screenshot"
    assert trace["kind"] == "browser_trace"

    for ref <- result.artifacts do
      assert {:ok, reference} = ArtifactReference.from_map(ref)
      assert :ok = ArtifactReference.verify_bytes(reference, File.read!(reference.locator))
      assert Bitwise.band(File.stat!(reference.locator).mode, 0o777) == 0o600
    end

    data = JSON.decode!(File.read!(trace["locator"]))
    assert Enum.any?(data["steps"], &(&1["operation"] == "click" and &1["label"] == "Save"))
    refute inspect(data) =~ "opaque"
    File.write!(Path.join(c.context.cwd, "index.html"), "new")
    failed = run(c, "verify", %{"text" => "Deleted"})
    assert failed.error?

    assert %{"status" => "failed", "failures" => [_], "revision" => %{"dirty" => true}} =
             failed.structured_content

    assert length(failed.artifacts) == 2
    shot = run(c, "screenshot")
    refute Map.has_key?(shot, :attachments)
    assert length(shot.artifacts) == 2
    assert shot.output =~ "attachment"
    vision = put_in(c.context[:input_modalities], [:image])
    assert [%{"media_type" => "image/png"}] = run(vision, "screenshot").attachments
  end

  test "an uncertain mutation closes the worker and is never replayed", c do
    c = %{
      c
      | tools: tools(Keyword.put(c.options, :driver, {BrowserDriver, {self(), :uncertain}}))
    }

    assert [%{"ref" => ref}] = run(c, "open", @open).structured_content["actions"]
    args = %{"ref" => ref, "operation" => "click", "label" => "Save"}
    result = run(c, "act", args)
    assert result.error?
    assert result.output =~ "uncertain"
    refute result.output =~ "internal error"
    assert_receive {:input, ^args}
    assert run(c, "act", args).error?
    refute_received {:input, _}
  end

  test "stalled input is interrupted when the tool task is cancelled", c do
    c = %{c | tools: tools(Keyword.put(c.options, :driver, {BrowserDriver, {self(), :block}}))}
    [%{"ref" => ref}] = run(c, "open", @open).structured_content["actions"]
    assert_receive {:started, worker, profile}
    monitor = Process.monitor(worker)

    task =
      Task.async(fn ->
        run(c, "act", %{"ref" => ref, "operation" => "click", "label" => "Save"})
      end)

    assert_receive {:input, _}
    Task.shutdown(task, :brutal_kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert run(c, "snapshot").error?
    refute File.exists?(profile)
  end

  test "a deadline on a blocked operation reports uncertain input", c do
    c = %{c | tools: tools(Keyword.put(c.options, :driver, {BrowserDriver, {self(), :block}}))}
    [%{"ref" => ref}] = run(c, "open", @open).structured_content["actions"]
    assert_receive {:started, worker, _}

    result =
      run(put_in(c.context[:deadline_ms], 150), "act", %{
        "ref" => ref,
        "operation" => "click",
        "label" => "Save"
      })

    assert result.error?
    assert result.output =~ "uncertain"
    refute Process.alive?(worker)
  end

  test "changing workspace invalidates the browser and its references", c do
    refute run(c, "open", @open).error?
    assert_receive {:started, worker, dir}
    assert run(put_in(c.context.cwd, c.tmp_dir), "snapshot").error?
    refute Process.alive?(worker)
    refute File.exists?(dir)
    assert run(c, "snapshot").error?
  end

  test "a confirmed dispatch records its scope without copying field values into a receipt", c do
    execution = make_ref()
    c = put_in(c.context[:tool_execution_ref], execution)
    [%{"ref" => ref}] = run(c, "open", @open).structured_content["actions"]
    args = %{"ref" => ref, "operation" => "click", "label" => "Save"}
    refute run(c, "act", args).error?
    assert_receive {:tool_receipt, ^execution, "call", receipt}
    assert receipt == Map.put(args, "status", "dispatched")
    refute run(c, "close").error?
  end

  test "the lifetime includes time spent idle after a successful operation", c do
    c = %{c | tools: tools(Keyword.put(c.options, :lifetime_ms, 500))}
    refute run(c, "open", @open).error?
    assert_receive {:started, worker, dir}
    monitor = Process.monitor(worker)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert run(c, "snapshot").error?
    refute File.exists?(dir)
  end

  test "a session that exits while idle takes its browser with it", c do
    session = start_supervised!({Agent, fn -> :session end}, restart: :temporary)
    refute run(put_in(c.context.session, session), "open", @open).error?
    assert_receive {:started, worker, _}
    monitor = Process.monitor(worker)
    Agent.stop(session)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
  end

  test "reopening cannot reset the step limit, closing is always allowed", c do
    c = %{c | tools: tools(Keyword.put(c.options, :max_steps, 1))}
    refute run(c, "open", @open).error?
    refute run(c, "close").error?
    assert run(c, "open", @open).output =~ "budget"
  end

  test "built in drivers have no implicit local fallback", c do
    c = %{c | tools: tools(Keyword.delete(c.options, :driver))}

    assert run(put_in(c.context.environment, {__MODULE__, :remote}), "open", @open).output =~
             "host browser driver"
  end
end
