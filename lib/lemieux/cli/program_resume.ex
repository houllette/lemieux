defmodule Lemieux.CLI.ProgramResume do
  @moduledoc """
  The standalone CLI's [OSC 7577](https://www.superlogical.com/rex/docs/build/program-resume)
  reporter. The launch host knows which executable can reopen its store and
  which OS process owns the terminal. The UI supplies the displayed session
  only after hydration. A resume command is assembled from those selections
  afresh, so it can never replay an initial prompt.

  The standalone entry points take the terminal's token out of the environment
  before running the CLI. Only the report writer retains it. Embedding a
  runtime does not claim the caller's terminal.
  """

  alias Lemieux.CLI.Config

  @type launch :: {:release, Path.t()} | {:mix, Path.t()} | nil
  @type session_record :: {id :: String.t(), workspace :: Path.t() | nil} | :clear
  @type reporter :: (session_record() -> term())
  @type encoder :: ([String.t()] | :clear, Path.t() | nil -> term())

  @doc false
  @spec claim(launch :: launch(), pid :: String.t() | nil) :: keyword()
  def claim(launch, pid) do
    token = System.get_env("OSC7577_TOKEN")
    System.delete_env("OSC7577_TOKEN")

    if valid_token?(token) and match?({:unix, _}, :os.type()) and launch != nil and
         is_binary(pid) and Regex.match?(~r/\A[1-9][0-9]*\z/, pid) do
      write = fn argv, cwd ->
        bytes = sequence(argv, cwd, pid, System.system_time(:second), token)
        File.write("/dev/tty", bytes, [:append])
      end

      [resume_reporter: fn options -> reporter(launch, options, write) end]
    else
      []
    end
  end

  defp valid_token?(token) when is_binary(token) and byte_size(token) in 22..64,
    do: Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, token)

  defp valid_token?(_token), do: false

  @doc false
  @spec reporter(launch :: launch(), options :: Lemieux.CLI.Options.t(), encode :: encoder()) ::
          reporter()
  def reporter(launch, options, encode) do
    sessions = Path.expand(options.sessions_dir)

    case launch_flags(options.given) do
      {:ok, safety} ->
        flags = config_flags(options.config) ++ ["--sessions-dir", sessions] ++ safety

        fn
          :clear -> encode.(:clear, nil)
          {id, workspace} -> publish(launch, ["--resume", id | flags], workspace, encode)
        end

      :unsupported ->
        fn _record -> encode.(:clear, nil) end
    end
  end

  # Reopen the session as configured, without copying secrets, a prompt, or
  # arbitrary extension arguments into the terminal's saved state. Every CLI
  # option outside this allowlist disables automatic resume. Dropping it
  # silently could bring a restricted session back with broader permissions.
  @replaced [:config, :sessions_dir, :model, :prompt, :continue, :resume, :recall_key]
  @boolean_flags [
    :memory_search,
    :sandbox,
    :delegate,
    :elixir,
    :user_extensions,
    :web_fetch,
    :mouse
  ]
  @value_flags [
    :agent_memory,
    :memory_access,
    :memory_max_bytes,
    :memory_timeout_ms,
    :permission_mode,
    :max_turns,
    :max_requests,
    :time_limit,
    :max_cost_usd,
    :max_total_requests,
    :max_total_cost_usd
  ]

  defp launch_flags(given) do
    Enum.reduce_while(given, {:ok, []}, fn
      {key, _value}, acc when key in @replaced ->
        {:cont, acc}

      {:project_mcp, false}, {:ok, flags} ->
        {:cont, {:ok, ["--no-project-mcp" | flags]}}

      {key, value}, {:ok, flags} when key in @boolean_flags ->
        {:cont, {:ok, [flag(key, value) | flags]}}

      {key, value}, {:ok, flags} when key in @value_flags ->
        {:cont, {:ok, [flag(key, true), to_string(value) | flags]}}

      _unsupported, _acc ->
        {:halt, :unsupported}
    end)
  end

  defp flag(key, enabled),
    do: if(enabled, do: "--", else: "--no-") <> String.replace(Atom.to_string(key), "_", "-")

  # When the personal default file could not be created the CLI still launched.
  # An explicit "--config" for that nonexistent file would make restore fail.
  defp config_flags(config) do
    cond do
      path = Config.path(config) -> ["--config", Path.expand(path)]
      Config.personal?(config) -> []
      true -> ["--config", "none"]
    end
  end

  defp publish({:release, exe}, flags, workspace, encode) when is_binary(workspace),
    do: encode.([exe | flags], workspace)

  # Mix must run in the original project (root or dist/lmx). -C is lmx's
  # workspace, which may be a completely different checkout.
  defp publish({:mix, project}, flags, workspace, encode) when is_binary(workspace),
    do:
      if(Path.type(workspace) == :absolute,
        do: encode.(["mix", "lmx", "-C", workspace | flags], project),
        else: encode.(:clear, nil)
      )

  defp publish(_launch, _flags, _workspace, encode), do: encode.(:clear, nil)

  @doc false
  @spec sequence(
          argv :: [String.t()] | :clear,
          cwd :: Path.t() | nil,
          pid :: String.t(),
          time :: integer(),
          token :: String.t()
        ) :: binary()
  def sequence(argv, cwd, pid, time, token) do
    prefix = "pid=#{pid}:time=#{time}:"
    clear = fn -> signed(prefix <> "clear=1", token) end

    with [exe | _] <- argv,
         true <- length(argv) <= 64 and valid_executable?(exe) and Enum.all?(argv, &valid_text?/1),
         true <- is_nil(cwd) or (valid_text?(cwd) and Path.type(cwd) == :absolute),
         fields = "argv=" <> Enum.map_join(argv, ",", &Base.encode64/1),
         body = prefix <> fields <> if(cwd, do: ":cwd=" <> Base.encode64(cwd), else: ""),
         bytes when byte_size(bytes) <= 2048 <- signed(body, token) do
      bytes
    else
      _unrepresentable -> clear.()
    end
  end

  defp valid_executable?(exe) do
    valid_text?(exe) and exe != "" and
      (Path.type(exe) == :absolute or
         (not String.starts_with?(exe, "-") and not String.contains?(exe, ["/", "\\"])))
  end

  defp valid_text?(text),
    do:
      is_binary(text) and String.valid?(text) and
        not Regex.match?(~r/[\x00-\x1F\x7F-\x{9F}]/u, text)

  defp signed(body, token) do
    mac = :sha256 |> :crypto.hash([body, ":", token]) |> Base.encode16(case: :lower)
    "\e]7577;" <> body <> ":mac=" <> mac <> "\e\\"
  end
end
