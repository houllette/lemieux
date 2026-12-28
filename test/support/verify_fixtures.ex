defmodule LemieuxTest.VerifyFixtures do
  @moduledoc false

  alias Lemieux.Entry
  alias Lemieux.Extensions.Verify
  alias Lemieux.Providers.Scripted
  alias Lemieux.Session

  @spec start_verify(ctx :: map(), script :: list(), harness :: Lemieux.Harness.t()) ::
          {pid(), Lemieux.Provider.t()}
  def start_verify(ctx, script, harness) do
    LemieuxTest.SessionFixtures.start_session(ctx, script,
      model: "test:verify",
      cwd: ctx.cwd,
      harness: harness
    )
  end

  @spec messages(session :: pid()) :: [String.t()]
  def messages(session) do
    %{entries: entries} = Session.snapshot(session)

    for %Entry{type: :user, payload: %{"text" => text}} <- entries,
        String.starts_with?(text, Verify.marker()),
        do: text
  end

  @spec edit_then(text :: String.t()) :: [Scripted.turn()]
  def edit_then(text), do: [write_call(), Scripted.complete(text)]

  @spec write_call() :: Scripted.turn()
  def write_call,
    do: Scripted.tool_call("w1", "write", %{"path" => "notes.txt", "content" => "hello\n"})
end
