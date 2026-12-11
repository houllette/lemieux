"""Prove the installed launcher hands its standard input to the packaged VM.

The launcher backgrounds the release so it can forward signals, and POSIX
gives a backgrounded command /dev/null as standard input unless it redirects
its own. A regression there is invisible to every other smoke test: nothing
else pipes into `lmx`. Here a script extension's initialization reads the
whole of standard input inside the real release and refuses to load unless it
received exactly what this test piped in.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

SCRIPT = r'''
defmodule ReleaseStdinSmoke do
  import Kernel, except: [apply: 2]

  def init(config: %{"expected" => expected, "receipt" => receipt}) do
    case IO.read(:stdio, :eof) do
      ^expected ->
        File.write!(receipt, expected)
        {:ok, []}
      other -> {:error, "standard input did not reach the release: #{inspect(other)}"}
    end
  end

  def apply(harness, _state), do: harness
end
'''

EXPECTED = "piped prompt\nsecond line\n"


def check_registry_auth(binary, scratch, env):
    config = scratch / "registry config.json"
    config.write_text(json.dumps({"providers": {"anthropic": {"api_key": "offline-fixture"}}}))
    config.chmod(0o600)
    args = ["acp", "--config", str(config)]
    packet = {
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": 1, "clientCapabilities": {"_meta": {"terminal-auth": True}}},
    }
    output = subprocess.check_output([str(binary), *args], input=json.dumps(packet) + "\n",
                                     env=env, cwd=scratch, text=True, timeout=120)
    methods = json.loads(output)["result"]["authMethods"]
    if os.name == "nt":
        assert methods == [], "legacy terminal setup requires a Unix executable"
    else:
        method, = methods
        task = method["_meta"]["terminal-auth"]
        assert method["id"] == "setup" and task["args"] == ["acp", "setup", *args[1:]]
        launcher = Path(task["command"])
        assert launcher.is_absolute() and os.access(launcher, os.X_OK)
        model = "anthropic:claude-sonnet-5"
        subprocess.run([str(launcher), *task["args"]], input=model + "\n", cwd=scratch,
                       env=env, capture_output=True, check=True, text=True, timeout=120)
        assert json.loads(config.read_text())["model"] == model


def main():
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="lmx-stdin-smoke-") as scratch:
        scratch = Path(scratch)
        extension = scratch / "extension"
        extension.mkdir()
        (extension / "smoke.exs").write_text(SCRIPT)
        # A VM that dies writes erl_crash.dump into its working directory;
        # keep any such dump in the scratch directory, never the checkout.
        env = dict(os.environ, LMX_CONFIG="none", ERL_CRASH_DUMP=str(scratch / "erl_crash.dump"))
        base = [str(binary), "explain", "--config", "none", "--no-delegate", "--no-project-mcp"]
        diagnostics = subprocess.check_output(base + ["--no-user-extensions"], env=env, cwd=scratch,
                                              stdin=subprocess.DEVNULL, text=True, timeout=120)
        manifest = {"schema_version": 1, "name": "stdin-smoke", "module": "ReleaseStdinSmoke",
                    "script": "smoke.exs",
                    "versions": json.loads(diagnostics)["diagnostics"]["versions"],
                    "options": {"expected": EXPECTED, "receipt": str(scratch / "stdin-received")}}
        (extension / "extension.json").write_text(json.dumps(manifest))
        result = subprocess.run(base + ["--extension-dir", str(extension)], env=env, cwd=scratch,
                                input=EXPECTED, capture_output=True, text=True, timeout=120)
        if result.returncode:
            raise RuntimeError(f"stdin smoke failed ({result.returncode}): {result.stderr}")
        report = json.loads(result.stdout)
        loaded = [entry for entry in report["extensions"]
                  if entry["module"] == "ReleaseStdinSmoke"]
        assert len(loaded) == 1, "expected one loaded stdin smoke extension"
        assert (scratch / "stdin-received").read_text() == EXPECTED
        print("verified the installed launcher passes standard input to the release")

        for version in (1, 2):
            packets = [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                 "params": {"protocolVersion": version,
                            "info": {"name": "release-smoke", "version": "1"}}},
                {"jsonrpc": "2.0", "id": 2, "method": "_release_smoke_unknown", "params": {}},
            ]
            result = subprocess.run(
                [str(binary), "acp", "--config", "none", "--no-user-extensions"],
                env=env, cwd=scratch,
                input="".join(json.dumps(packet) + "\n" for packet in packets),
                capture_output=True, text=True, timeout=120,
            )
            assert result.returncode == 0, "ACP launcher failed"
            replies = [json.loads(line) for line in result.stdout.splitlines()]
            assert len(replies) == 2, "ACP stdout contains unexpected output"
            assert replies[0]["id"] == 1 and replies[0]["result"]["protocolVersion"] == version
            assert replies[1]["id"] == 2 and replies[1]["error"]["code"] == -32601
        check_registry_auth(binary, scratch, env)
        print("verified packaged ACP framing, version negotiation and EOF without a model request")


if __name__ == "__main__":
    main()
