defmodule Lemieux.CLI.SavedPluginsTest do
  @moduledoc """
  A plugin saved with `lmx plugin install` is a standing choice, not a flag.
  Counting it as one made `lmx explain`, `--bare`, `--system`, `--resume` and
  `--continue` fail, for anyone who had installed a plugin, with an error
  about flags they never passed.
  """
  use ExUnit.Case, async: true

  import LemieuxTest.CLI, only: [assert_error: 3]
  import LemieuxTest.Paths, only: [write: 3]

  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias Lemieux.Store.JSONL

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    plugin = Path.join(tmp_dir, "plugins/review-kit")

    LemieuxTest.SkillFixtures.write_skill(
      Path.join(plugin, "skills"),
      "review",
      "Review a change when asked.",
      "Look closely."
    )

    project = LemieuxTest.Paths.git_root!(tmp_dir, "project")
    File.write!(Path.join(project, "AGENTS.md"), "Project rule.")

    config =
      write(
        tmp_dir,
        "lmx/config.json",
        JSON.encode!(%{"version" => 1, "plugin_dirs" => [plugin]})
      )

    File.chmod!(config, 0o600)

    personal = Path.join(tmp_dir, "personal")

    %{
      config: config,
      project: project,
      store: JSONL.new(Path.join(tmp_dir, "sessions")),
      supervisor: :"lemieux_saved_plugins_test_#{System.unique_integer([:positive])}",
      personal: [
        personal_dir: personal,
        claude_personal_dir: Path.join(personal, "claude"),
        codex_personal_dir: Path.join(personal, "codex"),
        agents_personal_dir: Path.join(personal, "agents")
      ]
    }
  end

  defp lmx(argv, ctx, provider) do
    LemieuxTest.CLI.lmx(argv, ctx, [provider: provider, cwd: ctx.project] ++ ctx.personal)
  end

  test "explain starts from the workspace a run would, saved plugins included", ctx do
    result = lmx(["explain", "--config", ctx.config], ctx, Scripted.new([]))

    assert result.status == :ok, result.stderr
    report = JSON.decode!(result.stdout)

    assert Enum.any?(report["extensions"], &(&1["module"] == "Lemieux.Extensions.Workspace"))
    # The plugin's skill is offered through the skill loader.
    assert "skill" in Enum.map(report["tools"], & &1["name"])
  end

  test "a --bare run starts, and says which saved plugins it left out", ctx do
    provider = Scripted.new([[{:text_delta, "ok"}, {:done, :stop}]])
    result = lmx(["run", "--bare", "--config", ctx.config, "hi"], ctx, provider)

    assert result.status == :ok, result.stderr
    assert result.stdout == "ok\n"

    assert result.stderr =~
             "saved plugins are not loaded in a --bare run, so their hooks and MCP servers " <>
               "are off for it: review-kit"
  end

  test "--system leaves the workspace out the same way", ctx do
    provider = Scripted.new([[{:done, :stop}]])
    result = lmx(["run", "--system", "be terse", "--config", ctx.config, "hi"], ctx, provider)

    assert result.status == :ok, result.stderr
    assert result.stderr =~ "not loaded in a --system run"
    assert [%{system: system}] = Scripted.requests(provider)
    assert system =~ "be terse"
    refute system =~ "review-kit"
    refute system =~ "Project rule."
  end

  test "a resumed session gets the workspace it started with, and its plugins", ctx do
    first = Scripted.new([[{:done, :stop}]])
    assert lmx(["run", "--config", ctx.config, "first"], ctx, first).status == :ok
    assert [%{system: started}] = Scripted.requests(first)
    assert started =~ "review-kit:review"

    assert {:ok, [session]} = Store.list_sessions(ctx.store)

    resumed = Scripted.new([[{:done, :stop}]])
    result = lmx(["run", "--resume", session, "--config", ctx.config, "again"], ctx, resumed)
    assert result.status == :ok, result.stderr

    assert [%{system: system}] = Scripted.requests(resumed)
    assert system =~ "review-kit:review"
    assert system =~ "Project rule."
    # Replaced, not stacked on the layer the transcript recorded.
    assert length(String.split(system, "<!-- lmx-workspace-context:start -->")) == 2

    continued = Scripted.new([[{:done, :stop}]])
    assert lmx(["run", "-c", "--config", ctx.config, "third"], ctx, continued).status == :ok
    assert [%{system: system}] = Scripted.requests(continued)
    assert system =~ "review-kit:review"
  end

  test "a resumed session that started bare stays bare", ctx do
    first = Scripted.new([[{:done, :stop}]])
    result = lmx(["run", "--bare", "--config", ctx.config, "first"], ctx, first)
    assert result.status == :ok, result.stderr

    assert {:ok, [session]} = Store.list_sessions(ctx.store)
    resumed = Scripted.new([[{:done, :stop}]])
    result = lmx(["run", "--resume", session, "--config", ctx.config, "again"], ctx, resumed)

    assert result.status == :ok, result.stderr

    # The environment is refreshed on resume. Git status can succeed after
    # timing out at startup without changing which workspace was loaded.
    for provider <- [first, resumed] do
      assert [%{system: system, tools: tools}] = Scripted.requests(provider)
      refute system =~ "Project rule."
      refute system =~ "review-kit:review"
      refute system =~ "<!-- lmx-workspace-context:start -->"
      refute "skill" in Enum.map(tools, &Lemieux.Tool.name/1)
    end
  end

  test "a plugin typed on a bare command line is still refused", ctx do
    result =
      lmx(
        ["run", "--bare", "--plugin-dir", Path.join(ctx.project, "x"), "hi"],
        ctx,
        Scripted.new([])
      )

    assert_error(result, 2, "full TUI workspace experience")
  end
end
