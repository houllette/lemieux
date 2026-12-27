defmodule Lemieux.CLI.ACP do
  @moduledoc """
  The stdio ACP host. Standard output contains only newline-delimited JSON-RPC.

  The connection owns its sessions. EOF cancels active work and releases
  transcript locks; an editor disconnect must not leave an invisible agent
  spending. The server uses the same public session API and CLI authority as
  the terminal host, rather than introducing a second agent loop.
  """

  alias Lemieux.CLI.ACP.Server
  alias Lemieux.CLI.ACP.Setup
  alias Lemieux.CLI.Options

  @max_line 1_048_576

  @doc "Runs the ACP connection until its input closes."
  @spec main(argv :: [String.t()], opts :: keyword()) :: :ok | {:error, integer()}
  def main(argv, opts) do
    case Options.parse(argv, command: :acp) do
      {:ok, %{argv: ["setup"]} = options} -> Setup.run(options, opts)
      {:ok, %{argv: []} = options} -> serve(options, argv, opts)
      {:ok, _options} -> error("acp takes no positional arguments")
      {:error, reason} -> error(inspect(reason))
    end
  end

  @doc false
  @spec read_frames(
          read_chunk :: (-> binary() | :eof | {:error, term()}),
          emit_line :: (binary() -> term()),
          max_line :: pos_integer()
        ) :: :ok | {:error, :oversized | :io}
  def read_frames(read_chunk, emit_line, max_line \\ @max_line)
      when is_function(read_chunk, 0) and is_function(emit_line, 1) and
             is_integer(max_line) and max_line > 0 do
    read_loop(read_chunk, emit_line, max_line, {[], 0})
  end

  defp serve(options, argv, opts) do
    case Server.start_link(options: options, argv: argv, host: opts, emit: &emit/1) do
      {:ok, server} ->
        try do
          case read_frames(fn -> IO.read(:stdio, 1) end, &Server.receive_line(server, &1)) do
            :ok -> :ok
            {:error, :oversized} -> error("ACP frame exceeds 1 MiB")
            {:error, :io} -> {:error, 1}
          end
        after
          GenServer.stop(server)
        end

      {:error, reason} ->
        error(inspect(reason))
    end
  end

  defp emit(packet), do: IO.puts(JSON.encode!(packet))

  # Bounded incremental reads avoid allocating an arbitrary-length line before
  # checking its size, while accumulating iodata chunks in O(N) time instead of
  # copying the line prefix on every byte. Partial frames are discarded at EOF.
  defp read_loop(read_chunk, emit_line, max_line, acc) do
    case read_chunk.() do
      :eof ->
        :ok

      {:error, _reason} ->
        {:error, :io}

      bytes when is_binary(bytes) ->
        case consume(bytes, acc, emit_line, max_line) do
          {:ok, next_acc} -> read_loop(read_chunk, emit_line, max_line, next_acc)
          {:error, :oversized} -> {:error, :oversized}
        end
    end
  end

  defp consume("", acc, _emit_line, _max_line), do: {:ok, acc}

  defp consume(bytes, {chunks_rev, byte_len}, emit_line, max_line) do
    case :binary.split(bytes, "\n") do
      [head, rest] ->
        if byte_len + byte_size(head) <= max_line do
          line = IO.iodata_to_binary(Enum.reverse([head | chunks_rev]))
          emit_line.(line)
          consume(rest, {[], 0}, emit_line, max_line)
        else
          {:error, :oversized}
        end

      [chunk] ->
        next_len = byte_len + byte_size(chunk)

        if next_len <= max_line do
          {:ok, {[chunk | chunks_rev], next_len}}
        else
          {:error, :oversized}
        end
    end
  end

  defp error(message) do
    IO.puts(:stderr, "lmx: #{message}")
    {:error, 1}
  end
end
