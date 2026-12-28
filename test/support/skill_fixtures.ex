defmodule LemieuxTest.SkillFixtures do
  @moduledoc false

  alias Lemieux.Extensions.Workspace.SkillTool

  @spec skill(
          root :: Path.t(),
          name :: String.t(),
          description :: String.t(),
          extra :: String.t()
        ) :: Path.t()
  def skill(root, name, description, extra \\ "") do
    root |> write_skill(name, description, "Body", extra) |> Path.dirname()
  end

  @spec write_skill(
          root :: Path.t(),
          name :: String.t(),
          description :: String.t(),
          body :: String.t(),
          extra :: String.t()
        ) :: Path.t()
  def write_skill(root, name, description, body, extra \\ "") do
    LemieuxTest.Paths.write(
      Path.join(root, name),
      "SKILL.md",
      "---\nname: #{name}\ndescription: #{description}\n#{extra}---\n#{body}"
    )
  end

  @spec link(target :: Path.t(), path :: Path.t()) :: :ok
  def link(target, path) do
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(target, path)
  end

  @spec run(tool :: SkillTool.t(), arguments :: map(), context :: map()) ::
          {:ok, binary()} | {:error, term()}
  def run(tool, arguments, context) do
    SkillTool.run(
      tool,
      arguments,
      Map.put_new(context, :environment, Lemieux.Environment.local())
    )
  end
end
