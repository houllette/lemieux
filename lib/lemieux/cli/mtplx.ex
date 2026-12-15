defmodule Lemieux.CLI.Mtplx do
  @moduledoc "Discovers the chat models served by a local MTPLX daemon."

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Options
  alias Lemieux.ModelCatalog
  alias Lemieux.ModelSpec
  alias Lemieux.Providers.ModelList

  @doc "Lists MTPLX models on its default loopback endpoint."
  @spec models(options :: Options.t(), opts :: keyword()) :: [String.t()]
  def models(%Options{base_url: nil, ixway: nil, host: %{route: nil}} = options, opts) do
    key = System.get_env("MTPLX_API_KEY") || Config.api_keys(options.config)["mtplx"]

    ModelCatalog.mtplx_url()
    |> ModelList.entries(key, opts)
    |> Enum.flat_map(&model/1)
    |> Enum.uniq()
  end

  def models(%Options{}, _opts), do: []

  defp model(%{"owned_by" => "mtplx", "id" => id}) when is_binary(id) and id != "",
    do: [ModelSpec.join("mtplx", id)]

  defp model(_entry), do: []
end
