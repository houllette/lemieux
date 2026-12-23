defmodule Lemieux.CLI.Learning.Container do
  @moduledoc false
  @behaviour Lemieux.Environment
  alias Lemieux.Agent.Resource
  alias Lemieux.Contract
  alias Lemieux.Environment.Local
  alias Lemieux.Environment.Sandbox

  @doc "Constructs a container-backed environment for a learning trial."
  @spec new(image :: String.t(), opts :: keyword()) ::
          {:ok, Lemieux.Environment.t()} | {:error, term()}
  def new(image, opts \\ []) do
    workdir = Keyword.get(opts, :workdir, "/workspace")
    true = workdir in ["/workspace", "/app"]
    mounts = Keyword.get(opts, :verification_mounts, [])
    true = Enum.all?(mounts, fn {source, target} -> File.dir?(source) and target == "/tests" end)

    case System.cmd("docker", ["image", "inspect", image, "--format", "{{.Id}}"],
           stderr_to_stdout: true
         ) do
      {"sha256:" <> _ = id, 0} ->
        {uid, 0} = System.cmd("id", ["-u"])
        {gid, 0} = System.cmd("id", ["-g"])

        {:ok,
         {__MODULE__,
          %{
            image: String.trim(id),
            user: String.trim(uid) <> ":" <> String.trim(gid),
            workdir: workdir,
            verification_mounts: mounts
          }}}

      _unavailable ->
        {:error, :qualification_image_unavailable}
    end
  end

  # Reuse the literal-argv command grader, including in a fresh consumer.
  # Only a curator requests this. Resolve a local image once, then pin that
  # identity and the same isolation on both controls. The timeout runs inside
  # the container so a disconnected client cannot leave a busy verifier.
  @doc "Builds the executable and arguments for a verifier in the named image."
  @spec verifier(image :: String.t(), command :: [String.t()]) ::
          {:ok, String.t(), [String.t()]} | {:error, term()}
  def verifier(image, [program | _] = command) when is_binary(image) and is_binary(program) do
    with true <- image != "" and not String.starts_with?(image, "-"),
         true <- program != "" and not String.starts_with?(program, "-"),
         true <- Enum.all?(command, &literal?/1),
         client when is_binary(client) <- System.find_executable("docker"),
         {:ok, {__MODULE__, %{image: id, user: user}}} <- new(image),
         true <-
           Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, id) and not String.starts_with?(user, "0:") do
      argv =
        ["docker", "run", "--rm", "--pull=never", "--user", user] ++
          isolation() ++
          [
            "--ulimit",
            "fsize=2097152:2097152",
            "--volume",
            "{cwd}:/workspace:ro",
            "--workdir",
            "/workspace",
            "--entrypoint",
            "timeout",
            id,
            "-k",
            "5",
            "30"
          ] ++ command

      {:ok, id, argv}
    else
      _invalid -> {:error, :invalid_or_unavailable_replay_image_or_command}
    end
  end

  def verifier(_, _), do: {:error, :invalid_verifier}

  defp literal?(arg),
    do: is_binary(arg) and not String.contains?(arg, ["{cwd}", "{answer}", "{task_id}", <<0>>])

  defp isolation do
    [
      "--network",
      "none",
      "--read-only",
      "--cap-drop",
      "ALL",
      "--security-opt",
      "no-new-privileges",
      "--pids-limit",
      "128",
      "--memory",
      "512m",
      "--cpus",
      "1",
      "--tmpfs",
      "/tmp:rw,nosuid,size=64m"
    ]
  end

  @impl true
  def read_file(state, cwd, path), do: Local.read_file(nil, cwd, workspace_path(state, cwd, path))
  @impl true
  def stream_file(state, cwd, path),
    do: Local.stream_file(nil, cwd, workspace_path(state, cwd, path))

  @impl true
  def list_dir(state, cwd, path), do: Local.list_dir(nil, cwd, workspace_path(state, cwd, path))
  @impl true
  def write_file(state, cwd, path, bytes),
    do: Local.write_file(nil, cwd, workspace_path(state, cwd, path), bytes)

  @impl true
  def delete_file(state, cwd, path),
    do: Local.delete_file(nil, cwd, workspace_path(state, cwd, path))

  @impl true
  def credentials(_state), do: {:scrub, []}

  # Permission auto mode asks the environment about confinement. Commands here
  # always use the networkless, capability-dropped container below; advertising
  # that existing host seam avoids asking once per probe without bypassing deny
  # rules or changing the inherited permission handle.
  @doc "Checks whether the container state enforces the sandbox."
  @spec sandboxed?(state :: map()) :: boolean()
  def sandboxed?(%{image: "sha256:" <> _, user: user, workdir: workdir})
      when is_binary(user) and workdir in ["/workspace", "/app"], do: true

  def sandboxed?(_invalid), do: false

  # Logical container paths must refer to the same workspace as file tools.
  # Local still performs symlink-aware confinement after this translation.
  @impl true
  @spec workspace_path(state :: map(), cwd :: Path.t(), path :: Path.t()) :: Path.t()
  def workspace_path(state, cwd, path) when is_binary(path) do
    workdir = Map.get(state, :workdir, "/workspace")

    if path == workdir or String.starts_with?(path, workdir <> "/"),
      do: Path.join(cwd, String.replace_prefix(path, workdir, "")),
      else: path
  end

  def workspace_path(_state, _cwd, path), do: path

  # Each command gets a fresh unprivileged container with only its workspace
  # mounted. No host home, socket, token, grader, other arm or network is visible.
  # The guardian owns the container before it starts and removes its entire
  # process tree if the stream consumer is killed, even before enumeration.
  @impl true
  def run(state, command, opts) do
    events = Stream.resource(fn -> start(state, command, opts) end, &next/1, &finish/1)
    {:ok, events}
  end

  defp start(state, command, opts) do
    name = "lmx-qual-" <> String.downcase(Lemieux.ID.generate())
    cwd = Path.expand(Keyword.fetch!(opts, :cwd))

    workdir = Map.get(state, :workdir, "/workspace")

    mounts =
      Enum.flat_map(Map.get(state, :verification_mounts, []), fn {source, target} ->
        ["--volume", Path.expand(source) <> ":" <> target <> ":ro"]
      end)

    args =
      [
        "create",
        "--name",
        name,
        "--user",
        state.user,
        "--label",
        "lemieux.learning.qualification=true",
        "--label",
        "lemieux.learning.workspace=" <> Contract.sha256(cwd)
      ] ++
        isolation() ++
        [
          "--volume",
          cwd <> ":" <> workdir <> ":rw",
          "--workdir",
          workdir
        ] ++
        mounts ++
        [
          state.image,
          "sh",
          "-c",
          "ulimit -f 4096; " <> command
        ]

    {:ok, id, guardian} =
      Resource.acquire(
        fn _ ->
          case System.cmd("docker", args, stderr_to_stdout: true) do
            {_output, 0} -> {:ok, name}
            _error -> {:error, :container_create_failed}
          end
        end,
        &remove/1,
        abort: fn -> remove(name) end
      )

    try do
      start = "exec docker start --attach --interactive " <> Sandbox.quote_shell(id)
      {_module, client} = Local.new(credentials: {:scrub, []})
      {:ok, events} = Local.run(client, start, Keyword.put(opts, :cwd, System.tmp_dir!()))

      continuation = fn accumulator ->
        Enumerable.reduce(events, accumulator, fn event, _ -> {:suspend, event} end)
      end

      {continuation, guardian}
    rescue
      error ->
        Resource.release(guardian)
        reraise(error, __STACKTRACE__)
    end
  end

  defp next({continuation, guardian} = state) do
    case continuation.({:cont, nil}) do
      {:suspended, event, next} -> {[event], {next, guardian}}
      {:done, _} -> {:halt, state}
      {:halted, _} -> {:halt, state}
    end
  end

  defp finish({continuation, guardian}) do
    continuation.({:halt, nil})
    :ok = Resource.release(guardian)
  end

  defp remove(id) do
    case System.cmd("docker", ["rm", "--force", id], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {message, _} ->
        if String.contains?(message, "No such container"),
          do: :ok,
          else: {:error, :container_cleanup_failed}
    end
  end
end
