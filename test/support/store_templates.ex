defmodule FermixTestSupport.StoreTemplates do
  @moduledoc """
  One `memory.db` and one `device/coding.db` migrated from nothing per app's
  test run, which every store a test opens on a new path starts as a copy of
  (`FermixCore.StoreTemplate`).

  A suite opens about 4,000 of the first. Migrating each from nothing took
  about 80 ms alone and over a second under the suite's load, more than an hour
  of CPU per run, and it grew with every migration. The second took 16 ms alone
  and half a second with eight at once, for the lock SQLite shares between all
  its stores: a test beside them waited past its own limits. A copy opens in a
  few milliseconds, its migrations finding every version recorded.

  Each template is built through the open a test uses, so a broken migration
  fails here, before any test runs. `FermixCore.Memory.RepoTemplateTest` and
  `FermixCore.Harness.MachineStoreTemplateTest` hold a copy to what a
  migration from nothing gives, by `schema/1` and `differing/2`.
  """

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.SafeRm

  @doc """
  Builds this app's templates and points each store at its own. They stay for
  the VM's life: `mix test --repeat-until-failure` runs the suite again in it.
  """
  @spec install!() :: :ok
  def install! do
    dir = SafeRm.make_tmp_dir!("store-templates")
    System.at_exit(fn _status -> SafeRm.rm_rf(dir) end)
    use!(:repo_template, Path.join(dir, "memory.db"), &repo!/1)
    use!(:machine_store_template, Path.join(dir, "coding.db"), &machine_store!/1)
  end

  @doc "Every table, index and trigger of the store at `path`, and its migrations."
  @spec schema(Path.t()) :: %{objects: [list()], versions: [list()]}
  def schema(path) when is_binary(path) do
    reading(path, fn rows ->
      %{
        objects: rows.("SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY type, name"),
        versions: rows.("SELECT version FROM schema_migrations ORDER BY version")
      }
    end)
  end

  @doc """
  The columns that tell two stores of one schema apart, as `{table, column}`.
  When each migration ran is left out: it says nothing of the store.
  """
  @spec differing(Path.t(), Path.t()) :: [{String.t(), String.t()}]
  def differing(one, other) when is_binary(one) and is_binary(other) do
    [held, others] = for path <- [one, other], do: reading(path, &columns/1)
    for {column, values} <- held, values != others[column], do: column
  end

  # All tables in one query: each call to SQLite waits for a thread of its own,
  # which took this past a test's minute on a busy machine with one for each of
  # the columns `memory.db` has.
  defp columns(rows) do
    named = """
    SELECT t.name, c.name FROM sqlite_schema t JOIN pragma_table_info(t.name) c
    WHERE t.type = 'table' AND t.name != 'schema_migrations' ORDER BY t.name, c.cid
    """

    tables = Enum.group_by(rows.(named), &hd/1, &List.last/1)
    held = tables |> Enum.map_join(" UNION ALL ", &whole/1) |> rows.() |> Enum.group_by(&hd/1)

    for {table, names} <- tables,
        lines = for([_table, line] <- Map.get(held, table, []), do: Jason.decode!(line)),
        {name, at} <- Enum.with_index(names),
        into: %{},
        do: {{table, name}, lines |> Enum.map(&Enum.at(&1, at)) |> Enum.sort()}
  end

  # Each row of a table under the table's name, its values as SQL writes them.
  defp whole({table, names}) do
    values = Enum.map_join(names, ",", &~s|quote("#{&1}")|)
    ~s|SELECT '#{table}', json_array(#{values}) FROM "#{table}"|
  end

  defp reading(path, read) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

    try do
      read.(&rows(conn, &1))
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp rows(conn, sql) do
    {:ok, statement} = Sqlite3.prepare(conn, sql)
    {:ok, rows} = Sqlite3.fetch_all(conn, statement)
    :ok = Sqlite3.release(conn, statement)
    rows
  end

  defp use!(key, path, build!) do
    Application.delete_env(:fermix_core, key)
    :ok = build!.(path)
    leftovers = Enum.filter([path <> "-wal", path <> "-shm"], &File.exists?/1)

    if leftovers != [] do
      raise "a template's store closed without checkpointing: #{Enum.join(leftovers, ", ")}"
    end

    Application.put_env(:fermix_core, key, path)
  end

  defp repo!(path) do
    {:ok, pid} = GenServer.start(Repo, enabled: true, database_path: path)
    GenServer.stop(pid)
  end

  defp machine_store!(path) do
    {:ok, conn} = MachineStore.open(path)
    Sqlite3.close(conn)
  end
end
