defmodule FermixCore.Coding.RecapsTest do
  @moduledoc """
  The process that has sessions asked for the recaps they owe
  (`Executor.Recaps`), over a real store, its clock moved by hand and its
  ticks delivered by hand. The agent's answer is the test's.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Recaps
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture

  @home "home-a"
  @start 1_800_000_000
  @answer %{
    text: "The pears are counted.",
    next_step: nil,
    settled: [],
    outcome: "completed",
    branch: "main",
    model: "gpt-plum",
    tokens: %{input: 900, cached: 800, output: 60}
  }

  setup do
    clock = start_supervised!({Agent, fn -> @start end})
    store = CodingStore.start!(clock: fn -> Agent.get(clock, & &1) end)
    registry = :"recaps_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    tasks = start_supervised!(Task.Supervisor)

    source = %{home: @home, owner: "owner", vendor: "codex", account_id: "a", generation: "p"}
    c = %{clock: clock, store: store, registry: registry, tasks: tasks, source: source}
    folder = %{folder_id: "orchard", project_id: "orchard-project", cwd: "/work/orchard"}
    assert {:ok, :active} = op(c, {:catalog, {:activate, source}})
    assert {:ok, _} = op(c, {:catalog, {:folders, source, [folder]}})
    assert {:ok, :approved} = op(c, {:catalog, {:grant, source, "orchard", 1}})
    assert {:ok, :kept} = op(c, {:recaps, {:projects, source, %{"orchard-project" => 1}}})
    c
  end

  defp op(c, op), do: MachineStore.operation(op, server: c.store)
  defp at(c, seconds), do: Agent.update(c.clock, fn _ -> @start + seconds end)

  defp wrote(c, id, at) do
    at(c, at)

    row = %{
      native_id: id,
      source: "cli",
      updated_at: @start + at,
      title: "Session " <> id,
      cwd: "/work/orchard",
      root: "/work/orchard",
      folder_id: "orchard",
      project_id: "orchard-project",
      source_path: "/sessions/" <> id
    }

    assert {:ok, 1} = op(c, {:catalog, {:delta, c.source, [row]}})
  end

  # Each ask tells the test and waits for what the test has it answer.
  defp start(c, more \\ []) do
    test = self()

    ask = fn _scope, job, _opts ->
      send(test, {:asked, job.native_id, self()})

      receive do
        {:answer, answer} -> answer
      end
    end

    opts = [
      name: nil,
      store: c.store,
      registry: c.registry,
      task_supervisor: c.tasks,
      every_ms: 3_600_000,
      enabled?: fn -> true end,
      ask: ask
    ]

    start_supervised!({Recaps, Keyword.merge(opts, more)})
  end

  defp tick(pid) do
    %{timer: token} = :sys.get_state(pid)
    send(pid, {:tick, token})
    assert %{timer: next} = :sys.get_state(pid)
    refute next == token
  end

  # Every look and every ask so far has ended, and the process has heard so: a
  # tick starts no look while one runs.
  defp rest(c, pid, rounds \\ 50) do
    assert rounds > 0, "the process is still at work: #{inspect(:sys.get_state(pid))}"

    unless match?(%{look: nil, jobs: jobs} when jobs == %{}, :sys.get_state(pid)) do
      for task <- Task.Supervisor.children(c.tasks) do
        ref = Process.monitor(task)
        assert_receive {:DOWN, ^ref, :process, _, _}
      end

      rest(c, pid, rounds - 1)
    end
  end

  defp settled do
    assert_receive {:telemetry, [:fermix, :code, :recap], measured, %{agent: "code"} = meta}
    {measured, meta}
  end

  defp told(c) do
    assert {:ok, events} = op(c, {:journal, {:pending, @home}})
    for %{kind: "recap"} = e <- events, do: Map.put(e, :recap, Jason.decode!(e.recap))
  end

  # The points of the one session the test wrote so far.
  defp capture(c) do
    [%{task_id: id} | _] = told(c)
    TelemetryCapture.attach([[:fermix, :code, :recap]], task_id: id)
  end

  test "a session is asked once it is quiet, and what it answers goes home", c do
    wrote(c, "one", 10)
    capture(c)
    {:ok, _} = Registry.register(c.registry, {:index, @home, "owner"}, nil)
    {:ok, _} = Registry.register(c.registry, :code_follow, nil)
    pid = start(c)

    tick(pid)
    rest(c, pid)
    at(c, 310)
    tick(pid)
    assert_receive {:asked, "one", asked}
    send(asked, {:answer, {:ok, @answer}})

    {measured, meta} = settled()
    assert %{state: :told, vendor: "codex", model: "gpt-plum", attempt: 1, reason: nil} = meta
    assert %{input_tokens: 900, cached_tokens: 800, output_tokens: 60} = measured
    refute inspect(meta) =~ "pears"

    assert %{recap: %{"text" => "The pears are counted."}} = List.last(told(c))
    # The home takes it in now, on this computer or over a linked one's watch.
    assert_receive {:coding_index, _executor}
    assert_receive :reconcile
  end

  test "two are asked at once, and the next as one ends", c do
    for {id, at} <- [{"one", 10}, {"two", 20}, {"three", 30}], do: wrote(c, id, at)
    at(c, 1_000)
    pid = start(c)
    tick(pid)
    assert_receive {:asked, "three", three}
    assert_receive {:asked, "two", _two}
    assert map_size(:sys.get_state(pid).jobs) == 2

    send(three, {:answer, {:ok, @answer}})
    assert_receive {:asked, "one", _}
  end

  test "a session is not asked beside its own ask, though that outlasts its hold", c do
    wrote(c, "one", 10)
    at(c, 310)
    pid = start(c)
    tick(pid)
    assert_receive {:asked, "one", _asked}

    # The one place left goes to the session last used of those that are due.
    wrote(c, "two", 400)
    wrote(c, "one", 900)
    at(c, 50_000)
    tick(pid)
    assert_receive {:asked, "two", _}
  end

  test "one that fails is tried once more, then left until its next turn", c do
    wrote(c, "one", 10)
    capture(c)
    pid = start(c)

    for {second, state} <- [{310, :retry}, {610, :given_up}] do
      at(c, second)
      tick(pid)
      assert_receive {:asked, "one", asked}
      send(asked, {:answer, {:error, {:limit, "private words"}}})
      assert {_, %{state: ^state, reason: :limit} = meta} = settled()
      refute inspect(meta) =~ "private"
      rest(c, pid)
    end

    at(c, 90_000)
    tick(pid)
    rest(c, pid)
    assert {:ok, []} = op(c, {:recaps, {:claim, 1}})
  end

  test "one whose answer never came is left alone for hours, whatever it works on", c do
    wrote(c, "one", 10)
    capture(c)
    pid = start(c)
    at(c, 310)
    tick(pid)
    assert_receive {:asked, "one", asked}
    send(asked, {:answer, {:error, :recap_timeout}})
    assert {_, %{state: :retry, reason: :recap_timeout}} = settled()
    rest(c, pid)

    wrote(c, "one", 1_000)
    at(c, 20_000)
    tick(pid)
    rest(c, pid)
    refute_received {:asked, _id, _ask}
    at(c, 22_000)
    tick(pid)
    assert_receive {:asked, "one", _again}
  end

  test "an ask that dies counts as a try and holds nothing up", c do
    wrote(c, "one", 10)
    at(c, 310)
    pid = start(c)
    tick(pid)
    assert_receive {:asked, "one", asked}
    ref = Process.monitor(asked)
    Process.exit(asked, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    rest(c, pid)
    at(c, 1_210)
    tick(pid)
    assert_receive {:asked, "one", _again}
  end

  # Asked again it would be paid for again, for nothing: one session tells it for all.
  test "a CLI that can't give recaps is told of once and left alone until it is another", c do
    cli = Path.join(SafeRm.make_tmp_dir!("recaps-cli"), "codex")
    on_exit(fn -> SafeRm.rm_rf!(Path.dirname(cli)) end)
    File.write!(cli, "old")
    for {id, at} <- [{"one", 10}, {"two", 20}], do: wrote(c, id, at)
    at(c, 1_000)
    pid = start(c, vendor_opts: [find_executable: fn _ -> cli end])

    said =
      capture_log(fn ->
        tick(pid)
        assert_receive {:asked, "two", two}
        assert_receive {:asked, "one", one}
        for ask <- [two, one], do: send(ask, {:answer, {:error, :recap_unsupported}})
        rest(c, pid)
      end)

    assert [_, _] = String.split(said, "Codex on this computer can't give recaps")

    # Each ask is paid for or leaves a copy behind, so a restart asks none again.
    stop_supervised!(Recaps)
    pid = start(c, vendor_opts: [find_executable: fn _ -> cli end])
    at(c, 5_000)
    tick(pid)
    rest(c, pid)
    refute_received {:asked, _id, _ask}

    File.write!(cli, "another one")
    tick(pid)
    assert_receive {:asked, "two", again}
    # Updated while it is asked: what it can't do says nothing of the new one.
    File.write!(cli, "the newest of them")
    ref = Process.monitor(again)
    send(again, {:answer, {:error, :recap_unsupported}})
    assert_receive {:DOWN, ^ref, :process, _, :normal}
    assert_receive {:asked, "one", _}
    at(c, 5_300)
    tick(pid)
    assert_receive {:asked, "two", _}
  end

  test "nothing is asked while Code is off", c do
    wrote(c, "one", 10)
    at(c, 310)
    pid = start(c, enabled?: fn -> false end)
    tick(pid)
    rest(c, pid)
    # What is due stays due for when it is on.
    assert {:ok, [%{native_id: "one", attempts: 1}]} = op(c, {:recaps, {:claim, 1}})
  end
end
