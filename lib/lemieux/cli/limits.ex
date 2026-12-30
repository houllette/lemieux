defmodule Lemieux.CLI.Limits do
  @moduledoc false

  alias Lemieux.CLI.Config
  alias Lemieux.CLI.Options
  alias Lemieux.Clock

  @fields [:max_turns, :max_requests, :max_cost_usd]
  @job_fields [:max_total_requests, :max_total_cost_usd]
  @units %{"ms" => 1, "s" => 1_000, "m" => 60_000, "h" => 3_600_000}

  # Limits prefer the flag, then the environment, then the config file.
  # Treat blank limit variables as unset so an unfilled template line like
  # LMX_MAX_TURNS= cannot stop every command before it starts.
  @doc "Resolves session and job limits from command flags and configuration."
  @spec parse(parsed :: keyword(), config :: Config.t()) ::
          {:ok, keyword()} | {:error, String.t()}
  def parse(parsed, config) do
    with {:ok, limits} <- parse_fields(@fields, parsed, config),
         {:ok, job} <- parse_fields(@job_fields, parsed, config),
         {:ok, limits} <- duration(limits, parsed[:time_limit]) do
      if job == [], do: {:ok, limits}, else: {:ok, Keyword.put(limits, :job_limits, job)}
    end
  end

  defp duration(limits, nil), do: {:ok, limits}

  defp duration(limits, text) do
    with {n, unit} when n > 0 <- Integer.parse(text),
         {:ok, multiplier} <- Map.fetch(@units, unit),
         ms = n * multiplier,
         :ok <- validate_cutoff(Clock.utc_ms(nil) + ms) do
      {:ok, Keyword.put(limits, :time_limit_ms, ms)}
    else
      _ -> {:error, "--time-limit needs a positive duration in ms, s, m or h, e.g. 90s"}
    end
  end

  @doc "Checks the UTC instant before a recorded cutoff is used to build the harness."
  @spec validate_cutoff(cutoff :: term()) :: :ok | {:error, String.t()}
  def validate_cutoff(nil), do: :ok

  def validate_cutoff(cutoff) do
    if is_integer(cutoff) and match?({:ok, _}, DateTime.from_unix(cutoff, :millisecond)),
      do: :ok,
      else: {:error, "Invalid session time limit. Expected a UTC instant in Unix milliseconds."}
  end

  defp job_field(:max_total_requests), do: :max_requests
  defp job_field(:max_total_cost_usd), do: :max_cost_usd

  defp parse_fields(fields, parsed, config) do
    Enum.reduce_while(fields, {:ok, []}, fn field, {:ok, limits} ->
      env = "LMX_" <> String.upcase(Atom.to_string(field))
      flag = "--" <> String.replace(Atom.to_string(field), "_", "-")

      value =
        Keyword.get(parsed, field) || Options.env(env) || Config.get(config, to_string(field))

      decoded = if field in @job_fields, do: job_field(field), else: field

      case decode(decoded, value) do
        {:ok, nil} -> {:cont, {:ok, limits}}
        {:ok, number} -> {:cont, {:ok, limits ++ [{decoded, number}]}}
        :error -> {:halt, {:error, "#{flag} / #{env} requires #{requirement(decoded)}"}}
      end
    end)
  end

  @doc "Restores recorded limits. Resuming a timed task can tighten its cutoff and request caps."
  @spec restore(current :: keyword(), recorded :: map(), clock :: Clock.t()) :: keyword()
  def restore(current, recorded, clock \\ nil) do
    recorded = get_in(recorded, ["harness_assembly", "limits"]) || %{}
    {duration, current} = Keyword.pop(current, :time_limit_ms)

    current =
      if duration,
        do: Keyword.put(current, :time_limit_at_ms, Clock.utc_ms(clock) + duration),
        else: current

    defaults =
      for field <- [:time_limit_at_ms | @fields],
          value = recorded[to_string(field)],
          not is_nil(value),
          do: {field, value}

    job =
      for field <- [:max_requests, :max_cost_usd],
          value = get_in(recorded, ["job_limits", to_string(field)]),
          not is_nil(value),
          do: {field, value}

    defaults = if job == [], do: defaults, else: Keyword.put(defaults, :job_limits, job)
    merge(defaults, current)
  end

  # :job_limits contains independent ceilings. A present request count
  # says nothing about a missing dollar cap, including a zero-dollar cap.
  @doc "Merges limits while preserving unspecified fields inside the job budget."
  @spec merge(defaults :: keyword(), current :: keyword()) :: keyword()
  def merge(defaults, current) do
    timed? = is_integer(defaults[:time_limit_at_ms])

    Keyword.merge(defaults, current, fn
      :job_limits, previous, given when is_list(previous) and is_list(given) ->
        merge_caps(previous, given, timed?)

      field, previous, given when timed? and field in [:time_limit_at_ms, :max_requests] ->
        min(previous, given)

      _key, _previous, given ->
        given
    end)
  end

  defp merge_caps(previous, given, false), do: Keyword.merge(previous, given)

  defp merge_caps(previous, given, true) do
    Keyword.merge(previous, given, fn
      :max_requests, before, now -> min(before, now)
      _field, _before, now -> now
    end)
  end

  @doc "Records effective limits in the harness assembly for subsequent resumes."
  @spec remember(harness :: Lemieux.Harness.t()) :: Lemieux.Harness.t()
  def remember(harness) do
    fields = if harness.time_limit_at_ms, do: [:time_limit_at_ms | @fields], else: @fields

    Lemieux.Harness.update_harness_context(harness, fn context ->
      case context do
        %{"assembly" => recipe} ->
          limits =
            fields
            |> Map.new(&{to_string(&1), Map.fetch!(harness, &1)})
            |> Map.put("job_limits", job_map(harness.job_limits))

          Map.put(context, "assembly", Map.put(recipe, "limits", limits))

        _other ->
          context
      end
    end)
  end

  defp job_map(limits),
    do: Map.new(limits || [], fn {key, value} -> {Atom.to_string(key), value} end)

  defp decode(_field, nil), do: {:ok, nil}

  defp decode(field, value) when is_binary(value) do
    parsed = if field == :max_cost_usd, do: Float.parse(value), else: Integer.parse(value)

    case parsed do
      {number, ""} -> decode(field, number)
      _other -> :error
    end
  end

  defp decode(:max_cost_usd, value) when is_number(value) and value >= 0, do: {:ok, value}

  defp decode(field, value)
       when field in [:max_turns, :max_requests] and is_integer(value) and value > 0,
       do: {:ok, value}

  defp decode(_field, _value), do: :error

  defp requirement(:max_cost_usd), do: "a non-negative dollar amount"
  defp requirement(_field), do: "a positive integer"
end
