defmodule Lemieux.Subagent.Group.Result do
  @moduledoc "The ordered, all-settled result of one delegated fan-out."

  alias Lemieux.Subagent.Result
  alias Lemieux.Usage

  @type status :: :ok | :partial | :failed | :cancelled | :timeout
  @type t :: %__MODULE__{
          group_id: String.t(),
          parent_id: String.t(),
          status: status(),
          results: [Result.t()],
          review: map(),
          usage: map()
        }

  @enforce_keys [:group_id, :parent_id, :status, :results, :usage]
  defstruct [:group_id, :parent_id, :status, :results, :usage, review: %{}]

  @doc "Builds an aggregate without discarding failed siblings or input ordering."
  @spec new(group_id :: String.t(), parent_id :: String.t(), results :: [Result.t()]) :: t()
  def new(group_id, parent_id, results) when is_list(results) do
    %__MODULE__{
      group_id: group_id,
      parent_id: parent_id,
      status: status(results),
      results: results,
      usage: usage(results)
    }
  end

  @doc "Converts an aggregate to a durable JSON-shaped payload."
  @spec to_map(result :: t()) :: map()
  def to_map(%__MODULE__{} = result) do
    %{
      "group_id" => result.group_id,
      "parent_id" => result.parent_id,
      "status" => Atom.to_string(result.status),
      "results" => Enum.map(result.results, &Result.to_map/1),
      "review" => result.review,
      "usage" => result.usage
    }
  end

  @doc "Reconstructs a persisted all-settled aggregate."
  @spec from_map(map()) :: {:ok, t()} | {:error, term()}
  def from_map(
        %{
          "group_id" => group_id,
          "parent_id" => parent_id,
          "status" => status,
          "results" => results,
          "usage" => usage
        } = map
      )
      when is_list(results) and is_map(usage) do
    with {:ok, status} <- persisted_status(status),
         :ok <- validate_review(Map.get(map, "review", %{})),
         {:ok, results} <- persisted_results(results) do
      {:ok,
       %__MODULE__{
         group_id: group_id,
         parent_id: parent_id,
         status: status,
         results: results,
         review: Map.get(map, "review", %{}),
         usage: usage
       }}
    end
  end

  def from_map(_map), do: {:error, :invalid_persisted_group_result}

  defp validate_review(review) when is_map(review), do: :ok
  defp validate_review(_), do: {:error, :invalid_review}

  @default_budget 120_000
  @clip_note " … [clipped by lemieux. See the child transcript for the full answer.]"

  @doc """
  Renders one bounded JSON document for the parent.

  The limit applies after escaping text and adding clipping notices. Shorten
  the longest answers first. If the metadata alone is too large, keep whole
  findings and transcript references, then fall back to a group summary.
  Even a one-byte limit yields valid JSON (the number zero). This changes
  only the tool view. The complete envelopes remain available for replay.
  """
  @spec render(result :: t(), max_bytes :: pos_integer(), error :: String.t() | nil) :: String.t()
  def render(%__MODULE__{} = result, max_bytes \\ @default_budget, error \\ nil)
      when is_integer(max_bytes) and max_bytes > 0 do
    document = to_map(result)
    document = if error, do: Map.put(document, "error", error), else: document

    encode(document, max_bytes) ||
      shorten(document, max_bytes) ||
      compact(document, max_bytes) ||
      summary(document, max_bytes)
  end

  defp encode(document, budget) do
    encoded = JSON.encode!(document)
    if byte_size(encoded) <= budget, do: encoded
  end

  # A claim can consume the whole budget even when every answer is empty.
  # Search a bounded range measured on the final JSON, with no retry loop
  # proportional to the size of a field that cannot shrink.
  defp shorten(document, budget) do
    longest =
      document["results"] |> Enum.map(&byte_size(&1["answer"] || "")) |> Enum.max(fn -> 0 end)

    fit(0, min(longest, budget), nil, fn limit ->
      document
      |> Map.update!("results", &Enum.map(&1, fn child -> clip_answer(child, limit) end))
      |> encode(budget)
    end)
  end

  defp fit(low, high, best, _render) when low > high, do: best

  defp fit(low, high, best, render) do
    mid = div(low + high, 2)

    case render.(mid) do
      nil -> fit(low, mid - 1, best, render)
      encoded -> fit(mid + 1, high, encoded, render)
    end
  end

  defp clip_answer(%{"answer" => answer} = child, limit)
       when is_binary(answer) and byte_size(answer) > limit do
    prefix = String.byte_slice(answer, 0, limit)

    note =
      "#{byte_size(answer) - byte_size(prefix)} bytes of the answer were clipped to fit the parent's tool result"

    child
    |> Map.put("answer", prefix <> @clip_note)
    |> Map.update!("uncertainties", &(&1 ++ [note]))
  end

  defp clip_answer(child, _limit), do: child

  defp compact(document, budget) do
    results = document["results"]
    limit = min(512, div(budget, max(length(results), 1) * 4))

    children =
      Enum.map(results, fn child ->
        child
        |> Map.take(
          ~w(child_id definition_id transcript_id status stop_reason format answer findings model route)
        )
        |> Map.put("evidence_status", get_in(child, ["evidence", "status"]))
        |> Map.put("acceptance_status", get_in(child, ["acceptance", "status"]))
        |> Map.merge(%{
          "clipped" => true,
          "uncertainties" => ["Some details are only in the child transcript."]
        })
        |> clip_answer(limit)
      end)

    fit(0, 64, nil, fn count ->
      kept =
        Enum.map(
          children,
          &Map.update!(&1, "findings", fn findings -> Enum.take(findings, count) end)
        )

      document
      |> Map.take(~w(group_id status error))
      |> Map.put("results", kept)
      |> encode(budget)
    end)
  end

  defp summary(document, budget) do
    children = Enum.map(document["results"], &Map.take(&1, ~w(transcript_id status)))
    view = document |> Map.take(~w(group_id status)) |> Map.put("clipped", true)

    encode(Map.put(view, "results", children), budget) ||
      encode(view, budget) ||
      encode(Map.take(view, ["status"]), budget) ||
      if(budget >= 2, do: "{}", else: "0")
  end

  defp status([]), do: :failed

  defp status(results) do
    statuses = Enum.map(results, & &1.status)

    cond do
      Enum.all?(statuses, &(&1 == :ok)) -> :ok
      Enum.all?(statuses, &(&1 == :cancelled)) -> :cancelled
      Enum.all?(statuses, &(&1 == :timeout)) -> :timeout
      Enum.any?(statuses, &(&1 == :ok)) -> :partial
      true -> :failed
    end
  end

  defp usage(results) do
    requests = Enum.map(results, & &1.usage["requests"])
    count = if Enum.all?(requests, &is_integer/1), do: Enum.sum(requests)
    results |> Enum.map(& &1.usage) |> Usage.sum() |> Map.put("requests", count)
  end

  defp persisted_results(results) do
    Enum.reduce_while(results, {:ok, []}, fn result, {:ok, acc} ->
      case Result.from_map(result) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end)
  end

  defp persisted_status("ok"), do: {:ok, :ok}
  defp persisted_status("partial"), do: {:ok, :partial}
  defp persisted_status("failed"), do: {:ok, :failed}
  defp persisted_status("cancelled"), do: {:ok, :cancelled}
  defp persisted_status("timeout"), do: {:ok, :timeout}
  defp persisted_status(status), do: {:error, {:unknown_group_status, status}}
end
