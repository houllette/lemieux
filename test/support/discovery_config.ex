defmodule LemieuxTest.DiscoveryConfig do
  @moduledoc false

  # Mix evaluates the file in the caller. Keep scripted provider closures and
  # the test's request log local to that process, even on parallel test runs.
  @spec write(directory :: Path.t(), config :: keyword()) :: Path.t()
  def write(directory, config) do
    path = Path.join(directory, "scripted.exs")
    Process.put({__MODULE__, path}, config)

    File.write!(
      path,
      "Process.get({#{inspect(__MODULE__)}, __ENV__.file}) || raise \"missing scripted fixture\"\n"
    )

    path
  end
end
