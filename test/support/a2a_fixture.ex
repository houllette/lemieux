defmodule LemieuxTest.A2AFixture do
  @moduledoc false
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias Lemieux.A2A.Server
  alias LemieuxTest.SessionFixtures

  @spec mount(dir :: Path.t(), provider :: Lemieux.Provider.t(), opts :: keyword()) :: pid()
  def mount(dir, provider, opts) do
    %{runtime: runtime, store: store} = SessionFixtures.runtime(dir)

    defaults = [
      supervisor: runtime,
      server_name: nil,
      provider: provider,
      model: "test:model",
      store: store,
      cwd: dir
    ]

    start_supervised!({Server, Keyword.merge(defaults, opts)})
  end
end
