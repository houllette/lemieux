defmodule Lemieux.CLI.ProjectMemory.Encoder do
  @moduledoc false

  alias Lemieux.CLI.{AgentMemory, Config, ProjectMemory}
  alias Lemieux.{Contract, Embeddings, Session}
  alias Lemieux.Extensions.AgentMemory.Tool
  alias Lemieux.Extensions.Continuity.EpisodeTool

  @derive {Inspect, only: [:mode, :model]}
  @enforce_keys [
    :mode,
    :model,
    :policy,
    :path,
    :embedder,
    :digest,
    :timeout_ms,
    :probe_timeout_ms
  ]
  defstruct [:session, :verifier | @enforce_keys]

  @type t :: %__MODULE__{}

  @doc "Validates the configured memory search settings."
  @spec valid?(settings :: term()) :: boolean()
  def valid?(%{"mode" => "off"} = settings) when map_size(settings) == 1, do: true

  def valid?(%{"provider" => "ollama", "model" => model} = settings) do
    Map.keys(settings) -- ~w(mode provider model) == [] and
      Map.get(settings, "mode", "auto") in ~w(auto search off) and
      Embeddings.valid_local_model?(model)
  end

  def valid?(_), do: false

  @doc "Checks the search flags for incompatible choices."
  @spec flags(flags :: keyword()) :: :ok | {:error, String.t()}
  def flags(flags) do
    cond do
      flags[:memory_search] == true ->
        {:error, "Choose a local encoder in memory_search or pass --memory-embedder MODEL"}

      flags[:memory_search] == false and not is_nil(flags[:memory_embedder]) ->
        {:error, "Choose either --no-memory-search or --memory-embedder MODEL"}

      true ->
        :ok
    end
  end

  # Resolve only AFTER the host has granted enrollment. An operator may
  # inspect withdrawn records locally, but that authority cannot index them.
  @doc "Resolves the encoder using the host configuration and project policy."
  @spec resolve(
          config :: Config.t(),
          flags :: keyword(),
          policy :: map() | nil,
          opts :: keyword()
        ) ::
          t() | nil
  def resolve(config, flags, %{operator: false, enabled: true} = policy, opts) do
    with nil <- flags[:memory_embedder],
         nil <- flags[:memory_search],
         nil <- flags[:agent_memory],
         {mode, model} <- choice(config),
         true <- ProjectMemory.current?(policy) do
      factory = Keyword.get(opts, :memory_encoder, &local/1)
      {embedder, digest, verifier} = components(factory.(model))

      %__MODULE__{
        policy: policy,
        path: Config.path(config),
        mode: mode,
        model: model,
        embedder: embedder,
        digest: digest,
        verifier: verifier,
        timeout_ms: Keyword.get(flags, :memory_timeout_ms, 2_000),
        probe_timeout_ms: probe_timeout(opts)
      }
    else
      _ -> nil
    end
  end

  def resolve(_, _, _, _), do: nil

  # Only a host supplying its own encoder can budget a different probe.
  # Raising the interactive search limit must never extend a local model's
  # passive work. Automatic also caps it at half the remaining turn budget.
  defp probe_timeout(opts) do
    case {opts[:memory_encoder], opts[:memory_probe_timeout_ms]} do
      {factory, ms} when is_function(factory, 1) and ms in 1..5_000 -> ms
      _ -> 100
    end
  end

  # Only a trusted host providing the actual implementation can attach
  # an evidence policy. The local adapter, model metadata, personal file
  # and command line cannot opt a failed model into automatic quotations.
  defp components({embedder, digest}), do: {embedder, digest, nil}

  defp components({embedder, digest, verifier}) when is_atom(verifier),
    do: {embedder, digest, verifier}

  defp choice(config) do
    with true <-
           is_binary(Config.path(config)) and Config.personal?(config) and
             AgentMemory.enrollment_allowed?(config),
         %{"model" => model} = settings <- Config.get(config, "memory_search"),
         mode when mode in ["auto", "search"] <- Map.get(settings, "mode", "auto") do
      {mode, model}
    else
      _ -> nil
    end
  end

  # A running terminal may lose consent. It cannot silently switch to a
  # replacement model or a newly enabled workspace.
  @doc "Checks whether the encoder is available for this policy."
  @spec active?(encoder :: t()) :: boolean()
  def active?(encoder) do
    with true <- equipped?(encoder),
         true <- ProjectMemory.current?(encoder.policy),
         {:ok, config} <- Config.load(encoder.path) do
      choice(config) == {encoder.mode, encoder.model}
    else
      _ -> false
    end
  end

  defp equipped?(%{session: nil}), do: true

  defp equipped?(encoder) do
    tools = Session.catalog(encoder.session)

    Enum.any?(tools, &configured?(&1, encoder)) and
      Enum.any?(tools, &match?(%EpisodeTool{operation: :fetch}, &1)) and
      Enum.any?(tools, &match?(%EpisodeTool{operation: :search}, &1))
  end

  defp configured?(%Tool{controls: %{encoder: current}}, encoder),
    do: current == %{encoder | session: nil, timeout_ms: current.timeout_ms}

  defp configured?(_, _), do: false

  # Changing the key/excerpt document format, the intent prefixes or the
  # normalization requires a new version, even for unchanged model weights.
  @doc "Returns the identity of the active embedding space."
  @spec space(encoder :: t()) :: {:ok, binary()} | {:error, atom()}
  def space(encoder) do
    with {:ok, space, _} <- identity(encoder), do: {:ok, space}
  end

  @doc "Resolves both the embedding space and the model digest that defines it."
  @spec identity(encoder :: t()) :: {:ok, binary(), binary()} | {:error, atom()}
  def identity(encoder) do
    with true <- active?(encoder) or {:error, :disabled},
         {:ok, digest} <- encoder.digest.(),
         true <-
           (is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)) or
             {:error, :unavailable} do
      id = [
        "project-decisions-v1",
        encoder.policy.scope,
        encoder.policy.epoch,
        encoder.embedder.id,
        encoder.model,
        digest
      ]

      {:ok, Contract.sha256(JSON.encode!(id)), digest}
    end
  end

  defp local(model), do: {Embeddings.local(model), fn -> local_digest(model, 11_434) end}

  # /api/tags is metadata only. Do not use chat discovery, provider URLs,
  # credentials or redirects here. The encoder itself goes through ReqLLM.
  @doc "Looks up the selected model digest on the local service."
  @spec local_digest(model :: String.t(), port :: pos_integer()) ::
          {:ok, String.t()} | {:error, :unavailable}
  def local_digest(model, port) when port in 1..65_535 do
    opts = [retry: false, redirect: false, receive_timeout: 500, connect_options: [timeout: 250]]

    with {:ok, %{status: 200, body: %{"models" => tags}}} when is_list(tags) <-
           Req.get("http://127.0.0.1:#{port}/api/tags", opts),
         [%{"digest" => digest} = tag] when is_binary(digest) <-
           Enum.filter(tags, &matches?(&1, model)),
         true <- is_nil(tag["remote_host"]) and is_nil(tag["remote_model"]),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) do
      {:ok, digest}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp matches?(%{"name" => name}, model) when is_binary(name), do: tag(name) == tag(model)
  defp matches?(_, _), do: false

  defp tag(model) do
    name = String.downcase(model)
    if String.contains?(name, ":"), do: name, else: name <> ":latest"
  end
end
