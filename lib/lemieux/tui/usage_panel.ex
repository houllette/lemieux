if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.UsagePanel do
    @moduledoc """
    On-demand provider account reports. The conversation owns freshness,
    stale fallback and request identity. Closing a pending view leaves its
    request free to populate the cache without stealing focus on completion.
    """

    alias Lemieux.{AccountUsage, Conversation, TUI}
    alias Lemieux.Conversation.Dispatch
    alias Lemieux.TUI.{CommandResult, Inspector, Modal, Screen}

    @title "Provider account usage"

    @doc false
    @spec fetch(state :: TUI.t(), host :: Dispatch.t(), effect :: tuple()) :: TUI.t()
    def fetch(state, host, {:account_usage, id, _} = effect) do
      state = Inspector.waiting(state, @title, "Fetching provider account usage…", id)
      host = %{host | say: fn state, _ -> state end, fold: &answer/2}
      Dispatch.perform(state, host, effect)
    end

    @doc false
    @spec answer(state :: TUI.t(), message :: tuple()) :: TUI.t()
    def answer(
          %{conversation: %{usage_request_id: id}} = state,
          {:account_usage_result, id, result} = message
        )
        when is_binary(id) do
      {conversation, _} = Conversation.event(state.conversation, message)
      state = %{state | conversation: conversation}

      if Inspector.waiting?(state, id), do: display(state, result), else: state
    end

    def answer(state, _message), do: state

    defp display(state, {:ok, report, text}), do: open(state, report, text, false)

    defp display(state, {:error, reason}),
      do: CommandResult.put(Modal.close(state), "Usage", reason, tone: :warning)

    @doc false
    @spec cached(state :: TUI.t(), report :: map()) :: TUI.t()
    def cached(state, report),
      do: open(state, report, AccountUsage.format(report, cached: true), true)

    defp open(state, report, text, cached?) do
      stamp = AccountUsage.timestamp(report.fetched_at)

      source =
        if cached? do
          age = max(System.system_time(:second) - report.fetched_at, 0)
          "cached · #{age}s old"
        else
          "fetched #{stamp}"
        end

      rows = accounts(report.accounts, source)

      # The provider projection is the only copyable data. In particular,
      # never dump the internal account map, which also has a scope key.
      raw = %{label: "Text", summary: stamp, detail: [{:raw, text}], copy: text}

      Inspector.open(state, @title, [{"Accounts", rows}, {"Text", [raw]}])
    end

    defp accounts([], source) do
      [
        %{
          label: "Accounts",
          summary: "None",
          detail: [
            {:focus, @title <> " · " <> source},
            {:text, "No provider accounts are configured for reporting."},
            {:hint, "/context shows this session’s token use and cost."}
          ]
        }
      ]
    end

    defp accounts(accounts, source), do: Enum.map(accounts, &account(&1, source))

    defp account(%{status: :ok} = account, source) do
      stale? = Map.get(account, :stale?, false)
      summary = if stale?, do: "STALE", else: Screen.printable(account.scope)
      provider = Screen.printable(account.provider)
      date = AccountUsage.timestamp(account.fetched_at)

      detail =
        [
          {:focus, "#{provider} · #{Screen.printable(account.scope)}"},
          if(stale?, do: {:warning, "STALE · last successful report #{date}"}),
          if(account[:message], do: {:warning, Screen.printable(account.message)}),
          {:activity, source}
        ] ++ Enum.flat_map(account.windows, &window/1) ++ hints()

      %{
        label: provider,
        summary: summary,
        role: if(stale?, do: :warning, else: :text),
        detail: Enum.reject(detail, &is_nil/1)
      }
    end

    defp account(account, source) do
      provider = Screen.printable(account.provider)
      message = Screen.printable(account.message)

      %{
        label: provider,
        summary: "Unavailable",
        role: :warning,
        search: message,
        detail:
          [
            {:focus, provider},
            {:warning, message},
            {:activity, source}
          ] ++ hints()
      }
    end

    defp hints,
      do: [
        {:hint, "Account totals differ from /context session costs."},
        {:hint, "Fetch again with /usage refresh"}
      ]

    defp window(w) do
      used = AccountUsage.amount(w.used, w.unit)
      remaining = AccountUsage.amount(w.remaining, w.unit)

      [
        {:prompt, Screen.printable(w.label)},
        {:text, Screen.printable("#{used} used · #{remaining} remaining")},
        gauge(w),
        if(w.start_at || w.end_at,
          do:
            {:hint,
             "#{AccountUsage.timestamp(w.start_at)} to #{AccountUsage.timestamp(w.end_at)}"}
        ),
        {:activity, "Reset · " <> AccountUsage.timestamp(w.reset_at)}
      ]
    end

    # A spend total has no implied quota. Only draw a percentage the
    # provider measured rather than deriving a cap from unrelated windows.
    defp gauge(%{unit: "percent", used: n}) when is_number(n) and n >= 0 and n <= 100,
      do: {:gauge, n / 100}

    defp gauge(_), do: nil
  end
end
