defmodule LemieuxTest.GlobalState do
  @moduledoc "Restores VM-wide settings changed by synchronous tests."

  @spec preserve_env(names :: [String.t()]) :: :ok
  def preserve_env(names) do
    saved = Map.new(names, &{&1, System.get_env(&1)})

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  @spec clear_env(names :: [String.t()]) :: :ok
  def clear_env(names) do
    preserve_env(names)
    Enum.each(names, &System.delete_env/1)
  end

  @spec restore_handlers(handlers :: [map()], extra_ids :: [atom()]) :: :ok
  def restore_handlers(handlers, extra_ids \\ []) do
    for id <- [:lmx_file, :lmx_stderr | extra_ids], do: :logger.remove_handler(id)

    Enum.each(handlers, fn %{id: id} = config ->
      _ = :logger.remove_handler(id)
      :ok = :logger.add_handler(id, config.module, config)
    end)
  end
end
