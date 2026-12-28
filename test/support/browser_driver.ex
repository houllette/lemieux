defmodule LemieuxTest.BrowserDriver do
  @moduledoc false
  @behaviour Lemieux.Extensions.Browser.Driver

  @impl true
  def start(pid, config, context) when is_pid(pid), do: start({pid, :normal}, config, context)

  def start({pid, mode}, config, context) do
    send(pid, {:started, self(), context.profile_dir})

    {:ok, agent} =
      Agent.start_link(fn -> %{url: nil, text: "Ready", viewport: config.viewport} end)

    {:ok, {pid, mode, agent}, "Fixture/1"}
  end

  @impl true
  def navigate({_pid, _mode, agent}, url), do: Agent.update(agent, &%{&1 | url: url})

  @impl true
  def snapshot({_pid, mode, agent}, nonce) do
    state = Agent.get(agent, & &1)

    {:ok,
     %{
       "url" => state.url,
       "title" => "Test",
       "text" => state.text,
       "actions_truncated" => mode == :partial,
       "actions" => [
         %{"ref" => nonce <> "-1", "operation" => "click", "label" => "Save", "guard" => "opaque"}
       ]
     }}
  end

  @impl true
  def act({pid, mode, agent}, args) do
    send(pid, {:input, args})

    case mode do
      :uncertain -> {:error, "internal error"}
      :block -> Process.sleep(60_000)
      :stale -> :stale
      _ -> Agent.update(agent, &%{&1 | text: "Saved"})
    end
  end

  @impl true
  def screenshot({_, :truncated, _}), do: {:ok, <<137, 80, 78, 71, 13, 10, 26, 10>>}
  def screenshot({_, :wrong_viewport, _}), do: {:ok, image({1, 1})}
  def screenshot({_, _, agent}), do: {:ok, image(Agent.get(agent, & &1.viewport))}

  @doc "Builds a monochrome PNG with row filters and the declared viewport."
  @spec image(viewport :: {pos_integer(), pos_integer()}) :: binary()
  def image({width, height}) do
    rows = :binary.copy(<<0>>, (div(width + 7, 8) + 1) * height)

    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<width::32, height::32, 1, 0, 0, 0, 0>>) <>
      chunk("IDAT", :zlib.compress(rows)) <> chunk("IEND", "")
  end

  defp chunk(kind, bytes) do
    <<byte_size(bytes)::32, kind::binary, bytes::binary, :erlang.crc32([kind, bytes])::32>>
  end

  @impl true
  def document({_, :cross, _}),
    do: {:ok, %{"url" => "http://localhost", "html" => "refused", "ready" => true}}

  def document({_, :block, _}), do: Process.sleep(60_000)

  def document({_, _, agent}) do
    {:ok,
     %{
       "url" => Agent.get(agent, & &1.url),
       "html" => "<main>Rendered text from a primary source <a href='/help'>Next</a></main>",
       "ready" => true,
       "truncated" => false
     }}
  end

  @impl true
  def close({pid, _mode, agent}) do
    Agent.stop(agent)
    send(pid, {:closed, self()})
    :ok
  end
end
