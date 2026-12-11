defmodule PRReview do
  @moduledoc "Runs the bundled diff reviewer under a host-mounted Lemieux runtime."

  alias Lemieux.Extension.Profile
  alias Lemieux.Extensions.FinalResult
  alias Lemieux.Harness
  alias Lemieux.Session
  alias Lemieux.StructuredResult

  @profile Path.join(__DIR__, "profile.json")
  @schema Path.join(__DIR__, "result.schema.json")

  @doc "Reviews a saved diff using the host's `:supervisor`, `:provider`, and `:store`."
  @spec run(diff :: String.t(), opts :: keyword()) ::
          {:ok, %{session_id: String.t(), structured_result: map()}} | {:error, term()}
  def run(diff, opts) do
    supervisor = Keyword.fetch!(opts, :supervisor)
    provider = Keyword.fetch!(opts, :provider)
    store = Keyword.fetch!(opts, :store)

    with {:ok, profile} <- Profile.read(@profile),
         {:ok, bytes} <- File.read(@schema),
         {:ok, schema} <- JSON.decode(bytes),
         {:ok, contract} <- StructuredResult.new(schema),
         {:ok, harness} <-
           Harness.assemble(Harness.new(), [
             {Profile, profile: profile, provider: provider},
             {FinalResult, schema: schema}
           ]),
         {:ok, session} <-
           Lemieux.start_session(
             supervisor: supervisor,
             provider: provider,
             store: store,
             model: Profile.model(profile),
             harness: harness,
             lifetime_owner: self()
           ) do
      try do
        review(session, diff, contract)
      after
        DynamicSupervisor.terminate_child(
          Lemieux.Supervisor.session_supervisor(supervisor),
          session
        )
      end
    end
  end

  defp review(session, diff, contract) do
    id = Session.id(session)

    case Session.await(session, diff, timeout: :timer.minutes(1)) do
      {:ok, turn} ->
        completed? = turn.stop_reason in [:stop, :end_turn] and is_nil(turn.error)
        report = StructuredResult.finish(session, contract, turn.text, completed?)
        result = %{session_id: id, structured_result: report}

        if report["status"] == "validated" do
          {:ok, result}
        else
          {:error, Map.put(result, :stop_reason, turn.stop_reason)}
        end

      {:error, reason} ->
        {:error, %{session_id: id, reason: reason}}
    end
  end
end
