defmodule FermixCore.Coding.Executor.CodexHolds do
  @moduledoc """
  Which Codex threads a process on this computer has open. Codex locks one file
  for each thread it has loaded (`FermixCore.Coding.Executor.LockFiles`) and refuses
  every other writer meanwhile, so a lock says that a thread is held, and not whether
  anyone works in it. A Codex that keeps no such files shows no holds.
  """

  alias FermixCore.Coding.Executor.LockFiles

  @folder "thread-writer-locks"

  @doc """
  The threads held in the Codex home `dir`, each with its lock file's time, and
  why any other thread's could not be looked at (`LockFiles.held/1`).
  """
  @spec held(Path.t()) ::
          {:ok, %{String.t() => integer()}, %{String.t() => term()}} | {:error, term()}
  def held(dir) when is_binary(dir) and dir != "", do: LockFiles.held(Path.join(dir, @folder))
end
