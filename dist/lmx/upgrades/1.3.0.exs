# All four 1.2.2 archives were checked against their signed checksums. The
# interactive host now retains a resume reporter in terminal state, installs
# a SIGCONT handler on Unix and distinguishes a deliberate quit from terminal
# loss. An existing VM cannot reconstruct the launcher's terminal token.
# JSV, LLMDB, YamlElixir and bundled SDK dependencies also change identity.
%{
  schema_version: 1,
  version: "1.3.0",
  from: "1.2.2",
  reviewed: true,
  targets: %{
    "linux" => %{
      mode: :restart,
      reason:
        "Restart the Unix launcher to initialize the OSC 7577 reporter and updated dependencies."
    },
    "macos" => %{
      mode: :restart,
      reason:
        "The Intel launcher and TUI must initialize the terminal reporter and SIGCONT handler together."
    },
    "macos_silicon" => %{
      mode: :restart,
      reason: "The Apple Silicon runtime changes dependencies and retains new terminal callbacks."
    },
    "windows" => %{
      mode: :restart,
      reason:
        "Windows uses manual restart and resume to load the new TUI state and runtime dependencies."
    }
  }
}
