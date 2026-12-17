defmodule PortableProcedure.MixProject do
  use Mix.Project

  def project do
    [
      app: :portable_procedure,
      version: "0.1.0",
      description: "Unassessed portable procedure for local Lemieux development checks",
      package: [
        licenses: ["Apache-2.0"],
        links: %{"Source" => "https://github.com/houllette/lemieux"},
        files: ~w(mix.exs LICENSE lemieux-extension.json lib priv lmx)
      ],
      elixir: "~> 1.19",
      deps: [lemieux()]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp lemieux do
    case System.get_env("LEMIEUX_EXTENSION_BASE") do
      nil -> {:lemieux, "~> 1.5"}
      path -> {:lemieux, path: path}
    end
  end
end
