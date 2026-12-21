defmodule Lemieux.Extensions.Retrieval do
  @moduledoc """
  Helpers for extensions that add cited evidence to an ordinary user turn.

  Use `ordinary_turn?/1` before selection, `query/2` for the user's own
  words and `permitted?/3` on the exact offered tool and arguments before
  each read. On retry, `previous/2` recovers the selection for a fresh
  authorization and revision check by `Lemieux.Extensions.SourceMemory`.
  These helpers do not grant access or contact a service.
  """

  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Hooks
  alias Lemieux.Tool
  alias Lemieux.Tool.Descriptor

  @doc "Whether this is a direct, untransformed user turn in the root session."
  @spec ordinary_turn?(context :: map()) :: boolean()
  def ordinary_turn?(
        %{
          session_id: id,
          root_session_id: id,
          current_input: %{source: source, transformed?: false}
        } = ctx
      ) do
    is_nil(Map.get(ctx, :aside)) and
      source in [:unknown, :direct_interactive, :host_rpc, :queued_follow_up, :queued_steer]
  end

  def ordinary_turn?(_ctx), do: false

  # Only use the original user's words. An attachment, pipe, notification,
  # transformed prompt or tool result must not trigger a search on its own.
  @doc "Extract a single, bounded authored range from the original user prompt."
  @spec query(entry :: map(), context :: map()) :: {:ok, String.t()} | :skip
  def query(%{type: :user, payload: %{"text" => text}} = entry, ctx) do
    with true <-
           Index.eligible?(entry) and ctx.original_entry?.(entry) and
             ctx.prompt_entry.id == entry.id,
         q when is_binary(q) and byte_size(q) in 1..1024 <-
           authored(text, entry.meta["authored_ranges"]),
         true <- String.valid?(q) and String.trim(q) != "" do
      {:ok, q}
    else
      _ -> :skip
    end
  end

  def query(_, _), do: :skip

  defp authored(text, nil), do: text

  defp authored(text, [[start, len]])
       when is_integer(start) and start >= 0 and len in 1..1024 and start + len <= byte_size(text),
       do: binary_part(text, start, len)

  defp authored(_, _), do: nil

  # Recheck the exact earlier reference. Searching again could select a
  # different source while replaying a failed provider attempt.
  @doc "Recover the source keys and revisions from the last delivery receipt."
  @spec previous(context :: map(), namespace :: String.t()) ::
          {:ok, [String.t()], [String.t()]} | :skip
  def previous(ctx, namespace) do
    case SourceMemory.receipt(ctx.session, namespace) do
      {:ok, %{"sources" => [_ | _] = rows}} -> pins(rows)
      _ -> :skip
    end
  end

  @doc false
  @spec pins(rows :: [map()]) :: {:ok, [String.t()], [String.t()]} | :skip
  def pins([]), do: :skip
  def pins(rows), do: {:ok, Enum.map(rows, & &1["key"]), Enum.map(rows, & &1["revision"])}

  # A passive or nested read cannot park an approval. A rewrite would
  # authorize different arguments than the ones we are about to use.
  @doc "Require an unchanged allow decision with no interactive approval."
  @spec permitted?(tool :: struct(), arguments :: map(), context :: map()) :: boolean()
  def permitted?(tool, args, ctx), do: permission(tool, ctx).(args)

  # The descriptor and effective wave context are fixed for this reader.
  # A large journal can need hundreds of *independent* policy decisions.
  # Share only the descriptor. Every check gets a new call ID and runs
  # the hooks again, including after an encoder returns.
  @doc false
  @spec permission(tool :: struct(), context :: map()) :: (map() -> boolean())
  def permission(tool, ctx) do
    name = Tool.name(tool)
    prefix = "recall-" <> Lemieux.ID.generate() <> "-"
    descriptor = Descriptor.to_map(Tool.descriptor(tool))
    context = Map.merge(ctx, %{approval_mode: :deny, tool_descriptor: descriptor})

    fn args ->
      id = prefix <> Integer.to_string(System.unique_integer([:positive]))
      call = %{id: id, name: name, arguments: args}

      Hooks.before_tool_call(context.hooks, call, Map.put(context, :call_id, call.id)) ==
        {:ok, args}
    end
  end
end
