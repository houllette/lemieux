defmodule Lemieux.A2A.Request do
  @moduledoc false
  alias Lemieux.A2A.Message

  @doc "Builds request parameters from text or a complete A2A message."
  @spec send_message(message :: String.t() | map(), opts :: keyword()) :: map()
  def send_message(message, opts),
    do:
      metadata(%{"message" => Message.new(message), "configuration" => configuration(opts)}, opts)

  @doc "Builds a task lookup including any requested history limit."
  @spec get_task(id :: String.t(), opts :: keyword()) :: map()
  def get_task(id, opts),
    do: Map.take(configuration(opts), ["historyLength"]) |> Map.put("id", id)

  @doc "Builds a cancellation request with the caller's metadata."
  @spec cancel_task(id :: String.t(), opts :: keyword()) :: map()
  def cancel_task(id, opts), do: metadata(%{"id" => id}, opts)

  @doc "Applies tenant routing while checking the caller's parameters."
  @spec route(params :: map(), tenant :: String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  # Caller-supplied filters and configs must not change the selected interface.
  def route(%{"tenant" => other}, tenant) when other != tenant,
    do: {:error, "tenant does not match the selected interface"}

  def route(params, nil), do: {:ok, Map.delete(params, "tenant")}
  def route(params, tenant), do: {:ok, Map.put(params, "tenant", tenant)}

  defp configuration(opts) do
    mapping = [
      return_immediately: "returnImmediately",
      history_length: "historyLength",
      accepted_output_modes: "acceptedOutputModes",
      push_config: "taskPushNotificationConfig"
    ]

    for {key, field} <- mapping, Keyword.has_key?(opts, key), into: %{}, do: {field, opts[key]}
  end

  defp metadata(params, opts) do
    if Keyword.has_key?(opts, :metadata),
      do: Map.put(params, "metadata", opts[:metadata]),
      else: params
  end
end
