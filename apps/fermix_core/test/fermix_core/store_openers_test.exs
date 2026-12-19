defmodule FermixCore.StoreOpenersTest do
  @moduledoc """
  Every place the apps open a SQLite file is named here with its rule.

  A store an older engine may meet after a rollback holds floors
  (`StoreFloor`), and every connection that reads or writes it checks them
  before it writes a byte. A file that needs no floor says why. A new store,
  or a new way into one, fails here until it is named: either with the floor
  check beside it, or with the reason it needs none. Openers are
  `Sqlite3.open(` and `Sqlite3NIF.open(`, under any alias the file gives them
  and through `apply/3`, the `Exqlite` connection driver, and SQL that
  attaches a file or writes one (`ATTACH DATABASE`, `VACUUM INTO`), keyed by
  file and function. Doc strings are prose and are not read.
  """

  use ExUnit.Case, async: true

  alias FermixTestSupport.DeclaredStores
  alias FermixTestSupport.TestSourceScan

  @docs [:doc, :moduledoc, :typedoc]
  @sqlite [[:Exqlite, :Sqlite3], [:Exqlite, :Sqlite3NIF]]
  @attach ~r/\bATTACH\s+DATABASE\b/i
  @vacuum_into ~r/\bVACUUM\s+INTO\b/i

  @lock "the daemon lock: a table naming the process that holds it, written and read only " <>
          "to take or test the lock, never data an engine reads back"
  @own_memory "read-only, on the memory.db of the home this engine runs, whose floors " <>
                "Memory.Repo checked when it opened it"

  # `{file, function}` => `{:floor, store, the check beside it}` or `{:none, why}`.
  @openers %{
    {"apps/fermix_core/lib/fermix/cli/daemon/lock.ex", "acquire/2"} => {:none, @lock},
    {"apps/fermix_core/lib/fermix/cli/daemon/lock.ex", "try_lock/1"} => {:none, @lock},
    {"apps/fermix_core/lib/fermix_core/coding/store/cutover.ex", "copy/2"} =>
      {:none, @own_memory <> "; it reads the ledger the home froze there and writes nothing"},
    {"apps/fermix_core/lib/fermix_core/computer_history/spool.ex", "open/1"} =>
      {:floor, "history.db", "StoreFloor.check(conn, @file_name, @known_migrations)"},
    {"apps/fermix_core/lib/fermix_core/harness/machine_store.ex", "open/1"} =>
      {:floor, "coding.db", "with :ok <- Sql.readable(conn),"},
    {"apps/fermix_core/lib/fermix_core/harness/machine_store.ex", "on_own_connection/3"} =>
      {:floor, "coding.db", ":ok <- Sql.readable(conn), do: run.(conn)"},
    {"apps/fermix_core/lib/fermix_core/home/archive.ex", "renew_token/1"} =>
      {:floor, "memory.db", "with :ok <- Repo.readable(conn)"},
    {"apps/fermix_core/lib/fermix_core/home/candidate/activation.ex", "rename_in/3"} =>
      {:floor, "memory.db", "with :ok <- Repo.readable(conn)"},
    {"apps/fermix_core/lib/fermix_core/home/join.ex", "no_memory/2"} =>
      {:none, @own_memory <> "; it asks only whether a named table holds a row"},
    {"apps/fermix_core/lib/fermix_core/home/snapshot/capture.ex", "vacuum_into/2"} =>
      {:none,
       "copies the whole store and reads no row of it; the copy keeps its floors, which " <>
         "whatever opens it checks"},
    {"apps/fermix_core/lib/fermix_core/home/snapshot/capture.ex", "vacuum/2"} =>
      {:none, "the copy vacuum_into/2 writes"},
    {"apps/fermix_core/lib/fermix_core/memory/repo.ex", "open_connection/3"} =>
      {:floor, "memory.db", ":ok <- refuse_newer_store(conn, database_path),"},
    {"apps/fermix_core/lib/fermix_core/memory/repo.ex", "carry_to/2"} =>
      {:floor, "history.db", "with {:ok, spool} <- Spool.open(path),"}
  }

  test "every place the apps open a SQLite file is named with its rule" do
    found =
      TestSourceScan.umbrella_root()
      |> Path.join("apps/*/lib")
      |> Path.wildcard()
      |> Enum.flat_map(&TestSourceScan.files_under(&1, [".ex"]))
      |> Enum.flat_map(&openers/1)
      |> Enum.uniq()
      |> Enum.sort()

    named = @openers |> Map.keys() |> Enum.sort()

    assert found -- named == [],
           "These open a SQLite file and are not named in @openers: name each with the " <>
             "store floor it checks (StoreFloor, before it writes a byte) or why it needs " <>
             "none:\n" <> listed(found -- named)

    assert named -- found == [],
           "These are named in @openers and open nothing now; remove them:\n" <>
             listed(named -- found)
  end

  # The module that declares each floor-checked store's migrations and their
  # floors, where the rollback claim reads every store (`DeclaredStores`).
  @declared %{
    "coding.db" => FermixCore.Harness.MachineStore.Sql,
    "history.db" => FermixCore.ComputerHistory.Spool,
    "memory.db" => FermixCore.Memory.Repo
  }

  test "every store an opener checks declares its floors where the rollback claim reads them" do
    checked = for({_opener, {:floor, store, _check}} <- @openers, do: store) |> Enum.uniq()

    assert Enum.sort(checked) == @declared |> Map.keys() |> Enum.sort(),
           "Name each store an opener checks in @declared, with the module that declares " <>
             "its migrations and their floors (migration_floors/0), and only those."

    assert @declared |> Map.values() |> Enum.sort() == DeclaredStores.modules(),
           "These declare migrations and their floors (migration_floors/0) and are not a " <>
             "store an opener checks in @declared, or the reverse: " <>
             inspect(DeclaredStores.modules() -- Map.values(@declared)) <>
             inspect(Map.values(@declared) -- DeclaredStores.modules())
  end

  test "every floor-checked opener's file holds the check beside it" do
    missing =
      for {{path, function}, {:floor, store, check}} <- @openers,
          path |> absolute() |> TestSourceScan.read!() |> String.contains?(check) |> Kernel.not(),
          do: "  #{path} #{function} (#{store}): #{check}"

    assert missing == [],
           "These open a store with floors and no longer hold their check:\n" <>
             Enum.join(missing, "\n")
  end

  test "the scan finds each kind of opener and skips prose" do
    source = """
    defmodule Invented do
      @moduledoc "Opens with Sqlite3.open(path) and ATTACH DATABASE, in prose."
      @carry "ATTACH DATABASE ? AS old"
      def one(path), do: Exqlite.Sqlite3.open(path)
      defp two(conn, path), do: Sqlite3.execute(conn, "ATTACH DATABASE '\#{path}' AS spool")
      defp three(conn), do: Sqlite3.execute(conn, "VACUUM INTO ?1")
      def four(opts), do: Exqlite.start_link(opts)
      def five(conn), do: Sqlite3.prepare(conn, "SELECT 1")
    end
    """

    assert source |> Code.string_to_quoted!() |> found_in() |> Enum.uniq() ==
             ["module", "one/1", "two/2", "three/1", "four/1"]
  end

  test "the scan finds an opener under another alias and through apply/3" do
    source = """
    defmodule Invented do
      alias Exqlite.Sqlite3, as: Lantern
      alias Exqlite.Sqlite3NIF, as: Wick, warn: false
      def one(path), do: Lantern.open(path)
      def two(path), do: Wick.open(path, 6)
      def three(path), do: apply(Exqlite.Sqlite3, :open, [path])
      def four(path), do: apply(Lantern, :open, [path])
      def five(path), do: Kernel.apply(Sqlite3, :open, [path])
      def six(path), do: Lantern.close(path)
      def seven(path), do: apply(Lantern, :close, [path])
      def eight(path), do: Harbor.open(path)
    end
    """

    assert source |> Code.string_to_quoted!() |> found_in() |> Enum.uniq() ==
             ["one/1", "two/1", "three/1", "four/1", "five/1"]
  end

  defp openers(path) do
    source = TestSourceScan.read!(path)

    if String.contains?(source, ["Sqlite3", "Exqlite", "ATTACH", "VACUUM"]) do
      relative = TestSourceScan.relative_path(path)
      source |> Code.string_to_quoted!(file: path) |> found_in() |> Enum.map(&{relative, &1})
    else
      []
    end
  end

  # Each opener's function as `name/arity`, "module" outside any function, in
  # source order.
  defp found_in(ast) do
    names = sqlite_names(ast)

    {_ast, {_stack, found}} =
      Macro.traverse(ast, {[], []}, &enter(&1, &2, names), &leave/2)

    Enum.reverse(found)
  end

  # The names the file calls the SQLite modules by: their own last names, and
  # any name an alias gives them with `as:`.
  defp sqlite_names(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [:Sqlite3, :Sqlite3NIF], fn
        {:alias, _, [{:__aliases__, _, module}, opts]} = node, names
        when module in @sqlite and is_list(opts) ->
          {node, aliased_as(opts[:as], names)}

        node, names ->
          {node, names}
      end)

    names
  end

  defp aliased_as({:__aliases__, _, [name]}, names), do: [name | names]
  defp aliased_as(_none, names), do: names

  defp enter({:@, _meta, [{name, _, _}]}, acc, _names) when name in @docs, do: {nil, acc}

  defp enter({kind, _meta, [head | _]} = node, {stack, found}, _names)
       when kind in [:def, :defp],
       do: {node, {[function(head) | stack], found}}

  defp enter(node, {stack, found} = acc, names) do
    if opener?(node, names),
      do: {node, {stack, [List.first(stack, "module") | found]}},
      else: {node, acc}
  end

  defp leave({kind, _meta, [_head | _]} = node, {[_ | stack], found})
       when kind in [:def, :defp],
       do: {node, {stack, found}}

  defp leave(node, acc), do: {node, acc}

  defp function({:when, _meta, [head | _guards]}), do: function(head)
  defp function({name, _meta, args}) when is_list(args), do: "#{name}/#{length(args)}"
  defp function({name, _meta, _context}), do: "#{name}/0"

  defp opener?({{:., _, [{:__aliases__, _, parts}, :open]}, _, _args}, names),
    do: sqlite?(parts, names)

  defp opener?({:apply, _, [{:__aliases__, _, parts}, :open, _args]}, names),
    do: sqlite?(parts, names)

  defp opener?({{:., _, [{:__aliases__, _, [:Kernel]}, :apply]}, meta, args}, names),
    do: opener?({:apply, meta, args}, names)

  defp opener?({{:., _, [{:__aliases__, _, [:Exqlite]}, _function]}, _, _args}, _names), do: true
  defp opener?({:__aliases__, _, [:Exqlite, :Connection]}, _names), do: true
  defp opener?(text, _names) when is_binary(text), do: text =~ @attach or text =~ @vacuum_into
  defp opener?(_node, _names), do: false

  defp sqlite?(parts, names), do: parts in @sqlite or List.last(parts) in names

  defp absolute(path), do: Path.join(TestSourceScan.umbrella_root(), path)

  defp listed(openers), do: Enum.map_join(openers, "\n", fn {path, fun} -> "  #{path} #{fun}" end)
end
