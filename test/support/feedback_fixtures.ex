defmodule LemieuxTest.FeedbackFixtures do
  @moduledoc false

  @spec provenance(extra :: map()) :: map()
  def provenance(extra \\ %{"entry_id" => "entry"}) do
    Map.merge(
      %{
        "host" => "standalone",
        "tenant_id" => "local",
        "project_id" => "project",
        "session_id" => "session"
      },
      extra
    )
  end
end
