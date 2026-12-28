defmodule Lemieux.Extensions.Browser.Verification do
  @moduledoc false
  alias Lemieux.Extensions.Browser
  alias Lemieux.Extensions.Browser.Check
  alias Lemieux.Supervisor, as: Sup

  @type t :: {String.t(), map(), keyword()}

  @doc "Checks that a named plan is runnable and does not compete with a configured verify command."
  @spec valid?(spec :: term(), command :: term()) :: boolean()
  def valid?(nil, _), do: true

  def valid?({name, plan, opts}, :auto) when is_binary(name) and is_map(plan) and is_list(opts) do
    with true <- name =~ ~r/\A[a-z][a-z0-9_-]{0,47}\z/,
         true <- Keyword.keyword?(opts),
         {:ok, config} <- Browser.init(opts) do
      Check.validate(plan, config) == :ok
    else
      _ -> false
    end
  end

  def valid?(_, _), do: false

  @doc "Runs a supervised check with a total deadline and translates its report into a Verify result."
  @spec run(spec :: t(), timeout :: pos_integer(), context :: map()) :: map()
  def run({_name, plan, opts}, timeout, context) do
    task =
      Task.Supervisor.async(Sup.task_supervisor(context.supervisor), fn ->
        Browser.verify(plan, opts, context)
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {_, report}} ->
        result(report)

      _ ->
        %{
          "status" => "failed_to_run",
          "reason" => "browser check interrupted, inspect before retrying"
        }
    end
  end

  # Only an observed mismatch merits a repair turn. Never ask for another
  # attempt after denied, uncertain or missing input, or a transport failure.
  defp result(report) do
    {status, exit_status} = status(report)
    output = Enum.join(report["failures"], "\n")

    %{
      "status" => status,
      "exit_status" => exit_status,
      "output" => output,
      "browser" => report,
      "reason" => if(status != "passed", do: output)
    }
  end

  defp status(%{"status" => "passed"}), do: {"passed", 0}
  defp status(%{"status" => "denied"}), do: {"denied", nil}

  defp status(%{"assertions" => checks}) do
    if Enum.any?(checks, &(&1["passed"] == false)),
      do: {"failed", 1},
      else: {"failed_to_run", nil}
  end

  defp status(_report), do: {"failed_to_run", nil}
end
