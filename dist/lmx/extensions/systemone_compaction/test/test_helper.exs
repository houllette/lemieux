System.put_env("LMX_CONFIG", "none")

# The live check against a System One server on this machine runs only when
# one is named; see test/systemone_compaction/local_server_test.exs.
exclude = if System.get_env("LOCAL_SYSTEM_ONE_URL"), do: [], else: [:local_system_one]
# Initialize the local model catalog once, outside tests which compare the
# elapsed time of a fixture request to a forecast.
{:ok, _} = ReqLLM.model("typesafe:jev-latest")
ExUnit.start(exclude: exclude, assert_receive_timeout: 5_000)

# Exercise the same injected Req adapter in the library and in the bundled host.
Code.require_file("../../../../../test/support/system_one.ex", __DIR__)
