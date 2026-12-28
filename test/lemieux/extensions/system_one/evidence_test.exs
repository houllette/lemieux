defmodule Lemieux.Extensions.SystemOne.EvidenceTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Entry, Request, Tool}
  alias Lemieux.Extensions.SystemOne.Evidence
  alias Lemieux.Tools.Read
  alias LemieuxTest.SystemOne, as: Test

  @moduletag :tmp_dir
  @goal "Diagnose the failure in the payments pipeline."
  setup %{tmp_dir: dir} do
    {_, session} = Test.session(dir)

    client = Test.client()
    on_exit(fn -> Test.close(client) end)

    output =
      Enum.map_join(1..200, "\n", fn n ->
        text =
          case n do
            20 -> "worker 9 failed (E90)"
            21 -> "value on disk = 72"
            148 -> "separate timeout in worker 7"
            190 -> "Expected 5, actual 7"
            _ -> "progress: archived a batch of historical records #{n}"
          end

        "#{n}\t#{text}"
      end)

    args = %{"path" => "jobs.log"}

    call =
      Entry.new(:assistant, %{
        "tool_calls" => [%{"id" => "r", "name" => "read", "arguments" => args}]
      })

    result =
      Entry.new(:tool_result, %{
        "name" => "read",
        "arguments" => args,
        "call_id" => "r",
        "outcome" => "success",
        "descriptor_digest" => Tool.descriptor(Read).digest,
        "output" => output,
        "error" => false,
        "hook_rewritten" => false
      })

    %{
      ctx: %{session: session, original_entry?: fn _ -> true end},
      client: client,
      request: Request.new("test:model", tools: [Read]),
      call: call,
      result: result,
      opts: [client: client, mode: :deterministic]
    }
  end

  defp project(data, goal \\ @goal) do
    user = Entry.new(:user, %{"text" => goal}, id: "goal")
    request = %{data.request | entries: [user, data.call, data.result]}
    Evidence.project(request, user, [data.call, data.result], data.ctx, data.opts)
  end

  test "retains exact numbered failures, neighbors and an expansion path, and audits the view",
       data do
    {projected, [row]} = project(data)
    assert [_, call, result] = projected.entries
    assert call == data.call
    assert result.id == data.result.id
    assert result.id in projected.context.audit_entry_ids
    output = result.payload["output"]
    assert output =~ "20\tworker 9 failed (E90)\n21\tvalue on disk = 72"
    assert output =~ "148\tseparate timeout in worker 7"
    assert output =~ "190\tExpected 5, actual 7"
    assert output =~ "offset"
    assert is_integer(row["compressed_lines"]) and row["compressed_lines"] > 100
    assert row["omitted_lines"] == 0
    assert output =~ "followed by its line number"
    refute output =~ "omitted"
    assert row["source_digest"] != row["view_digest"]
    assert byte_size(output) < div(byte_size(data.result.payload["output"]), 2)
    assert Test.requests(data.client) == []
  end

  test "lossless compression keeps distinct progress records and identifies literal repeats",
       data do
    output =
      data.result.payload["output"]
      |> String.replace(
        "progress: archived a batch of historical records 70",
        "progress: shard threshold changed to 12"
      )
      |> String.replace(
        ~r/progress: archived a batch of historical records [1-9][0-9]?[0-9]?/,
        "heartbeat: checks are still running in the same staging region"
      )

    modified = put_in(data.result.payload["output"], output)
    {projected, [row]} = project(modified)
    view = List.last(projected.entries).payload["output"]
    assert view =~ "70\tprogress: shard threshold changed to 12"
    assert view =~ "identical"
    assert row["omitted_lines"] == 0
  end

  test "a low score cannot remove linked identifiers, indirect assignments or contradictory values",
       data do
    output =
      data.result.payload["output"]
      |> String.replace("worker 9 failed (E90)", "worker 9 failed (E90) trace R1484")
      |> String.replace(
        "70\tprogress: archived a batch of historical records 70",
        "70\tassigned trace R1484 to pine42"
      )
      |> String.replace(
        "152\tprogress: archived a batch of historical records 152",
        "152\tpine42 changed limits to 78"
      )
      |> String.replace(
        "175\tprogress: archived a batch of historical records 175",
        "175\tpine42 prior limits were 48"
      )
      |> then(fn text ->
        Enum.reduce(82..119, text, fn n, acc ->
          String.replace(
            acc,
            "#{n}\tprogress: archived a batch of historical records #{n}",
            "#{n}\t" <> String.duplicate("background work ", 5) <> Integer.to_string(n)
          )
        end)
      end)

    data = put_in(data.result.payload["output"], output)
    data = %{data | opts: Keyword.put(data.opts, :mode, :always)}

    Test.stub(
      data.client,
      Map.new(1..8, &{"block_#{&1}", {:noul, if(&1 == 1, do: 0.91, else: 0.01)}})
    )

    {projected, [_]} = project(data)
    view = List.last(projected.entries).payload["output"]
    assert view =~ "assigned trace R1484 to pine42"
    assert view =~ "pine42 changed limits to 78"
    assert view =~ "pine42 prior limits were 48"
    assert length(Test.requests(data.client)) == 1
  end

  test "the local view alone reconstructs both kinds of runs byte for byte", data do
    for split <- [15, 33, 101, 240] do
      output =
        Enum.map_join(1..300, "\n", fn n ->
          body =
            cond do
              n == split -> "error E17"
              n < split -> "heartbeat: [region] \"staging\" Montréal → Québec\t no change\r"
              true -> "progress: file \"Δ\" from the current build, item #{n}"
            end

          "#{n}\t#{body}"
        end)

      {projected, [row]} = project(put_in(data.result.payload["output"], output))
      assert row["omitted_lines"] == 0
      assert is_integer(row["compressed_lines"]) and row["compressed_lines"] > 270
      [header | parts] = String.split(List.last(projected.entries).payload["output"], "\n")
      assert header =~ "encoded exactly"
      assert Enum.map_join(parts, "\n", &expand/1) == output
    end
  end

  test "local encoding generalizes to repeated text outside CI and never widens ranking", data do
    args = %{"path" => "equipment.txt"}

    call = data.call

    call =
      put_in(call.payload["tool_calls"], [
        %{"id" => "r", "name" => "read", "arguments" => args}
      ])

    output =
      Enum.map_join(1..260, "\n", fn
        154 -> "154\tReservoir Δ changed from 3 to 5"
        n when n <= 180 -> "#{n}\tZone 4\t温度 remains at the 18-degree setpoint"
        n -> "#{n}\tReservoir Δ steady at 5, observation #{n}"
      end)

    result = %{
      data.result
      | payload: %{data.result.payload | "arguments" => args, "output" => output}
    }

    data = %{data | call: call, result: result}
    {projected, [row]} = project(data, "When did the reservoir change?")
    encoded = List.last(projected.entries).payload["output"]
    assert encoded =~ "154\tReservoir Δ changed from 3 to 5"
    assert row["source_bytes"] == byte_size(output)
    assert row["view_bytes"] == byte_size(encoded)
    assert row["source_bytes"] - row["view_bytes"] >= 2_000
    assert row["omitted_lines"] == 0
    [_header | parts] = String.split(encoded, "\n")
    assert Enum.map_join(parts, "\n", &expand/1) == output

    assert {_, []} = project(data, "Copy the entire equipment file.")
    assert {_, []} = project(%{data | opts: Keyword.put(data.opts, :mode, :always)})
    assert Test.requests(data.client) == []
  end

  defp expand("[Lines " <> run) do
    [_, a, b, text] =
      Regex.run(~r/^(\d+)–(\d+), each (.+) \(read offset=\d+ limit=\d+\)\.\]$/u, run)

    Enum.map_join(String.to_integer(a)..String.to_integer(b), "\n", fn n ->
      value =
        case text do
          "identical text " <> json ->
            JSON.decode!(json)

          _ ->
            JSON.decode!(String.replace_suffix(text, " followed by its line number", "")) <>
              Integer.to_string(n)
        end

      "#{n}\t#{value}"
    end)
  end

  defp expand(line), do: line

  test "indirect links close over cycles and preserve a contradictory assignment", data do
    changes = %{
      33 => "E90 -> seat4",
      42 => "seat4 -> zone6",
      57 => "zone6 -> team8",
      74 => "team8 -> desk2",
      88 => "desk2 -> seat4",
      92 => "desk2 -> salem",
      167 => "desk2 -> lincoln"
    }

    output =
      data.result.payload["output"]
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {line, n} ->
        cond do
          Map.has_key?(changes, n) ->
            "#{n}\t#{changes[n]}"

          n in 99..144 or n in 152..165 ->
            "#{n}\thealth observation #{1400 + n} recorded at #{500 + n}"

          true ->
            line
        end
      end)

    Test.stub(
      data.client,
      Map.new(1..8, &{"block_#{&1}", {:noul, if(&1 == 5, do: 0.91, else: 0.01)}})
    )

    modified = put_in(data.result.payload["output"], output)
    {projected, [row]} = project(%{modified | opts: Keyword.put(data.opts, :mode, :adaptive)})
    assert is_integer(row["omitted_lines"]) and row["omitted_lines"] > 0
    view = List.last(projected.entries).payload["output"]
    for {n, line} <- changes, do: assert(view =~ "#{n}\t#{line}")
  end

  test "exact tasks, incomplete views, unreproducible calls and required content bypass the scorer",
       data do
    data = %{data | opts: Keyword.put(data.opts, :mode, :always)}
    assert {_, []} = project(data, "Quote every line verbatim, then diagnose the failure.")

    for change <- [
          %{"error" => true},
          %{"hook_rewritten" => true},
          %{"descriptor_digest" => "other"},
          %{"receipt" => %{}},
          %{"structured_content" => %{}},
          %{"content" => []},
          %{"arguments" => "withheld"},
          %{"output" => data.result.payload["output"] <> "\n[truncated]"},
          %{"output" => String.replace(data.result.payload["output"], "80\t", "89\t")},
          %{"call_id" => "unpaired"}
        ] do
      result = %{data.result | payload: Map.merge(data.result.payload, change)}
      assert {_, []} = project(%{data | result: result})
    end

    for args <- [%{"path" => "AGENTS.md"}, %{"path" => "jobs.log", "offset" => 1}] do
      call =
        put_in(data.call, [Access.key!(:payload), "tool_calls", Access.at(0), "arguments"], args)

      result = put_in(data.result.payload["arguments"], args)
      assert {_, []} = project(%{data | call: call, result: result})
    end

    assert {_, []} = project(%{data | request: %{data.request | tools: []}})
    assert {_, []} = project(%{data | ctx: %{data.ctx | original_entry?: &(&1 == data.call)}})
    required = %{required_entry_digests: %{data.result.id => "must deliver"}}
    assert {_, []} = project(%{data | request: %{data.request | context: required}})
    assert Test.requests(data.client) == []
  end

  test "adaptive skips unambiguous progress but always ranks and reuses a result", data do
    assert {_, [_]} = project(%{data | opts: Keyword.put(data.opts, :mode, :adaptive)})
    assert Test.requests(data.client) == []
    data = %{data | opts: Keyword.put(data.opts, :mode, :always)}

    Test.stub(
      data.client,
      Map.new(1..8, &{"block_#{&1}", {:noul, if(&1 == 4, do: 0.94, else: 0.02)}})
    )

    {projected, [row]} = project(data)
    assert row["method"] == "ranked"
    assert List.last(projected.entries).payload["output"] =~ "92\tprogress"
    {reused, [^row]} = project(data)
    assert List.last(reused.entries) == List.last(projected.entries)
    assert length(Test.requests(data.client)) == 1
  end

  test "a full reread after a partial read stays an expansion, even if the first was ineligible",
       data do
    user = Entry.new(:user, %{"text" => @goal})
    args = %{"path" => "jobs.log", "limit" => 2}

    call =
      Entry.new(:assistant, %{
        "tool_calls" => [%{"id" => "first", "name" => "read", "arguments" => args}]
      })

    partial =
      Entry.new(:tool_result, %{
        data.result.payload
        | "arguments" => args,
          "call_id" => "first",
          "output" => "1\tprogress\n2\tprogress"
      })

    entries = [call, partial, data.call, data.result]
    request = %{data.request | entries: [user | entries]}
    assert {^request, []} = Evidence.project(request, user, entries, data.ctx, data.opts)
    assert Test.requests(data.client) == []
  end

  test "ambiguous scores preserve the full model input", data do
    assert_preserved(data, Map.new(1..8, &{"block_#{&1}", {:noul, 0.5}}))
  end

  test "a missing block score preserves the full model input", data do
    scores = Map.new(1..7, &{"block_#{&1}", {:noul, if(&1 == 4, do: 0.94, else: 0.02)}})
    assert_preserved(data, scores)
  end

  defp assert_preserved(data, scores) do
    Test.stub(data.client, scores)
    assert {request, []} = project(%{data | opts: Keyword.put(data.opts, :mode, :always)})
    assert List.last(request.entries) == data.result
    assert length(Test.requests(data.client)) == 1
  end
end
