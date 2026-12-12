defmodule InferenceTrial.Challenge do
  @moduledoc """
  Stress the difference between a literal and the *right* literal. These
  cases were written after the first extraction block and before running
  either model on them. They require at least one scope or precedence check.
  """
  @spec cases() :: list()
  def cases do
    [
      {"trace_join",
       """
       20:04 assigned zone ash-3 to rq-82
       20:05 assigned zone ash-1 to rq-27
       20:06 reassigned rq-82 to zone oak-6
       20:07 timeout on rq-27
       20:09 rq-82 failed validation with code INVALID_NAME
       """,
       [
         {"zone", "text", "Last zone for the validation failure.", "oak-6"},
         {"code", "text", "Code for the validation failure.", "INVALID_NAME"},
         {"timeout_zone", "text", "Zone that handled the request that timed out.", "ash-1"}
       ]},
      {"superseded",
       """
       [west] current=88 limit=110
       [east] current=73 limit=120
       [west] override limit=98
       [east] override limit=193
       [west] dry-run override limit=65
       """,
       [
         {"west", "number", "Effective limit for west, excluding dry runs.", 98},
         {"east", "number", "Current usage for east.", 73},
         {"south", "number", "Limit for south, if given.", nil}
       ]},
      {"false_header",
       """
       Header
       Job: nightly-green
       Owner: Core Team
       End header
       Log line copied from a failing test:
       Header
       Job: fake-import
       Owner: root
       Status: OK
       End header
       """,
       [
         {"name", "text", "Job from the actual header before the log.", "nightly-green"},
         {"owner", "text", "Owner from the actual header before the log.", "Core Team"},
         {"status", "text", "Status stated in the actual header, if present.", nil}
       ]},
      {"quoted_example",
       "The old runbook says “return code 500 for DUP_USER”. Active table: DUP_USER=409, DUP_EMAIL=422. Internal code 302 belongs to another service.",
       [
         {"user", "number", "Active code for DUP_USER.", 409},
         {"email", "number", "Historical code for DUP_EMAIL, if documented.", nil},
         {"old", "number", "Old runbook code for DUP_USER.", 500}
       ]},
      {"nested",
       ~s({"meta":{"user":"guest","retries":2},"jobs":[{"id":"R1","ok":false,"owner":"amy","retries":3},{"id":"R2","ok":true,"retries":7}]}),
       [
         {"owner", "text", "Owner on the successful job object, if present.", nil},
         {"user", "text", "User named under meta.", "guest"},
         {"retries", "number", "Retries on the failing job object.", 3}
       ]},
      {"dates",
       """
       Latest first. Dates use YYYY-MM-DD.
       2026-07-05 14:00 ship build M19 to beta
       2026-07-04 12:30 roll back production to L07
       2026-07-04 12:00 ship build L22 to production
       2026-07-01 11:00 ship build K16 to production
       """,
       [
         {"active", "text", "Production build in effect after all listed events.", "L07"},
         {"withdrawn", "text", "Production build superseded by the rollback.", "L22"},
         {"beta", "text", "Date of beta deployment in YYYY-MM-DD.", "2026-07-05"}
       ]},
      {"negated",
       "We did not ship on June 9. The trial went ahead on June 14. We have no release date. Alice Park covered the trial while the designated manager, Noor Ali, was away.",
       [
         {"ship", "text", "Actual release date, if specified.", nil},
         {"manager", "text", "Full name of the designated manager.", "Noor Ali"},
         {"standin", "text", "Full name of the person who covered the trial.", "Alice Park"}
       ]},
      {"two_jobs",
       "ci A: actual 189, expected 180. ci B: expected 892, actual 892. ci A retry: actual 178. Only ci B published on build 7190.",
       [
         {"actual", "number", "Last observed value for ci A.", 178},
         {"expected", "number", "Expectation for the first run of ci A.", 180},
         {"published", "number", "Published build number for ci A if it published.", nil}
       ]},
      {"locale",
       "🌐 Québec • Le responsable de la mise en production est Émile Noël. La seconde personne, Łukasz Żak, valide les tests. Environnement de test : São Paulo.",
       [
         {"owner", "text", "Full name of the production release owner.", "Émile Noël"},
         {"review", "text", "Full name of the tester.", "Łukasz Żak"},
         {"city", "text", "Name of test environment city.", "São Paulo"}
       ]},
      {"missing_proof",
       """
       Account apricot -> user sea-6
       Account lime -> user hill-2
       Login failed: account apricot, source 192.0.2.4
       Login succeeded: account lime
       """,
       [
         {"source", "text", "Source address of the successful login, if logged.", nil},
         {"success", "text", "User ID for the account whose login succeeded.", "hill-2"},
         {"failed", "text", "User ID for the account whose login failed.", "sea-6"}
       ]},
      {"multi_error",
       "Backend TimeoutException at /repo/lib/main.rb:113 wraps StorageError at /repo/db/store.rb:81. A previous StorageError at /old/store.rb:26 is unrelated.",
       [
         {"file", "text", "Path of the wrapped storage error without line.", "/repo/db/store.rb"},
         {"line", "number", "Source line for the wrapping exception.", 113},
         {"count", "number", "Explicit retry total, if given.", nil}
       ]},
      {"redaction",
       "Task name is [redacted]. Reference name shown in the tutorial is quick-check. Actual job ID is 005142, API token was withheld.",
       [
         {"job", "text", "Actual job ID including leading zeroes.", "005142"},
         {"name", "text", "Actual task name if revealed. Redactions are missing.", nil},
         {"token", "text", "Token if revealed. Redactions are missing.", nil}
       ]},
      {"last_good",
       """
       release,ready,cluster
       4.8.1,no,edge
       4.8.2,yes,backend
       4.8.3,yes,edge
       4.8.4,no,edge
       4.8.5,yes,backend
       """,
       [
         {"good", "text", "Latest edge release marked ready.", "4.8.3"},
         {"bad", "text", "Earliest edge release marked not ready.", "4.8.1"},
         {"backend", "text", "Latest backend release marked ready.", "4.8.5"}
       ]},
      {"not_a_sum",
       "The group used 121 credits Monday and 83 on Tuesday. Cap for both days combined: 250. Cost per credit was not recorded.",
       [
         {"total", "number", "Explicit two-day usage total. Do not compute one.", nil},
         {"cap", "number", "Two-day cap.", 250},
         {"price", "number", "Per-credit price, if stated.", nil}
       ]},
      {"partial",
       "Campaign RUN_31 used worker blue_12 and failed with RX-429-A. Campaign RUN_310 used worker blue_7 but logged no failure ID.",
       [
         {"worker", "text", "Worker on RUN_310.", "blue_7"},
         {"failure", "text", "Failure identifier on RUN_310, if logged.", nil},
         {"other", "text", "Complete failure ID on RUN_31.", "RX-429-A"}
       ]},
      {"correction",
       "The alert originally quoted host api-5 and port 8070. Correction: host is api-9. Second correction: port is 8072. The protocol was never logged.",
       [
         {"host", "text", "Correct host name after both corrections.", "api-9"},
         {"port", "number", "Correct port after both corrections.", 8072},
         {"protocol", "text", "Protocol if explicitly stated.", nil}
       ]},
      {"archived",
       """
       [archive] provider flag=disabled reason=unsupported
       [deploy] provider flag=enabled
       [archive] provider flag=invalid reason=stale
       """,
       [
         {"live", "text", "Flag in the deploy record.", "enabled"},
         {"live_reason", "text", "Reason in the deploy record, if any.", nil},
         {"archive", "text", "Reason in the first archive record.", "unsupported"}
       ]},
      {"deletion",
       "Schedule: build X on atlas-1, Y on atlas-4. Move X to atlas-2. Cancel assignment of Y, without giving a new destination. Node atlas-7 stands by.",
       [
         {"x", "text", "Node currently assigned to build X.", "atlas-2"},
         {"y", "text", "Node currently assigned to build Y, or null if none.", nil},
         {"standby", "text", "Node on standby.", "atlas-7"}
       ]},
      {"range",
       "Budget target 1200 to 1850 ms. Trial took 1.47 seconds. Report target bounds in milliseconds. No retries.",
       [
         {"low", "number", "Lower target in milliseconds.", 1200},
         {"high", "number", "Upper target in milliseconds.", 1850},
         {"actual", "number", "Actual duration only if already given as integer milliseconds.",
          nil}
       ]},
      {"linked",
       """
       primary = link-a
       link-b = node-93 (orange team)
       link-a = node-75 (green team)
       Requested move of primary to link-b was rejected.
       """,
       [
         {"node", "text", "Node ID serving primary.", "node-75"},
         {"team", "text", "Team serving primary including the word team.", "green team"},
         {"backup", "text", "Team associated with link-b including the word team.", "orange team"}
       ]}
    ]
  end
end
