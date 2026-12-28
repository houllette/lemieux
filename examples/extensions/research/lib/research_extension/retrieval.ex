defmodule ResearchExtension.Retrieval do
  @moduledoc false

  alias Lemieux.Tool
  alias Lemieux.Tools

  @spec call(tool :: Tool.t(), id :: String.t(), arguments :: map(), config :: map()) ::
          Tools.result()
  def call(tool, id, arguments, config) do
    call = %{id: id, name: Tool.name(tool), arguments: arguments}

    Tools.run([tool], config.hooks, call, %{
      cwd: config.cwd,
      session_id: "research-pipeline",
      call_id: id,
      tool_output_bytes: config.fetch.max_text_chars * 4 + 8_192
    })
  end

  @spec page(url :: String.t(), receipt :: Tools.result()) :: ResearchExtension.Pipeline.page()
  def page(url, %{output: text, structured_content: content}) do
    %{
      url: url,
      final_url: content["url"],
      bytes: content["bytes"],
      truncated?: content["truncated"] == true,
      text: text
    }
  end
end
