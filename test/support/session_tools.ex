# Diagnostic.internal_crash?/1 recognizes the Lemieux namespace in Echo's stack trace.
defmodule Lemieux.Test.SessionTools do
  @moduledoc false

  defmodule Echo do
    @moduledoc false
    @behaviour Lemieux.Tool

    @impl Lemieux.Tool
    def name, do: "echo"
    @impl Lemieux.Tool
    def description, do: "Echoes what it is given."
    @impl Lemieux.Tool
    def schema, do: %{"type" => "object", "properties" => %{"say" => %{"type" => "string"}}}

    @impl Lemieux.Tool
    def run(%{"say" => "boom"}, _context), do: raise("the tool exploded")
    def run(%{"say" => "no"}, _context), do: {:error, "refused to say no"}
    def run(%{"say" => say}, _context), do: {:ok, "echo: #{say}"}
  end

  defmodule Remote do
    @moduledoc false
    @behaviour Lemieux.Tool
    alias Lemieux.Tool.Receipt

    @impl Lemieux.Tool
    def name, do: "remote"
    @impl Lemieux.Tool
    def description, do: "Sends something that cannot be unsent."
    @impl Lemieux.Tool
    def schema, do: %{"type" => "object", "properties" => %{"do" => %{"type" => "string"}}}
    @impl Lemieux.Tool
    def metadata, do: %{"effects" => %{"class" => "external"}}

    @impl Lemieux.Tool
    def run(%{"do" => "crash"}, _context), do: raise("the wire dropped")

    def run(%{"do" => "receipt then crash"}, context) do
      :ok = Receipt.record(context, %{"id" => "msg_123"})
      raise("lost after sending")
    end

    def run(%{"do" => "receipt"}, context) do
      :ok = Receipt.record(context, %{"id" => "msg_123"})
      {:ok, "sent"}
    end

    def run(%{"do" => "hang"}, _context), do: receive(do: (:stop -> :ok))
  end

  defmodule Stuck do
    @moduledoc false

    @behaviour Lemieux.Tool

    @impl Lemieux.Tool
    def name, do: "stuck"
    @impl Lemieux.Tool
    def description, do: "Refuses, identically, forever."
    @impl Lemieux.Tool
    def schema, do: %{"type" => "object", "properties" => %{}}

    @impl Lemieux.Tool
    def run(_args, _context), do: {:error, "permission denied"}
  end
end
