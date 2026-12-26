defmodule Lemieux.A2A.Card do
  @moduledoc """
  A2A 1.0 Agent Cards. Public cards omit filesystem paths, model routes and
  credentials. HTTP interfaces use supportedInterfaces and protocolVersion;
  distribution uses a custom binding URI and requires a trusted BEAM domain.
  """

  alias Lemieux.A2A.GRPC
  alias Lemieux.A2A.Message
  alias Lemieux.A2A.ProtoJSON
  alias Lemieux.A2A.Skill
  alias Lemieux.A2A.Transport.Exchange

  @bindings %{
    "urn:lemieux:a2a:distribution" => :distribution,
    "JSONRPC" => :jsonrpc,
    "HTTP+JSON" => :http_json,
    "GRPC" => :grpc
  }
  @details ~w(provider iconUrl documentationUrl signatures)
  @capabilities %{
    "streaming" => :streaming,
    "pushNotifications" => :push_notifications,
    "extendedAgentCard" => :extended_agent_card,
    "extensions" => :extensions
  }

  @typedoc """
  How to reach an agent: the binding, and the address under it.

  `{:distribution, :"myapp@host"}` is a node. An HTTP binding would be
  `{:jsonrpc, "https://..."}`.
  """
  @type interface :: {atom(), term()} | {atom(), term(), map()}

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          description: String.t() | nil,
          version: String.t(),
          skills: [Skill.t()],
          interfaces: [interface()],
          capabilities: %{optional(atom()) => boolean() | [map()]},
          details: map(),
          metadata: map(),
          security_schemes: map(),
          security_requirements: [map()],
          input_modes: [String.t()],
          output_modes: [String.t()]
        }

  defstruct [
    :id,
    :name,
    :description,
    version: "1.0",
    skills: [],
    details: %{},
    interfaces: [],
    capabilities: %{streaming: true, push_notifications: false},
    metadata: %{},
    security_schemes: %{},
    security_requirements: [],
    input_modes: ["text/plain", "application/json"],
    output_modes: ["text/plain"]
  ]

  @doc """
  The card for a running session, describing what it will answer.

  Built from the session rather than configured, so that a card cannot
  advertise a skill the session would refuse — the list is derived from the
  same tools the answer will actually be given.
  """
  @spec for_session(snapshot :: map(), opts :: keyword()) :: t()
  def for_session(snapshot, opts \\ []) do
    %__MODULE__{
      id: snapshot.id,
      name: Keyword.get(opts, :name) || "lmx #{snapshot.id}",
      description: Keyword.get(opts, :description) || "Read-only repository questions",
      skills: Keyword.get_lazy(opts, :skills, fn -> Skill.from_tools(snapshot) end),
      interfaces: Keyword.get(opts, :interfaces, [{:distribution, node()}]),
      metadata: %{},
      details: Keyword.get(opts, :details, %{}),
      capabilities:
        Keyword.get(opts, :capabilities, %{streaming: true, push_notifications: false}),
      version: Keyword.get(opts, :version, "1.0"),
      input_modes: Keyword.get(opts, :input_modes, ["text/plain", "application/json"]),
      output_modes: Keyword.get(opts, :output_modes, ["text/plain"]),
      security_schemes: Keyword.get(opts, :security_schemes, %{}),
      security_requirements: Keyword.get(opts, :security_requirements, [])
    }
  end

  @doc """
  The card as JSON, in the protocol's shape.

  `interfaces` becomes a list of objects rather than the tuples used inside,
  because a tuple is an Erlang idea and the wire has never heard of one.
  """
  @spec to_json(card :: t()) :: map()
  def to_json(%__MODULE__{} = card) do
    %{
      "name" => card.name,
      "description" => card.description || "Read-only repository questions",
      "defaultInputModes" => card.input_modes,
      "defaultOutputModes" => card.output_modes,
      "version" => card.version,
      "capabilities" => Map.new(card.capabilities, fn {key, value} -> {camel(key), value} end),
      "skills" => Enum.map(skills(card.skills), &Skill.to_json/1),
      "supportedInterfaces" => Enum.map(card.interfaces, &encode_interface/1),
      "securitySchemes" => card.security_schemes,
      "securityRequirements" => card.security_requirements
    }
    |> Map.merge(Map.take(card.details, @details))
  end

  # A wire card requires at least one skill. A manually built card without
  # declared tools promises only the same text response as a no-tools server.
  defp skills([]), do: [Skill.text()]
  defp skills(skills), do: skills

  defp encode_interface({binding, address}), do: encode_interface({binding, address, %{}})

  defp encode_interface({binding, address, fields}) do
    Map.merge(
      %{
        "protocolBinding" => binding_name(binding),
        "protocolVersion" => "1.0",
        "url" => to_string(address)
      },
      fields
    )
  end

  @doc """
  A card a peer published.
  """
  @spec from_json(json :: map()) :: {:ok, t()} | {:error, String.t()}
  def from_json(%{"name" => name} = json) when is_binary(name) do
    with {:ok, json} <- ProtoJSON.output(:card, json),
         {:ok, _} <- ProtoJSON.card(json, :validate),
         true <- valid_fields?(json),
         {:ok, interfaces} <- interfaces(Map.get(json, "supportedInterfaces", [])),
         {:ok, capabilities} <- capabilities(Map.get(json, "capabilities", %{})) do
      {:ok,
       %__MODULE__{
         id: json["id"],
         name: name,
         details: Map.take(json, @details),
         description: json["description"],
         version: Map.get(json, "version", "1.0"),
         skills: json |> Map.get("skills", []) |> Enum.map(&Skill.from_json/1),
         interfaces: interfaces,
         capabilities: capabilities,
         metadata: Map.get(json, "metadata", %{}),
         security_schemes: Map.get(json, "securitySchemes", %{}),
         security_requirements: Map.get(json, "securityRequirements", []),
         input_modes: json["defaultInputModes"],
         output_modes: json["defaultOutputModes"]
       }}
    else
      false -> {:error, "invalid agent card fields"}
      {:error, reason} -> {:error, reason}
    end
  end

  def from_json(_json), do: {:error, "the peer sent something that is not an agent card"}

  defp interfaces(interfaces) when is_list(interfaces) do
    interfaces
    |> Enum.reduce_while({:ok, []}, fn interface, {:ok, parsed} ->
      case interface(interface) do
        {:ok, value} -> {:cont, {:ok, [value | parsed]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp interfaces(_interfaces),
    do: {:error, "the peer sent an agent card with invalid interfaces"}

  defp interface(
         %{
           "protocolBinding" => transport,
           "protocolVersion" => version,
           "url" => address
         } = interface
       )
       when is_binary(transport) and transport != "" and is_binary(version) and is_binary(address) and
              address != "" do
    fields = Map.take(interface, ["tenant", "protocolVersion", "protocolBinding"])

    with true <- Message.optional?(interface, "tenant", &nonempty?/1),
         true <- compatible?(version),
         {:ok, binding} <- Map.fetch(@bindings, transport) do
      case fields do
        %{"protocolVersion" => "1.0"} when map_size(fields) == 2 -> {:ok, {binding, address}}
        _ -> {:ok, {binding, address, Map.delete(fields, "protocolBinding")}}
      end
    else
      _ ->
        if Message.optional?(interface, "tenant", &nonempty?/1),
          do: {:ok, {:unsupported, address, fields}},
          else: {:error, "invalid agent-card tenant"}
    end
  end

  defp interface(_interface),
    do: {:error, "the peer sent an agent-card interface without a transport and URL"}

  defp capabilities(capabilities) when is_map(capabilities) do
    if Message.fields?(capabilities, [
         {"streaming", &is_boolean/1},
         {"pushNotifications", &is_boolean/1},
         {"extendedAgentCard", &is_boolean/1},
         {"extensions", &extensions?/1}
       ]) do
      {:ok,
       for(
         {key, name} <- @capabilities,
         Map.has_key?(capabilities, key),
         into: %{},
         do: {name, capabilities[key]}
       )}
    else
      {:error, "the peer sent invalid agent-card capabilities"}
    end
  end

  defp capabilities(_capabilities),
    do: {:error, "the peer sent invalid agent-card capabilities"}

  defp valid_fields?(json) do
    required = [
      {"description", &is_binary/1},
      {"version", &nonempty?/1},
      {"capabilities", &is_map/1},
      {"skills", &skills?/1},
      {"supportedInterfaces", &nonempty_list?/1},
      {"defaultInputModes", &modes?/1},
      {"defaultOutputModes", &modes?/1}
    ]

    Enum.all?(required, fn {key, predicate} ->
      Map.has_key?(json, key) and predicate.(json[key])
    end) and
      Message.fields?(json, [
        {"metadata", &is_map/1},
        {"provider", &provider?/1},
        {"iconUrl", &is_binary/1},
        {"documentationUrl", &is_binary/1},
        {"signatures", &signatures?/1},
        {"securitySchemes", &is_map/1},
        {"securityRequirements", &maps?/1}
      ])
  end

  defp skills?(skills) when is_list(skills) and skills != [], do: Enum.all?(skills, &skill?/1)
  defp skills?(_skills), do: false

  defp skill?(%{"id" => id, "name" => name, "description" => desc, "tags" => tags} = skill),
    do:
      nonempty?(id) and nonempty?(name) and is_binary(desc) and modes?(tags) and
        Message.fields?(skill, [
          {"examples", &Message.strings?/1},
          {"inputModes", &Message.strings?/1},
          {"outputModes", &Message.strings?/1},
          {"securityRequirements", &maps?/1}
        ])

  defp skill?(_skill), do: false
  defp nonempty?(s), do: is_binary(s) and s != ""
  defp modes?(list), do: list != [] and Message.strings?(list)

  defp provider?(%{"organization" => org, "url" => url}), do: nonempty?(org) and nonempty?(url)
  defp provider?(_), do: false

  defp signatures?(values),
    do:
      maps?(values) and
        Enum.all?(values, fn value ->
          nonempty?(value["protected"]) and nonempty?(value["signature"]) and
            Message.optional?(value, "header", &is_map/1)
        end)

  @doc false
  @spec extensions?(declarations :: term()) :: boolean()
  def extensions?(values),
    do:
      maps?(values) and
        Enum.all?(values, fn value ->
          extension_uris?([value["uri"]]) and
            Message.fields?(
              value,
              [{"required", &is_boolean/1}, {"description", &is_binary/1}, {"params", &is_map/1}]
            )
        end)

  defp maps?(values) when is_list(values), do: Enum.all?(values, &is_map/1)
  defp maps?(_values), do: false
  defp nonempty_list?(value), do: is_list(value) and value != []

  defp binding_name(:http_json), do: "HTTP+JSON"
  defp binding_name(:grpc), do: "GRPC"
  defp binding_name(:jsonrpc), do: "JSONRPC"
  defp binding_name(:distribution), do: "urn:lemieux:a2a:distribution"
  defp binding_name(binding), do: to_string(binding)

  defp camel(:extended_agent_card), do: "extendedAgentCard"
  defp camel(:push_notifications), do: "pushNotifications"
  defp camel(key), do: Atom.to_string(key)

  @doc """
  Whether this agent offers `binding`, and at what address.
  """
  @spec reachable(card :: t(), binding :: atom()) :: {:ok, term()} | :error
  def reachable(%__MODULE__{interfaces: interfaces}, binding) do
    case List.keyfind(interfaces, binding, 0) do
      {^binding, address} -> {:ok, address}
      {^binding, address, _} -> {:ok, address}
      nil -> :error
    end
  end

  @doc """
  Selects the first compatible interface in card order. Pass supported
  `:bindings` (defaults to all installed bindings) and understood `:extensions`
  by URI. Pass the returned options
  to every operation after checking that the endpoint is trusted. No credentials
  are copied or requests made during selection.
  """
  @spec select(card :: t(), opts :: keyword()) ::
          {:ok, String.t(), keyword()} | {:error, String.t()}
  def select(%__MODULE__{} = card, opts \\ []) do
    bindings = compatible_bindings(opts)
    declarations = Map.get(card.capabilities, :extensions, [])
    supported = Keyword.get(opts, :extensions, [])

    interface =
      Enum.find(card.interfaces, fn entry ->
        elem(entry, 0) in bindings and Exchange.valid_url?(elem(entry, 1))
      end)

    cond do
      not compatible?(Keyword.get(opts, :version, "1.0")) or is_nil(interface) ->
        {:error, "no compatible A2A 1.0 interface"}

      not extension_uris?(supported) or not supports?(declarations, supported) ->
        {:error, "a required extension is unavailable"}

      true ->
        options = [
          binding: elem(interface, 0),
          extensions: active_extensions(declarations, supported),
          capabilities: card.capabilities
        ]

        tenant = encode_interface(interface)["tenant"]

        {:ok, elem(interface, 1),
         if(tenant, do: Keyword.put(options, :tenant, tenant), else: options)}
    end
  end

  defp compatible_bindings(opts) do
    available =
      if GRPC.available?(), do: [:jsonrpc, :http_json, :grpc], else: [:jsonrpc, :http_json]

    requested = Keyword.get(opts, :bindings, available)
    Enum.filter(available, &(&1 in requested))
  end

  @doc false
  @spec binding(name :: String.t()) :: atom() | nil
  def binding(name), do: @bindings[name]

  @doc false
  @spec extension_uris?(uris :: term()) :: boolean()
  def extension_uris?(uris) when is_list(uris) do
    Enum.all?(uris, fn uri ->
      is_binary(uri) and uri != "" and not Regex.match?(~r/[\x00-\x20,\x7f]/, uri)
    end)
  end

  def extension_uris?(_), do: false

  @doc false
  @spec active_extensions(declarations :: [map()], requested :: [String.t()]) :: [String.t()]
  def active_extensions(declarations, requested) do
    for %{"uri" => uri} <- declarations, uri in requested, uniq: true, do: uri
  end

  @doc false
  @spec compatible?(version :: term()) :: boolean()
  def compatible?(version),
    do: is_binary(version) and Regex.match?(~r/^1\.0(?:\.\d+)?\z/, version)

  @doc false
  @spec supports?(declarations :: [map()], supported :: [String.t()]) :: boolean()
  def supports?(declarations, supported) do
    Enum.all?(declarations, fn declaration ->
      declaration["required"] != true or declaration["uri"] in supported
    end)
  end
end
