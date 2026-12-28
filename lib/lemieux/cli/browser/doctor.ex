defmodule Lemieux.CLI.Browser.Doctor do
  @moduledoc false

  alias Lemieux.Extensions.Browser
  alias Lemieux.Supervisor, as: Sup

  @html """
  <!doctype html><meta charset="utf-8"><title>lmx browser doctor</title>
  <button onclick="this.textContent='Browser check complete'">Run check</button>
  """

  @doc "Exercises navigation, a click and a visible assertion against a temporary loopback page."
  @spec run(settings :: keyword(), context :: map()) :: {:ok, map()} | {:error, term()}
  def run(settings, context) do
    case :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :http_bin]) do
      {:ok, listener} -> check(listener, settings, context)
      {:error, _} -> {:error, "could not open a loopback test page"}
    end
  end

  defp check(listener, settings, context) do
    {:ok, port} = :inet.port(listener)
    origin = "http://127.0.0.1:#{port}"
    # Browsers can preconnect before sending a request. A lone acceptor
    # blocked on that socket can keep the real page waiting forever.
    tasks =
      for _ <- 1..4,
          do:
            Task.Supervisor.async(
              Sup.task_supervisor(context.supervisor),
              fn -> serve(listener) end
            )

    plan = %{
      "schema_version" => 1,
      "url" => origin <> "/",
      "steps" => [
        %{"action" => "click", "label" => "Run check"},
        %{"action" => "verify", "text" => "Browser check complete"}
      ]
    }

    try do
      Browser.verify(
        plan,
        Keyword.merge(settings, origins: [origin], render: false, input: true),
        context
      )
    after
      :gen_tcp.close(listener)
      Enum.each(tasks, &Task.shutdown(&1, :brutal_kill))
    end
  end

  defp serve(listener) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      with {:ok, {:http_request, :GET, _, _}} <- :gen_tcp.recv(socket, 0, 5_000) do
        :gen_tcp.send(socket, [
          "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n",
          "Content-Length: #{byte_size(@html)}\r\n\r\n",
          @html
        ])
      end

      :gen_tcp.close(socket)
    end
  end
end
