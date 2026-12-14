# All four 1.4.0 archives lack hex_core and ship LLMDB 2026.11.6 and Zoi 0.19.
# The new ReqLLM revision also changes code under the same application version.
# A running CLI retains TUI callbacks, memory grants and the extension modules
# it loaded at startup. Rebuild that harness on resume and verify package pins
# against the user's config before accepting the recorded tool catalog.
%{
  schema_version: 1,
  version: "1.5.0",
  from: "1.4.0",
  reviewed: true,
  targets: %{
    "linux" => %{
      mode: :restart,
      reason: "Load hex_core, the new extension installer and the updated ReqLLM dependency tree."
    },
    "macos" => %{
      mode: :restart,
      reason: "The Intel build adds provider and retrieval modules and changes the TUI callbacks."
    },
    "macos_silicon" => %{
      mode: :restart,
      reason: "The Apple Silicon build adds 20 library modules and changes dependency identity."
    },
    "windows" => %{
      mode: :restart,
      reason: "Windows requires a manual restart to load the new extension and provider modules."
    }
  }
}
