defmodule Lemieux.MCP.Client.Handshake do
  @moduledoc false

  alias Lemieux.MCP.Protocol

  # Startup can block inside a browser callback. A monitor handled in the
  # GenServer's mailbox cannot stop that wait when its connection task is
  # cancelled. This short-lived guard follows both processes independently;
  # until discovery hands ownership back, cancellation kills the client and
  # closes its sockets/Ports. Transport pipe managers also monitor the client.
  @doc "Spawns a guard that kills the client if startup is abandoned before completion."
  @spec startup_guard(owner :: pid() | nil) :: pid() | nil
  def startup_guard(nil), do: nil

  def startup_guard(owner) do
    client = self()

    spawn(fn ->
      owner_ref = Process.monitor(owner)
      client_ref = Process.monitor(client)

      receive do
        {:startup_finished, ^client, ref} -> send(client, {:startup_released, ref})
        {:DOWN, ^client_ref, :process, ^client, _reason} -> :ok
        {:DOWN, ^owner_ref, :process, ^owner, _reason} -> Process.exit(client, :kill)
      end
    end)
  end

  @doc "Releases the startup guard once ownership transfers to the caller."
  @spec release_startup_guard(guard :: pid() | nil) :: :ok
  def release_startup_guard(nil), do: :ok

  def release_startup_guard(guard) do
    ref = Process.monitor(guard)
    send(guard, {:startup_finished, self(), ref})

    receive do
      {:startup_released, ^ref} ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, ^guard, _reason} ->
        exit(:startup_guard_stopped)
    end
  end

  @doc "Probes the server era, completes any legacy handshake, and selects the transport mode."
  @spec run(state :: map(), drain :: (map() -> map())) :: map()
  def run(state, drain) do
    state = probe(state, drain)

    # The handshake was made one request at a time on purpose — nothing else
    # can be in flight yet — and only now may the transport's own mode apply.
    if is_nil(state.failure),
      do: %{state | started?: true, mode: transport_mode(state)},
      else: state
  end

  # Anything a transport says other than the three modes is read as serial,
  # the one mode every transport supports.
  @doc "Returns the transport's declared concurrency mode, defaulting to `:serial`."
  @spec transport_mode(state :: map()) :: Lemieux.MCP.Transport.mode()
  def transport_mode(%{module: module, transport: transport}) do
    with true <- function_exported?(module, :mode, 1),
         mode when mode in [:duplex, :independent] <- module.mode(transport) do
      mode
    else
      _serial -> :serial
    end
  end

  @doc "Sends one synchronous request through the transport and drains notifications."
  @spec send_request(
          state :: map(),
          request :: map(),
          timeout :: timeout(),
          drain :: (map() -> map())
        ) :: {:ok, map(), map()} | {:error, term(), map()}
  def send_request(state, request, timeout, drain) do
    case state.module.call(state.transport, request, timeout) do
      {:ok, response, transport} -> {:ok, response, drain.(%{state | transport: transport})}
      {:error, reason, transport} -> {:error, reason, drain.(%{state | transport: transport})}
    end
  catch
    # A port whose OS process died between the liveness check and the write
    # exits its caller with `:epipe`. That is transport failure, not a reason
    # to take down this client and the session waiting on it. Keep the last
    # transport state so `terminate/2` can close whatever remains.
    :exit, reason ->
      {:error, "the MCP server #{state.server} stopped: #{inspect(reason)}", state}
  end

  @doc "Sends a one-way notification or response message through the transport."
  @spec send_message(state :: map(), message :: map()) :: map()
  def send_message(state, message) do
    case state.module.notify(state.transport, message) do
      {:ok, transport} -> %{state | transport: transport}
      {:error, reason, transport} -> fail(%{state | transport: transport}, reason)
    end
  catch
    :exit, reason -> fail(state, "the MCP server #{state.server} stopped: #{inspect(reason)}")
  end

  # A server that needs somebody to sign in is not broken, and is reported as
  # something a host can act on rather than only as a sentence.
  @doc "Records a terminal connection failure or deferred authorization requirement on state."
  @spec fail(state :: map(), reason :: term()) :: map()
  def fail(state, {:needs_auth, info}) when is_map(info) do
    needs_auth = Map.put(info, :server, state.server)

    %{
      state
      | needs_auth: needs_auth,
        failure: "the MCP server #{state.server} needs authorization; sign in to use its tools"
    }
  end

  def fail(%{failure: failure} = state, _reason) when is_binary(failure), do: state
  def fail(state, reason), do: %{state | failure: describe(reason)}

  @doc "Formats a JSON-RPC error payload as a readable string."
  @spec message(error :: term()) :: String.t()
  def message(%{"message" => message}), do: message
  def message(error), do: inspect(error)

  @doc "Formats a client or transport error reason as a readable string."
  @spec describe(reason :: term()) :: String.t()
  def describe(reason) when is_binary(reason), do: reason
  def describe({:needs_auth, _info}), do: "needs authorization"
  def describe(:too_many_pages), do: "the server exceeded the pagination limit (100 pages)"
  def describe(reason), do: inspect(reason)

  defp probe(state, drain) do
    case sync_request(state, :modern, "server/discover", %{}, state.startup_timeout, drain) do
      {:ok, %{"result" => result}, state} when is_map(result) ->
        modern(state, Map.get(result, "supportedVersions"), result)

      {:ok, %{"error" => error}, state} when is_map(error) ->
        era_from_error(state, error, drain)

      {:ok, response, state} ->
        fail(state, "the server returned an unreadable response: #{inspect(response)}")

      {:error, reason, state} ->
        fail(state, reason)
    end
  end

  defp era_from_error(state, error, drain) do
    case Protocol.classify(error) do
      {:modern, versions} ->
        # Unlike a successful discovery that omits versions, this peer has
        # explicitly rejected ours. Missing/malformed supported versions are
        # no agreement, not permission to reuse the version it just refused.
        case Protocol.choose(versions) do
          {:ok, version} -> modern_state(state, version, %{})
          {:error, reason} -> fail(state, reason)
        end

      :legacy ->
        initialize(state, drain)
    end
  end

  defp modern(state, versions, result) when is_list(versions) and versions != [] do
    case Protocol.choose(versions) do
      {:ok, version} -> modern_state(state, version, result)
      {:error, reason} -> fail(state, reason)
    end
  end

  # A modern server that named no versions is taken at its word that it speaks
  # the revision we asked it about, since that is what it just answered.
  defp modern(state, _versions, result),
    do: modern_state(state, Protocol.modern_version(), result)

  defp modern_state(state, version, result) do
    %{
      state
      | era: :modern,
        version: version,
        server_info: get_in(result, ["_meta", "io.modelcontextprotocol/serverInfo"]),
        capabilities: json_map(Map.get(result, "capabilities"))
    }
  end

  defp initialize(state, drain) do
    params = %{
      "protocolVersion" => Protocol.newest_legacy_version(),
      "capabilities" => %{},
      "clientInfo" => %{"name" => "lemieux", "version" => Lemieux.version()}
    }

    case sync_request(state, :legacy, "initialize", params, state.startup_timeout, drain) do
      {:ok, %{"result" => result}, state} when is_map(result) ->
        state = %{
          state
          | era: :legacy,
            version: Map.get(result, "protocolVersion"),
            server_info: Map.get(result, "serverInfo"),
            capabilities: json_map(Map.get(result, "capabilities"))
        }

        send_message(state, Protocol.notification("notifications/initialized"))

      {:ok, %{"error" => error}, state} when is_map(error) ->
        fail(state, "the server refused to initialize: #{message(error)}")

      {:ok, response, state} ->
        fail(state, "the server returned an unreadable response: #{inspect(response)}")

      {:error, reason, state} ->
        fail(state, reason)
    end
  end

  defp sync_request(state, era, method, params, timeout, drain) do
    id = state.next_id
    request = Protocol.request(era, method, params, id: id, version: state.version)
    send_request(%{state | next_id: id + 1}, request, timeout, drain)
  end

  defp json_map(value) when is_map(value), do: value
  defp json_map(_value), do: nil
end
