defmodule Lemieux.Extensions.MCPDiscovery do
  @moduledoc """
  Optional on-demand MCP schema exposure, with ordinary remote-tool execution.

  The host connects MCP servers as usual. Only `mcp_discover` and pinned remote
  schemas enter the initial request. Search reads the current authorized catalog;
  enable replaces the bounded selection for the next request. Remote calls still
  use their original names, descriptors, budgets, hooks and receipts. No wrapper
  dispatch or busy catalog mutation is involved.

  Selection is bound to a fresh host binding, descriptor digest and expiration.
  Reapplying the extension on resume invalidates old selections. No credentials
  or executable catalog are cached on disk. Hosts must rebind after authentication
  changes and refresh their MCP connection when a server changes its catalog.
  This saves model context, not MCP startup/list-tools network work.

  The first native `:recommend_tools` callback may suggest names from
  hidden schemas for the current goal. A host's `:selector` overrides it.
  A fresh user goal can replace a suggestion while the binding and all
  descriptors remain valid. Manual selection wins, including clearing the
  list. Expiry and resume never silently re-enable a schema. No suggestion
  executes a tool or approves a call. Recommendations, manual discovery
  and tool calls respect the catalog left by earlier preparation hooks.
  The next request gets a fresh scope, including after a retry.

  ## When to hide schemas: `:mode`

    * `:on` (the default when applied directly) — always: only `mcp_discover`
      and pinned schemas reach the request.
    * `:auto` — only while the remote schemas would cost more than
      `:threshold_bytes` of the request. Below it every remote tool is offered
      as usual and `mcp_discover` is left out, since it would only be noise
      beside tools the model can already see; above it this behaves as `:on`.
      The size is measured on every request, so a server that connects late
      or grows its catalog switches the mode when it happens. The threshold
      defaults to a tenth of `:context_window` tokens (at four bytes a token)
      when one is given, else 40,000 bytes.
    * `:off` — the extension does nothing, so a configuration can name it
      without applying it.

  A handful of small servers do not need this, and hiding their schemas makes
  a model spend a turn discovering tools it could have simply been shown;
  a dozen large ones crowd out the conversation. `:auto` is how a host ships
  it on without choosing between those cases for every person.
  """
  @behaviour Lemieux.Extension
  @behaviour Lemieux.Tool.Configured
  import Kernel, except: [apply: 2]

  alias Lemieux.Harness
  alias Lemieux.Session
  alias Lemieux.Tool
  alias Lemieux.Tool.Result

  defstruct [
    :binding,
    ttl_ms: 300_000,
    max_tools: 8,
    pinned: [],
    mode: :on,
    threshold_bytes: 40_000
  ]

  @type t :: %__MODULE__{
          binding: String.t() | nil,
          ttl_ms: pos_integer(),
          max_tools: pos_integer(),
          pinned: [String.t()],
          mode: :on | :auto,
          threshold_bytes: non_neg_integer()
        }

  @namespace "lemieux.mcp.selection"
  @default_threshold 40_000

  @impl Lemieux.Extension
  @spec describe(opts :: keyword()) :: map()
  def describe(opts) do
    # Report the installation site. A selector can close over a provider
    # and its credentials, so neither the function nor its state belongs here.
    %{
      "mode" => Atom.to_string(Keyword.get(opts, :mode, :on)),
      "selector" => if(is_function(opts[:selector], 3), do: "host", else: "hook")
    }
  end

  @impl Lemieux.Extension
  def apply(harness, opts) do
    case Keyword.get(opts, :mode, :on) do
      :off -> harness
      mode when mode in [:on, :auto] -> equip(harness, mode, opts)
      other -> raise ArgumentError, "invalid MCP discovery mode: #{inspect(other)}"
    end
  end

  defp equip(harness, mode, opts) do
    tool =
      struct!(
        __MODULE__,
        opts
        |> Keyword.take([:ttl_ms, :max_tools, :pinned])
        |> Keyword.merge(mode: mode, threshold_bytes: threshold(opts))
      )

    unless is_integer(tool.ttl_ms) and tool.ttl_ms > 0 and tool.max_tools in 1..32 and
             is_list(tool.pinned) and Enum.all?(tool.pinned, &is_binary/1) and
             is_integer(tool.threshold_bytes) and tool.threshold_bytes > 0,
           do: raise(ArgumentError, "invalid MCP discovery limits")

    selector = selector!(Keyword.get(opts, :selector))

    tool = %{tool | binding: Lemieux.ID.generate()}

    harness
    |> Harness.update_tools(&(&1 ++ [tool]))
    |> Harness.append_hooks(
      prepare_next_turn: &prepare(tool, &1, &2, selector),
      before_tool_call: &authorize(tool, &1, &2)
    )
  end

  defp selector!(fun) when is_nil(fun) or is_function(fun, 3), do: fun

  defp selector!(_),
    do: raise(ArgumentError, "MCP selector must be a function of three arguments")

  defp threshold(opts) do
    case {Keyword.get(opts, :threshold_bytes), Keyword.get(opts, :context_window)} do
      {bytes, _window} when is_integer(bytes) -> bytes
      {nil, window} when is_integer(window) and window > 0 -> div(window * 4, 10)
      _default -> @default_threshold
    end
  end

  @doc """
  Whether the remote tools in `tools` cost more than `threshold` bytes of a
  request: their names, descriptions and schemas as JSON.
  """
  @spec over_threshold?(tools :: [Tool.t()], threshold :: pos_integer()) :: boolean()
  def over_threshold?(tools, threshold) when is_list(tools) and is_integer(threshold) do
    tools |> remote_descriptors() |> crowded?(threshold)
  end

  defp remote_descriptors(tools) do
    for item <- tools,
        descriptor = Tool.descriptor(item),
        descriptor.origin["type"] == "mcp",
        do: descriptor
  end

  defp crowded?(descriptors, threshold) do
    descriptors
    |> Enum.reduce_while(0, fn tool, size ->
      size =
        size +
          byte_size(
            JSON.encode!(%{
              "name" => Tool.name(tool),
              "description" => Tool.description(tool),
              "schema" => Tool.schema(tool)
            })
          )

      if size > threshold, do: {:halt, size}, else: {:cont, size}
    end)
    |> Kernel.>(threshold)
  end

  @impl Lemieux.Tool.Configured
  def name(_tool), do: "mcp_discover"
  @impl Lemieux.Tool.Configured
  def description(tool),
    do:
      "Find an MCP capability missing from the current request; call already visible tools directly. " <>
        "Search authorized MCP tools, then enable up to #{tool.max_tools} exact names to receive their schemas on the next request. " <>
        "Enabling replaces your selection, which expires after #{tool.ttl_ms} ms. It cannot authorize a disabled tool or server."

  @impl Lemieux.Tool.Configured
  def schema(_tool),
    do: %{
      "type" => "object",
      "required" => ["action"],
      "additionalProperties" => false,
      "properties" => %{
        "action" => %{"type" => "string", "enum" => ["search", "enable"]},
        "query" => %{
          "type" => "string",
          "description" => "Words to match across tool name and description, in any order."
        },
        "names" => %{"type" => "array", "items" => %{"type" => "string"}}
      }
    }

  @impl Lemieux.Tool.Configured
  def run(tool, %{"action" => "search"} = args, context) do
    query = Map.get(args, "query", "")

    if is_binary(query) do
      terms = query |> String.downcase() |> String.split()

      catalog = catalog(tool, context)
      matches = Enum.filter(catalog, &matches?(&1, terms))

      result = %{
        "matches" => summarize(matches, tool.max_tools),
        "more" => length(matches) > tool.max_tools
      }

      result =
        if matches == [] and length(terms) > 1 do
          Map.put(result, "near_matches", near_matches(catalog, terms, tool.max_tools))
        else
          result
        end

      {:ok, Result.new(JSON.encode!(result))}
    else
      {:error, "query must be text"}
    end
  end

  def run(tool, %{"action" => "enable", "names" => names}, context) when is_list(names) do
    catalog = Map.new(catalog(tool, context), &{Tool.name(&1), &1})

    if valid_names?(tool, names, catalog) do
      with {:ok, current} <- Session.document(context.session, @namespace),
           {:ok, _document} <- install(tool, context.session, current.revision, catalog, names) do
        {:ok,
         "Enabled for subsequent requests: #{Enum.join(names, ", ")}. Call these tools by their own names."}
      else
        {:error, _reason} -> {:error, "selection changed concurrently; enable again"}
      end
    else
      {:error, "enable requires unique authorized remote names within the configured limit"}
    end
  end

  def run(_tool, _args, _context), do: {:error, "use search or enable"}

  @doc false
  @spec prepare(tool :: struct(), request :: Lemieux.Request.t(), context :: map()) :: term()
  def prepare(tool, request, context), do: prepare(tool, request, context, nil)

  defp prepare(tool, request, context, selector) do
    # Build each descriptor once. It includes a digest of the schema and
    # implementation, which can dominate local selection on large catalogs.
    remote = remote_descriptors(request.tools)
    direct? = tool.mode == :auto and not crowded?(remote, tool.threshold_bytes)

    # A previous hook can narrow a large session catalog to a single
    # visible tool. Checking the full catalog again at execution would
    # deny that tool and disclose the removed ones through manual search.
    permitted = Map.new(remote, &{Tool.name(&1), &1.digest})
    scope = %{direct?: direct?, permitted: permitted}
    scopes = Map.put(request.context[:tool_scopes] || %{}, tool.binding, scope)
    request = put_in(request.context[:tool_scopes], scopes)

    if direct?,
      do: {:ok, %{request | tools: Enum.reject(request.tools, &discovery?/1)}},
      else: discover(tool, request, context, selector, remote)
  end

  defp discover(tool, request, context, selector, remote) do
    selector = selector || Keyword.get(context[:hooks] || [], :recommend_tools)

    if is_function(selector, 3) and is_nil(context[:aside]) and is_nil(context[:retry]) do
      suggest(tool, %{request | tools: remote}, context, selector)
    end

    selected = selection(tool, context.session)

    permitted = scope(tool, request.context).permitted

    tools =
      Enum.filter(request.tools, fn item ->
        name = Tool.name(item)
        not Map.has_key?(permitted, name) or enabled?(tool, name, permitted[name], selected)
      end)

    {:ok, %{request | tools: tools}}
  end

  @doc false
  @spec authorize(tool :: struct(), call :: map(), context :: map()) :: term()
  def authorize(tool, _call, %{tool_descriptor: %{"origin" => %{"type" => "mcp"}}} = context) do
    scope = scope(tool, context)
    name = context.tool_descriptor["identity"]["name"]
    digest = context.tool_descriptor["digest"]

    cond do
      not permitted?(scope, name, digest) ->
        {:deny, "MCP tool withheld from this request"}

      direct?(tool, context, scope) ->
        :allow

      enabled?(tool, name, digest, selection(tool, context.session)) ->
        :allow

      true ->
        {:deny, "MCP schema selection expired or changed; use mcp_discover to enable it again"}
    end
  end

  def authorize(_tool, _call, _context), do: :allow

  defp scope(tool, context), do: Map.get(context[:tool_scopes] || %{}, tool.binding)

  defp direct?(%{mode: :auto} = tool, context, nil),
    do: not over_threshold?(Session.catalog(context.session), tool.threshold_bytes)

  defp direct?(%{mode: :auto}, _, %{direct?: true}), do: true
  defp direct?(_, _, _), do: false

  defp permitted?(nil, _, _), do: true
  defp permitted?(scope, name, digest), do: scope.permitted[name] == digest

  defp catalog(tool, context) do
    scope = scope(tool, context)

    context.session
    |> Session.catalog()
    |> remote_descriptors()
    |> Enum.filter(&permitted?(scope, Tool.name(&1), &1.digest))
  end

  defp suggest(tool, request, context, selector) do
    # A suggestion cannot restore a schema withheld by an earlier hook,
    # disclose pinned tools, or replace a manual selection.
    with {:ok, doc} <- Session.document(context.session, @namespace),
         %{id: id} <- context[:prompt_entry],
         tools = Enum.reject(request.tools, &(Tool.name(&1) in tool.pinned)),
         [_ | _] <- tools,
         catalog = Map.new(tools, &{Tool.name(&1), &1}),
         true <- replaceable?(doc, tool, id, catalog) do
      names = selector.(%{request | tools: tools}, context, tool.max_tools)

      cond do
        is_list(names) and names != [] and valid_names?(tool, names, catalog) ->
          install(tool, context.session, doc.revision, catalog, names, id)

        doc.revision > 0 ->
          # The old suggestion belonged to a different question.
          install(tool, context.session, doc.revision, catalog, [], id)

        true ->
          :manual
      end
    end
  end

  defp replaceable?(%{revision: 0}, _, _, _), do: true

  defp replaceable?(
         %{
           value: %{
             "suggested_for" => previous,
             "binding" => binding,
             "expires_at" => expires,
             "selected" => selected
           }
         },
         tool,
         id,
         catalog
       )
       when is_binary(previous) and previous != id and binding == tool.binding and
              is_integer(expires) and is_map(selected) do
    expires > now() and
      Enum.all?(selected, fn {name, digest} ->
        Map.has_key?(catalog, name) and catalog[name].digest == digest
      end)
  end

  defp replaceable?(_, _, _, _), do: false

  defp valid_names?(tool, names, catalog) do
    length(names) <= tool.max_tools and length(Enum.uniq(names)) == length(names) and
      Enum.all?(names, &Map.has_key?(catalog, &1))
  end

  defp install(tool, session, revision, catalog, names, suggested_for \\ nil) do
    selected = Map.new(names, &{&1, catalog[&1].digest})

    Session.put_document(session, @namespace, revision, %{
      "binding" => tool.binding,
      "suggested_for" => suggested_for,
      "expires_at" => now() + tool.ttl_ms,
      "selected" => selected
    })
  end

  defp summarize(matches, limit) do
    matches
    |> Enum.take(limit)
    |> Enum.map(
      &%{
        "name" => Tool.name(&1),
        "description" => String.slice(Tool.description(&1), 0, 400)
      }
    )
  end

  defp near_matches(catalog, terms, limit) do
    terms = Enum.uniq(terms)

    catalog
    |> Enum.map(fn item -> {Enum.count(terms, &matches?(item, [&1])), item} end)
    |> Enum.reject(&(elem(&1, 0) == 0))
    |> Enum.sort_by(fn {score, item} -> {-score, Tool.name(item)} end)
    |> Enum.map(&elem(&1, 1))
    |> summarize(limit)
  end

  defp matches?(tool, terms) do
    text = String.downcase(Tool.name(tool) <> " " <> Tool.description(tool))
    Enum.all?(terms, &String.contains?(text, &1))
  end

  defp discovery?(tool), do: Tool.name(tool) == "mcp_discover"

  defp enabled?(tool, name, digest, selected), do: name in tool.pinned or selected[name] == digest

  defp selection(tool, session) do
    case Session.document(session, @namespace) do
      {:ok, %{value: %{"binding" => binding, "expires_at" => expires, "selected" => selected}}}
      when binding == tool.binding and is_integer(expires) and is_map(selected) ->
        if expires > now(), do: selected, else: %{}

      _other ->
        %{}
    end
  end

  defp now, do: System.system_time(:millisecond)
end
