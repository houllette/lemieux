defmodule Lemieux.MCP.Client.Pager do
  @moduledoc false

  require Logger

  alias Lemieux.MCP.Client.Handshake
  alias Lemieux.MCP.Protocol
  alias Lemieux.MCP.RemoteTool

  @max_pages 100
  @method_not_found -32_601

  @type dispatch_fun ::
          (map(), String.t(), map(), keyword(), (term(), map() -> map()) -> map())

  @doc "Returns the maximum number of pagination pages followed for a single listing."
  @spec max_pages() :: pos_integer()
  def max_pages, do: @max_pages

  # A server that never declared the capability is not asked. One that
  # declared nothing at all — the capabilities field absent — is asked, and
  # "method not found" is read as none.
  @doc "Returns whether the server declared the given list capability."
  @spec declared?(state :: map(), kind :: :prompts | :resources) :: boolean()
  def declared?(%{capabilities: nil}, _kind), do: true
  def declared?(%{capabilities: capabilities}, kind), do: Map.has_key?(capabilities, "#{kind}")

  @doc "Parses one prompts or resources page from a JSON-RPC result map."
  @spec parse_list(kind :: :prompts | :resources, result :: map()) ::
          {:ok, [map()], String.t() | nil}
  def parse_list(:prompts, result), do: Protocol.prompts(result)
  def parse_list(:resources, result), do: Protocol.resources(result)

  @doc "Translates a completed prompts or resources collection outcome into a client reply."
  @spec list_reply(result :: term()) :: {:ok, [map()]} | {:error, String.t()}
  def list_reply({:ok, items}), do: {:ok, items}
  def list_reply({:error, {:rpc, %{"code" => @method_not_found}}}), do: {:ok, []}
  def list_reply({:error, {:rpc, error}}), do: {:error, Handshake.message(error)}
  def list_reply({:error, reason}), do: {:error, Handshake.describe(reason)}

  @doc "Collects and prepares all pages of tools offered by the server."
  @spec collect_tools(
          state :: map(),
          opts :: keyword(),
          dispatch :: dispatch_fun(),
          done :: (term(), map() -> map())
        ) :: map()
  def collect_tools(state, opts, dispatch, done) do
    collect(
      state,
      "tools/list",
      opts,
      &{:ok, &1, Map.get(&1, "nextCursor")},
      dispatch,
      fn
        {:ok, results}, state ->
          {tools, state} = read_tools(state, results)
          done.({:ok, tools}, %{state | listed?: true})

        {:error, {:rpc, error}}, state ->
          done.({:error, Handshake.message(error)}, state)

        {:error, reason}, state ->
          done.({:error, Handshake.describe(reason)}, state)
      end
    )
  end

  # Cursors are opaque, but one already followed cannot advance a listing.
  # Remember all of them: comparing only the previous cursor misses A -> B -> A
  # and keeps paging forever. An incomplete catalog must be an error rather
  # than a successful partial list that silently hides the server's tools.
  @doc "Follows paginated MCP list responses up to `max_pages/0` pages in O(N) time."
  @spec collect(
          state :: map(),
          method :: String.t(),
          opts :: keyword(),
          parse :: (map() -> {:ok, term(), term()}),
          dispatch :: dispatch_fun(),
          done :: (term(), map() -> map())
        ) :: map()
  def collect(state, method, opts, parse, dispatch, done) do
    request = %{method: method, opts: opts, parse: parse, dispatch: dispatch, done: done}
    do_collect(state, request, nil, [], %{}, 1)
  end

  defp do_collect(state, request, cursor, acc, seen, page_num) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    request.dispatch.(state, request.method, params, request.opts, fn
      {:ok, %{"result" => result}}, state when is_map(result) ->
        {:ok, items, next} = request.parse.(result)
        updated = [page(items) | acc]

        if is_binary(next) do
          collect_next(state, request, next, updated, seen, page_num)
        else
          request.done.({:ok, updated |> Enum.reverse() |> List.flatten()}, state)
        end

      {:ok, %{"error" => error}}, state ->
        request.done.({:error, {:rpc, error}}, state)

      {:ok, other}, state ->
        request.done.({:error, "an unreadable response: #{inspect(other)}"}, state)

      {:error, reason}, state ->
        request.done.({:error, reason}, state)
    end)
  end

  defp collect_next(state, request, next, acc, seen, page_num) do
    cond do
      Map.has_key?(seen, next) ->
        request.done.({:error, "the server repeated a pagination cursor"}, state)

      page_num >= @max_pages ->
        request.done.({:error, :too_many_pages}, state)

      true ->
        do_collect(state, request, next, acc, Map.put(seen, next, true), page_num + 1)
    end
  end

  # Pages are gathered raw and read together, so the tools are named against
  # the whole list rather than one page of it.
  defp read_tools(state, results) do
    {tool_pages, problem_pages} =
      Enum.reduce(results, {[], []}, fn result, {tools, problems} ->
        {:ok, page, _next, page_problems} =
          Protocol.tools_report(result, state.server,
            protocol_version: state.version,
            server_info: state.server_info
          )

        {[page | tools], [page_problems | problems]}
      end)

    tools = tool_pages |> Enum.reverse() |> List.flatten()
    problems = problem_pages |> Enum.reverse() |> List.flatten()

    {tools, transport} = state.module.prepare_tools(state.transport, tools)
    {tools, renamed} = tools |> Enum.map(&%{&1 | client: self()}) |> RemoteTool.assign_names()

    # Informational: a host shows these from `info/1` beside the server's
    # state, where somebody looking for a missing tool will look.
    Enum.each(problems ++ renamed, &Logger.info("lemieux: #{&1}"))

    {tools, %{state | transport: transport, notices: problems ++ renamed}}
  end

  # A tools listing is collected as whole results, the others as their items.
  defp page(items) when is_list(items), do: items
  defp page(result) when is_map(result), do: [result]
end
