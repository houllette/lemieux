defmodule Lemieux.CLI.ExplainTest do
  use ExUnit.Case, async: true

  import LemieuxTest.CLI, only: [lmx: 2]

  alias LemieuxTest.Paths

  @moduletag :tmp_dir

  # A personal config with nothing chosen: the model is lmx's to pick, the
  # way it is on a newcomer's machine.
  defp config(dir) do
    Paths.private_file!(dir, "config.json", ~s({"version":1}))
  end

  test "reports the prepared scout choices and total budget without a model request", %{
    tmp_dir: dir
  } do
    file = config(dir)
    flags = ["explain", "--config", file, "--model", "openai:gpt-4.1"]
    opts = [cwd: dir, env: %{}, ollama: unasked_daemon()]

    report = lmx(flags, opts).stdout |> JSON.decode!()

    assert %{
             "model" => "openai:gpt-4.1",
             "model_source" => "parent",
             "scout_light_model" => nil,
             "expose_after_requests" => 3,
             "enabled" => true
           } =
             report["diagnostics"]["repository_scout"]

    File.write!(file, ~s({"scout_light_model":"openai:gpt-4.1-mini","max_total_requests":16}))
    explicit = lmx(flags ++ ["--delegate"], opts).stdout |> JSON.decode!()
    assert explicit["settings"]["job_limits"] == %{"max_requests" => 16}

    assert %{
             "scout_light_model" => "openai:gpt-4.1-mini",
             "expose_after_requests" => 0,
             "model" => "openai:gpt-4.1",
             "enabled" => true
           } =
             explicit["diagnostics"]["repository_scout"]

    disabled = lmx(flags ++ ["--no-delegate"], opts).stdout |> JSON.decode!()
    assert disabled["diagnostics"]["repository_scout"] == %{"enabled" => false}
    refute_received {:unexpected_ollama_request, _}
  end

  # A local Ollama daemon, as Lemieux.CLI.Ollama asks it: `/api/tags` lists
  # what it serves and `/api/show` describes each tag. Tests never reach the
  # real daemon a developer may be running.
  defp daemon(names) do
    tags =
      Enum.map(names, &%{"name" => &1, "modified_at" => "2026-10-01T00:00:00Z", "details" => %{}})

    [
      get: fn url, _opts ->
        assert String.ends_with?(url, "/api/tags")
        {:ok, %Req.Response{status: 200, body: %{"models" => tags}}}
      end,
      post: fn url, _opts ->
        assert String.ends_with?(url, "/api/show")
        {:ok, %Req.Response{status: 200, body: %{"capabilities" => ["completion", "tools"]}}}
      end
    ]
  end

  # A daemon that must not be asked: the model is decided without it.
  defp unasked_daemon do
    never = LemieuxTest.OllamaFixture.unexpected_request()
    [get: never, post: never]
  end

  # `lmx run` and the terminal UI fall back to a model the local Ollama daemon
  # serves when no provider has a key; explain reported the keyless fallback
  # instead, on exactly the machines where run then answered with Ollama.
  test "reports the model lmx run would start on, a local Ollama one included", %{tmp_dir: dir} do
    result =
      lmx(["explain", "--config", config(dir), "--no-delegate", "--no-project-mcp"],
        cwd: dir,
        env: %{},
        ollama: daemon(["llama3.2:latest"])
      )

    assert result.status == :ok
    diagnostics = JSON.decode!(result.stdout)["diagnostics"]
    assert diagnostics["model"] == "ollama:llama3.2:latest"
    assert diagnostics["model_source"] == "ollama"
  end

  test "a model somebody named is reported as named, without asking Ollama", %{tmp_dir: dir} do
    result =
      lmx(
        ["explain", "--config", config(dir), "--model", "openai:gpt-6-sol", "--no-delegate"],
        cwd: dir,
        env: %{},
        ollama: unasked_daemon()
      )

    diagnostics = JSON.decode!(result.stdout)["diagnostics"]
    assert diagnostics["model"] == "openai:gpt-6-sol"
    assert diagnostics["model_source"] == "flag"
    refute_received {:unexpected_ollama_request, _}
  end

  # `lmx run` keeps the configured model behind a gateway, which serves its
  # own names; explain used the terminal UI's rule and reported a local
  # Ollama model there instead.
  test "behind --base-url, the model lmx run would send to the gateway", %{tmp_dir: dir} do
    result =
      lmx(
        [
          "explain",
          "--config",
          config(dir),
          "--base-url",
          "http://gateway.example/v1",
          "--no-delegate",
          "--no-project-mcp"
        ],
        cwd: dir,
        env: %{},
        ollama: unasked_daemon()
      )

    assert result.status == :ok
    diagnostics = JSON.decode!(result.stdout)["diagnostics"]
    refute diagnostics["model"] == "ollama:llama3.2:latest"
    assert diagnostics["model_source"] == "fallback"
    refute_received {:unexpected_ollama_request, _}
  end

  # A session refuses a catalog with two tools of one name; explain said all
  # was well, so the planning example's duplicate `todo` stopped every session
  # while explaining it looked fine.
  test "a catalog with two tools of one name is an error, after the report", %{tmp_dir: dir} do
    result =
      lmx(["explain", "--config", "none", "--no-delegate"],
        cwd: dir,
        tools: [Lemieux.Tools.Read, Lemieux.Tools.Read]
      )

    assert result.status == {:error, 1}
    assert %{"tools" => tools} = JSON.decode!(result.stdout)
    assert Enum.count(tools, &(&1["name"] == "read")) == 2
    assert result.stderr =~ "lmx explain: the tool catalog offers 2 tools named read"
    assert result.stderr =~ "a session would refuse to start"
  end

  test "a failure is a sentence, not an inspected term", %{tmp_dir: dir} do
    result = lmx(["explain", "--config", Path.join(dir, "missing.json")], cwd: dir)

    assert result.status == {:error, 1}
    assert result.stderr =~ "lmx explain: The selected lmx configuration file does not exist."
    # `inspect/1` of the sentence used to print it in quotes.
    refute result.stderr =~ ~s(lmx explain: ")
  end

  # Issue #6: the report says where the compaction scorer's requests would
  # go, by provider name alone. The library suite has no such extension, so
  # the shapes it can run are the switched-off ones; the release host's
  # suite covers a selected provider (dist/lmx/test/lmx/systemone_compaction_test.exs).
  test "the report names the compaction scorer's provider, or that the step is off", %{
    tmp_dir: dir
  } do
    path =
      Paths.write_config(dir, %{"version" => 1, "systemone_compaction" => %{"mode" => "off"}})

    result = lmx(["explain", "--config", path, "--no-delegate"], cwd: dir)
    assert result.status == :ok
    diagnostics = JSON.decode!(result.stdout)["diagnostics"]
    assert diagnostics["systemone_compaction"] == %{"mode" => "off", "provider" => nil}

    # A declared and selected provider is still off when the extension is
    # disabled, and the report says so rather than naming it.
    File.write!(
      path,
      JSON.encode!(%{
        "version" => 1,
        "disabled_extensions" => ["systemone_compaction"],
        "systemone_compaction" => %{"mode" => "apply", "provider" => "local"},
        "systemone_providers" => %{
          "local" => %{"base_url" => "http://127.0.0.1:8080", "model" => "local-scorer-1"}
        }
      })
    )

    result = lmx(["explain", "--config", path, "--no-delegate"], cwd: dir)
    assert result.status == :ok
    diagnostics = JSON.decode!(result.stdout)["diagnostics"]
    assert diagnostics["systemone_compaction"] == %{"mode" => "off", "provider" => nil}
    refute result.stdout =~ "127.0.0.1:8080"
  end

  # Issue #3: the file from the report, an empty placeholder in every key
  # field. It used to be refused as `Invalid lmx config field:
  # web_search_providers.` Now the file loads, and what stops the report is
  # the one thing that does stop a session — the gateway key the route it
  # enables needs — named by both places it can be put.
  test "empty key placeholders name the missing key rather than refusing the file", %{
    tmp_dir: dir
  } do
    path =
      Paths.write_config(dir, %{
        "version" => 1,
        "providers" => %{},
        "ixway" => %{
          "enabled" => true,
          "endpoint" => "https://gateway.example.com",
          "api_key" => "",
          "model" => "ixway:gpt-6-luna",
          "effort" => "max"
        },
        "systemone_providers" => %{"typesafe" => %{"api_key" => ""}},
        "web_search" => "brave",
        "web_search_providers" => %{"brave" => %{"api_key" => ""}},
        "web_fetch" => true,
        "theme" => "dark"
      })

    result = lmx(["explain", "--config", path], cwd: dir)

    assert result.status == {:error, 1}
    refute result.stderr =~ "Invalid lmx config field"

    assert result.stderr =~
             "lmx explain: Ixway requires a gateway model key: set IXWAY_API_KEY, " <>
               "or save it as ixway.api_key in the lmx config file."
  end
end
