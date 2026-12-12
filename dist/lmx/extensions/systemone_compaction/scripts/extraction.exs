for file <- ~w(clairic challenge fields reserve routes) do
  Code.require_file("../eval/inference/#{file}.exs", __DIR__)
end

defmodule FieldCampaign do
  @moduledoc false
  alias InferenceTrial.{Challenge, Clairic, Fields, Reserve, Routes}

  @switches [
    clairic_model: :string,
    clairic_python: :string,
    clairic_weights: :string,
    model: :string,
    codex_requests: :integer,
    jev_requests: :integer,
    challenge: :boolean,
    reserve: :boolean,
    fallback_model: :string,
    output: :string
  ]

  @spec run(args :: [String.t()]) :: :ok
  def run(args) do
    {opts, [], []} = OptionParser.parse(args, strict: @switches)

    cases =
      case {opts[:challenge], opts[:reserve]} do
        {true, nil} -> Challenge.cases()
        {nil, true} -> Reserve.cases()
        {nil, nil} -> Fields.cases()
        _ -> raise "Choose at most one field set"
      end

    cfg = setup(opts, length(cases))
    {:ok, _} = Lemieux.Supervisor.start_link(name: FieldCampaign.Runtime)

    File.open!(Keyword.fetch!(opts, :output), [:write, :exclusive], fn file ->
      Clairic.with_worker(opts, fn extract ->
        Enum.each(cases, fn fixture ->
          row = measure(fixture, cfg, extract)
          IO.puts(file, JSON.encode!(row))
          n = Enum.count((row["fallback"] || row)["fields"], & &1["exact"])
          IO.puts("#{row["case"]} #{row["ms"]} ms exact=#{n}/#{length(row["fields"])}")
        end)
      end)
    end)
  end

  defp setup(opts, count) do
    fallback = opts[:fallback_model]

    if opts[:model] do
      true = is_nil(fallback)
      [] = Keyword.take(opts, [:clairic_model, :clairic_python, :clairic_weights, :jev_requests])

      if String.starts_with?(opts[:model], "openai_codex:") and
           opts[:codex_requests] not in count..250,
         do: raise("Need one explicit Codex request per record")

      {provider, params} = Routes.provider(opts)
      %{model: opts[:model], provider: provider, params: params, scorer: nil}
    else
      {provider, params} =
        if fallback do
          true = Keyword.has_key?(opts, :jev_requests)

          true =
            opts[:codex_requests] in count..250 and String.starts_with?(fallback, "openai_codex:")

          Routes.provider(Keyword.put(opts, :model, fallback))
        else
          false = Keyword.has_key?(opts, :codex_requests)
          {Lemieux.Providers.Scripted.new([]), []}
        end

      true = is_binary(Keyword.fetch!(opts, :clairic_weights))
      true = is_binary(Keyword.fetch!(opts, :clairic_python))

      scorer =
        if Keyword.has_key?(opts, :jev_requests) do
          true = opts[:jev_requests] in count..250
          Routes.scorer(Keyword.put(opts, :scorer, "jev"))
        end

      %{
        model: Keyword.fetch!(opts, :clairic_model),
        provider: provider,
        fallback: fallback,
        params: params,
        scorer: scorer
      }
    end
  end

  defp measure(fixture, cfg, extract) do
    root = Path.join(System.tmp_dir!(), "lmx-fields-" <> Lemieux.ID.generate())
    :ok = File.mkdir(root)
    :ok = File.chmod(root, 0o700)

    try do
      {:ok, session} =
        Lemieux.start_session(
          supervisor: FieldCampaign.Runtime,
          provider: cfg.provider,
          model: cfg[:fallback] || if(extract, do: "test:unused", else: cfg.model),
          tools: [],
          cwd: root,
          max_requests: 1,
          max_turns: 1,
          compact_at: nil,
          provider_retry: false,
          params: cfg.params,
          store: Lemieux.Store.JSONL.new(root)
        )

      try do
        id = Lemieux.Session.id(session)

        ctx = %{
          session: session,
          session_id: id,
          root_session_id: id,
          supervisor: FieldCampaign.Runtime,
          scorer: cfg.scorer,
          fallback: cfg[:fallback]
        }

        if extract,
          do: Fields.run(ctx, fixture, cfg.model, extract),
          else: Fields.generate(ctx, fixture, cfg.model)
      after
        DynamicSupervisor.terminate_child(
          Lemieux.Supervisor.session_supervisor(FieldCampaign.Runtime),
          session
        )
      end
    after
      File.rm_rf!(root)
    end
  end
end

FieldCampaign.run(System.argv())
