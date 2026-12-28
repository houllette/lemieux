defmodule Lemieux.CLI.Browser do
  @moduledoc false

  alias Lemieux.CLI.Browser.Doctor
  alias Lemieux.CLI.Browser.Install
  alias Lemieux.CLI.Browser.Settings
  alias Lemieux.CLI.Errors
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.CLI.Runtime.Environment
  alias Lemieux.CLI.Runtime.Recipe
  alias Lemieux.CLI.Sanitize
  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Local
  alias Lemieux.Extensions.Browser.Policy

  @doc "Runs the browser subcommand without starting a model session."
  @spec run(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, pos_integer()}
  def run(argv, opts) do
    case Options.parse(argv, command: :browser) do
      {:ok, options} -> dispatch(options.argv, options, opts)
      {:error, message} -> error(message, 2)
    end
  end

  defp dispatch(["status"], options, _) do
    settings = Settings.options(options)
    engine = settings[:engine]

    {path, integrity} = executable(engine, settings)
    enabled = Settings.enabled?(options)

    report = %{
      "engine" => Atom.to_string(engine),
      "enabled" => enabled,
      "auto_install" => enabled and not is_nil(settings[:provision]),
      "executable" => path,
      "integrity" => integrity,
      "origins" => Policy.describe(settings[:origins]),
      "input" => enabled and settings[:input],
      "render" => enabled and settings[:render],
      "blood_pin" => Install.version(),
      "platform" => Install.target()
    }

    if options.given[:json], do: json(report), else: status(report)
    :ok
  end

  defp dispatch(["install", "blood"], options, _) do
    case Install.install(options.host.state_dir) do
      {:ok, path} ->
        IO.puts(Sanitize.text("Verified Blood #{Install.version()} at #{path}"))
        :ok

      {:error, reason} ->
        error(reason, 1)
    end
  end

  defp dispatch([command | args], options, opts) when command in ["doctor", "verify"] do
    with :ok <- enabled(options),
         {:ok, plan} <- plan(command, args, opts),
         {:ok, context} <- context(options, opts) do
      settings = Settings.options(options, opts)

      case plan do
        :doctor -> Doctor.run(settings, context)
        _ -> Browser.verify(plan, settings, context)
      end
      |> finish()
    else
      {:error, message} -> error(message, 2)
    end
  end

  defp dispatch(_, _, _),
    do: error("use lmx browser status, install blood, doctor or verify FILE", 2)

  defp executable(engine, settings) do
    case Local.resolve(engine, settings[:executable], settings[:sha256]) do
      {:ok, path} -> {path, if(settings[:sha256], do: "verified", else: "unpinned")}
      {:error, :unexpected_build} -> {nil, "mismatch"}
      _ -> {nil, "missing"}
    end
  end

  defp enabled(options) do
    if Settings.enabled?(options),
      do: :ok,
      else: {:error, "browser extension is disabled"}
  end

  defp status(report) do
    hint =
      cond do
        report["integrity"] == "mismatch" ->
          "digest mismatch, check the managed installation"

        report["auto_install"] ->
          "installs on first authorized use"

        report["engine"] == "blood" ->
          "lmx browser install blood or set --browser-executable PATH"

        true ->
          "set --browser-executable PATH"
      end

    lines = [
      "Browser #{report["engine"]} (#{if report["enabled"], do: "enabled", else: "off"})",
      "Executable  " <> (report["executable"] || hint),
      "Integrity   " <> report["integrity"],
      "Blood pin   #{report["blood_pin"]} (#{report["platform"] || "unsupported platform"})",
      "Origins     " <> Policy.label(report["origins"]),
      "Input       #{report["input"]}",
      "Web render  #{report["render"]}",
      "Run lmx browser doctor to check the actual build against a local page."
    ]

    IO.puts(Sanitize.text(Enum.join(lines, "\n")))
  end

  defp plan("doctor", [], _opts), do: {:ok, :doctor}

  defp plan("verify", [path], opts) do
    file = Path.expand(path, Keyword.get_lazy(opts, :cwd, &File.cwd!/0))

    with {:ok, %{type: :regular, size: size}} when size <= 65_536 <- File.stat(file),
         {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= 65_536 <-
           File.open(file, [:read, :binary], &IO.binread(&1, 65_537)),
         {:ok, plan} when is_map(plan) <- JSON.decode(bytes) do
      {:ok, plan}
    else
      _ -> {:error, "expected a readable browser plan JSON file no larger than 64 KiB"}
    end
  end

  defp plan(_, _, _), do: {:error, "use lmx browser doctor or verify FILE"}

  defp context(options, opts) do
    with {:ok, supervisor} <- Runtime.mount(opts),
         {:ok, permissions} <- Runtime.permissions(options, opts),
         {:ok, env} <-
           Environment.build(
             options,
             Keyword.put(opts, :permissions, permissions),
             Runtime.store(options, opts)
           ),
         base = %{
           supervisor: supervisor,
           cwd: Keyword.get_lazy(opts, :cwd, &File.cwd!/0),
           environment: env,
           permissions: permissions,
           interactive?: false,
           credentials: Runtime.credential_policy(options, opts)
         },
         {:ok, harness} <- Recipe.browser_policy(options, opts, base) do
      {:ok, Map.put(base, :hooks, harness.hooks || [])}
    end
  end

  defp finish({:ok, report}), do: json(report)

  defp finish({:error, %{"status" => status} = report}) do
    json(report)
    {:error, if(status == "invalid", do: 2, else: 1)}
  end

  defp finish({:error, message}), do: error(message, 1)

  defp json(report), do: report |> JSON.encode!() |> Sanitize.json() |> IO.puts()

  defp error(reason, status) do
    message = if is_binary(reason), do: reason, else: Errors.describe(reason)
    IO.puts(:stderr, Sanitize.text("lmx browser: " <> message))
    {:error, status}
  end
end
