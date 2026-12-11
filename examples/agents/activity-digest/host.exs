defmodule ActivityDigest do
  @moduledoc "A host prepares one five-minute window and publishes its saved digest."

  alias Lemieux.Agent.Definition
  alias Lemieux.Store

  @doc "Selects events at or after the supplied start and strictly before five minutes later."
  @spec prepare(start :: DateTime.t(), events :: [map()]) :: {:ok, String.t()} | {:error, atom()}
  def prepare(%DateTime{} = start, events) when is_list(events) do
    finish = DateTime.add(start, 300, :second)

    with {:ok, selected} <- select(events, start, finish, []) do
      {:ok,
       JSON.encode!(%{
         "window_start" => DateTime.to_iso8601(start),
         "window_end" => DateTime.to_iso8601(finish),
         "events" => selected
       })}
    end
  end

  def prepare(%DateTime{}, _events), do: {:error, :invalid_events}
  def prepare(_start, _events), do: {:error, :invalid_start}

  defp select([], _start, _finish, selected), do: {:ok, Enum.reverse(selected)}

  defp select([%{"at" => at, "message" => message} | rest], start, finish, selected)
       when is_binary(at) and is_binary(message) do
    with {:ok, time, _offset} <- DateTime.from_iso8601(at),
         true <- String.valid?(message) and String.trim(message) != "" do
      if DateTime.compare(time, start) != :lt and DateTime.compare(time, finish) == :lt do
        event = %{"at" => DateTime.to_iso8601(time), "message" => message}
        select(rest, start, finish, [event | selected])
      else
        select(rest, start, finish, selected)
      end
    else
      _invalid -> {:error, :invalid_event}
    end
  end

  defp select(_events, _start, _finish, _selected), do: {:error, :invalid_event}

  @doc "Publishes the saved report for an authorized session into the host's directory."
  @spec deliver(
          definition :: Definition.t(),
          store :: Store.t(),
          id :: String.t(),
          dir :: Path.t()
        ) ::
          {:ok, Path.t()} | {:error, term()}
  def deliver(definition, store, id, dir) do
    with {:ok, %{prompt: prompt, structured_result: %{"value" => value}}} <-
           Definition.read_result(definition, store, id),
         {:ok, %{"window_start" => start}} when is_binary(start) <- JSON.decode(prompt),
         {:ok, time, _offset} <- DateTime.from_iso8601(start),
         :ok <- File.mkdir_p(dir) do
      path = Path.join(dir, "digest-#{DateTime.to_unix(time, :microsecond)}.json")
      publish(path, JSON.encode!(value) <> "\n")
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :no_validated_digest}
    end
  end

  # Link a finished file into place so a second delivery can never observe a partial
  # digest or silently replace the first one. All writers use the same filesystem.
  defp publish(path, bytes) do
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, file} <- File.open(temporary, [:write, :binary, :sync, :exclusive]) do
      try do
        with :ok <- IO.binwrite(file, bytes) do
          case File.ln(temporary, path) do
            :ok -> {:ok, path}
            {:error, :eexist} -> compare_existing(path, bytes)
            error -> error
          end
        end
      after
        File.close(file)
        File.rm(temporary)
      end
    end
  end

  defp compare_existing(path, bytes) do
    case File.read(path) do
      {:ok, ^bytes} -> {:ok, path}
      {:ok, _different} -> {:error, :delivery_conflict}
      error -> error
    end
  end
end
