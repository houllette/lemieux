# Used by "mix format"
[
  # The consumer is a separate Mix project. Formatting its downloaded
  # dependencies rewrote vendored files and added their .formatter.exs files
  # to Plumbline's policy after the first package check.
  excludes: ["test/package_consumer/{deps,_build}/**/*.{ex,exs}"],
  inputs: [
    "{mix,.formatter,.credo,.plumbline,.reach}.exs",
    "{config,lib,test}/**/*.{ex,exs}",
    # Runnable examples and helper scripts are read as documentation, so they
    # keep the house style too; three had drifted out of it unnoticed. Each
    # project under examples/extensions formats itself.
    "examples/*.exs",
    "examples/agents/*.exs",
    "examples/agents/*/*.exs",
    "examples/{discovery,experiments}/*.exs",
    "scripts/**/*.exs"
  ]
]
