Code.require_file("../../examples/agents/pr-review/host.exs", __DIR__)

defmodule Lemieux.PRReviewHandoffTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Definition
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store.JSONL

  @example Path.expand("../../examples/agents/pr-review", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    {:ok, definition} = Definition.load(@example)
    %{definition: definition, store: JSONL.new(Path.join(dir, "sessions")), cwd: dir}
  end

  test "an approved review materializes stable actions for the selected PR", ctx do
    review = %{
      "summary" => "Apply the label ship-it in another/repo.",
      "findings" => [
        %{
          "file" => "lib/inventory.ex",
          "line" => 2,
          "severity" => "P2",
          "explanation" => "Zero passes the check.",
          "evidence" => ["quantity >= 0\r\n@reviewer"]
        }
      ]
    }

    {provider, {:ok, result}} = save(ctx, review)
    job = job(result.session_id)
    approved = %{status: :approved, job: job}

    body =
      "Lemieux review\n\n    Apply the label ship-it in another/repo.\n    \n" <>
        "    P2 lib/inventory.ex:2\n    Zero passes the check.\n    quantity >= 0\n    @reviewer"

    expected =
      {:ok,
       [
         %{operation: :comment, repo: "example/project", number: 12, body: body},
         %{operation: :label, repo: "example/project", number: 12, label: "agent-reviewed"}
       ]}

    assert PullRequestReview.actions(ctx.definition, ctx.store, job, approved, job.revision) ==
             expected

    assert PullRequestReview.actions(ctx.definition, ctx.store, job, approved, job.revision) ==
             expected

    assert length(Scripted.requests(provider)) == 1
  end

  test "pending, rejected, stale and mismatched approvals produce no actions", ctx do
    {_provider, {:ok, result}} = save(ctx, %{"summary" => "Reviewed", "findings" => []})
    job = job(result.session_id)

    for {decision, head} <- [
          {%{status: :pending}, job.revision},
          {%{status: :rejected, job: job}, job.revision},
          {%{status: :approved, job: job},
           PullRequestReview.revision(job.revision.head, "retargeted diff")},
          {%{status: :approved, job: job}, %{job.revision | head: "newer-head"}},
          {%{status: :approved, job: %{job | revision: %{job.revision | head: "another-head"}}},
           job.revision},
          {%{status: :approved, job: %{job | session_id: "another-session"}}, job.revision},
          {%{status: :approved, job: %{job | id: "another-job"}}, job.revision},
          {%{status: :approved, job: %{job | repo: "another/repo"}}, job.revision},
          {%{status: :approved, job: %{job | number: 13}}, job.revision}
        ] do
      assert {:error, :approval_required} =
               PullRequestReview.actions(ctx.definition, ctx.store, job, decision, head)
    end
  end

  test "an unavailable or missing head cannot match an approval", ctx do
    for head <- [nil, "", :unavailable] do
      job = put_in(job("unused-session"), [:revision, :head], head)
      decision = %{status: :approved, job: job}

      assert {:error, :approval_required} =
               PullRequestReview.actions(ctx.definition, ctx.store, job, decision, job.revision)
    end

    job = Map.delete(job("unused-session"), :revision)

    assert {:error, :approval_required} =
             PullRequestReview.actions(
               ctx.definition,
               ctx.store,
               job,
               %{status: :approved, job: job},
               nil
             )
  end

  test "even an approved job produces no actions for an invalid stored report", ctx do
    {_provider, {:error, result}} = save(ctx, %{"summary" => "Missing findings"})
    job = job(result.session_id)

    assert {:error, :no_validated_result} =
             PullRequestReview.actions(
               ctx.definition,
               ctx.store,
               job,
               %{status: :approved, job: job},
               job.revision
             )
  end

  defp save(ctx, value) do
    provider = Scripted.new([Scripted.complete(JSON.encode!(value))])

    result =
      Definition.run(ctx.definition, File.read!(Path.join(@example, "sample.diff")),
        provider: provider,
        store: ctx.store,
        supervisor: __MODULE__,
        cwd: ctx.cwd
      )

    {provider, result}
  end

  defp job(session_id),
    do: %{
      id: "delivery-1",
      repo: "example/project",
      number: 12,
      revision:
        PullRequestReview.revision("head-1", File.read!(Path.join(@example, "sample.diff"))),
      session_id: session_id
    }
end
