defmodule LemieuxTest.Beam do
  @moduledoc false

  # Coverage makes :code.which/1 return :cover_compiled. Inspect the original
  # BEAM so instrumentation cannot change the imports or the abstract code.
  @spec chunk!(module :: module(), name :: :imports | :abstract_code) :: term()
  def chunk!(module, name) do
    path = :lemieux |> Application.app_dir("ebin/#{module}.beam") |> String.to_charlist()
    {:ok, {^module, [{^name, chunk}]}} = :beam_lib.chunks(path, [name])
    chunk
  end

  @spec called_modules(module :: module()) :: [module()]
  def called_modules(module) do
    module |> chunk!(:imports) |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
  end
end
