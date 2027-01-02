defmodule Lemieux.TUI.MCPForm do
  @moduledoc """
  The MCP add questionnaire, built from the same questions and staged answers
  as `Lemieux.TUI.QuestionFlow`. Transport selects the remaining tabs; changing
  it drops fields that belong to the other transport before review.
  """

  alias Lemieux.TUI.QuestionFlow
  alias Lemieux.TUI.Wizard

  @doc "Starts the name and transport tabs."
  @spec new(destinations :: map()) :: map()
  def new(destinations \\ %{"session" => :session}) do
    %{questions: initial_questions()}
    |> QuestionFlow.new("")
    |> Map.merge(%{kind: :mcp, transport: nil, notice: nil, destinations: destinations})
  end

  @doc "Adds transport-specific tabs after a single transport choice."
  @spec expand_transport(flow :: map()) :: map()
  def expand_transport(flow) do
    [transport] = get_in(flow.answers, ["transport", "selected"])

    questions =
      %{
        questions:
          initial_questions() ++
            transport_questions(transport) ++ [scope_question(flow.destinations)]
      }
      |> QuestionFlow.new("")
      |> Map.fetch!(:questions)

    keep =
      if flow.transport == transport,
        do: Enum.map(questions, & &1.id),
        else: ["name", "transport"]

    %{flow | transport: transport}
    |> Wizard.replace_steps(questions, keep)
    |> Wizard.enter(2)
  end

  @doc "Validate a field using the same rules as the standalone MCP command."
  @spec validate(flow :: map(), text :: String.t()) :: Wizard.validation()
  def validate(flow, text) do
    with {:ok, value} <- text_answer(Wizard.current(flow).id, text), do: {:ok, %{"text" => value}}
  end

  @doc "Show which settings will be saved without copying their values into review rows."
  @spec summary(flow :: map(), question :: map()) :: String.t()
  def summary(flow, %{id: id} = question) when id in ["headers", "env"] do
    case flow.answers[id] do
      %{"text" => text} ->
        case Map.keys(JSON.decode!(text)) do
          [] -> "None"
          names -> Enum.join(Enum.sort(names), ", ") <> " (values hidden)"
        end

      _ ->
        QuestionFlow.summary(flow, question)
    end
  end

  def summary(flow, %{id: "scope"}) do
    case scope(flow) do
      "session" -> "This session · no file written"
      "personal" -> "My settings · " <> flow.destinations["personal"]
      "project" -> "This repository · " <> flow.destinations["project"]
      nil -> "Choose a destination"
    end
  end

  def summary(flow, question), do: QuestionFlow.summary(flow, question)

  @doc "Checks and normalizes a text tab before QuestionFlow stages it."
  @spec text_answer(question_id :: String.t(), value :: String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def text_answer("name", value) do
    value = String.trim(value)

    if Regex.match?(~r/^[A-Za-z0-9_.-]+$/, value),
      do: {:ok, value},
      else: {:error, "Enter a name using letters, numbers, dot, dash or underscore."}
  end

  def text_answer("url", value) do
    value = String.trim(value)
    uri = URI.parse(value)

    if uri.scheme in ["http", "https"] and is_binary(uri.host),
      do: {:ok, value},
      else: {:error, "Enter an absolute http:// or https:// URL."}
  end

  def text_answer("command", value) do
    value = String.trim(value)
    if value == "", do: {:error, "Enter an executable command."}, else: {:ok, value}
  end

  def text_answer("args", value),
    do: json_answer(value, [], &valid_args?/1, "JSON array of strings")

  def text_answer(id, value) when id in ["headers", "env"],
    do:
      json_answer(
        value,
        %{},
        &valid_object?(&1, id),
        "JSON object with valid names and string values"
      )

  @doc "Builds the JSON-shaped server configuration from reviewed answers."
  @spec server(flow :: map()) :: map()
  def server(flow) do
    answers = flow.answers
    name = answers["name"]["text"]
    [transport] = answers["transport"]["selected"]
    common = %{"name" => name, "transport" => transport}

    case transport do
      "http" ->
        Map.merge(common, %{
          "url" => answers["url"]["text"],
          "headers" => JSON.decode!(answers["headers"]["text"])
        })

      "stdio" ->
        Map.merge(common, %{
          "command" => answers["command"]["text"],
          "args" => JSON.decode!(answers["args"]["text"]),
          "env" => JSON.decode!(answers["env"]["text"])
        })
    end
  end

  @doc "Only a staged, explicit scope can select a destination."
  @spec scope(flow :: map()) :: String.t() | nil
  def scope(flow) do
    case get_in(flow.answers, ["scope", "selected"]) do
      [id] when is_map_key(flow.destinations, id) -> id
      _ -> nil
    end
  end

  @doc """
  Replaces secret-looking values in a server's headers and environment
  with `${NAME}` references, returning the rewritten server and the values
  withheld.

  A value is withheld when its key names a credential (`KEY`, `TOKEN`,
  `SECRET`, `PASSWORD`, `AUTHORIZATION`) or it reads like one (a bearer
  token, a long unbroken run of letters and digits). The configuration keeps
  only the reference; the caller puts the values in this process's
  environment so the server connects now, and tells the person which
  variables to export for next time.
  """
  @spec withheld(server :: map()) :: {map(), [{String.t(), String.t()}]}
  def withheld(%{"name" => name} = server) do
    {headers, from_headers} = withhold_headers(Map.get(server, "headers", %{}), name)
    {env, from_env} = withhold_env(Map.get(server, "env", %{}))

    server =
      server
      |> maybe_put("headers", headers, Map.has_key?(server, "headers"))
      |> maybe_put("env", env, Map.has_key?(server, "env"))

    {server, from_headers ++ from_env}
  end

  defp maybe_put(server, key, value, true), do: Map.put(server, key, value)
  defp maybe_put(server, _key, _value, false), do: server

  defp withhold_headers(headers, server_name) do
    Enum.map_reduce(headers, [], fn {key, value}, withheld ->
      if secret?(key, value) and not reference?(value) do
        variable = variable_name(server_name, key)
        {scheme, token} = split_scheme(value)
        {{key, scheme <> "${#{variable}}"}, [{variable, token} | withheld]}
      else
        {{key, value}, withheld}
      end
    end)
    |> then(fn {pairs, withheld} -> {Map.new(pairs), Enum.reverse(withheld)} end)
  end

  defp withhold_env(env) do
    Enum.map_reduce(env, [], fn {key, value}, withheld ->
      if secret?(key, value) and not reference?(value),
        do: {{key, "${#{key}}"}, [{key, value} | withheld]},
        else: {{key, value}, withheld}
    end)
    |> then(fn {pairs, withheld} -> {Map.new(pairs), Enum.reverse(withheld)} end)
  end

  defp secret?(key, value) do
    Regex.match?(~r/key|token|secret|password|authorization|auth/i, key) or
      Regex.match?(~r/^(bearer|token)\s+\S{12,}$/i, value) or
      Regex.match?(~r/^[A-Za-z0-9_\-]{32,}$/, value)
  end

  defp reference?(value), do: String.contains?(value, "${")

  defp split_scheme(value) do
    case Regex.run(~r/^((?:bearer|token)\s+)(\S+)$/i, value, capture: :all_but_first) do
      [scheme, token] -> {scheme, token}
      nil -> {"", value}
    end
  end

  defp variable_name(server, header) do
    [server, header]
    |> Enum.map_join("_", &String.replace(&1, ~r/[^A-Za-z0-9]+/, "_"))
    |> String.upcase()
    |> then(&"MCP_#{&1}")
  end

  defp scope_question(destinations) do
    # A project file can be committed. It must never be the default merely
    # because an embedded host or --config none has no personal settings.
    {order, note} =
      if destinations["personal"] do
        {~w(personal project session), "Connect once without saving"}
      else
        {~w(session project), "Personal settings unavailable · no file written"}
      end

    %{
      question_id: "scope",
      question: "Where should this server be saved?",
      type: "single_choice",
      allow_other?: false,
      options: for(id <- order, path = destinations[id], do: option(id, path, note))
    }
  end

  defp option("session", :session, note),
    do: %{id: "session", label: "This session", description: note}

  defp option("personal", path, _),
    do: %{id: "personal", label: "My settings", description: "All repositories · #{path}"}

  defp option("project", path, _),
    do: %{id: "project", label: "This repository", description: "May be shared · #{path}"}

  defp json_answer(value, default, valid?, description) do
    value = if String.trim(value) == "", do: JSON.encode!(default), else: String.trim(value)

    case JSON.decode(value) do
      {:ok, decoded} ->
        if valid?.(decoded), do: {:ok, value}, else: {:error, "Enter a #{description}."}

      {:error, _reason} ->
        {:error, "Enter a #{description}."}
    end
  end

  defp valid_args?(args) when is_list(args), do: Enum.all?(args, &is_binary/1)
  defp valid_args?(_value), do: false

  defp valid_object?(object, kind) when is_map(object),
    do: Enum.all?(object, fn {key, value} -> valid_pair?(key, value, kind) end)

  defp valid_object?(_value, _kind), do: false

  defp valid_pair?(key, value, "env") when is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, key) and not String.contains?(value, <<0>>)

  defp valid_pair?(key, value, "headers") when is_binary(value),
    do:
      Regex.match?(~r/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/, key) and
        not Regex.match?(~r/[\x00-\x1F\x7F]/, value)

  defp valid_pair?(_key, _value, _kind), do: false

  defp initial_questions do
    [
      %{question_id: "name", question: "Server name", type: "text"},
      %{
        question_id: "transport",
        question: "How does Lemieux connect to this server?",
        type: "single_choice",
        allow_other?: false,
        options: [
          %{id: "http", label: "HTTP", description: "Connect to a server URL"},
          %{id: "stdio", label: "stdio", description: "Run a local command"}
        ]
      }
    ]
  end

  defp transport_questions("http") do
    [
      %{question_id: "url", question: "Server URL", type: "text"},
      %{question_id: "headers", question: "HTTP headers as JSON (optional)", type: "text"}
    ]
  end

  defp transport_questions("stdio") do
    [
      %{question_id: "command", question: "Executable command", type: "text"},
      %{question_id: "args", question: "Arguments as JSON array (optional)", type: "text"},
      %{question_id: "env", question: "Environment as JSON object (optional)", type: "text"}
    ]
  end
end
