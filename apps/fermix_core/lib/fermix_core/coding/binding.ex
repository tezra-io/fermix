defmodule FermixCore.Coding.Binding do
  @moduledoc """
  Local link authority in the machine writer. A reconnect to the same
  computer and epoch preserves the revision. A replacement or a fresh
  grant cannot reuse an older action window or folder approval.
  """
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @spec execute(term(), atom() | tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:offer, peer, epoch})
      when is_binary(peer) and is_integer(epoch) and epoch > 0 do
    case current(conn) do
      {:ok, [[^peer, ^epoch, revision, _]]} -> {:ok, revision}
      {:ok, _} -> DB.in_transaction(conn, fn -> new(conn, peer, epoch) end)
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, {:verify, peer, epoch, rev, home, first})
      when is_binary(home) and is_boolean(first) do
    case current(conn) do
      {:ok, [[^peer, ^epoch, ^rev, ^home]]} -> {:ok, :current}
      {:ok, [[^peer, ^epoch, ^rev, nil]]} when first -> bind_home(conn, home)
      {:ok, _} -> {:error, :stale_binding}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(conn, :revoke), do: DB.in_transaction(conn, fn -> revoke(conn) end)
  def execute(conn, :current), do: current(conn)

  defp current(conn),
    do: DB.query_all(conn, "SELECT peer,epoch,revision,home FROM coding_link", [])

  defp new(conn, peer, epoch) do
    <<n::48>> = :crypto.strong_rand_bytes(6)
    sql = "INSERT INTO coding_link(singleton,peer,epoch,revision) VALUES(1,?,?,?)"

    with {:ok, :revoked} <- revoke(conn),
         :ok <- DB.execute(conn, sql, [peer, epoch, n + 1]),
         do: {:ok, n + 1}
  end

  defp revoke(conn) do
    with :ok <- DB.execute(conn, "DELETE FROM coding_link", []),
         :ok <- DB.execute(conn, "DELETE FROM coding_sources", []),
         :ok <-
           DB.execute(
             conn,
             "UPDATE coding_project_roots SET approved=0,granted=0,revision=revision+1 WHERE approved=1",
             []
           ) do
      {:ok, :revoked}
    end
  end

  defp bind_home(conn, home) do
    with :ok <- DB.execute(conn, "UPDATE coding_link SET home=? WHERE home IS NULL", [home]),
         do: {:ok, :current}
  end
end
