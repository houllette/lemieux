Code.require_file("../../eval/inference/fields.exs", __DIR__)
Code.require_file("../../eval/inference/challenge.exs", __DIR__)
Code.require_file("../../eval/inference/reserve.exs", __DIR__)

defmodule InferenceTrial.FieldsTest do
  use ExUnit.Case, async: true
  alias InferenceTrial.Fields

  test "each non-null answer has one source occurrence and is kept out of the field schema" do
    cases = Fields.cases() ++ InferenceTrial.Challenge.cases() ++ InferenceTrial.Reserve.cases()
    assert length(Enum.uniq_by(cases, &elem(&1, 0))) == 60

    for {name, state, fields} <- cases do
      schema = Fields.schema(fields)
      assert map_size(schema) == 3

      for {key, type, instructions, expected} <- fields do
        assert schema[key] == %{"type" => type, "instructions" => instructions}

        unless is_nil(expected) do
          assert length(:binary.matches(state, to_string(expected))) == 1, "#{name} #{key}"
        end
      end
    end
  end

  test "the record gate requires a complete vote, including nulls and retried jobs" do
    # The wrong value on the retry was both literal and endorsed. Even
    # a correct looking field cannot override doubt elsewhere in the record.
    fields = [
      %{"outcome" => "span", "vote" => 0.96},
      %{"outcome" => "span", "vote" => 0.73},
      %{"outcome" => "absent", "vote" => 0.84}
    ]

    refute Fields.confirmed?(fields)
    positive = Enum.map(fields, &Map.put(&1, "vote", 0.85))
    assert Fields.confirmed?(positive)

    refute Fields.confirmed?(
             List.replace_at(positive, 0, %{"outcome" => "uncertain", "vote" => 1})
           )

    refute Fields.confirmed?(
             List.replace_at(positive, 2, %{"outcome" => "absent", "vote" => nil})
           )

    refute Fields.confirmed?([])
  end

  test "the generation control requires exact types, nulls and a complete schema" do
    {_, _, fields} = Enum.find(Fields.cases(), &(elem(&1, 0) == "unrelated"))
    answers = %{"test" => "Queue.wait", "duration" => 8061, "owner" => nil}
    assert Enum.all?(Fields.grade(JSON.encode!(answers), fields), & &1["exact"])

    for invalid <- [
          "bad",
          JSON.encode!(Map.delete(answers, "owner")),
          JSON.encode!(Map.put(answers, "other", nil))
        ] do
      refute Enum.any?(Fields.grade(invalid, fields), & &1["exact"])
    end

    typed = Fields.grade(JSON.encode!(%{answers | "duration" => "8061"}), fields)
    assert Enum.count(typed, & &1["exact"]) == 2
  end

  @tag :tmp_dir
  test "the reserve policy charges a verifier only for complete records and escalates once", %{
    tmp_dir: tmp
  } do
    alias Lemieux.Providers.Scripted
    alias LemieuxSystemOne.Test

    runtime = Module.concat(__MODULE__, Runtime)
    start_supervised!({Lemieux.Supervisor, name: runtime})
    [fixture | _] = InferenceTrial.Reserve.cases()
    {_, state, labels} = fixture
    answers = Map.new(labels, fn {key, _, _, expected} -> {key, expected} end)
    client = Test.client()
    on_exit(fn -> Test.close(client) end)

    for path <- [:uncertain, :reject, :direct] do
      turn =
        Scripted.complete(JSON.encode!(answers),
          usage: %{"input_tokens" => 100, "output_tokens" => 30, "cost_usd" => 0.001}
        )

      provider = Scripted.new([turn])

      {:ok, session} =
        Lemieux.start_session(
          supervisor: runtime,
          provider: provider,
          model: "test:reason",
          tools: [],
          max_requests: 1,
          max_turns: 1,
          compact_at: nil,
          cwd: tmp,
          store: Lemieux.Store.JSONL.new(tmp)
        )

      if path != :uncertain do
        vote = if path == :direct, do: 0.95, else: 0.70
        Test.stub(client, Map.new(labels, fn {k, _, _, _} -> {k, {:noul, vote}} end))
      end

      id = Lemieux.Session.id(session)

      ctx = %{
        session: session,
        session_id: id,
        root_session_id: id,
        fallback: "test:reason",
        scorer: [client: client, input_per_million: 0.042, output_per_million: 0.0]
      }

      reply = fn ^state, specs ->
        values =
          Map.new(answers, fn {k, value} ->
            {i, size} = :binary.match(state, value)

            {k,
             %{
               "value" => value,
               "span" => [i, i + size],
               "type" => specs[k]["type"],
               "valid" => true,
               "complete" => true,
               "p_null" => 0.0,
               "confidence" => if(path == :uncertain, do: 0.2, else: 0.95)
             }}
          end)

        %{
          "answers" => values,
          "model" => "local",
          "truncated" => false,
          "usage" => %{"input_tokens" => 80, "output_tokens" => 10}
        }
      end

      row = Fields.run(ctx, fixture, "local", reply)
      assert row["check"] != nil == (path != :uncertain)
      assert Fields.confirmed?(row["fields"]) == (path == :direct)
      assert length(Scripted.requests(provider)) == if(path == :direct, do: 0, else: 1)

      if path == :direct do
        refute row["fallback"]
      else
        assert Enum.all?(row["fallback"]["fields"], & &1["exact"])
        assert row["fallback"]["usage"]["input_tokens"] == 100
      end

      :ok =
        DynamicSupervisor.terminate_child(Lemieux.Supervisor.session_supervisor(runtime), session)

      Agent.stop(elem(provider, 1))
    end

    assert length(Test.requests(client)) == 2
    Test.verify!(client)
  end
end
