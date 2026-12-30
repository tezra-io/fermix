defmodule FermixCore.Trace.KeepAllTest do
  @moduledoc """
  The owner's switch to keep every trace (`[fermix_core.trace_retention]
  keep_all = true`): while it is on, a retention pass removes nothing, neither
  the days past the store's bounds nor, on an Always On server, the bodies of
  earlier days. It still closes the files of earlier days. Each pass reads the
  switch afresh, so turning it off needs no restart: the next pass removes what
  the bounds no longer keep. Every tree is built under a test-marked temporary
  directory and the clock is injected. The switch is injected too, but for the
  one case that proves Trace's default reads the setting the boot hydrated,
  which sets the application environment and restores it.
  """

  # async: false: the log cases count lines, a module level is VM-wide, and one
  # case sets the application environment.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Trace
  alias FermixTestSupport.SafeRm

  @today ~D[2026-10-30]

  setup do
    base = SafeRm.make_tmp_dir!("trace-keep-all")
    on_exit(fn -> SafeRm.rm_rf!(base) end)
    clock = start_supervised!({Agent, fn -> @today end}, id: :clock)
    switch = start_supervised!({Agent, fn -> true end}, id: :switch)
    name = :"trace_keep_all_#{System.unique_integer([:positive])}"

    opts = [
      base_dir: base,
      name: name,
      today: fn -> Agent.get(clock, & &1) end,
      keep_all: fn -> Agent.get(switch, & &1) end
    ]

    %{base: base, clock: clock, switch: switch, name: name, opts: opts}
  end

  defp day!(base, date) do
    dir = Path.join(base, Date.to_iso8601(date))
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "llm_call.jsonl"), ~s({"event":"call"}\n))
    dir
  end

  defp server_day!(base, date) do
    dir = day!(base, date)
    File.write!(Path.join(dir, "llm_call.bodies.jsonl"), ~s({"output":"Four lanterns."}\n))
    dir
  end

  defp names(dir), do: dir |> File.ls!() |> Enum.sort()

  defp days(base) do
    base
    |> File.ls!()
    |> Enum.filter(&match?({:ok, _date}, Date.from_iso8601(&1)))
    |> Enum.sort()
  end

  defp restore_trace_retention({:ok, value}),
    do: Application.put_env(:fermix_core, :trace_retention, value)

  defp restore_trace_retention(:error), do: Application.delete_env(:fermix_core, :trace_retention)

  defp pass!(name) do
    send(name, :retention)
    :sys.get_state(name)
  end

  test "keeps the days past the bounds and an old day's bodies, and the pass after the switch goes off removes them",
       %{base: base, switch: switch, name: name, opts: opts} do
    day!(base, ~D[2026-09-01])
    old_bodies = server_day!(base, ~D[2026-10-20])
    start_supervised!({Trace, Keyword.merge(opts, timer_enabled: false, separate_bodies: true)})

    pass!(name)

    assert days(base) == ["2026-09-01", "2026-10-20"]
    assert names(old_bodies) == ["llm_call.bodies.jsonl", "llm_call.jsonl"]

    Agent.update(switch, fn _ -> false end)
    pass!(name)

    assert days(base) == ["2026-10-20"]
    assert names(old_bodies) == ["llm_call.jsonl"]
  end

  test "the pass Trace runs when it starts keeps everything", %{
    base: base,
    name: name,
    opts: opts
  } do
    day!(base, ~D[2026-09-01])
    server_day!(base, ~D[2026-10-20])
    start_supervised!({Trace, Keyword.merge(opts, timer_enabled: true, separate_bodies: true)})
    :sys.get_state(name)

    assert days(base) == ["2026-09-01", "2026-10-20"]
    assert "llm_call.bodies.jsonl" in names(Path.join(base, "2026-10-20"))
  end

  # The boot hydrates `[fermix_core.trace_retention]` into the application
  # environment before any application starts (`config/runtime.exs`), and with
  # no reader given Trace reads it there, so the first pass already keeps.
  test "with no reader given, Trace reads the setting from the application environment", %{
    base: base,
    name: name,
    opts: opts
  } do
    previous = Application.fetch_env(:fermix_core, :trace_retention)
    on_exit(fn -> restore_trace_retention(previous) end)
    Application.put_env(:fermix_core, :trace_retention, keep_all: true)
    day!(base, ~D[2026-09-01])

    start_supervised!(
      {Trace, opts |> Keyword.delete(:keep_all) |> Keyword.put(:timer_enabled, true)}
    )

    :sys.get_state(name)

    assert days(base) == ["2026-09-01"]
  end

  test "only true keeps: any other answer is the bounds", %{base: base, name: name, opts: opts} do
    day!(base, ~D[2026-09-01])
    opts = Keyword.merge(opts, timer_enabled: false, keep_all: fn -> "true" end)
    start_supervised!({Trace, opts})

    pass!(name)

    assert days(base) == []
  end

  test "a pass that keeps still closes the files of earlier days",
       %{base: base, clock: clock, name: name, opts: opts} do
    # A file opened through the file server, whose handle is a process, so its
    # close is seen; Trace's own files are raw.
    Agent.update(clock, fn _ -> ~D[2026-10-01] end)
    opts = Keyword.merge(opts, timer_enabled: false, open: &File.open(&1, [:append, :binary]))
    start_supervised!({Trace, opts})
    Trace.record(:llm_call, "main", %{n: 1}, server: name)
    [{{~D[2026-10-01], :llm_call}, handle}] = Map.to_list(:sys.get_state(name).handles)
    ref = Process.monitor(handle)

    Agent.update(clock, fn _ -> @today end)
    send(name, :retention)

    assert_receive {:DOWN, ^ref, :process, ^handle, _reason}
    assert :sys.get_state(name).handles == %{}
    assert days(base) == ["2026-10-01"]
  end

  test "a non-function reader is refused when Trace starts", %{opts: opts} do
    assert_raise ArgumentError, ~r/:keep_all must be a zero-arity function/, fn ->
      Trace.init(Keyword.merge(opts, keep_all: true))
    end
  end

  describe "the log" do
    setup do
      Logger.put_module_level(Trace, :info)
      on_exit(fn -> Logger.delete_module_level(Trace) end)
    end

    test "says once that Trace keeps every trace, and once each time the switch changes",
         %{base: base, switch: switch, name: name, opts: opts} do
      start_supervised!({Trace, Keyword.put(opts, :timer_enabled, false)})

      log =
        capture_log([level: :info], fn ->
          pass!(name)
          pass!(name)
          Agent.update(switch, fn _ -> false end)
          pass!(name)
          pass!(name)
          Agent.update(switch, fn _ -> true end)
          pass!(name)
          pass!(name)
        end)

      keeps = ~r/Trace keeps every trace in #{Regex.escape(base)} and removes none/
      bounds = ~r/Trace removes traces past its bounds in #{Regex.escape(base)} again/

      assert length(Regex.scan(keeps, log)) == 2
      assert length(Regex.scan(bounds, log)) == 1
    end

    test "says nothing about the switch while it stays off", %{name: name, opts: opts} do
      opts = Keyword.merge(opts, timer_enabled: false, keep_all: fn -> false end)
      start_supervised!({Trace, opts})

      log =
        capture_log([level: :info], fn ->
          pass!(name)
          pass!(name)
        end)

      refute log =~ "keeps every trace"
      refute log =~ "past its bounds"
    end
  end
end
