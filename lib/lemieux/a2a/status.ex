defmodule Lemieux.A2A.Status do
  @moduledoc false

  # A2A §5.4. HTTP and gRPC statuses are many-to-one. ErrorInfo, not a
  # peer's free-form error message, distinguishes the protocol reasons.
  @codes %{
    "TaskNotFound" => {404, 5, "NOT_FOUND"},
    "MethodNotFound" => {404, 12, "UNIMPLEMENTED"},
    "Unauthenticated" => {401, 16, "UNAUTHENTICATED"},
    "InvalidAgentResponse" => {500, 13, "INTERNAL"},
    "InternalError" => {500, 13, "INTERNAL"},
    "TaskNotCancelable" => {400, 9, "FAILED_PRECONDITION"},
    "PushNotificationNotSupported" => {400, 9, "FAILED_PRECONDITION"},
    "UnsupportedOperation" => {400, 9, "FAILED_PRECONDITION"},
    "ExtendedAgentCardNotConfigured" => {400, 9, "FAILED_PRECONDITION"},
    "ExtensionSupportRequired" => {400, 9, "FAILED_PRECONDITION"},
    "VersionNotSupported" => {400, 9, "FAILED_PRECONDITION"},
    "ContentTypeNotSupported" => {400, 3, "INVALID_ARGUMENT"},
    "InvalidParams" => {400, 3, "INVALID_ARGUMENT"},
    "InvalidRequest" => {400, 3, "INVALID_ARGUMENT"},
    "ParseError" => {400, 3, "INVALID_ARGUMENT"}
  }

  @type_url "type.googleapis.com/google.rpc.ErrorInfo"
  @domain "a2a-protocol.org"

  @doc "Builds the structured error detail for an A2A reason."
  @spec info(name :: String.t()) :: map()
  def info(name) do
    %{
      "@type" => @type_url,
      "reason" => name |> Macro.underscore() |> String.upcase(),
      "domain" => @domain,
      "metadata" => %{"name" => name}
    }
  end

  @doc "Finds the A2A reason in a list of status details."
  @spec reason(details :: term()) :: String.t() | nil
  def reason(details) when is_list(details) do
    Enum.find_value(details, fn
      %{"@type" => @type_url, "reason" => reason, "domain" => @domain} when is_binary(reason) ->
        if Enum.any?(Map.keys(@codes), &(info(&1)["reason"] == reason)), do: reason

      _ ->
        nil
    end)
  end

  def reason(_), do: nil

  @doc "Maps an A2A error to the status format of the selected binding."
  @spec error(binding :: :http | :grpc, name :: String.t(), message :: String.t()) :: map()
  def error(binding, name, message) do
    {http, grpc, status} = Map.get(@codes, name, @codes["InternalError"])
    fields = %{"message" => message, "details" => [info(name)]}

    case binding do
      :http -> Map.merge(fields, %{"code" => http, "status" => status})
      :grpc -> Map.put(fields, "code", grpc)
    end
  end
end
