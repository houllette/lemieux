defmodule Lemieux.Session.MCPQuery do
  @moduledoc false

  alias Lemieux.MCP

  @doc "Collect capabilities from live clients in the caller to keep the session responsive."
  @spec clients(session :: GenServer.server(), timeout :: timeout()) :: [
          %{name: String.t(), client: pid(), capabilities: map()}
        ]
  def clients(session, timeout \\ 5_000) do
    session
    |> GenServer.call(:mcp_clients, timeout)
    |> Enum.flat_map(fn {name, client} ->
      case mcp_capabilities(client) do
        {:ok, capabilities} -> [%{name: name, client: client, capabilities: capabilities}]
        :gone -> []
      end
    end)
  end

  @doc "List the named resources from clients that still support discovery."
  @spec resources(session :: GenServer.server(), timeout :: timeout()) :: [
          %{server: String.t(), uri: String.t(), name: String.t() | nil, resource: map()}
        ]
  def resources(session, timeout) do
    session
    |> clients(timeout)
    |> Enum.filter(&Map.has_key?(&1.capabilities, "resources"))
    |> Enum.flat_map(&server_resources/1)
  end

  defp server_resources(%{name: server, client: client}) do
    case MCP.list_resources(client) do
      {:ok, resources} ->
        Enum.map(resources, fn resource ->
          %{server: server, uri: resource["uri"], name: resource["name"], resource: resource}
        end)

      {:error, _reason} ->
        []
    end
  end

  @doc "Resolve the current client by name before reading a resource."
  @spec resource(session :: GenServer.server(), server :: String.t(), uri :: String.t()) ::
          {:ok, String.t()} | {:error, :unknown_server | String.t()}
  def resource(session, server, uri) when is_binary(server) and is_binary(uri) do
    case Enum.find(clients(session), &(&1.name == server)) do
      %{client: client} -> MCP.resource(client, uri)
      nil -> {:error, :unknown_server}
    end
  end

  # A client whose server died between the session's answer and this question
  # has nothing to offer; it is not an error for the caller to handle.
  defp mcp_capabilities(client) do
    {:ok, MCP.Client.info(client).capabilities || %{}}
  catch
    :exit, _reason -> :gone
  end

  @doc "Attach bounded stdio diagnostics to the cached server view."
  @spec server(session :: GenServer.server(), name :: String.t()) ::
          {:ok, map()} | {:error, :unknown_server}
  def server(session, name) do
    case GenServer.call(session, {:inspect_mcp, name}) do
      {:ok, %{stdio_client: client} = view} ->
        {:ok, view |> Map.delete(:stdio_client) |> Map.put(:stdio, mcp_stdio_status(client))}

      result ->
        result
    end
  end

  defp mcp_stdio_status(nil), do: nil

  # Read diagnostics in the caller. The session stays responsive to steers
  # and cancellation even when a client goes away during inspection.
  defp mcp_stdio_status(client) do
    MCP.Client.info(client, 500).stdio
  catch
    :exit, _reason -> nil
  end
end
