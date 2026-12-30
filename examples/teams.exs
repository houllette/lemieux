# Run with mix run examples/teams.exs. Every model response is scripted offline.
alias Lemieux.Agent.Team
alias Lemieux.Extensions.Team, as: Teams
alias Lemieux.Harness
alias Lemieux.Providers.Scripted
alias Lemieux.Session
alias Lemieux.Store

# Only the lead gets prompts from the host. Its team tool manages both specialists.
team = fn id, args -> Scripted.tool_call(id, "team", args) end

hire = fn name, task ->
  team.("hire-" <> name, %{"action" => "spawn", "name" => name, "profile" => name, "task" => task})
end

lead =
  Scripted.new([
    hire.("Docs", "Explain the freshness rule."),
    team.("wait-docs", %{"action" => "wait"}),
    Scripted.complete("The freshness limit is 500 ms."),
    team.("offer", %{
      "action" => "offer",
      "task_id" => "boundary",
      "task" => "Check 500 and 501 ms."
    }),
    hire.("QA", "Find and claim an open test."),
    team.("wait-qa", %{"action" => "wait"}),
    team.("verify", %{
      "action" => "assign",
      "name" => "QA",
      "task" => "Verify both limits against the published evidence."
    }),
    team.("wait-confirmation", %{"action" => "wait"}),
    Scripted.complete("500 ms passes. 501 ms fails.")
  ])

docs =
  Scripted.new([
    Scripted.complete("The limit is 500 ms."),
    team.("share", %{
      "action" => "message",
      "topic" => "limits",
      "kind" => "evidence",
      "text" => "Exactly 500 ms is still fresh."
    }),
    Scripted.complete("Exactly 500 ms is still fresh.")
  ])

# QA joins after the offer. It discovers the task through status, then claims it.
claim = fn request ->
  status =
    Enum.find(request.entries, &(&1.type == :tool_result and &1.payload["call_id"] == "find"))

  tasks = status.payload["structured_content"]["tasks"]
  offer = Enum.find(tasks, &(&1["status"] == "pending"))
  team.("claim", %{"action" => "claim", "task_id" => offer["id"]})
end

question = "Is exactly 500 ms still fresh?"

qa =
  Scripted.new([
    team.("find", %{"action" => "status"}),
    claim,
    Scripted.complete("I claimed the boundary check."),
    # A claim queues a separate assignment in this same session.
    team.("listen", %{"action" => "subscribe", "topic" => "limits"}),
    team.("ask", %{
      "action" => "message",
      "to" => "Docs",
      "kind" => "question",
      "text" => question
    }),
    Scripted.complete("501 ms is too old."),
    # Topic posts wait for the next request. They never start a turn.
    Scripted.complete("Verified both cases against the evidence.")
  ])

settings = %{
  "mode" => "swarm",
  "profiles" => %{
    "Docs" => %{"model" => "test:docs", "tools" => []},
    "QA" => %{"model" => "test:qa", "tools" => []}
  }
}

directory = Path.join(System.tmp_dir!(), "lemieux-teams-" <> Lemieux.ID.generate())
File.mkdir!(directory)
{:ok, runtime} = Lemieux.Supervisor.start_link(name: TeamsExample.Agents)

try do
  File.chmod!(directory, 0o700)
  opts = [settings: settings, providers: %{"Docs" => docs, "QA" => qa}]
  {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Teams, opts}])

  {:ok, session} =
    Lemieux.start_session(
      supervisor: TeamsExample.Agents,
      store: Store.JSONL.new(directory),
      harness: harness,
      model: "test:lead",
      provider: lead
    )

  {:ok, %{stop_reason: :stop}} = Session.await(session, "How fresh must a sample be?")
  {:ok, %{"members" => [%{"session_id" => docs_id, "status" => "idle"}]}} = Team.roster(session)

  {:ok, %{stop_reason: :stop, text: answer}} =
    Session.await(session, "Check both sides of the limit.")

  {:ok, snapshot} = Team.snapshot(session)

  %{"owner" => "QA", "status" => "reported"} =
    Enum.find(snapshot["tasks"], &(&1["id"] == "boundary"))

  IO.puts("QA claimed the boundary task.")

  # Check what each model actually received, even if a report beat the wait call.
  mail = fn provider ->
    for request <- Scripted.requests(provider),
        %{type: :user, payload: %{"source" => "team", "text" => text}} <- request.entries,
        do: text
  end

  %{"session_id" => ^docs_id} = Enum.find(snapshot["members"], &(&1["name"] == "Docs"))
  %{"sent" => 1, "delivered" => 1} = snapshot["peer_messages"]
  true = Enum.any?(mail.(docs), &String.contains?(&1, question))
  IO.puts("Docs received the follow-up in its original session.")

  true = Enum.any?(mail.(qa), &String.contains?(&1, "Exactly 500 ms is still fresh."))
  IO.puts("QA received the evidence on its subscribed topic.")

  reports = Enum.join(mail.(lead), "\n")
  true = reports =~ "Exactly 500 ms is still fresh."
  true = reports =~ "501 ms is too old."
  true = reports =~ "Verified both cases against the evidence."
  IO.puts(answer)
  :ok = Team.stop(session)
after
  Supervisor.stop(runtime)
  for {Scripted, agent} <- [lead, docs, qa], do: Agent.stop(agent)
  File.rm_rf!(directory)
end
