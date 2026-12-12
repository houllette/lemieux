defmodule InferenceTrial.Variable do
  @moduledoc """
  Log stress cases. Variable text sits between compressible runs, out of
  lexical reach of the first and last lines and diagnostic neighbors.
  Two controls have explicit links. Four require indirect evidence.
  """
  alias InferenceTrial.Fixtures

  @spec cases(variant :: non_neg_integer()) :: [map()]
  def cases(v) do
    id = "J#{193 + 31 * v}"
    code = "P#{127 + 7 * v}"
    node = Enum.at(~w(alder beech ivory harbor reef), v)
    amount = 517 + 70 * v

    [
      log(
        "plain",
        "Return only the crash code.",
        %{73 => "fatal: scheduler terminated with code #{code}"},
        code,
        [73]
      ),
      log(
        "anchored",
        "For the failed job return the assigned node and the error code as NODE/CODE.",
        %{31 => "#{id} allocated to #{node}", 131 => "error: #{id} #{code}"},
        "#{node}/#{code}",
        [31, 131]
      ),
      log(
        "operator",
        "Return the final operator on duty and the crash code as NAME/CODE.",
        %{
          39 => "shift began with juno",
          93 => "handover accepted by #{node}",
          185 => "fatal: scheduler terminated with code #{code}"
        },
        "#{node}/#{code}",
        [93, 185]
      ),
      log(
        "units",
        "Return the transfer's allowance in bytes and the overrun in bytes as LIMIT/EXCESS.",
        %{40 => "cap set to #{amount} B", 112 => "failure: sent #{amount + 43} B"},
        "#{amount}/43",
        [40, 112]
      ),
      log(
        "locality",
        "Return the final destination for uploads and the interruption code as PLACE/CODE.",
        %{
          19 => "sink = ridge",
          119 => "sink now #{node}",
          218 => "error: upstream unavailable #{code}"
        },
        "#{node}/#{code}",
        [119, 218]
      ),
      log(
        "join3",
        "Identify the failing machine and the crash code as HOST/CODE.",
        %{
          39 => "rack violet housed #{node}",
          62 => "pool birch uses rack violet",
          135 => "#{id} assigned pool birch",
          193 => "fatal: #{id} #{code}"
        },
        "#{node}/#{code}",
        [39, 62, 135, 193]
      )
    ]
    |> Enum.map(&Map.put(&1, :variant, v))
  end

  defp log(name, goal, events, answer, required) do
    text =
      Enum.map_join(1..224, "\n", fn i ->
        Map.get_lazy(events, i, fn ->
          if rem(i - 1, 28) in 4..11 do
            "sampled partition #{i + 400} in #{i * 159} microseconds"
          else
            "heartbeat: processed a batch of archived artifacts"
          end
        end)
      end)

    %{
      Fixtures.task(name, "logs", "Investigate build.log. " <> goal, answer, %{
        "build.log" => text
      })
      | lines: required
    }
  end
end
