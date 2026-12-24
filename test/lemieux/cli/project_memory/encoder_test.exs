defmodule Lemieux.CLI.ProjectMemory.EncoderTest do
  use ExUnit.Case, async: true

  alias Lemieux.CLI.{AgentMemory, Config, Options, ProjectMemory, Runtime}
  alias Lemieux.CLI.ProjectMemory.Encoder
  alias Lemieux.Contract
  alias LemieuxTest.HTTPFixture
  alias LemieuxTest.ProjectSearchFixtures

  @moduletag :tmp_dir
  @settings %{"provider" => "ollama", "model" => "nomic-embed-text:v1.5"}

  defp config(tmp, settings) do
    path = Path.join(tmp, "personal.json")
    File.write!(path, JSON.encode!(settings))
    Config.load(path)
  end

  test "accepts only complete local choices and an explicit off", %{tmp_dir: tmp} do
    for value <-
          [
            nil,
            false,
            "on",
            %{},
            %{"model" => "untrusted"},
            %{"mode" => "auto"},
            %{"mode" => "off", "provider" => "ollama"},
            %{@settings | "provider" => "openai"},
            Map.put(@settings, "mode", "true"),
            Map.put(@settings, "probe_timeout_ms", 5_000),
            Map.put(@settings, "url", "http://elsewhere"),
            Map.put(@settings, "api_key", "private")
          ] ++
            for(
              tag <- ["", nil, 42, "a/b", "demo:cloud", "https://server", "x\n"],
              do: %{@settings | "model" => tag}
            ) do
      assert {:error, message} = config(tmp, %{"memory_search" => value})
      assert message =~ "memory_search"
      refute message =~ "private"
    end

    for value <- [
          %{"mode" => "off"},
          @settings | Enum.map(~w(auto search off), &Map.put(@settings, "mode", &1))
        ] do
      assert {:ok, cfg} = config(tmp, %{"memory_search" => value})
      assert Config.get(cfg, "memory_search") == value
    end
  end

  test "only a host supplying the encoder can set a separate probe budget", context do
    c = ProjectSearchFixtures.setup_index(context)
    flags = [memory_timeout_ms: 10_000]
    assert %{timeout_ms: 2_000, probe_timeout_ms: 100} = c.encoder

    assert %{timeout_ms: 10_000, probe_timeout_ms: 100} =
             Encoder.resolve(c.config, flags, c.policy, memory_probe_timeout_ms: 5_000)

    for {ms, expected} <- [{5_000, 5_000}, {0, 100}, {:infinity, 100}, {5_001, 100}] do
      opts = Keyword.put(c.opts, :memory_probe_timeout_ms, ms)
      assert %{probe_timeout_ms: ^expected} = Encoder.resolve(c.config, flags, c.policy, opts)
    end
  end

  test "the one-shot flag and the opt-out are unambiguous even for named agents" do
    assert {:error, _} = Options.parse(~w(--config none --memory-search), command: :tui)

    assert {:error, _} =
             Options.parse(~w(--config none --no-memory-search --memory-embedder demo),
               command: :tui
             )

    assert {:ok, options} = Options.parse(~w(--config none --no-memory-search), command: :tui)
    assert options.given[:memory_search] == false
    assert Runtime.resume_options(options, "old").given[:memory_search] == false
    assert {:ok, %{"mode" => "off"}} = AgentMemory.definition(options)
  end

  test "the setting needs the enrolled interactive default and can be withdrawn in place", %{
    tmp_dir: tmp
  } do
    dir = Path.join(tmp, "workspace")
    assert {:ok, _} = ProjectMemory.configure(dir, true)
    assert {:ok, policy} = ProjectMemory.enrollment(dir)

    for extra <- [
          %{"agent_memory" => "session"},
          %{"agent_memory" => "project"},
          %{"agent_memory" => "off"},
          %{"system" => "custom"},
          %{"disabled_extensions" => ["agent_memory"]},
          %{"disabled_extensions" => ["project_memory"]}
        ] do
      {:ok, cfg} = config(tmp, Map.put(extra, "memory_search", @settings))
      refute Encoder.resolve(cfg, [], policy, [])
    end

    for settings <- [%{}, %{"memory_search" => %{"mode" => "off"}}] do
      {:ok, cfg} = config(tmp, settings)
      refute Encoder.resolve(cfg, [], policy, [])
    end

    {:ok, cfg} = config(tmp, %{"memory_search" => @settings})
    refute Encoder.resolve(cfg, [], nil, [])
    refute Encoder.resolve(cfg, [memory_search: false], policy, [])
    refute Encoder.resolve(cfg, [memory_embedder: "override"], policy, [])
    refute Encoder.resolve(%Config{}, [], policy, [])

    assert %{mode: "auto", model: "nomic-embed-text:v1.5"} =
             encoder = Encoder.resolve(cfg, [], policy, [])

    assert Encoder.active?(encoder)
    {:ok, changed} = config(tmp, %{"memory_search" => Map.put(@settings, "mode", "search")})
    refute Encoder.active?(encoder)
    assert %{mode: "search"} = fresh = Encoder.resolve(changed, [], policy, [])
    assert Encoder.active?(fresh)
    {:ok, _} = config(tmp, %{"memory_search" => %{"mode" => "off"}})
    refute Encoder.active?(fresh)

    {:ok, _} = config(tmp, %{"memory_search" => @settings})
    assert {:ok, _} = ProjectMemory.configure(dir, false)
    assert {:ok, _} = ProjectMemory.configure(dir, true)
    refute Encoder.active?(encoder)
    assert {:ok, operator} = ProjectMemory.operator(dir)
    refute Encoder.resolve(cfg, [], operator, [])
  end

  test "tag discovery is bounded to loopback and authenticates no chat account" do
    parent = self()
    digest = Contract.sha256("fixture weights")
    tag = %{"name" => "demo:latest", "digest" => digest}

    port =
      server(fn path, headers, _, _ ->
        send(parent, {:request, path, headers["authorization"]})
        %{status: 200, headers: [], body: JSON.encode!(%{"models" => [tag]})}
      end)

    assert {:ok, ^digest} = Encoder.local_digest("demo", port)
    assert_receive {:request, "/api/tags", nil}

    for data <- [
          [],
          [tag, tag],
          [Map.put(tag, "remote_host", "elsewhere")],
          [%{tag | "digest" => "bad"}],
          [%{tag | "name" => "other"}],
          ["invalid"]
        ] do
      port =
        server(fn _, _, _, _ ->
          %{status: 200, headers: [], body: JSON.encode!(%{"models" => data})}
        end)

      assert {:error, :unavailable} = Encoder.local_digest("demo", port)
    end

    other =
      server(fn _, _, _, _ ->
        send(parent, :redirected)
        %{status: 200, headers: [], body: "{}"}
      end)

    port =
      server(fn _, _, _, _ ->
        %{status: 307, headers: [{"location", "http://127.0.0.1:#{other}/"}], body: "{}"}
      end)

    assert {:error, :unavailable} = Encoder.local_digest("demo", port)
    refute_receive :redirected, 50
  end

  defp server(handler) do
    {base, socket, pid} = HTTPFixture.server(handler)

    on_exit(fn ->
      ref = Process.monitor(pid)
      :gen_tcp.close(socket)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end)

    URI.parse(base).port
  end
end
