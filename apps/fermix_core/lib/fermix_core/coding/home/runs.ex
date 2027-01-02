defmodule FermixCore.Coding.Home.Runs do
  @moduledoc """
  The home's own run as a caller of Code: what a chat or a job asked for, done as a turn of a
  session on the home's own computer. A run can start a session, go on in one its lineage
  started, stop its own turn and ask what became of its start. One that a chat started can also
  read what waits for an answer in its own turn, and pass on its owner's: yes for this once, or
  no. Everything else Code can do is refused to it where every request comes in
  (`Coding.Executor.call/2`).

  Nothing else makes a run's scope. Its `run` says whose it is (`Protocol.is_run/1`), and it
  has nothing of an app's: no device or pairing, whose grants are for what an owner does by
  hand, and no connection or window, which bound how long an app may act and what it is sent.
  The run acts for the owner under the name of its lineage. For how long, the computer that
  works on it says: it admitted the run (`Store.OneShot`), and puts on the scope whether that
  is at work still (`authorized?`, `Executor.OneShot`).

  The home names the computer and hands over the work, with how long it may take (`limit_ms`).
  The computer finds what that names, the folder, the session and the model, and stops a turn
  whose time is over. How a run ended is the store's to say (`{:read, id}`), and a sentence for
  the reason of a refusal is `Protocol.refusal/1`'s.

  A linked computer has no such way in.
  """

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Store.OneShot

  @typedoc "A run as the home admitted it, of which its ID and its lineage are read (`OneShot.lineage/1`)."
  @type run :: %{required(:id) => String.t(), optional(atom()) => term()}

  @doc "The scope of `run`, in which the home's own computer answers it."
  @spec scope(run(), keyword()) :: {:ok, map()} | {:error, term()}
  def scope(%{id: id} = run, opts) when is_binary(id) and is_list(opts) do
    with {:ok, here} <- Service.own_computer(opts) do
      lineage = OneShot.lineage(run)
      # Where the run came from, for the trace of its turn alone (`Coding.Telemetry.metadata/2`).
      origin = %{kind: run[:origin_kind], session_id: run[:origin_session_id]}
      run = %{id: id, lineage: lineage, origin: origin}
      {:ok, Map.merge(here, %{owner: "main", actor: lineage, run: run})}
    end
  end

  @doc """
  Tell the calling process from now on how the turns of the owner's sessions stand, as each of
  their apps is told: `{:coding_activity, executor_id, task_id, status}`. It says when to read
  how a run stands, and never how one ended.
  """
  @spec listen(run(), keyword()) :: :ok | {:error, term()}
  def listen(run, opts \\ []) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)

    with {:ok, scope} <- scope(run, opts),
         true <- is_pid(Process.whereis(registry)),
         {:ok, _owner} <- Registry.register(registry, {:index, scope.home, scope.owner}, :run) do
      :ok
    else
      false -> {:error, {:store_unavailable, :not_running}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Start a session for `run` with a harness (`agent`) in `folder`, a path, which has to be the
  one the run was admitted on or in that, whether its owner approved it in Code or not. Asked
  again, as after an answer that got lost, it is the same start.
  """
  @spec start(run(), Executor.work(), keyword()) :: {:ok, map()} | {:error, term()}
  def start(run, work, opts \\ []) when is_map(work), do: ask(run, {:start, work}, opts)

  @doc """
  Go on in session `task_id`, which the latest run of this one's lineage left completed and
  its owner has not written in since. Any other is `:resume_not_owned`.
  """
  @spec go_on(run(), Executor.work(), keyword()) :: {:ok, map()} | {:error, term()}
  def go_on(run, work, opts \\ []) when is_map(work), do: ask(run, {:go_on, work}, opts)

  @doc "Stop the turn that is the work of `run`, as its owner can. One that had none is refused."
  @spec stop(run(), keyword()) :: {:ok, map()} | {:error, term()}
  def stop(run, opts \\ []), do: ask(run, :stop, opts)

  @doc """
  What became of the turn `run` asked for, by `start/3` or `go_on/3`. One that left no record
  is void from then on, and answers `:never_started`.
  """
  @spec status(run(), keyword()) :: {:ok, map()} | {:error, term()}
  def status(run, opts \\ []), do: ask(run, :status, opts)

  @doc """
  Whether somebody is there to answer what the harness of `run` asks, by who started it
  (`OneShot.attended?/1`).
  """
  @spec attended?(run()) :: boolean()
  def attended?(%{id: _} = run), do: run |> OneShot.lineage() |> OneShot.attended?()

  @doc """
  What waits for an answer in the turn that is the work of `run`, the oldest first. It is
  `:inactive` once that turn is over or is being stopped.
  """
  @spec requests(run(), keyword()) :: {:ok, [Executor.request()]} | {:error, term()}
  def requests(run, opts \\ []), do: ask(run, :requests, opts)

  @doc """
  Pass on the owner's answer to one of those (`requests/2`), which their chat gave. One that was
  answered meanwhile is `:already_resolved`, and one whose digest is another is
  `:changed_action`, and neither gets an answer.
  """
  @spec answer(run(), Executor.answer(), keyword()) :: {:ok, map()} | {:error, term()}
  def answer(run, %{decision_id: _, digest: _, answer: _} = answer, opts \\ []),
    do: ask(run, {:answer, answer}, opts)

  defp ask(run, asked, opts),
    do: with({:ok, scope} <- scope(run, opts), do: Executor.run(scope, asked))
end
