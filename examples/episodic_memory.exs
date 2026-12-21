# From the repository root on Unix: mix run examples/episodic_memory.exs
defmodule EpisodicMemoryExample do
  @moduledoc """
  A host accepts two form submissions in A. B knows the active job but
  has neither the writer's session ID nor a saved key. Only this host
  decides which spans may cross sessions.
  """
  alias Lemieux.{Entry, Harness, Memory, Request, Session, Store}
  alias Lemieux.Extensions.{Continuity, SourceMemory}
  alias Lemieux.Extensions.SourceMemory.Capture
  alias Lemieux.Memory.Episodes
  alias Lemieux.Providers.Scripted
  alias __MODULE__.{History, OtherHistory, Runtime, Subscriber}

  @a "form-a"
  @b "export-b"
  @project "workshop/press"
  @other "workshop/bindery"
  @field %{id: "export-format", task: "job-17"}
  @query %{task: "job-17", kind: :decision}
  @export "Finish the export"
  @amber "For job 17 use amber"
  @quartz "For job 17 use quartz"
  @namespace "continuity.recall"

  @spec run() :: :ok
  def run do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "lemieux-episodes-" <> suffix)
    File.mkdir!(root)

    try do
      File.chmod!(root, 0o700)
      {first, correction} = with_host(root, nil, &submit/1)
      current = with_host(root, first, &correct(&1, first, correction))
      with_host(root, first, &verify_withdrawal(&1, first, current))
    after
      File.rm_rf!(root)
    end
  end

  defp submit(host) do
    options = [id: @a, subscriber: Process.whereis(Subscriber)]

    session(host, options, ["Received", "Received"], fn writer, provider ->
      original = say(writer, @amber)
      [%{tools: []}] = Scripted.requests(provider)
      true = ready?(host.store)
      first = expand(host.reader, original)
      IO.puts("Session A captured the approved span without a memory tool.")

      # The scripted answer repeats the decision. A later resume must
      # withhold this answer as well as the superseded evidence.
      delivered(host, [id: @b], first, @amber)
      correction = say(writer, @quartz)
      false = ready?(host.store)
      {:pending, _} = Capture.position(Subscriber, @a)
      {:error, :capture_pending} = Episodes.search(host.reader, @query)
      silent(host, [id: "pending"], @export, host.reader)
      IO.puts("Session B confirmed the original citation. Pending correction added zero bytes.")
      {first, correction}
    end)
  end

  defp correct(host, first, correction) do
    recover(host)
    {:error, :stale} = Episodes.fetch(host.reader, [first])
    current = expand(host.reader, correction)
    delivered(host, [resume: @b], current, @quartz)
    IO.puts("After recovery only the correction reached B. Explicit expansion matched.")

    silent(host, [id: "unrelated"], "How many seats are free?", host.reader)
    silent(host, [id: "other-project"], @export, host.other)
    silent(host, [id: "disabled"], @export, nil)
    IO.puts("Unrelated, other-project and memory-disabled requests received no evidence.")

    summarize(host, @quartz)
    :ok = Episodes.forget(host.writer, current["episode_revision"])
    {:ok, []} = Episodes.search(host.reader, @query)
    current
  end

  defp verify_withdrawal(host, first, current) do
    recover(host)
    {:ok, []} = Episodes.search(host.reader, @query)
    for pin <- [first, current], do: {:error, :stale} = Episodes.fetch(host.reader, [pin])
    silent(host, [resume: @b], @export, host.reader)
    summarize(host, nil)
    IO.puts("After withdrawal neither value reached the next summarizer.")

    options = [id: "required", harness: policy(host.reader, [current])]

    session(host, options, [], fn reader, provider ->
      {:ok, %{stop_reason: :hook_failed}} = Session.await(reader, @export)
      [] = Scripted.requests(provider)
      %{"required" => true, "delivered" => false, "added_bytes" => 0} = receipt(reader)
    end)

    IO.puts("Withdrawal survived restart. Required lookup stopped before dispatch.")
  end

  # Reopen the same journal and transcript store each time. The second
  # project has a separate, empty collection for its own job 17.
  defp with_host(root, first, run) do
    store = Store.JSONL.new(Path.join(root, "sessions"))

    {:ok, writer} =
      Episodes.new(
        backend: {Episodes.Local, History},
        scope: @project,
        epoch: "v1",
        authorize: fn action, _ -> if action in [:put, :forget], do: :allow, else: :deny end
      )

    children = [
      {Episodes.Local, name: History, path: Path.join(root, "episodes"), scope: @project},
      Supervisor.child_spec({Episodes.Local, name: OtherHistory, scope: @other},
        id: OtherHistory
      ),
      {Capture, name: Subscriber, store: store, episodes: writer, approve: approval(first)},
      {Lemieux.Supervisor, name: Runtime}
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :rest_for_one)

    try do
      reader = grant(History, @project, fn -> ready?(store) end)
      other = grant(OtherHistory, @other, nil)
      run.(%{store: store, writer: writer, reader: reader, other: other})
    after
      Supervisor.stop(supervisor)
    end
  end

  # Only A is the authenticated form. In this example the two approved
  # values are fixed. Store the real approval and its predecessor with
  # the host's submission. Never infer either from arbitrary chat.
  defp approval(first) do
    fn
      @a, %Entry{type: :user, payload: %{"text" => @amber}} ->
        {:keep, @field, %{kind: :decision, excerpt: @amber}}

      @a, %Entry{type: :user, payload: %{"text" => @quartz}} when is_nil(first) ->
        # The host has yet to supply the reviewed predecessor. A skip
        # would acknowledge this change and leave amber readable.
        {:error, :awaiting_review}

      @a, %Entry{type: :user, payload: %{"text" => @quartz}} ->
        attrs = Map.put(@field, :supersedes, [first["episode_revision"]])
        {:keep, attrs, %{kind: :decision, excerpt: @quartz}}

      _, _ ->
        :skip
    end
  end

  # A is a tiny, linked transcript. A busy host would maintain these
  # committed positions alongside its writes. Never ask the subscriber
  # how far it believes the writer has progressed.
  defp ready?(store) do
    with {:ok, entries} <- Store.read(store, @a),
         %Entry{seq: seq} <- List.last(entries) do
      Capture.ready?(Subscriber, %{@a => seq})
    else
      _ -> false
    end
  end

  defp recover(host) do
    # A has stopped. Subscribe any still-live writers before recovery.
    false = ready?(host.store)
    {:ok, _} = Capture.recover(Subscriber, @a)
    true = ready?(host.store)
  end

  defp grant(server, scope, ready) do
    {:ok, reader} =
      Episodes.new(
        backend: {Episodes.Local, server},
        scope: scope,
        epoch: "v1",
        ready: ready,
        authorize: fn
          action, nil when action in [:search, :fetch, :references] -> :allow
          :read, %{"session_id" => @a, "attribution" => "user", "event" => "decision"} -> :allow
          _, _ -> :deny
        end
      )

    reader
  end

  defp policy(nil, []), do: Harness.new(tools: [])

  defp policy(reader, pins) do
    # The active task comes from this project's signed-in host state.
    options = [
      authorize: fn id -> {:ok, id, "v1", nil} end,
      episodes: [reader: fn _ -> {:ok, reader} end, pins: pins],
      required: pins != [],
      focus: fn
        @export, _ -> {:episodes, @query}
        _, _ -> :skip
      end
    ]

    {:ok, harness} = Harness.assemble(Harness.new(tools: []), [{Continuity, options}])
    harness
  end

  # Explicit host inspection expands only the pinned occurrence.
  defp expand(reader, source) do
    {:ok, [pin]} = Episodes.search(reader, @query)
    false = Map.has_key?(pin, "excerpt")
    {:ok, [row]} = Episodes.fetch(reader, [pin])
    text = source.payload["text"]
    true = row == Map.put(pin, "excerpt", text)
    true = pin["session_id"] == @a and pin["entry_id"] == source.id
    true = pin["range"] == [0, byte_size(text)]

    true =
      pin["source_revision"] ==
        Base.encode16(:crypto.hash(:sha256, Entry.encode!(source)), case: :lower)

    pin
  end

  defp delivered(host, identity, pin, text) do
    session(host, [harness: policy(host.reader, [])] ++ identity, [text], fn reader, provider ->
      say(reader, @export)
      %{"delivered" => true, "sources" => [^pin], "added_bytes" => bytes} = receipt(reader)
      [%{tools: [], entries: [evidence | rest]} = request] = Scripted.requests(provider)
      %{"source" => "source_memory", "text" => block} = evidence.payload
      [_, json] = String.split(block, "\n", parts: 2)
      true = JSON.decode!(json) == [Map.put(pin, "excerpt", text)]

      true =
        bytes == Request.input_bytes(request) - Request.input_bytes(%{request | entries: rest})

      no_values(%{request | entries: rest})
    end)
  end

  defp silent(host, identity, question, grant) do
    session(host, [harness: policy(grant, [])] ++ identity, ["OK"], fn reader, provider ->
      say(reader, question)
      [%{tools: []} = request] = Scripted.requests(provider)
      no_values(request)

      if grant do
        %{"delivered" => false, "added_bytes" => 0} = receipt(reader)
      else
        {:ok, nil} = SourceMemory.receipt(reader, @namespace)
      end
    end)
  end

  # Force a real cut with the corrected answer in the summarized prefix.
  # After withdrawal check both the ordinary turns and the next summary input.
  defp summarize(host, expected) do
    options = [resume: @b, harness: policy(host.reader, []), keep: 0.25]
    summary = expected || "No current decision"

    session(host, options, ["OK", "OK", "OK", summary], fn reader, provider ->
      for prompt <- ["Print labels", "Water the plants", "Rotate logs"], do: say(reader, prompt)
      {:ok, %{summary: ^summary}} = Session.compact(reader)
      [_, _, _, summarizer] = requests = Scripted.requests(provider)

      if expected do
        true = input(summarizer) =~ expected
        false = input(summarizer) =~ "amber"
      else
        Enum.each(requests, &no_values/1)
      end
    end)
  end

  defp no_values(request) do
    false = Enum.any?(request.entries, &(&1.payload["source"] == "source_memory"))
    false = String.contains?(input(request), ["amber", "quartz"])
  end

  defp input(request) do
    messages =
      for e <- request.entries,
          e.type in [:user, :assistant, :system, :tool_result],
          do: e.payload

    JSON.encode!([request.system | messages])
  end

  defp receipt(session) do
    {:ok, %{"request_id" => id}} = SourceMemory.receipt(session, @namespace)
    {:ok, verified} = Memory.receipt(session, id, @namespace)
    verified
  end

  defp say(session, text) do
    {:ok, %{stop_reason: :stop, entries: entries}} = Session.await(session, text)
    Enum.find(entries, &(&1.type == :user))
  end

  defp session(host, options, answers, run) do
    {Scripted, agent} = provider = Scripted.new(Enum.map(answers, &Scripted.complete/1))

    try do
      base = [supervisor: Runtime, store: host.store, provider: provider, model: "test:scripted"]
      opts = Keyword.put_new(options ++ base, :harness, Harness.new(tools: []))

      {:ok, pid} =
        if opts[:resume], do: Lemieux.resume_session(opts), else: Lemieux.start_session(opts)

      try do
        run.(pid, provider)
      after
        GenServer.stop(pid)
      end
    after
      Agent.stop(agent)
    end
  end
end

EpisodicMemoryExample.run()
