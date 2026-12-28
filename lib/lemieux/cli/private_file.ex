defmodule Lemieux.CLI.PrivateFile do
  @moduledoc false

  @doc "Creates a single private directory, leaving existing paths untouched."
  @spec mkdir(directory :: Path.t()) :: :ok | {:error, File.posix()}
  def mkdir(directory) do
    case File.mkdir(directory) do
      :ok -> File.chmod(directory, 0o700)
      {:error, :eexist} -> :ok
      error -> error
    end
  end

  # Erlang cannot set the mode at creation. Under a typical umask, writing
  # before chmod briefly exposed saved keys to other users. Keep the file
  # empty until private and write through the descriptor that created it.
  @doc "Replaces a private file atomically within its existing directory."
  @spec replace(path :: Path.t(), contents :: binary()) :: :ok | {:error, term()}
  def replace(path, contents) do
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, device} <- File.open(temporary, [:write, :exclusive, :binary]) do
      try do
        written = with :ok <- File.chmod(temporary, 0o600), do: IO.binwrite(device, contents)
        closed = File.close(device)

        with :ok <- written, :ok <- closed, do: File.rename(temporary, path)
      after
        File.rm(temporary)
      end
    end
  end
end
