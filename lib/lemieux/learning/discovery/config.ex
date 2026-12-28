defmodule Lemieux.Learning.Discovery.Config do
  @moduledoc false

  alias Lemieux.Contract
  alias Lemieux.Learning.Proposer

  @doc "Fetches an option, treating a supplied nil as missing."
  @spec required(config :: keyword(), key :: atom()) ::
          {:ok, term()} | {:error, {atom(), :required}}
  def required(config, key) do
    case Keyword.fetch(config, key) do
      {:ok, value} when not is_nil(value) -> {:ok, value}
      _missing -> {:error, {key, :required}}
    end
  end

  @doc "Resolves the critic override or derives a default from the evolver model and usage mode."
  @spec critic_profile(config :: keyword(), evolver :: map()) :: map() | nil
  def critic_profile(config, evolver) do
    case Keyword.get(config, :critic_profile, :default) do
      false ->
        nil

      %{} = profile ->
        profile

      :default ->
        Proposer.critic_profile(evolver["model"],
          quota: evolver["options"]["usage_mode"] == "quota"
        )
    end
  end

  @doc "Reads a candidate profile and reports non-object or malformed JSON as a candidate error."
  @spec decode_profile(bytes :: binary()) :: {:ok, map()} | {:error, :candidate_content_not_json}
  def decode_profile(bytes), do: Contract.decode(bytes, :candidate_content_not_json)

  # Compute the digest at runtime to avoid recompiling when Contract changes.
  @doc "Identifies the default local execution environment in a discovery plan."
  @spec trusted_local() :: map()
  def trusted_local,
    do: %{"id" => "trusted-local", "sha256" => Contract.sha256("trusted-local")}
end
