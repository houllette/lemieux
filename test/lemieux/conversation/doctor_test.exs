defmodule Lemieux.Conversation.DoctorTest do
  use ExUnit.Case, async: true

  alias Lemieux.Conversation.Dispatch
  alias Lemieux.Conversation.Doctor
  alias Lemieux.Extensions.Permissions
  alias Lemieux.Providers.Scripted

  test "limits, tool counts and MCP sign-in hints distinguish missing measurements from zero" do
    info = %{
      id: "s",
      status: :idle,
      cwd: "/repo",
      model: "test:model",
      tools: [],
      context_window_known?: true,
      requests: 2,
      max_requests: 5,
      max_cost_usd: 10,
      mcp: [
        %{name: "one", transport: "stdio", status: :connected, tool_count: 2},
        %{name: "two", status: :needs_auth, tool_count: 0},
        %{name: "three", error: "disconnected"}
      ]
    }

    report = Doctor.format(%{info: info, permissions: {"Ask", ["read", "ls"]}})

    for expected <- [
          "window known",
          "2/5 requests",
          "spend unmeasured, cap $10.00",
          "one · stdio · connected · 2 tools",
          "two · needs authorization · /mcp",
          "three · disconnected",
          "always allowed: read, ls"
        ] do
      assert report =~ expected
    end

    assert report =~ ~r/tools\s+none/
    refute report =~ "0 tools"
    measured = Doctor.format(%{info: Map.put(info, :spent_usd, 1.5)})
    assert measured =~ "$1.50 of $10.00"
    one = %{name: "local", status: :connected, tool_count: 1}
    single = Doctor.format(%{info: %{info | requests: 1, max_requests: nil, mcp: [one]}})
    assert single =~ "1 request, no cap"
    assert single =~ "connected · 1 tool"
    refute single =~ "1 tools"
  end

  test "platform and sandbox rows describe unavailable commands and credential exceptions" do
    facts = %{
      platform: %{
        os: "test",
        process_groups?: false,
        git: nil,
        rg: nil,
        sandbox: {:error, "disabled"}
      },
      environment: %{
        sandbox: %{"backend" => "test", "network" => false},
        credentials: {:scrub, ["CI"]}
      },
      key: {:missing, "EXAMPLE_KEY"}
    }

    report = Doctor.format(facts)
    assert report =~ "git: missing"
    assert report =~ "rg: missing"
    assert report =~ "unavailable · disabled"
    assert report =~ "sandboxed (test, no network)"
    assert report =~ "withheld except CI"
    assert report =~ "missing · set EXAMPLE_KEY"

    report =
      Doctor.format(%{
        facts
        | key: :not_required,
          environment: %{
            sandbox: nil,
            name: "remote",
            credentials: {:scrub, []}
          }
      })

    assert report =~ "not required by this provider"
    assert report =~ "keys and tokens withheld"
    assert report =~ "remote, not sandboxed"
    assert Doctor.format(%{key: {:present, "EXAMPLE_KEY"}}) =~ "EXAMPLE_KEY is set (not verified)"
  end

  @tag :tmp_dir
  test "a preflight inspects only key presence and survives a stopped session", %{tmp_dir: dir} do
    %{runtime: runtime, store: store} = LemieuxTest.SessionFixtures.runtime(dir)
    provider = Scripted.new([])

    {:ok, session} =
      Lemieux.start_session(
        supervisor: runtime,
        provider: provider,
        store: store,
        model: "openai:gpt-4o",
        cwd: dir
      )

    {:ok, permissions} = Permissions.new()

    host =
      Dispatch.new(
        session: session,
        permissions: permissions,
        say: nil,
        write: nil,
        fold: nil,
        run: nil,
        react: nil
      )

    facts = Doctor.gather(host)
    assert {state, "OPENAI_API_KEY"} = facts.key
    assert state in [:present, :missing]
    assert {_, []} = facts.permissions
    assert Doctor.format(facts) =~ "OPENAI_API_KEY"
    assert Scripted.requests(provider) == []
    GenServer.stop(session)
    offline = Doctor.gather(host)
    assert offline.key == :unknown
    assert offline.extensions == []
    assert Doctor.format(offline) =~ "the session did not answer"
  end
end
