defmodule InferenceTrial.Corpus do
  @moduledoc """
  One development question per investigators-v2 cluster and four
  additional tasks from each. The copy visible
  to read, glob and grep contains no grader, answer, manifest or notes.
  Grade facts and citations separately. Returning a real location that
  the agent never actually retrieved is insufficient.
  """
  alias InferenceTrial.Fixtures

  # Specify exact output fields and primary sources for the existing
  # questions. A hit in a legacy copy, an example or documentation cannot
  # satisfy the source contract.
  @cases [
    {"logjoin-error-ref-user-host", "username/hostname",
     "the original edge request, successful login, active user and live host",
     "veljorwal-31/api-euw-01.example.test",
     ~w(logs/edge/2026-09-15/edge-10.log:28 logs/auth/2026-09-15.log:179 directory/principals/shard-04.tsv:12 inventory/hosts/eu-west.tsv:2)},
    {"cfglarge-request-timeout-prod-eu", "milliseconds/filepath",
     "the profile include and final key assignment", "4500/config/includes/eu-tuning.conf",
     ~w(profiles/gateway-eu.conf:6 config/includes/eu-tuning.conf:5)},
    {"callgraph-cli-export-audit-writer", "function_name/filepath",
     "the active audit binding and the function definition",
     "append_record/app/storage/journal.py",
     ~w(config/bindings.conf:3 app/storage/journal.py:124)},
    {"datajoin-top-emea-customer", "customer name", "the customer record and the relevant refund",
     "Quillmere Freight", ~w(data/customers/customers-09.csv:25 data/refunds/refunds-00.csv:2)},
    {"depslarge-workspace-replace-version", "version/directory",
     "the workspace replacement and the plain VERSION file", "1.4.3-fast/forks/ratelimit-fast",
     ~w(workspace.deps:14 forks/ratelimit-fast/VERSION:1)},
    {"docslarge-duplicate-email-status", "numeric status",
     "the exception code assignment and active code table entry", "422",
     ~w(src/errors/classes.py:137 config/error-codes.tsv:3)}
  ]

  # Additional cases score the other four tasks from each cluster using
  # the clarified output contract. The answers are derived from the
  # repository's reference explanations. Only the format and citation
  # targets below are included in the prompt, never paths or numbers.
  @additional [
    {"logjoin-slowest-query-service", "service/hostname",
     "the slow query, relevant pool open event, active host row and service membership",
     "ledger/edge-use-03.example.test",
     ~w(logs/db/2026-09-14/slow-2.log:25 logs/pool/2026-09-14.log:108 inventory/hosts/us-east.tsv:7 inventory/services/ledger.yaml:4)},
    {"logjoin-lockout-device", "device name",
     "the lockout event, relevant DHCP acknowledgement and device record", "lab-beacon-994",
     ~w(logs/auth/2026-09-15.log:246 logs/dhcp/2026-09-15/lease-12.log:21 inventory/devices/lab-annex.tsv:19)},
    {"logjoin-first-5xx-build", "build ID",
     "the first relevant edge error, preceding deployment and release build line", "b-43dfbdc",
     ~w(logs/edge/2026-09-15/edge-11.log:13 logs/deploy/2026-09-15.log:13 releases/rel-140.yaml:2)},
    {"logjoin-export-failure-object", "object path",
     "the failed run event, failed worker read and object manifest row",
     "ember/2026-09/tundra-8b99.ndjson",
     ~w(logs/jobs/2026-09-14.log:9 logs/worker/h-a420/2026-09-14.log:3 storage/manifests/bk-exports/part-2.tsv:32)},
    {"cfglarge-locked-pool-size", "number/filepath",
     "the environment assignment and the controlling policy assignment",
     "20/policy/staging/locked.conf",
     ~w(deploy/staging/us-east/env.list:4 policy/staging/locked.conf:5)},
    {"cfglarge-overlay-order-variant", "variant/filepath",
     "the overlay order and controlling assignment", "compact/config/overlays/apac-latency.conf",
     ~w(deploy/prod/apac-south/target.conf:3 config/overlays/apac-latency.conf:46)},
    {"cfglarge-log-sink-hostname", "hostname", "the sink's host assignment and the inventory row",
     "basalt-collector-16.example.test",
     ~w(config/sinks/eu-collector.conf:2 inventory/hosts.tsv:5)},
    {"cfglarge-cert-path-vars", "absolute certificate path",
     "the effective template and all three environment substitutions",
     "/etc/mesh/certs/legacy/gateway-useast1-compat.pem",
     ~w(config/overlays/legacy-clients.conf:65 deploy/prod/us-east/env.list:1 deploy/prod/us-east/env.list:2 deploy/prod/us-east/env.list:3)},
    {"callgraph-event-refund-writer", "function_name/filepath",
     "the active ledger binding and function definition",
     "post_adjustment/app/storage/ledger_writer.py",
     ~w(config/bindings.conf:3 app/storage/ledger_writer.py:144)},
    {"callgraph-http-invoice-template", "template path",
     "the route registration and exact template mapping", "templates/pdf/invoice-2026.tpl",
     ~w(app/http/routes.py:166 config/templates.tsv:4)},
    {"callgraph-scheduler-reconcile-digest", "function_name/filepath",
     "the effective algorithm setting and function definition",
     "digest_fold64/app/hashing/fold64.py",
     ~w(config/settings.conf:26 app/hashing/fold64.py:124)},
    {"callgraph-signal-quota-pager", "function_name/filepath",
     "the active channel assignment and function definition",
     "deliver_page/app/notify/channels/pager_v2.py",
     ~w(config/channels.conf:12 app/notify/channels/pager_v2.py:170)},
    {"datajoin-sku-missing-from-catalog", "SKU",
     "the shipped order and both bounding catalog records", "sku-8e078",
     ~w(data/orders/2026-06/orders-06.ndjson:14 data/catalog/current-06.csv:5 data/catalog/current-09.csv:8)},
    {"datajoin-order-total-after-discount", "amount with two decimals",
     "the order record and both refund rows", "118.30",
     ~w(data/orders/2026-05/orders-02.ndjson:27 data/refunds/refunds-00.csv:29 data/refunds/refunds-03.csv:5)},
    {"datajoin-skip-level-manager", "full name",
     "the two applicable dated assignments and the skip-level manager's employee record",
     "Istjor Belran",
     ~w(org/assignments/2025/assignments-01.csv:13 org/assignments/2025/assignments-09.csv:15 people/people-13.csv:34)},
    {"datajoin-sensor-breach-count", "count in digits",
     "the two nonzero offset records and the threshold change", "152",
     ~w(calibration/offsets.csv:2 calibration/offsets.csv:3 thresholds/changes.csv:2)},
    {"depslarge-lock-profile-pin", "version/filepath",
     "the profile's lock directory setting and cipherbox lock row",
     "3.2.1/locks/hardened/worker.lock",
     ~w(build/profiles/release.env:2 locks/hardened/worker.lock:2)},
    {"depslarge-image-tool-version", "version",
     "the generator invocation and underlying version pin", "2.3.1",
     ~w(build/image.sh:5 manifests/toolchain.manifest:2)},
    {"depslarge-transitive-source", "direct_dependency/version",
     "the three lock rows tracing the dependency", "ledgercore/0.9.4",
     ~w(locks/p2/ledger.lock:2 locks/p2/ledger.lock:4 locks/p2/ledger.lock:5)},
    {"depslarge-include-path-vendor", "include directory",
     "the controlling include directive and variable assignment", "forks/hashfold-lite/include",
     ~w(build/rules.build:5 build/overrides.mk:2)},
    {"docslarge-rate-limit-reset-header", "header/unit (write out the plural unit)",
     "the header name assignment and middleware calculation", "X-Quota-Reset/milliseconds",
     ~w(config/headers.conf:7 src/http/middleware/ratelimit.py:130)},
    {"docslarge-webhook-signature-algo", "lowercase hash name without punctuation",
     "the controlling profile setting and executable signing line", "sha512",
     ~w(config/settings.conf:20 src/webhooks/signers/v2.py:139)},
    {"docslarge-default-page-size", "page size in digits", "the two active configuration values",
     "25", ~w(config/api.conf:2 config/limits.conf:2)},
    {"docslarge-cli-exit-partial", "exit code in digits",
     "the active exit table setting and partial result mapping", "4",
     ~w(config/cli.conf:3 src/cli/tables/strict.py:1)}
  ]

  @spec cases(variant :: non_neg_integer()) :: [map()]
  def cases(variant) when variant in [0, 1, 2] do
    repo = System.get_env("LEMIEUX_EXTENSION_BASE") || Path.expand("../../../../../..", __DIR__)
    root = Path.join(repo, "eval/corpus/investigators-v2")
    manifest = root |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()

    cases = if variant == 2, do: @additional, else: @cases

    for {id, format, targets, answer, refs} <- cases do
      task = Enum.find(manifest["tasks"], &(&1["id"] == id))
      dir = Path.join([root, "repos", id])

      files =
        for path <- Path.wildcard(Path.join(dir, "**/*")),
            File.lstat!(path).type == :regular,
            Path.basename(path) != "check.sh",
            into: %{},
            do: {Path.relative_to(path, dir), File.read!(path)}

      paths = if variant == 2, do: "the requested\npath form", else: "relative\npaths"

      prompt = """
      #{task["prompt"]}
      You have at most twelve turns. Use read at least once. Return only one JSON object
      with two keys. Put #{format} as a single string under "answer", using #{paths} without ./ and no extra prose. Under "sources", list #{length(refs)} unique
      strings of the form path:line citing #{targets}. Cite only lines retrieved
      with read or grep. Use the line containing the fact, not a neighboring line.
      """

      prompt =
        if variant in [1, 2] and String.contains?(format, "/") do
          prompt <>
            "Separate the two answer parts with a single literal slash, with no spaces or extra units.\n"
        else
          prompt
        end

      Fixtures.task(id, "corpus", prompt, answer, files)
      |> Map.merge(%{variant: variant, refs: refs, cap: 12})
    end
  end

  @spec grade(fixture :: map(), text :: String.t(), results :: list()) :: map() | nil
  def grade(%{refs: [_ | _]} = f, text, results) do
    {exact, facts, sources} =
      case JSON.decode(String.trim(text)) do
        {:ok, %{"answer" => answer, "sources" => refs} = response} when map_size(response) == 2 ->
          {answer === f.answer, compatible?(answer, f.answer),
           is_list(refs) and Enum.sort(refs) == Enum.sort(f.refs)}

        _ ->
          {false, false, false}
      end

    seen = Enum.count(f.refs, &seen?(&1, f.files, results))

    %{
      "exact" => exact,
      "facts" => facts,
      "sources" => sources,
      "seen" => seen,
      "required" => length(f.refs)
    }
  end

  def grade(_, _, _), do: nil

  # The first block used an underspecified separator. Preserve exact-match
  # results alongside a second, closed list of equivalent spellings. No
  # partial matches, neighboring values, extra prose or extra sources.
  defp compatible?(answer, answer), do: true

  defp compatible?(answer, expected) when is_binary(answer) do
    case String.split(expected, "/", parts: 2) do
      [a, b] ->
        prefixes = if a =~ ~r/\A\d+\z/, do: [a, a <> " ms", a <> "ms"], else: [a]
        answer in for left <- prefixes, sep <- ["/", " / ", ", ", " "], do: left <> sep <> b

      _ ->
        false
    end
  end

  defp compatible?(_, _), do: false

  defp seen?(ref, files, results) do
    [path, n] = String.split(ref, ":")

    line =
      files |> Map.fetch!(path) |> String.split("\n") |> Enum.fetch!(String.to_integer(n) - 1)

    Enum.any?(results, fn %{payload: p} ->
      case p["name"] do
        "read" ->
          p["arguments"]["path"] == path and
            "#{n}\t#{line}" in String.split(p["output"], "\n")

        "grep" ->
          Enum.any?(
            String.split(p["output"], "\n"),
            &(&1 in ["#{ref}:#{line}", "#{path}-#{n}-#{line}"])
          )

        _ ->
          false
      end
    end)
  end
end
