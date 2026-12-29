defmodule FermixCore.TestLoadSafetyTest do
  @moduledoc """
  Ratchets on the test-writing rules of the "Tests under load" pitfall in
  AGENTS.md, read off every umbrella test file.

  A test that passes alone can still fail when the suite saturates the machine:
  it slept instead of waiting, gave an arrival a short bound, saw a global it
  did not pin, or left a process for the next test to find. Prose did not stop
  those; these scans do. Each rule keeps a budget of today's offenders per file
  in `test/test_load_safety_budget.exs`, so a file may not gain an offender, and
  a file that loses one must lower its count: the budget only shrinks. A file
  absent from the budget has a budget of zero.

  The work happens once, in `setup_all`: each file is read once, its text rules
  run, and it is parsed once, in parallel with the others, only when its text
  spells something an AST rule looks for. A whole-umbrella scan here once timed
  out on the slowest CI leg.
  """
  use ExUnit.Case, async: true

  alias FermixTestSupport.TestSourceScan

  # Beside test/support at the umbrella root, not under an app's test/: Mix
  # warns about any .exs in a test directory that is not a test or a helper.
  @budget_file Path.join(TestSourceScan.umbrella_root(), "test/test_load_safety_budget.exs")

  # Every test_helper sets `assert_receive_timeout: 2_000`.
  @suite_receive_timeout 2_000
  @sleep_calls ["Process.sleep(", ":timer.sleep("]
  @sleep_lookahead 3
  @wait_words ["await", "wait", "eventually", "until", "poll", "settle"]
  @count_params [:attempts, :tries, :retries]
  @clocks [:monotonic_time, :system_time, :os_time]
  @clock_reads ["monotonic_time(", "system_time(", "os_time(", ":timer.tc("]
  @stderr_devices [:stderr, :standard_error]
  @per_file_timeout 30_000

  @fixes %{
    sleep_then_assert:
      "wait for the effect you assert (assert_receive, a :DOWN, a bounded eventually), " <>
        "never for time; a sleep that is not a wait says why on its line: `# sleep: <reason>`",
    short_assert_receive:
      "drop the timeout for the 2 s suite default, or name a bound of 10 s or more " <>
        "for file, SQLite or process work",
    short_wait_helper_default:
      "default the helper's time bound, or its tries times the pause between them, to the " <>
        "2 s suite default or more (10 s or more for file, SQLite or process work)",
    unpinned_telemetry_attach:
      "attach through FermixTestSupport.TelemetryCapture with an :emitter or metadata pin",
    async_stderr_capture:
      "capture stderr only in an async: false module; another async test's output lands in it",
    empty_monitors_assert:
      "filter the monitors list to the {:process, pid} entries the test owns before asserting",
    clock_limit:
      "prove what came first, not how long it took: hold the slow part until the test lets " <>
        "it go, assert the reason that names the bound, or count reductions for a cost",
    hand_started_named_agent:
      "start it as the test's own with FermixTestSupport.NamedAgent.start!/2, or from a " <>
        "function a child spec under start_supervised! starts; one linked to its test is " <>
        "still registered, on its way out, when the next test looks for it",
    hand_registered_test:
      "register the test with FermixTestSupport.NamedTest.register!/1; ExUnit starts the " <>
        "next test once this one reports, while its process may still hold the name",
    settings_left_changed:
      "put `setup {FermixTestSupport.AppSettings, :restore_on_exit}` before the module's " <>
        "other setups; a save writes every section, and a hand-kept list misses some"
  }

  @rules Map.keys(@fixes)

  setup_all do
    files = TestSourceScan.test_files()
    refute files == [], "test-file glob matched nothing — every rule would pass vacuously"

    offenders =
      files
      |> Task.async_stream(&file_offenders/1, ordered: true, timeout: @per_file_timeout)
      |> Enum.flat_map(fn {:ok, found} -> found end)
      |> Enum.group_by(fn {rule, _at} -> rule end, fn {_rule, at} -> at end)

    {budget, _binding} = Code.eval_file(@budget_file)
    %{offenders: offenders, budget: budget}
  end

  test "the budget lists every rule, sorted, with positive counts", %{budget: budget} do
    assert budget |> Map.keys() |> Enum.sort() == Enum.sort(@rules)

    for {rule, counts} <- budget, {path, count} <- counts do
      assert is_binary(path) and is_integer(count) and count > 0,
             "#{rule}: #{inspect(path)} => #{inspect(count)} is not a path with a positive count"
    end

    written = budget_as_written()

    assert written ==
             written |> Enum.map(fn {rule, paths} -> {rule, Enum.sort(paths)} end) |> Enum.sort(),
           "keep #{Path.basename(@budget_file)} sorted by rule, then by path, so diffs stay clean"
  end

  # Rule 1: wait for an event, never for time.
  test "sleep_then_assert: no sleep stands in for waiting on what the test asserts", ctx do
    assert_within_budget(:sleep_then_assert, ctx)
  end

  test "clock_limit: no assertion that something took less than a time", ctx do
    assert_within_budget(:clock_limit, ctx)
  end

  # Rule 3: arrival waits are generous and named.
  test "short_assert_receive: no assert_receive bound below the suite default", ctx do
    assert_within_budget(:short_assert_receive, ctx)
  end

  test "short_wait_helper_default: no wait helper defaults below the suite default", ctx do
    assert_within_budget(:short_wait_helper_default, ctx)
  end

  # Rule 4: pin identity on every global in async tests.
  test "unpinned_telemetry_attach: async modules attach telemetry only pinned", ctx do
    assert_within_budget(:unpinned_telemetry_attach, ctx)
  end

  test "async_stderr_capture: async modules do not capture the global stderr", ctx do
    assert_within_budget(:async_stderr_capture, ctx)
  end

  # Rule 5: own exits from the start.
  test "empty_monitors_assert: no assertion that a whole monitors list is empty", ctx do
    assert_within_budget(:empty_monitors_assert, ctx)
  end

  test "hand_started_named_agent: no named Agent is linked to the test that started it", ctx do
    assert_within_budget(:hand_started_named_agent, ctx)
  end

  test "hand_registered_test: no test registers its own process by hand", ctx do
    assert_within_budget(:hand_registered_test, ctx)
  end

  test "settings_left_changed: a test that can save settings puts all of them back", ctx do
    assert_within_budget(:settings_left_changed, ctx)
  end

  # -- the ratchet ------------------------------------------------------------

  defp assert_within_budget(rule, %{offenders: offenders, budget: budget}) do
    found = Map.get(offenders, rule, [])
    allowed = Map.fetch!(budget, rule)
    counts = Enum.frequencies_by(found, fn {path, _line} -> path end)

    case over_budget(rule, found, counts, allowed) ++ under_budget(rule, counts, allowed) do
      [] -> :ok
      report -> flunk(Enum.join(report, "\n"))
    end
  end

  defp over_budget(rule, found, counts, allowed) do
    over = for {path, count} <- counts, count > Map.get(allowed, path, 0), do: path

    case Enum.filter(found, fn {path, _line} -> path in over end) do
      [] ->
        []

      lines ->
        ["#{rule} gained an offender (AGENTS.md, Known Pitfalls, \"Tests under load\")."] ++
          Enum.map(lines, fn {path, line} -> "  #{path}:#{line} — #{@fixes[rule]}" end) ++
          Enum.map(over, &"  (#{&1}: #{counts[&1]} found, budget #{Map.get(allowed, &1, 0)})")
    end
  end

  defp under_budget(rule, counts, allowed) do
    for {path, budget} <- Enum.sort(allowed), Map.get(counts, path, 0) < budget do
      "lower #{rule} for #{path} to #{Map.get(counts, path, 0)} in #{Path.basename(@budget_file)}"
    end
  end

  # The budget's rules and paths in the order the file spells them.
  defp budget_as_written do
    {:%{}, _meta, rules} = @budget_file |> File.read!() |> Code.string_to_quoted!()

    for {rule, {:%{}, _rule_meta, counts}} <- rules do
      {rule, Enum.map(counts, fn {path, _count} -> path end)}
    end
  end

  # -- one file ---------------------------------------------------------------

  defp file_offenders(file) do
    path = TestSourceScan.relative_path(file)
    source = TestSourceScan.read!(file)

    (text_findings(source) ++ ast_findings(file, source))
    |> Enum.uniq()
    |> Enum.map(fn {rule, line} -> {rule, {path, line}} end)
  end

  defp text_findings(source) do
    tag(:sleep_then_assert, sleeps_before_asserts(source)) ++
      tag(:empty_monitors_assert, empty_monitor_asserts(source))
  end

  defp ast_findings(file, source) do
    case Enum.filter(@rules, &spelled?(&1, source)) do
      [] ->
        []

      rules ->
        ast = TestSourceScan.parse!(file, source)
        Enum.flat_map(rules, &tag(&1, ast_rule(&1, ast)))
    end
  end

  defp tag(rule, lines), do: Enum.map(lines, &{rule, &1})

  # A text prefilter per AST rule: a file is parsed only when its text could
  # hold what the AST check matches.
  defp spelled?(:clock_limit, source), do: String.contains?(source, @clock_reads)
  defp spelled?(:short_assert_receive, source), do: String.contains?(source, "assert_receive")

  defp spelled?(:short_wait_helper_default, source) do
    String.contains?(source, "\\\\") and String.contains?(source, @wait_words ++ @sleep_calls)
  end

  defp spelled?(:unpinned_telemetry_attach, source) do
    String.contains?(source, ":telemetry.attach") and String.contains?(source, "async: true")
  end

  defp spelled?(:async_stderr_capture, source) do
    String.contains?(source, "capture_io") and String.contains?(source, "async: true")
  end

  defp spelled?(:settings_left_changed, source) do
    String.contains?(source, ":secret_writer") and
      not String.contains?(source, "setup {FermixTestSupport.AppSettings, :restore_on_exit}")
  end

  defp spelled?(:hand_registered_test, source),
    do: String.contains?(source, "Process.register(self()")

  defp spelled?(:hand_started_named_agent, source) do
    String.contains?(source, "Agent.start_link") and String.contains?(source, "name:")
  end

  defp spelled?(_text_rule, _source), do: false

  defp ast_rule(:clock_limit, ast), do: clock_limits(ast)
  defp ast_rule(:short_assert_receive, ast), do: lines_where(ast, &short_assert_receive?/1)

  defp ast_rule(:short_wait_helper_default, ast) do
    pauses = pauses(ast)
    lines_where(ast, &(short_wait_default?(&1) or short_counted_wait?(&1, pauses)))
  end

  defp ast_rule(:settings_left_changed, ast), do: lines_where(ast, &secret_writer_put?/1)
  defp ast_rule(:unpinned_telemetry_attach, ast), do: in_async_modules(ast, &telemetry_attach?/1)
  defp ast_rule(:async_stderr_capture, ast), do: in_async_modules(ast, &stderr_capture?/1)
  defp ast_rule(:hand_started_named_agent, ast), do: hand_started_named_agents(ast)
  defp ast_rule(:hand_registered_test, ast), do: hand_registered_tests(ast)

  # -- text rules -------------------------------------------------------------

  defp sleeps_before_asserts(source) do
    if String.contains?(source, @sleep_calls), do: sleep_offenders(code_lines(source)), else: []
  end

  # A sleep whose first assertion within the next few statements of its own
  # block is a positive one waits on time for the thing asserted. The block ends
  # where indentation drops below the sleep's. A refute first is a wait for
  # absence, and an assert_receive first already waits.
  defp sleep_offenders(lines) do
    lines
    |> Enum.with_index()
    |> Enum.filter(fn {{text, _line}, index} ->
      waiting_sleep?(text) and
        assert_follows?(text, Enum.slice(lines, index + 1, @sleep_lookahead))
    end)
    |> Enum.map(fn {{_text, line}, _index} -> line end)
  end

  # A sleep inside a one-line `fn` runs wherever that function is called (a
  # stand-in process, a slow fake), not in the test's own flow.
  defp waiting_sleep?(text) do
    case String.split(text, @sleep_calls, parts: 2) do
      [before, _after] ->
        not Regex.match?(~r/\bfn\b/, before) and not String.contains?(text, "# sleep:")

      [_no_sleep] ->
        false
    end
  end

  defp assert_follows?(sleep_text, following) do
    first_assertion =
      following
      |> Enum.take_while(fn {text, _line} -> indent(text) >= indent(sleep_text) end)
      |> Enum.find(fn {text, _line} -> Regex.match?(~r/^\s*(assert|refute)/, text) end)

    case first_assertion do
      {text, _line} -> Regex.match?(~r/^\s*assert(_in_delta)?[\s(]/, text)
      nil -> false
    end
  end

  defp empty_monitor_asserts(source) do
    if String.contains?(source, "{:monitors, []}") do
      for {text, line} <- code_lines(source), String.contains?(text, "{:monitors, []}"), do: line
    else
      []
    end
  end

  defp code_lines(source) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {text, _line} -> blank_or_comment?(text) end)
  end

  defp blank_or_comment?(text) do
    trimmed = String.trim(text)
    trimmed == "" or String.starts_with?(trimmed, "#")
  end

  defp indent(text), do: byte_size(text) - byte_size(String.trim_leading(text))

  # -- AST rules --------------------------------------------------------------

  # A test that can save settings has a keychain of its own in their place, so the call
  # that puts it there marks one.
  defp secret_writer_put?(
         {{:., _dot, [_module, :put_env]}, _meta, [:fermix_core, :secret_writer | _rest]}
       ),
       do: true

  defp secret_writer_put?(_node), do: false

  # `now - started < limit`, spelled out or under a name. A lower bound is left out, since
  # a busy machine only adds time, and so is a comparison of two points in time.
  defp clock_limits(ast) do
    names = elapsed_names(ast)
    lines_where(ast, &clock_limit?(&1, names))
  end

  defp elapsed_names(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [], fn node, acc -> {node, elapsed_name(node) ++ acc} end)

    names
  end

  defp elapsed_name({:=, _meta, [{name, _name_meta, ctx}, value]})
       when is_atom(name) and is_atom(ctx),
       do: if(elapsed?(value), do: [name], else: [])

  defp elapsed_name(
         {:=, _meta,
          [{{name, _name_meta, _ctx}, _result}, {{:., _dot, [:timer, :tc]}, _call_meta, _args}]}
       ),
       do: [name]

  defp elapsed_name(_node), do: []

  # The clock less a constant is a point in time.
  defp elapsed?({:-, _meta, [_now, back]}) when is_integer(back), do: false
  defp elapsed?({:-, _meta, [_now, {:@, _at_meta, _attribute}]}), do: false
  defp elapsed?({:-, _meta, [now, _started]}), do: any_node?(now, &clock_read?/1)
  defp elapsed?(_value), do: false

  defp clock_limit?({:assert, _meta, [claim | _message]}, names),
    do: any_node?(claim, &below_a_time?(&1, names))

  defp clock_limit?(_node, _names), do: false

  defp below_a_time?({less, _meta, [took, _limit]}, names) when less in [:<, :<=],
    do: took?(took, names)

  defp below_a_time?({more, _meta, [_limit, took]}, names) when more in [:>, :>=],
    do: took?(took, names)

  defp below_a_time?(_node, _names), do: false

  defp took?({name, _meta, ctx}, names) when is_atom(name) and is_atom(ctx), do: name in names
  defp took?(value, _names), do: elapsed?(value)

  defp clock_read?({{:., _dot, [_module, fun]}, _meta, _args}), do: fun in @clocks
  defp clock_read?(_node), do: false

  defp any_node?(ast, match?) do
    {_ast, found} = Macro.prewalk(ast, false, fn node, acc -> {node, acc or match?.(node)} end)
    found
  end

  defp short_assert_receive?({:assert_receive, _meta, [_pattern, timeout | _]}),
    do: short_literal?(timeout)

  defp short_assert_receive?(_node), do: false

  defp short_wait_default?({kind, _meta, [head | _]}) when kind in [:def, :defp],
    do: short_wait_head?(head)

  defp short_wait_default?(_node), do: false

  defp short_wait_head?({:when, _meta, [call | _guards]}), do: short_wait_head?(call)

  defp short_wait_head?({name, _meta, args}) when is_atom(name) and is_list(args) do
    String.contains?(Atom.to_string(name), @wait_words) and Enum.any?(args, &short_default?/1)
  end

  defp short_wait_head?(_head), do: false

  defp short_default?({:\\, _meta, [{param, _param_meta, _ctx}, default]}) when is_atom(param),
    do: time_param?(param) and short_literal?(default)

  defp short_default?(_arg), do: false

  # Only a parameter named for time is a time bound by itself. A count of tries
  # bounds time through the pause between them (`short_counted_wait?/2`).
  defp time_param?(param),
    do: Regex.match?(~r/timeout|deadline|within|bound|(^|_)ms$/, Atom.to_string(param))

  # A helper that asks again a counted number of times, whatever it is called:
  # its default count times the pause its body takes is how long it waits.
  defp short_counted_wait?({kind, _meta, [head | _body]}, pauses) when kind in [:def, :defp] do
    case {pauses[defined_name(head)], counted_default(head)} do
      {pause_ms, tries} when is_integer(pause_ms) and is_integer(tries) ->
        short_literal?(tries * pause_ms)

      _not_a_counted_wait ->
        false
    end
  end

  defp short_counted_wait?(_node, _pauses), do: false

  defp counted_default({:when, _meta, [call | _guards]}), do: counted_default(call)

  defp counted_default({_name, _meta, args}) when is_list(args) do
    Enum.find_value(args, fn
      {:\\, _default_meta, [{param, _param_meta, _ctx}, tries]} when is_integer(tries) ->
        if param in @count_params, do: tries

      _arg ->
        nil
    end)
  end

  defp counted_default(_head), do: nil

  # The pause each function of the file takes, by its name, over all its clauses.
  defp pauses(ast) do
    {_ast, pauses} =
      Macro.prewalk(ast, %{}, fn node, acc -> {node, Map.merge(acc, pause_of(node))} end)

    pauses
  end

  defp pause_of({kind, _meta, [head, body]}) when kind in [:def, :defp] do
    {_ast, slept} = Macro.prewalk(body, nil, fn node, acc -> {node, acc || slept_ms(node)} end)
    if slept, do: %{defined_name(head) => slept}, else: %{}
  end

  defp pause_of(_node), do: %{}

  defp slept_ms({{:., _dot, [module, :sleep]}, _meta, [ms]})
       when is_integer(ms) and
              (module == :timer or (is_tuple(module) and elem(module, 2) == [:Process])),
       do: ms

  defp slept_ms(_node), do: nil

  defp short_literal?(value), do: is_integer(value) and value < @suite_receive_timeout

  defp telemetry_attach?({{:., _meta, [:telemetry, fun]}, _call_meta, _args}),
    do: fun in [:attach, :attach_many]

  defp telemetry_attach?(_node), do: false

  defp stderr_capture?({:capture_io, _meta, [device | _]}), do: device in @stderr_devices

  defp stderr_capture?(
         {{:., _meta, [{:__aliases__, _alias_meta, [:ExUnit, :CaptureIO]}, :capture_io]},
          _call_meta, [device | _]}
       ),
       do: device in @stderr_devices

  defp stderr_capture?(_node), do: false

  # `Process.register(self(), name)` in a test's own flow. Inside an anonymous
  # function it is a process the test spawned naming itself, which is left out.
  defp hand_registered_tests(ast) do
    ast
    |> Macro.prewalk(fn
      {:fn, _meta, _clauses} -> nil
      node -> node
    end)
    |> lines_where(&registers_self?/1)
  end

  defp registers_self?(
         {{:., _meta, [{:__aliases__, _alias_meta, [:Process]}, :register]}, _call_meta,
          [{:self, _self_meta, []}, _name]}
       ),
       do: true

  defp registers_self?(_node), do: false

  # A named Agent started where the caller is linked to it. A function a child
  # spec starts is the other case, and is left out: one named `start_link`
  # (`{Module, arg}`), or one the file names in a spec's `start:` tuple.
  defp hand_started_named_agents(ast) do
    starters = [:start_link | child_start_functions(ast)]

    ast
    |> Macro.prewalk(fn node -> if defines_any?(node, starters), do: nil, else: node end)
    |> lines_where(&named_agent_start?/1)
  end

  defp child_start_functions(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [], fn
        {:start, {:{}, _meta, [_module, fun, _args]}} = node, acc when is_atom(fun) ->
          {node, [fun | acc]}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp defines_any?({kind, _meta, [head | _body]}, names) when kind in [:def, :defp],
    do: defined_name(head) in names

  defp defines_any?(_node, _names), do: false

  defp defined_name({:when, _meta, [call | _guards]}), do: defined_name(call)
  defp defined_name({name, _meta, _args}) when is_atom(name), do: name
  defp defined_name(_head), do: nil

  defp named_agent_start?(
         {{:., _meta, [{:__aliases__, _alias_meta, [:Agent]}, :start_link]}, _call_meta, args}
       ) do
    case List.last(args) do
      opts when is_list(opts) -> Keyword.keyword?(opts) and Keyword.has_key?(opts, :name)
      _other -> false
    end
  end

  defp named_agent_start?(_node), do: false

  defp in_async_modules(ast, match?) do
    ast
    |> TestSourceScan.modules()
    |> Enum.filter(fn {_name, body} -> TestSourceScan.async_module?(body) end)
    |> Enum.flat_map(fn {_name, body} -> lines_where(body, match?) end)
    |> Enum.uniq()
  end

  defp lines_where(ast, match?) do
    {_ast, lines} =
      Macro.prewalk(ast, [], fn node, acc ->
        if match?.(node), do: {node, [node_line(node) | acc]}, else: {node, acc}
      end)

    Enum.reverse(lines)
  end

  defp node_line({_form, meta, _args}), do: Keyword.fetch!(meta, :line)
end
