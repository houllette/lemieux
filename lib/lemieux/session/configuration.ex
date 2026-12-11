defmodule Lemieux.Session.Configuration do
  @moduledoc false

  # The writer, the public queries hosts use on resume and the documented
  # defaults must agree. Keep this module dependency-free so interpolating
  # defaults in docs never gives a session a compile-time edge into the loop.
  # A command that passed its default tools when resuming a restricted
  # session silently gave the session all of them back.
  @restored ~w(model system tools disabled_tools mcp_servers params reasoning_effort)a

  # Location and authority belong to the current host. Session identity
  # isn't configuration either: recording the root id made a fork record
  # a configuration change even when it inherited the whole configuration.
  @recorded_only ~w(cwd tool_profile harness_assembly)a
  @configuration @restored ++ @recorded_only

  @spec restored_keys() :: [atom()]
  def restored_keys, do: @restored

  @spec configuration_keys() :: [atom()]
  def configuration_keys, do: @configuration

  @spec defaults() :: map()
  def defaults do
    %{
      # Repeat detection catches loops. Fifty requests was too short for
      # real read-heavy tasks even when the agent never repeated a call.
      max_turns: 400,

      # Leave room for the summary request itself. Beyond a couple hundred
      # thousand tokens even a million-token model grows slow and expensive.
      compact_at: 0.8,
      window_cap: 200_000,

      # Keep recent attachments and shed older tool output in batches, so
      # the provider's cached prefix needn't change with every new result.
      keep_attachments: 3,
      keep_media: 4,
      stub_tool_results: [keep: 40, batch: 20, min_bytes: 4_096],

      # The first prompt waits a bounded time for servers still connecting.
      mcp_grace_ms: 15_000,
      approval_timeout: :timer.minutes(5)
    }
  end
end
