defmodule Lemieux.Providers.ReqLLM.Preflight do
  @moduledoc false

  alias Lemieux.Providers.ReqLLM.Connection
  alias Lemieux.Request
  alias Lemieux.Tool
  alias ReqLLM.ModelHelpers

  @anthropic_forbidden_top_level_schema_keywords ~w(oneOf allOf anyOf)

  @doc "Validates that the target model supports tool calling and the offered tool schemas."
  @spec check_tools(model :: term(), request :: Request.t(), options :: keyword()) ::
          :ok
          | {:error, {:tools_unsupported, String.t(), String.t()}}
          | {:error, {:tool_schema_unsupported, String.t(), String.t(), String.t(), String.t()}}
  def check_tools(model, request, options \\ [])
  def check_tools(_model, %Request{tools: []}, _options), do: :ok

  def check_tools(model, %Request{tools: tools}, options) do
    with :ok <- check_tool_capability(model, tools) do
      check_tool_schemas(wire_provider(model, options), tools)
    end
  end

  defp check_tool_capability(model, tools) do
    if Connection.described?(model) == false or ModelHelpers.tools_enabled?(model) do
      :ok
    else
      {:error,
       {:tools_unsupported, model.model,
        "#{model.model} does not support tool calling, and this session has " <>
          "#{length(tools)} tools to offer it. Choose a model that does, or run the session " <>
          "with no tools."}}
    end
  end

  defp check_tool_schemas("anthropic", tools) do
    Enum.reduce_while(tools, :ok, fn tool, :ok ->
      case forbidden_top_level_schema_keyword(Tool.schema(tool)) do
        nil ->
          {:cont, :ok}

        keyword ->
          name = Tool.name(tool)

          message =
            "Anthropic cannot accept tool #{inspect(name)} because its input schema uses " <>
              "top-level #{keyword}. Advertise a top-level object schema and enforce " <>
              "alternative argument shapes when the tool executes."

          {:halt, {:error, {:tool_schema_unsupported, "anthropic", name, keyword, message}}}
      end
    end)
  end

  defp check_tool_schemas(_provider, _tools), do: :ok

  defp forbidden_top_level_schema_keyword(schema) do
    Enum.find(@anthropic_forbidden_top_level_schema_keywords, &Map.has_key?(schema, &1))
  end

  defp wire_provider(%{provider: provider}, options) when is_atom(provider) do
    provider = Atom.to_string(provider)
    routes = Keyword.get(options, :transport_routes, %{})
    route = if is_map(routes), do: Map.get(routes, provider)
    routed_provider(route, provider)
  end

  defp wire_provider(_model, _options), do: nil

  defp routed_provider(route, default) when is_list(route) do
    case Keyword.get(route, :provider) do
      provider when is_binary(provider) -> provider
      provider when is_atom(provider) -> Atom.to_string(provider)
      _invalid -> default
    end
  end

  defp routed_provider(_route, default), do: default
end
