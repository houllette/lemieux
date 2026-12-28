defmodule Lemieux.Conversation.Messages do
  @moduledoc false

  alias Lemieux.CLI.Errors
  alias Lemieux.CLI.Models
  alias Lemieux.Conversation
  alias Lemieux.ModelSpec
  alias Lemieux.Provider.Error, as: ProviderError
  alias Lemieux.Tool.Profile

  @doc "Shows the first line of a path, command or other string argument in a tool call."
  @spec tool_argument(arguments :: term(), limit :: pos_integer()) :: String.t()
  def tool_argument(arguments, limit \\ 90)

  def tool_argument(arguments, limit) when is_map(arguments) do
    arguments
    |> Map.values()
    |> Enum.find("", &is_binary/1)
    |> String.split("\n", parts: 2)
    |> List.first()
    |> String.slice(0, limit)
  end

  def tool_argument(_arguments, _limit), do: ""

  @doc "Explains a session or provider failure in a form suitable for display."
  @spec describe(reason :: term()) :: String.t()
  def describe({:missing_api_key, provider, hint}),
    do: "no API key for #{provider} · set #{key_variable(hint)}"

  def describe({:unknown_model, spec, hint}), do: Errors.unknown_model(spec, hint)

  def describe({:provider_unavailable, provider}),
    do: "#{provider} has no available models for this session"

  def describe({:unknown_tools, names}),
    do:
      "unknown #{plural(length(names), "tool")}: #{Enum.join(names, ", ")} · " <>
        "/tools lists available tools"

  # Each refusal says which setting produced it. "Does not authorize" alone was
  # true and useless: the commonest case is a host sharing one session between
  # people, where `elixir` is off by policy and `ask_user` is off because there is
  # nobody on the other end — two settings, neither of them the allowlist somebody
  # would check first.
  def describe({:tools_disallowed, [{_name, _reason} | _rest] = denials}) do
    Enum.join(
      [
        "this host does not authorize #{plural(length(denials), "tool")}: " <>
          Enum.map_join(denials, ", ", &elem(&1, 0))
        | Enum.map(denials, fn {name, reason} -> "  #{name} — #{denial(reason)}" end)
      ],
      "\n"
    )
  end

  def describe({:tools_disallowed, names}),
    do: "this host does not authorize #{plural(length(names), "tool")}: #{Enum.join(names, ", ")}"

  def describe(:not_found), do: "no such stored session"

  # A transcript from a build that is not this one. Nothing was cut and
  # nothing was lost — the file is exactly as it was — so what this has to
  # convey is which build to go back to, and that the session is still there.
  def describe({:unreadable, session_id, reason}),
    do:
      "session #{session_id} was written by a different version of lemieux " <>
        "and this one cannot read it (#{reason}). The transcript is intact; " <>
        "resume it with the version that wrote it."

  def describe({:ambiguous, ids}),
    do: "that name belongs to #{length(ids)} sessions: #{Enum.join(ids, ", ")}"

  # Two processes appending to one transcript would interleave it, so the
  # second is refused. What a person needs is where the other one is, and
  # what to do if it is not there any more — a lock left by a crash is the
  # case they can fix themselves.
  def describe({:session_locked, %{} = holder}) do
    pid = Map.get(holder, :os_pid)
    since = Map.get(holder, :since)
    path = Map.get(holder, :path)

    where =
      [
        if(pid, do: "pid #{pid}"),
        if(Map.get(holder, :host), do: "on #{holder.host}"),
        if(since, do: "since #{format_since(since)}")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    open = if where == "", do: "open in another lmx", else: "open in another lmx (#{where})"

    case path do
      path when is_binary(path) -> "#{open}; delete #{path} if that process is gone"
      _none -> open
    end
  end

  def describe({:reasoning_effort_unsupported, model, effort, []}),
    do: "#{model} does not offer a selectable reasoning effort (asked for #{effort})"

  def describe({:reasoning_effort_unsupported, model, effort, supported}),
    do: "#{effort} is not supported by #{model}; choose #{Enum.join(supported, ", ")}"

  # A session that refuses to start writes the sentence it wants read into an
  # exception, and `DynamicSupervisor` hands that back wrapped with a stacktrace,
  # where inspecting the tuple renders a careful message as a page of hex. Only the
  # tuple is unwrapped here: the exception goes to `ProviderError.message/1` below,
  # because `Exception.message/1` would prefix provider errors with the transport
  # noise that projection exists to strip.
  def describe({%{__exception__: true} = error, stacktrace}) when is_list(stacktrace),
    do: describe(error)

  def describe(reason) when is_binary(reason), do: reason
  def describe(reason), do: ProviderError.message(reason)

  @doc "Explains why a host tool policy excludes a particular tool."
  @spec denial(reason :: Profile.denial()) :: String.t()
  def denial(:not_allowlisted), do: "this host's allowlist does not name it"

  def denial(:default_off_shared),
    do:
      "off by default where one session is shared between people; " <>
        "the host has to name it in its allowlist to turn it on"

  def denial(:no_human_channel),
    do: "it needs a channel to a person to ask, and this host has none"

  @doc "Chooses the singular label only for a count of one."
  @spec plural(count :: integer(), word :: String.t()) :: String.t()
  def plural(1, word), do: word
  def plural(_count, word), do: word <> "s"

  @doc "Maps a retry category to its display label."
  @spec retry_kind(category :: atom() | nil) :: String.t()
  def retry_kind(:rate_limit), do: "rate limited"
  def retry_kind(:timeout), do: "the provider went quiet"
  def retry_kind(_server_or_other), do: "provider error"

  @doc "Describes a retry using the HTTP response when available."
  @spec retry_description(conversation :: Conversation.t(), retry :: map()) :: String.t()
  def retry_description(conversation, retry) do
    case ProviderError.http_status(retry.reason) do
      status when is_integer(status) -> http_description(conversation, status, retry.reason)
      _no_http_response -> "#{retry_kind(retry[:category])}: #{describe(retry.reason)}"
    end
  end

  defp error_description(conversation, reason) do
    case ProviderError.http_status(reason) do
      status when is_integer(status) -> http_description(conversation, status, reason)
      _no_http_response -> describe(reason)
    end
  end

  @doc "Formats a provider error with the recovery advice for the selected route."
  @spec error_line(conversation :: Conversation.t(), reason :: term()) :: String.t()
  def error_line(%Conversation{} = conversation, reason),
    do: error_line(conversation, reason, error_kind(reason))

  defp error_line(conversation, reason, :quota_exhausted) do
    "#{error_description(conversation, reason)} · #{quota_retry_hint(reason)} " <>
      "or change route with /provider or /model"
  end

  defp error_line(conversation, reason, :retry_deferred) do
    "#{error_description(conversation, reason)} · automatic retry deferred · " <>
      "#{wait_hint(ProviderError.retry_after_ms(reason))} or change route with /provider or /model"
  end

  defp error_line(conversation, reason, kind) do
    case kind do
      :missing_key ->
        missing_key(conversation, reason)

      :auth ->
        "#{provider_name(conversation)} refused the credentials: " <>
          "#{error_description(conversation, reason)} · check the key, or switch with " <>
          "/provider · retrying will not help"

      :billing ->
        "#{provider_name(conversation)} refused for billing or quota: " <>
          "#{error_description(conversation, reason)} · add credit or switch with " <>
          "/provider · retrying will not help"

      :refused ->
        "#{provider_name(conversation)} refused the request: " <>
          "#{error_description(conversation, reason)} · sent again, it is usually refused " <>
          "again · change the request, or switch with /model"

      :rate_limit ->
        "rate limited: #{error_description(conversation, reason)} · " <>
          wait_hint(ProviderError.retry_after_ms(reason))

      :context_limit ->
        "the conversation no longer fits the model's context window: " <>
          "#{error_description(conversation, reason)} · /compact, then /retry"

      :unknown_model ->
        unknown_model(reason)

      :other ->
        "error: #{other_description(conversation, reason)} · /retry to send the request again"
    end
  end

  # A connection that never opened names the provider and the likely fix —
  # Ollama not running said only "connection refused" — as `lmx run` does
  # (`Lemieux.CLI.Errors.connection_failure/2`). No address: a gateway
  # (`--base-url`) would make the provider's own one wrong, and this
  # conversation cannot tell whether there was one.
  defp other_description(conversation, reason) do
    Errors.connection_failure(reason,
      model: conversation.model,
      base_url: :unknown,
      switch: "/model"
    ) || error_description(conversation, reason)
  end

  # On a placeholder nobody chose (`unchosen/1`), what is missing is a key for
  # any provider, so the line names none: the key examples are the first two
  # rows of `lmx`'s provider table, as `lmx run`'s keyless refusal names them
  # (`Lemieux.CLI.Models.missing_key_message/2`). A key is pasted into the
  # first-run panel, which opens again at the next start, or set before it;
  # `/provider` saves none, and switching to a vendor with no key set
  # anywhere switches to the same refusal. Ollama needs no key, and
  # `/provider ollama` switches to a model it serves. Not `/model
  # ollama:NAME`: `/model` names a model within the current provider, so on
  # the placeholder it asks for `anthropic:ollama:NAME`, which a keyless
  # sitting refused with this same missing key.
  defp missing_key(%Conversation{model_chosen?: false}, _reason) do
    examples =
      Models.recommended()
      |> Enum.map(& &1.env)
      |> Enum.filter(&is_binary/1)
      |> Enum.take(2)

    such_as = if examples == [], do: "", else: " such as " <> Enum.join(examples, " or ")

    "no provider key was found · start again and paste one when asked, or set one" <>
      "#{such_as} first; or run a model on this machine with Ollama: /provider ollama"
  end

  defp missing_key(_conversation, reason), do: describe(reason) <> ", or switch with /provider"

  # A model specification nothing can resolve fails the same way on every
  # retry, so the line offers the switch that fixes it and not `/retry`,
  # which it used to. No `lmx help models` either: the screen cannot tell
  # whether that is `lmx` or `mix lmx`, and `/model` lists the models here.
  defp unknown_model({:unknown_model, spec, hint}),
    do: "error: #{Errors.unknown_model(spec, hint, nil)} · /model or /provider picks another"

  defp error_kind({:missing_api_key, _provider, _hint}), do: :missing_key
  defp error_kind({:unknown_model, _spec, _hint}), do: :unknown_model

  defp error_kind(reason) do
    cond do
      ProviderError.quota_exhausted?(reason) -> :quota_exhausted
      ProviderError.retry_deferred?(reason) -> :retry_deferred
      true -> account_problem(reason) || category_kind(ProviderError.category(reason))
    end
  end

  defp category_kind(:refused), do: :refused
  defp category_kind(:rate_limit), do: :rate_limit
  defp category_kind(:context_limit), do: :context_limit
  defp category_kind(_category), do: :other

  # Whether the account is at fault is `Lemieux.Provider.Error.account?/1`'s
  # call: the same one `Lemieux.Session` makes before it declines to retry, so
  # the screen and the retry policy cannot disagree about which failures a
  # retry will not fix. This used to be a second list of codes kept here, and a
  # code added to one list and not the other would have had the screen offer
  # /retry for a failure the session had already refused to retry.
  #
  # Only the sentence is chosen here. A 401 or 403 is the key or what it may
  # do; any other account failure — a 402, or an exhausted quota a provider
  # names in its code while answering 429 — is billing or quota.
  defp account_problem(reason) do
    cond do
      not ProviderError.account?(reason) -> nil
      ProviderError.http_status(reason) in [401, 403] -> :auth
      true -> :billing
    end
  end

  defp provider_name(conversation), do: ModelSpec.provider(conversation.model) || "the provider"

  defp quota_retry_hint(reason) do
    if ProviderError.reset_at(reason),
      do: "/retry after the reset",
      else: wait_hint(ProviderError.retry_after_ms(reason))
  end

  defp wait_hint(ms) when is_integer(ms) and ms > 0, do: "/retry after #{retry_delay(ms)}"
  defp wait_hint(_unknown), do: "wait a moment, then /retry"

  # req_llm's hint names every place a key may come from, in its own
  # vocabulary (`:api_key option, config :req_llm, zai_coding_plan_api_key, or
  # ZAI_API_KEY env var`). The environment variable is the one a person sets.
  defp key_variable(hint) when is_binary(hint) do
    case Regex.scan(~r/\b[A-Z][A-Z0-9_]*_(?:API_KEY|KEY|TOKEN)\b/, hint) do
      [] -> hint
      matches -> matches |> List.last() |> List.first()
    end
  end

  defp key_variable(hint), do: inspect(hint)

  defp format_since(%DateTime{} = since), do: Calendar.strftime(since, "%Y-%m-%d %H:%M UTC")
  defp format_since(since) when is_binary(since), do: since
  defp format_since(since), do: inspect(since)

  # A typed HTTP status proves some service answered. Name the selected route
  # so a gateway's own backend refusal is not mistaken for a local missing key
  # or an unreachable endpoint. Keep the original reason and retry policy intact.
  defp http_description(conversation, status, reason) do
    provider = ModelSpec.provider(conversation.model) || "provider"
    "#{provider} returned HTTP #{status}: #{describe(reason)}"
  end

  @doc "Formats a retry delay in milliseconds or seconds, allowing an unknown delay."
  @spec retry_delay(ms :: term()) :: String.t()
  def retry_delay(ms) when is_integer(ms) and ms < 1_000, do: "#{ms}ms"
  def retry_delay(ms) when is_integer(ms), do: "#{Float.round(ms / 1_000, 1)}s"
  def retry_delay(_ms), do: "a moment"
end
