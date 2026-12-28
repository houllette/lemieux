defmodule Lmx.UpdateFixture do
  @moduledoc false

  # An entry Lmx.Update.select/2 accepts.
  @spec entry(
          version :: String.t(),
          target :: String.t(),
          sha256 :: String.t(),
          digest :: String.t()
        ) :: map()
  def entry(version, target, sha256, digest) do
    %{
      "version" => version,
      "target" => target,
      "sha256" => sha256,
      "build_id" => digest,
      "native_id" => digest,
      "dependency_id" => digest,
      "config_id" => digest,
      "erts" => "17.0.2",
      "elixir" => "1.20.2",
      "dependencies" => %{},
      "hot_modules" => [],
      "upgrade_from" => []
    }
  end

  @spec manifest(info :: map()) :: binary()
  def manifest(info),
    do:
      JSON.encode!(%{
        "schema_version" => 1,
        "version" => info["version"],
        "targets" => %{info["target"] => info}
      })
end
