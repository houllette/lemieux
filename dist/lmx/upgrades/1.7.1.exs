# Existing ACP session maps lack :watch and running watch managers lack
# :last_session. Rebuild both from the saved transcript and watch journal.
# Restart also clears cached terminal spans that lack the full link target.
%{
  schema_version: 1,
  version: "1.7.1",
  from: "1.7.0",
  reviewed: true,
  targets: %{
    "linux" => %{
      mode: :restart,
      reason: "Recreate ACP session state and the watch manager's last attachment on resume."
    },
    "macos" => %{
      mode: :restart,
      reason: "Rebuild watch ownership state and render cached links with their full targets."
    },
    "macos_silicon" => %{
      mode: :restart,
      reason: "Recreate ACP session maps and watch managers before handing off editor threads."
    },
    "windows" => %{
      mode: :restart,
      reason: "Install manually and restart to initialize watch ownership and redraw links."
    }
  }
}
