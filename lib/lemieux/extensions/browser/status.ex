defmodule Lemieux.Extensions.Browser.Status do
  @moduledoc false
  @behaviour Lemieux.Contribution

  alias Lemieux.Environment
  alias Lemieux.Environment.Sandbox
  alias Lemieux.Extensions.Browser.Local
  alias Lemieux.Extensions.Browser.Policy

  @impl true
  def status(:disabled, _context), do: %{state: :unavailable, message: "Browser disabled"}

  def status(config, %{environment: env}) do
    cond do
      config.driver ->
        %{state: :ready, message: "Host browser driver configured"}

      Environment.local_files(env) == :custom or
          (not config.local_process and Sandbox.describe(env) != nil) ->
        %{state: :unavailable, message: "This environment requires a host browser driver"}

      true ->
        local(config, Local.resolve(config.engine, config.executable, config.sha256))
    end
  end

  defp local(config, {:ok, _path}) do
    engine = if config.sha256, do: "#{config.engine} (verified)", else: to_string(config.engine)
    ready(config, engine)
  end

  defp local(%{provision: fun} = config, {:error, :missing_executable})
       when is_function(fun, 0) do
    ready(config, "#{config.engine} (installs on first use)")
  end

  defp local(_config, {:error, :unexpected_build}),
    do: %{state: :unavailable, message: "Browser executable differs from the pinned digest"}

  defp local(config, {:error, _}) do
    %{
      state: :unavailable,
      message: "#{config.engine} executable missing. Check lmx browser status."
    }
  end

  defp ready(config, engine) do
    mode = if config.input, do: "input on", else: "input off"
    label = Policy.label(config.origins)
    scope = if byte_size(label) <= 160, do: label, else: "#{length(config.origins)} exact origins"
    %{state: :ready, message: "#{engine} · #{mode} · #{scope}"}
  end
end
