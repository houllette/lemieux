defmodule Lemieux.MCP.Auth.Response do
  @moduledoc false

  @doc "Decodes an OAuth token or registration response."
  @spec decode(result :: {:ok, Req.Response.t()} | {:error, term()}) ::
          {:ok, map()} | {:error, String.t()}
  def decode({:ok, %{status: status, body: body}}) when status in 200..299 and is_map(body),
    do: {:ok, body}

  def decode({:ok, %{status: status, body: body}}),
    do: {:error, "HTTP #{status}: #{describe_body(body)}"}

  def decode({:error, %{__exception__: true} = reason}), do: {:error, Exception.message(reason)}
  def decode({:error, reason}), do: {:error, inspect(reason)}

  # Preserve the OAuth error name so callers can distinguish a bad redirect
  # URI from other invalid client metadata even without a description.
  defp describe_body(%{"error" => error} = body),
    do: Enum.join([error, Map.get(body, "error_description")], " — ")

  defp describe_body(body) when is_map(body), do: inspect(body)
  defp describe_body(body), do: to_string(body)
end
