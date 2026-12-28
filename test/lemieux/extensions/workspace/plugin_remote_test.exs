defmodule Lemieux.Extensions.Workspace.PluginRemoteTest do
  @moduledoc """
  Remote catalogs and plugins the way people use them: without a cache
  directory of their own, with branches that moved past their pins, and
  offline. Each of these once stopped the session from starting.
  """
  use ExUnit.Case, async: true

  import LemieuxTest.GitFixture, only: [git: 2]
  import LemieuxTest.Paths, only: [write: 3]

  alias Lemieux.Extensions.Workspace.Discovery
  alias Lemieux.Extensions.Workspace.Plugin.Marketplace
  alias Lemieux.Extensions.Workspace.Plugin.Remote
  alias Lemieux.Extensions.Workspace.Skill

  @moduletag :tmp_dir

  describe "the default cache" do
    # `:filename.basedir/2` answers a binary for a binary name; the default
    # went through `List.to_string/1` and every remote marketplace crashed.
    test "is a path under the user cache, not a crash" do
      assert Remote.default_cache_root() ==
               Path.join(:filename.basedir(:user_cache, "lemieux"), "plugins")
    end

    # The one test that uses the real per-user cache: what it checks is that
    # nothing overrides it. It creates that directory, empty, as `lmx` does
    # on its first remote marketplace; the stubbed clone writes nothing.
    test "is where a marketplace is fetched to when no cache directory is given" do
      owner = self()

      git = fn args ->
        send(owner, {:git, args})
        {"fatal: unable to access the repository", 128}
      end

      # A sentence either way, never a crash: where the user cache cannot be
      # created (a read-only home), that is the sentence.
      assert {:error, reason} =
               Marketplace.read("https://example.invalid/team/catalog.git", git: git)

      if reason =~ "could not create plugin cache" do
        assert reason =~ Remote.default_cache_root()
      else
        assert reason =~
                 "could not clone https://example.invalid/team/catalog.git (git exit 128)"

        assert_received {:git, ["clone", "--depth", "1", "--", _url, destination]}
        assert String.starts_with?(destination, Remote.default_cache_root())
      end
    end
  end

  describe "a pinned plugin" do
    test "is checked out at its pin after its branch moved on", %{tmp_dir: tmp_dir} do
      repository = Path.join(tmp_dir, "moving-plugin")
      skill(repository, "review")
      pinned = commit(repository, "pinned")

      File.rm_rf!(Path.join(repository, "skills/review"))
      skill(repository, "later")
      commit(repository, "moved on")

      catalog = catalog(tmp_dir, "moving", %{"ref" => "main", "sha" => pinned}, repository)
      cache = Path.join(tmp_dir, "cache")

      assert {:ok, plugin} = Marketplace.resolve(catalog, "moving@team", cache_dir: cache)
      assert Enum.map(plugin.skills, &Skill.qualified_name/1) == ["moving:review"]
      assert git(plugin.root, ["rev-parse", "HEAD"]) |> String.trim() == pinned

      # The pin's checkout is the checkout from now on, without the network.
      offline = fn _args -> raise "a cached pin must not run git" end

      assert {:ok, again} =
               Marketplace.resolve(catalog, "moving@team", cache_dir: cache, git: offline)

      assert again.root == plugin.root
    end

    test "written in capitals still finds its cached checkout", %{tmp_dir: tmp_dir} do
      repository = Path.join(tmp_dir, "upper-plugin")
      skill(repository, "review")
      pinned = commit(repository, "pinned")
      cache = Path.join(tmp_dir, "cache")

      catalog =
        catalog(tmp_dir, "upper", %{"sha" => String.upcase(pinned)}, repository)

      assert {:ok, _plugin} = Marketplace.resolve(catalog, "upper@team", cache_dir: cache)

      offline = fn _args -> raise "a cached pin must not run git" end

      assert {:ok, _again} =
               Marketplace.resolve(catalog, "upper@team", cache_dir: cache, git: offline)
    end
  end

  test "a selected remote git plugin is materialized and cached", %{tmp_dir: tmp_dir} do
    repository = Path.join(tmp_dir, "remote-plugin")
    skill(repository, "review")
    sha = commit(repository, "fixture")
    catalog = catalog(tmp_dir, "remote", %{"ref" => "main", "sha" => sha}, repository)

    cache = Path.join(tmp_dir, "cache")
    assert {:ok, plugin} = Marketplace.resolve(catalog, "remote@team", cache_dir: cache)

    assert plugin.name == "remote"
    assert [loaded_skill] = plugin.skills
    assert Skill.qualified_name(loaded_skill) == "remote:review"

    no_git = fn _args -> raise "a pinned cache hit must not invoke git" end

    assert {:ok, _cached} =
             Marketplace.resolve(catalog, "remote@team", cache_dir: cache, git: no_git)
  end

  test "a remote git marketplace retains relative plugin sources", %{tmp_dir: tmp_dir} do
    assert {:ok, catalog} =
             Marketplace.read(remote_catalog(tmp_dir), cache_dir: Path.join(tmp_dir, "cache"))

    assert {:ok, plugin} = Marketplace.resolve(catalog, "quality@team")
    assert [loaded_skill] = plugin.skills
    assert Skill.qualified_name(loaded_skill) == "quality:review"
  end

  # The pin is fetched and checked out whatever the branch says, so a pin the
  # repository does not have is a fetch that fails, naming the pin.
  test "a pinned remote plugin refuses a revision the repository does not have", %{
    tmp_dir: tmp_dir
  } do
    repository = Path.join(tmp_dir, "pinned-plugin")
    skill(repository, "review")
    commit(repository, "fixture")
    missing = String.duplicate("0", 40)
    catalog = catalog(tmp_dir, "remote", %{"ref" => "main", "sha" => missing}, repository)

    assert {:error, reason} =
             Marketplace.resolve(catalog, "remote@team", cache_dir: Path.join(tmp_dir, "cache"))

    assert reason =~ "could not fetch pinned #{missing}"
  end

  describe "a pinned plugin whose branch is gone" do
    test "is cloned from the default branch and checked out at its pin", %{tmp_dir: tmp_dir} do
      repository = Path.join(tmp_dir, "pruned-plugin")
      skill(repository, "review")
      pinned = commit(repository, "pinned")

      catalog =
        catalog(tmp_dir, "pruned", %{"ref" => "release-1", "sha" => pinned}, repository)

      assert {:ok, plugin} =
               Marketplace.resolve(catalog, "pruned@team", cache_dir: Path.join(tmp_dir, "cache"))

      assert Enum.map(plugin.skills, &Skill.qualified_name/1) == ["pruned:review"]
      assert git(plugin.root, ["rev-parse", "HEAD"]) |> String.trim() == pinned
    end
  end

  describe "a catalog named by its marketplace.json URL" do
    @url "https://example.test/team/marketplace.json"

    defp body(name),
      do:
        JSON.encode!(%{
          "name" => name,
          "plugins" => [%{"name" => "quality", "source" => "./plugins/quality"}]
        })

    test "a direct marketplace URL is fetched but cannot anchor relative plugins", %{
      tmp_dir: tmp_dir
    } do
      get = fn @url -> {:ok, 200, body("remote")} end

      assert {:ok, catalog} =
               Marketplace.read(@url, get: get, cache_dir: Path.join(tmp_dir, "cache"))

      assert catalog.root == nil
      assert {:error, reason} = Marketplace.resolve(catalog, "quality@remote")
      assert reason =~ "direct marketplace.json URL has no repository root"
      refute File.exists?(Path.join(tmp_dir, "plugins/quality"))
    end

    test "rejects an empty response as a catalog", %{tmp_dir: dir} do
      assert {:error, message} =
               Marketplace.read(@url, get: fn @url -> {:ok, 200, ""} end, cache_dir: dir)

      assert message =~ "could not parse #{@url}"
    end

    test "is not fetched again while the copy is fresh", %{tmp_dir: tmp_dir} do
      cache = Path.join(tmp_dir, "cache")

      assert {:ok, first} =
               Marketplace.read(@url, cache_dir: cache, get: fn @url -> {:ok, 200, body("a")} end)

      unreachable = fn _url -> flunk("a fresh catalog must not be fetched") end
      assert {:ok, second} = Marketplace.read(@url, cache_dir: cache, get: unreachable)
      assert {first.name, second.name} == {"a", "a"}
      assert second.diagnostics == []
    end

    test "falls back to the copy fetched last when a refresh fails", %{tmp_dir: tmp_dir} do
      cache = Path.join(tmp_dir, "cache")
      online = fn @url -> {:ok, 200, body("team")} end
      assert {:ok, _first} = Marketplace.read(@url, cache_dir: cache, get: online)

      offline = fn @url -> {:error, :econnrefused} end

      assert {:ok, second} =
               Marketplace.read(@url, cache_dir: cache, get: offline, refresh_after_ms: 0)

      assert second.name == "team"
      assert [notice] = second.diagnostics
      assert notice =~ "marketplace team: #{@url} could not be refreshed"
      assert notice =~ "econnrefused"
    end

    test "is refetched once stale, and fails with the reason when never fetched", %{
      tmp_dir: tmp_dir
    } do
      cache = Path.join(tmp_dir, "cache")

      assert {:ok, _} =
               Marketplace.read(@url, cache_dir: cache, get: fn _ -> {:ok, 200, body("old")} end)

      assert {:ok, %{name: "new", diagnostics: []}} =
               Marketplace.read(@url,
                 cache_dir: cache,
                 get: fn _ -> {:ok, 200, body("new")} end,
                 refresh_after_ms: 0
               )

      assert {:error, reason} =
               Marketplace.read("https://example.test/other/marketplace.json",
                 cache_dir: cache,
                 get: fn _ -> {:ok, 404, ""} end
               )

      assert reason =~ "HTTP 404"
    end
  end

  describe "a catalog and an unpinned plugin" do
    test "are not fetched again while the copy is fresh", %{tmp_dir: tmp_dir} do
      source = remote_catalog(tmp_dir)
      cache = Path.join(tmp_dir, "cache")

      assert {:ok, first} = Marketplace.read(source, cache_dir: cache)

      offline = fn _args -> raise "a fresh catalog must not run git" end
      assert {:ok, second} = Marketplace.read(source, cache_dir: cache, git: offline)
      assert second.root == first.root
      assert second.diagnostics == []
    end

    test "fall back to the copy fetched last when a refresh fails", %{tmp_dir: tmp_dir} do
      source = remote_catalog(tmp_dir)
      cache = Path.join(tmp_dir, "cache")

      assert {:ok, first} = Marketplace.read(source, cache_dir: cache)

      offline = fn _args -> {"fatal: unable to access the repository", 128} end

      assert {:ok, second} =
               Marketplace.read(source, cache_dir: cache, git: offline, refresh_after_ms: 0)

      assert second.root == first.root
      assert [notice] = second.diagnostics
      assert notice =~ "marketplace team: #{source} could not be refreshed"
      assert notice =~ "using the copy fetched"

      assert {:ok, plugin} = Marketplace.resolve(second, "quality@team")
      assert Enum.map(plugin.skills, &Skill.qualified_name/1) == ["quality:review"]
    end

    test "fail with the reason when there is no copy to fall back to", %{tmp_dir: tmp_dir} do
      offline = fn _args -> {"fatal: unable to access the repository", 128} end

      assert {:error, reason} =
               Marketplace.read("file://#{tmp_dir}/nowhere",
                 cache_dir: Path.join(tmp_dir, "cache"),
                 git: offline
               )

      assert reason =~ "could not clone"
    end

    test "an unpinned remote plugin falls back the same way", %{tmp_dir: tmp_dir} do
      repository = Path.join(tmp_dir, "unpinned-plugin")
      skill(repository, "review")
      commit(repository, "fixture")
      catalog = catalog(tmp_dir, "loose", %{}, repository)
      cache = Path.join(tmp_dir, "cache")

      assert {:ok, _plugin} = Marketplace.resolve(catalog, "loose@team", cache_dir: cache)

      offline = fn _args -> {"fatal: unable to access the repository", 128} end

      assert {:ok, plugin} =
               Marketplace.resolve(catalog, "loose@team",
                 cache_dir: cache,
                 git: offline,
                 refresh_after_ms: 0
               )

      assert Enum.map(plugin.skills, &Skill.qualified_name/1) == ["loose:review"]
      assert [notice] = Enum.filter(plugin.diagnostics, &(&1 =~ "could not be refreshed"))
      assert notice =~ "plugin loose: "
    end
  end

  describe "a marketplace plugin's data directory" do
    test "is named for the plugin and its marketplace, under the directory given", %{
      tmp_dir: tmp_dir
    } do
      plugin = Path.join(tmp_dir, "plugins/kit")

      write(
        plugin,
        "hooks/hooks.json",
        JSON.encode!(%{
          "hooks" => %{"Stop" => [%{"hooks" => [%{"command" => "echo ${CLAUDE_PLUGIN_DATA}"}]}]}
        })
      )

      write(
        tmp_dir,
        ".claude-plugin/marketplace.json",
        JSON.encode!(%{
          "name" => "team",
          "plugins" => [%{"name" => "kit", "source" => "./plugins/kit"}]
        })
      )

      data_root = Path.join(tmp_dir, "plugin-data")
      assert {:ok, catalog} = Marketplace.read(tmp_dir)
      assert {:ok, loaded} = Marketplace.resolve(catalog, "kit@team", plugin_data_dir: data_root)

      assert [{:stop, command}] = loaded.hooks
      data = Path.join(data_root, "kit-team")
      assert command.command == "echo #{data}"
      assert command.env["CLAUDE_PLUGIN_DATA"] == data
    end
  end

  describe "discovery" do
    test "names an unreachable marketplace and starts without it", %{tmp_dir: tmp_dir} do
      repo = LemieuxTest.Paths.git_root!(tmp_dir, "repo")
      offline = fn _args -> {"fatal: unable to access the repository", 128} end

      assert {:ok, workspace} =
               Discovery.discover(repo,
                 personal?: false,
                 marketplaces: ["file://#{tmp_dir}/nowhere"],
                 plugins: ["quality@nowhere"],
                 marketplace_fetch: [cache_dir: Path.join(tmp_dir, "cache"), git: offline]
               )

      assert Enum.any?(
               workspace.diagnostics,
               &(&1 =~ "marketplace file://#{tmp_dir}/nowhere was not loaded: could not clone")
             )

      assert Enum.any?(
               workspace.diagnostics,
               &(&1 =~ "plugin quality@nowhere was not loaded: no marketplace named nowhere")
             )
    end

    test "names a plugin directory it could not read and keeps the others", %{tmp_dir: tmp_dir} do
      repo = LemieuxTest.Paths.git_root!(tmp_dir, "repo")
      good = Path.join(tmp_dir, "good")
      skill(good, "review")
      missing = Path.join(tmp_dir, "missing")

      assert {:ok, workspace} =
               Discovery.discover(repo, personal?: false, plugin_dirs: [missing, good])

      assert "good:review" in Enum.map(workspace.skills, &Skill.qualified_name/1)

      assert Enum.any?(
               workspace.diagnostics,
               &(&1 =~ "plugin #{missing} was not loaded: plugin directory does not exist")
             )
    end
  end

  test "a subdirectory checkout stays inside its cached repository", %{tmp_dir: dir} do
    repo = Path.join(dir, "repository")
    skill(Path.join(repo, "sub"), "review")
    File.ln_s!("../../outside", Path.join(repo, "escape"))
    commit(repo, "nested plugin")
    opts = [cache_dir: Path.join(dir, "cache")]
    source = %{"source" => "git-subdir", "url" => "file://" <> repo, "path" => "sub"}
    assert {:ok, path, []} = Remote.plugin(source, opts)
    assert File.regular?(Path.join(path, "skills/review/SKILL.md"))

    for relative <- ["/root", "..", "sub/../../outside", ".", "escape"] do
      assert {:error, reason} = Remote.plugin(%{source | "path" => relative}, opts)
      assert reason =~ "unsafe subdirectory" or reason =~ "escapes its repository"
    end
  end

  test "invalid sources, missing files and oversized responses cannot populate a cache", %{
    tmp_dir: dir
  } do
    cache = Path.join(dir, "cache")

    for {source, message} <- [
          {%{"source" => "github", "repo" => "invalid"}, "invalid GitHub"},
          {%{"source" => "tar"}, "not supported"},
          {nil, "invalid source"}
        ] do
      assert {:error, reason} = Remote.plugin(source, cache_dir: cache)
      assert reason =~ message
    end

    assert {:error, "could not read marketplace " <> _} =
             Remote.marketplace(Path.join(dir, "absent.json"))

    for {response, message} <- [
          {{:ok, 200, :binary.copy("x", 2_000_001)}, "larger than"},
          {:invalid, "invalid result"}
        ] do
      assert {:error, reason} =
               Remote.marketplace("https://example.invalid/index.json",
                 cache_dir: cache,
                 get: fn _ -> response end
               )

      assert reason =~ message
    end

    refute File.exists?(cache)
  end

  test "shorthand URLs choose the requested ref and failed clones redact credentials", %{
    tmp_dir: dir
  } do
    git = fn args ->
      send(self(), {:attempt, args})
      {"unavailable", 1}
    end

    opts = [cache_dir: dir, git: git]

    for {source, branch} <- [{"org/repo", []}, {"org/repo@release", ["--branch", "release"]}] do
      assert {:error, _} = Remote.marketplace(source, opts)
      assert_received {:attempt, args}

      assert Enum.drop(args, -1) ==
               ["clone", "--depth", "1"] ++ branch ++ ["--", "https://github.com/org/repo.git"]
    end

    assert {:error, message} =
             Remote.plugin(
               %{"source" => "url", "url" => "https://user:private@example.invalid/plugin.git"},
               opts
             )

    assert message =~ "example.invalid"
    refute message =~ "user:private"
  end

  test "a checkout whose revision cannot be verified is discarded", %{tmp_dir: dir} do
    pin = String.duplicate("a", 40)
    source = %{"source" => "github", "repo" => "org/repo", "sha" => pin}

    git = fn
      ["clone" | args] ->
        assert "https://github.com/org/repo.git" in args
        File.mkdir_p!(List.last(args))
        {"", 0}

      ["-C", path, "rev-parse", "HEAD"] ->
        if File.exists?(Path.join(path, "fetched")),
          do: {String.duplicate("b", 40), 0},
          else: {"missing", 1}

      ["-C", path, "fetch", "--depth", "1", "origin", ^pin] ->
        File.touch!(Path.join(path, "fetched"))
        {"", 0}

      ["-C", _, "checkout", "--quiet", "--detach", ^pin] ->
        {"", 0}
    end

    assert {:error, reason} = Remote.plugin(source, cache_dir: dir, git: git)
    assert reason =~ "expected pinned sha #{pin}"
    assert File.ls!(dir) == []

    marker = Path.join(dir, "file")
    File.touch!(marker)

    assert {:error, "could not create plugin cache " <> _} =
             Remote.plugin(%{"source" => "git-subdir", "url" => "org/repo", "path" => "sub"},
               cache_dir: marker,
               git: git
             )
  end

  defp remote_catalog(tmp_dir) do
    repository = Path.join(tmp_dir, "remote-marketplace")
    skill(Path.join(repository, "plugins/quality"), "review")

    write(repository, ".claude-plugin/marketplace.json", body("team"))

    commit(repository, "catalog")
    "file://#{repository}"
  end

  defp catalog(tmp_dir, name, pin, repository) do
    root = Path.join(tmp_dir, "catalog-#{name}")

    write(
      root,
      ".claude-plugin/marketplace.json",
      JSON.encode!(%{
        "name" => "team",
        "plugins" => [
          %{
            "name" => name,
            "source" => Map.merge(%{"source" => "url", "url" => "file://#{repository}"}, pin)
          }
        ]
      })
    )

    assert {:ok, catalog} = Marketplace.read(root)
    catalog
  end

  defp skill(plugin, name) do
    write(
      plugin,
      "skills/#{name}/SKILL.md",
      "---\nname: #{name}\ndescription: Use #{name} when it applies.\n---\nbody"
    )
  end

  defp commit(repository, message) do
    File.mkdir_p!(repository)

    unless File.dir?(Path.join(repository, ".git")),
      do: git(repository, ["init", "-b", "main"])

    git(repository, ["add", "-A", "."])

    git(repository, ["commit", "-m", message])
    repository |> git(["rev-parse", "HEAD"]) |> String.trim()
  end
end
