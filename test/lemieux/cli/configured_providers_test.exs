defmodule Lemieux.CLI.ConfiguredProvidersTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import Lemieux.TUI.TestSupport, only: [command: 2, typed: 1]

  alias Lemieux.CLI
  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.TUI.Choices
  alias LemieuxTest.HTTPFixture

  @moduletag :tmp_dir
  @upstream_model "moonshotai/Kimi-K3.1-Pro"
  @start_model "anthropic:claude-sonnet-5"
  @answer "data: " <>
            JSON.encode!(%{
              choices: [%{index: 0, delta: %{content: "fixture answer"}, finish_reason: "stop"}]
            }) <> "\n\ndata: [DONE]\n\n"

  setup %{tmp_dir: dir} do
    supervisor = :"configured_providers_test_#{System.unique_integer([:positive])}"
    start_supervised!({Lemieux.Supervisor, name: supervisor})
    %{host: [cwd: dir, store: JSONL.new(dir), supervisor: supervisor, tools: []]}
  end

  for name <- ["vllm", "baseten"] do
    test "/provider switches to the configured #{name} model and opens its /model picker",
         %{tmp_dir: dir, host: host} do
      name = unquote(name)
      model = "#{name}:#{@upstream_model}"
      path = config(dir, name, endpoint())
      assert {:ok, options} = Options.parse(["--config", path, "--model", @start_model])

      provider = Runtime.tui_provider(options)
      assert {:ok, session} = Runtime.start_session(options, [provider: provider] ++ host)

      state =
        Lemieux.TUI.new(
          session: session,
          id: Session.id(session),
          test_mode: {80, 24},
          model: @start_model,
          preferred_models: Config.preferred_models(options.config)
        )
        |> Choices.refresh_choices()

      assert name in state.catalog.providers

      state = command(state, "/provider #{name}")
      assert %{model: ^model} = Session.snapshot(session)
      assert typed(state) == "/model "
      assert model in state.catalog.models

      assert {:ok, %{text: "fixture answer", error: nil}} = Session.await(session, "Reply OK")
      assert_request()
      GenServer.stop(session)
    end
  end

  test "lmx run sends a baseten model to its configured endpoint", %{tmp_dir: dir, host: host} do
    path = config(dir, "baseten", endpoint())

    {status, stdout} =
      with_io(fn ->
        {status, _stderr} =
          with_io(:stderr, fn ->
            CLI.run(
              ["run", "--config", path, "--model", "baseten:#{@upstream_model}", "Reply OK"],
              host
            )
          end)

        status
      end)

    assert status == :ok
    assert stdout =~ "fixture answer"
    assert_request()
  end

  test "selecting a catalog-only model explains how to configure a compatible transport", %{
    tmp_dir: dir,
    host: host
  } do
    path = config(dir, "poe", nil, "anthropic/claude-haiku-4.5")
    assert {:ok, options} = Options.parse(["--config", path, "--model", @start_model])
    assert {:ok, session} = Runtime.start_session(options, host)

    assert {:error, reason} = Session.set_model(session, "poe:anthropic/claude-haiku-4.5")
    message = Lemieux.Conversation.describe(reason)
    assert message =~ "has no streaming chat transport"
    assert message =~ "providers.vllm.base_url"
    GenServer.stop(session)
  end

  test "lmx run explains a catalog-only transport before issuing a request", %{
    tmp_dir: dir,
    host: host
  } do
    model_id = "anthropic/claude-haiku-4.5"
    path = config(dir, "poe", endpoint(), model_id)

    {{status, stderr}, _stdout} =
      with_io(fn ->
        with_io(:stderr, fn ->
          CLI.run(["run", "--config", path, "--model", "poe:#{model_id}", "Reply OK"], host)
        end)
      end)

    assert status == {:error, 2}
    assert stderr =~ "has no streaming chat transport"
    assert stderr =~ "providers.vllm.base_url"
    refute_received {:request, _, _, _}
  end

  defp config(dir, name, url, model_id \\ @upstream_model) do
    path = Path.join(dir, "config.json")
    provider = %{"api_key" => "fixture-key", "model" => "#{name}:#{model_id}"}

    provider =
      if url,
        do:
          Map.merge(provider, %{"base_url" => url <> "/v1", "discover_context_window" => false}),
        else: provider

    File.write!(
      path,
      JSON.encode!(%{
        "version" => 1,
        "model" => @start_model,
        "providers" => %{
          "anthropic" => %{"api_key" => "other-fixture-key"},
          name => provider
        }
      })
    )

    File.chmod!(path, 0o600)
    path
  end

  defp endpoint do
    parent = self()

    {url, listener, server} =
      HTTPFixture.server(fn path, headers, body, _socket ->
        send(parent, {:request, path, headers["authorization"], body})
        %{status: 200, headers: [{"content-type", "text/event-stream"}], body: @answer}
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listener)
    end)

    url
  end

  defp assert_request do
    assert_receive {:request, "/v1/chat/completions", "Bearer fixture-key", body}
    assert %{"model" => @upstream_model, "stream" => true} = JSON.decode!(body)
  end
end
