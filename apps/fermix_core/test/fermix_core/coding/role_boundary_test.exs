defmodule FermixCore.Coding.RoleBoundaryTest do
  @moduledoc """
  The coding modules are split by where they run. `Coding.Store.*` runs
  inside a store's single writer: `Harness.MachineStore` for
  `device/coding.db`, `Memory.Repo` for the coding tables in `memory.db`.
  A call from there back to its own store process waits on itself
  (`:calling_self`), so no in-store module names either store process, and
  none names a `Coding.Home` or `Coding.Executor` module, which do.
  `Coding.Home.*` runs on the home and `Coding.Executor.*` on the computer
  that runs the CLI. A home module reaches `memory.db` through `Memory.Repo`
  and an executor module `device/coding.db` through `MachineStore`. The
  calls across, nearly all for the home computer's own executor in the same
  VM, are listed by module, function and store operation, and the list only
  shrinks.

  Eight modules serve more than one role and stay at `Coding.*`:
  `Coding.Protocol` (the wire vocabulary and its handles),
  `Coding.AppWords` (what an app says it draws),
  `Coding.Telemetry` (the run events every role emits), `Coding.Deflate`,
  `Coding.Recap` (what a recap may hold: the executor cleans one by it, and
  the home checks what a computer sends by it), `Coding.Usage` (the one form
  of what is left of a harness's plan), and `Coding.Harness` and
  `Coding.Harnesses` (what is asked of a harness, and the list of them). They
  name no role module and no store process. `Coding.Executor` itself is the
  executor's entry point, which both routes reach.

  `Coding.Harness.*` is one module for each harness. It may reach the executor
  modules that speak its program's protocol. Every role asks it, an in-store
  module included, which wants a harness's name, so it names no store process
  and no home or in-store module.

  The store processes' own code runs in their writers too:
  `Harness.MachineStore` and its SQL, `Memory.Repo` and its coding files.
  They call a home or executor module only through the few calls listed
  here, each of which reaches no store.

  A module names another by an alias or by its full name. Both are read
  from the parsed source with aliases resolved, a chained alias included,
  so a doc string or comment that mentions a module is prose and passes.
  """

  use ExUnit.Case, async: true

  alias FermixTestSupport.TestSourceScan

  @coding "apps/fermix_core/lib/fermix_core/coding"
  @roles ["home", "executor", "store", "harness"]
  @shared [
    "app_words.ex",
    "deflate.ex",
    "harness.ex",
    "harnesses.ex",
    "protocol.ex",
    "recap.ex",
    "telemetry.ex",
    "usage.ex"
  ]
  @root ["executor.ex" | @shared]
  @store_processes ["FermixCore.Harness.MachineStore", "FermixCore.Memory.Repo"]
  @lib "apps/fermix_core/lib/fermix_core"
  # The store processes' own code, which runs in their writers too:
  # `MachineStore` and its SQL, `Memory.Repo` and its coding files.
  @store_process_files [
    "harness/machine_store.ex",
    "harness/machine_store/sql.ex",
    "memory/repo.ex"
  ]
  # The home and executor functions a store process calls from its writer.
  # None reaches a store: a signal sent through `Coding.Registry`, a copy
  # removed from disk, or this boot's identity read. The list only shrinks:
  # a call not on it fails, and so does an entry no store process makes.
  @writer_calls [
    {"harness/machine_store.ex", "FermixCore.Coding.Executor.Activity", :announce_status},
    {"harness/machine_store.ex", "FermixCore.Coding.Executor.Activity", :exchanged},
    {"harness/machine_store.ex", "FermixCore.Coding.Executor.Attachments", :release},
    {"harness/machine_store.ex", "FermixCore.Coding.Executor.BootIdentity", :read},
    {"harness/machine_store.ex", "FermixCore.Coding.Home.Follow", :reconcile}
  ]

  # The calls across the Home and Executor split. A home module reaches
  # `memory.db` through `Memory.Repo` and an executor module `device/coding.db`
  # through `MachineStore`; these are the only calls across, by module,
  # function and store operation. The list only shrinks: a call not on it
  # fails, and so does an entry no module makes.
  @cross_role [
    # The home computer runs its own executor in the same VM, and the home
    # reaches it directly: `Service` opens the local store, answers for its
    # files, capacity, sign-in and host, and stops its turns when the
    # feature is turned off; `Sync` drains the local journal into
    # `memory.db`, names its own sessions for an inbox (`names/2` asks a
    # linked computer over its link) and tells its own store which projects
    # keep recaps (a linked computer's watch tells it); `Cutover` moves the old ledger into
    # `device/coding.db` once.
    {"home/cutover.ex", "FermixCore.Harness.MachineStore", {:operation, :import_ledger}},
    {"home/cutover.ex", "FermixCore.Harness.MachineStore", {:operation, :placement}},
    {"home/service.ex", "FermixCore.Coding.Executor.Attachments", :admit},
    {"home/service.ex", "FermixCore.Coding.Executor.Attachments", :offer},
    {"home/service.ex", "FermixCore.Coding.Executor.Capacity", :facts},
    {"home/service.ex", "FermixCore.Coding.Executor.Capacity", :total},
    {"home/service.ex", "FermixCore.Coding.Executor.Challenge", :surface},
    {"home/service.ex", "FermixCore.Coding.Executor.Host", :passive},
    {"home/service.ex", "FermixCore.Coding.Executor.Index", nil},
    {"home/service.ex", "FermixCore.Coding.Executor.Live", :revoke},
    {"home/service.ex", "FermixCore.Harness.MachineStore", {:operation, :activate_store}},
    {"home/sync.ex", "FermixCore.Harness.MachineStore", {:operation, {:catalog, :names}}},
    {"home/sync.ex", "FermixCore.Harness.MachineStore", {:operation, {:journal, :ack}}},
    {"home/sync.ex", "FermixCore.Harness.MachineStore", {:operation, {:journal, :pending}}},
    {"home/sync.ex", "FermixCore.Harness.MachineStore", {:operation, {:journal, :waiting}}},
    {"home/sync.ex", "FermixCore.Harness.MachineStore", {:operation, {:recaps, :projects}}},
    # The executor's half of that same local path: a turn status the home
    # records (input needed, resolved, stopping, an outcome) is drained to
    # it at once (`publish/3`, for a scope that carries the home's `:repo`),
    # the built-in presets run on the home computer against its
    # `Memory.Repo`, and a change in what the executor watches, a recap
    # that is ready, or a request of the owner's terminal that came, was
    # answered or ended, wakes the home's follow (a signal through
    # `Coding.Registry`).
    {"executor/activity.ex", "FermixCore.Coding.Home.Sync", :committed},
    {"executor/activity.ex", "FermixCore.Coding.Home.Sync", :flush},
    {"executor/index.ex", "FermixCore.Coding.Home.Follow", :reconcile},
    {"executor/recaps.ex", "FermixCore.Coding.Home.Follow", :reconcile},
    {"executor/terminal_requests.ex", "FermixCore.Coding.Home.Follow", :reconcile},
    {"executor/preset.ex", "FermixCore.Coding.Home.Cutover", :ensure},
    {"executor/preset.ex", "FermixCore.Memory.Repo", nil},
    # The home's own sessions write to each other on it: the access a message
    # was sent under is checked again as every stored Code binding is, and a
    # session's list of the others names their projects, which only the home
    # keeps.
    {"executor/grant.ex", "FermixCore.Coding.Home.Service", :resume},
    {"executor/session_tools.ex", "FermixCore.Coding.Home.Projects", :labels},
    # Signals through `Coding.Registry`, and who listens there: no store.
    {"home/follow.ex", "FermixCore.Coding.Executor.Activity", :announce},
    {"home/follow.ex", "FermixCore.Coding.Executor.Activity", :heard?},
    {"home/follow.ex", "FermixCore.Coding.Executor.Activity", :signal},
    {"home/route.ex", "FermixCore.Coding.Executor.Activity", :signal},
    {"home/service.ex", "FermixCore.Coding.Executor.Activity", :announce},
    {"home/sync.ex", "FermixCore.Coding.Executor.Activity", :announce},
    {"home/sync.ex", "FermixCore.Coding.Executor.Activity", :heard?},
    {"home/sync.ex", "FermixCore.Coding.Executor.Activity", :progress},
    {"home/sync.ex", "FermixCore.Coding.Executor.Activity", :signal},
    {"home/sync.ex", "FermixCore.Coding.Executor.Activity", :tail},
    # The executor's link parser and signal bound, which the home applies to
    # what it reads.
    {"home/route.ex", "FermixCore.Coding.Executor.Link", :parse},
    {"home/sync.ex", "FermixCore.Coding.Executor.Sync", :max_signals}
  ]

  setup_all do
    root = TestSourceScan.umbrella_root()
    dir = Path.join(root, @coding)

    parsed =
      for file <- TestSourceScan.files_under(dir, [".ex"]), into: %{} do
        path = TestSourceScan.relative_path(file)
        {Path.relative_to(file, dir), TestSourceScan.parse!(path, TestSourceScan.read!(file))}
      end

    lib = Path.join(root, @lib)

    coding_repo =
      lib
      |> Path.join("memory/repo")
      |> TestSourceScan.files_under([".ex"])
      |> Enum.filter(&String.starts_with?(Path.basename(&1), "coding_"))
      |> Enum.map(&Path.relative_to(&1, lib))

    processes =
      for file <- @store_process_files ++ coding_repo, into: %{} do
        path = Path.join(@lib, file)
        {file, TestSourceScan.parse!(path, TestSourceScan.read!(Path.join(root, path)))}
      end

    %{parsed: parsed, processes: processes}
  end

  test "no in-store module names a store process or a home or executor module", %{parsed: parsed} do
    found = report(parsed, &String.starts_with?(&1, "store/"), ["Home", "Executor"])

    assert found == [],
           "An in-store module runs inside the store process that calls it; naming that " <>
             "process, or a home or executor module that reaches it, waits on itself. Move " <>
             "the code that reaches a store into Coding.Home or Coding.Executor:\n" <>
             Enum.join(found, "\n")
  end

  test "a store process calls a home or executor module only through the listed calls that reach no store",
       %{processes: processes} do
    made =
      for {file, ast} <- processes,
          {module, function} <- calls(ast),
          role_module?(module, ["Home", "Executor"]),
          uniq: true,
          do: {file, module, function}

    unlisted = Enum.sort(made -- @writer_calls)
    unused = Enum.sort(@writer_calls -- made)

    assert unlisted == [],
           "A store process runs this in its own writer, where a home or executor module " <>
             "that reaches a store waits on itself. Have the store's caller do it, or, if it " <>
             "reaches no store, list it with why:\n" <> Enum.map_join(unlisted, "\n", &inspect/1)

    assert unused == [],
           "No store process makes these listed calls any more; take them off the list:\n" <>
             Enum.map_join(unused, "\n", &inspect/1)
  end

  test "a home module reaches the computer's store or an executor module, and an executor module the home's store or a home module, only through the listed calls",
       %{parsed: parsed} do
    made =
      for {file, ast} <- parsed,
          [role, _file] <- [Path.split(file)],
          {module, call} <- calls(ast),
          crosses?(role, module),
          uniq: true,
          do: {file, module, call}

    unlisted = Enum.sort(made -- @cross_role)
    unused = Enum.sort(@cross_role -- made)

    assert unlisted == [],
           "A home module reaches the records through Memory.Repo and an executor module " <>
             "through MachineStore. A call across, to the other role's store or modules, " <>
             "is listed with the local path it serves:\n" <>
             Enum.map_join(unlisted, "\n", &inspect/1)

    assert unused == [],
           "No module makes these listed calls across the roles any more; take them off " <>
             "the list:\n" <> Enum.map_join(unused, "\n", &inspect/1)
  end

  test "the call scan names each remote call and each module named outside a call" do
    source = """
    defmodule FermixCore.Harness.Planted do
      alias FermixCore.Coding
      alias Coding.Executor.Activity
      alias FermixCore.Coding.Home.{Follow, Sync}

      def a(scope), do: Activity.publish(scope, %{}, :completed)
      def b(opts), do: Enum.each([opts], &Follow.reconcile/1)
      def c, do: {Sync, :"Elixir.FermixCore.Coding.Executor.Live"}
      def d(s), do: Coding.Home.Route.call(s, Activity.announce(s, {}))
    end
    """

    found =
      "planted.ex"
      |> TestSourceScan.parse!(source)
      |> calls()
      |> Enum.filter(fn {module, _} -> role_module?(module, ["Home", "Executor"]) end)
      |> Enum.sort()

    assert found == [
             {"FermixCore.Coding.Executor.Activity", :announce},
             {"FermixCore.Coding.Executor.Activity", :publish},
             {"FermixCore.Coding.Executor.Live", nil},
             {"FermixCore.Coding.Home.Follow", :reconcile},
             {"FermixCore.Coding.Home.Route", :call},
             {"FermixCore.Coding.Home.Sync", nil}
           ]
  end

  test "the call scan names a store process's call by its operation" do
    source = """
    defmodule FermixCore.Coding.Home.Planted do
      alias FermixCore.Harness
      alias Harness.MachineStore
      alias FermixCore.Memory.Repo

      def a(s), do: MachineStore.operation({:catalog, {:names, s, []}}, server: s.store)
      def b(s, plan), do: MachineStore.operation({:import_ledger, plan}, server: s.store)
      def c(s, op), do: {MachineStore.operation(:placement), MachineStore.operation(op)}
      def d(s, e), do: {Repo.coding({:journal, {:ack, e}}), Repo.coding({:change, s, e, nil})}
      def e(s), do: {MachineStore.operation({:binding, :revoke}), Repo.revoke(s), Repo}
    end
    """

    found =
      "planted.ex"
      |> TestSourceScan.parse!(source)
      |> calls()
      |> Enum.filter(fn {module, _} -> module in @store_processes end)
      |> Enum.sort()

    assert found == [
             {"FermixCore.Harness.MachineStore", {:operation, :import_ledger}},
             {"FermixCore.Harness.MachineStore", {:operation, nil}},
             {"FermixCore.Harness.MachineStore", {:operation, :placement}},
             {"FermixCore.Harness.MachineStore", {:operation, {:binding, :revoke}}},
             {"FermixCore.Harness.MachineStore", {:operation, {:catalog, :names}}},
             {"FermixCore.Memory.Repo", nil},
             {"FermixCore.Memory.Repo", :revoke},
             {"FermixCore.Memory.Repo", {:coding, :change}},
             {"FermixCore.Memory.Repo", {:coding, {:journal, :ack}}}
           ]
  end

  test "no shared module names a store process or a role module", %{parsed: parsed} do
    found = report(parsed, &(&1 in @shared), ["Home", "Executor", "Store"])

    assert found == [],
           "A shared coding module serves every role, so it names none of them and no " <>
             "store process:\n" <> Enum.join(found, "\n")
  end

  test "no harness's module names a store process, or a home or in-store module", %{
    parsed: parsed
  } do
    found = report(parsed, &String.starts_with?(&1, "harness/"), ["Home", "Store"])

    assert found == [],
           "A store asks a harness's module for its name from inside its own writer, where a " <>
             "call back to that store waits on itself. Answer from what the caller gives:\n" <>
             Enum.join(found, "\n")
  end

  test "every coding module sits in its role's folder, or is the entry point or shared",
       %{parsed: parsed} do
    misplaced =
      for {file, ast} <- parsed,
          {name, _body} <- TestSourceScan.modules(ast),
          not placed?(file, name),
          do: "#{@coding}/#{file}: #{name}"

    assert misplaced == [],
           "A coding module lives in #{Enum.join(@roles, "/, ")}/ under its role's namespace; " <>
             "only #{Enum.join(@root, ", ")} sit at the root:\n" <> Enum.join(misplaced, "\n")
  end

  test "the scan finds a planted store process and role module, by alias and by full name" do
    source = """
    defmodule FermixCore.Coding.Store.Planted do
      @moduledoc "Mentions FermixCore.Memory.Repo and Coding.Home.Route only in prose."
      alias FermixCore.Harness.MachineStore
      alias FermixCore.{Coding.Home.Route, Memory}
      alias FermixCore.Coding.Executor.Folders, as: Handles
      alias FermixCore.Coding.Store.Journal

      def a, do: MachineStore.operation(:placement)
      def b, do: Memory.Repo.coding(:store)
      def c, do: {Route, Handles, FermixCore.Coding.Executor, Journal}
      def d, do: :"Elixir.FermixCore.Memory.Repo"
      def e, do: FermixCore.Harness.MachineStore.Sql
    end
    """

    ast = TestSourceScan.parse!("planted.ex", source)

    assert forbidden(ast, ["Home", "Executor"]) == [
             "FermixCore.Coding.Executor",
             "FermixCore.Coding.Executor.Folders",
             "FermixCore.Coding.Home.Route",
             "FermixCore.Harness.MachineStore",
             "FermixCore.Memory.Repo"
           ]

    assert placed?("store/planted.ex", "FermixCore.Coding.Store.Planted")
    refute placed?("store/planted.ex", "FermixCore.Coding.Home.Planted")
    refute placed?("planted.ex", "FermixCore.Coding.Planted")
  end

  test "the scan finds a store process and role module named through a chained alias" do
    source = """
    defmodule FermixCore.Coding.Store.Chained do
      alias FermixCore.Harness
      alias Harness.MachineStore
      alias FermixCore.Coding
      alias Coding.Home.Route
      alias Coding.{Executor.Live, Store.Journal}
      alias FermixCore.Memory, as: Stores
      alias Stores.Repo, as: Home

      def a, do: MachineStore.operation(:placement)
      def b, do: {Route, Live, Journal, Home}
    end
    """

    ast = TestSourceScan.parse!("chained.ex", source)

    assert forbidden(ast, ["Home", "Executor"]) == [
             "FermixCore.Coding.Executor.Live",
             "FermixCore.Coding.Home.Route",
             "FermixCore.Harness.MachineStore",
             "FermixCore.Memory.Repo"
           ]
  end

  defp report(parsed, pick, roles) do
    for {file, ast} <- Enum.sort(parsed),
        pick.(file),
        name <- forbidden(ast, roles),
        do: "#{@coding}/#{file}: #{name}"
  end

  defp forbidden(ast, roles) do
    ast
    |> named()
    |> Enum.filter(&(&1 in @store_processes or role_module?(&1, roles)))
    |> Enum.sort()
  end

  defp role_module?(name, roles) do
    Enum.any?(roles, fn role ->
      namespace = "FermixCore.Coding." <> role
      name == namespace or String.starts_with?(name, namespace <> ".")
    end)
  end

  # A home module crosses by naming the computer's store or an executor
  # module other than the `Coding.Executor` entry; an executor module by
  # naming the home's store or a home module.
  defp crosses?("home", module) do
    module == "FermixCore.Harness.MachineStore" or
      (module != "FermixCore.Coding.Executor" and role_module?(module, ["Executor"]))
  end

  defp crosses?("executor", module),
    do: module == "FermixCore.Memory.Repo" or role_module?(module, ["Home"])

  defp crosses?(_role, _module), do: false

  defp placed?(file, name) do
    case Path.split(file) do
      [role, _file] when role in @roles ->
        String.starts_with?(name, "FermixCore.Coding." <> Macro.camelize(role) <> ".")

      [file] ->
        file in @root

      _deeper ->
        false
    end
  end

  # Every module the source names, by alias, by full name or as an
  # `:"Elixir..."` atom, with the file's aliases resolved.
  defp named(ast) do
    found = directives(ast)
    aliases = Map.new(found)

    {_ast, names} =
      Macro.prewalk(ast, MapSet.new(found, fn {_short, name} -> name end), fn
        {:alias, _, [_target | _]}, acc ->
          {:alias_directive, acc}

        {:__aliases__, _, parts} = node, acc ->
          {node,
           if(Enum.all?(parts, &is_atom/1),
             do: MapSet.put(acc, resolve(parts, aliases)),
             else: acc
           )}

        atom, acc when is_atom(atom) ->
          {atom, elixir_atom(atom, acc)}

        node, acc ->
          {node, acc}
      end)

    MapSet.to_list(names)
  end

  # `{module, function}` for each remote call in the source, a capture
  # included, and `{module, nil}` for a module it names outside a call,
  # with the file's aliases resolved. An alias directive names nothing
  # here: an alias the code does not use is a compile warning.
  defp calls(ast) do
    aliases = ast |> directives() |> Map.new()

    {_ast, found} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:alias, _, [_target | _]}, acc ->
          {:alias_directive, acc}

        {{:., _, [{:__aliases__, _, parts}, function]}, _, args}, acc when is_atom(function) ->
          {{:__block__, [], args}, put_named(acc, parts, aliases, function, args)}

        {:__aliases__, _, parts} = node, acc ->
          {node, put_named(acc, parts, aliases, nil, [])}

        atom, acc when is_atom(atom) ->
          {atom,
           atom |> elixir_atom(MapSet.new()) |> Enum.reduce(acc, &MapSet.put(&2, {&1, nil}))}

        node, acc ->
          {node, acc}
      end)

    MapSet.to_list(found)
  end

  defp put_named(acc, parts, aliases, function, args) do
    if Enum.all?(parts, &is_atom/1) do
      module = resolve(parts, aliases)
      MapSet.put(acc, {module, called(module, function, args)})
    else
      acc
    end
  end

  # One function of a store process carries every operation, so a call to
  # it is named by its operation as well: `MachineStore.operation({:catalog,
  # {:names, s, ids}}, ...)` is `{:operation, {:catalog, :names}}`, and an
  # operation held in a variable is `{:operation, nil}`.
  defp called(module, function, [op | _])
       when module in @store_processes and function in [:operation, :coding],
       do: {function, operation(op)}

  defp called(_module, function, _args), do: function

  defp operation(op) when is_atom(op), do: op
  defp operation({kind, detail}) when is_atom(kind), do: operation(kind, detail)
  defp operation({:{}, _, [kind, detail | _]}) when is_atom(kind), do: operation(kind, detail)
  defp operation(_variable), do: nil

  defp operation(kind, detail) when is_atom(detail), do: {kind, detail}
  defp operation(kind, {detail, _}) when is_atom(detail), do: {kind, detail}
  defp operation(kind, {:{}, _, [detail | _]}) when is_atom(detail), do: {kind, detail}
  defp operation(kind, _variable), do: kind

  defp elixir_atom(atom, acc) do
    case Atom.to_string(atom) do
      "Elixir." <> name -> MapSet.put(acc, name)
      _other -> acc
    end
  end

  # `{short, full}` for each module an `alias` directive in `ast` names, in
  # source order, each target resolved against the aliases before it, as
  # the compiler does: `alias FermixCore.Harness` then `alias
  # Harness.MachineStore` names `FermixCore.Harness.MachineStore`.
  defp directives(ast) do
    {_ast, {_aliases, found}} =
      Macro.prewalk(ast, {%{}, []}, fn
        {:alias, _, [target | opts]} = node, {aliases, found} ->
          new = entries(target, opts, aliases)
          {node, {Map.merge(aliases, Map.new(new)), found ++ new}}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp entries({:__aliases__, _, parts}, [[as: {:__aliases__, _, [short]}]], aliases),
    do: [{short, resolve(parts, aliases)}]

  defp entries({:__aliases__, _, parts}, [], aliases),
    do: [{List.last(parts), resolve(parts, aliases)}]

  defp entries({{:., _, [{:__aliases__, _, base}, :{}]}, _, children}, [], aliases) do
    for {:__aliases__, _, parts} <- children,
        do: {List.last(parts), resolve(base ++ parts, aliases)}
  end

  defp resolve([first | rest] = parts, aliases) do
    case aliases do
      %{^first => full} -> Enum.join([full | Enum.map(rest, &Atom.to_string/1)], ".")
      _absolute -> join(parts)
    end
  end

  defp join(parts), do: Enum.map_join(parts, ".", &Atom.to_string/1)
end
