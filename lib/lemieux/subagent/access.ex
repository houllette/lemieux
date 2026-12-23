defmodule Lemieux.Subagent.Access do
  @moduledoc false

  # A capability can outlive its coordinator. Keep the original callback and
  # the exact set of child ids at the owning session, outside the ref and the
  # transcript. Editing a ref must never select a different child or policy.
  @doc "Builds a bounded access context from the group's state."
  @spec new(state :: map()) :: map()
  def new(state) do
    %{
      group_id: state.id,
      parent_session_id: state.parent_id,
      root_session_id: state.root_id,
      children: Enum.map(state.order, &{&1, state.children[&1].request.definition.id}),
      authorize: state.authorize
    }
  end

  @doc "Applies the host authorization decision to a group or child action."
  @spec allow(access :: map(), action :: atom(), child_id :: String.t() | nil) ::
          :ok | {:error, term()}
  def allow(access, action, child_id) do
    case List.keyfind(access.children, child_id, 0) do
      {^child_id, definition_id} -> decide(access, action, child_id, definition_id)
      nil when is_nil(child_id) -> decide(access, action, nil, nil)
      nil -> {:error, :unauthorized}
    end
  end

  defp decide(%{authorize: nil}, _action, _child_id, _definition_id), do: :ok

  defp decide(access, action, child_id, definition_id) do
    context =
      access
      |> Map.take([:group_id, :parent_session_id, :root_session_id])
      |> Map.merge(%{child_id: child_id, definition_id: definition_id})

    case access.authorize.(action, context) do
      :ok -> :ok
      {:error, reason} -> {:error, {:denied, reason}}
      other -> {:error, {:denied, other}}
    end
  rescue
    error -> {:error, {:denied, Exception.message(error)}}
  catch
    _kind, _reason -> {:error, {:denied, :authorize_failed}}
  end
end
