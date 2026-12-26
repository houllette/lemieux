defmodule Lemieux.A2A.Server.Config do
  @moduledoc false

  alias Lemieux.A2A.{Card, Message, Skill}

  @limit_keys ~w(max_concurrency max_tasks retention_ms task_timeout_ms max_input_bytes
                 max_output_bytes max_total_requests)a

  @doc "Validates numeric server limit options."
  @spec validate_options(opts :: keyword()) :: :ok | {:error, :invalid_a2a_limits}
  def validate_options(opts) do
    valid_limits? =
      Enum.all?(@limit_keys, fn key ->
        not Keyword.has_key?(opts, key) or (is_integer(opts[key]) and opts[key] > 0)
      end)

    valid_requests? =
      not Keyword.has_key?(opts, :max_requests) or
        (is_integer(opts[:max_requests]) and opts[:max_requests] > 0)

    if valid_limits? and valid_requests?, do: :ok, else: {:error, :invalid_a2a_limits}
  end

  @doc "Validates capability, interface and callback options."
  @spec validate_capabilities(opts :: keyword()) :: :ok | {:error, {:invalid_a2a_option, atom()}}
  def validate_capabilities(opts) do
    checks = [
      tenant: &(is_binary(&1) and &1 != ""),
      interfaces: &valid_interfaces?(&1, opts[:tenant]),
      extensions: &Card.extensions?/1,
      streaming: &is_boolean/1,
      extended_card: &is_function(&1, 2),
      push_target: &is_function(&1, 2),
      authorization_message: &is_function(&1, 2),
      prepare_message: &is_function(&1, 2),
      input_modes: &(&1 != [] and Message.strings?(&1)),
      output_modes: &(&1 != [] and Message.strings?(&1))
    ]

    case Enum.find(checks, fn {key, check} ->
           Keyword.has_key?(opts, key) and not check.(opts[key])
         end) do
      nil -> :ok
      {key, _} -> {:error, {:invalid_a2a_option, key}}
    end
  end

  # Every task session starts from these same options, and
  # `Lemieux.start_session/1` raises in its caller when one is missing or
  # malformed. Here that caller is this server's `handle_call`, so a server
  # mounted without a model crashed on every remote ask, and a peer asking
  # often enough exhausted the host supervisor's restart intensity. Checked
  # once at mount instead, the way `Lemieux.Supervisor.start_link/1` checks
  # its own options, where a host expects a configuration mistake to stop the
  # child. Values are never put in the reason: providers and stores carry
  # credentials in their state.
  @doc "Validates required session options before mounting the server."
  @spec validate_session_options(session_opts :: keyword()) ::
          :ok | {:error, {:invalid_session_options, atom()}}
  def validate_session_options(session_opts) do
    case Enum.reject([:provider, :store, :model], &session_option?(&1, session_opts[&1])) do
      [] -> :ok
      [key | _rest] -> {:error, {:invalid_session_options, key}}
    end
  end

  @doc "Builds the public agent card described by server and session options."
  @spec describe(opts :: keyword(), session_opts :: keyword()) :: Card.t()
  def describe(opts, session_opts) do
    Card.for_session(
      %{
        id: to_string(node()),
        model: opts[:model],
        cwd: Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
      },
      name: opts[:name],
      description: opts[:description],
      skills:
        Keyword.get_lazy(opts, :skills, fn ->
          Skill.from_tools(%{
            cwd: Keyword.get_lazy(opts, :cwd, &File.cwd!/0),
            tools: session_opts[:tools]
          })
        end),
      interfaces: interfaces(opts),
      capabilities: %{
        streaming: Keyword.get(opts, :streaming, true),
        push_notifications: not is_nil(opts[:push_target]),
        extended_agent_card: not is_nil(opts[:extended_card]),
        extensions: Keyword.get(opts, :extensions, [])
      },
      input_modes: Keyword.get(opts, :input_modes, ["text/plain", "application/json"]),
      output_modes: Keyword.get(opts, :output_modes, ["text/plain"]),
      details: Keyword.get(opts, :card_details, %{}),
      version: Keyword.get(opts, :card_version, "1.0"),
      security_schemes: Keyword.get(opts, :security_schemes, %{}),
      security_requirements: Keyword.get(opts, :security_requirements, [])
    )
  end

  # A server accepts one tenant. Do not advertise another one or let
  # supplemental interface fields override the selected binding or URL.
  defp valid_interfaces?(entries, tenant) do
    is_list(entries) and entries != [] and Enum.all?(entries, &valid_interface?(&1, tenant))
  end

  defp valid_interface?({binding, address}, tenant),
    do: valid_interface?({binding, address, %{}}, tenant)

  defp valid_interface?({binding, address, fields}, tenant) when is_map(fields) do
    address?(binding, address) and
      Map.drop(fields, ["tenant", "protocolVersion"]) == %{} and
      Message.optional?(fields, "tenant", &(is_binary(&1) and &1 == tenant)) and
      Message.optional?(fields, "protocolVersion", &Card.compatible?/1)
  end

  defp valid_interface?(_, _), do: false

  defp address?(:distribution, node) when is_atom(node), do: node not in [nil, false, true]

  defp address?(binding, address),
    do:
      (is_atom(binding) or is_binary(binding)) and binding not in [nil, false, true, ""] and
        is_binary(address) and address != ""

  defp session_option?(:model, model), do: not is_nil(model)

  defp session_option?(_pair, {module, _state}) when is_atom(module) and not is_nil(module),
    do: true

  defp session_option?(_pair, _value), do: false

  defp interfaces(opts) do
    entries = Keyword.get(opts, :interfaces, [{:distribution, node()}])

    case opts[:tenant] do
      nil ->
        entries

      tenant ->
        Enum.map(entries, fn
          {binding, url} -> {binding, url, %{"tenant" => tenant}}
          {binding, url, fields} -> {binding, url, Map.put(fields, "tenant", tenant)}
        end)
    end
  end
end
