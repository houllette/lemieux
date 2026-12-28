defmodule Lemieux.MCP.AuthTest do
  @moduledoc """
  The whole flow, against a fixture that is a real OAuth 2.1 authorization
  server on a real socket.

  The fixture is strict about what a client is *required* to send — PKCE with
  S256, the `resource` parameter on both requests, `state`, and a `redirect_uri`
  on the token request matching the one the code was authorized for. So a
  client that stops sending one fails here, rather than months later against
  somebody else's server.

  There is no browser: the `redirect` seam is a function, and the test's
  implementation of it fetches the authorization URL and reads the `Location`
  header, which is what a browser would have followed.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  import LemieuxTest.MCPFixture, only: [free_port: 0, serve: 2]

  alias Lemieux.MCP
  alias Lemieux.MCP.Auth
  alias Lemieux.MCP.Auth.Flow
  alias Lemieux.MCP.Auth.Store
  alias Lemieux.MCP.Client
  alias Lemieux.MCP.Transport.HTTP
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session
  alias Lemieux.Store.JSONL
  alias Lemieux.Tool.Result
  alias LemieuxTest.SessionFixtures

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    %{
      port: free_port(),
      store: Store.File.new(Path.join(tmp_dir, "credentials.json"))
    }
  end

  # Stands in for the browser: follows the authorization URL by hand and reads
  # back the query the server redirected to.
  defp browser(test \\ self()) do
    fn url, _redirect_uri ->
      send(test, {:visited, url})

      case Req.get(url, redirect: false, retry: false) do
        {:ok, %{status: 302} = response} ->
          [location | _rest] = Req.Response.get_header(response, "location")

          {:ok, location |> URI.parse() |> Map.get(:query) |> URI.decode_query()}

        {:ok, response} ->
          {:error, "the authorization endpoint answered #{response.status}"}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp auth(context, opts \\ []) do
    Auth.new(
      Keyword.merge(
        [
          store: context.store,
          redirect_uri: "http://127.0.0.1:#{context.port}/callback",
          redirect: browser(),
          client_name: "lemieux (test)"
        ],
        opts
      )
    )
  end

  defp start(context, mode, opts \\ []) do
    serve(mode, context.port)
    client(context, "fixture", Keyword.get(opts, :auth, auth(context)))
  end

  defp client(context, name, auth) do
    start_supervised!(
      {Client,
       server: name,
       transport: {HTTP, %{url: http_config(context)["url"], auth: auth}},
       timeout: :timer.seconds(10)},
      id: {:oauth_client, name, context.port}
    )
  end

  defp cold_start(context) do
    redirect = fn _url, _uri -> flunk("authorized a second time") end
    client(context, "second", auth(context, redirect: redirect))
  end

  defp http_config(context),
    do: %{"name" => "fixture", "type" => "http", "url" => "http://127.0.0.1:#{context.port}/mcp"}

  describe "a server that requires authorization" do
    test "is reached: the flow runs and its tools are listed", context do
      client = start(context, "oauth")

      assert {:ok, tools} = Client.list_tools(client)
      assert "echo" in Enum.map(tools, & &1.name)

      assert_received {:visited, url}
      assert url =~ "/authorize?"
    end

    test "one authorization covers listing and both echo calls", context do
      client = start(context, "oauth")

      assert {:ok, _tools} = Client.list_tools(client)

      assert {:ok, %Result{model_text: "echo: hi"}} =
               Client.call_tool(client, "echo", %{"text" => "hi"})

      assert {:ok, %Result{model_text: "echo: again"}} =
               Client.call_tool(client, "echo", %{"text" => "again"})

      assert_received {:visited, _url}
      refute_received {:visited, _other}
    end

    test "answers a challenge that names no resource metadata, via the well-known URI",
         context do
      client = start(context, "oauth_bare")

      assert {:ok, _tools} = Client.list_tools(client)
      assert_received {:visited, url}
      assert scope(url) == ["read"]
    end

    test "is reached with a Client ID Metadata Document when that is all it offers", context do
      auth = auth(context, client_id_metadata_url: "https://lemieux.example/client.json")
      client = start(context, "oauth_cimd", auth: auth)

      assert {:ok, _tools} = Client.list_tools(client)

      assert_received {:visited, url}
      assert URI.decode(url) =~ "client_id=https://lemieux.example/client.json"
    end
  end

  describe "the authorization request" do
    test "carries PKCE, the resource, and the scope the challenge asked for", context do
      client = start(context, "oauth")

      assert {:ok, _tools} = Client.list_tools(client)
      assert_received {:visited, url}

      params = url |> URI.parse() |> Map.get(:query) |> URI.decode_query()

      assert params["code_challenge_method"] == "S256"
      assert params["resource"] == "http://127.0.0.1:#{context.port}/mcp"
      # The server's challenge said `scope="read"`, and the challenge is
      # authoritative for the operation.
      assert params["scope"] == "read"
      assert params["redirect_uri"] == "http://127.0.0.1:#{context.port}/callback"
    end
  end

  describe "what is kept" do
    test "the store keeps the registration and reuses the token for this issuer and resource",
         context do
      client = start(context, "oauth")
      assert {:ok, _tools} = Client.list_tools(client)

      issuer = "http://127.0.0.1:#{context.port}"

      assert {:ok, token} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert token["access_token"] =~ "at-"
      assert token["refresh_token"] =~ "rt-"
      assert token["requested_scopes"] == ["read"]
      assert {:ok, %{"client_id" => client_id}} = Store.fetch_client(context.store, issuer)
      assert client_id =~ "client-"
      assert_received {:visited, _url}

      assert {:ok, _tools} = Client.list_tools(cold_start(context))
      assert {:ok, ^token} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
    end
  end

  describe "an expired token" do
    test "is refreshed mid-session, and the call succeeds", context do
      client = start(context, "oauth")
      issuer = "http://127.0.0.1:#{context.port}"

      assert {:ok, _tools} = Client.list_tools(client)
      assert {:ok, first} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      refute Flow.expired?(first)

      # Keep the client's cached token, but make the server reject it. The
      # next call must recover from the 401 rather than proactively refresh.
      assert {:ok, %{status: 200, body: %{"expired" => expired}}} =
               Req.post(issuer <> "/_fixture/expire",
                 json: %{"access_token" => first["access_token"]},
                 retry: false
               )

      assert expired == first["access_token"]

      assert {:ok, %Result{model_text: "echo: hi"}} =
               Client.call_tool(client, "echo", %{"text" => "hi"})

      assert {:ok, second} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert second["access_token"] =~ "at-"
      refute second["access_token"] == first["access_token"]

      # One visit, at the start. Refreshing must not need a person.
      assert_received {:visited, _url}
      refute_received {:visited, _other}
    end

    test "found in the store at startup is refreshed rather than re-authorized", context do
      client = start(context, "oauth_short")
      assert {:ok, _tools} = Client.list_tools(client)
      assert_received {:visited, _url}

      issuer = "http://127.0.0.1:#{context.port}"
      assert {:ok, first} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert Flow.expired?(first)
      assert {:ok, _tools} = Client.list_tools(cold_start(context))
      assert {:ok, refreshed} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert refreshed["access_token"] =~ "at-"
      refute refreshed["access_token"] == first["access_token"]
    end

    test "whose refresh is refused is forgotten, so it is not retried forever", context do
      client = start(context, "oauth_short")
      issuer = "http://127.0.0.1:#{context.port}"

      assert {:ok, _tools} = Client.list_tools(client)

      # A refresh token the authorization server has never heard of: the
      # fixture answers `invalid_grant`, which is what a revoked one looks like.
      {:ok, token} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")

      :ok =
        Store.put_token(context.store, issuer, issuer <> "/mcp", %{
          token
          | "refresh_token" => "rt-gone"
        })

      third = client(context, "third", auth(context, redirect: nil))

      assert {:error, reason} = Client.list_tools(third)
      assert reason =~ "cannot open a browser"

      # And the dead token is gone rather than waiting to be retried on the
      # next run, and the one after that.
      assert Store.fetch_token(context.store, issuer, issuer <> "/mcp") == :error
    end
  end

  describe "a scope the first authorization did not ask for" do
    test "step-up requests both scopes and refreshing preserves them", context do
      client = start(context, "oauth")

      assert {:ok, _tools} = Client.list_tools(client)
      assert_received {:visited, first}

      assert {:ok, %Result{model_text: "you may write"}} =
               Client.call_tool(client, "privileged", %{})

      assert_received {:visited, second}

      assert scope(first) == ["read"]
      # Not just "write": asking for only the challenged scope would give up
      # the read access the session already had.
      assert Enum.sort(scope(second)) == ["read", "write"]

      issuer = "http://127.0.0.1:#{context.port}"
      assert {:ok, stepped} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert Enum.sort(stepped["requested_scopes"]) == ["read", "write"]

      # Expire the stepped-up token so the next call hits a 401 advertising only
      # `scope="read"` and refreshes without dropping the earlier `write` scope.
      assert {:ok, %{status: 200}} =
               Req.post(issuer <> "/_fixture/expire",
                 json: %{"access_token" => stepped["access_token"]},
                 retry: false
               )

      assert {:ok, %Result{model_text: "echo: after refresh"}} =
               Client.call_tool(client, "echo", %{"text" => "after refresh"})

      refute_received {:visited, _reauthorized}
      assert {:ok, refreshed} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert refreshed["access_token"] =~ "at-"
      refute refreshed["access_token"] == stepped["access_token"]
      assert Enum.sort(refreshed["requested_scopes"]) == ["read", "write"]
    end
  end

  describe "without a way to open a browser" do
    test "an unauthorized server is an error saying where to authorize instead", context do
      client = start(context, "oauth", auth: auth(context, redirect: nil))

      assert {:error, reason} = Client.list_tools(client)
      assert reason =~ "cannot open a browser"
      assert reason =~ "credentials.json"
    end
  end

  defp consent_session(context, redirect, opts \\ []) do
    serve("oauth", context.port)

    {:ok, session} =
      Lemieux.start_session(
        [
          supervisor: context.runtime,
          provider: Scripted.new([]),
          model: "test:model",
          tools: [],
          store: JSONL.new(context.tmp_dir),
          mcp_auth: auth(context, redirect: redirect)
        ] ++ opts
      )

    session
  end

  defp waiting_redirect(tag) do
    test = self()
    visit = browser()

    fn url, uri ->
      send(test, {tag, self()})

      receive do
        :continue -> visit.(url, uri)
      end
    end
  end

  defp interactive_add(session, context) do
    Task.async(fn ->
      Session.add_mcp_servers(session, [http_config(context)], interactive_auth: true)
    end)
  end

  describe "while nobody is at a browser yet" do
    setup context do
      runtime = SessionFixtures.new_runtime()
      Map.put(context, :runtime, runtime)
    end

    # A session connecting its servers at startup must not hold on a browser
    # round trip nobody has started; the host offers it when asked.
    test "a server needing consent is reported as needs_auth, and no browser opens", context do
      serve("oauth", context.port)
      test = self()

      watched = fn _url, _redirect_uri ->
        send(test, :browser_opened)
        {:error, "no"}
      end

      {result, _log} =
        with_log(fn ->
          MCP.connect_server(http_config(context),
            supervisor: context.runtime,
            auth: auth(context, redirect: watched),
            interactive_auth: false
          )
        end)

      assert {:error, %{name: "fixture", reason: {:needs_auth, info}}} = result
      assert info.server == "fixture"
      assert info.url == "http://127.0.0.1:#{context.port}/mcp"
      assert info.resource =~ "/mcp"
      refute_received :browser_opened
    end

    test "a browser helper's normal exit does not end discovery", context do
      serve("oauth", context.port)
      visit = browser()

      redirect = fn url, uri ->
        # System.cmd's linked Port leaves an EXIT message when the MCP client
        # traps exits, just as the platform browser opener does.
        {"", 0} = System.cmd("python3", ["-c", "pass"])
        visit.(url, uri)
      end

      {result, _log} =
        with_log(fn ->
          MCP.connect_server(http_config(context),
            supervisor: context.runtime,
            auth: auth(context, redirect: redirect)
          )
        end)

      assert {:ok, %{client: client, tools: [_ | _]}} = result
      assert Client.info(client).ready?
    end

    test "explicit add signs in continuously while session reads stay responsive", context do
      session =
        consent_session(context, waiting_redirect(:signing_in),
          mcp_connect_opts: [interactive_auth: false]
        )

      capture_log(fn ->
        task =
          interactive_add(session, context)

        assert_receive {:signing_in, client}
        assert Session.info(session).mcp |> Enum.any?(&(&1.status == :connecting))
        send(client, :continue)
        assert Task.await(task) == :ok
        assert [%{tool_count: 3, error: nil}] = Session.mcp_status(session)
        assert :ok = Session.reconnect_mcp(session, "fixture")
        refute_receive {:signing_in, _}, 50
        assert Process.alive?(session)
      end)
    end

    test "cancelled add leaves the session usable and retry reuses its descriptor", context do
      test = self()

      redirect = fn _, _ ->
        send(test, {:cancelled, self()})
        {:error, "authorization cancelled"}
      end

      session = consent_session(context, redirect, mcp_connect_opts: [interactive_auth: false])

      capture_log(fn ->
        assert :ok =
                 Session.add_mcp_servers(session, [http_config(context)], interactive_auth: true)

        assert_received {:cancelled, first}
        assert [%{name: "fixture", error: error}] = Session.mcp_status(session)
        assert error =~ "cancelled"
        assert Process.alive?(session)
        assert :ok = Session.reconnect_mcp(session, "fixture")
        assert_receive {:cancelled, retry}
        refute retry == first
        assert [%{name: "fixture", error: retried}] = Session.mcp_status(session)
        assert retried =~ "cancelled"
      end)
    end

    test "a close notification arriving before discovery settles cannot become connected",
         context do
      session = consent_session(context, waiting_redirect(:consent_client))

      capture_log(fn ->
        task =
          interactive_add(session, context)

        assert_receive {:consent_client, client}
        send(session, {:mcp_connection_closed, %{server: "fixture", client: client}})
        assert [%{status: :connecting}] = Session.info(session).mcp
        send(client, :continue)
        assert Task.await(task) == :ok

        assert [%{tool_count: 0, error: "connection closed; reconnect to retry"}] =
                 Session.mcp_status(session)

        assert [] = Session.catalog(session)
        refute Process.alive?(client)
      end)
    end

    test "cancelling a completed but unsettled connection closes its client", context do
      test = self()
      session = consent_session(context, waiting_redirect(:pending_client))

      capture_log(fn ->
        adding =
          interactive_add(session, context)

        assert_receive {:pending_client, client}
        [{_ref, {_name, connector}}] = Map.to_list(:sys.get_state(session).mcp_pending)
        connector_ref = Process.monitor(connector.pid)
        client_ref = Process.monitor(client)
        :sys.suspend(session)

        removing =
          Task.async(fn ->
            tag = make_ref()
            send(session, {:"$gen_call", {self(), tag}, {:remove_mcp_server, "fixture"}})
            send(test, :removal_queued)

            receive do
              {^tag, result} -> result
            end
          end)

        try do
          assert_receive :removal_queued
          send(client, :continue)
          assert_receive {:DOWN, ^connector_ref, :process, _pid, :normal}
        after
          :sys.resume(session)
        end

        assert Task.await(removing) == :ok
        assert Task.await(adding) == :ok
        assert_receive {:DOWN, ^client_ref, :process, ^client, _reason}
        assert [] = Session.mcp_status(session)
      end)
    end

    test "removing a server during consent closes the pending client", context do
      test = self()

      redirect = fn _url, _uri ->
        send(test, {:waiting_for_consent, self()})

        receive do
          :never -> {:error, "cancelled"}
        end
      end

      session = consent_session(context, redirect)

      capture_log(fn ->
        task =
          interactive_add(session, context)

        assert_receive {:waiting_for_consent, client}
        ref = Process.monitor(client)
        assert :ok = Session.remove_mcp_server(session, "fixture")
        assert_receive {:DOWN, ^ref, :process, ^client, :killed}
        assert Task.await(task) == :ok
        assert [] = Session.mcp_status(session)
        assert Process.alive?(session)
      end)
    end

    test "terminal interactive add completes OAuth and retains saved global config", context do
      serve("oauth", context.port)
      config = LemieuxTest.Paths.private_file!(context.tmp_dir, "config.json", ~s({"version":1}))

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          capture_log(fn ->
            assert :ok =
                     Lemieux.CLI.run(
                       [
                         "mcp",
                         "add",
                         "--global",
                         "--config",
                         config,
                         "fixture",
                         http_config(context)["url"]
                       ],
                       cwd: context.tmp_dir,
                       supervisor: context.runtime,
                       interactive?: true,
                       mcp_auth: auth(context)
                     )
          end)
        end)

      assert output =~ "connected and ready"
      assert_received {:visited, _url}

      assert JSON.decode!(File.read!(config))["mcp_servers"]["fixture"]["url"] ==
               http_config(context)["url"]
    end

    test "background session discovery remains needs-auth without opening a browser", context do
      test = self()

      capture_log(fn ->
        redirect = fn _, _ ->
          send(test, :unexpected_browser)
          {:error, "no"}
        end

        session =
          consent_session(context, redirect,
            mcp_servers: [http_config(context)],
            mcp_connect_opts: [interactive_auth: false]
          )

        assert [%{tool_count: 0}] = Session.mcp_status(session, :infinity)
        assert [%{status: :needs_auth}] = Session.info(session).mcp
        assert [] = Session.mcp_clients(session)
        refute_receive :unexpected_browser, 50
      end)
    end

    test "a token already stored is still used", context do
      serve("oauth", context.port)
      auth = auth(context)

      {{:ok, _first}, _log} =
        with_log(fn ->
          MCP.connect_server(http_config(context), supervisor: context.runtime, auth: auth)
        end)

      {result, _log} =
        with_log(fn ->
          MCP.connect_server(http_config(context),
            supervisor: context.runtime,
            auth: auth(context, redirect: nil),
            interactive_auth: false
          )
        end)

      assert {:ok, %{tools: [_ | _]}} = result
    end
  end

  describe "with no authorization configured at all" do
    test "the refusal names what the server asked for and both ways to answer it", context do
      client = start(context, "oauth", auth: nil)

      assert {:error, reason} = Client.list_tools(client)
      assert reason =~ "HTTP 401"
      assert reason =~ "Lemieux.MCP.Auth"
      assert reason =~ "Bearer ${MY_TOKEN}"
    end
  end

  describe "a token minted for one server" do
    test "is never sent to another, even sharing a credential store", context do
      client = start(context, "oauth")
      assert {:ok, _tools} = Client.list_tools(client)
      assert_received {:visited, _first}

      # A second MCP server, on its own port, so its own issuer and its own
      # resource. Sharing the store must not share the token.
      #
      # Asked for, not guessed. This used to take the first port plus one,
      # which is very often the port some other case has just been given —
      # loopback ephemeral ports are handed out in near-sequence — and then no
      # number of retries helps, because that neighbour holds it for the rest
      # of its test.
      other = free_port()
      serve("oauth", other)

      elsewhere =
        start_supervised!(
          {Client,
           server: "elsewhere",
           transport:
             {HTTP,
              %{
                url: "http://127.0.0.1:#{other}/mcp",
                auth:
                  Auth.new(
                    store: context.store,
                    redirect_uri: "http://127.0.0.1:#{other}/callback",
                    redirect: browser()
                  )
              }},
           timeout: :timer.seconds(10)},
          id: {:oauth_elsewhere, other}
        )

      assert {:ok, _tools} = Client.list_tools(elsewhere)

      # It authorized separately rather than reaching for the token it already
      # had — which is what resource binding is for.
      assert_received {:visited, second}
      assert second =~ ":#{other}/authorize"

      issuer = "http://127.0.0.1:#{context.port}"
      other_issuer = "http://127.0.0.1:#{other}"

      assert {:ok, one} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      assert {:ok, two} = Store.fetch_token(context.store, other_issuer, other_issuer <> "/mcp")

      refute one["access_token"] == two["access_token"]
    end
  end

  describe "a token" do
    test "stays out of the model requests and stored transcript", context do
      %{runtime: runtime, store: store} = SessionFixtures.runtime(context.tmp_dir)

      serve("oauth", context.port)

      provider =
        Scripted.new([
          [
            {:tool_call, %{id: "m1", name: "fixture__echo", arguments: %{"text" => "hi"}}},
            {:done, :tool_calls}
          ],
          [{:done, :stop}]
        ])

      {:ok, session} =
        Lemieux.start_session(
          supervisor: runtime,
          provider: provider,
          store: store,
          model: "test:model",
          subscriber: self(),
          tools: [],
          mcp_auth: auth(context),
          mcp_servers: [
            %{
              "name" => "fixture",
              "transport" => "http",
              "url" => "http://127.0.0.1:#{context.port}/mcp"
            }
          ]
        )

      SessionFixtures.begin_turn(session, "use the tool")
      SessionFixtures.await_stop(session)

      issuer = "http://127.0.0.1:#{context.port}"
      assert {:ok, token} = Store.fetch_token(context.store, issuer, issuer <> "/mcp")
      secret = token["access_token"]

      # Everything the model was shown, and everything written down about the
      # session. A credential in either is a credential in a log file, a
      # replayed transcript, or the next request to a model vendor.
      assert {:ok, entries} = Lemieux.Store.read(store, Session.id(session))
      assert Enum.any?(entries, &(&1.type == :tool_result)), "the tool never ran"

      refute :erlang.term_to_binary(entries) =~ secret
      refute :erlang.term_to_binary(Scripted.requests(provider)) =~ secret
    end
  end

  defp scope(url) do
    url
    |> URI.parse()
    |> Map.get(:query)
    |> URI.decode_query()
    |> Map.get("scope", "")
    |> String.split(" ", trim: true)
  end
end
