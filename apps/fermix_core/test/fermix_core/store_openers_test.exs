defmodule FermixCore.StoreOpenersTest do
  @moduledoc """
  Every place the apps open a SQLite file is named here with its rule.

  A store an older engine may meet after a rollback holds floors
  (`StoreFloor`), and every connection that reads or writes it checks them
  before it writes a byte. A file that needs no floor says why. A new store,
  or a new way into one, fails here until it is named: either with the floor
  check beside it, or with the reason it needs none. Openers are
  `Sqlite3.open(`, `Sqlite3NIF.open(`, the `Exqlite` connection driver, and
  SQL that attaches a file or writes one (`ATTACH DATABASE`, `VACUUM INTO`),
  keyed by file and function. Doc strings are prose and are not read.
  """

  use ExUnit.Case, async: true

  alias FermixTestSupport.TestSourceScan

  @docs [:doc, :moduledoc, :typedoc]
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
    {_ast, {_stack, found}} =
      Macro.traverse(ast, {[], []}, &enter/2, &leave/2)

    Enum.reverse(found)
  end

  defp enter({:@, _meta, [{name, _, _}]}, acc) when name in @docs, do: {nil, acc}

  defp enter({kind, _meta, [head | _]} = node, {stack, found}) when kind in [:def, :defp],
    do: {node, {[function(head) | stack], found}}

  defp enter(node, {stack, found} = acc) do
    if opener?(node),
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

  defp opener?({{:., _, [{:__aliases__, _, parts}, :open]}, _, _args}),
    do: List.last(parts) in [:Sqlite3, :Sqlite3NIF]

  defp opener?({{:., _, [{:__aliases__, _, [:Exqlite]}, _function]}, _, _args}), do: true
  defp opener?({:__aliases__, _, [:Exqlite, :Connection]}), do: true
  defp opener?(text) when is_binary(text), do: text =~ @attach or text =~ @vacuum_into
  defp opener?(_node), do: false

  defp absolute(path), do: Path.join(TestSourceScan.umbrella_root(), path)

  defp listed(openers), do: Enum.map_join(openers, "\n", fn {path, fun} -> "  #{path} #{fun}" end)
end
