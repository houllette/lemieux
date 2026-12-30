defmodule Lemieux.Session.DocumentRequestTest do
  use ExUnit.Case, async: true

  alias Lemieux.Agent.Team.Policy
  alias Lemieux.Providers.Scripted
  alias Lemieux.Request
  alias Lemieux.Session
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  @usage %{"input_tokens" => 10, "output_tokens" => 3, "cost_usd" => 0.002}

  defp start(dir, script, opts \\ []) do
    context = SessionFixtures.runtime(dir)
    opts = Keyword.merge([tools: [], estimated_cost_usd: 0.002, subscriber: nil], opts)
    {session, provider} = SessionFixtures.start_session(context, script, opts)
    {session, provider, context}
  end

  defp request,
    do:
      Request.new("test:model",
        system: "A label",
        tools: [Lemieux.Tools.Bash],
        params: [max_tokens: 128]
      )

  defp build({:ok, text}), do: %{"text" => text}
  defp build({:error, _reason}), do: %{"failed" => true}

  test "a superseded model or entry refuses speculative work before reservation", %{tmp_dir: dir} do
    {session, provider, _context} = start(dir, [])
    assert {:ok, _} = Session.put_document(session, "other", 0, %{"x" => 1})
    %{id: last} = session |> Session.snapshot() |> Map.fetch!(:entries) |> List.last()

    for snapshot <- [{"test:old", last}, {"test:model", "old"}] do
      assert {:error, :conflict} =
               Session.generate_document(session, "label", 0, request(), &build/1,
                 if_current: snapshot,
                 yield_to_input: true
               )
    end

    assert Session.budget(session).requests == 0
    assert Scripted.requests(provider) == []
  end

  test "refuses stale revisions and cost ceilings before contacting the provider", %{tmp_dir: dir} do
    {session, provider, _context} = start(dir, [], max_cost_usd: 0.001)

    assert {:error, :conflict} =
             Session.generate_document(session, "label", 1, request(), &build/1)

    assert {:error, %{cap: 0.001, estimate: 0.002}} =
             Session.generate_document(session, "label", 0, request(), &build/1)

    assert {:error, :invalid_options} =
             Session.generate_document(session, "label", 0, request(), &build/1, timeout_ms: 0)

    assert Scripted.requests(provider) == []
  end

  test "assembled text wins, tools are removed, and one request is durably counted", %{
    tmp_dir: dir
  } do
    {session, provider, _context} =
      start(dir, [
        [
          {:text_delta, "draft"},
          {:message,
           %{
             "content" => [
               %{"type" => "thinking", "text" => "private"},
               %{"type" => "text", "text" => "Final label"}
             ]
           }},
          {:usage, @usage},
          {:done, :stop}
        ]
      ])

    assert {:ok, %{revision: 1, value: %{"text" => "Final label"}}} =
             Session.generate_document(session, "label", 0, request(), &build/1)

    assert [%{tools: []} = sent] = Scripted.requests(provider)
    entries = Session.snapshot(session).entries
    assert [snapshot] = for(entry <- entries, entry.type == :request, do: entry.payload)
    assert snapshot["input_bytes"] == Request.input_bytes(sent)
    assert %{requests: 1, spent_usd: 0.002} = Session.budget(session)
    refute Enum.any?(entries, &(&1.type in [:user, :assistant]))
  end

  defp held_request(dir, opts \\ []) do
    parent = self()

    {session, _provider, context} =
      start(dir, [
        fn _request ->
          send(parent, {:started, self()})
          Scripted.delayed(60_000, Scripted.complete("late"))
        end
      ])

    task =
      Task.async(fn ->
        Session.generate_document(session, "label", 0, request(), &build/1, opts)
      end)

    assert_receive {:started, provider_pid}
    {session, context, task, provider_pid}
  end

  test "an explicit member model change preempts a speculative suggestion", %{tmp_dir: dir} do
    {session, _, task, provider} = held_request(dir, yield_to_input: true)
    ref = Process.monitor(provider)
    assert :ok = Session.set_delegation_choice(session, Policy, "test:reader")
    assert_receive {:DOWN, ^ref, :process, ^provider, _}
    assert {:ok, %{value: %{"failed" => true}}} = Task.await(task)
    assert Session.delegation_context(session).choices[Policy] == "test:reader"
  end

  test "cancellation kills the request and keeps unknown spend after resume", %{tmp_dir: dir} do
    {session, context, task, provider_pid} = held_request(dir)
    monitor = Process.monitor(provider_pid)
    assert {:error, :busy} = Session.prompt(session, "next")
    assert {:error, :busy} = Session.set_delegation_choice(session, Policy, "lead")
    assert :ok = Session.cancel(session)
    assert {:ok, %{value: %{"failed" => true}}} = Task.await(task)
    assert_receive {:DOWN, ^monitor, :process, ^provider_pid, _reason}
    assert Session.budget(session).spent_usd == nil
    id = SessionFixtures.stop(context, session)
    {resumed, _provider} = SessionFixtures.resume(context, id, script: [], subscriber: nil)

    assert %{requests: 1, spent_usd: nil} = Session.budget(resumed)
  end

  test "timeout releases the session and cannot publish a late answer", %{tmp_dir: dir} do
    {session, _context, task, provider_pid} = held_request(dir)
    monitor = Process.monitor(provider_pid)
    %{document_request: %{ref: ref}} = :sys.get_state(session)
    send(session, {:document_timeout, ref})
    assert_receive {:DOWN, ^monitor, :process, ^provider_pid, _reason}
    assert {:ok, %{value: %{"failed" => true}}} = Task.await(task)
    assert Session.info(session).status == :idle
    send(session, {:document_event, ref, {:text_delta, "late"}})
    assert {:ok, %{value: %{"failed" => true}}} = Session.document(session, "label")
  end

  test "a killed session also stops its document provider task", %{tmp_dir: dir} do
    parent = self()

    {session, _provider, _context} =
      start(dir, [
        fn _request ->
          send(parent, {:started, self()})

          Scripted.delayed(60_000, Scripted.complete("orphaned"))
        end
      ])

    caller =
      Task.async(fn ->
        try do
          Session.generate_document(session, "label", 0, request(), &build/1, timeout_ms: 60_000)
        catch
          :exit, reason -> {:session_down, reason}
        end
      end)

    assert_receive {:started, worker}
    on_exit(fn -> Process.exit(worker, :kill) end)
    monitor = LemieuxTest.Sync.monitor(worker)
    Process.exit(session, :kill)

    assert {:session_down, {:killed, _call}} = Task.await(caller)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
  end

  @tag :capture_log
  test "a document provider crash leaves the session usable and spend unknown", %{tmp_dir: dir} do
    {session, _provider, _context} =
      start(dir, [fn _request -> exit(:document_provider_crashed) end, Scripted.complete("next")])

    assert {:ok, %{value: %{"failed" => true}}} =
             Session.generate_document(session, "label", 0, request(), &build/1)

    assert %{requests: 1, spent_usd: nil} = Session.budget(session)
    assert {:ok, %{text: "next", stop_reason: :stop}} = Session.await(session, "continue")
  end

  test "a competing writer wins and usage is counted once", %{tmp_dir: dir} do
    parent = self()

    {session, _provider, _context} =
      start(dir, [
        fn _request ->
          send(parent, {:started, self()})

          receive do
            :release -> Scripted.complete("generated", usage: @usage)
          end
        end
      ])

    task =
      Task.async(fn -> Session.generate_document(session, "label", 0, request(), &build/1) end)

    assert_receive {:started, worker}

    assert {:ok, %{revision: 1}} =
             Session.put_document(session, "label", 0, %{"text" => "manual"})

    send(worker, :release)
    assert {:error, :conflict} = Task.await(task)
    assert {:ok, %{value: %{"text" => "manual"}}} = Session.document(session, "label")
    assert Session.budget(session).spent_usd == 0.002
  end
end
