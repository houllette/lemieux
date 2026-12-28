# The dependency identity changed on every target. Start fresh processes
# so existing sessions never retain callbacks from the old provider tree.
%{
  schema_version: 1,
  version: "1.7.0",
  from: "1.6.0",
  reviewed: true,
  targets: %{
    "linux" => %{
      mode: :restart,
      reason: "Reload the updated LLMDB and JSV dependencies and initialize browser tools."
    },
    "macos" => %{
      mode: :restart,
      reason: "Reload the updated dependency tree and initialize the browser settings panel."
    },
    "macos_silicon" => %{
      mode: :restart,
      reason:
        "The dependency and native identities differ from 1.6.0 and browser modules are new."
    },
    "windows" => %{
      mode: :restart,
      reason:
        "Install the archive manually and restart to load the updated dependencies and tools."
    }
  }
}
