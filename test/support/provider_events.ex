defmodule LemieuxTest.ProviderEvents do
  @moduledoc false

  @doc "Returns only events already emitted under this tag, in delivery order."
  @spec drain(tag :: :event | reference()) :: list()
  def drain(tag \\ :event), do: drain(tag, [])

  defp drain(tag, events) do
    receive do
      {^tag, event} -> drain(tag, [event | events])
    after
      0 -> Enum.reverse(events)
    end
  end
end
