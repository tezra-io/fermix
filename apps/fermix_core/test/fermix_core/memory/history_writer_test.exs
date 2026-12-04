defmodule FermixCore.Memory.HistoryWriterTest do
  @moduledoc """
  The history writer holds the conversation store's durable steps and runs
  them in tasks of its own, which end with it.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Memory.HistoryWriter
  alias FermixCore.Memory.Repo

  require Logger

  @key {"telegram", "harbour-chat", :root}
  @step_wait_ms 10_000

  # Holds every write it is sent, telling the test which process sent it.
  defmodule HoldingRepo do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :test_pid))

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call(_write, {sender, _tag}, test_pid) do
      send(test_pid, {:held, sender})
      {:noreply, test_pid}
    end
  end

  # Refuses every request it is sent, the storage-on question included.
  defmodule RefusingRepo do
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(_request, _from, state), do: {:reply, {:error, :refused}, state}
  end

  # A writer the test owns, which its test supervisor does not start again.
  defp start_writer do
    unique = System.unique_integer([:positive])
    name = :"history_writer_test_#{unique}"
    tasks = :"history_writer_test_tasks_#{unique}"

    spec =
      Supervisor.child_spec({HistoryWriter, name: name, task_supervisor: tasks},
        restart: :temporary
      )

    {start_supervised!(spec), name}
  end

  defp insert(repo, content) do
    %{
      operation: :insert,
      store: self(),
      repo: repo,
      attrs: %{
        agent_id: "main",
        owner_id: "default",
        channel: elem(@key, 0),
        chat_id: elem(@key, 1),
        thread_scope: elem(@key, 2),
        sender: "user",
        role: "user",
        kind: "chat_message",
        content: content,
        metadata: nil,
        created_at: ~U[2026-03-14 09:00:00Z]
      },
      max_attempts: 1,
      retry_initial_ms: 0,
      repo_wait_ms: 0
    }
  end

  defp selector(kind) do
    %{
      agent_id: "main",
      channel: elem(@key, 0),
      chat_id: elem(@key, 1),
      thread_scope: elem(@key, 2),
      kind: kind
    }
  end

  defp history_write(repo, operation) do
    %{
      operation: operation,
      store: self(),
      repo: repo,
      selector: selector("chat_message"),
      attrs: [],
      checkpoint: nil,
      max_attempts: 1,
      retry_initial_ms: 0,
      repo_wait_ms: 0
    }
  end

  defp load(repo) do
    %{
      operation: :load,
      store: self(),
      repo: repo,
      selector: selector("chat_message"),
      limit: 10,
      repo_wait_ms: 0
    }
  end

  defp tasks_of(writer), do: :sys.get_state(writer).tasks

  defp tmp_database do
    path =
      Path.join(
        System.tmp_dir!(),
        "fermix-history-writer-#{System.unique_integer([:positive])}.db"
      )

    on_exit(fn ->
      Enum.each([path, "#{path}-wal", "#{path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    path
  end

  # Every process the writer's task supervisor starts reports its
  # `GenServer.call/3`s to the test, through a session only this test uses.
  defp trace_step_calls(tasks) do
    session = :trace.session_create(:history_writer_step_calls, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.function(session, {GenServer, :call, 3}, true, [:local])
    1 = :trace.process(session, Process.whereis(tasks), true, [:call, :set_on_spawn])
  end

  # STORE-2's other half: a task the writer started must not run on after the
  # writer, or its request could reach the Repo after a later store has read
  # the conversation.
  test "a writer that ends takes the tasks it started, and their supervisor, with it" do
    repo = start_supervised!({HoldingRepo, test_pid: self()})
    {supervisor, writer} = start_writer()

    :ok = HistoryWriter.enqueue(writer, @key, insert(repo, "The 07:40 ferry, please."))
    assert_receive {:held, task}, @step_wait_ms

    task_ref = Process.monitor(task)
    supervisor_ref = Process.monitor(supervisor)
    Process.exit(Process.whereis(writer), :kill)

    assert_receive {:DOWN, ^task_ref, :process, ^task, _reason}, @step_wait_ms
    assert_receive {:DOWN, ^supervisor_ref, :process, ^supervisor, _reason}, @step_wait_ms
  end

  # Cascade roots: the writer is an early child of the application's
  # `:rest_for_one` tree, so nothing it is handed and nothing its Repo
  # answers may end it, or every child after it would restart.
  test "a repo that refuses everything, and whatever else it is sent, restarts nothing" do
    repo = start_supervised!({RefusingRepo, []})
    unique = System.unique_integer([:positive])
    writer = :"history_writer_tree_#{unique}"
    tasks = :"history_writer_tree_tasks_#{unique}"

    children = [
      {HistoryWriter, name: writer, task_supervisor: tasks},
      {Agent, fn -> :after_the_writer end}
    ]

    tree =
      start_supervised!(%{
        id: :tree,
        start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
        type: :supervisor
      })

    started = Supervisor.which_children(tree)

    steps = [
      insert(repo, "The 07:40 ferry, please."),
      history_write(repo, :delete),
      history_write(repo, :replace),
      load(repo)
    ]

    Enum.each(steps, &(:ok = HistoryWriter.enqueue(writer, @key, &1)))
    GenServer.cast(writer, {:enqueue, :not_a_conversation, %{operation: :insert}})
    GenServer.cast(writer, :not_a_step)
    send(writer, {make_ref(), :not_an_answer})
    send(writer, :not_a_message)
    assert GenServer.call(writer, :not_a_request) == {:error, :unexpected_call}

    # Each failure goes to the store that queued the step, in the order the
    # steps ran: the load's answer after every write queued before it.
    assert Enum.map(steps, fn _step -> next_report() end) == [
             {:history_write_failed, @key, :insert},
             {:history_write_failed, @key, :delete},
             {:history_write_failed, @key, :replace},
             {:history_loaded, @key, {:error, :refused}}
           ]

    assert Supervisor.which_children(tree) == started
  end

  # The writer outlives the Repo, so a step can run while the Repo is away:
  # it died, or it restarts behind the writer. That is no refused write. The
  # step waits for the Repo and runs once it is back, having spent none of
  # its attempts.
  test "a write whose Repo is not running waits for it, and lands once it is back" do
    {_supervisor, writer} = start_writer()
    away = :"history_writer_repo_back_#{System.unique_integer([:positive])}"
    trace_step_calls(tasks_of(writer))
    step = %{insert(away, "The 07:40 ferry, please.") | repo_wait_ms: 60_000}

    :ok = HistoryWriter.enqueue(writer, @key, step)

    assert_receive {:trace, _step, :call, {GenServer, :call, [^away, :enabled?, _bound]}},
                   @step_wait_ms

    start_supervised!({Repo, name: away, enabled: true, database_path: tmp_database()}, id: away)
    :ok = HistoryWriter.enqueue(writer, @key, load(away))

    assert {:history_loaded, @key, {:ok, %{messages: [%{content: "The 07:40 ferry, please."}]}}} =
             next_report()
  end

  # The wait has a bound, the limit the step carries: a Repo still away when
  # it is spent fails the step for good, a load as well as a write, and the
  # failure is said and reported. The limit here is one look, so the step
  # waits out no real one.
  test "a step whose Repo stays away past its wait fails for good and is reported" do
    {_supervisor, writer} = start_writer()
    away = :"history_writer_repo_away_#{System.unique_integer([:positive])}"
    step = %{insert(away, "The 07:40 ferry, please.") | repo_wait_ms: 1}

    log =
      capture_log(fn ->
        :ok = HistoryWriter.enqueue(writer, @key, step)
        :ok = HistoryWriter.enqueue(writer, @key, load(away))
        assert next_report() == {:history_write_failed, @key, :insert}
        assert next_report() == {:history_loaded, @key, {:error, :repo_not_running}}
        Logger.flush()
      end)

    assert log =~ "timeout: repo_return after 1ms"
    assert log =~ "conversation durable insert failed for telegram/harbour-chat"
    assert log =~ "conversation durable load failed for telegram/harbour-chat"
  end

  # Storage turned off is the Repo's own answer: such a write writes nothing
  # and fails nothing, and the steps behind it run.
  test "a write to a Repo that keeps no store writes nothing and reports nothing" do
    {_supervisor, writer} = start_writer()
    off = :"history_writer_repo_off_#{System.unique_integer([:positive])}"
    start_supervised!({Repo, name: off, enabled: false}, id: off)

    :ok = HistoryWriter.enqueue(writer, @key, insert(off, "The 07:40 ferry, please."))
    :ok = HistoryWriter.enqueue(writer, @key, history_write(off, :delete))
    :ok = HistoryWriter.enqueue(writer, @key, load(off))

    assert next_report() == {:history_loaded, @key, {:ok, %{messages: [], checkpoint: nil}}}
  end

  defp next_report do
    receive do
      {:history_write_failed, _key, _operation} = report -> report
      {:history_loaded, _key, _result} = report -> report
    after
      @step_wait_ms -> flunk("the writer reported nothing in #{@step_wait_ms} ms")
    end
  end
end
