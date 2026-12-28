defmodule LearnedSkillWitness.MixProject do
  use Mix.Project

  def project do
    [app: :learned_skill_witness, version: "0.1.0", elixir: "~> 1.19", deps: [lemieux()]]
  end

  def application, do: [extra_applications: [:logger]]

  defp lemieux do
    {:lemieux, path: System.get_env("LEMIEUX_EXTENSION_BASE", "../../..")}
  end
end
