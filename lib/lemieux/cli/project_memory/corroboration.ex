defmodule Lemieux.CLI.ProjectMemory.Corroboration do
  @moduledoc false

  alias Lemieux.CLI.ProjectMemory.{Encoder, Ranking, Snapshot}

  # A tag and digest identify weights, never a policy qualified for
  # dispatch. The stock CLI supplies no verifier. A qualification host
  # may test one alongside its own encoder. It can only check the leading
  # source, never supply a new pin, skip a grant or choose another row.
  @doc "Checks whether the encoder and digest qualify for corroboration."
  @spec enabled?(encoder :: Encoder.t(), digest :: binary()) :: boolean()
  def enabled?(%{mode: "auto", verifier: module} = encoder, digest) when not is_nil(module),
    do: module.enabled?(encoder, digest)

  def enabled?(_, _), do: false

  # Only the winner of the existing combined ranking can advance.
  # An ambiguous word result never reaches this point. Compare every
  # distinct competitor before truncation, including weak word matches.
  @doc "Combines the available retrieval evidence into a decision for this request."
  @spec decide(
          request :: map(),
          digest :: binary(),
          query :: map(),
          rows :: list(),
          documents :: list()
        ) ::
          term()
  def decide(r, digest, q, rows, documents) do
    with %{outcome: :ranked, pins: [pin | _]} <- Ranking.rank(rows, q.limit),
         best = Enum.find(rows, &(&1.pin == pin)),
         true <- Ranking.vector_match?(best) do
      evidence = %{best: best, rows: rows, documents: documents, query: q}
      decide_pin(r, digest, evidence)
    else
      %{outcome: :conflict} -> :conflict
      _ -> :miss
    end
  end

  defp decide_pin(r, digest, %{best: %{pin: pin}} = evidence) do
    with false <- MapSet.member?(r.visible, pin["entry_id"]),
         true <- enabled?(r.encoder, digest),
         :supported <- r.encoder.verifier.check(r.encoder, digest, evidence) do
      {:select, pin}
    else
      :conflict -> :conflict
      _ -> {:proposed, Snapshot.fingerprint(pin)}
    end
  end
end
