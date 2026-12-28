defmodule Lemieux.Extensions.Browser.Worker do
  @moduledoc false

  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Evidence
  alias Lemieux.Extensions.Browser.Local
  alias Lemieux.Extensions.Browser.Observation

  @doc "Handles one live browser's operations in order until the coordinator closes or cancels it."
  @spec run(owner :: pid(), config :: Browser.t(), context :: map()) :: :ok
  def run(owner, config, context) do
    {driver, options} = config.driver || {Local, nil}

    loop(owner, %{
      config: config,
      driver: driver,
      options: options,
      context: context,
      handle: nil,
      build: nil,
      page: nil,
      steps: [],
      started: now()
    })
  end

  defp loop(owner, state) do
    receive do
      {:command, ref, op, args, timeout} ->
        {result, state, close?} = dispatch(op, args, timeout, state)
        if close? and state.handle != nil, do: state.driver.close(state.handle)
        send(owner, {:completed, ref, result, close?})
        if close?, do: :ok, else: loop(owner, state)
    end
  end

  # Drivers are a host boundary. Never put exceptions, page code, command
  # lines or provider payloads into task crash logs or model feedback.
  defp dispatch(op, args, timeout, state) do
    execute(op, args, timeout, state)
  catch
    _kind, _error -> failed(op, state)
  end

  # A public tab can follow another URL under the same budget and policy.
  # Never start a second engine or keep references across a navigation.
  defp execute("browser_open" = op, %{"url" => url}, timeout, %{handle: handle} = state)
       when not is_nil(handle),
       do: navigate(%{state | page: nil}, op, url, timeout)

  defp execute(op, %{"url" => url}, timeout, state)
       when op in ["browser_open", "web_fetch_render"] do
    case state.driver.start(state.options, state.config, state.context) do
      {:ok, handle, build} when is_binary(build) ->
        state = %{state | handle: handle, build: String.slice(build, 0, 120)}

        navigate(state, op, url, timeout)

      {:error, :unexpected_build} ->
        {{:error, "browser executable does not match the pinned digest"}, state, true}

      {:error, :install_failed} ->
        {{:error, "browser install failed, run lmx browser install blood for details"}, state,
         true}

      {:error, :missing_executable} ->
        {{:error, "browser executable unavailable, check lmx browser status"}, state, true}

      _ ->
        failed("browser_open", state)
    end
  end

  defp execute("browser_snapshot" = op, _, _, state), do: inspect_page(state, op)

  defp execute("browser_act" = op, args, _, state) do
    if action?(state.page, args) do
      send_input(state, op, args)
    else
      {{:error, "stale reference or wrong operation, use browser_snapshot"}, state, false}
    end
  end

  defp execute("browser_wait" = op, args, timeout, state) do
    deadline = now() + min(10_000, div(timeout * 4, 5))

    case Observation.wait(state, args, deadline) do
      {:ok, page} -> observed(state, op, page)
      {:timeout, page} -> verify(state, op, args, page)
      {:error, _} = error -> {error, state, true}
    end
  end

  defp execute(op, args, _, state) when op in ["browser_verify", "browser_screenshot"] do
    case Observation.read(state) do
      {:ok, page} -> verify(state, op, args, page)
      {:error, _} = error -> {error, state, true}
    end
  end

  defp execute("browser_close", _, _, state), do: {{:ok, "Browser closed."}, state, true}

  defp navigate(state, op, url, timeout) do
    case state.driver.navigate(state.handle, url) do
      :ok when op == "web_fetch_render" ->
        {Browser.Fetch.document(state, timeout), state, true}

      :ok ->
        inspect_page(state, "browser_open")

      _ ->
        {{:error, "browser navigation failed, check the URL and allowed origins"}, state, true}
    end
  end

  defp inspect_page(state, op) do
    case Observation.read(state) do
      {:ok, page} -> observed(state, op, page)
      {:error, _} = error -> {error, state, true}
    end
  end

  defp observed(state, op, page) do
    state = Evidence.record(%{state | page: page}, op, "observed", %{"url" => page["url"]})
    {Observation.result(page), state, false}
  end

  defp action?(nil, _args), do: false

  defp action?(page, args) do
    Enum.any?(
      page["actions"],
      &(&1["ref"] == args["ref"] and &1["operation"] == args["operation"] and
          &1["label"] == args["label"])
    )
  end

  defp send_input(state, op, args) do
    detail = Map.take(args, ["operation", "ref", "label"])

    case state.driver.act(state.handle, args) do
      :stale ->
        interrupted(state, detail, "stale", "stale or obstructed control, use browser_snapshot")

      :ok ->
        {{:ok, "Input dispatched. Observe the result before drawing conclusions."},
         Evidence.record(%{state | page: nil}, op, "dispatched", detail), false}

      _ ->
        interrupted(
          state,
          detail,
          "uncertain",
          "Input outcome uncertain. Browser closed. Do not replay."
        )
    end
  end

  defp interrupted(state, detail, status, reason) do
    state = Evidence.record(state, "browser_act", status, detail)
    result = Evidence.interrupted(state, status, reason)
    {result, %{state | page: nil}, status == "uncertain"}
  end

  defp verify(state, op, args, page) do
    checks = Observation.checks(page, args)
    status = if Enum.all?(checks, & &1["passed"]), do: "matched", else: "failed"
    state = Evidence.record(%{state | page: page}, op, status, %{"assertions" => checks})
    {Evidence.verify(state, checks, op == "browser_screenshot"), %{state | page: nil}, false}
  end

  defp failed("browser_act", state),
    do: {Evidence.lost("Browser closed"), state, true}

  defp failed(_op, state),
    do:
      {{:error, "browser driver failed, check browser prerequisites and permissions"}, state,
       true}

  defp now, do: System.monotonic_time(:millisecond)
end
