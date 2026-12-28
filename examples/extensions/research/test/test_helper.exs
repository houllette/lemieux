# Tests never read the personal lmx config file; the ones about config
# lookup point LMX_CONFIG at a file of their own.
System.put_env("LMX_CONFIG", "none")

# The live check against a System One server on this machine runs only when
# one is named; see test/system_one/local_server_test.exs.
exclude = if System.get_env("LOCAL_SYSTEM_ONE_URL"), do: [], else: [:local_system_one]
ExUnit.start(exclude: exclude)

defmodule ResearchExtension.ProviderFixtures do
  @moduledoc false

  @spec typesafe(key :: String.t() | nil) :: map()
  def typesafe(key),
    do: %{
      name: "typesafe",
      type: :typesafe,
      base_url: "https://api.typesafe.ai",
      api_key: key,
      api_key_header: nil,
      headers: %{},
      model: nil
    }
end
