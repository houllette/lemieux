# Restart reloads ReqLLM and its catalog and starts fresh session servers.
# The session hibernation and queued-turn changes affect live process state.
%{
  schema_version: 1,
  version: "1.6.0",
  from: "1.5.0",
  reviewed: true,
  targets: %{
    "linux" => %{
      mode: :restart,
      reason: "Reload ReqLLM and LLMDB and start session servers with the new queued-turn state."
    },
    "macos" => %{
      mode: :restart,
      reason:
        "Reload the dependency tree and start a fresh terminal with the revised picker and input state."
    },
    "macos_silicon" => %{
      mode: :restart,
      reason:
        "Reload the dependency tree and start a fresh terminal with the revised picker and input state."
    },
    "windows" => %{
      mode: :restart,
      reason:
        "Install the archive manually and restart to load the revised session and terminal code."
    }
  }
}
