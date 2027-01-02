defmodule Lemieux.TUI.Wizard do
  @moduledoc """
  Local navigation and review for agent questions, server setup and team setup.

  Step IDs own answers and drafts. An index only describes a position in the
  currently visible steps. All routes into a step restore the same choice,
  including advancing through a field edited from Review. Only the owner of
  the form can act on a submitted result.
  """

  @type t :: map()
  @type validation :: {:ok, map()} | {:error, String.t()}

  @doc "Open the first step of a nonempty sequence."
  @spec new(questions :: [map(), ...]) :: t()
  def new(questions) do
    %{
      questions: questions,
      index: 0,
      selected: 0,
      body_scroll: 0,
      selections: %{},
      answers: %{},
      other_drafts: %{},
      errors: %{},
      notice: nil,
      other?: false,
      note_option: nil,
      review?: false,
      review_index: length(questions)
    }
    |> enter(0)
  end

  @doc "Return the active field, or nil during review."
  @spec current(flow :: t()) :: map() | nil
  def current(%{review?: true}), do: nil
  def current(flow), do: Enum.at(flow.questions, flow.index)

  @doc "Move between available choices or review actions."
  @spec move(flow :: t(), by :: integer()) :: t()
  def move(%{review?: true} = flow, by) do
    index = Integer.mod(flow.review_index + by, length(flow.questions) + 1)
    %{flow | review_index: index, notice: nil, body_scroll: 0}
  end

  def move(flow, by) do
    question = current(flow)
    count = max(length(question.options) + if(question.allow_other?, do: 1, else: 0), 1)
    %{flow | selected: Integer.mod(flow.selected + by, count), body_scroll: 0, notice: nil}
  end

  @doc "Switch steps without submitting. Preserve an unanswered field's highlighted option."
  @spec tab(flow :: t(), by :: integer()) :: t()
  def tab(flow, by) do
    index = Integer.mod(flow.index + by, length(flow.questions) + 1)
    flow |> remember() |> enter(index)
  end

  defp remember(%{review?: true} = flow), do: flow

  defp remember(flow) do
    question = current(flow)
    option = if flow.selected >= 0, do: Enum.at(question.options, flow.selected)
    key = if option, do: {:choice, option.id}, else: :other
    put_in(flow.selections[question.id], key)
  end

  @doc "Enter a field by position, or Review immediately after the last field."
  @spec enter(flow :: t(), index :: non_neg_integer()) :: t()
  def enter(flow, index) do
    flow = %{flow | index: index, body_scroll: 0, notice: nil, note_option: nil}

    case Enum.at(flow.questions, index) do
      nil ->
        %{flow | review?: true, review_index: length(flow.questions), other?: false}

      question ->
        selected = selection(flow, question)

        editor? =
          question.type in ~w(text number) or
            (question.allow_other? and selected == length(question.options))

        %{
          flow
          | review?: false,
            selected: selected,
            other?: editor?,
            notice: flow.errors[question.id]
        }
    end
  end

  defp selection(flow, question) do
    case flow.answers[question.id] do
      %{"selected" => [id]} -> position(question, {:choice, id})
      %{"text" => _} -> position(question, :other)
      _ -> position(question, flow.selections[question.id])
    end
  end

  defp position(question, {:choice, id}),
    do: Enum.find_index(question.options, &(&1.id == id)) || 0

  defp position(%{allow_other?: true} = question, :other), do: length(question.options)
  defp position(_, _), do: 0

  @doc "Rebuild dependent fields, retaining only the specified compatible answers and drafts."
  @spec replace_steps(flow :: t(), questions :: [map()], keep :: [term()]) :: t()
  def replace_steps(flow, questions, keep) do
    Enum.reduce(
      [:answers, :selections, :other_drafts, :errors],
      %{flow | questions: questions},
      fn key, acc ->
        Map.update!(acc, key, &Map.take(&1, keep))
      end
    )
  end

  @doc "Record a successful edit or invalidate the old answer and keep the editable draft."
  @spec validate(flow :: t(), text :: String.t(), result :: validation()) :: t()
  def validate(flow, _text, {:ok, answer}), do: store(flow, answer)

  def validate(flow, text, {:error, reason}) do
    id = current(flow).id

    %{
      flow
      | answers: Map.delete(flow.answers, id),
        errors: Map.put(flow.errors, id, reason),
        other_drafts: Map.put(flow.other_drafts, id, text),
        notice: reason
    }
  end

  @doc "Stage a choice locally and move to the next step."
  @spec stage(flow :: t(), answer :: map()) :: t()
  def stage(flow, answer), do: flow |> store(answer) |> tab(1)

  @doc "Save an answer to the current step without navigating."
  @spec store(flow :: t(), answer :: map()) :: t()
  def store(flow, answer) do
    id = current(flow).id

    %{
      flow
      | answers: Map.put(flow.answers, id, answer),
        errors: Map.delete(flow.errors, id),
        other_drafts: Map.delete(flow.other_drafts, id),
        notice: nil
    }
  end

  @doc "Edit the selected field or submit only when all current fields have validated answers."
  @spec review(flow :: t()) :: {:staged | :incomplete | :submit, t()}
  def review(flow) do
    missing = Enum.find_index(flow.questions, &(!Map.has_key?(flow.answers, &1.id)))

    cond do
      flow.review_index < length(flow.questions) ->
        {:staged, enter(flow, flow.review_index)}

      missing != nil ->
        next = enter(flow, missing)
        {:incomplete, %{next | notice: next.notice || "Answer this question before submitting."}}

      true ->
        {:submit, flow}
    end
  end
end
