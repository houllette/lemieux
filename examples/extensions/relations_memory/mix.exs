defmodule RelationsMemory.MixProject do
  use Mix.Project

  def project do
    [
      app: :relations_memory,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [
        {:lemieux, path: System.get_env("LEMIEUX_EXTENSION_BASE", "../../..")},
        {:relations,
         github: "houllette/relations", ref: "2a54f6518c8512ed82484d557ebd806abca99358"}
      ]
    ]
  end
end
