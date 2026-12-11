# Compare sets of covered lines independently of execution counts and HTML.
[directory, output] = System.argv()
config = Mix.Project.config() |> Keyword.fetch!(:test_coverage)
ignored = Keyword.fetch!(config, :ignore_modules)
exports = Path.wildcard(Path.join(directory, "*.coverdata"))
if exports == [], do: Mix.raise("No coverage exports in #{directory}")

Mix.ensure_application!(:tools)
:cover.local_only()

for export <- exports do
  :ok = :cover.import(String.to_charlist(export))
end

modules =
  Enum.reject(:cover.imported_modules(), fn module ->
    Enum.any?(ignored, fn
      %Regex{} = regex -> Regex.match?(regex, inspect(module))
      name -> name == module
    end)
  end)

{:result, lines, []} = :cover.analyse(modules, :coverage, :line)

inventory =
  lines
  |> Enum.group_by(fn {{module, _line}, _counts} -> inspect(module) end, fn
    {{_module, line}, {covered, _uncovered}} -> [line, covered > 0]
  end)
  |> Map.new(fn {module, module_lines} -> {module, Enum.sort(module_lines)} end)

File.write!(output, JSON.encode!(inventory))
