[
  plugins: [
    {Plumbline.Plugins.TestSuite,
     minimum: %{
       "test/lemieux/boundary_test.exs" => 2,
       "test/lemieux/supervisor_test.exs" => 10,
       "test/lemieux/approval_test.exs" => 16,
       "test/lemieux/scoped_approval_test.exs" => 10,
       "test/lemieux/resume_test.exs" => 9
     }}
  ],
  coverage: [threshold: 90],
  api: [enabled: true, required: ~w(Lemieux.Store Lemieux.Extension Lemieux.Provider)],
  obligations: [
    enabled: true,
    required: ~w(transcript.compatibility transcript.ownership tools.approval)
  ]
]
