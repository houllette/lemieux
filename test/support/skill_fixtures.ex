defmodule LemieuxTest.SkillFixtures do
  @moduledoc false

  @spec skill(
          root :: Path.t(),
          name :: String.t(),
          description :: String.t(),
          extra :: String.t()
        ) :: Path.t()
  def skill(root, name, description, extra \\ "") do
    directory = Path.join(root, name)

    LemieuxTest.Paths.write(
      directory,
      "SKILL.md",
      "---\nname: #{name}\ndescription: #{description}\n#{extra}---\nBody"
    )

    directory
  end

  @spec link(target :: Path.t(), path :: Path.t()) :: :ok
  def link(target, path) do
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(target, path)
  end
end
