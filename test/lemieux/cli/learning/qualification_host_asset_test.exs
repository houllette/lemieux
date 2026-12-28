defmodule Lemieux.CLI.Learning.QualificationHostAssetTest do
  use LemieuxTest.QualificationHostCase, async: true

  alias Lemieux.CLI.Learning.AssetPolicy
  alias Lemieux.CLI.Learning.AssetSearch
  alias Lemieux.CLI.Learning.QualificationHost, as: Host
  alias Lemieux.Contract
  alias Lemieux.Learning.Asset.Extension, as: AssetExtension
  alias Lemieux.Learning.Asset.Source
  alias Lemieux.Providers.Scripted

  test "a reviewed typed setting reaches real isolated requests and its evidence rejects tampered transcripts",
       ctx do
    drafts = start_supervised!({Agent, fn -> 0 end})

    attrs = %{
      "kind" => "configuration",
      "payload" => %{"extension" => "search", "glob_after_requests" => 0},
      "requires_tools" => ["glob"],
      "files" => %{},
      "triggers" => []
    }

    provider = fn
      :asset_proposer ->
        Scripted.new([
          fn _request ->
            ordinal = Agent.get_and_update(drafts, &{&1, &1 + 1})

            submitted =
              if ordinal == 0,
                do: put_in(attrs, ["payload", "description"], "misplaced metadata"),
                else: attrs

            Scripted.complete(JSON.encode!(%{"assets" => [submitted]}), usage: usage())
          end
        ])

      :asset_critic ->
        Scripted.new([
          fn request ->
            user = request.entries |> Enum.filter(&(&1.type == :user)) |> List.last()
            input = JSON.decode!(user.payload["text"])

            Scripted.complete(
              JSON.encode!(%{
                "asset_sha256" => input["asset_sha256"],
                "decision" => "approve",
                "reason" => "Only the shipped disclosure parameter changes."
              }),
              usage: usage()
            )
          end
        ])

      _ ->
        task_provider(true)
    end

    config =
      Map.merge(ctx.config, %{
        asset_search: true,
        terminal_rule: :artifact_outcome,
        task_requests: 3,
        asset_tokens: 1_000_000,
        profile_search: false,
        provider: provider,
        support_policy: %{
          "id" => "experimental_mean/v2",
          "verified_ties" => true,
          "minimum_gain" => 0.1,
          "minimum_repetitions" => 2
        }
      })

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"]
    assert row["qualification_complete"]
    assert row["asset_candidate_count"] == 1
    assert row["asset_application_count"] == 1
    assert row["asset_restoration_count"] == 1
    assert row["original_budget_stop"]
    assert row["selected_budget_stop"]
    assert row["probe_budget_stops"] == 6
    path = Path.join(config.root, "1-#{ctx.fixture.id}-updating/evidence.json")
    evidence = path |> File.read!() |> JSON.decode!()
    assert Agent.get(drafts, & &1) == 2

    assert evidence["asset_search"]["proposal"]["structural_repair"]["original"]["session_id"] !=
             evidence["asset_search"]["proposal"]["session_id"]

    observation = evidence["asset_application"]["final_observation"]
    sha = hd(evidence["asset_search"]["selected_asset_sha256"])
    candidate = hd(evidence["asset_search"]["candidates"])["asset"]
    archive = Path.join([Path.dirname(path), "asset-search", "selected-sources", candidate["id"]])
    archived_context = evidence["asset_search"]["plan"]["context"]

    context = %{
      scope: archived_context["scope"],
      binding: archived_context["binding"],
      trust: archived_context["trust"],
      tools: archived_context["tools"],
      description_tools: archived_context["description_tools"],
      settings_allowlist: archived_context["settings_allowlist"],
      helper_extensions: archived_context["helper_extensions"],
      approved_digests: []
    }

    assert {:ok, archived, _files} = Source.read(archive, context)
    assert archived.id == candidate["id"]
    assert archived.digest == sha
    assert archived.content == candidate["content"]

    assert {:error, :typed_asset_not_approved_or_current} =
             AssetExtension.init(source: archive, context: context)

    assert {:error, _} = Source.read(archive, %{context | scope: %{"id" => "another-project"}})
    attempt = %{observation: observation, grade: evidence["selected_grade"]}
    assert {:ok, artifact} = AssetSearch.evidence(attempt, [sha], "test:model", :artifact_outcome)
    assert artifact["score"] == 1 and artifact["verified_success"]
    assert {:ok, strict} = AssetSearch.evidence(attempt, [sha], "test:model")
    assert strict["score"] == 0 and not strict["verified_success"]

    assert {:error, _} =
             AssetSearch.evidence(attempt, [Contract.sha256("different asset")], "test:model")

    corrupted =
      update_in(observation["transcript"], fn entries ->
        Enum.map(entries, fn entry ->
          if entry["type"] == "tool_result",
            do: put_in(entry["payload"]["output"], "forged result"),
            else: entry
        end)
      end)

    assert {:error, _} =
             AssetSearch.evidence(%{attempt | observation: corrupted}, [sha], "test:model")

    assert Lemieux.sessions(config.supervisor) == []
  end

  test "generated procedures and tool descriptions are reviewed, loaded and observed by exact kind",
       ctx do
    skill = %{
      "kind" => "skill",
      "payload" => %{"name" => "check-records"},
      "requires_tools" => ["read", "write"],
      "triggers" => ["archive paths"],
      "files" => %{
        "SKILL.md" =>
          "---\nname: check-records\ndescription: Use for archive paths.\n---\nRead current source, repair it and rerun public verification.\n"
      }
    }

    description = %{
      "kind" => "tool_description",
      "payload" => %{"read" => "Inspect current source before repair."},
      "requires_tools" => ["read"],
      "triggers" => [],
      "files" => %{}
    }

    for attrs <- [skill, description] do
      provider = fn
        :asset_proposer ->
          Scripted.new([Scripted.complete(JSON.encode!(%{"assets" => [attrs]}), usage: usage())])

        :asset_critic ->
          Scripted.new([
            fn request ->
              user = request.entries |> Enum.filter(&(&1.type == :user)) |> List.last()
              input = JSON.decode!(user.payload["text"])

              Scripted.complete(
                JSON.encode!(%{
                  "asset_sha256" => input["asset_sha256"],
                  "decision" => "approve",
                  "reason" => "A bounded non-executable workflow hypothesis."
                }),
                usage: usage()
              )
            end
          ])

        _task_or_probe ->
          Scripted.new([
            fn request ->
              if Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "skill")),
                do:
                  Scripted.tool_call("procedure", "skill", %{"name" => "check-records"},
                    usage: usage()
                  ),
                else:
                  Scripted.tool_call("check", "bash", %{"command" => "python checks.py"},
                    usage: usage()
                  )
            end,
            Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage()),
            Scripted.tool_call("fix", "write", %{"path" => "solution.py", "content" => "fixed"},
              usage: usage()
            ),
            Scripted.complete("done", usage: usage())
          ])
      end

      config =
        Map.merge(ctx.config, %{
          root: Path.join(ctx.config.root, attrs["kind"]),
          asset_search: true,
          asset_kinds: [attrs["kind"]],
          asset_helper_extensions: [],
          profile_search: false,
          terminal_rule: :artifact_outcome,
          task_requests: 3,
          asset_tokens: 1_000_000,
          provider: provider,
          support_policy: %{
            "id" => "experimental_mean/v2",
            "verified_ties" => true,
            "minimum_gain" => 0.1,
            "minimum_repetitions" => 2
          }
        })

      File.mkdir!(config.root)
      assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
      assert row["passed"] and row["qualification_complete"]
      assert row["asset_application_count"] == 1
      assert row["asset_restoration_count"] == 1

      evidence =
        Path.join(config.root, "1-#{ctx.fixture.id}-updating/evidence.json")
        |> File.read!()
        |> JSON.decode!()

      [digest] = evidence["asset_search"]["selected_asset_sha256"]
      assert row["asset_kind_evidence"][attrs["kind"]] == [digest]
      assert row["asset_kind_evidence"]["configuration"] == []
      assert Lemieux.sessions(config.supervisor) == []
    end
  end

  test "failed source archival withholds asset activation and preserves the ordinary result",
       ctx do
    obstruction =
      Path.join([
        ctx.config.root,
        "1-#{ctx.fixture.id}-updating",
        "asset-search",
        "selected-sources"
      ])

    provider = fn
      :asset_proposer ->
        Scripted.new([
          Scripted.complete(
            JSON.encode!(%{
              "assets" => [
                %{
                  "kind" => "configuration",
                  "payload" => %{"extension" => "search", "glob_after_requests" => 0},
                  "requires_tools" => ["glob"],
                  "files" => %{},
                  "triggers" => []
                }
              ]
            }),
            usage: usage()
          )
        ])

      :asset_critic ->
        Scripted.new([
          fn request ->
            user = request.entries |> Enum.filter(&(&1.type == :user)) |> List.last()
            input = JSON.decode!(user.payload["text"])
            File.write!(obstruction, "preserve existing bytes")

            Scripted.complete(
              JSON.encode!(%{
                "asset_sha256" => input["asset_sha256"],
                "decision" => "approve",
                "reason" => "Bounded disclosure setting."
              }),
              usage: usage()
            )
          end
        ])

      _role ->
        task_provider(true)
    end

    config =
      Map.merge(ctx.config, %{
        asset_search: true,
        profile_search: false,
        terminal_rule: :artifact_outcome,
        task_requests: 3,
        asset_tokens: 1_000_000,
        provider: provider,
        support_policy: %{
          "id" => "experimental_mean/v2",
          "verified_ties" => true,
          "minimum_gain" => 0.1,
          "minimum_repetitions" => 2
        }
      })

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"]
    refute row["qualification_complete"]
    assert row["asset_application_count"] == 0
    assert row["asset_restoration_count"] == 0
    assert row["asset_candidate_count"] == 1
    assert is_integer(row["tokens"])
    assert File.read!(obstruction) == "preserve existing bytes"
    failure = obstruction |> Path.dirname() |> Path.join("incomplete.json") |> File.read!()
    assert failure =~ "eexist"
    receipt = obstruction |> Path.dirname() |> Path.join("receipt.json") |> File.read!()
    assert JSON.decode!(receipt)["decision"] == "selected"
    assert Lemieux.sessions(config.supervisor) == []
  end

  test "a text-skill-only scope rejects configuration before critic or task probes", ctx do
    provider = fn
      :asset_proposer ->
        Scripted.new([
          Scripted.complete(
            JSON.encode!(%{
              "assets" => [
                %{
                  "kind" => "configuration",
                  "payload" => %{"extension" => "search", "glob_after_requests" => 0},
                  "requires_tools" => ["glob"],
                  "files" => %{},
                  "triggers" => []
                }
              ]
            }),
            usage: usage()
          )
        ])

      role when role in [:asset_critic, :probe] ->
        flunk("excluded kinds must not reach critic or task probes")

      _role ->
        task_provider(true)
    end

    config =
      Map.merge(ctx.config, %{
        asset_search: true,
        profile_search: false,
        asset_kinds: ["skill"],
        asset_helper_extensions: [],
        asset_tokens: 1_000_000,
        provider: provider,
        support_policy: %{
          "id" => "experimental_mean/v2",
          "verified_ties" => true,
          "minimum_gain" => 0.1,
          "minimum_repetitions" => 2
        }
      })

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"] and row["qualification_complete"]
    assert row["asset_candidate_count"] == 0
    assert row["asset_application_count"] == 0
    assert Lemieux.sessions(config.supervisor) == []
  end

  test "invalid asset formatting receives only one metered repair and never reaches critic or activation",
       ctx do
    owner = self()

    provider = fn
      :asset_proposer ->
        Scripted.new([
          fn request ->
            send(
              owner,
              {:draft,
               Enum.any?(
                 request.entries,
                 &(&1.type == :user and String.contains?(&1.payload["text"], "format_repair_only"))
               )}
            )

            Scripted.complete(~s({"assets":[{"kind":"unknown"}]}), usage: usage())
          end
        ])

      :asset_critic ->
        flunk("invalid draft must never reach a paid critic")

      _role ->
        task_provider(true)
    end

    config =
      Map.merge(ctx.config, %{
        asset_search: true,
        profile_search: false,
        asset_tokens: 1_000_000,
        provider: provider,
        support_policy: %{
          "id" => "experimental_mean/v2",
          "verified_ties" => true,
          "minimum_gain" => 0.1,
          "minimum_repetitions" => 2
        }
      })

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"] and row["qualification_complete"]
    assert row["asset_candidate_count"] == 0
    assert row["asset_application_count"] == 0
    # episode/2 joins the probes. All provider callbacks have returned,
    # so the mailbox now contains the complete sequence for this episode.
    assert_received {:draft, false}
    assert_received {:draft, true}
    refute_received {:draft, _}

    evidence =
      Path.join(config.root, "1-#{ctx.fixture.id}-updating/evidence.json")
      |> File.read!()
      |> JSON.decode!()

    assert evidence["asset_search"]["proposal"]["rejected"] ==
             "invalid_asset_schema_or_literal_trigger_or_complete_loader_tree"
  end

  test "selective assets abstain on a verified baseline without resolving an improver", ctx do
    provider = fn
      :task -> task_provider(true)
      role -> flunk("passing baseline must not resolve #{role}")
    end

    config = selective_config(ctx, provider)
    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"] and row["qualification_complete"]
    assert row["asset_candidate_count"] == 0
    assert row["asset_application_count"] == 0
    search = selective_evidence(config, ctx)["asset_search"]
    assert search["admission"]["reason"] == "verified_baseline_has_no_quality_headroom"
    assert search["accounting"]["requests"] == 0
  end

  test "selective search rejects an unused skill after one probe and retains that attempt", ctx do
    provider = selective_provider(self(), :ignore)
    config = selective_config(ctx, provider)
    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    refute row["passed"]
    assert row["qualification_complete"]
    assert row["asset_application_count"] == 0
    search = selective_evidence(config, ctx)["asset_search"]
    assert search["control"] == []
    assert search["composition"] == []
    assert search["selected_asset_sha256"] == []
    assert [candidate] = search["candidates"]
    assert candidate["rejection"] == "asset_not_exercised"
    assert length(candidate["evaluations"]) == 1
    assert_received :selective_probe
    refute_received :selective_probe
    assert Lemieux.sessions(config.supervisor) == []
  end

  test "a used single candidate reuses its exact evaluations instead of paying for composition",
       ctx do
    config = selective_config(ctx, selective_provider(self(), :use))
    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"] and row["qualification_complete"]
    assert row["asset_application_count"] == row["asset_restoration_count"]
    assert row["asset_application_count"] == 1
    search = selective_evidence(config, ctx)["asset_search"]
    assert [candidate] = search["candidates"]
    assert search["composition"] == candidate["evaluations"]
    assert length(search["control"]) == 2
    assert length(candidate["evaluations"]) == 2
    assert [digest] = search["selected_asset_sha256"]
    assert row["asset_kind_evidence"]["skill"] == [digest]
    for _ <- 1..4, do: assert_received(:selective_probe)
    refute_received :selective_probe
    assert Lemieux.sessions(config.supervisor) == []
  end

  test "reused composition references do not count a budget-stopped probe twice", ctx do
    config =
      ctx
      |> selective_config(selective_provider(self(), :use))
      |> Map.merge(%{task_requests: 3, terminal_rule: :artifact_outcome})

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"] and row["qualification_complete"]
    assert row["probe_budget_stops"] == 2
    assert row["selected_budget_stop"]
  end

  test "two selected components still receive fresh joint probes with both actual-use digests",
       ctx do
    config =
      ctx
      |> selective_config(selective_provider(self(), :use, true))
      |> Map.merge(%{asset_kinds: ["skill", "tool_description"], asset_requests: 68})

    assert {:ok, row} = Host.episode(config, context(ctx.fixture, "updating"))
    assert row["passed"] and row["qualification_complete"]
    search = selective_evidence(config, ctx)["asset_search"]
    assert search["plan"]["protocol"]["id"] == "reviewed_assets/v5"
    assert length(search["selected_asset_sha256"]) == 2
    assert length(search["composition"]) == 2

    assert Enum.all?(
             search["composition"],
             &(Enum.sort(&1["exercised_asset_sha256"]) ==
                 Enum.sort(search["selected_asset_sha256"]))
           )

    individual = Enum.flat_map(search["candidates"], & &1["evaluations"])
    refute Enum.any?(search["composition"], &(&1 in individual))
    for _ <- 1..8, do: assert_received(:selective_probe)
    refute_received :selective_probe
    assert [_ | _] = row["asset_kind_evidence"]["skill"]
    assert [_ | _] = row["asset_kind_evidence"]["tool_description"]
  end

  defp selective_config(ctx, provider) do
    fixture = %{
      ctx.fixture
      | task: %{ctx.fixture.task | prompt: "Normalize archive paths. " <> ctx.fixture.task.prompt}
    }

    Map.merge(ctx.config, %{
      fixtures: %{fixture.id => fixture},
      asset_search: true,
      asset_kinds: ["skill"],
      asset_selection_policy: AssetPolicy.policy(),
      asset_helper_extensions: [],
      profile_search: false,
      task_requests: 8,
      asset_requests: 35,
      asset_tokens: 1_000_000,
      support_policy: %{"id" => "strict/v1"},
      provider: provider
    })
  end

  defp selective_evidence(config, ctx),
    do:
      Path.join(config.root, "1-#{ctx.fixture.id}-updating/evidence.json")
      |> File.read!()
      |> JSON.decode!()

  defp selective_provider(owner, mode, description? \\ false) do
    fn
      :asset_proposer ->
        attrs = %{
          "kind" => "skill",
          "payload" => %{"name" => "archive-repair"},
          "requires_tools" => ["write"],
          "triggers" => ["archive paths"],
          "files" => %{
            "SKILL.md" =>
              "---\nname: archive-repair\ndescription: Use for archive paths.\n---\nInspect current source and verify the repair.\n"
          }
        }

        components =
          if description?,
            do: [
              attrs,
              %{
                "kind" => "tool_description",
                "payload" => %{"read" => "Inspect current source before repair."},
                "requires_tools" => ["read"],
                "triggers" => [],
                "files" => %{}
              }
            ],
            else: [attrs]

        Scripted.new([Scripted.complete(JSON.encode!(%{"assets" => components}), usage: usage())])

      :asset_critic ->
        Scripted.new([
          fn request ->
            user = request.entries |> Enum.filter(&(&1.type == :user)) |> List.last()
            input = JSON.decode!(user.payload["text"])

            Scripted.complete(
              JSON.encode!(%{
                "asset_sha256" => input["asset_sha256"],
                "decision" => "approve",
                "reason" => "A bounded workflow for the public task."
              }),
              usage: usage()
            )
          end
        ])

      role ->
        if role == :probe, do: send(owner, :selective_probe)

        Scripted.new([
          &selective_start(&1, mode),
          fn request ->
            if mode == :use and Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "skill")),
              do: Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage()),
              else:
                Scripted.tool_call(
                  "fix",
                  "write",
                  %{"path" => "solution.py", "content" => "fixed"},
                  usage: usage()
                )
          end,
          fn request ->
            if mode == :use and Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "skill")),
              do:
                Scripted.tool_call(
                  "fix",
                  "write",
                  %{"path" => "solution.py", "content" => "fixed"},
                  usage: usage()
                ),
              else: Scripted.complete("procedure declined", usage: usage())
          end,
          Scripted.complete("done", usage: usage())
        ])
    end
  end

  defp selective_start(request, mode) do
    skill? = Enum.any?(request.tools, &(Lemieux.Tool.name(&1) == "skill"))

    description? =
      Enum.any?(
        request.tools,
        &(Lemieux.Tool.name(&1) == "read" and
            Lemieux.Tool.description(&1) == "Inspect current source before repair.")
      )

    cond do
      skill? and mode == :use ->
        Scripted.tool_call("load", "skill", %{"name" => "archive-repair"}, usage: usage())

      skill? or description? ->
        Scripted.tool_call("read", "read", %{"path" => "solution.py"}, usage: usage())

      true ->
        Scripted.complete("baseline unchanged", usage: usage())
    end
  end
end
