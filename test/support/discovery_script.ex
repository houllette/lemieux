defmodule LemieuxTest.DiscoveryScript do
  @moduledoc false

  alias Lemieux.Providers.Scripted
  alias Lemieux.Request

  defmodule NotScripted do
    @moduledoc false
    @behaviour Lemieux.Provider

    @impl true
    @spec run(state :: term(), request :: Request.t(), emit :: Lemieux.Provider.emit()) ::
            {:error, :unreachable}
    def run(_state, _request, _emit), do: {:error, :unreachable}
  end

  # Each session needs its own script cursor. A provider created outside the
  # factory would run out of turns as soon as the next candidate starts.
  @spec factory(turn :: (1..3, Request.t() -> Scripted.turn())) :: (-> Lemieux.Provider.t())
  def factory(turn) do
    script = for n <- 1..3, do: &turn.(n, &1)
    fn -> Scripted.new(script) end
  end

  @spec role(request :: Request.t()) :: :evolver | :critic | :candidate
  def role(request) do
    cond do
      String.starts_with?(request.system || "", "You are Lemieux's harness proposer") -> :evolver
      String.starts_with?(request.system || "", "You are Lemieux's proposal critic") -> :critic
      true -> :candidate
    end
  end

  @spec meta_role(request :: Request.t()) ::
          :outer_evolver | :inner_evolver | :critic | :candidate
  def meta_role(request) do
    case role(request) do
      :evolver ->
        if String.contains?(prompt(request), "Meta level"),
          do: :outer_evolver,
          else: :inner_evolver

      other ->
        other
    end
  end

  # Only user turns name the task. The session entry also carries the system prompt.
  @spec prompt(request :: Request.t()) :: String.t()
  def prompt(request), do: request.entries |> Enum.filter(&(&1.type == :user)) |> inspect()

  @spec solve(request :: Request.t(), hard_case :: String.t(), opts :: keyword()) ::
          Scripted.turn()
  def solve(request, hard_case, opts \\ []) do
    improved? = String.contains?(request.system || "", "IMPROVED")
    hard? = String.contains?(prompt(request), hard_case)
    content = if hard? and not improved?, do: "wrong", else: "fixed"
    Scripted.tool_call("c1", "write", %{"path" => "result.txt", "content" => content}, opts)
  end

  @spec accept(reason :: String.t(), opts :: keyword()) :: Scripted.turn()
  def accept(reason \\ "ok", opts \\ []) do
    Scripted.complete(~s({"verdict":"accept","reason":#{JSON.encode!(reason)}}), opts)
  end

  @spec edit(seed :: map(), marker :: String.t(), opts :: keyword()) :: Scripted.turn()
  def edit(seed, marker \\ " IMPROVED #{System.unique_integer([:positive])}", opts \\ []) do
    edited = update_in(seed, ["options", "system"], &(&1 <> marker))
    write("w1", "profile", edited, opts)
  end

  @spec manifest(predicted_fixes :: [String.t()], opts :: keyword()) :: Scripted.turn()
  def manifest(predicted_fixes, opts \\ []) do
    manifest = %{
      "rationale" => Keyword.get(opts, :rationale, "r"),
      "hypothesis" => Keyword.get(opts, :hypothesis, "h"),
      "targeted_cluster" => nil,
      "mechanism" => Keyword.get(opts, :mechanism, "unknown"),
      "changed_paths" => ["options.system"],
      "predicted_fixes" => predicted_fixes,
      "predicted_at_risk" => []
    }

    write("w2", "manifest", manifest, Keyword.take(opts, [:usage]))
  end

  defp write(id, name, data, opts) do
    arguments = %{"path" => "proposal/#{name}.json", "content" => JSON.encode!(data)}
    Scripted.tool_call(id, "write", arguments, opts)
  end
end
