defmodule FermixCore.Coding.RoleBoundaryTest do
  @moduledoc """
  The coding modules are split by where they run. `Coding.Store.*` runs
  inside a store's single writer: `Harness.MachineStore` for
  `device/coding.db`, `Memory.Repo` for the coding tables in `memory.db`.
  A call from there back to its own store process waits on itself
  (`:calling_self`), so no in-store module names either store process, and
  none names a `Coding.Home` or `Coding.Executor` module, which do.
  `Coding.Home.*` runs on the home and `Coding.Executor.*` on the computer
  that runs the CLI; both reach the records only through a store process.

  Three modules serve all three roles and stay at `Coding.*`:
  `Coding.Protocol` (the wire vocabulary and its handles),
  `Coding.Telemetry` (the run events every role emits) and
  `Coding.BriefEvidence` (the extractive rules a brief is built by on the
  executor, kept by in the store and checked by on the home). They name no
  role module and no store process. `Coding.Executor` itself is the
  executor's entry point, which both routes reach.

  A module names another by an alias or by its full name. Both are read
  from the parsed source with aliases resolved, so a doc string or comment
  that mentions a module is prose and passes.
  """

  use ExUnit.Case, async: true

  alias FermixTestSupport.TestSourceScan

  @coding "apps/fermix_core/lib/fermix_core/coding"
  @roles ["home", "executor", "store"]
  @root ["brief_evidence.ex", "executor.ex", "protocol.ex", "telemetry.ex"]
  @shared ["brief_evidence.ex", "protocol.ex", "telemetry.ex"]
  @store_processes ["FermixCore.Harness.MachineStore", "FermixCore.Memory.Repo"]

  setup_all do
    dir = Path.join(TestSourceScan.umbrella_root(), @coding)

    parsed =
      for file <- TestSourceScan.files_under(dir, [".ex"]), into: %{} do
        path = TestSourceScan.relative_path(file)
        {Path.relative_to(file, dir), TestSourceScan.parse!(path, TestSourceScan.read!(file))}
      end

    %{parsed: parsed}
  end

  test "no in-store module names a store process or a home or executor module", %{parsed: parsed} do
    found = report(parsed, &String.starts_with?(&1, "store/"), ["Home", "Executor"])

    assert found == [],
           "An in-store module runs inside the store process that calls it; naming that " <>
             "process, or a home or executor module that reaches it, waits on itself. Move " <>
             "the code that reaches a store into Coding.Home or Coding.Executor:\n" <>
             Enum.join(found, "\n")
  end

  test "no shared module names a store process or a role module", %{parsed: parsed} do
    found = report(parsed, &(&1 in @shared), ["Home", "Executor", "Store"])

    assert found == [],
           "A shared coding module serves every role, so it names none of them and no " <>
             "store process:\n" <> Enum.join(found, "\n")
  end

  test "every coding module sits in its role's folder, or is the entry point or shared",
       %{parsed: parsed} do
    misplaced =
      for {file, ast} <- parsed,
          {name, _body} <- TestSourceScan.modules(ast),
          not placed?(file, name),
          do: "#{@coding}/#{file}: #{name}"

    assert misplaced == [],
           "A coding module lives in home/, executor/ or store/ under its role's namespace; " <>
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
    aliases = ast |> directives() |> Map.new()

    {_ast, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:alias, _, [_target | _]} = node, acc ->
          full = node |> directives() |> Enum.map(fn {_short, name} -> name end)
          {:alias_directive, Enum.into(full, acc)}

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

  defp elixir_atom(atom, acc) do
    case Atom.to_string(atom) do
      "Elixir." <> name -> MapSet.put(acc, name)
      _other -> acc
    end
  end

  # `{short, full}` for each module an `alias` directive in `ast` names.
  defp directives(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:alias, _, [target | opts]} = node, acc -> {node, entries(target, opts) ++ acc}
        node, acc -> {node, acc}
      end)

    found
  end

  defp entries({:__aliases__, _, parts}, [[as: {:__aliases__, _, [short]}]]),
    do: [{short, join(parts)}]

  defp entries({:__aliases__, _, parts}, []), do: [{List.last(parts), join(parts)}]

  defp entries({{:., _, [{:__aliases__, _, base}, :{}]}, _, children}, []) do
    for {:__aliases__, _, parts} <- children, do: {List.last(parts), join(base ++ parts)}
  end

  defp resolve([first | rest] = parts, aliases) do
    case aliases do
      %{^first => full} -> Enum.join([full | Enum.map(rest, &Atom.to_string/1)], ".")
      _absolute -> join(parts)
    end
  end

  defp join(parts), do: Enum.map_join(parts, ".", &Atom.to_string/1)
end
