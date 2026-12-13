# All four signed 1.3.0 manifests include ReqLLM 1.31 and system_one_sdk.
# This release uses ReqLLM 1.32 instead of the SDK and adds modules for
# agent definitions, channels, memory and inference. Existing sessions
# lack State.external_charges and Wave.tool_scopes. Their running tools and
# hooks cannot acquire that accounting state through a module reload.
%{
  schema_version: 1,
  version: "1.4.0",
  from: "1.3.0",
  reviewed: true,
  targets: %{
    "linux" => %{
      mode: :restart,
      reason:
        "Restart to load the new agent modules and replace the System One SDK with ReqLLM 1.32."
    },
    "macos" => %{
      mode: :restart,
      reason: "The Intel runtime changes dependencies and needs fresh session accounting state."
    },
    "macos_silicon" => %{
      mode: :restart,
      reason: "The Apple Silicon build changes runtime identity and adds per-wave tool scopes."
    },
    "windows" => %{
      mode: :restart,
      reason:
        "Windows requires manual restart and resume to load the new runtime and agent modules."
    }
  }
}
