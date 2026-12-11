# Run by check_package.sh with a consumer that has no terminal UI dependency.
alias Lemieux.Agent.Definition
alias Lemieux.Providers.Scripted

[agent_dir, sessions_dir] = System.argv()
{:ok, reviewer} = Definition.load(agent_dir)
nil = Process.whereis(Lemieux.Supervisor)
false = Code.ensure_loaded?(ExRatatui)

{:ok, runtime} = Lemieux.Supervisor.start_link(name: PackagedReviewer)
store = Lemieux.Store.JSONL.new(sessions_dir)
provider = Scripted.new([Scripted.complete(~s({"summary":"Clean","findings":[]}))])
diff = File.read!(Path.join(agent_dir, "clean.diff"))

{:ok, %{session_id: id, structured_result: %{"value" => %{"findings" => []}}}} =
  Definition.run(reviewer, diff, supervisor: PackagedReviewer, provider: provider, store: store)

[%{tools: []}] = Scripted.requests(provider)
[] = Lemieux.sessions(PackagedReviewer)
:ok = Supervisor.stop(runtime)

{:ok, %{prompt: ^diff, structured_result: %{"status" => "validated"}}} =
  Definition.read_result(reviewer, store, id)
