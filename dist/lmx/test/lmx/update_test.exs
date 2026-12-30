defmodule Lmx.UpdateTest do
  use ExUnit.Case, async: true
  import Lmx.UpdateFixture, only: [manifest: 1]
  alias Lmx.Update
  alias Lmx.Update.Archive
  alias Lmx.Update.Payload
  alias Lmx.Update.Signature

  @digest String.duplicate("a", 64)
  # Far above any real version, so a check against the running release always
  # sees this manifest as newer.
  @info Lmx.UpdateFixture.entry("10.2.0", "macos_silicon", @digest, @digest)
  @latest "https://github.com/houllette/lemieux/releases/latest/download/update.json"
  @signature "https://github.com/houllette/lemieux/releases/download/v10.2.0/update.json.sig"

  # Throwaway keys, made fresh for this run; the release key never appears here.
  setup_all do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    {_other_public, other} = :crypto.generate_key(:eddsa, :ed25519)
    %{key: Base.encode64(public), private: private, other: other}
  end

  # What check/1 returns for `info`: the entry plus the manifest it was signed in.
  defp offer(info, private) do
    body = manifest(info)

    Map.put(info, "signed_manifest", %{
      "manifest" => body,
      "signature" => Signature.sign(body, private)
    })
  end

  # Serves `routes` (URL => body) through Req's `into` callback, like GitHub
  # does, recording each request; anything else is a 404.
  defp serve(routes, owner \\ self()) do
    fn url, opts ->
      send(owner, {:requested, url})

      case Map.fetch(routes, url) do
        {:ok, body} ->
          {:cont, {_, response}} =
            opts[:into].({:data, body}, {%Req.Request{}, %Req.Response{status: 200}})

          {:ok, response}

        :error ->
          {:ok, %Req.Response{status: 404}}
      end
    end
  end

  defp requested do
    receive do
      {:requested, url} -> [url | requested()]
    after
      0 -> []
    end
  end

  defp archive_fixture(tmp) do
    info = %{@info | "target" => Lmx.Release.target()}
    archive = Path.join(tmp, "fixture.tar.gz")

    :ok =
      :erl_tar.create(
        to_charlist(archive),
        [
          {~c"releases/10.2.0/release.json", JSON.encode!(Map.drop(info, ["sha256"]))},
          {~c"bin/lmx", "fixture code: never execute"}
        ],
        [:compressed]
      )

    bytes = File.read!(archive)
    info = %{info | "sha256" => :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}
    {info, bytes}
  end

  defp serve_archive(info, bytes) do
    url =
      "https://github.com/houllette/lemieux/releases/download/v#{info["version"]}/lmx_#{info["target"]}.tar.gz"

    serve(%{url => bytes})
  end

  @tag :tmp_dir
  test "rejects a corrupt archive before extraction", %{tmp_dir: tmp} = keys do
    info = %{@info | "target" => Lmx.Release.target()}

    get = serve_archive(info, "corrupt")

    assert {:error, :release_integrity} =
             Update.stage(offer(info, keys.private), home: tmp, get: get, public_key: keys.key)

    assert Path.wildcard(Path.join(tmp, "versions/*")) == []
    refute File.exists?(Path.join(tmp, ".update-lock"))
  end

  @tag :tmp_dir
  test "verified staging cannot reuse a modified payload", %{tmp_dir: tmp} = keys do
    {info, bytes} = archive_fixture(tmp)
    get = serve_archive(info, bytes)

    opts = [home: tmp, get: get, public_key: keys.key]
    offer = offer(info, keys.private)
    assert {:ok, staged} = Update.stage(offer, opts)
    assert staged.info == info
    refute File.exists?(Path.join(staged.directory, "download.tar.gz"))
    assert {:ok, ^staged} = Update.stage(offer, opts)
    File.write!(Path.join(staged.directory, ".unexpected"), "extra")
    assert {:error, :version_directory_conflict} = Update.stage(offer, opts)
    File.rm!(Path.join(staged.directory, ".unexpected"))
    # A size comparison alone must not miss a one-byte change.
    launcher = Path.join(staged.directory, "bin/lmx")
    File.write!(launcher, String.replace_suffix(File.read!(launcher), "e", "E"))
    assert {:error, :version_directory_conflict} = Update.stage(offer, opts)
  end

  # install.py extracts with Python's "data" filter, which drops group write,
  # while staging's :erl_tar keeps the archive's mode. A Hex package's 0664
  # file made the two version directories of one archive differ, and staging
  # answered the one install.py had made with :version_directory_conflict on
  # every hourly check (install.py refused the updater's the same way).
  @tag :tmp_dir
  @tag :unix
  test "a version directory install.py made from the same archive is reused",
       %{tmp_dir: tmp} = keys do
    info = %{@info | "target" => Lmx.Release.target()}
    source = Path.join(tmp, "source")
    grammar = "lib/jsv-0.21.2/priv/grammars/email-address.abnf"
    File.mkdir_p!(Path.join(source, Path.dirname(grammar)))
    File.write!(Path.join(source, grammar), "grammar")
    File.chmod!(Path.join(source, grammar), 0o664)
    File.mkdir_p!(Path.join(source, "releases/10.2.0"))

    File.write!(
      Path.join(source, "releases/10.2.0/release.json"),
      JSON.encode!(Map.drop(info, ["sha256"]))
    )

    archive = Path.join(tmp, "fixture.tar.gz")

    :ok =
      :erl_tar.create(
        to_charlist(archive),
        for(top <- ["lib", "releases"], do: {~c"#{top}", ~c"#{Path.join(source, top)}"}),
        [:compressed]
      )

    bytes = File.read!(archive)
    info = %{info | "sha256" => :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)}

    get = serve_archive(info, bytes)

    # The directory install.py makes: the same files, with the filter's modes.
    home = Path.join(tmp, "home")
    installed = Path.join([home, "versions", "10.2.0-" <> String.slice(info["build_id"], 0, 12)])
    File.mkdir_p!(installed)
    :ok = :erl_tar.extract(to_charlist(archive), [:compressed, cwd: to_charlist(installed)])
    assert Bitwise.band(File.stat!(Path.join(installed, grammar)).mode, 0o777) == 0o664
    File.chmod!(Path.join(installed, grammar), 0o644)

    assert {:ok, staged} =
             Update.stage(offer(info, keys.private), home: home, get: get, public_key: keys.key)

    assert staged.directory == installed
    assert Bitwise.band(File.stat!(Path.join(installed, grammar)).mode, 0o777) == 0o644
  end

  test "binary discovery offers only a manifest that verifies, and tolerates offline checks",
       keys do
    info = %{@info | "target" => Lmx.Release.target()}
    body = manifest(info)
    signature = Signature.sign(body, keys.private)
    get = serve(%{@latest => body, @signature => signature})

    assert {:ok, offer} = Update.check(get: get, public_key: keys.key)
    assert Map.delete(offer, "signed_manifest") == info
    assert offer["signed_manifest"] == %{"manifest" => body, "signature" => signature}
    # The signature comes from the release the manifest names, not from
    # `latest`, which can move between the two requests.
    assert requested() == [@latest, @signature]
    assert {:error, :update_unavailable} = Update.check(get: fn _, _ -> {:error, :offline} end)
  end

  test "an unsigned, altered or foreign-signed manifest is reported and never offered", keys do
    info = %{@info | "target" => Lmx.Release.target()}
    body = manifest(info)
    altered = manifest(%{info | "sha256" => String.duplicate("b", 64)})

    for {routes, reason} <- [
          {%{@latest => body}, :signature_missing},
          {%{@latest => altered, @signature => Signature.sign(body, keys.private)},
           :signature_invalid},
          {%{@latest => body, @signature => Signature.sign(body, keys.other)},
           :signature_invalid},
          {%{@latest => body, @signature => "not a signature\n"}, :signature_invalid}
        ] do
      assert {:unverified, "10.2.0", ^reason} =
               Update.check(get: serve(routes), public_key: keys.key)

      assert requested() == [@latest, @signature]
    end

    # A build without a key cannot verify anything, so it does not ask.
    assert {:unverified, "10.2.0", :signing_key_unset} =
             Update.check(get: serve(%{@latest => body}), public_key: "UNSET")

    assert requested() == [@latest]
  end

  test "an older or equal manifest is current, signed or not, without a signature request",
       keys do
    for version <- ["0.0.1", Lemieux.version()] do
      info = %{@info | "target" => Lmx.Release.target(), "version" => version}
      body = manifest(info)
      routes = %{@latest => body}
      assert :current = Update.check(get: serve(routes), public_key: keys.key)
      assert requested() == [@latest]
    end
  end

  @tag :tmp_dir
  test "staging refuses an offer without a verified manifest before locking or downloading",
       %{tmp_dir: tmp} = keys do
    info = %{@info | "target" => Lmx.Release.target()}
    opts = [home: tmp, get: serve(%{}), public_key: keys.key]
    offer = offer(info, keys.private)

    assert {:error, :unsigned_update} = Update.stage(info, opts)

    assert {:error, :signing_key_unset} =
             Update.stage(offer, Keyword.put(opts, :public_key, "UNSET"))

    # The entry must be the one the signature covers, digest included. The
    # signature itself is sound, so this is not reported as tampering.
    assert {:error, :offer_mismatch} =
             Update.stage(%{offer | "sha256" => String.duplicate("b", 64)}, opts)

    other_target = %{info | "target" => "not-#{Lmx.Release.target()}"}

    assert {:error, :offer_mismatch} =
             Update.stage(
               Map.merge(info, Map.take(offer(other_target, keys.private), ["signed_manifest"])),
               opts
             )

    assert {:error, :signature_invalid} = Update.stage(offer(info, keys.other), opts)

    assert {:error, :signature_invalid} =
             Update.stage(put_in(offer, ["signed_manifest", "signature"], "AAAA\n"), opts)

    assert requested() == []
    assert File.ls!(tmp) == []
  end

  test "the installed host explains every unverified update and keeps default notices" do
    for reason <- [:signing_key_unset, :signature_missing, :signature_invalid] do
      notice = Update.unverified_notice("10.2.0", reason)
      assert notice =~ "v10.2.0"
      assert notice =~ "not"
    end

    assert Update.unverified_notice("10.2.0", :signing_key_unset) =~
             "https://github.com/houllette/lemieux/releases"

    assert Update.unverified_notice("10.2.0", :signature_invalid) =~ "tampered"
    # Installation off, or the manual-install host: nothing installs by itself
    # once the signature appears, so the notice must not promise it.
    unsigned = Update.unverified_notice("10.2.0", :signature_missing)
    refute unsigned =~ "installs"
    assert unsigned =~ "once its signed manifest is published"
    assert Update.error_notice(:signature_invalid) =~ "signature verification"
    assert Update.error_notice(:signing_key_unset) =~ "no release-signing key"
    assert Update.error_notice(:download_failed) == nil
    assert Update.error_notice(:offer_mismatch) == nil
  end

  test "the Mix task's signed fixture verifies through the updater" do
    fixtures = Path.expand("../../../../test/fixtures/install", __DIR__)
    key = fixtures |> Path.join("signing-key.pub") |> File.read!()
    body = File.read!(Path.join(fixtures, "update.json"))
    signature = File.read!(Path.join(fixtures, "update.json.sig"))
    {:ok, public} = Signature.parse_public_key(key)
    assert :ok = Signature.verify(body, signature, public)

    assert :ok =
             Signature.verify(
               File.read!(Path.join(fixtures, "SHA256SUMS")),
               File.read!(Path.join(fixtures, "SHA256SUMS.sig")),
               public
             )

    routes = %{
      @latest => body,
      "https://github.com/houllette/lemieux/releases/download/v99.0.0/update.json.sig" =>
        signature
    }

    assert {:ok, %{"version" => "99.0.0", "target" => target}} =
             Update.check(get: serve(routes), public_key: key)

    assert target == Lmx.Release.target()
  end

  # Whether the lock's owner is alive is asked with `kill -0`. Like the other
  # :unix tests here, it covers what only the Unix host does: Windows gets
  # the manual-install host, which never stages or activates (host/1).
  @tag :tmp_dir
  @tag :unix
  test "does not disturb a live updater's lock", %{tmp_dir: tmp} = keys do
    File.write!(Path.join(tmp, ".update-lock"), System.pid())

    info = %{@info | "target" => Lmx.Release.target()}
    opts = [home: tmp, get: serve(%{}), public_key: keys.key]

    assert {:error, :unsigned_update} = Update.stage(info, opts)
    assert File.read!(Path.join(tmp, ".update-lock")) == System.pid()
    assert {:error, :update_in_progress} = Update.stage(offer(info, keys.private), opts)
    assert File.read!(Path.join(tmp, ".update-lock")) == System.pid()
    assert requested() == []
  end

  @tag :tmp_dir
  @tag :unix
  test "another session's installed release is reported even while discovery is offline", %{
    tmp_dir: tmp
  } do
    root = Path.join([tmp, "releases", "10.2.0"])
    File.mkdir_p!(root)
    File.write!(Path.join(root, "release.json"), JSON.encode!(Map.drop(@info, ["sha256"])))
    home = Path.join(tmp, "install")
    File.mkdir!(home)
    File.ln_s!(tmp, Path.join(home, "current"))

    assert {:installed, "10.2.0"} =
             Update.check(home: home, get: fn _, _ -> {:error, :offline} end)
  end

  test "hot eligibility requires the exact predecessor and native/runtime identity" do
    current = %{@info | "version" => "10.1.0"}
    next = %{@info | "upgrade_from" => [%{"version" => "10.1.0", "build_id" => @digest}]}
    assert Update.hot?(current, next)
    refute Update.hot?(current, %{@info | "upgrade_from" => []})
    refute Update.hot?(current, Map.put(next, "erts", "18"))
    refute Update.hot?(current, Map.put(next, "native_id", String.duplicate("b", 64)))
    refute Update.hot?(current, Map.put(next, "dependency_id", String.duplicate("b", 64)))
    refute Update.hot?(current, Map.put(next, "config_id", String.duplicate("b", 64)))
    refute Update.hot?(Map.drop(current, ["dependency_id"]), Map.drop(next, ["dependency_id"]))
    refute Update.hot?(Map.put(current, "build_id", String.duplicate("b", 64)), next)
  end

  @tag :tmp_dir
  test "a stalled request has a deadline and releases its files and lock",
       %{tmp_dir: tmp} = keys do
    owner = self()

    get = fn _, _ ->
      send(owner, {:request, self()})

      receive do
        :never -> {:error, :offline}
      end
    end

    assert {:error, :update_unavailable} = Update.check(get: get, request_timeout: 10)
    assert_receive {:request, request}
    refute Process.alive?(request)

    assert {:error, :download_failed} =
             Update.stage(offer(%{@info | "target" => Lmx.Release.target()}, keys.private),
               home: tmp,
               get: get,
               request_timeout: 10,
               public_key: keys.key
             )

    assert_receive {:request, request}
    refute Process.alive?(request)
    refute File.exists?(Path.join(tmp, ".update-lock"))
    assert Path.wildcard(Path.join(tmp, "versions/*")) == []
  end

  test "does not accept prereleases, wrong targets or invalid hashes" do
    manifest = %{
      "schema_version" => 1,
      "version" => "10.2.0",
      "targets" => %{"macos_silicon" => @info}
    }

    assert {:ok, @info} = Update.select(manifest, "macos_silicon")
    assert {:error, :invalid_manifest} = Update.select(manifest, "linux")

    wrong_target = put_in(manifest, ["targets", "macos_silicon", "target"], "linux")
    assert {:error, :invalid_manifest} = Update.select(wrong_target, "macos_silicon")

    mismatch = %{manifest | "version" => "10.2.1"}
    assert {:error, :invalid_manifest} = Update.select(mismatch, "macos_silicon")

    prerelease = %{manifest | "version" => "10.2.0-rc1"}
    prerelease = put_in(prerelease, ["targets", "macos_silicon", "version"], "10.2.0-rc1")
    assert {:error, :invalid_manifest} = Update.select(prerelease, "macos_silicon")

    assert {:error, :invalid_manifest} =
             Update.select(
               put_in(manifest, ["targets", "macos_silicon", "sha256"], "bad"),
               "macos_silicon"
             )
  end

  @tag :tmp_dir
  test "rejects path traversal before unpacking", %{tmp_dir: tmp} do
    path = Path.join(tmp, "escape.tar.gz")
    :ok = :erl_tar.create(to_charlist(path), [{~c"../outside", "payload"}], [:compressed])
    assert {:error, :unsafe_archive} = Archive.validate(path)

    for name <- [~c"bin//lmx", ~c"bin/lmx/child"] do
      :ok =
        :erl_tar.create(to_charlist(path), [{~c"bin/lmx", "file"}, {name, "payload"}], [
          :compressed
        ])

      assert {:error, :unsafe_archive} = Archive.validate(path)
    end
  end

  @tag :tmp_dir
  @tag :unix
  test "rejects links before unpacking", %{tmp_dir: tmp} do
    path = Path.join(tmp, "escape.tar.gz")
    source = Path.join(tmp, "link")
    File.ln_s!("/etc/passwd", source)
    :ok = :erl_tar.create(to_charlist(path), [to_charlist(source)], [:compressed])
    assert {:error, :unsafe_archive} = Archive.validate(path)
  end

  # The modes the published Windows archive carries (0.8.0: every file 0666
  # or 0777, its one directory 0777), which the release gate must unpack to
  # inspect, and the updater's Unix rule must still refuse.
  @tag :tmp_dir
  @tag :unix
  test "admits modes writable by others only when told to, and setuid never", %{tmp_dir: tmp} do
    windows = Path.join(tmp, "windows.tar.gz")
    file = Path.join(tmp, "file")
    directory = Path.join(tmp, "dir")
    File.write!(file, "packaged file")
    File.chmod!(file, 0o666)
    File.mkdir!(directory)
    File.chmod!(directory, 0o777)

    :ok =
      :erl_tar.create(
        to_charlist(windows),
        [{~c"bin/lmx", to_charlist(file)}, {~c"lib/include", to_charlist(directory)}],
        [:compressed]
      )

    assert {:error, :unsafe_archive} = Archive.validate(windows)
    assert :ok = Archive.validate(windows, writable_by_others: true)

    setuid = Path.join(tmp, "setuid.tar.gz")
    File.chmod!(file, 0o4755)
    :ok = :erl_tar.create(to_charlist(setuid), [{~c"bin/lmx", to_charlist(file)}], [:compressed])
    assert {:error, :unsafe_archive} = Archive.validate(setuid)
    assert {:error, :unsafe_archive} = Archive.validate(setuid, writable_by_others: true)
  end

  @tag :tmp_dir
  @tag :unix
  test "restart activation leaves the running release intact and switches the pointer", %{
    tmp_dir: tmp
  } do
    root = Path.join(tmp, "old")
    version = Lemieux.version()
    File.mkdir_p!(Path.join([root, "releases", version]))

    File.write!(
      Path.join([root, "releases", version, "release.json"]),
      JSON.encode!(%{@info | "version" => version})
    )

    directory = Path.join([tmp, "versions", "new"])
    File.mkdir_p!(Path.join([directory, "releases", @info["version"]]))

    File.write!(
      Path.join([directory, "releases", @info["version"], "release.json"]),
      JSON.encode!(Map.drop(@info, ["sha256"]))
    )

    File.ln_s!(root, Path.join(tmp, "current"))
    {:ok, payload} = Payload.fingerprint(directory)

    assert {:ok, :restart} =
             Update.activate(%{directory: directory, info: @info, payload: payload}, self(),
               home: tmp,
               root: root,
               extensions?: false
             )

    assert {:ok, ^directory} = File.read_link(Path.join(tmp, "current"))
    File.mkdir!(Path.join(tmp, "failed-updates"))
    File.write!(Path.join([tmp, "failed-updates", @info["build_id"]]), "failed health check")

    assert {:error, :quarantined_update} =
             Update.activate(%{directory: directory, info: @info, payload: payload}, self(),
               home: tmp,
               root: root
             )

    File.rm!(Path.join([tmp, "failed-updates", @info["build_id"]]))
    assert File.regular?(Path.join([root, "releases", version, "release.json"]))
    # An old screen must never undo another screen's newer installation.
    File.write!(
      Path.join([directory, "releases", @info["version"], "release.json"]),
      JSON.encode!(Map.drop(Map.put(@info, "version", "10.3.0"), ["sha256"]))
    )

    older = Path.join([tmp, "versions", "older"])
    File.cp_r!(directory, older)

    File.write!(
      Path.join([older, "releases", @info["version"], "release.json"]),
      JSON.encode!(Map.drop(@info, ["sha256"]))
    )

    {:ok, payload} = Payload.fingerprint(older)

    assert {:error, :superseded_update} =
             Update.activate(%{directory: older, info: @info, payload: payload}, self(),
               home: tmp,
               root: root
             )

    assert {:ok, ^directory} = File.read_link(Path.join(tmp, "current"))
    File.write!(Path.join(older, ".tampered"), "new file after download")

    assert {:error, :release_integrity} =
             Update.activate(%{directory: older, info: @info, payload: payload}, self(),
               home: tmp,
               root: root
             )
  end

  @tag :tmp_dir
  test "discards 302 redirect bodies during download and enforces the byte cap across hops",
       %{tmp_dir: tmp} = keys do
    {info, bytes} = archive_fixture(tmp)
    signed_offer = offer(info, keys.private)
    redirect_html = "<html><body>You are being redirected to the release asset.</body></html>"
    archive_path = "/houllette/lemieux/releases/download/v10.2.0/lmx_#{info["target"]}.tar.gz"
    owner = self()

    port =
      start_http_server(
        %{
          archive_path => {302, [{"Location", "/cdn/archive.tar.gz"}], redirect_html},
          "/cdn/archive.tar.gz" => {200, [{"Content-Type", "application/octet-stream"}], bytes}
        },
        owner
      )

    get = fn url, opts ->
      uri = URI.parse(url)
      Req.get("http://127.0.0.1:#{port}#{uri.path}", opts)
    end

    home = Path.join(tmp, "home")

    assert {:ok, staged} = Update.stage(signed_offer, home: home, get: get, public_key: keys.key)
    assert staged.info == info
    assert_receive {:http_path, ^archive_path}
    assert_receive {:http_path, "/cdn/archive.tar.gz"}

    # The combined 302 HTML + 200 tarball exceeds max_download even though each
    # response alone fits: redirect hops must not reset the download cap.
    capped_home = Path.join(tmp, "capped")
    limit = byte_size(bytes) + 10
    assert byte_size(redirect_html) > 20
    assert byte_size(redirect_html) <= limit

    assert {:error, :download_failed} =
             Update.stage(signed_offer,
               home: capped_home,
               get: get,
               public_key: keys.key,
               max_download: limit
             )

    assert_receive {:http_path, ^archive_path}
    assert_receive {:http_path, "/cdn/archive.tar.gz"}
    assert Path.wildcard(Path.join(capped_home, "versions/*")) == []
  end

  @tag :tmp_dir
  test "rejects https to http redirect downgrades for metadata and archive downloads",
       %{tmp_dir: tmp} = keys do
    info = %{@info | "target" => Lmx.Release.target()}
    owner = self()
    archive_path = "/houllette/lemieux/releases/download/v10.2.0/lmx_#{info["target"]}.tar.gz"
    manifest_path = "/houllette/lemieux/releases/latest/download/update.json"

    port =
      start_http_server(
        %{
          archive_path =>
            {302, [{"Location", "http://127.0.0.1/downgraded.tar.gz"}], "<html>redirect</html>"},
          manifest_path =>
            {302, [{"Location", "http://example.invalid/update.json"}], "<html>redirect</html>"}
        },
        owner
      )

    get = fn url, opts ->
      uri = URI.parse(url)
      send(owner, {:requested_url, url})
      Req.get("http://127.0.0.1:#{port}#{uri.path}", opts)
    end

    assert {:error, :download_failed} =
             Update.stage(offer(info, keys.private),
               home: tmp,
               get: get,
               public_key: keys.key
             )

    assert_receive {:requested_url,
                    "https://github.com/houllette/lemieux/releases/download/v10.2.0/lmx_" <> _}

    refute_receive {:requested_url, "http://" <> _}, 100
    assert Path.wildcard(Path.join(tmp, "versions/*")) == []

    assert {:error, :update_unavailable} = Update.check(get: get, public_key: keys.key)
    assert_receive {:requested_url, @latest}
    refute_receive {:requested_url, "http://" <> _}, 100
  end

  @tag :tmp_dir
  @tag :unix
  test "lease retries when a transient update lock clears shortly after start", %{tmp_dir: tmp} do
    lock = Path.join(tmp, ".update-lock")
    File.write!(lock, System.pid())

    releaser =
      Task.async(fn ->
        Process.sleep(80)
        File.rm!(lock)
      end)

    lease = Update.lease(home: tmp, lease_file: nil, wait_ms: 2_000, poll_ms: 20)
    Task.await(releaser)

    assert [^lease] = Path.wildcard(Path.join(tmp, "running/*"))
    assert File.read!(lease) == System.pid()
    assert :ok = Update.release_lease(lease)
    refute File.exists?(lease)

    transferred = Path.join(tmp, "transferred-lease")
    File.write!(transferred, "1")
    File.write!(lock, System.pid())

    releaser =
      Task.async(fn ->
        Process.sleep(60)
        File.rm!(lock)
      end)

    assert Update.lease(home: tmp, lease_file: transferred, wait_ms: 2_000, poll_ms: 20) == nil
    Task.await(releaser)
    assert File.read!(transferred) == System.pid()

    File.write!(lock, System.pid())

    File.write!(transferred, "1")

    for file <- [nil, transferred] do
      assert_raise RuntimeError,
                   ~r/cannot register CLI launch: \{:error, :update_in_progress\}/,
                   fn ->
                     Update.lease(home: tmp, lease_file: file, wait_ms: 40, poll_ms: 10)
                   end
    end

    assert File.read!(transferred) == "1"
    assert File.read!(lock) == System.pid()
    File.rm!(lock)
  end

  defmodule PreCommitFailHandler do
    @moduledoc false

    def set_unpacked(rel_path, []) do
      version = rel_path |> to_string() |> Path.dirname() |> Path.basename()
      {:ok, to_charlist(version)}
    end

    def check_install_release(_new), do: {:ok, ~c"old", []}

    def install_release(_new) do
      marker = Process.get(:lmx_test_marker)
      send(self(), {:install_release_called, is_binary(marker) and File.exists?(marker)})
      {:error, {:old_processes, __MODULE__}}
    end
  end

  @tag :tmp_dir
  @tag :unix
  test "hot activation cleans up its failure marker and falls back to restart on pre-commit refusal",
       %{tmp_dir: tmp} do
    {root, directory, next_info, payload} = hot_fixture(Path.join(tmp, "precommit"))
    home = Path.join(tmp, "precommit")
    tui = start_supervised!({Agent, fn -> %{user_state: %{session: nil}} end})
    marker = Path.join([home, "failed-updates", next_info["build_id"]])
    Process.put(:lmx_test_marker, marker)

    assert {:ok, :restart} =
             Update.activate(%{directory: directory, info: next_info, payload: payload}, tui,
               home: home,
               root: root,
               extensions?: false,
               release_handler: PreCommitFailHandler,
               generate_config: fn _root, _vsn -> :ok end
             )

    assert_received {:install_release_called, true}
    refute File.exists?(marker)
    assert {:ok, ^directory} = File.read_link(Path.join(home, "current"))

    # A marker creation error also falls back cleanly to restart without calling install_release.
    blocked_home = Path.join(tmp, "marker_blocked")
    {blocked_root, blocked_dir, blocked_info, blocked_payload} = hot_fixture(blocked_home)
    File.write!(Path.join(blocked_home, "failed-updates"), "blocks mkdir_p")

    assert {:ok, :restart} =
             Update.activate(
               %{directory: blocked_dir, info: blocked_info, payload: blocked_payload},
               tui,
               home: blocked_home,
               root: blocked_root,
               extensions?: false,
               release_handler: PreCommitFailHandler,
               generate_config: fn _root, _vsn -> :ok end
             )

    refute_received {:install_release_called, _}
    assert {:ok, ^blocked_dir} = File.read_link(Path.join(blocked_home, "current"))
  end

  @tag :tmp_dir
  @tag :unix
  test "a hot-capable update requires confirmation that no extensions are active", %{tmp_dir: tmp} do
    tui = start_supervised!({Agent, fn -> %{user_state: %{session: nil}} end})

    for extensions <- [[], [extensions?: true]] do
      home = Path.join(tmp, if(extensions == [], do: "unknown", else: "loaded"))
      {root, directory, info, payload} = hot_fixture(home)
      opts = [home: home, root: root, release_handler: PreCommitFailHandler] ++ extensions
      staged = %{directory: directory, info: info, payload: payload}
      assert {:ok, :restart} = Update.activate(staged, tui, opts)
      assert {:ok, ^directory} = File.read_link(Path.join(home, "current"))
      refute_received {:install_release_called, _}
    end
  end

  defp hot_fixture(home) do
    current_version = Lemieux.version()
    next_version = @info["version"]
    root = Path.join(home, "root")
    File.mkdir_p!(Path.join(root, "lib"))
    File.mkdir_p!(Path.join([root, "releases", current_version]))

    current_info = %{@info | "version" => current_version}

    File.write!(
      Path.join([root, "releases", current_version, "release.json"]),
      JSON.encode!(Map.drop(current_info, ["sha256"]))
    )

    next_info = %{
      @info
      | "build_id" => String.duplicate("c", 64),
        "upgrade_from" => [
          %{"version" => current_version, "build_id" => current_info["build_id"]}
        ]
    }

    directory = Path.join([home, "versions", "#{next_version}-cccccccccccc"])
    File.mkdir_p!(Path.join([directory, "lib", "lemieux-#{next_version}"]))
    File.mkdir_p!(Path.join([directory, "lib", "lmx-#{next_version}"]))
    File.mkdir_p!(Path.join([directory, "releases", next_version]))
    File.write!(Path.join([directory, "releases", next_version, "lmx.rel"]), "{release}.\n")

    File.write!(
      Path.join([directory, "releases", next_version, "release.json"]),
      JSON.encode!(Map.drop(next_info, ["sha256"]))
    )

    File.ln_s!(root, Path.join(home, "current"))
    {:ok, payload} = Payload.fingerprint(directory)
    {root, directory, next_info, payload}
  end

  defp start_http_server(responses, owner) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    server = spawn(fn -> accept_loop(listen, responses, owner) end)

    on_exit(fn ->
      :gen_tcp.close(listen)
      Process.exit(server, :shutdown)
    end)

    port
  end

  defp accept_loop(listen, responses, owner) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        spawn(fn -> handle_connection(socket, responses, owner) end)
        accept_loop(listen, responses, owner)

      {:error, _closed} ->
        :ok
    end
  end

  defp handle_connection(socket, responses, owner) do
    case read_request_path(socket, "") do
      {:ok, path} ->
        send(owner, {:http_path, path})
        {status, headers, body} = Map.get(responses, path, {404, [], "not found"})

        head = [
          "HTTP/1.1 #{status} #{status_text(status)}\r\n",
          Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end),
          "Content-Length: #{byte_size(body)}\r\n",
          "Connection: close\r\n\r\n"
        ]

        _ = :gen_tcp.send(socket, [head, body])

      :error ->
        :ok
    end
  after
    :gen_tcp.close(socket)
  end

  defp read_request_path(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      parse_request_path(buffer)
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, chunk} -> read_request_path(socket, buffer <> chunk)
        {:error, _} -> :error
      end
    end
  end

  defp parse_request_path(buffer) do
    with [request_line | _] <- String.split(buffer, "\r\n", parts: 2),
         [_method, path | _] <- String.split(request_line, " ") do
      {:ok, path}
    else
      _ -> :error
    end
  end

  defp status_text(200), do: "OK"
  defp status_text(302), do: "Found"
  defp status_text(404), do: "Not Found"
end
