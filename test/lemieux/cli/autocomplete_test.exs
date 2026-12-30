defmodule Lemieux.CLI.AutocompleteTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport
  import LemieuxTest.Paths, only: [write_config: 2]

  alias Lemieux.CLI
  alias Lemieux.CLI.ProviderMux
  alias Lemieux.Harness
  alias Lemieux.Providers.ReqLLM, as: Adapter
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.TUI
  alias LemieuxTest.HTTPFixture
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @local %{"enabled" => true, "model" => "ollama:small"}

  setup ctx do
    SessionFixtures.runtime(ctx)
  end

  defp app(ctx, setting) do
    settings = if is_nil(setting), do: %{}, else: %{"autocomplete" => setting}
    path = write_config(ctx.tmp_dir, settings)
    assert {:ok, options} = CLI.Options.parse(["--config", path])
    CLI.TUI.app_options(options, [], harness: Harness.new())
  end

  defp mount(ctx, setting, provider, opts \\ []) do
    session = SessionFixtures.start_with_provider(ctx, provider, [tools: []] ++ opts)
    opts = Keyword.merge(app(ctx, setting), test_mode: {100, 24}, start: fn -> {:ok, session} end)
    assert {:ok, state} = TUI.mount(opts)
    state
  end

  defp finish(%{id: id} = state) do
    assert_receive {:lemieux, ^id, event}
    state = info(state, event)
    if event == {:finished, :stop}, do: state, else: finish(state)
  end

  defp exchange(state, prompt) do
    assert :ok = Session.prompt(state.session, prompt)
    finish(state)
  end

  defp request(state) do
    assert_receive {:suggest_prompt, _} = event
    assert {:noreply, state} = TUI.handle_info(event, state)
    state
  end

  defp result(state) do
    assert_receive {:prompt_suggestion, _, _} = event
    assert {:noreply, state} = TUI.handle_info(event, state)
    state
  end

  test "disabled by default, disabled explicitly and validated before opening", ctx do
    for setting <- [nil, false, %{"enabled" => false, "model" => "ollama:small"}] do
      provider = Scripted.new([Scripted.complete("Done")])
      state = ctx |> mount(setting, provider) |> exchange("Check the module")
      assert is_nil(state.status.suggest_prompt)
      assert length(Scripted.requests(provider)) == 1
    end

    refute_receive {:suggest_prompt, _}, 50

    for bad <- [%{"enabled" => "true"}, %{"model" => "unqualified"}, %{"modle" => "a:b"}, 1] do
      assert {:error, reason} =
               CLI.Config.load(write_config(ctx.tmp_dir, %{"autocomplete" => bad}))

      assert reason =~ "autocomplete"
    end
  end

  test "one tool-free hint follows a switch, is accounted, and needs Tab then Enter", ctx do
    provider =
      Scripted.new([
        Scripted.thinking("private reasoning", "The router drops fragments."),
        Scripted.complete("Add a regression test for URL fragments."),
        Scripted.complete("The test passes."),
        Scripted.complete("Check the query parameters too.")
      ])

    state = ctx |> mount(true, provider) |> exchange("Review the router") |> request() |> result()
    assert screen(state) =~ "Add a regression test for URL fragments. · tab"
    assert typed(state) == ""
    assert typed(press(state, "tab")) == "Add a regression test for URL fragments."
    assert [_, suggestion] = Scripted.requests(provider)
    assert suggestion.tools == []
    assert suggestion.model == "test:model"
    assert [entry] = suggestion.entries
    assert entry.payload["text"] =~ "Review the router"
    assert entry.payload["text"] =~ "The router drops fragments."
    refute entry.payload["text"] =~ "private reasoning"
    assert Session.budget(state.session).requests == 2

    assert {:ok, "test:new"} = Session.set_model(state.session, "test:new")
    state = state |> press("esc") |> exchange("Add a test") |> request() |> result()
    assert TUI.Screen.followup(state) == "Check the query parameters too."
    assert [_, _, %{model: "test:new"}, %{model: "test:new"}] = Scripted.requests(provider)
    entries = Session.snapshot(state.session).entries
    assert Enum.count(entries, &(&1.type == :user)) == 2
    assert Enum.count(entries, &(&1.type == :assistant)) == 2
    assert Enum.count(entries, &(&1.payload["kind"] == "autocomplete")) == 2
  end

  test "an explicit override stays on the selected route, even on failure", ctx do
    cloud = Scripted.new([Scripted.complete("One"), Scripted.complete("Two")])
    local = Scripted.new([Scripted.complete("Inspect the query plan."), Scripted.error(:offline)])
    provider = ProviderMux.new([{"ollama", local}], cloud)

    state =
      ctx |> mount(@local, provider) |> exchange("Inspect the database") |> request() |> result()

    assert TUI.Screen.followup(state) == "Inspect the query plan."
    assert state.conversation.model == "test:model"
    state = state |> exchange("Look again") |> request() |> result()
    refute TUI.Screen.followup(state)
    assert typed(type(state, "manual")) == "manual"
    assert [%{model: "test:model"}, %{model: "test:model"}] = Scripted.requests(cloud)
    assert [%{model: "ollama:small"}, %{model: "ollama:small"}] = Scripted.requests(local)
  end

  test "editing invalidates a scheduled or in-flight hint even after erasing the draft", ctx do
    provider =
      Scripted.new([
        Scripted.complete("One"),
        Scripted.complete("Two"),
        Scripted.complete("Obsolete suggestion")
      ])

    state = ctx |> mount(true, provider) |> exchange("First")
    state = state |> type("x") |> press("backspace") |> request()
    assert typed(state) == ""
    assert length(Scripted.requests(provider)) == 1

    state =
      state |> exchange("Second") |> request() |> type("x") |> press("backspace") |> result()

    assert typed(state) == ""
    refute TUI.Screen.followup(state)
    assert length(Scripted.requests(provider)) == 3
  end

  test "a local override reaches the configured daemon with just the authored excerpt", ctx do
    owner = self()

    url =
      HTTPFixture.url(fn path, _headers, body, _socket ->
        send(owner, {:local, path, JSON.decode!(body)})

        chunk = %{
          choices: [%{index: 0, delta: %{content: "Check the trace."}, finish_reason: "stop"}]
        }

        %{
          status: 200,
          headers: [{"content-type", "text/event-stream"}],
          body: "data: #{JSON.encode!(chunk)}\n\ndata: [DONE]\n\n"
        }
      end)

    cloud = Scripted.new([Scripted.complete("The trace is incomplete.")])

    adapter =
      Adapter.new(
        base_urls: %{"ollama" => url},
        api_key: "",
        max_retries: 0,
        ollama_window: false
      )

    state = mount(ctx, @local, ProviderMux.new([{"test", cloud}], adapter))
    assert :ok = Session.prompt(state.session, "ATTACHMENT\nReview", authored_ranges: [[11, 6]])
    state = state |> finish() |> request() |> result()
    assert_receive {:local, "/chat/completions", %{"model" => "small"} = body}
    assert body["max_tokens"] == 256
    assert body["tools"] in [nil, []]
    assert List.last(body["messages"])["content"] =~ "Review"
    refute inspect(body) =~ "ATTACHMENT"
    assert TUI.Screen.followup(state) == "Check the trace."
    assert [%{model: "test:model"}] = Scripted.requests(cloud)
  end

  test "a global gateway cannot silently receive a local override", ctx do
    path =
      write_config(ctx.tmp_dir, %{"autocomplete" => @local, "base_url" => "https://example.test"})

    assert {:ok, options} = CLI.Options.parse(["--config", path])
    provider = Scripted.new([Scripted.complete("One")])
    state = ctx |> mount(false, provider) |> exchange("Review")
    callback = CLI.Autocomplete.callback(options)
    answer = Enum.find(Session.snapshot(state.session).entries, &(&1.type == :assistant))
    refute callback.(state.session, state.conversation.model, answer.id)
    assert length(Scripted.requests(provider)) == 1
  end

  defp notify_result(%{session: session, id: id} = state) do
    event = %{"id" => "check", "text" => "Build failed"}
    assert :ok = Session.deliver_notification(session, event, follow_up: false)

    assert_receive {:lemieux, ^id,
                    {:entry, %{payload: %{"namespace" => "lemieux.notification"}}} = notice}

    info(state, notice)
  end

  test "a late result invalidates a scheduled suggestion before the request can start", ctx do
    provider = Scripted.new([Scripted.complete("All clear"), Scripted.complete("Move on.")])
    state = ctx |> mount(true, provider) |> exchange("Review")
    %{answer: answer, model: model} = state.session_view.suggestion
    state = state |> notify_result() |> request()
    assert is_nil(state.session_view.suggestion)
    # The task could already have been scheduled when the receipt arrived.
    refute state.status.suggest_prompt.(state.session, model, answer)
    assert length(Scripted.requests(provider)) == 1
  end

  test "a notification-only failure removes an already visible suggestion", ctx do
    provider = Scripted.new([Scripted.complete("All clear"), Scripted.complete("Move on.")])
    state = ctx |> mount(true, provider) |> exchange("Review") |> request() |> result()
    assert TUI.Screen.followup(state) == "Move on."
    state = notify_result(state)
    refute TUI.Screen.followup(state)
    assert typed(state) == ""
    assert length(Scripted.requests(provider)) == 2
  end

  test "Esc dismisses a scheduled hint without spending a request", ctx do
    provider = Scripted.new([Scripted.complete("All clear")])
    state = ctx |> mount(true, provider) |> exchange("Review") |> press("esc") |> request()
    assert is_nil(state.session_view.suggestion)
    assert length(Scripted.requests(provider)) == 1
  end

  test "a long grapheme cannot defeat the excerpt or response bounds", ctx do
    huge = "a" <> String.duplicate("\u0300", 3_000)

    provider =
      Scripted.new([Scripted.complete("Answer " <> huge), Scripted.complete("Next " <> huge)])

    state = ctx |> mount(true, provider) |> exchange("Review " <> huge) |> request() |> result()
    assert [_, %{entries: [%{payload: %{"text" => json}}]}] = Scripted.requests(provider)
    assert %{"user" => user, "answers" => [answer]} = JSON.decode!(json)
    assert byte_size(user) <= 4_800
    assert byte_size(answer) <= 4_800
    refute TUI.Screen.followup(state)
  end

  test "a blocked override, a spent budget and a command-like response offer nothing", ctx do
    for {setting, extra, opts, count} <- [
          {@local, [], [], 1},
          {true, [], [max_requests: 1], 1},
          {true, [Scripted.complete("!do not run")], [], 2},
          {true, [Scripted.complete("/quit")], [], 2}
        ] do
      cloud = Scripted.new([Scripted.complete("Done") | extra])
      mux = ProviderMux.new([], cloud, blocked_providers: ["ollama"])
      state = ctx |> mount(setting, mux, opts) |> exchange("Review") |> request() |> result()
      assert length(Scripted.requests(cloud)) == count
      assert typed(state) == ""
      refute TUI.Screen.followup(state)
    end
  end

  test "an in-flight suggestion yields to ordinary input and cannot replace a newer hint", ctx do
    owner = self()

    provider =
      Scripted.new([
        Scripted.complete("First"),
        fn _ ->
          send(owner, {:held, self()})
          Scripted.delayed(60_000, Scripted.complete("obsolete"))
        end,
        Scripted.complete("Second"),
        Scripted.complete("Verify the second change.")
      ])

    state = ctx |> mount(true, provider) |> exchange("First prompt") |> request()
    assert_receive {:held, worker}
    monitor = Process.monitor(worker)
    state = type(state, "my draft")
    assert typed(state) == "my draft"
    state = press(state, "enter")
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    assert_receive {:prompt_suggestion, token, _}
    state = state |> finish() |> request() |> result()
    assert {:noreply, state} = TUI.handle_info({:prompt_suggestion, token, "obsolete"}, state)
    assert TUI.Screen.followup(state) == "Verify the second change."
    assert [_, _, request, _] = Scripted.requests(provider)
    assert List.last(request.entries).payload["text"] == "my draft"
  end
end
