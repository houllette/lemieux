defmodule Lemieux.CLI.RexTab do
  @moduledoc """
  Names the single-pane Rex tab that owns a local interactive screen.

  The session snapshot is resolved from the full pane ID on every update.
  The worker adopts Rex's generated label once and remembers the session,
  window and last successful write. It retires on any mismatch or failure.
  Rex has no conditional rename, so a change made between the snapshot and
  the write can still race. Closing the screen leaves the saved label alone.
  """

  alias Lemieux.Environment.Inherited
  alias Lemieux.Environment.Local.ExCmd

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @type reporter :: (String.t() | nil, String.t(), Path.t() | nil -> term())

  @doc false
  @spec block(env :: map()) :: String.t() | nil
  def block(%{"TERM_PROGRAM" => other}) when other not in [nil, "", "rex"], do: nil

  def block(%{"REX_BLOCK" => "block:" <> uuid = block} = env) do
    if Regex.match?(@uuid, uuid) and Enum.all?(~w(TMUX STY ZELLIJ), &(env[&1] in [nil, ""])),
      do: block
  end

  def block(_env), do: nil

  @doc false
  @spec with_reporter(
          supervisor :: Supervisor.supervisor(),
          block :: String.t() | nil,
          screen :: (reporter() | nil -> result),
          run :: ([String.t()] -> {:ok, binary()} | :error)
        ) :: result
        when result: term()
  def with_reporter(supervisor, block, screen, run \\ &run/1)
  def with_reporter(_supervisor, nil, screen, _run), do: screen.(nil)

  def with_reporter(supervisor, block, screen, run) do
    case Task.Supervisor.start_child(supervisor, fn -> watch(block, nil, run) end) do
      {:ok, worker} ->
        try do
          screen.(fn caption, name, cwd -> send(worker, {:title, caption, name, cwd}) end)
        after
          Task.Supervisor.terminate_child(supervisor, worker)
        end

      {:error, _reason} ->
        screen.(nil)
    end
  end

  defp watch(block, previous, run) do
    receive do
      {:title, caption, name, cwd} ->
        with label when label != "" <- clean(caption || project_name(name, cwd)),
             {:ok, session, window, current} <- owning_tab(block, run),
             true <- owned?(previous, session, window, current),
             {:ok, _} <- run.(["window", "rename", "-s", session, "--", window, label]) do
          watch(block, {session, window, label}, run)
        end
    end
  end

  defp owning_tab(block, run) do
    with {:ok, json} <- run.(["session", "inspect", block, "--json"]),
         {:ok, %{"session_id" => "session:" <> session_id = session, "windows" => windows}}
         when is_list(windows) <- JSON.decode(json),
         true <- Regex.match?(@uuid, session_id),
         %{"window_id" => "window:" <> window_id = window, "label" => label} <-
           Enum.find(windows, &single_pane?(&1, block)),
         true <- Regex.match?(@uuid, window_id) do
      {:ok, session, window, label}
    else
      _unverified -> :error
    end
  end

  defp single_pane?(
         %{
           "layers" => [
             %{
               "kind" => "tiled",
               "layout" => %{"block_id" => block},
               "blocks" => [%{"block_id" => block}]
             }
           ]
         },
         block
       ),
       do: true

  defp single_pane?(_window, _block), do: false

  defp owned?(nil, _session, window, label), do: label == "Window " <> String.slice(window, -8, 8)
  defp owned?(previous, session, window, label), do: previous == {session, window, label}

  defp project_name(name, cwd) when is_binary(cwd) and cwd != "" do
    project = cwd |> Path.basename() |> limit(40)
    project <> " · " <> name
  end

  defp project_name(name, _cwd), do: name

  defp clean(label) do
    label
    |> String.replace_invalid("?")
    |> String.replace(~r/\p{Cc}/u, "?")
    |> String.trim()
    |> limit(128)
    |> String.trim_trailing()
  end

  # Rex counts Unicode code points, including combining marks.
  defp limit(text, count), do: text |> String.codepoints() |> Enum.take(count) |> Enum.join()

  defp run(args) do
    with rex when is_binary(rex) <- Inherited.find_executable("rex"),
         {:ok, cwd} <- File.cwd(),
         {:ok, events} <-
           ExCmd.run([rex, "--autostart=false", "--timeout=1s" | args],
             cwd: cwd,
             timeout_ms: 2_000,
             max_output_bytes: 512_000
           ) do
      Enum.reduce(events, [], fn
        {:data, bytes}, chunks -> [chunks, bytes]
        {:exit_status, 0}, chunks -> {:ok, IO.iodata_to_binary(chunks)}
        _failure, _chunks -> :error
      end)
    else
      _unavailable -> :error
    end
  end
end
