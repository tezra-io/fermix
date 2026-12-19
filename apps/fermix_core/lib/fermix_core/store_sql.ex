defmodule FermixCore.StoreSql do
  @moduledoc """
  The statement helpers both stores' single writers share: `memory.db`
  through `Memory.Repo`, and `device/coding.db` through
  `Harness.MachineStore` and the in-store coding modules. One transaction,
  one statement, one count of changed rows. Each store's own SQL modules call
  these from inside the store's writer process only, so the single writer
  stays the only writer and nothing here raises inside it.
  """

  require Logger

  alias Exqlite.Sqlite3

  @doc """
  Runs `fun` in `BEGIN IMMEDIATE` … `COMMIT`, rolled back when it answers an
  error or the commit fails. A failed BEGIN leaves no open transaction, so it
  is the only path that returns without ROLLBACK; every failure after it rolls
  back, or the single writer's one connection is left inside an open BEGIN
  IMMEDIATE.
  """
  @spec in_transaction(term(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def in_transaction(conn, fun) when is_function(fun, 0) do
    case execute(conn, "BEGIN IMMEDIATE", []) do
      :ok -> settle_transaction(conn, fun.())
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle_transaction(conn, {:ok, _value} = result) do
    case execute(conn, "COMMIT", []) do
      :ok -> result
      {:error, reason} -> rollback(conn, reason)
    end
  end

  defp settle_transaction(conn, {:error, reason}), do: rollback(conn, reason)

  defp rollback(conn, reason) do
    case execute(conn, "ROLLBACK", []) do
      :ok ->
        {:error, reason}

      {:error, rollback_error} ->
        Logger.error(
          "Kept-thing transaction rollback failed: #{inspect(rollback_error)} " <>
            "(original error: #{inspect(reason)})"
        )

        {:error, reason}
    end
  end

  @doc "Every row `sql` selects with `params` bound."
  @spec query_all(term(), String.t(), list()) :: {:ok, [list()]} | {:error, term()}
  def query_all(conn, sql, params) when is_binary(sql) and is_list(params) do
    with_statement(conn, sql, fn stmt ->
      with :ok <- bind(stmt, params), do: Sqlite3.fetch_all(conn, stmt)
    end)
  end

  @doc "Runs one statement with `params` bound."
  @spec execute(term(), String.t(), list()) :: :ok | {:error, term()}
  def execute(conn, sql, params) when is_binary(sql) and is_list(params) do
    with_statement(conn, sql, fn stmt ->
      with :ok <- bind(stmt, params), do: step_result(Sqlite3.step(conn, stmt))
    end)
  end

  @doc "Runs one statement with `params` bound, answering how many rows it changed."
  @spec execute_changes(term(), String.t(), list()) :: {:ok, non_neg_integer()} | {:error, term()}
  def execute_changes(conn, sql, params) when is_binary(sql) and is_list(params) do
    with :ok <- execute(conn, sql, params), do: Sqlite3.changes(conn)
  end

  defp bind(_stmt, []), do: :ok
  defp bind(stmt, params), do: Sqlite3.bind(stmt, params)

  defp step_result(:done), do: :ok
  defp step_result(:busy), do: {:error, :busy}
  defp step_result({:row, _row}), do: :ok
  defp step_result({:error, reason}), do: {:error, reason}

  defp with_statement(conn, sql, fun) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, stmt} -> release_after(conn, stmt, fun.(stmt))
      {:error, reason} -> {:error, reason}
    end
  end

  defp release_after(conn, stmt, result) do
    case Sqlite3.release(conn, stmt) do
      :ok -> result
      {:error, reason} -> {:error, reason}
    end
  end
end
