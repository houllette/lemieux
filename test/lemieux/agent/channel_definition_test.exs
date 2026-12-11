defmodule Lemieux.Agent.ChannelDefinitionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Lemieux.Agent.Definition
  alias Lemieux.CLI
  alias Lemieux.Providers.Scripted

  @dir Path.expand("../../../examples/agents/review-chat", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    File.cp_r!(@dir, dir)
    path = Path.join(dir, "profile.json")
    profile = File.read!(path) |> JSON.decode!() |> Map.put("tools", [])
    File.write!(path, JSON.encode!(profile))
    %{dir: dir}
  end

  test "explain reports unbound names without loading code or granting tools" do
    assert {:error, {_, :invalid_session_profile}} = Definition.load(@dir)

    assert {:ok, output} =
             with_io(fn -> CLI.run(["explain", "--config", "none", "--agent", @dir]) end)

    report = JSON.decode!(output)
    assert report["tools"] == [%{"name" => "read_build", "status" => "unbound"}]

    assert report["channels"]["review-chat"] == %{
             "adapter" => "slack",
             "start_on" => ["mention"],
             "continue_on" => ["mention", "thread_reply"],
             "bound" => false
           }

    assert report["one_shot"] == false
  end

  test "explain rejects ambiguous selections and incompatible options" do
    for extra <- [["--agent", @dir], ["--explain-against", "other"], ["unexpected"]] do
      assert {{:error, _}, message} =
               with_io(:stderr, fn ->
                 CLI.run(["explain", "--config", "none", "--agent", @dir] ++ extra)
               end)

      assert message =~ "explain"
    end
  end

  test "a channel-only definition cannot be used for an unchecked one-shot run", %{dir: dir} do
    assert {:ok, agent} = Definition.load(dir)
    assert {:error, :result_schema_required} = Definition.run(agent, "question", [])
    assert {:error, :result_schema_required} = Definition.read_result(agent, nil, "unused")
    provider = Scripted.new([])

    assert {{:error, 2}, error} =
             with_io(:stderr, fn ->
               CLI.run(["run", "--config", "none", "--agent", dir, "text"], provider: provider)
             end)

    assert error =~ "result.schema.json"
    assert Scripted.requests(provider) == []
  end

  test "the same directory can also opt into validated one-shot output", %{dir: dir} do
    path = Path.join(dir, "result.schema.json")
    File.write!(path, ~s({"type":"object","properties":{}}))
    assert {:ok, agent} = Definition.load(dir)
    assert agent.contract.schema["type"] == "object"
    assert agent.channels["inbox"]["adapter"] == "inbox"
    File.write!(path, "broken")
    assert {:error, {^path, :invalid_json}} = Definition.load(dir)
  end

  test "malformed declarations and authority in data fail closed", %{dir: dir} do
    path = Path.join(dir, "channels.json")
    data = path |> File.read!() |> JSON.decode!()

    for bad <- [
          %{"version" => 2, "channels" => data["channels"]},
          put_in(data, ["channels", "inbox", "adapter"], "MyApp.Module"),
          put_in(data, ["channels", "inbox", "start_on"], []),
          put_in(data, ["channels", "inbox", "continue_on"], ["x", "x"]),
          put_in(data, ["channels", "inbox", "credentials"], "secret"),
          put_in(data, ["channels", "inbox", "tools"], ["bash"]),
          Map.put(data, "channels", %{})
        ] do
      File.write!(path, JSON.encode!(bad))
      assert {:error, {^path, :invalid_channels}} = Definition.load(dir)
    end

    File.write!(path, String.duplicate(" ", 65_537))
    assert {:error, {^path, :file_too_large}} = Definition.load(dir)
  end
end
