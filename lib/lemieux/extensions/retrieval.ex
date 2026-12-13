defmodule Lemieux.Extensions.Retrieval do
  @moduledoc false
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Hooks
  alias Lemieux.Tool
  alias Lemieux.Tool.Descriptor

  @doc false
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
  @spec query(map(), map()) :: {:ok, String.t()} | :skip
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
  @spec previous(map(), String.t()) :: {:ok, [String.t()], [String.t()]} | :skip
  def previous(ctx, namespace) do
    case SourceMemory.receipt(ctx.session, namespace) do
      {:ok, %{"sources" => [_ | _] = rows}} -> pins(rows)
      _ -> :skip
    end
  end

  @spec pins([map()]) :: {:ok, [String.t()], [String.t()]} | :skip
  def pins([]), do: :skip
  def pins(rows), do: {:ok, Enum.map(rows, & &1["key"]), Enum.map(rows, & &1["revision"])}

  # A passive or nested read cannot park an approval. A rewrite would
  # authorize different arguments than the ones we are about to use.
  @spec permitted?(struct(), map(), map()) :: boolean()
  def permitted?(tool, args, ctx) do
    call = %{id: "recall-" <> Lemieux.ID.generate(), name: Tool.name(tool), arguments: args}

    context =
      Map.merge(ctx, %{
        approval_mode: :deny,
        call_id: call.id,
        tool_descriptor: Descriptor.to_map(Tool.descriptor(tool))
      })

    Hooks.before_tool_call(context.hooks, call, context) == {:ok, args}
  end
end
