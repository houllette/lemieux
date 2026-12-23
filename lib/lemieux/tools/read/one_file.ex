defmodule Lemieux.Tools.Read.OneFile do
  @moduledoc """
  A read tool restricted to one assigned path.

  The schema tells the model which path it can use. The execution check
  applies to the effective arguments after hooks and approvals. Normal file
  confinement, output limits and observation metadata still come from read.
  """

  @behaviour Lemieux.Tool.Configured

  alias Lemieux.Tools.Read

  @enforce_keys [:path]
  defstruct [:path]

  @type t :: %__MODULE__{path: Path.t()}

  @impl true
  def name(_tool), do: Read.name()

  @impl true
  def description(_tool),
    do: "Read numbered lines from the assigned file. Use offset and limit to narrow the window."

  @impl true
  def schema(tool), do: put_in(Read.schema(), ["properties", "path", "enum"], [tool.path])

  @impl true
  def metadata(_tool), do: put_in(Read.metadata(), [:effects, :resource_types], ["file"])

  @impl true
  def parallel_safe?(_tool), do: true

  @impl true
  def read_only?(_tool), do: true

  @impl true
  def run(%{path: path}, %{"path" => path} = args, context),
    do: Read.run(args, Map.put(context, :read_file_only, true))

  def run(_tool, _args, _context), do: {:error, "Only the file named in this lookup may be read."}
end
