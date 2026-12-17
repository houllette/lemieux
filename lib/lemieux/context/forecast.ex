defmodule Lemieux.Context.Forecast do
  @moduledoc """
  Forecasts the input of the *pending* request from a provider measurement.

  When the prepared request replays a measured prefix, the provider has
  already counted those tokens. Estimate just the added messages at the
  higher of the observed density and one token per four bytes. Retain the
  full previous count even when a request-local reminder has moved. That
  can overcount one reminder, but cannot make a large new reminder free.

  For a rewritten or legacy prefix, or a meter that stops growing, the
  byte floor still covers the whole request. After compaction there is no
  conversation measurement until the next answer. Hosts can override either
  estimate with an exact counter.
  """

  alias Lemieux.Context
  alias Lemieux.Entry
  alias Lemieux.Request
  alias Lemieux.RequestSnapshot

  @type t :: %{input_tokens: pos_integer(), source: :exact | :measured_delta | :bytes}

  @typedoc "Chronological entries or the session's native newest-first history."
  @type history :: [Entry.t()] | {:newest_first, [Entry.t()]}

  @doc "Forecasts input tokens for `request`, using an optional host counter."
  @spec input(Request.t(), history(), keyword()) :: t()
  def input(%Request{} = request, entries, opts \\ []) do
    case count(Keyword.get(opts, :counter), request) do
      {:ok, tokens} -> %{input_tokens: tokens, source: :exact}
      :unknown -> estimate(request, entries, opts[:measurement])
    end
  end

  defp count(nil, _request), do: :unknown

  defp count(counter, request) when is_function(counter, 1) do
    case counter.(request) do
      {:ok, tokens} when is_integer(tokens) and tokens > 0 -> {:ok, tokens}
      _unknown -> :unknown
    end
  rescue
    _error -> :unknown
  catch
    _kind, _reason -> :unknown
  end

  @doc """
  Recent reads and writes that the next request could read again.

  Only for comparing an optional summary with continuing. A cache can be
  evicted at any time, and hits still occupy the full context window.
  """
  @spec reusable_tokens(request :: Request.t(), entries :: history()) :: non_neg_integer()
  def reusable_tokens(request, entries) do
    with false <- request.context[:single_use] == true,
         %{reply: reply, current: current} = measurement <- last_measurement(entries),
         true <- current.cached + current.cache_write > 0,
         true <- DateTime.diff(DateTime.utc_now(), reply.at) in 0..299,
         true <- reusable?(reply.usage["prompt_cache"]),
         true <- matches?(request, measurement) do
      current.cached + current.cache_write
    else
      _ -> 0
    end
  end

  defp reusable?(%{"mode" => "off"}), do: false
  defp reusable?(%{"single_use" => true}), do: false
  defp reusable?(_receipt), do: true

  defp estimate(request, entries, measurement) do
    bytes = Request.input_bytes(request, measurement)

    case last_measurement(entries) do
      nil ->
        %{input_tokens: byte_floor(bytes), source: :bytes}

      measurement ->
        %{input_tokens: project(request, measurement, bytes), source: :measured_delta}
    end
  end

  defp project(request, %{snapshot: snapshot, tokens: tokens} = measurement, bytes) do
    old = snapshot["input_bytes"]
    scaled = div(bytes * tokens + old - 1, old)

    # When the observed density is higher, the projection already clears
    # the floor. Avoid hashing the history again in that common case.
    if (scaled < byte_floor(bytes) or Map.has_key?(snapshot, "prefix_bytes")) and
         matches?(request, measurement) do
      added = max(bytes - Map.get(snapshot, "prefix_bytes", old), 0)
      tokens + max(div(added * tokens + old - 1, old), div(added + 3, 4))
    else
      max(scaled, byte_floor(bytes))
    end
  end

  defp byte_floor(bytes), do: max(div(bytes + 3, 4), 1)

  defp matches?(request, %{growing?: true, snapshot: %{"prefix_sha256" => digest}, reply: reply}) do
    case Enum.split_while(request.entries, &(&1.id != reply.id)) do
      {prefix, [%Entry{type: :assistant} | _]} ->
        digest == RequestSnapshot.prefix_digest(%{request | entries: prefix})

      _ ->
        false
    end
  end

  defp matches?(_request, _measurement), do: false

  # Stop at the most recent conversation answer or compaction, even when
  # there is no usage. An intervening title or guidance has its own meter.
  defp last_measurement(entries) when is_list(entries),
    do: last_measurement({:newest_first, Enum.reverse(entries)})

  defp last_measurement({:newest_first, reversed}) do
    with {reply, current, tokens, history} <- latest_input(reversed),
         %{"request_id" => id} <- reply.usage,
         %Entry{payload: %{"input_bytes" => bytes} = snapshot} <-
           Enum.find(history, &(&1.type == :request and &1.payload["id"] == id)),
         true <- is_integer(bytes) and bytes > 0 and tokens > 0 do
      # A server can silently discard context or report only the new input.
      # Replaying a matching prefix does not make a stalled meter reliable.
      growing? =
        case latest_input(history) do
          {_, _, prior, _} -> tokens > prior
          nil -> true
        end

      %{snapshot: snapshot, reply: reply, tokens: tokens, current: current, growing?: growing?}
    else
      _ -> nil
    end
  end

  defp latest_input(reversed) do
    with [%Entry{type: :assistant, usage: usage} = reply | history] <-
           Enum.drop_while(reversed, &(&1.type not in [:assistant, :compaction])),
         true <- is_map(usage) and reply.payload["partial"] != true,
         %Context{measured?: true, current: current} <- Context.with_usage(%Context{}, usage) do
      {reply, current, current.input + current.cached + current.cache_write, history}
    else
      _ -> nil
    end
  end
end
