[
  %Plumbline.Standard.Requirement{
    id: "transcript.compatibility",
    boundary: "Lemieux.Store.read/2",
    must: "Restore an ordered history or return a readable error with the transcript intact.",
    cases: %{
      "reopen" => "Reopening after two appends returns both entries in order.",
      "unknown" => "A complete record of an unknown schema is refused without changing the file."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "transcript.ownership",
    boundary: "Lemieux.Store.JSONL.lock/2",
    must: "Keep one live writer across session opens.",
    cases: %{
      "active" => "A reader opening the same session recognizes a live writer's lock.",
      "successor" => "A delayed unlock cannot remove a later writer's claim."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "tools.approval",
    boundary: "Lemieux.Session.resolve_tool/3",
    must: "A host can withhold execution until it makes a decision.",
    cases: %{
      "deny" => "A denied tool has no side effects.",
      "allow" => "A single approval runs the tool exactly once."
    }
  }
]
