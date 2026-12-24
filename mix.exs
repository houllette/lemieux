defmodule Lemieux.MixProject do
  use Mix.Project

  # Dependabot evaluates a temporary copy of mix.exs without copying VERSION.
  # Keep this literal in sync with VERSION; MixProjectTest enforces the pair.
  @version "1.6.0"

  # Plumbline needs 1.20. Keep the 1.19 library, test and package lanes
  # installable without giving consumers a quality-tool dependency.
  @plumbline? Version.match?(System.version(), "~> 1.20")
  @coverage_flags ~w(--preload-modules --warnings-as-errors --raise --max-cases 1)
  @source_url "https://github.com/houllette/lemieux"
  @description "The Elixir runtime behind the lmx coding agent: runs the model/tool loop " <>
                 "itself and records every session as an append-only transcript you can " <>
                 "resume, fork and replay. Embeds in any OTP app."

  # Built-in :cover observes the current BEAM node. These modules either run
  # on a child/remote node or only dispatch into an optional host, so counting
  # them measures test topology rather than exercised product logic. The
  # consumer is exercised by the frozen-build/confirmation tests in its own VM.
  # Test scaffolding and compiler-derived Inspect bodies are not product logic;
  # redaction assertions still exercise the owning structs. Keep these exact:
  # blanket namespace exclusions would hide new handwritten implementations.
  # Protocol, session, persistence, policy, tool, MCP, subagent and TUI implementation
  # modules remain in the report.
  @coverage_ignored_modules [
    Lemieux.A2A.Transport.Distribution,
    Lemieux.CLI.TUI,
    Lemieux.Eval.Attach,
    Lemieux.Eval.Runner,
    Lemieux.Learning.Extension.Consumer,
    Mix.Tasks.Lemieux.Eval,
    Mix.Tasks.Lemieux.Eval.Bless,
    Mix.Tasks.Lmx,
    Mix.Tasks.Lmx.Tui,
    Lemieux.TUI.TestSupport,
    Lemieux.TestSupport.HarnessLearningFixtures,
    Inspect.Lemieux.A2A.Server.State,
    Inspect.Lemieux.A2A.PeerTool,
    Inspect.Lemieux.CLI.Config,
    Inspect.Lemieux.CLI.ProviderMux,
    Inspect.Lemieux.Extensions.Web.Brave,
    Inspect.Lemieux.Ixway,
    Inspect.Lemieux.Learning.Builder.Workflow,
    Inspect.Lemieux.Providers.ReqLLM.State,
    Inspect.LemieuxTest.StaticRoute
  ]

  def project do
    [
      app: :lemieux,
      version: @version,
      elixir: "~> 1.19",
      # `test/support` carries helpers that have to be *compiled*, not merely
      # loaded: `Lemieux.A2A`'s tests stand a second BEAM node up and call
      # into it, and a module defined in a `.exs` has no object code for
      # another node to resolve. Anything only one test needs still belongs
      # in that test.
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [
        "test/plumbline/standard.exs",
        &String.starts_with?(&1, "test/package_consumer/"),
        # Executable fixtures run in child VMs, never in ExUnit's own VM.
        &String.starts_with?(&1, "test/fixtures/")
      ],
      test_coverage: [
        ignore_modules: coverage_ignored_modules(),
        summary: [threshold: 90]
      ],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      dialyzer: [
        # Under _build, not priv: a release copies the library's whole priv
        # tree, so a PLT at priv/plts shipped nine megabytes of cache in every
        # local lmx archive and changed its build identity on each Dialyzer run.
        #
        # Keyed by the Erlang installation, core PLT included: a reinstalled or
        # rebuilt Erlang of the same version (Homebrew's `_N` revisions) moves
        # its root, and a PLT built against the old one fails with "File not
        # found" instead of being rebuilt.
        plt_core_path: plt_dir(),
        plt_file: {:no_warn, Path.join(plt_dir(), "dialyzer.plt")},
        # CI runs Dialyzer under MIX_ENV=test, which compiles the test tree;
        # without :ex_unit in the PLT that fails with unknown_function.
        # :tribunal is declared runtime: false, which keeps it out of the
        # default PLT — without it every `@behaviour Tribunal.Judge` and
        # `Tribunal.Assertions` call is reported as unknown.
        plt_add_apps: [:ex_unit, :mix, :tribunal]
      ],
      # AGENTS.md is read into every agent session. Inlining every package's
      # rules put 16 KB of TUI-widget and provider-API guidance in front of
      # work that touches neither, so the two large sets are linked (read them
      # when working on the TUI or a provider) while the short Elixir and OTP
      # rules stay inline. A new dependency's rules must be added here by
      # name; `:all` no longer picks them up.
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [
          {:ex_ratatui, link: :markdown},
          {:req_llm, link: :markdown},
          :usage_rules
        ]
      ],
      name: "lemieux",
      description: @description,
      source_url: @source_url,
      docs: docs(),
      package: package()
    ] ++ package_paths(Mix.env())
  end

  # No `mod:` on purpose — lemieux starts nothing when it is added as a
  # dependency. Hosts mount `Lemieux.Supervisor` into their own tree; see its
  # @moduledoc for why the decision belongs to the embedder.
  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  # Tests need MIX_ENV=test; without this the aliases would run in :dev.
  def cli do
    [
      preferred_envs: [
        "hex.build": :package,
        "hex.publish": :package,
        precommit: :test,
        "precommit.full": :test,
        ci: :test,
        quality: :test,
        plumbline: :test,
        "plumbline.ci": :test,
        "plumbline.climb": :test,
        "plumbline.challenge": :test,
        "plumbline.lock": :test,
        "plumbline.api.generate": :test,
        "test.distributed": :test,
        "test.cover": :test,
        "test.fast": :test,
        "test.full": :test,
        "lemieux.eval": :test,
        "lemieux.eval.bless": :test
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  # The scripted test hosts are matched by pattern. The regex lives here, not
  # in the module attribute above: a compiled regex in a module attribute is
  # an ArgumentError on older Elixir/OTP pairs, which hid Mix's own "requires
  # Elixir ~> 1.19" message behind a stack trace.
  defp coverage_ignored_modules, do: @coverage_ignored_modules ++ [~r/^LemieuxTest\./]

  defp plt_dir,
    do: "_build/plts/otp-#{System.otp_release()}-#{:erlang.phash2(:code.root_dir())}"

  # Hex checks dependency paths before building docs. Use the same Hex
  # requirement as consumers, without replacing the checkout's Git source
  # or changing the lock shared with lmx. Mix already separates build output
  # by environment. Remove these paths with the temporary ReqLLM pin.
  defp package_paths(:package),
    do: [deps_path: "_build/package/deps", lockfile: "_build/package/mix.lock"]

  defp package_paths(_env), do: []

  # Hex cannot publish a Git dependency. Keep the library's production
  # requirement usable by embedders while the checkout and standalone lmx
  # exercise the same pre-release revision. Remove both pins on the next
  # ReqLLM release with persistent reasoning.
  defp req_llm do
    if Mix.env() in [:prod, :package] do
      {:req_llm, "~> 1.32"}
    else
      {:req_llm,
       github: "agentjido/req_llm",
       ref: "ecffa7988c2373042c348f4b832ec600a808fbd6",
       override: true}
    end
  end

  defp deps do
    plumbline_envs = if @plumbline?, do: [:dev, :test], else: []

    [
      # The only provider seam there is. Every model call in this library goes
      # through req_llm; hand-rolled provider adapters are out of scope by
      # decision, so "add a provider" is an upstream concern rather than a
      # module in this tree.
      req_llm(),
      # Already in the tree through req_llm, and declared here because the MCP
      # client's HTTP transport calls it directly. Depending on a transitive
      # dependency works right up until the package that brought it swaps it
      # out.
      {:req, "~> 0.7"},
      # Only the binary A2A gRPC binding needs generated protobuf messages.
      # JSON-RPC, HTTP+JSON and the runtime work without a codec.
      {:protobuf, "~> 0.17.1", optional: true},
      # Agent Skills use YAML frontmatter. This is a direct runtime dependency
      # rather than an accidental ride through mix_audit: lmx reads SKILL.md in
      # production, where development-only transitive dependencies do not
      # exist, and a partial hand-written YAML parser would reject valid skills.
      {:yaml_elixir, "~> 2.12"},
      # Local shell output is model-controlled and can arrive much faster than
      # the tool consumer reads it. ExCmd keeps that path demand-driven instead
      # of letting an ordinary Port fill an unbounded BEAM mailbox. Its helper
      # executable is packaged in the standalone release's real `priv` tree.
      {:ex_cmd, "~> 0.18"},
      # Harness lifecycle telemetry is a public contract. req_llm already
      # brings this transitively, but calling it directly requires Lemieux to
      # declare it directly rather than relying on another package's tree.
      {:telemetry, "~> 1.3"},
      # Only the CLI install command talks to Hex. Embedded hosts use Mix.
      {:hex_core, "~> 0.22.0", optional: true},
      # The terminal UI, and `optional: true` is the whole of the argument.
      # This is a Rust NIF: it forces a native artifact, a supported triple
      # and a build-time download onto whoever depends on it, which is the
      # same category of imposition as a web or database dependency and is
      # ruled out for the same reason. Optional means this project resolves
      # it — the standalone `lmx` host and these tests get the real thing — while a host that
      # adds `{:lemieux, "~> 1.0"}` gets no NIF unless it asks by name.
      #
      # `Lemieux.TUI` is the only module that references it, nothing in the
      # core references `Lemieux.TUI`. The standalone host under `dist/lmx`
      # packages its NIF in a real release `priv` directory.
      {:ex_ratatui, "~> 0.21", optional: true},
      {:ascii, "~> 0.4.1", optional: true},
      {:plumbline, "== 0.9.0", only: plumbline_envs, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev, :test, :package], runtime: false},
      {:reach, "~> 2.8", only: [:dev, :test], runtime: false},
      # A passive ExUnit formatter, never part of an embedding host or lmx.
      # Reports need the same dependency in :dev that tests load in :test.
      {:temper, "~> 0.4.0", only: [:dev, :test], runtime: false},
      # Evaluation assertions belong to the development and test toolchain,
      # not the embedded runtime. The release-grade comparison policy remains
      # Lemieux code because Tribunal's single-suite threshold cannot express
      # hard safety gates or paired model/version regressions.
      {:tribunal, "~> 3.0", only: [:dev, :test], runtime: false},
      # :test is required, not a typo — CI runs with MIX_ENV=test, and a
      # :dev-only dep makes mix usage_rules.sync unavailable there.
      {:usage_rules, "~> 1.2", only: [:dev, :test], runtime: false}
    ]
  end

  # The terminal UI and the slash commands are some seventy modules no host
  # calls, and the module list used to show every one of them beside the
  # supported API, so a screen helper read like a contract. Now only the seams
  # a host or extension implements are listed, together with every module
  # their public types, specs and callbacks name: those are part of the seam's
  # contract, and a visible type naming a hidden module fails
  # `docs --warnings-as-errors`. Computing that closure from the compiled
  # typespecs, rather than listing it, keeps a refactor that moves a type
  # between modules from breaking the docs build. A guide that names an
  # internal module still shows it as code, just not as a link.
  @documented_interface_modules [
    Lemieux.TUI,
    Lemieux.TUI.Followup,
    Lemieux.TUI.Keys,
    Lemieux.TUI.Layout,
    Lemieux.TUI.Renderer,
    Lemieux.TUI.Status,
    Lemieux.TUI.Theme,
    Lemieux.Conversation,
    Lemieux.Conversation.Command
  ]

  # CI builds docs in :test; its scripted hosts are fixtures, not library APIs.
  defp documented_module?(module, _metadata),
    do: not String.starts_with?(inspect(module), "LemieuxTest.") and not hidden_module?(module)

  # Terms arrive as written in backticks: `Mod`, `Mod.fun/1`, `t:Mod.t/0`.
  defp internal_reference?(term) do
    case Regex.run(~r/^(?:[a-z]:)?((?:[A-Z][A-Za-z0-9_]*\.)*[A-Z][A-Za-z0-9_]*)/, term) do
      [_match, name] -> hidden_module?(Module.concat([name]))
      nil -> false
    end
  end

  defp hidden_module?(module),
    do: implementation_namespace?(module) and not MapSet.member?(documented_interface(), module)

  # Host internals and implementation submodules: hidden unless a visible
  # contract (a public type, spec or callback) names them. `lmx`'s own
  # command modules are a host, not an API; the support policy already says
  # "private CLI assembly" is not an extension surface.
  defp implementation_namespace?(module),
    do:
      String.match?(
        inspect(module),
        ~r/^Lemieux\.(TUI|Conversation|CLI|Tools\.Search|Tools\.ApplyPatch|Tools\.Edit|Tools\.AskUser)\.|^Lemieux\.A2A\.(JSONRPC|SSE|Journal)$/
      )

  # ExDoc calls the filter from many processes; the closure is computed once.
  defp documented_interface do
    key = {__MODULE__, :documented_interface}

    with nil <- :persistent_term.get(key, nil) do
      seams = MapSet.new(@documented_interface_modules)
      closure = expose(@documented_interface_modules, seams)
      :persistent_term.put(key, closure)
      closure
    end
  end

  defp expose([], visible), do: visible

  defp expose(frontier, visible) do
    named =
      frontier
      |> Enum.flat_map(&contract_modules/1)
      |> Enum.filter(&implementation_namespace?/1)
      |> Enum.reject(&MapSet.member?(visible, &1))
      |> Enum.uniq()

    expose(named, Enum.into(named, visible))
  end

  # Modules named by what ExDoc renders for `module`: public types, and the
  # specs and callbacks that are not `@doc false`.
  defp contract_modules(module) do
    hidden =
      case Code.fetch_docs(module) do
        {:docs_v1, _, _, _, _, _, docs} ->
          for {{kind, name, arity}, _, _, :hidden, _} <- docs, do: {kind, name, arity}

        _no_docs ->
          []
      end

    types =
      for {:type, {name, _, args} = type} <- fetched(Code.Typespec.fetch_types(module)),
          {:type, name, length(args)} not in hidden,
          do: type

    specs =
      for {{name, arity}, spec} <- fetched(Code.Typespec.fetch_specs(module)),
          {:function, name, arity} not in hidden,
          do: spec

    callbacks =
      for {_name_arity, callback} <- fetched(Code.Typespec.fetch_callbacks(module)), do: callback

    remote_types([types, specs, callbacks], [])
  end

  defp fetched({:ok, entries}), do: entries
  defp fetched(:error), do: []

  defp remote_types({:remote_type, _, [{:atom, _, module}, _name, args]}, acc),
    do: remote_types(args, [module | acc])

  defp remote_types(term, acc) when is_tuple(term),
    do: term |> Tuple.to_list() |> remote_types(acc)

  defp remote_types(term, acc) when is_list(term), do: Enum.reduce(term, acc, &remote_types/2)
  defp remote_types(_term, acc), do: acc

  defp docs do
    [
      main: "guides",
      filter_modules: &documented_module?/2,
      skip_code_autolink_to: &internal_reference?/1,
      assets: %{"docs/assets" => "docs/assets"},
      extra_section: "Guides",
      extras: [
        {"docs/index.md", filename: "guides", title: "Overview"},
        "docs/why-lemieux.md",
        "docs/getting-started.md",
        "docs/everyday.md",
        "docs/first-embedded-agent.md",
        "docs/reusable-agents.md",
        "docs/customization.md",
        "docs/first-extension.md",
        "docs/releases.md",
        "docs/desktop.md",
        "docs/cli.md",
        "docs/acp.md",
        "docs/jobs.md",
        "docs/watches.md",
        "docs/writers.md",
        "docs/repository-context.md",
        "docs/configuration.md",
        "docs/troubleshooting.md",
        "docs/embedding.md",
        "docs/transcript-compatibility.md",
        "docs/telemetry.md",
        "docs/extensions.md",
        "docs/extension-packages.md",
        "docs/extension-boundaries.md",
        "docs/agent-memory.md",
        "docs/memory-adoption.md",
        "docs/session-continuity.md",
        "docs/tool-contracts.md",
        "docs/hooks.md",
        "docs/compaction.md",
        "docs/workflows.md",
        "docs/subagents.md",
        {"docs/terminal-ui.md", title: "Customizing the terminal UI"},
        "docs/providers.md",
        "docs/ixway.md",
        "docs/mcp.md",
        "docs/web-tools.md",
        "docs/a2a.md",
        "docs/support.md",
        "docs/roadmap.md",
        "docs/agent-extensions.md",
        "docs/reflection.md",
        "docs/harness-learning.md",
        "docs/learning-qualification.md",
        "docs/benchmarking.md",
        "docs/evaluations.md",
        "docs/host-integration.md",
        "docs/acceptance.md",
        "README.md",
        "CONTRIBUTING.md",
        "SECURITY.md",
        "CHANGELOG.md",
        "LICENSE"
      ],
      groups_for_modules: [
        "Start here": [
          ~r/^Lemieux$/,
          ~r/^Lemieux\.(Supervisor|Session|Harness|Extension|Tool|Hooks|Store|Provider|Environment|Testing)$/,
          ~r/^Lemieux\.Providers\.(Scripted|ReqLLM)$/
        ],
        "Sessions and transcripts": [
          ~r/^Lemieux\.(Turn|Request|Usage|Reference|Entry|RequestSnapshot)$/,
          ~r/^Lemieux\.(Session|Clock|ID|JSON|Store|Transcript|Checkpoint)(\.|$)/
        ],
        "Harnesses and shipped extensions": [~r/^Lemieux\.(Extension|Extensions|Harness)(\.|$)/],
        "Hooks and policy": [~r/^Lemieux\.Hooks/],
        "Context and compaction": [
          ~r/^Lemieux\.(Context|Compaction|Messages|Prompt|RepositoryContext)(\.|$)/
        ],
        "Tools and environments": [
          ~r/^Lemieux\.(Tool|Tools|Environment|WebSearch|WebFetch|Background)/
        ],
        "Providers and routing": [
          ~r/^Lemieux\.(Provider|ProviderLimiter|Providers|ModelSpec|ModelCatalog|CodexPooler|Ixway)/
        ],
        "Subagents (delegation)": [~r/^Lemieux\.(Subagent|Progress)/],
        "MCP integration": [~r/^Lemieux\.MCP/],
        "Agent-to-agent (A2A)": [~r/^Lemieux\.A2A/],
        "Running Elixir": [~r/^Lemieux\.Eval/],
        Observability: [~r/^Lemieux\.(Telemetry|OpenTelemetry)/],
        "Terminal UI customization": [~r/^Lemieux\.(CLI|Conversation|TUI|Clipboard|Terminal)/],
        "Experimental: benchmarking and agent extensions": [
          ~r/^Lemieux\.(Benchmark|Agent)(\.|$)/
        ],
        "Experimental: feedback and harness learning": [
          ~r/^Lemieux\.(Learning|Evidence|Reflection|Feedback|Asset|Experiment|Contract)(\.|$)/
        ],
        "Mix tasks": [~r/^Mix\.Tasks\./]
      ],
      groups_for_extras: [
        "Start here": [
          "docs/index.md",
          "docs/why-lemieux.md",
          "docs/getting-started.md",
          "docs/everyday.md",
          "docs/first-embedded-agent.md",
          "docs/reusable-agents.md",
          "docs/customization.md",
          "docs/first-extension.md"
        ],
        "Using lmx": [
          "docs/jobs.md",
          "docs/watches.md",
          "docs/releases.md",
          "docs/desktop.md",
          "docs/cli.md",
          "docs/configuration.md",
          "docs/troubleshooting.md"
        ],
        "Embedding Lemieux": [
          "docs/writers.md",
          "docs/embedding.md",
          "docs/transcript-compatibility.md",
          "docs/telemetry.md"
        ],
        "Customizing Lemieux": [
          "docs/extensions.md",
          "docs/extension-packages.md",
          "docs/extension-boundaries.md",
          "docs/agent-memory.md",
          "docs/memory-adoption.md",
          "docs/session-continuity.md",
          "docs/tool-contracts.md",
          "docs/hooks.md",
          "docs/compaction.md",
          "docs/workflows.md",
          "docs/subagents.md",
          "docs/terminal-ui.md"
        ],
        Integrations: [
          "docs/providers.md",
          "docs/ixway.md",
          "docs/mcp.md",
          "docs/web-tools.md",
          "docs/a2a.md"
        ],
        "Support and roadmap": [
          "docs/support.md",
          "docs/roadmap.md"
        ],
        # Last before the project files: these are outside the stable public API, and a
        # newcomer browsing the sidebar should meet the supported surface first.
        "Experimental: learning and evaluation": [
          "docs/agent-extensions.md",
          "docs/reflection.md",
          "docs/harness-learning.md",
          "docs/learning-qualification.md",
          "docs/benchmarking.md",
          "docs/evaluations.md",
          "docs/host-integration.md",
          "docs/acceptance.md"
        ],
        Project: [
          "README.md",
          "CONTRIBUTING.md",
          "SECURITY.md",
          "CHANGELOG.md",
          "LICENSE"
        ]
      ],
      source_url: @source_url,
      # HexDocs' "view source" links point at the tag the package was built
      # from, not at a main branch that moves on after publishing.
      source_ref: System.get_env("LEMIEUX_DOCS_REF", "v#{@version}")
    ]
  end

  defp package do
    [
      files: [
        "lib",
        "priv/skills",
        # `lmx desktop install` copies the icon from here.
        "priv/desktop",
        "priv/a2ui",
        # Publish current guides; campaign artifacts stay outside the package.
        "docs/**/*.md",
        "VERSION",
        ".formatter.exs",
        "mix.exs",
        "README.md",
        "CHANGELOG.md",
        "CONTRIBUTING.md",
        "SECURITY.md",
        "LICENSE",
        "NOTICE"
      ],
      maintainers: ["Holden Oullette"],
      licenses: ["Apache-2.0"],
      links: %{
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md",
        "GitHub" => @source_url,
        "Security policy" => @source_url <> "/blob/main/SECURITY.md"
      }
    ]
  end

  # Plumbline 0.9 calls test directly with its own coverage tool, seed
  # and API exclusions. Keep the same serial instrumentation as test.cover
  # without changing ordinary tests or the exports from coverage shards.
  defp run_tests(args) do
    args =
      cond do
        Mix.Project.config()[:test_coverage][:plumbline] ->
          args ++ @coverage_flags

        Enum.any?(args, &(&1 in ~w(Plumbline.TestEvents Plumbline.TestEvents.All))) ->
          # Plumbline sets a CLI formatter in its separate contract VMs,
          # overriding test_helper.exs. Record those checks alongside the
          # full run without adding their cases to its coverage inventory.
          Application.put_env(
            :temper,
            :history_path,
            ".temper/history-{partition}-contracts.jsonl"
          )

          args ++ ["--formatter", "Temper.Formatter"]

        true ->
          args
      end

    Mix.Task.run("test", args)
  end

  defp verify_quality([]) do
    Code.require_file("scripts/quality.exs")
    Lemieux.Quality.verify_current!()
  end

  defp verify_quality(_args), do: Mix.raise("mix quality takes no arguments")

  # A release must check the tree as tagged. Only local precommit may
  # reformat sources or regenerate rules. A bare sync prompts and hangs CI.
  defp source_checks(mode, extra_checks \\ []) do
    format = if mode == :write, do: "format", else: "format --check-formatted"
    rules = if mode == :write, do: "usage_rules.sync --yes", else: "usage_rules.sync --check"

    # Plumbline checks formatting, unused dependencies and strict Credo on
    # the pinned toolchain. Only the local formatter actually rewrites files.
    lint =
      if @plumbline? do
        if mode == :write, do: ["format"], else: []
      else
        ["deps.unlock --check-unused", format, "credo --strict"]
      end

    build = [
      # The audits read mix.lock only and MUST precede compile. Compiling
      # drops the Hex archive from the code path for the rest of the alias.
      "hex.audit",
      "deps.audit",
      # A second deps.audit in this VM would silently do nothing.
      "cmd env MIX_ENV=test mix deps.audit --path dist/lmx",
      "deps.drift",
      "compile --warnings-as-errors"
    ]

    checks = [
      rules,
      # This forbids compile-connected references. Plumbline checks cycles.
      "xref graph --label compile-connected --fail-above 0",
      "docs --warnings-as-errors",
      # Without --raise the alias continued after a failure and ended
      # on the release host's green test result.
      "test --warnings-as-errors --raise",
      "temper.doctor",
      "temper.report"
    ]

    # Instrumentation changes timing. Always run both suites in separate
    # VMs so coverage also propagates exit-time failures. Plumbline runs
    # coverage and Dialyzer itself on the pinned toolchain.
    analysis = if @plumbline?, do: ["cmd mix quality"], else: ["cmd mix test.cover", "dialyzer"]

    # The preferred environment of this alias does not reach child Mix
    # processes. Without an explicit environment, a clean gate compiles
    # the host and its dependencies in dev and then rebuilds them in test.
    host =
      for task <- [
            "deps.get",
            "deps.unlock --check-unused",
            "hex.audit",
            "compile --warnings-as-errors",
            format,
            "test --warnings-as-errors"
          ] do
        "cmd --cd dist/lmx env MIX_ENV=test mix #{task}"
      end

    # Plumbline fingerprints files under test/ and examples/, including
    # the caches built by their nested Mix projects. Finish those builds
    # before measuring so the full gate leaves a current assessment.
    build ++ lint ++ checks ++ extra_checks ++ analysis ++ host
  end

  defp aliases do
    [
      test: &run_tests/1,
      quality: ["plumbline.ci", &verify_quality/1],
      precommit: source_checks(:write),
      ci: source_checks(:check),
      # Extend the local gate with the multi-node suite, the Hex
      # package consumer, every example project CI checks, and the Python
      # release helpers. It needs network access (audits and each example's
      # own deps.get) and python3, and it is slow; run it before a release or
      # when a change reaches the examples or the package boundary.
      "precommit.full":
        source_checks(:write, [
          # The ordinary suite has already run `test` in this VM.
          "cmd mix test.distributed",
          "cmd scripts/check_package.sh",
          "cmd python3 scripts/check_examples.py builder capture computer_use hello learned_skill_witness portable_procedure relations_memory research review security systemone_compaction verifier",
          "cmd python3 -m unittest discover -s test -p 'test_*.py'"
        ]),
      # The release host is a separate Mix project with its own lock, so a
      # bump here never reaches the binary on its own. Shared dependencies must
      # resolve identically so the release ships the versions the library tests.
      "deps.drift": "cmd elixir scripts/check_lock_drift.exs mix.lock dist/lmx/mix.lock",
      "test.distributed": [
        "cmd epmd -daemon",
        "test --only distributed --warnings-as-errors"
      ],
      # Shared by local gates and CI so instrumentation, warnings and
      # failure handling cannot quietly diverge. Do not combine it with the
      # ordinary suite in one VM: Mix runs `test` only once per invocation.
      # Instrumented cases share a coverage server and compete for the same
      # hosted CPU. Parallel coverage lost bounded optional learning work and
      # startup events at two different seeds, while ordinary and targeted runs
      # passed. Collect line coverage serially; test.fast retains the ordinary
      # concurrency and timing evidence. Neither assertions nor deadlines change.
      "test.cover": Enum.join(["test", "--cover" | @coverage_flags], " "),
      "test.fast": "test --warnings-as-errors --raise",
      # The distributed suite runs as a second `mix` process. Mix runs a task
      # once per invocation, so a second `test` in the same alias was silently
      # skipped: this alias used to run only the ordinary suite.
      "test.full": ["test.fast", "cmd mix test.distributed"]
    ]
  end
end
