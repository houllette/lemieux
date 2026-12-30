defmodule Lemieux.TUI.TeamModelChoicesTest do
  use ExUnit.Case, async: true

  import Lemieux.TUI.TestSupport, only: [press: 2, suggestions: 1, tui: 1, type: 2, typed: 1]

  alias Lemieux.Conversation.Command.Team
  alias Lemieux.TUI
  alias Lemieux.TUI.CatalogState
  alias Lemieux.TUI.TeamModelChoices

  @routed "ixway:openai:gpt-6-sol"
  @local "ollama:qwen:27b"

  defp screen(opts \\ []) do
    opts =
      Keyword.merge(
        [
          commands: [Team],
          models: ["test:model"],
          model_metadata: %{@routed => %{route: "openai", standard_access?: true}},
          discovered_models: [{:preferred, @local}]
        ],
        opts
      )

    state = tui(opts)
    grouped = %{"test" => ["test:model"], "ixway" => [@routed], "openai" => ["openai:gpt-6-sol"]}
    catalog = %{state.catalog | models_by_provider: grouped}
    %{state | catalog: CatalogState.merge(catalog, "test", Map.keys(grouped), catalog.models)}
  end

  test "Enter and Tab open nested choices without submitting an assignment or changing models" do
    for {typed, key, expected} <- [{"le", "enter", "lead"}, {"mo", "tab", "model"}] do
      state = screen()
      opened = state |> type("/team " <> typed) |> press(key)
      assert typed(opened) == "/team #{expected} "
      assert suggestions(opened).items != []
      assert opened.history.entries == []
      assert opened.conversation == state.conversation
      assert opened.catalog == state.catalog
    end
  end

  test "both pickers preserve full IDs across providers, nested routes and local tags" do
    for verb <- ["lead", "model"] do
      prefix = "/team #{verb} "
      items = screen() |> type(prefix) |> suggestions() |> Map.fetch!(:items)
      assert @routed in items
      assert @local in items
      assert "test:model" in items
      assert "openai:gpt-6-sol" in items
      refute Enum.any?(items, &String.contains?(&1, "Standard access"))

      for {query, spec} <- [
            {"OPENAI:GPT-6-SOL", "openai:gpt-6-sol"},
            {"ixway", @routed},
            {"27B", @local}
          ] do
        completed = screen() |> type(prefix <> query) |> press("tab")
        assert typed(completed) == prefix <> spec
        assert completed.history.entries == []
      end
    end

    assert screen() |> type("/model ") |> suggestions() |> Map.fetch!(:items) == ["model"]
  end

  test "role defaults and explicit inheritance appear only for member choices" do
    assert [auto, lead | _] =
             screen() |> type("/team model ") |> suggestions() |> Map.fetch!(:items)

    assert auto =~ "auto"
    assert auto =~ "profile"
    assert lead =~ "lead"
    assert screen() |> type("/team model au") |> press("tab") |> typed() == "/team model auto"
    assert screen() |> type("/team model le") |> press("tab") |> typed() == "/team model lead"
    refute suggestions(type(screen(), "/team lead auto"))
  end

  test "host policy and command availability govern both subcommands and each exact choice" do
    policy = fn
      {:set_model, _} -> {:deny, "no lead changes"}
      {:team, :model, @local} -> :allow
      {:team, :model, _} -> {:deny, "local only"}
      _ -> :allow
    end

    state = screen(command_policy: policy)
    refute TeamModelChoices.available?(state, :lead)
    assert TeamModelChoices.available?(state, :model)
    refute suggestions(type(state, "/team le"))
    refute suggestions(type(screen(command_policy: policy), "/team lead "))
    assert suggestions(type(screen(command_policy: policy), "/team model ")).items == [@local]

    unmounted = screen(commands: [])
    refute TeamModelChoices.available?(unmounted, :model)
    refute suggestions(type(unmounted, "/team model "))
  end

  test "a denied exact spec never falls through to another provider with a matching suffix" do
    policy = fn
      {:set_model, "openai:gpt-6-sol"} -> {:deny, "gateway only"}
      _ -> :allow
    end

    for query <- ["openai:gpt-6-sol", "OPENAI:GPT-6-SOL"] do
      state = screen(command_policy: policy)
      refute suggestions(type(state, "/team lead " <> query))
    end
  end

  test "busy sessions and disabled team commands cannot offer a model switch" do
    disabled = fn
      {:team, :status, nil} -> {:deny, "disabled"}
      _ -> :allow
    end

    for command <- ["/team lead ", "/team model "] do
      busy = put_in(screen().conversation.busy?, true)
      refute suggestions(type(busy, command))
      refute suggestions(type(screen(command_policy: disabled), command))
    end
  end

  test "losing a provider-qualified model never substitutes a matching gateway" do
    for verb <- ["lead", "model"] do
      state = type(screen(), "/team #{verb} openai:gpt-6-sol")
      assert suggestions(state).items == ["openai:gpt-6-sol"]
      assert {:noreply, refreshed} = TUI.handle_info({:model_catalog, "openai", [], nil}, state)
      refute suggestions(refreshed)
    end
  end

  test "partial qualified names complete on Enter before changing a model" do
    for verb <- ["lead", "model"] do
      state = screen() |> type("/team #{verb} ollama:qwen") |> press("enter")
      assert typed(state) == "/team #{verb} #{@local}"
      assert state.history.entries == []
    end
  end

  test "the host can lock the lead to its provider and keep same-provider models" do
    policy = fn
      {:set_provider, _} -> {:deny, "stay on the current provider"}
      _ -> :allow
    end

    state = screen(command_policy: policy)
    state = put_in(state.conversation.model, "test:model")
    assert suggestions(type(state, "/team lead ")).items == ["test:model"]
  end

  test "preferences promote available models without adding stale routes" do
    preferred = %{"ollama" => @local, "missing" => "missing:stale"}
    state = screen(preferred_models: preferred)
    assert [@local | other] = suggestions(type(state, "/team lead ")).items
    refute "missing:stale" in other
  end

  test "disabling the team tool hides its pickers without hiding inspection or /model" do
    opts = [tool_statuses: [%{name: "team", enabled?: false}]]
    state = screen(opts)
    refute TeamModelChoices.available?(state, :model)
    refute suggestions(type(state, "/team lead "))
    refute suggestions(type(screen(opts), "/team mo"))
    refute suggestions(type(screen(opts), "/team model "))
    assert suggestions(type(screen(opts), "/team me")).items == ["members"]
    assert suggestions(type(screen(opts), "/model ")).items == ["model"]
  end

  test "late discovery and account replacement refresh the choices while the menu is open" do
    state = type(screen(), "/team model ")
    assert {:noreply, state} = TUI.handle_info({:models_discovered, [@local, "fresh:one"]}, state)
    assert Enum.count(suggestions(state).items, &(&1 == @local)) == 1
    assert "fresh:one" in suggestions(state).items

    assert {:noreply, state} =
             TUI.handle_info({:model_catalog, "openai", ["openai:other"], nil}, state)

    assert "openai:other" in suggestions(state).items
    refute "openai:gpt-6-sol" in suggestions(state).items
    assert @routed in suggestions(state).items
  end
end
