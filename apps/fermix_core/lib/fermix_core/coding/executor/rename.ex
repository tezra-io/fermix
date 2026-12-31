defmodule FermixCore.Coding.Executor.Rename do
  @moduledoc """
  The owner's rename of a session. The name reaches the CLI's own session
  first, so Claude Code's `/resume` list and Codex's thread list show the
  name Code shows, and the title becomes the owner's only once the CLI took
  it. A CLI that refuses the name or cannot be asked leaves the title as it
  was, and the update fails with the reason.

  The revision and any turn are checked once, before the CLI is asked. Once
  the CLI holds the name, the title is the owner's whatever moved the
  session meanwhile (another device's pin, the watcher reading the CLI's
  own write of the name), so Code never shows a name the CLI does not. That
  write is Fermix's, as a turn's own tail is: it shows no other app at work
  and moves no session's time (`Store.Pages.written/0`).

  A rename runs no turn and sends no user message. In a Claude Code session
  it is a launch in the folder, refused as a Send is while the folder's
  startup files await review, and it holds the task's owner while its CLI
  runs, so no turn starts beside it: a session Fermix keeps loaded unloads
  first, and a Send meanwhile is refused `turn_active`. Codex names a
  thread from an app-server of its own outside the folder, beside any
  other, so a Codex rename holds nothing and loads no startup file: a Send
  beside it runs, and the name the CLI took is written all the same.
  """
  require Logger

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Vendors

  # How long a kept session gets to unload before its rename: one at rest
  # unloads at once, and a Send's own wait (`Execution`) would not fit.
  @unload_ms 5_000
  # A linked computer stops a request at its deadline (`Computers.Invocation`,
  # 30 s unless the home names one). A rename's covers its run: the unload,
  # Claude Code's agents list (10 s, and 2 s to drain), the CLI's session
  # (`ClaudeHost.rename/4`, 25 s), its close (10 s) and the store.
  @deadline_ms 60_000

  @doc "The deadline a home gives a rename on a linked computer."
  @spec deadline_ms() :: pos_integer()
  def deadline_ms, do: @deadline_ms

  @spec call(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def call(scope, task, %{"title" => title} = req)
      when is_map(scope) and is_map(task) and is_binary(title) do
    cond do
      task.revision != req["expected_rev"] -> {:error, {:stale_revision, task.revision}}
      is_binary(task.active_turn_id) -> {:error, :turn_active}
      # A session whose CLI has yet to name a session of its own has nothing
      # there to rename: its only name is Code's. This is the one path for
      # such a session, not a second path for one the CLI holds.
      is_nil(task.native_id) -> stored(scope, req)
      true -> named(scope, task, req)
    end
  end

  # The same rules as a Send's (`Execution`): only a Claude Code session
  # another app works in refuses, Codex answers for itself, and Claude Code
  # loads the folder's startup files as it starts.
  defp named(scope, %{agent: "claude"} = task, req) do
    with :ok <- here(task),
         :ok <- ConfigReview.before_launch(scope, task.root),
         do: held(scope, task, fn -> renamed(scope, task, req) end)
  end

  defp named(scope, %{agent: "codex"} = task, req), do: renamed(scope, task, req)
  defp named(_scope, _task, _req), do: {:error, :unsupported_operation}

  defp here(task) do
    if Pages.hold(task) == :external_writer, do: {:error, :external_writer}, else: :ok
  end

  # While the CLI runs, and for its tail after, the session's own writes
  # are Fermix's (`{:renaming, ...}`); a name it took is written as the
  # owner's whatever moved meanwhile.
  defp renamed(scope, task, req) do
    with :ok <- marked(scope, task, div(@deadline_ms, 1_000)),
         do: taken(scope, task, req, cli(task, req["title"], Options.vendor_opts(scope)))
  end

  defp taken(scope, _task, req, :ok), do: catalog(scope, {:renamed, scope, req})

  defp taken(scope, task, _req, {:error, reason}),
    do: with(:ok <- marked(scope, task, 0), do: {:error, reason})

  defp marked(scope, task, seconds),
    do: catalog(scope, {:renaming, scope, task.task_id, seconds})

  defp stored(scope, req), do: catalog(scope, {:update, scope, req})

  defp catalog(scope, op), do: MachineStore.operation({:catalog, op}, server: scope.store)

  # The task's owner is where every turn of the task starts: while this
  # rename holds one that runs nothing, a Send finds it taken and is refused
  # `turn_active`. A session kept loaded is asked to unload, and the rename
  # waits for it once, at most @unload_ms.
  defp held(scope, task, rename, round \\ 1) do
    sessions = Keyword.get(scope.opts, :sessions, FermixCore.Coding.Sessions)

    case DynamicSupervisor.start_child(sessions, {Live, {scope, task.task_id, self()}}) do
      {:ok, owner} ->
        try do
          rename.()
        after
          :ok = DynamicSupervisor.terminate_child(sessions, owner)
        end

      {:error, {:already_started, owner}} ->
        occupied(scope, task, rename, owner, round)

      {:error, _reason} ->
        {:error, :driver_unavailable}
    end
  end

  defp occupied(scope, task, rename, owner, 1) do
    cond do
      Live.active?(scope, task.task_id) -> {:error, :turn_active}
      unloaded?(owner) -> held(scope, task, rename, 2)
      true -> {:error, :turn_active}
    end
  end

  defp occupied(_scope, _task, _rename, _owner, _round), do: {:error, :turn_active}

  defp unloaded?(owner) do
    send(owner, :release)
    Execution.unloaded?(owner, @unload_ms)
  end

  @doc """
  Name the CLI's own session `title`: Claude Code's by `rename_session` in
  the session it resumes (`ClaudeHost.rename/4`), a Codex thread by
  `thread/name/set` on an app-server of its own. A CLI that answers the
  rename with an error refuses it (`rename_refused`); any other fault of
  the CLI's reads as the CLI's, and the worker's keeps its own word.
  """
  @spec cli(map(), String.t(), keyword()) :: :ok | {:error, term()}
  def cli(%{agent: agent, native_id: id} = task, title, opts)
      when is_binary(id) and is_binary(title) and is_list(opts) do
    _harness = Harnesses.fetch!(agent)
    started = System.monotonic_time(:millisecond)

    with {:ok, exe} <- Vendors.binary(agent, opts),
         :ok <- exchange(task, exe, title, opts) do
      :ok
    else
      {:error, {step, reason}} when is_binary(step) -> failed(agent, step, reason, started)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exchange(%{agent: "claude"} = task, exe, title, opts),
    do: ClaudeHost.rename(task, exe, title, opts)

  defp exchange(%{agent: "codex", native_id: id}, exe, title, opts) do
    case CodexRPC.open(exe, Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(1))) do
      {:ok, conn} ->
        try do
          set_name(conn, id, title)
        after
          CodexRPC.close(conn)
        end

      {:error, reason} ->
        {:error, {"open", reason}}
    end
  end

  defp set_name(conn, id, title) do
    case CodexRPC.call(conn, 2, "thread/name/set", %{threadId: id, name: title}) do
      {:ok, _, _} -> :ok
      {:error, reason} -> {:error, {"rename", reason}}
    end
  end

  # One line per failed rename, at the step that failed, as an agent check
  # logs (`Provider`): reasons are Fermix's own terms, never the CLI's output.
  defp failed(agent, step, reason, started) do
    word = word(step, reason)
    ms = System.monotonic_time(:millisecond) - started
    name = if is_atom(word), do: Atom.to_string(word), else: inspect(word)

    Logger.warning(
      "Code rename for #{agent} failed at #{step}: #{inspect(reason)} " <>
        "after #{ms} ms, so it reads #{name}"
    )

    {:error, word}
  end

  # The CLI answered the rename itself with an error.
  defp word("rename", reason) when reason in [:request_failed, :rpc_rejected],
    do: :rename_refused

  # An error answer to initialize, or a request of the CLI's own, is a CLI
  # that does not take the exchange as Fermix drives it.
  defp word(_step, reason) when reason in [:request_failed, :rpc_rejected, :unavailable],
    do: :unverified_cli

  defp word(_step, reason), do: if(Host.cli_fault?(reason), do: :unverified_cli, else: reason)
end
