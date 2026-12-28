defmodule LemieuxTest.Analysis do
  @moduledoc false
  @behaviour Lemieux.Tool.Configured

  alias Lemieux.Background
  alias Lemieux.Tool
  alias Lemieux.Tool.Result

  defstruct [:owner]

  @impl true
  @spec name(tool :: struct()) :: String.t()
  def name(_), do: "analyze"

  @impl true
  @spec description(tool :: struct()) :: String.t()
  def description(_), do: "A gated read-only analysis fixture"

  @impl true
  @spec schema(tool :: struct()) :: map()
  def schema(_), do: %{"type" => "object", "properties" => %{}}

  @impl true
  @spec read_only?(tool :: struct()) :: boolean()
  def read_only?(_), do: true

  @impl true
  @spec run(tool :: struct(), args :: Tool.args(), context :: Tool.context()) :: Tool.run_return()
  def run(tool, _args, context) do
    {:ok, id} =
      Background.start(
        supervisor: context.supervisor,
        session_id: context.session_id,
        root_session_id: context.root_session_id,
        owner: context.session,
        command: "read-only analysis",
        cwd: context.cwd,
        environment: context.environment,
        runner: fn _, _ ->
          send(tool.owner, {:analysis, self(), context.session_id})

          receive do
            :finish -> {:ok, "COUNT=3", 0}
            {:finish, output} -> {:ok, output, 0}
          after
            60_000 -> {:error, :fixture_held_too_long}
          end
        end
      )

    {:ok,
     Result.new("Started; yield until completion.",
       structured_content: %{"task_id" => id, "status" => "running"}
     )}
  end
end
