defmodule FermixCore.Harness.MachineStoreTemplateTest do
  # Every Code store the suite opens on a new path starts as a copy of one
  # template, migrated once per run (FermixTestSupport.StoreTemplates). These
  # hold that seam to what migrating from nothing gives, so the speed costs no
  # coverage. async: false: some cases run with another template, or with none.
  use ExUnit.Case, async: false

  import FermixTestSupport.StoreTemplates, only: [differing: 2, schema: 1]

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  @key :machine_store_template

  setup do
    template = Application.fetch_env!(:fermix_core, @key)
    dir = SafeRm.make_tmp_dir!("machine-store-template")

    on_exit(fn ->
      Application.put_env(:fermix_core, @key, template)
      SafeRm.rm_rf(dir)
    end)

    %{dir: dir, template: template}
  end

  test "a store opened on a new path starts as a copy of the template", ctx do
    marked = Path.join(ctx.dir, "marked-template.db")
    File.cp!(ctx.template, marked)
    mark(marked, 4242)
    Application.put_env(:fermix_core, @key, marked)

    new = opened(ctx, "new")

    assert mark(new) == 4242
    assert File.stat!(new).mode |> Bitwise.band(0o777) == 0o600
  end

  # A migration that gives each store something of its own must have a copy
  # get its own too: what tells two migrated stores apart tells two copies.
  test "a copy is what migrating from nothing gives, each with its own of what is a store's own",
       ctx do
    [one, other] = for name <- ~w(one other), do: opened(ctx, name)
    Application.delete_env(:fermix_core, @key)
    [blank, second] = for name <- ~w(blank second), do: opened(ctx, name)

    own = differing(blank, second)
    assert {"coding_executor", "executor_id"} in own

    assert schema(one) == schema(blank)
    assert differing(one, blank) == own
    assert differing(one, other) == own
    assert differing(one, ctx.template) == own
  end

  test "a store that exists is opened as it is, never replaced by the template", ctx do
    path = opened(ctx, "kept")
    before = Path.join(ctx.dir, "before.db")
    File.cp!(path, before)

    assert opened(ctx, "kept") == path
    assert differing(path, before) == []
  end

  defp opened(ctx, name) do
    path = Path.join([ctx.dir, name, "coding.db"])
    {:ok, conn} = MachineStore.open(path)
    :ok = Sqlite3.close(conn)
    path
  end

  # SQLite's own number for an application, which no migration sets.
  defp mark(path, number), do: pragma(path, "PRAGMA user_version = #{number}")
  defp mark(path), do: path |> pragma("PRAGMA user_version") |> hd() |> hd()

  defp pragma(path, sql) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, sql)
      {:ok, rows} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      rows
    after
      :ok = Sqlite3.close(conn)
    end
  end
end
