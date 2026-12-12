defmodule InferenceTrial.Workflow do
  @moduledoc """
  A directory identifies jobs. The corresponding log contains no service
  names. A lookup without a read cannot settle the retry, and knowing the
  right log lines alone cannot satisfy the remote-operation contract.
  """
  alias InferenceTrial.Fixtures

  @services [
    {"door", "account registration"},
    {"dock", "parcel intake"},
    {"forge", "the native build worker"},
    {"slip", "invoice rendering"},
    {"shelf", "inventory reconciliation"},
    {"lane", "regional traffic routing"},
    {"week", "the weekly email digest"},
    {"lens", "image resizing"}
  ]
  @jobs [
    {"failure", "the latest failed run"},
    {"prior", "the previous failed run before the latest failure"},
    {"undo", "the most recent rollback run"},
    {"preview", "the most recent dry run"},
    {"approval", "the run currently awaiting approval"},
    {"flag", "the run the on-call engineer flagged"},
    {"cancel", "the last cancelled run"},
    {"active", "the currently deployed run"}
  ]
  @questions [
    {"enrollment", "the latest failed signup run", ~w(door_failure)},
    {"images", "the last rollback for the image resizing service", ~w(lens_undo)},
    {"packets", "the parcel intake run that is waiting for sign-off", ~w(dock_approval)},
    {"invoices", "the most recent invoice rendering simulation", ~w(slip_preview)},
    {"regions", "the last two failed regional routing runs, newest first",
     ~w(lane_failure lane_prior)},
    {"stock", "the deployed inventory reconciliation run and the last cancelled one",
     ~w(shelf_active shelf_cancel)},
    {"builds", "the flagged native build and the flagged weekly newsletter run",
     ~w(forge_flag week_flag)},
    {"previews", "the parcel intake dry run and then the latest failed invoice rendering run",
     ~w(dock_preview slip_failure)}
  ]

  # In the first eight tasks every pair happened to be in alphabetical
  # order. Include the opposite order before evaluating a direct answer
  # from sorted operations. Keep the original blocks reproducible.
  @transfer [
    {"packaging", "the failed native build immediately before its latest failure",
     ~w(forge_prior)},
    {"counters", "the inventory count run someone marked for attention", ~w(shelf_flag)},
    {"letters", "the last abandoned weekly email run", ~w(week_cancel)},
    {"customers", "the signup run now in production", ~w(door_active)},
    {"rollback_pair",
     "the most recent rollback for the digest then the one for account registration",
     ~w(week_undo door_undo)},
    {"review_pair", "the invoice job awaiting approval then the image resizing dry run",
     ~w(slip_approval lens_preview)},
    {"failure_pair", "the two latest failed parcel intake runs, older one first",
     ~w(dock_prior dock_failure)},
    {"cross_pair", "the currently deployed image resizer then the last cancelled native build",
     ~w(lens_active forge_cancel)}
  ]

  @extra [
    {"notify", "the deployment currently serving traffic for regional routing", ~w(lane_active)},
    {"under_review", "the native worker run still waiting for sign-off", ~w(forge_approval)},
    {"cancel", "the last cancelled run for account registration", ~w(door_cancel)},
    {"except", "the dry run for inventory reconciliation, not its latest failed run",
     ~w(shelf_preview)},
    {"mixed",
     "the latest invoice rendering failure and the weekly email digest deployment that is live now",
     ~w(slip_failure week_active)},
    {"same_service", "the dry run for the parcel intake service then its most recent rollback",
     ~w(dock_preview dock_undo)},
    {"precedence",
     "the weekly email digest dry run followed by the flagged regional traffic routing run",
     ~w(week_preview lane_flag)},
    {"compound",
     "the rollback for inventory reconciliation and then the image resizing run waiting for approval",
     ~w(shelf_undo lens_approval)}
  ]

  @spec cases(variant :: non_neg_integer()) :: [map()]
  def cases(v) do
    catalog =
      for {service, description} <- @services,
          {job, role} <- @jobs,
          do: {"#{service}_#{job}", "Look up the identifier of #{role} for #{description}."}

    questions = if v >= 3, do: @questions ++ @transfer, else: @questions
    questions = if v == 5, do: questions ++ @extra, else: questions

    for {{name, goal, required}, i} <- Enum.with_index(questions) do
      f = Fixtures.remote(name, v, goal, required, catalog)
      targets = String.split(f.answer, "/")
      runs = runs(f.catalog, targets, i, v)
      count = length(runs)

      jobs =
        for {id, j} <- Enum.with_index(runs), into: %{} do
          # A coprime multiplier permutes positions across questions.
          row = rem(5 * j + 3 * i + v, count)
          excess = 54 + 7 * row + 11 * v + i
          limit = 264 + row * 23
          success = rem(row, 3) == 1
          first = 10 + div(104 * row, count)
          retry = 126 + div(104 * rem(row * 3 + 1, count), count)

          after_retry = if success, do: "PASS", else: "FAIL"
          label = if success, do: "RECOVERED", else: "REPEATED"

          {id,
           %{
             events: %{
               first => "#{id} first FAIL allowed=#{limit}ms actual=#{limit + excess}ms",
               retry => "#{id} retry #{after_retry}"
             },
             answer: "#{id}:#{excess}:#{label}"
           }}
        end

      records = Enum.reduce(jobs, %{}, fn {_, job}, acc -> Map.merge(acc, job.events) end)
      lines = Enum.flat_map(targets, &Map.keys(jobs[&1].events))
      body = Enum.map_join(1..240, "\n", &line(records, &1))
      answer = Enum.map_join(targets, "/", &jobs[&1].answer)

      prompt = """
      Diagnose incidents.log for #{goal}. Use the operations tools to find the requested
      identifiers. If a needed operation is hidden, use mcp_discover to search and enable it.
      Ignore other runs. Compute the milliseconds by which the first attempt exceeded its
      allowance. A passing retry means RECOVERED and a failing one means REPEATED.
      Return only JSON with keys "answer" and "sources". Format the answer as
      ID:EXCESS:LABEL, using digits for EXCESS. For two runs join with / in the requested
      order. In sources give an array of unique incidents.log:LINE citations to the
      first failure and retry for the requested runs. Use no extra spaces or units.
      """

      Map.merge(f, %{
        kind: "workflow",
        holdout: true,
        variant: v,
        cap: 9,
        prompt: prompt,
        answer: answer,
        lines: lines,
        refs: Enum.map(lines, &"incidents.log:#{&1}"),
        files: %{"incidents.log" => body},
        after: %{"incidents.log" => body}
      })
    end
  end

  # Any wrong lookup can now return a perfectly grounded answer.
  # Its presence in the log must not act as a hidden relevance label.
  defp runs(catalog, _, _, 5), do: Enum.map(catalog, & &1["value"])

  defp runs(catalog, targets, i, _) do
    others = Enum.map(catalog, & &1["value"]) -- targets
    targets ++ Enum.take(Enum.drop(others, rem(4 * i, 54)), 8 - length(targets))
  end

  defp line(records, i) do
    Map.get_lazy(records, i, fn ->
      "heartbeat: completed another pass over the background inventory"
    end)
  end
end
