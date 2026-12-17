defmodule Lmx.MixProject do
  use Mix.Project

  @version "../../VERSION" |> Path.expand(__DIR__) |> File.read!() |> String.trim()
  @external_resource Path.expand("../../VERSION", __DIR__)

  def project do
    [
      app: :lmx,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # VERSION is external to this Mix file. compile.app can otherwise reuse
      # the previous lmx.app version when no host source file changed.
      aliases: [release: ["compile --force", "release"]],
      releases: releases()
    ]
  end

  # Release lifecycle belongs to this
  # distribution-only host rather than `:lemieux`, whose contract is to start
  # nothing when embedded in another application.
  def application do
    [
      mod: {Lmx.Application, []},
      extra_applications: [:logger, :sasl]
    ]
  end

  defp deps do
    [
      # Override both Lemieux's and the bundled extension's Hex requirements.
      # mix deps.drift checks this revision against the checkout.
      {:req_llm,
       github: "agentjido/req_llm",
       ref: "580b9dc16d55f7503e3a800c08d21cbcf23df7e6",
       override: true},
      {:lemieux, path: "../..", override: true},
      # Bundled with lmx and disclosed in its README: it sends conversation
      # excerpts to a System One provider only once one is configured.
      {:lemieux_systemone_compaction, "== 0.1.0"},
      {:hex_core, "~> 0.22.0"},
      {:ex_ratatui, "~> 0.21"},
      {:protobuf, "~> 0.17.1"},
      {:ascii, "~> 0.4.1"},
      {:castle, "~> 1.3"}
    ]
  end

  defp releases do
    [
      lmx: [
        include_executables_for: [:unix, :windows],
        steps: [
          &Lmx.Release.prepare/1,
          :assemble,
          &Lmx.Release.assemble/1,
          :tar,
          &Lmx.Release.check_archive/1
        ]
      ]
    ]
  end
end
