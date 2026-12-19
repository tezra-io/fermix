defmodule FermixCore.StoreSqlTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.StoreSql

  setup do
    {:ok, conn} = Sqlite3.open(":memory:")
    on_exit(fn -> Sqlite3.close(conn) end)
    %{conn: conn}
  end

  test "a rollback that fails is logged as the store's transaction, with the first error",
       %{conn: conn} do
    ended_early = fn ->
      :ok = StoreSql.execute(conn, "ROLLBACK", [])
      {:error, :first}
    end

    log =
      capture_log([level: :error], fn ->
        assert {:error, :first} = StoreSql.in_transaction(conn, ended_early)
      end)

    assert log =~ "Store transaction rollback failed"
    assert log =~ "(original error: :first)"
    refute log =~ "Kept-thing"
  end
end
