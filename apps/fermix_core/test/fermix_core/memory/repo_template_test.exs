defmodule FermixCore.Memory.RepoTemplateTest do
  # Every database the suite opens on a new path starts as a copy of one
  # template, migrated once per run (FermixTestSupport.StoreTemplates). These hold
  # that seam to what migrating from nothing gives, so the speed costs no
  # coverage. async: false: one case runs with no template at all.
  use ExUnit.Case, async: false

  import FermixTestSupport.StoreTemplates, only: [differing: 2, schema: 1]

  alias Exqlite.Sqlite3
  alias FermixCore.ComputerHistory
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.FileServerCalls
  alias FermixTestSupport.SafeRm

  setup do
    template = Application.fetch_env!(:fermix_core, :repo_template)
    dir = SafeRm.make_tmp_dir!("repo-template")

    on_exit(fn ->
      Application.put_env(:fermix_core, :repo_template, template)
      SafeRm.rm_rf(dir)
    end)

    %{dir: dir, template: template}
  end

  test "a database opened on a new path starts as a copy of the template", ctx do
    marked = Path.join(ctx.dir, "marked-template.db")
    File.cp!(ctx.template, marked)
    :ok = execute(marked, "PRAGMA user_version = 4242")

    Application.put_env(:fermix_core, :repo_template, marked)

    stop_repo(open_repo(:from_marked, Path.join(ctx.dir, "new.db")))

    assert rows(Path.join(ctx.dir, "new.db"), "PRAGMA user_version") == [[4242]]
  end

  # A migration that gives each database something of its own must have a copy
  # get its own too: what tells two migrated databases apart tells two copies.
  test "a copy is what migrating from nothing gives, each with its own of what is a home's own",
       ctx do
    [one, other] = for name <- [:one, :other], do: closed(ctx, name)
    Application.delete_env(:fermix_core, :repo_template)
    [blank, second] = for name <- [:blank, :second], do: closed(ctx, name)

    own = differing(blank, second)
    assert {"computer_history_home", "token"} in own

    assert schema(one) == schema(blank)
    assert schema(one).versions != []
    assert differing(one, blank) == own
    assert differing(one, other) == own
    assert differing(one, ctx.template) == own
  end

  test "a database that exists is opened as it is, never replaced by the template", ctx do
    path = Path.join(ctx.dir, "kept.db")
    repo = open_repo(:kept, path)
    {:ok, identity} = ComputerHistory.home_identity(repo: repo)
    stop_repo(repo)

    reopened = open_repo(:kept_again, path)

    assert {:ok, ^identity} = ComputerHistory.home_identity(repo: reopened)
  end

  test "the template is copied in the store's own process, not through the VM's file server",
       ctx do
    # A folder not there yet, so the store's one File.mkdir_p shows that its
    # process's requests are counted.
    folder = Path.join(ctx.dir, "probed")
    path = Path.join(folder, "probed.db")
    {name, requests} = FileServerCalls.requests(fn -> open_repo(:probed, path) end)
    stop_repo(name)

    assert {:make_dir, folder} in requests
    assert for({_name, named} <- requests, named in [ctx.template, path], do: named) == []
    assert schema(path).versions == schema(ctx.template).versions
  end

  defp open_repo(name, path) do
    start_supervised!({Repo, name: name, enabled: true, database_path: path}, id: name)
    name
  end

  defp stop_repo(name), do: :ok = stop_supervised!(name)

  defp closed(ctx, name) do
    path = Path.join(ctx.dir, "#{name}.db")
    stop_repo(open_repo(name, path))
    path
  end

  defp execute(path, sql) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      Sqlite3.execute(conn, sql)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp rows(path, sql) do
    {:ok, conn} = Sqlite3.open(path, mode: :readonly)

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
