defmodule LemieuxTest.HTTPFixture do
  @moduledoc false
  import ExUnit.Assertions, only: [assert_receive: 1]

  @doc "Runs a loopback server for the lifetime of this test."
  @spec url(handler :: function(), opts :: keyword()) :: String.t()
  def url(handler, opts \\ []) do
    {url, listener, server} = server(handler, opts)

    ExUnit.Callbacks.on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listener)
    end)

    url
  end

  @doc "Serves a streaming chat completion and exposes the incoming request."
  @spec chat_completion(observe :: (String.t(), map(), binary() -> term()), text :: String.t()) ::
          String.t()
  def chat_completion(observe, text \\ "ok") do
    url(fn path, headers, body, _socket ->
      observe.(path, headers, body)
      choice = %{index: 0, delta: %{content: text}, finish_reason: "stop"}

      %{
        status: 200,
        headers: [{"content-type", "text/event-stream"}],
        body: openai_sse([%{choices: [choice]}])
      }
    end)
  end

  @doc "Frames JSON events with a [DONE] marker, a raw error event, or no tail at all."
  @spec openai_sse(chunks :: [map()], tail :: String.t() | nil) :: String.t()
  def openai_sse(chunks, tail \\ "[DONE]") do
    body = Enum.map_join(chunks, "", &("data: " <> JSON.encode!(&1) <> "\n\n"))
    if tail, do: body <> "data: " <> tail <> "\n\n", else: body
  end

  @doc "Returns the bound port and waits for the server to stop on listener close."
  @spec loopback_port(handler :: function()) :: :inet.port_number()
  def loopback_port(handler) do
    {base, socket, pid} = server(handler)

    ExUnit.Callbacks.on_exit(fn ->
      ref = Process.monitor(pid)
      :gen_tcp.close(socket)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
    end)

    URI.parse(base).port
  end

  @spec server(handler :: function(), opts :: keyword()) :: {String.t(), port(), pid()}
  def server(handler, opts \\ []) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    pid = spawn(fn -> serve(listener, handler, Keyword.get(opts, :requests, 1)) end)

    {"http://127.0.0.1:#{port}", listener, pid}
  end

  defp serve(_listener, _handler, 0), do: :ok

  defp serve(listener, handler, remaining) do
    # The test owns the listener. Its exit or an explicit close wakes accept.
    # A timer can retire the server while a slow client is still starting,
    # leaving it connected to a listening socket with nobody to answer.
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      {:ok, head, rest} = read_head(socket, 10_000)
      [request | lines] = String.split(head, "\r\n")
      headers = headers(lines)
      body = read_body(socket, rest, String.to_integer(headers["content-length"] || "0"))
      send_response(socket, invoke(handler, request, lines, headers, body, socket))
      :gen_tcp.close(socket)
      serve(listener, handler, remaining - 1)
    end
  end

  defp invoke(handler, _request, _lines, headers, body, socket) when is_function(handler, 3),
    do: handler.(headers, body, socket)

  defp invoke(handler, request, lines, headers, body, socket) do
    [_method, path, _version] = String.split(request, " ")

    # Keep individual header lines for tests that must detect duplicates.
    if is_function(handler, 5),
      do: handler.(path, headers, body, socket, lines),
      else: handler.(path, headers, body, socket)
  end

  defp headers(lines) do
    Map.new(lines, fn line ->
      [key, value] = String.split(line, ":", parts: 2)
      {String.downcase(key), String.trim(value)}
    end)
  end

  @doc "Writes the response inside a handler when a disconnected client must fail the send."
  @spec send_response!(socket :: :gen_tcp.socket(), response :: map()) :: :sent
  def send_response!(socket, response) do
    :ok = send_response(socket, response)
    :sent
  end

  defp send_response(_socket, :sent), do: :ok

  defp send_response(socket, response) do
    content_type =
      List.keyfind(response.headers, "content-type", 0, {nil, "application/json"}) |> elem(1)

    headers =
      for {name, value} <- response.headers,
          name != "content-type",
          do: [name, ": ", value, "\r\n"]

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{response.status} OK\r\ncontent-type: #{content_type}\r\n",
      headers,
      "content-length: #{byte_size(response.body)}\r\nconnection: close\r\n\r\n",
      response.body
    ])
  end

  @doc "Reads through the header delimiter, retaining any body bytes in the same packet."
  @spec read_head(socket :: :gen_tcp.socket(), timeout :: timeout()) ::
          {:ok, binary(), binary()} | {:error, term()}
  def read_head(socket, timeout), do: read_head(socket, timeout, "")

  defp read_head(socket, timeout, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        with {:ok, more} <- :gen_tcp.recv(socket, 0, timeout) do
          read_head(socket, timeout, acc <> more)
        end
    end
  end

  defp read_body(_socket, acc, length) when byte_size(acc) >= length, do: acc

  defp read_body(socket, acc, length) do
    {:ok, bytes} = :gen_tcp.recv(socket, length - byte_size(acc), 10_000)
    read_body(socket, acc <> bytes, length)
  end
end
