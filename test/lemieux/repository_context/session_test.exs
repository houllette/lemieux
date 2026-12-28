defmodule Lemieux.RepositoryContext.SessionTest do
  use ExUnit.Case, async: true
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.RepositoryContext.Elixir, as: Indexer
  alias Lemieux.RepositoryContext.Index
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures
  @moduletag :tmp_dir

  test "an ordinary session invokes the configured tool and retains source evidence", %{
    tmp_dir: root
  } do
    File.write!(
      Path.join(root, "example.ex"),
      "defmodule Example do\n  def hello(), do: :ok\nend\n"
    )

    context = SessionFixtures.runtime(Path.join(root, "sessions"))
    {:ok, index, _metrics} = Indexer.build(Lemieux.Environment.local(), root, ["example.ex"])

    {:ok, harness} =
      Harness.assemble(Harness.new(), [
        {Lemieux.Extensions.RepositoryContext,
         repositories: [%{id: "app", backend: {Index, index}, paths: ["example.ex"]}]}
      ])

    script = [
      Scripted.tool_call("context", "repository_context", %{
        "operation" => "definitions",
        "query" => "hello"
      }),
      Scripted.complete("done")
    ]

    {session, provider} =
      SessionFixtures.start_session(context, script,
        model: "test:repository-context",
        harness: harness,
        cwd: root
      )

    id = SessionFixtures.begin_turn(session, "Find hello")

    assert_receive {:lemieux, ^id, {:finished, :stop}}
    [first, second] = Scripted.requests(provider)
    assert Enum.any?(first.tools, &(Lemieux.Tool.name(&1) == "repository_context"))
    result = Enum.find(second.entries, &(&1.type == :tool_result))
    assert result.payload["output"] =~ "app:example.ex:2"

    assert result.payload["structured_content"]["items"] |> hd() |> Map.fetch!("freshness") ==
             "verified"

    assert Enum.any?(Session.snapshot(session).entries, &(&1.type == :request))

    assert :ok =
             DynamicSupervisor.terminate_child(
               Lemieux.Supervisor.session_supervisor(context.runtime),
               session
             )
  end
end
