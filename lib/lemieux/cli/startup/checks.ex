defmodule Lemieux.CLI.Startup.Checks do
  @moduledoc false

  alias Lemieux.CLI
  alias Lemieux.CLI.Errors
  alias Lemieux.CLI.Models
  alias Lemieux.CLI.Options
  alias Lemieux.CLI.Runtime
  alias Lemieux.ModelCatalog
  alias Lemieux.ModelSpec

  @doc "Returns true when the host, gateway, named route, or --base-url owns model routing."
  @spec host_route?(options :: Options.t(), opts :: keyword()) :: boolean()
  def host_route?(%Options{} = options, opts) when is_list(opts) do
    Keyword.has_key?(opts, :provider) or options.ixway != nil or options.host.route != nil or
      options.base_url != nil
  end

  @doc """
  Resolves the startup model unless a host route owns model selection.

  A host that supplied its own provider, gateway, named route, or `--base-url`
  keeps the model it asked for rather than switching to a remembered model or
  local Ollama.
  """
  @spec resolve_model(options :: Options.t(), opts :: keyword()) :: Options.t()
  def resolve_model(%Options{} = options, opts) when is_list(opts) do
    if host_route?(options, opts),
      do: options,
      else: options |> Models.resolve(opts) |> Models.local(opts)
  end

  @doc "Validates that the selected model resolves in the catalog when lmx routes it directly."
  @spec model_spec(options :: Options.t(), opts :: keyword()) ::
          :ok | {:error, :usage, String.t()}
  def model_spec(%Options{} = options, opts) when is_list(opts) do
    if host_route?(options, opts) or options.resume != nil or
         ModelSpec.provider(options.model) == "ixway" or Runtime.route?(opts, options.model) do
      :ok
    else
      case ModelCatalog.resolve(options.model) do
        {:ok, _model} ->
          :ok

        {:error, reason} ->
          {:error, :usage,
           Errors.describe({:unknown_model, options.model, reason}, program: CLI.program(opts))}
      end
    end
  end

  @doc "Rejects invocations that request both `--continue` and `--resume`."
  @spec one_of_continue_or_resume(options :: Options.t()) :: :ok | {:error, String.t()}
  def one_of_continue_or_resume(%Options{host: %{continue: true}, resume: resume})
      when is_binary(resume),
      do: {:error, "use --continue or --resume, not both"}

  def one_of_continue_or_resume(%Options{}), do: :ok
end
