defmodule FermixChannels.Bench.Durable do
  @moduledoc """
  What a durable benchmark scenario adds to its environment, and the barrier
  that waits for a turn's chat rows to be in the database.

  `start!/3` starts the real `FermixCore.Memory.Repo`, enabled, on a database
  of its own, and the history writer the scenario's `ConversationStore` hands
  its durable writes to (`FermixCore.Memory.HistoryWriter`, `store_opts/1`; a
  store with a database does not start without one). The database lives in a
  directory made for it in the run's scratch directory (`tmp_dir:`, the
  system's temporary directory unless a test hands in its own), never in the
  run's home (`FermixChannels.Bench.Boot`). `stop/1` stops what started and
  removes the directory file by file; it never raises, so it never replaces
  the failure that ended a run, and it logs whatever it could not remove.

  The store reports every row it takes with `[:fermix, :memory, :message]`,
  saying whether it took a durable write for it, and the writer every write
  attempt with `[:fermix, :memory, :message_persist]` once the database
  answered. A handler forwards both, from the processes the starting process
  started, to that process, the attempt stamped on the monotonic clock.
  `await_rows!/2` reads them for one turn until both of its chat rows are
  written: the turn's `receipt_to_rows` stops at that stamp for the later of
  the two, taken in the writer's task right after `Repo.insert_message/2`
  returned. `verify_rows!/3` reads both rows back from the database, outside
  the measured window.
  """

  alias FermixChannels.Bench.InvalidRun
  alias FermixChannels.Bench.Runner
  alias FermixChannels.Bench.Teardown
  alias FermixCore.Bench.Recorder
  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo

  require Logger

  @max_attempts 3
  @events [[:fermix, :memory, :message], [:fermix, :memory, :message_persist]]

  @type t :: %{
          dir: String.t(),
          repo: atom(),
          repo_pid: pid() | nil,
          writer: atom(),
          writer_pid: pid() | nil,
          handler_id: String.t() | nil
        }

  @doc """
  Starts the database and the history writer for scenario `name` in a
  directory made under `tmp_dir`. A step that fails stops every earlier one
  and raises its own failure.
  """
  @spec start!(String.t(), pos_integer(), String.t()) :: t()
  def start!(name, unique, tmp_dir)
      when is_binary(name) and is_integer(unique) and is_binary(tmp_dir) do
    dir = Path.join(tmp_dir, "fermix-bench-durable-#{random_suffix()}")
    File.mkdir!(dir)

    durable = %{
      dir: dir,
      repo: :"#{name}_repo_#{unique}",
      repo_pid: nil,
      writer: :"#{name}_writer_#{unique}",
      writer_pid: nil,
      handler_id: nil
    }

    durable
    |> Teardown.step!(&start_repo!/1, &stop/1)
    |> Teardown.step!(&start_writer!/1, &stop/1)
    |> Teardown.step!(&attach_handler!(&1, "fermix-bench-durable-#{unique}"), &stop/1)
  end

  defp start_repo!(durable) do
    database = Path.join(durable.dir, "memory.db")
    result = Repo.start_link(name: durable.repo, enabled: true, database_path: database)
    %{durable | repo_pid: started!(result, "database")}
  end

  # The writer and the supervisor its tasks run under, each under a name of
  # the scenario's own; `writer_pid` is the supervisor that holds both.
  defp start_writer!(durable) do
    tasks = :"#{durable.writer}_tasks"
    result = HistoryWriter.start_link(name: durable.writer, task_supervisor: tasks)
    %{durable | writer_pid: started!(result, "history writer")}
  end

  defp attach_handler!(durable, handler_id) do
    config = %{owner: self(), scope: Recorder.scope(self())}
    :ok = :telemetry.attach_many(handler_id, @events, &__MODULE__.handle_event/4, config)
    %{durable | handler_id: handler_id}
  end

  defp started!({:ok, pid}, _what), do: pid

  defp started!(other, what),
    do: raise("the durable benchmark could not start its #{what}: #{inspect(other)}")

  @doc "The options the scenario's `ConversationStore` starts with."
  @spec store_opts(t()) :: keyword()
  def store_opts(%{repo: repo, writer: writer}) when is_atom(repo) and is_atom(writer) do
    [repo: repo, writer: writer, durable_max_attempts: @max_attempts]
  end

  @doc """
  Stops what `start!/3` started, a part of it too, and removes the database.
  Never raises: what it could not remove is logged.
  """
  @spec stop(t()) :: :ok
  def stop(%{dir: dir} = durable) when is_binary(dir) do
    if durable.handler_id, do: :telemetry.detach(durable.handler_id)
    Enum.each([durable.writer_pid, durable.repo_pid], &Teardown.stop_pid/1)
    remove_dir(durable.dir)
  end

  @doc """
  Waits for `turn`'s two chat rows to be written and returns the
  microseconds from the turn's receipt to the later write's answer. Raises
  `FermixChannels.Bench.InvalidRun` when the store took no durable write for a
  row, or a row's write failed on every attempt or ended otherwise.
  """
  @spec await_rows!(map(), map()) :: non_neg_integer()
  def await_rows!(%{name: name} = env, %{chat_id: chat_id, received_us: received_us} = turn)
      when is_binary(name) and is_binary(chat_id) and is_integer(received_us) do
    :ok = rows_taken!(env, turn, 2)
    user_at = row_written_at!(env, turn, "user", 1)
    reply_at = row_written_at!(env, turn, "assistant", 1)
    max(user_at, reply_at) - turn.received_us
  end

  # The store reports taking each of the turn's rows, whose role it does not
  # name, and whether it took a durable write for it.
  defp rows_taken!(_env, _turn, 0), do: :ok

  defp rows_taken!(env, %{chat_id: chat_id} = turn, rows) do
    receive do
      {:bench_row_taken, ^chat_id, true} ->
        rows_taken!(env, turn, rows - 1)

      {:bench_row_taken, ^chat_id, false} ->
        invalid!(
          env,
          :durable_write_dropped,
          "#{chat_id}: the store took no durable write for a row"
        )
    after
      Runner.reply_timeout_ms() -> timeout!(env, chat_id)
    end
  end

  # One row's attempts, in the order the writer numbers them: a failed attempt
  # before the last is retried and waited out, so at most `@max_attempts`.
  defp row_written_at!(env, %{chat_id: chat_id} = turn, role, attempt) do
    receive do
      {:bench_row_written, ^chat_id, ^role, ^attempt, :ok, _reason, at} ->
        at

      {:bench_row_written, ^chat_id, ^role, ^attempt, :error, _reason, _at}
      when attempt < @max_attempts ->
        row_written_at!(env, turn, role, attempt + 1)

      {:bench_row_written, ^chat_id, ^role, ^attempt, status, reason, _at} ->
        failed_write!(env, "#{chat_id}: the #{role} row's write #{attempt}", status, reason)
    after
      Runner.reply_timeout_ms() -> timeout!(env, chat_id)
    end
  end

  defp failed_write!(env, write, :error, reason),
    do: invalid!(env, :durable_write_failed, "#{write} failed, the last: #{inspect(reason)}")

  defp failed_write!(env, write, status, reason),
    do:
      invalid!(
        env,
        :durable_write_dropped,
        "#{write} ended #{inspect(status)}: #{inspect(reason)}"
      )

  defp timeout!(env, chat_id) do
    invalid!(
      env,
      :timeout,
      "#{chat_id}: its rows were not written within #{Runner.reply_timeout_ms()} ms"
    )
  end

  @doc """
  Reads `turn`'s two chat rows back under the agent id the run's agent writes
  them under (`env.agent_id`) and raises `FermixChannels.Bench.InvalidRun`
  unless they are the turn's message and `reply_text`.
  """
  @spec verify_rows!(map(), map(), String.t()) :: :ok
  def verify_rows!(env, turn, reply_text) when is_binary(reply_text) do
    selector = %{
      agent_id: env.agent_id,
      channel: turn.channel,
      chat_id: turn.chat_id,
      thread_scope: :root,
      kind: "chat_message"
    }

    case Repo.get_messages(selector, server: env.durable.repo) do
      {:ok, [%{role: "user", content: user}, %{role: "assistant", content: assistant}]}
      when user == turn.content and assistant == reply_text ->
        :ok

      other ->
        invalid!(
          env,
          :durable_rows_unreadable,
          "#{turn.chat_id}: the database holds #{inspect(other)} for agent #{env.agent_id}"
        )
    end
  end

  @doc false
  def handle_event([:fermix, :memory, :message], _measurements, metadata, config) do
    if Recorder.started_by?(config.scope) do
      send(config.owner, {:bench_row_taken, metadata.chat_id, metadata.durable?})
    end

    :ok
  end

  def handle_event([:fermix, :memory, :message_persist], _measurements, metadata, config) do
    if Recorder.started_by?(config.scope) do
      %{chat_id: chat_id, role: role, status: status, attempt: attempt, reason: reason} = metadata
      at = System.monotonic_time(:microsecond)
      send(config.owner, {:bench_row_written, chat_id, role, attempt, status, reason, at})
    end

    :ok
  end

  defp invalid!(%{name: name}, reason, detail) do
    raise InvalidRun, scenario: name, reason: reason, detail: detail
  end

  # The directory holds only the files the database made; they are removed one
  # by one, never as a tree, and whatever stays is named in the log.
  defp remove_dir(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        Enum.each(files, &remove_file(Path.join(dir, &1)))
        log_failure(File.rmdir(dir), dir)

      {:error, reason} ->
        log_failure({:error, reason}, dir)
    end
  end

  defp remove_file(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("benchmark database file not removed: #{path}: #{inspect(reason)}")
    end
  end

  defp log_failure(:ok, _dir), do: :ok

  defp log_failure({:error, reason}, dir),
    do: Logger.error("benchmark database not removed: #{dir}: #{inspect(reason)}")

  defp random_suffix, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
