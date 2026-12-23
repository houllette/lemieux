defmodule Lemieux.StoreHostContractTest do
  use ExUnit.Case, async: true

  test "a host only needs the supported required callbacks" do
    module = Lemieux.Store
    callbacks = module.behaviour_info(:callbacks) -- module.behaviour_info(:optional_callbacks)
    assert Enum.sort(callbacks) == [append: 3, list_sessions: 1, read: 2]
  end
end

if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.Lemieux.StoreTest do
    use Plumbline.APICase, async: true

    public_api Lemieux.Store do
      @type session_id() :: String.t()
      @type t() :: {module(), state :: term()}
      @spec append(store :: t(), session_id :: session_id(), entries :: [Lemieux.Entry.t()]) ::
              :ok | {:error, term()}
      @spec list_sessions(store :: t()) :: {:ok, [session_id()]} | {:error, term()}
      @spec lock(store :: t(), session_id :: session_id()) ::
              {:ok, term()} | {:error, {:locked, map()} | term()}
      @spec read(store :: t(), session_id :: session_id()) ::
              {:ok, [Lemieux.Entry.t()]} | {:error, term()}
      @spec unlock(store :: t(), session_id :: session_id(), lock :: term()) :: :ok
      @callback append(
                  state :: term(),
                  session_id :: session_id(),
                  entries :: [Lemieux.Entry.t()]
                ) ::
                  :ok | {:error, term()}
      @callback list_sessions(state :: term()) :: {:ok, [session_id()]} | {:error, term()}
      @callback lock(state :: term(), session_id :: session_id()) ::
                  {:ok, lock :: term()} | {:error, {:locked, map()} | term()}
      @optional_callbacks lock: 2
      @callback read(state :: term(), session_id :: session_id()) ::
                  {:ok, [Lemieux.Entry.t()]} | {:error, term()}
      @callback unlock(state :: term(), session_id :: session_id(), lock :: term()) :: :ok
      @optional_callbacks unlock: 3
    end
  end
end
