defmodule Lemieux.CLI.WebFetchTest do
  use ExUnit.Case, async: false

  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.Extensions.Browser.Actions, as: BrowserActions
  alias Lemieux.Extensions.Elixir, as: ElixirProfile
  alias Lemieux.Harness
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool
  alias Lemieux.Tools.WebFetch

  @moduletag :tmp_dir

  setup do
    LemieuxTest.GlobalState.clear_env(~w(LMX_WEB_FETCH LMX_WEB_SEARCH BRAVE_SEARCH_API_KEY))
  end

  test "fetch is absent unless explicitly selected" do
    assert {:ok, options} = Options.parse([])
    assert options.web_fetch == false
    assert {:ok, tools} = Runtime.standard_tools(options, [])
    refute "web_fetch" in Enum.map(tools, &Tool.name/1)
  end

  test "the flag, the environment and the config file each select it, in that order",
       %{tmp_dir: tmp_dir} do
    assert {:ok, %{web_fetch: true}} = Options.parse(["--web-fetch"])

    System.put_env("LMX_WEB_FETCH", "1")
    assert {:ok, %{web_fetch: true}} = Options.parse([])
    assert {:ok, %{web_fetch: false}} = Options.parse(["--no-web-fetch"])

    System.put_env("LMX_WEB_FETCH", "0")
    assert {:ok, %{web_fetch: false}} = Options.parse([])

    System.put_env("LMX_WEB_FETCH", "maybe")
    assert {:error, message} = Options.parse([])
    assert message =~ "LMX_WEB_FETCH must be 1 or 0"
    System.delete_env("LMX_WEB_FETCH")

    path =
      LemieuxTest.Paths.private_file!(tmp_dir, "config.json", ~s({"version":1,"web_fetch":true}))

    assert {:ok, %{web_fetch: true}} = Options.parse(["--config", path])
    assert {:ok, %{web_fetch: false}} = Options.parse(["--config", path, "--no-web-fetch"])

    File.write!(path, ~s({"version":1,"web_fetch":"yes"}))
    assert {:error, message} = Options.parse(["--config", path])
    assert message =~ "web_fetch"
  end

  test "a selected fetch joins the standard profile after search, but not Elixir-only mode" do
    System.put_env("BRAVE_SEARCH_API_KEY", "super-secret")
    assert {:ok, options} = Options.parse(["--web-search", "brave", "--web-fetch"])

    assert {:ok, standard} = Runtime.standard_tools(options, interactive?: true)

    assert Enum.map(standard, &Tool.name/1) ==
             ~w(read grep glob write edit bash ask_user web_search web_fetch research_check todo) ++
               BrowserActions.names()

    assert %Lemieux.Extensions.Browser.Fetch{
             http: %WebFetch{unsafe_allow_loopback_for_tests: false}
           } =
             Enum.find(standard, &(Tool.name(&1) == "web_fetch"))

    focused = ElixirProfile.apply(Harness.new(tools: standard), [])
    assert Enum.map(focused.tools, &Tool.name/1) == ~w(elixir ask_user)

    assert {:ok, only_fetch} = Options.parse(["--web-fetch"])
    assert {:ok, tools} = Runtime.standard_tools(only_fetch, [])

    assert Enum.map(tools, &Tool.name/1) ==
             ~w(read grep glob write edit bash web_search web_fetch research_check todo) ++
               BrowserActions.names()

    assert {:ok, no_fetch} = Options.parse(["--no-web-fetch"])
    assert {:ok, tools} = Runtime.standard_tools(no_fetch, [])

    assert Enum.map(tools, &Tool.name/1) ==
             ~w(read grep glob write edit bash web_search todo) ++
               BrowserActions.names()
  end

  test "resume rebinds fetch only when the current host selects it again", %{tmp_dir: tmp_dir} do
    store = JSONL.new(tmp_dir)

    {original_supervisor, original} = LemieuxTest.CLI.start_web_session(store, ["--web-fetch"])

    id = Session.id(original)
    assert "web_fetch" in Session.snapshot(original).tools
    Supervisor.stop(original_supervisor)

    {plain_supervisor, plain} = LemieuxTest.CLI.start_web_session(store, ["--resume", id])

    refute "web_fetch" in Session.snapshot(plain).tools
    Supervisor.stop(plain_supervisor)

    {rebound_supervisor, rebound} =
      LemieuxTest.CLI.start_web_session(store, ["--resume", id, "--web-fetch"])

    assert "web_fetch" in Session.snapshot(rebound).tools
    Supervisor.stop(rebound_supervisor)
  end
end
