defmodule LemieuxTest.CodexFixture do
  @moduledoc false

  @spec save(
          path :: Path.t(),
          account :: String.t(),
          expires :: integer(),
          refresh :: String.t() | nil
        ) ::
          {Path.t(), binary(), String.t()}
  def save(path, account, expires, refresh \\ nil) do
    token =
      "header." <>
        Base.url_encode64(JSON.encode!(%{"exp" => expires}), padding: false) <> ".signature"

    tokens = %{"access_token" => token, "account_id" => account}
    tokens = if refresh, do: Map.put(tokens, "refresh_token", refresh), else: tokens
    body = JSON.encode!(%{"tokens" => tokens})
    File.write!(path, body)
    {path, body, token}
  end
end
