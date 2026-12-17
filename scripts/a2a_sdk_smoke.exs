# MIX_ENV=test LMX_CONFIG=none mise exec -- mix run scripts/a2a_sdk_smoke.exs /path/to/venv/bin/python
Code.require_file("a2a_fixture.exs", __DIR__)
[python] = System.argv()
0 = Lemieux.A2AFixture.run([python, :sdk])
