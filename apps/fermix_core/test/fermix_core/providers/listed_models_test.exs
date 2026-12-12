defmodule FermixCore.Providers.ListedModelsTest do
  # The vendor-listed providers' own model lists, held in this run. Every read
  # is an injected fetch and every timer an injected one that tells the test
  # what it armed; the test delivers the expiry by hand, so no real clock or
  # network is involved. Not async: two cases assert that a failure is logged
  # once, which another module's logs running beside them could not disturb
  # but a log absence needs the module alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.Cues.Supervisor, as: CuesSupervisor
  alias FermixCore.Home.Role
  alias FermixCore.Home.Snapshot.Scheduler, as: SnapshotScheduler
  alias FermixCore.Net.Egress
  alias FermixCore.Providers.ListedModels
  alias FermixCore.Providers.ModelCatalog

  @at ~U[2026-12-06 09:00:00Z]
  @primary %{role: :primary, primary: nil}
  @day_ms 24 * 60 * 60 * 1000

  @lists %{
    openai: ["gpt-6.2-sol", "gpt-6-sol", "gpt-6-astra"],
    anthropic: ["claude-fable-5-2", "claude-opus-4-8"],
    xai: ["grok-4.7", "grok-4.20-0309-reasoning"]
  }

  setup do
    %{tasks: start_supervised!({Task.Supervisor, name: nil}, id: :listed_models_tasks)}
  end

  describe "with no server" do
    test "the shipped list is offered and the status says none runs" do
      name = unique_name()

      for provider <- [:openai, :anthropic, :xai] do
        assert ListedModels.offered(provider, name) == ModelCatalog.models_for(provider)
        assert ListedModels.status(provider, name) == :not_running
      end

      assert ListedModels.offered(:mistral, name) == ModelCatalog.models_for(:mistral)
    end
  end

  describe "a cycle" do
    test "the first read is armed at start, each provider is read once, then a day on", ctx do
      {server, name} = start!(ctx, fetch: listing(self()))

      assert ListedModels.status(:openai, name) == {:built_in, "not read yet"}
      assert ListedModels.offered(:openai, name) == ModelCatalog.models_for(:openai)

      next = run_boot_cycle!(server)
      assert {:cycle, _token} = next

      for provider <- [:openai, :anthropic, :xai] do
        assert_receive {:fetched, ^provider, opts}
        assert opts[:receive_timeout_ms] == 10_000
      end

      refute_received {:fetched, _provider, _opts}
    end

    test "a read list replaces the shipped one, each model with the catalog's facts", ctx do
      {server, name} = start!(ctx, fetch: listing(self()))
      run_boot_cycle!(server)

      assert Enum.map(ListedModels.offered(:openai, name), & &1.id) == @lists.openai

      [newest, sibling, shipped] = ListedModels.offered(:openai, name)
      assert newest == ModelCatalog.entry_for(:openai, "gpt-6.2-sol")
      assert shipped == ModelCatalog.entry_for(:openai, "gpt-6-astra")
      assert %{label: "gpt-6-sol", fast?: false} = sibling

      assert Enum.map(ListedModels.offered(:xai, name), & &1.id) == @lists.xai

      assert ListedModels.status(:anthropic, name) ==
               {:listed, %{count: 2, read_at: @at, failure: nil}}
    end

    test "an empty list read offers the shipped list and says why", ctx do
      {server, name} = start!(ctx, fetch: fn _provider, _opts -> {:ok, []} end)
      run_boot_cycle!(server)

      assert ListedModels.offered(:anthropic, name) == ModelCatalog.models_for(:anthropic)

      assert ListedModels.status(:anthropic, name) ==
               {:built_in, "the vendor listed no model Fermix has facts for"}
    end

    test "a read is answered while the process is held, since readers never call it", ctx do
      {server, name} = start!(ctx, fetch: listing(self()))
      run_boot_cycle!(server)
      :ok = :sys.suspend(server)

      assert Enum.map(ListedModels.offered(:openai, name), & &1.id) == @lists.openai
      assert {:listed, %{count: 2}} = ListedModels.status(:xai, name)

      :ok = :sys.resume(server)
    end
  end

  describe "a failed read" do
    test "with no list read yet, the shipped list is offered and the failure said", ctx do
      fetch = fn provider, _opts -> {:error, "#{provider} invented failure"} end

      log =
        capture_log(fn ->
          {server, name} = start!(ctx, fetch: fetch)
          run_boot_cycle!(server)

          assert ListedModels.offered(:openai, name) == ModelCatalog.models_for(:openai)
          assert ListedModels.status(:openai, name) == {:built_in, "openai invented failure"}
        end)

      assert log =~ "model lists: the openai list was not read: openai invented failure"
    end

    test "after a good one keeps it, and the failure is logged once as it starts and ends",
         ctx do
      # The read at start is cycle 1; cycles 2 and 3 fail; cycle 4 reads again.
      cycles = :counters.new(1, [])
      :counters.add(cycles, 1, 1)
      good = listing(self())

      fetch = fn provider, opts ->
        case :counters.get(cycles, 1) do
          cycle when cycle in [2, 3] -> {:error, "#{provider} invented failure #{cycle}"}
          _good -> good.(provider, opts)
        end
      end

      {server, name} = start!(ctx, fetch: fetch)

      next = run_boot_cycle!(server)

      log =
        capture_log(fn ->
          next = run_cycle!(server, next, cycles)

          assert ListedModels.status(:openai, name) ==
                   {:listed, %{count: 3, read_at: @at, failure: "openai invented failure 2"}}

          assert Enum.map(ListedModels.offered(:openai, name), & &1.id) == @lists.openai

          next = run_cycle!(server, next, cycles)

          assert ListedModels.status(:openai, name) ==
                   {:listed, %{count: 3, read_at: @at, failure: "openai invented failure 3"}}

          run_cycle!(server, next, cycles)

          assert ListedModels.status(:openai, name) ==
                   {:listed, %{count: 3, read_at: @at, failure: nil}}
        end)

      assert count(log, "the openai list was not read") == 1
      assert log =~ "the openai list was not read: openai invented failure 2"
      assert count(log, "the openai list was read again after 2 failed reads") == 1
    end

    test "a read that crashes or answers nonsense is a failure, and the process lives on", ctx do
      good = listing(self())

      fetch = fn
        :openai, _opts -> raise "an invented crash"
        :anthropic, _opts -> :nonsense
        provider, opts -> good.(provider, opts)
      end

      capture_log(fn ->
        {server, name} = start!(ctx, fetch: fetch)
        run_boot_cycle!(server)

        assert {:built_in, crashed} = ListedModels.status(:openai, name)
        assert crashed =~ "stopped before it answered"
        assert {:built_in, nonsense} = ListedModels.status(:anthropic, name)
        assert nonsense =~ "answered something Fermix cannot read"
        assert {:listed, %{count: 2}} = ListedModels.status(:xai, name)
        assert Process.alive?(server)
      end)
    end

    test "a read that does not answer is stopped at the cycle's bound", ctx do
      test = self()
      good = listing(test)

      fetch = fn
        :openai, _opts ->
          send(test, {:hanging, self()})

          receive do
            :never -> {:ok, []}
          end

        provider, opts ->
          send(test, {:answering, provider, self()})
          good.(provider, opts)
      end

      capture_log(fn ->
        {server, name} = start!(ctx, fetch: fetch)
        assert_receive {:armed, {:cycle, _token} = boot, _delay}
        send(server, boot)

        assert_receive {:armed, {:cutoff, _token} = cutoff, 60_000}
        assert_receive {:hanging, reader}
        monitor = Process.monitor(reader)
        await_monitored_by!(reader)
        await_answered!(server, [:anthropic, :xai])
        refute_received {:armed, {:cycle, _token}, _delay}

        send(server, cutoff)
        assert_receive {:DOWN, ^monitor, :process, ^reader, :killed}
        assert_receive {:armed, {:cycle, _token}, @day_ms}

        assert {:built_in, sentence} = ListedModels.status(:openai, name)
        assert sentence =~ "did not answer within 60 seconds"
        assert {:listed, %{count: 2}} = ListedModels.status(:anthropic, name)
      end)
    end
  end

  # No key, or a sign-in: no request was made, by design, so it is not a failed
  # read. The log-absence asserts below are why this module is not async.
  describe "a provider not asked" do
    @not_asked "OpenAI has no API key that loaded, so its own model list is not read"

    test "logs nothing and says why the built-in list is offered", ctx do
      good = listing(self())

      fetch = fn
        :openai, _opts -> {:not_asked, @not_asked}
        provider, opts -> good.(provider, opts)
      end

      log =
        capture_log(fn ->
          {server, name} = start!(ctx, fetch: fetch)
          run_boot_cycle!(server)

          assert ListedModels.status(:openai, name) == {:built_in, @not_asked}
          assert ListedModels.offered(:openai, name) == ModelCatalog.models_for(:openai)
          assert {:listed, %{count: 2}} = ListedModels.status(:xai, name)
        end)

      refute log =~ "model lists"
    end

    test "drops a list held from earlier, and a read after it is no recovery", ctx do
      # The read at start is cycle 1; cycle 2 is not asked; cycle 3 reads again.
      cycles = :counters.new(1, [])
      :counters.add(cycles, 1, 1)
      good = listing(self())

      fetch = fn provider, opts ->
        if :counters.get(cycles, 1) == 2,
          do: {:not_asked, "#{provider} invented sign-in"},
          else: good.(provider, opts)
      end

      log =
        capture_log(fn ->
          {server, name} = start!(ctx, fetch: fetch)
          next = run_boot_cycle!(server)
          next = run_cycle!(server, next, cycles)

          assert ListedModels.status(:openai, name) == {:built_in, "openai invented sign-in"}
          assert ListedModels.offered(:openai, name) == ModelCatalog.models_for(:openai)

          run_cycle!(server, next, cycles)

          assert ListedModels.status(:openai, name) ==
                   {:listed, %{count: 3, read_at: @at, failure: nil}}
        end)

      refute log =~ "model lists"
    end
  end

  describe "where it reads nothing" do
    test "a device or a candidate engine arms no read and says why", ctx do
      for role <- [%{role: :device, primary: "fermix-vm"}, %{role: :candidate, primary: nil}] do
        {server, name} = start!(ctx, fetch: listing(self()), role: role)
        _state = :sys.get_state(server)

        refute_received {:armed, _message, _delay}
        {:error, {:device_role, sentence}} = Role.admit(role)
        assert ListedModels.status(:openai, name) == {:built_in, sentence}
        assert ListedModels.offered(:openai, name) == ModelCatalog.models_for(:openai)
        stop_supervised!(ListedModels)
      end
    end

    # Under `mix test` a process reads nothing by itself: only one handed both
    # a fetch and a timer by its test arms a read.
    test "under mix test, a process not handed its own fetch arms nothing", ctx do
      {server, name} = start!(ctx, [])
      _state = :sys.get_state(server)

      refute_received {:armed, _message, _delay}
      assert ListedModels.status(:openai, name) == {:built_in, "not read yet"}
    end

    test "a stopped process leaves no list behind", ctx do
      {server, name} = start!(ctx, fetch: listing(self()))
      run_boot_cycle!(server)
      assert {:listed, _read} = ListedModels.status(:openai, name)

      stop_supervised!(ListedModels)

      assert ListedModels.status(:openai, name) == :not_running
      assert ListedModels.offered(:openai, name) == ModelCatalog.models_for(:openai)
    end
  end

  # Cascade roots: under the core tree's `:rest_for_one`, a crash here would
  # restart every child after it. What it is handed and what its reads answer
  # must end no process.
  test "under a rest_for_one parent, nothing it is handed restarts it or a child after it",
       ctx do
    test = self()

    fetch = fn
      :openai, _opts -> raise "an invented crash"
      :anthropic, _opts -> {:ok, [:not_an_id]}
      :xai, _opts -> exit(:invented)
    end

    children = [
      {ListedModels, listed_opts(ctx, unique_name(), test, fetch: fetch)},
      %{id: :after, start: {Agent, :start_link, [fn -> :after end]}}
    ]

    parent =
      start_supervised!(%{
        id: :parent,
        start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
        type: :supervisor
      })

    before = Supervisor.which_children(parent)
    [{_id, server, _type, _modules}] = Enum.filter(before, &(elem(&1, 0) == ListedModels))

    capture_log(fn ->
      send(server, :unexpected)
      send(server, {make_ref(), :a_reply_to_nothing})
      send(server, {:cycle, make_ref()})
      send(server, {:cutoff, make_ref()})
      run_boot_cycle!(server)
    end)

    assert Supervisor.which_children(parent) == before
  end

  describe "where it runs" do
    # Late in the core tree (`:rest_for_one`), just before the cue tree, which
    # stays last: a crash of it restarts only the cue tree. A candidate keeps
    # none of it, and only a daemon reads.
    setup do
      cues = Application.get_env(:fermix_core, :cues)
      memory = Application.get_env(:fermix_core, :memory)

      on_exit(fn ->
        restore_env(:cues, cues)
        restore_env(:memory, memory)
      end)

      # The cue tree in the list, so its place beside this one shows.
      Application.put_env(:fermix_core, :cues, enabled: true)
      Application.put_env(:fermix_core, :memory, enabled: true)
    end

    test "a daemon's tree has it right before the cue tree in every role but a candidate's" do
      for {role, kept?} <- [primary: true, device: true, candidate: false] do
        daemon = tree_ids(role, true)
        assert ListedModels in daemon == kept?, "#{role}"
        if kept?, do: assert(after_it(daemon) == Role.children([CuesSupervisor], role), "#{role}")
        refute ListedModels in tree_ids(role, false), "#{role}"
      end

      primary = tree_ids(:primary, true)
      assert after_it(primary) == [CuesSupervisor]
      assert primary |> Enum.take_while(&(&1 != ListedModels)) |> List.last() == SnapshotScheduler
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore_env(key, value), do: Application.put_env(:fermix_core, key, value)

  defp after_it(ids), do: ids |> Enum.drop_while(&(&1 != ListedModels)) |> tl()

  defp tree_ids(role, daemon?) do
    Egress.new([])
    |> CoreApplication.supervision_children(role, daemon?)
    |> Enum.map(&Supervisor.child_spec(&1, []).id)
  end

  defp start!(ctx, opts) do
    name = unique_name()
    server = start_supervised!({ListedModels, listed_opts(ctx, name, self(), opts)})
    {server, name}
  end

  defp listed_opts(ctx, name, test, opts) do
    timer = fn _pid, message, delay ->
      send(test, {:armed, message, delay})
      make_ref()
    end

    Keyword.merge(
      [name: name, role: @primary, now: fn -> @at end, task_supervisor: ctx.tasks, timer: timer],
      opts
    )
  end

  defp listing(test) do
    fn provider, opts ->
      send(test, {:fetched, provider, opts})
      {:ok, Map.fetch!(@lists, provider)}
    end
  end

  # The read armed at start, delivered by hand; answers the next cycle, which
  # is armed only once every read of this one has settled and been published.
  defp run_boot_cycle!(server) do
    assert_receive {:armed, {:cycle, _token} = boot, _delay}
    send(server, boot)
    assert_receive {:armed, {:cycle, _token} = next, @day_ms}
    next
  end

  defp run_cycle!(server, cycle, cycles) do
    :counters.add(cycles, 1, 1)
    send(server, cycle)
    assert_receive {:armed, {:cycle, _token} = next, @day_ms}
    next
  end

  # Another process ends the reader, so the cutoff goes only once the reader
  # holds the test's monitor ("Tests under load").
  defp await_monitored_by!(pid) do
    {:monitored_by, watchers} = Process.info(pid, :monitored_by)
    assert self() in watchers
  end

  # The cutoff stops every read still out, so it goes only once these have
  # answered: a read's task sends its answer before it ends, and the call
  # after its end is served behind that answer.
  defp await_answered!(server, providers) do
    for provider <- providers do
      assert_receive {:answering, ^provider, task}
      ended = Process.monitor(task)
      assert_receive {:DOWN, ^ended, :process, ^task, _reason}
    end

    _state = :sys.get_state(server)
    :ok
  end

  defp count(log, text), do: length(String.split(log, text)) - 1

  defp unique_name, do: :"listed_models_#{System.unique_integer([:positive])}"
end
