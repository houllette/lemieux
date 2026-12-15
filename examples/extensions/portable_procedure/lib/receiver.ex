defmodule PortableProcedure.Receiver do
  @moduledoc """
  A receiving lmx host for the unconfirmed, on-demand procedure.

  Keep the Scripted agent's source identity. Bind a new version of the same
  files to the receiving runtime, task workspace and model. The caller reviews
  that identity outside the archive and supplies a fresh pin in personal
  extension options. A source pin alone could authorize an untested model.

  lmx initializes extensions before the first request. Check the actual
  request again on every turn, including after a resume or model change.
  The host remains responsible for its route, credentials and tool policy.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]

  alias Lemieux.Contract
  alias Lemieux.Harness
  alias Lemieux.Learning.Asset
  alias Lemieux.Learning.Asset.Extension
  alias Lemieux.Learning.Asset.Source
  alias Lemieux.Tool

  @doc "Computes review material without approving, loading or selecting the skill."
  @spec review(source :: Path.t(), model :: String.t(), cwd :: Path.t()) ::
          {:ok, map()} | {:error, term()}
  def review(source, model, cwd) do
    workspace = workspace_digest(cwd)

    with {:ok, version, _files, _context, origin} <- rebind(source, model, workspace) do
      {:ok,
       %{
         "source_sha256" => origin,
         "asset_sha256" => version.digest,
         "model" => model,
         "workspace_sha256" => workspace
       }}
    end
  end

  @impl true
  def init(opts) do
    with %{
           "model" => model,
           "workspace_sha256" => workspace,
           "source_sha256" => origin,
           "approved_sha256" => pin
         } = config
         when map_size(config) == 4 <- opts[:config],
         {:ok, source} <- source(opts[:source]),
         {:ok, version, files, context, ^origin} <- rebind(source, model, workspace),
         {:ok, asset} <-
           Extension.init(
             version: version,
             root: files,
             context: %{context | approved_digests: [pin]}
           ) do
      {:ok, %{asset: asset, model: model, workspace: workspace, origin: origin}}
    else
      _ -> {:error, :current_receiving_approval_required}
    end
  end

  @impl true
  def apply(harness, state) do
    harness
    |> Extension.apply(state.asset)
    |> PortableProcedure.audit()
    |> Harness.append_hooks(prepare_next_turn: &check_request(&1, &2, state))
  end

  @impl true
  def describe(state) do
    state.asset |> Extension.describe() |> Map.put("source_sha256", state.origin)
  end

  defp source(nil) do
    case :code.priv_dir(:portable_procedure) do
      {:error, _} = error -> error
      dir -> {:ok, Path.join(List.to_string(dir), "learned")}
    end
  end

  # An embedding host can supply a scratch root. CLI options are always
  # nested inside :config and cannot select arbitrary source directories.
  defp source(path) when is_binary(path), do: {:ok, path}

  defp rebind(source, model, workspace) do
    with {:ok, %{content: %{"kind" => "skill"} = content} = origin, files} <-
           Source.read(source, PortableProcedure.context()),
         context = context(origin.digest, model, workspace),
         attrs = Map.take(content, ~w(kind payload files requires_tools triggers)),
         {:ok, version} <- Asset.new(attrs, context) do
      # Reassembly of an unchanged selection must not look like a new
      # extension to a resumed session. Its digest already binds the origin.
      derived = %{version | id: "asset_" <> version.digest, parent_id: origin.id}
      {:ok, derived, files, context, origin.digest}
    else
      _ -> {:error, :invalid_procedure_source}
    end
  end

  defp context(origin, model, workspace) do
    binding = %{
      "runtime_sha256" =>
        Contract.digest(%{
          "lemieux" => Lemieux.version(),
          "elixir" => System.version(),
          "otp" => System.otp_release(),
          "origin" => origin
        }),
      "model" => model,
      "environment_sha256" => workspace
    }

    %{PortableProcedure.context() | scope: %{"id" => "portable-receiver"}, binding: binding}
  end

  defp workspace_digest(cwd), do: Contract.sha256(Path.expand(cwd))

  defp check_request(request, %{cwd: cwd}, state) do
    names = Enum.map(request.tools, &Tool.name/1)
    required = ["skill" | state.asset.version.content["requires_tools"]]

    if request.model == state.model and workspace_digest(cwd) == state.workspace and
         required -- names == [],
       do: {:ok, request},
       else: {:deny, "The procedure approval does not cover this workspace, model or tool set."}
  end
end
