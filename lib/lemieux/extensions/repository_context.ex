defmodule Lemieux.Extensions.RepositoryContext do
  @moduledoc """
  Opt-in semantic repository context, beside the ordinary search/read tools.

  Options are `Lemieux.RepositoryContext.new/1`'s. No indexer, language server,
  repository script or model request is started during assembly. A profile
  without `read` gains no file-reading capability from this extension.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]
  alias Lemieux.Extensions.Search
  alias Lemieux.Harness
  alias Lemieux.RepositoryContext
  alias Lemieux.Tool

  @impl true
  def init(opts) do
    {:ok, RepositoryContext.new(opts)}
  rescue
    error in [ArgumentError, KeyError] -> {:error, Exception.message(error)}
  end

  @impl true
  def apply(%Harness{} = harness, tool) do
    names = Enum.map(harness.tools || Lemieux.Tools.default(), &Tool.name/1)

    if "read" in names do
      harness = search_fallback(harness, names)

      if "repository_context" in names,
        do: harness,
        else: Harness.update_tools(harness, &(&1 ++ [tool]))
    else
      harness
    end
  end

  defp search_fallback(harness, names) do
    if "grep" in names and "glob" in names,
      do: harness,
      else: Search.apply(harness, %{glob_after_requests: 1})
  end

  @impl true
  def describe(tool) do
    %{
      "repositories" => Enum.map(tool.repositories, & &1.id),
      "limits" => Lemieux.Contract.json(tool.limits)
    }
  end
end
