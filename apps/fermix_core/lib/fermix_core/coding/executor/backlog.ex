defmodule FermixCore.Coding.Executor.Backlog do
  @moduledoc """
  A session's question about its project's list, on its way to the home that
  keeps the list. On the home's own computer it is answered there and then. On
  a linked one the question waits here, in `Coding.Registry`, for the home's
  standing watch to take it (`Executor.Sync`), and the home answers with a
  message of its own. A computer has no way to ask its home by itself.

  A question waits only while its caller does. The home answers each by its ID
  and does what it asks once, however often a watch brings it.
  """
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Home.Backlog

  @wait_ms 10_000
  # The questions one watch answer carries. The rest go with the next.
  @carried 8
  @answer_bytes 65_536

  @doc "The most questions one watch answer carries."
  @spec carried() :: pos_integer()
  def carried, do: @carried

  @doc """
  Asks the home `ask`, as `Coding.Home.Backlog` takes one, and waits for its answer: the text
  the session's agent reads, and whether it says that nothing was done.
  """
  @spec ask(map(), %{String.t() => term()}) ::
          {:ok, {String.t(), boolean()}} | {:error, :home_silent}
  def ask(%{repo: _} = scope, %{} = ask), do: {:ok, Backlog.answer(scope, ask)}

  def ask(%{opts: opts} = scope, %{"id" => id} = ask) do
    registry = registry(opts)
    {:ok, _} = Registry.register(registry, waiting_key(scope), ask)
    {:ok, _} = Registry.register(registry, {:backlog_ask, id}, nil)
    :ok = Activity.announce(scope, {:coding_backlog, scope.executor_id})

    receive do
      {:coding_backlog_answer, ^id, text, failed?} -> {:ok, {text, failed?}}
    after
      Keyword.get(opts, :backlog_wait_ms, @wait_ms) -> {:error, :home_silent}
    end
  after
    :ok = Registry.unregister(registry(scope.opts), waiting_key(scope))
    :ok = Registry.unregister(registry(scope.opts), {:backlog_ask, ask["id"]})
  end

  @doc "The questions that wait for the home of `scope`, as a watch's answer carries them."
  @spec waiting(map()) :: [map()]
  def waiting(%{opts: opts} = scope) do
    for {_pid, ask} <- Enum.take(Registry.lookup(registry(opts), waiting_key(scope)), @carried),
        do: %{kind: "backlog", ask: ask}
  end

  @doc "The home's answer to one question, for the caller that still waits for it."
  @spec answered(map(), String.t(), String.t(), boolean()) :: boolean()
  def answered(%{opts: opts}, id, text, failed?) do
    waiting = Registry.lookup(registry(opts), {:backlog_ask, id})
    Enum.each(waiting, fn {pid, _} -> send(pid, {:coding_backlog_answer, id, text, failed?}) end)
    waiting != []
  end

  @doc "Whether an answer has the shape the home gives one."
  @spec answer?(term(), term(), term()) :: boolean()
  def answer?(id, text, failed?),
    do:
      is_binary(id) and byte_size(id) in 1..128 and is_binary(text) and
        byte_size(text) <= @answer_bytes and is_boolean(failed?)

  defp waiting_key(scope), do: {:backlog, scope.home, scope.owner}
  defp registry(opts), do: Keyword.get(opts, :registry, FermixCore.Coding.Registry)
end
