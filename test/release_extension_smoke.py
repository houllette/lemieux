"""Exercise a built lmx binary's real extension loader without model calls.

Run: python3 test/release_extension_smoke.py dist/lmx/_build/prod/rel/lmx/bin/lmx
Build on the matching host/toolchain first; this test never downloads code.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


# Use the shipped Elixir compiler to produce the two sample versions in a
# disposable VM. Every installation and check runs in a fresh process.
SAMPLE_PACKAGES = r'''
for {version, limit} <- [{"0.1.0", 11}, {"0.2.0", 12}] do
  name = "lemieux_install_smoke"
  module = Module.concat(["InstalledSmoke", "Build#{limit}"])
  [{^module, beam}] = Code.compile_quoted(quote do
    defmodule unquote(module) do
      import Kernel, except: [apply: 2]
      def apply(harness, _), do: %{harness | max_requests: unquote(limit)}
    end
  end)
  meta = %{"name" => name, "version" => version}
  package = Map.merge(meta, %{"requires" => %{}, "lemieux" => ">= 1.4.0"})
  manifest = %{
    "schema_version" => 1, "extension_api" => Lemieux.Extension.api_version(),
    "module" => inspect(module), "name" => name, "package" => package,
    "versions" => Lemieux.CLI.Extensions.versions(), "ebin" => ["lib/#{name}/ebin"]
  }
  ebin = "lib/#{name}/ebin"
  app = ~s({application,lemieux_install_smoke,[{vsn,"#{version}"},{applications,[kernel,stdlib,elixir,lemieux]}]}.)
  files = [{"extension.json", JSON.encode!(manifest)}, {"#{ebin}/#{name}.app", app},
           {"#{ebin}/#{module}.beam", beam}, {"lib/#{name}/priv/data", "original"}]
  paths = for {path, data} <- files, do: {~c"lmx/otp-#{System.otp_release()}/#{path}", data}
  {:ok, result} = :hex_tarball.create(meta, [{~c"mix.exs", "raise :do_not_execute"} | paths])
  File.write!(Path.join(__DIR__, "#{name}-#{version}.tar"), result.tarball)
end
'''


def test_packages(binary, scratch, extension, env):
    config = scratch / "config.json"
    config.write_text('{"version":1}', encoding="utf-8")
    cache = scratch / "personal extensions"
    env = dict(env, LMX_CONFIG=str(config), LMX_EXTENSIONS_DIR=str(cache),
               LMX_SESSIONS_DIR=str(scratch / "sessions"), LMX_HOME=str(scratch / "state"))

    def invoke(*args, ok=True):
        result = subprocess.run([str(binary), *args], env=env, cwd=scratch,
                                capture_output=True, text=True, timeout=90)
        if (result.returncode == 0) != ok:
            raise RuntimeError(f"{args} returned {result.returncode}: {result.stderr}")
        return result.stdout if ok else result.stderr

    def explain(*args):
        return json.loads(invoke("explain", "--no-delegate", "--no-project-mcp", *args))

    name = "lemieux_install_smoke"
    first = extension / f"{name}-0.1.0.tar"
    second = extension / f"{name}-0.2.0.tar"
    lock = config.with_name("extensions.lock")
    inventory = json.loads(invoke("extension", "inventory"))
    assert "lemieux_systemone_compaction" in inventory["applications"]
    assert "hex_core" in inventory["applications"]
    assert "knowledge" in inventory["capabilities"]
    assert not lock.exists()
    invoke("extension", "new", "lemieux_sample", "--project")
    assert (scratch / "lemieux_sample" / "mix.exs").exists()

    invoke("extension", "add", f"{name}@0.1.0", "--archive", str(first), "--yes")
    old = lock.read_bytes()
    invoke("extension", "doctor")
    active = explain()
    assert active["settings"]["max_requests"] == 11
    assert active["packages"][0]["sha256"] == hashlib.sha256(first.read_bytes()).hexdigest()
    assert "packages" not in explain("--no-user-extensions")
    invoke("extension", "update", f"{name}@0.2.0", "--archive", str(first), "--yes", ok=False)
    assert lock.read_bytes() == old
    assert explain()["settings"]["max_requests"] == 11
    invoke("extension", "update", f"{name}@0.2.0", "--archive", str(second), "--yes")
    assert explain()["settings"]["max_requests"] == 12
    assert "0.2.0" in invoke("extension", "info", name)

    # Rehydrate the lock with the original archive, then check the whole
    # installed tree, including priv, before any activation.
    env["LMX_EXTENSIONS_DIR"] = str(scratch / "fresh")
    before = lock.read_bytes()
    invoke("extension", "sync", "--locked", "--archive", str(second), "--yes")
    assert lock.read_bytes() == before
    invoke("extension", "doctor")
    data, = (scratch / "fresh" / ".hex").glob("*/lib/*/priv/data")
    data.write_text("changed", encoding="utf-8")
    assert "integrity" in invoke("extension", "doctor", ok=False)
    assert "integrity" in invoke("explain", "--no-project-mcp", ok=False)
    assert "packages" not in explain("--no-user-extensions")
    invoke("extension", "remove", name)
    assert "packages" not in explain()
    assert json.loads(lock.read_bytes())["packages"] == []
    print("verified package installation, update, locked restore, tamper detection and recovery")


def report_from(stdout):
    return json.loads(stdout)


def main():
    root = Path(__file__).resolve().parents[1]
    binary = Path(sys.argv[1]).resolve()
    pins = dict(line.split() for line in (root / ".tool-versions").read_text().splitlines())
    with tempfile.TemporaryDirectory(prefix="lmx-extension-smoke-") as scratch:
        scratch = Path(scratch)
        extension = scratch / "extension"
        extension.mkdir()
        (extension / "extension.exs").write_text(SAMPLE_PACKAGES + '''
defmodule NativeExtensionSmoke do
  import Kernel, except: [apply: 2]
  def apply(harness, _) do
    harness = Lemieux.Harness.update_tools(harness, fn tools ->
      Lemieux.Tool.decorate(tools, %{"bash" => &Lemieux.Tool.Override.new!(&1,
        digest: "native-smoke-v1", after: fn result, _, _ -> result end)})
    end)
    %{harness | max_requests: 7}
  end
end
''')
        manifest = {"schema_version": 1, "name": "native-smoke",
                    "module": "NativeExtensionSmoke", "script": "extension.exs",
                    "versions": {"lemieux": (root / "VERSION").read_text().strip(),
                                 "elixir": pins["elixir"].split("-otp-")[0],
                                 "otp": pins["erlang"].split(".")[0]}}
        (extension / "extension.json").write_text(json.dumps(manifest))
        env = dict(os.environ, LMX_CONFIG="none", LMX_HOME=str(scratch / "state"))
        command = [str(binary), "explain", "--config", "none", "--no-delegate", "--no-project-mcp",
                   "--sessions-dir", str(scratch / "sessions"),
                   "--extension-dir", str(extension)]
        baseline_result = subprocess.run(command + ["--no-user-extensions"], env=env, cwd=scratch,
                                         capture_output=True, text=True, timeout=90, check=True)
        baseline = report_from(baseline_result.stdout)
        baseline_bash = next(tool for tool in baseline["tools"] if tool["name"] == "bash")
        result = subprocess.run(command, env=env, cwd=scratch, capture_output=True, text=True, timeout=90)
        if result.returncode:
            raise RuntimeError(result.stderr)
        report = report_from(result.stdout)
        assert report["settings"]["max_requests"] == 7, report
        bash = next(tool for tool in report["tools"] if tool["name"] == "bash")
        # The shipped recipe also decorates Bash (for example, tool guidance).
        # Require exactly one additional native wrapper, preserving that whole
        # baseline rather than assuming the stock tool is undecorated.
        assert bash["implementation"] == ["Lemieux.Tool.Override"] + baseline_bash["implementation"], bash
        # Host policy may follow this extension; its effective settings and
        # decorated tool above establish the contribution, not catalog order.
        loaded = [entry for entry in report["extensions"]
                  if entry["module"] == "NativeExtensionSmoke"]
        assert len(loaded) == 1, "expected one loaded native smoke extension"
        result = subprocess.run(command + ["--no-user-extensions"], env=env, cwd=scratch,
                                capture_output=True, text=True, timeout=90, check=True)
        recovered = report_from(result.stdout)
        # Recovery disables user extensions while retaining the shipped recipe.
        expected = [extension for extension in report["extensions"]
                    if extension["module"] != "NativeExtensionSmoke"]
        assert recovered["extensions"] == expected == baseline["extensions"]
        recovered_bash = next(tool for tool in recovered["tools"] if tool["name"] == "bash")
        assert recovered_bash == baseline_bash
        assert recovered["settings"]["max_requests"] == baseline["settings"]["max_requests"]
        assert not list((scratch / "sessions").glob("*.jsonl"))
        print("verified native extension loading, decoration, diagnostics and recovery")
        test_packages(binary, scratch, extension, env)


if __name__ == "__main__":
    main()
