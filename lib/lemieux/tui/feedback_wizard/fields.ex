if Code.ensure_loaded?(ExRatatui.App) do
  defmodule Lemieux.TUI.FeedbackWizard.Fields do
    @moduledoc false

    alias Lemieux.Feedback.Dialogue
    alias Lemieux.TUI.{Editor, Screen, Wizard}

    @steps [
      {:text, "Note", "What should have gone differently?"},
      {:anchor, "Event", "Which event should this note cite?"},
      {:type, "Kind", "What kind of feedback is this?"},
      {:scope, "Scope", "Where does this apply?"},
      {:durability, "Duration", "How long should this apply?"}
    ]

    @labels %{
      unknown: "Unclassified",
      bug: "Bug",
      missed_requirement: "Missed request",
      product_requirement: "Missing capability",
      style_preference: "Style preference",
      taste: "Judgment call",
      task: "Task",
      project: "Project",
      tenant: "Organization",
      global: "Everywhere",
      one_off: "Once",
      standing_rule: "Always"
    }

    @doc "Prepare feedback questions from the shared dialogue and its eligible entries."
    @spec new(dialogue :: Dialogue.t(), origin :: tuple()) :: map()
    def new(dialogue, origin) do
      questions =
        for {id, text, title} <- @steps do
          options = options(id, dialogue.anchors)
          type = if id == :text, do: "text", else: "single_choice"
          %{id: id, text: text, title: title, options: options, type: type, allow_other?: false}
        end

      defaults =
        for q <- questions,
            option <- q.options,
            option.default?,
            into: %{},
            do: {q.id, {:choice, option.id}}

      editor = ExRatatui.textarea_new()
      :ok = Editor.replace(editor, dialogue.text || "")

      flow =
        Wizard.new(questions)
        |> Map.merge(%{
          kind: :feedback,
          phase: :editing,
          origin: origin,
          anchors: dialogue.anchors,
          selections: defaults,
          editor: editor,
          query: "",
          editing?: false
        })

      if dialogue.text, do: Wizard.stage(flow, %{"text" => dialogue.text}), else: flow
    end

    defp options(:text, _), do: []

    defp options(:anchor, anchors) do
      for {item, index} <- Enum.with_index(anchors, 1) do
        %{
          id: to_string(index),
          label: Screen.printable(item.label),
          description: nil,
          default?: index == 1
        }
      end
    end

    defp options(step, _) do
      {choices, default} = Dialogue.options(step)

      entries =
        for {value, word, description} <- choices do
          %{
            id: word,
            label: Map.fetch!(@labels, value),
            description: description,
            default?: value == default
          }
        end

      if default == :unknown,
        do: [
          %{
            id: "",
            label: @labels.unknown,
            description: "leave the category open",
            default?: true
          }
          | entries
        ],
        else: entries
    end

    @doc "Display the current answer using the selected option's human-readable label."
    @spec value(flow :: map(), question :: map()) :: String.t()
    def value(flow, question) do
      case flow.answers[question.id] do
        %{"text" => text} -> text
        %{"selected" => [id]} -> Enum.find(question.options, &(&1.id == id)).label
        _ -> "Unanswered"
      end
    end

    @doc "Find an answer by number, ID or excerpt without advancing to the next field."
    @spec select(flow :: map(), query :: String.t()) :: map()
    def select(flow, query) do
      query = query |> String.slice(0, 80) |> String.downcase()
      q = Wizard.current(flow)
      index = if q, do: match(q, query)

      cond do
        query == "" -> Wizard.enter(%{flow | query: ""}, flow.index)
        index != nil -> %{flow | selected: index, query: query, notice: nil}
        true -> %{flow | query: query, notice: "No matching answer · #{Screen.printable(query)}"}
      end
    end

    # Keep named and numbered replies from the text dialogue. The default
    # unclassified option occupies no number there.
    defp match(question, query) do
      choices = question.options
      numbered = Enum.reject(choices, &(&1.id == ""))

      case Integer.parse(query) do
        {n, ""} when n > 0 and n <= length(numbered) ->
          Enum.find_index(choices, &(&1.id == Enum.at(numbered, n - 1).id))

        _ ->
          Enum.find_index(choices, &(&1.id == query)) ||
            Enum.find_index(choices, &String.contains?(String.downcase(&1.label), query))
      end
    end

    @doc "Validate edited text or store the highlighted option before continuing."
    @spec validate(flow :: map()) :: map()
    def validate(%{other?: true} = flow) do
      text = ExRatatui.textarea_get_value(flow.editor)
      {:ok, dialogue} = Dialogue.open(flow.anchors)

      result =
        case Dialogue.answer(dialogue, text) do
          {:retry, _, error} -> {:error, error}
          {:ask, next} -> {:ok, %{"text" => next.text}}
        end

      Wizard.validate(flow, text, result)
    end

    def validate(flow) do
      selected = Enum.at(Wizard.current(flow).options, flow.selected)
      Wizard.store(flow, %{"selected" => [selected.id]})
    end

    @doc "Replay one answer per step through the shared dialogue, including defaults."
    @spec submission(flow :: map()) :: Dialogue.submission()
    def submission(flow) do
      {:ok, dialogue} = Dialogue.open(flow.anchors, text: flow.answers.text["text"])

      {:done, submission} =
        Enum.reduce([:anchor, :type, :scope, :durability], {:ask, dialogue}, fn field,
                                                                                {:ask, step} ->
          [word] = flow.answers[field]["selected"]
          Dialogue.answer(step, word)
        end)

      submission
    end
  end
end
