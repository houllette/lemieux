# See docs/a2a.md for installation and the pinned TCK revision.
Code.require_file("a2a_fixture.exs", __DIR__)

case Lemieux.A2AFixture.run(System.argv()) do
  0 -> :ok
  status -> System.stop(status)
end
