defmodule LemieuxTest.SerialMCP do
  @moduledoc false
  @behaviour Lemieux.MCP.Transport

  # Deliberately omit mode/1 so connect tests cover the default serial mode.
  # A registered name lets a JSON configuration identify the observing test.
  @impl true
  def configure(%{"probe" => probe, "block" => true}, opts) do
    send(String.to_existing_atom(probe), {:connecting, self(), opts[:interactive_auth]})

    receive do
      :proceed -> {:ok, %{}}
    end
  end

  def configure(%{"probe" => probe}, opts) do
    send(String.to_existing_atom(probe), {:configured, opts[:interactive_auth]})
    {:ok, %{}}
  end

  def configure(_config, _opts), do: {:ok, %{}}

  @impl true
  def connect(config), do: {:ok, config}
  @impl true
  def call(state, %{"id" => id, "method" => "server/discover"}, _timeout),
    do: {:ok, %{"id" => id, "result" => %{"supportedVersions" => ["2026-07-28"]}}, state}

  def call(state, %{"id" => id, "method" => "tools/list"}, _timeout) do
    tools = [%{"name" => "t", "inputSchema" => %{"type" => "object"}}]
    {:ok, %{"id" => id, "result" => %{"tools" => tools}}, state}
  end

  @impl true
  def notify(state, _message), do: {:ok, state}
  @impl true
  def prepare_tools(state, tools), do: {tools, state}
  @impl true
  def close(_state), do: :ok
end
