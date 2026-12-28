defmodule LemieuxTest.Paths do
  @moduledoc false

  @doc "Creates a directory with any missing parents and returns its path."
  @spec directory!(root :: Path.t(), name :: Path.t()) :: Path.t()
  def directory!(root, name) do
    path = Path.join(root, name)
    File.mkdir_p!(path)
    path
  end

  @doc "Requires an existing parent and a new directory."
  @spec new_directory!(root :: Path.t(), name :: Path.t()) :: Path.t()
  def new_directory!(root, name) do
    path = Path.join(root, name)
    File.mkdir!(path)
    path
  end

  @doc "Creates an empty .git marker for root discovery without initializing a repository."
  @spec git_root!(root :: Path.t(), name :: Path.t()) :: Path.t()
  def git_root!(root, name) do
    path = Path.join(root, name)
    directory!(path, ".git")
    path
  end

  @doc "Writes in an existing directory and returns the path."
  @spec file!(root :: Path.t(), name :: Path.t(), contents :: iodata()) :: Path.t()
  def file!(root, name, contents) do
    path = Path.join(root, name)
    File.write!(path, contents)
    path
  end

  @doc "Writes a workspace fixture, creating any missing parents."
  @spec write(root :: Path.t(), relative :: Path.t(), contents :: iodata()) :: Path.t()
  def write(root, relative, contents) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end

  @spec private_file!(root :: Path.t(), name :: Path.t(), contents :: iodata()) :: Path.t()
  def private_file!(root, name, contents) do
    path = file!(root, name, contents)
    File.chmod!(path, 0o600)
    path
  end

  @spec write_config(root :: Path.t(), settings :: term()) :: Path.t()
  def write_config(root, settings), do: private_file!(root, "config.json", JSON.encode!(settings))
end
