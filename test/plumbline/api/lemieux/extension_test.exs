defmodule Lemieux.ExtensionHostContractTest do
  use ExUnit.Case, async: true

  test "a host only needs the supported required callbacks" do
    module = Lemieux.Extension
    callbacks = module.behaviour_info(:callbacks) -- module.behaviour_info(:optional_callbacks)
    assert Enum.sort(callbacks) == [apply: 2]
  end
end

if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.Lemieux.ExtensionTest do
    use Plumbline.APICase, async: true

    public_api Lemieux.Extension do
      @type spec() :: module() | {module(), keyword()}
      @type state() :: term()
      @spec api_version() :: pos_integer()
      @callback apply(harness :: Lemieux.Harness.t(), state()) :: Lemieux.Harness.t()
      @callback describe(state()) :: map()
      @optional_callbacks describe: 1
      @callback incompatible_extensions() :: [String.t()]
      @optional_callbacks incompatible_extensions: 0
      @callback init(opts :: keyword()) :: {:ok, state()} | {:error, term()}
      @optional_callbacks init: 1
    end
  end
end
