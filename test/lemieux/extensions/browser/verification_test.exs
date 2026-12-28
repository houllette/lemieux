defmodule Lemieux.Extensions.Browser.VerificationTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Verify
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias LemieuxTest.BrowserDriver
  alias LemieuxTest.SessionFixtures
  alias LemieuxTest.VerifyFixtures

  @moduletag :tmp_dir
  @origin "http://127.0.0.1:4000"

  setup context do
    ctx = SessionFixtures.runtime(context) |> Map.put(:cwd, context.tmp_dir)
    opts = [origins: [@origin], artifacts_dir: context.tmp_dir, driver: {BrowserDriver, self()}]
    %{context: ctx, options: opts}
  end

  defp check(c, text) do
    plan = %{
      "schema_version" => 1,
      "url" => @origin <> "/",
      "steps" => [%{"action" => "verify", "text" => text}]
    }

    {"shipping", plan, c.options}
  end

  test "a named browser check runs after an edit and records digest-bearing evidence", c do
    assert {:ok, harness} =
             Harness.assemble(Harness.new(), [{Verify, browser: check(c, "Ready")}])

    {session, _} =
      VerifyFixtures.start_verify(c.context, VerifyFixtures.edit_then("Ready"), harness)

    assert {:lemieux, _, {:finished, :stop}} = SessionFixtures.say(session, "Make an edit")
    assert {:ok, %{last: last}} = Verify.status(session)
    assert last["status"] == "passed"
    assert last["command"] == "browser shipping"
    assert last["discovered_from"] == "browser"
    assert [%{"sha256" => _}, %{"sha256" => _}] = last["browser"]["artifacts"]
    assert Enum.any?(Session.snapshot(session).entries, &(&1.type == :extension_state))
    assert_receive {:closed, _}
  end

  test "a failed assertion returns one bounded repair turn", c do
    {:ok, harness} = Harness.assemble(Harness.new(), [{Verify, browser: check(c, "Missing")}])
    script = VerifyFixtures.edit_then("Ready") ++ [Scripted.complete("Unresolved")]
    {session, _} = VerifyFixtures.start_verify(c.context, script, harness)
    assert {:lemieux, _, {:finished, :stop}} = SessionFixtures.say(session, "Change")
    assert [message] = VerifyFixtures.messages(session)
    assert message =~ "browser shipping"
    assert message =~ "did not match"
    assert message =~ "Missing"
    assert message =~ "Ready"
    assert message =~ "untrusted"
    refute message =~ "exit status"
    assert {:ok, %{last: %{"status" => "failed"}}} = Verify.status(session)
  end

  test "later hooks can refuse this verification without triggering repair", c do
    {:ok, harness} = Harness.assemble(Harness.new(), [{Verify, browser: check(c, "Ready")}])

    deny = fn
      %{name: "browser_open"}, _ -> {:deny, "browser refused"}
      _, _ -> :allow
    end

    harness = Harness.append_hooks(harness, before_tool_call: deny)

    {session, _} =
      VerifyFixtures.start_verify(c.context, VerifyFixtures.edit_then("Ready"), harness)

    assert {:lemieux, _, {:finished, :stop}} = SessionFixtures.say(session, "Change")
    assert {:ok, %{last: %{"status" => "denied"}}} = Verify.status(session)
    assert VerifyFixtures.messages(session) == []
    refute_received {:started, _, _}
  end

  test "no shell command can stand in for named browser verification", c do
    assert {:error, _} = Verify.init(command: "echo OK", browser: check(c, "Ready"))
    assert {:error, _} = Verify.init(browser: {"invalid", %{}, c.options})
  end
end
