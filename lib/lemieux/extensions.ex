defmodule Lemieux.Extensions do
  @moduledoc """
  The shipped coding experience as an ordinary, editable extension recipe.

  `coding/3` returns a keyword list of named extension specifications. Remove
  a choice with `Keyword.delete/2`, replace it with `Keyword.replace!/3`, then
  pass `Keyword.values(recipe)` to `Lemieux.Harness.assemble/2`. The order is
  the same one the CLI uses. This function starts nothing and reads no files.

  The four coding tools, prompt, compaction and progress guard are already
  the session defaults. This recipe adds the bounded repository scout unless
  `delegate: false`. `interactive: true` equips `ask_user`; it is off unless
  the host can answer. Network tools and workspace discovery are never
  implicit: supply extension specifications under `:web` and `:workspace`.
  `:hooks`, `:mcp`, `:profile` and `:elixir` likewise accept specifications.
  `:cwd`, `:subagent_options`, `:scout_model` and `:scout_light_model` configure
  scout assignments. Set `:scout_exposure` to zero for immediate access.

  Ordinary coding sessions include local repeat encoding and automatic
  discovery for large MCP catalogs. Use `systemone_inference: false` to
  restore the earlier recipe or `mcp_discovery: false` to keep all schemas
  visible with local encoding. Explicit `:mcp_discovery` options win, including
  when the inference policy is off. Only an explicit inference
  destination can send a goal and tool summaries for scoring. Custom profiles
  keep their own equipment. Bare sessions are unchanged.

  Five more entries are opt-in here and switched on by `lmx`, which is
  where the decision to spend on them belongs:

    * `environment_context: true` — `Lemieux.Extensions.EnvironmentContext`,
      the date, platform, shell, directory and git state at the end of the
      prompt, read once from `:cwd`;
    * `planning: true` — `Lemieux.Extensions.Planning`, the `todo` tool;
    * `continuation: true` (or its options) —
      `Lemieux.Extensions.Continuation`, which sends the model back to work
      when it stops with its plan open or its answer cut off. It comes
      before `verify`, whose check then runs once the plan is done;
    * `verify: true` (or its options) — `Lemieux.Extensions.Verify`, which
      runs the project's check after a turn that edited files and lets the
      model fix what it broke;
    * `budget: true` (or its options) — `Lemieux.Extensions.Budget`, which
      tells the model what is left of the session's `:max_requests` and
      `:deadline_ms`, and says nothing in a session with neither.

  Each entry is named, so a host removes one with `Keyword.delete/2` and
  `lmx`'s `disabled_extensions` names it the same way.

  This is an opt-in coding recipe. A restricted analysis host should continue
  supplying `tools: []`, its own host tools, environment and budgets. Loading
  the library never equips a host or starts a supervisor on its behalf.
  """
  alias Lemieux.Extensions.Budget
  alias Lemieux.Extensions.Continuation
  alias Lemieux.Extensions.Delegation
  alias Lemieux.Extensions.EnvironmentContext
  alias Lemieux.Extensions.Interactive
  alias Lemieux.Extensions.MCPDiscovery
  alias Lemieux.Extensions.Planning
  alias Lemieux.Extensions.SystemOne.Inference
  alias Lemieux.Extensions.Verify

  @doc "Builds the coding extension list for a selected model and provider."
  @spec coding(model :: String.t(), provider :: Lemieux.Provider.t(), opts :: keyword()) ::
          keyword(Lemieux.Extension.spec())
  def coding(model, provider, opts \\ []) do
    opts =
      Keyword.validate!(opts, [
        :interactive,
        :delegate,
        :cwd,
        :subagent_options,
        :scout_model,
        :scout_light_model,
        :scout_exposure,
        :hooks,
        :mcp,
        :mcp_discovery,
        :systemone_inference,
        :profile,
        :web,
        :elixir,
        :workspace,
        :environment_context,
        :planning,
        :continuation,
        :verify,
        :budget,
        :a2a
      ])

    restricted? = not is_nil(opts[:profile]) or not is_nil(opts[:elixir])
    inference = Keyword.get(opts, :systemone_inference, not restricted?)
    automatic? = not restricted? and inference not in [nil, false] and not is_nil(opts[:mcp])
    discovery = Keyword.get(opts, :mcp_discovery, automatic?)

    delegation =
      if Keyword.get(opts, :delegate, true) do
        {Delegation,
         [
           model: model,
           provider: provider,
           options: Keyword.get(opts, :subagent_options, []),
           expose_after_requests: Keyword.get(opts, :scout_exposure, 3)
         ] ++
           Keyword.take(opts, [:cwd, :scout_model, :scout_light_model])}
      end

    [
      hooks: opts[:hooks],
      mcp: opts[:mcp],
      profile: opts[:profile],
      interactive: if(opts[:interactive], do: Interactive),
      web: opts[:web],
      elixir: opts[:elixir],
      workspace: opts[:workspace],
      environment_context:
        opt_in(opts[:environment_context], EnvironmentContext, Keyword.take(opts, [:cwd])),
      planning: opt_in(opts[:planning], Planning, []),
      # Before verify: the first stop hook to deny wins, and a model sent
      # back to an unfinished plan should not be checked on half the work.
      continuation: opt_in(opts[:continuation], Continuation, []),
      verify: opt_in(opts[:verify], Verify, Keyword.take(opts, [:cwd])),
      budget: opt_in(opts[:budget], Budget, []),
      a2a: opts[:a2a],
      delegation: delegation,
      mcp_discovery: opt_in(discovery, MCPDiscovery, mode: :auto),
      systemone_inference: opt_in(inference, Inference, [])
    ]
    |> Enum.reject(fn {_name, spec} -> is_nil(spec) end)
  end

  # `true` takes the recipe's own settings; a keyword list is the host's,
  # over them.
  defp opt_in(selected, _module, _defaults) when selected in [nil, false], do: nil
  defp opt_in(true, module, []), do: module
  defp opt_in(true, module, defaults), do: {module, defaults}

  defp opt_in(opts, module, defaults) when is_list(opts),
    do: {module, Keyword.merge(defaults, opts)}
end
