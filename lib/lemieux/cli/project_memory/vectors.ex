defmodule Lemieux.CLI.ProjectMemory.Vectors do
  @moduledoc false
  alias Lemieux.Contract
  alias Lemieux.Extensions.SourceMemory.Index.Disk

  # Only digests and unit-length float32 vectors cross this boundary. In
  # particular no deserialization of terms, model names, source text or
  # query cache. 512 captured decisions and 128 named keys fit in 11 MiB
  # even at the encoder's maximum dimension.
  @header "LMX-V1"
  @max_bytes 11 * 1024 * 1024
  @limit 640

  @doc "Locates the vector index within the project directory."
  @spec path(directory :: Path.t()) :: Path.t()
  def path(directory), do: Path.join(directory, ".memory-vectors")

  @doc "Reads the vector index, distinguishing missing and invalid data."
  @spec read(directory :: Path.t()) :: {:ok, map()} | :missing | :invalid
  def read(directory) do
    file = path(directory)

    with {:ok, %{type: :regular, links: 1, size: size, mode: mode}} <- File.lstat(file),
         true <- size <= @max_bytes and Bitwise.band(mode, 0o077) == 0,
         {:ok, <<@header, checksum::binary-size(64), data::binary>>}
         when byte_size(data) == size - byte_size(@header) - 64 <-
           File.read(file),
         true <- Contract.sha256(data) == checksum do
      decode(data)
    else
      {:error, :enoent} -> :missing
      _ -> :invalid
    end
  end

  defp decode(
         <<space::binary-size(64), generation::binary-size(64), width::16, count::16,
           rest::binary>>
       )
       when count in 1..@limit and width in 1..4096 and
              byte_size(rest) == count * (64 + width * 4) do
    size = width * 4

    rows =
      for <<id::binary-size(64), value::binary-size(^size) <- rest>>, into: %{}, do: {id, value}

    if map_size(rows) == count and Enum.all?(rows, fn {_, value} -> unit?(value, 0.0) end),
      do: {:ok, %{space: space, generation: generation, width: width, rows: rows}},
      else: :invalid
  end

  defp decode(_), do: :invalid

  # The checksum covers torn writes, not the numeric contract. Allow
  # float32 rounding but reject zero, non-finite and non-unit rows.
  defp unit?(<<>>, sum), do: abs(sum - 1.0) < 1.0e-5
  defp unit?(<<n::float-32, rest::binary>>, sum) when abs(n) <= 1, do: unit?(rest, sum + n * n)
  defp unit?(_, _), do: false

  # The caller holds the project writer lock through the final generation
  # comparison and rename. A killed publisher may leave only this staging file.
  @doc "Persists the project's vector index."
  @spec write(directory :: Path.t(), index :: map()) :: :ok | {:error, term()}
  def write(dir, %{space: space, generation: generation, width: width, rows: rows}) do
    records = for {id, value} <- rows, do: [id, value]
    data = IO.iodata_to_binary([space, generation, <<width::16, map_size(rows)::16>>, records])
    bytes = <<@header, Contract.sha256(data)::binary, data::binary>>
    file = path(dir)
    pending = file <> ".pending"

    with :ok <- remove(pending), do: Disk.replace(pending, file, bytes, @max_bytes)
  end

  @doc "Removes the stored vector index."
  @spec clear(directory :: Path.t()) :: :ok | {:error, term()}
  def clear(dir) do
    file = path(dir)
    with :ok <- remove(file), do: remove(file <> ".pending")
  end

  defp remove(file) do
    case File.rm(file) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  @doc "Packs a numeric vector into its compact binary representation."
  @spec pack(vector :: [number()]) :: binary()
  def pack(vector) do
    norm = :math.sqrt(Enum.reduce(vector, 0.0, &(&1 * &1 + &2)))
    for n <- vector, into: <<>>, do: <<n / norm::float-32>>
  end

  # Run large batches on small linked heaps. Keeping the scoring loop
  # on the journal reader's heap makes each collection walk its catalog
  # and grants. Only authorized packed vectors enter the tasks.
  @doc "Scores an ordered set of rows against a packed query."
  @spec scores(rows :: [binary() | nil], query :: binary()) :: [float()]
  def scores(rows, query) when length(rows) * byte_size(query) >= 256 * 1024 do
    rows
    |> Enum.chunk_every(div(length(rows) + 1, 2))
    |> Enum.map(fn batch -> Task.async(fn -> score_batch(batch, query) end) end)
    |> Task.await_many(:infinity)
    |> Enum.concat()
  end

  def scores(rows, query), do: score_batch(rows, query)

  defp score_batch(rows, query) do
    Enum.map(rows, fn
      nil -> 0.0
      document -> similarity(query, document)
    end)
  end

  @doc "Computes the similarity of two packed vectors."
  @spec similarity(query :: binary(), document :: binary()) :: float()
  def similarity(query, document), do: dot(query, document, 0.0)

  defp dot(<<>>, <<>>, acc), do: acc

  # Consume four coordinates at a time. Preserve both the on-disk format
  # and the accumulation order, including for arbitrary embedding widths.
  defp dot(
         <<a::float-32, b::float-32, c::float-32, d::float-32, xs::binary>>,
         <<w::float-32, x::float-32, y::float-32, z::float-32, ys::binary>>,
         acc
       ),
       do: dot(xs, ys, acc + a * w + b * x + c * y + d * z)

  defp dot(<<x::float-32, xs::binary>>, <<y::float-32, ys::binary>>, acc),
    do: dot(xs, ys, acc + x * y)
end
