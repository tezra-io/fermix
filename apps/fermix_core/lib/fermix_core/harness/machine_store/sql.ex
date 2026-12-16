defmodule FermixCore.Harness.MachineStore.Sql do
  @moduledoc """
  The SQL of this machine's coding store (`Harness.MachineStore`,
  `device/coding.db`). Every function takes an open connection and answers
  `:ok`, `{:ok, value}` or `{:error, reason}`; none raises on what the
  database says.

  Schema v1 holds one table, `coding_agent_marks`: one row per coding agent
  whose last run here failed to sign in (M98 D10), with the stat of the
  agent's sign-in file when it was marked (its size, mtime and inode, never
  its bytes) so a later check can tell the file changed.
  """

  import FermixCore.Memory.Repo.KeptSql, only: [execute: 3, query_all: 3]

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Schema

  @schema_version 6

  @schema_sql """
  CREATE TABLE IF NOT EXISTS coding_agent_marks (
    vendor TEXT PRIMARY KEY CHECK (vendor IN ('codex','claude')),
    marked_at TEXT NOT NULL,
    run_id TEXT NOT NULL,
    sign_in_file TEXT,
    file_stat TEXT
  );
  """

  # A rollback can keep reading the sign-in marks after the ledger moves.
  # An unknown newer schema must be left untouched, even by a standalone check.
  @max_readable_version @schema_version

  @spec compatible(term()) :: :ok | {:error, term()}
  def compatible(conn) do
    case query_all(conn, "SELECT COALESCE(MAX(version), 0) FROM schema_migrations", []) do
      {:ok, [[version]]} when version in 0..@max_readable_version -> :ok
      {:ok, [[version]]} -> {:error, {:unsupported_coding_schema, version}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The schema version this module writes."
  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc "Advance an empty or v1 file without recreating its installation identity."
  @spec migrate(term()) :: :ok | {:error, term()}
  def migrate(conn) do
    with :ok <- compatible(conn),
         :ok <- Sqlite3.execute(conn, @schema_sql),
         :ok <- execute(conn, "INSERT OR IGNORE INTO schema_migrations VALUES (1)", []),
         {:ok, versions} <- query_all(conn, "SELECT version FROM schema_migrations", []),
         :ok <- install_ledger(conn, versions),
         :ok <- install_catalog(conn, versions),
         :ok <- install_link(conn, versions),
         :ok <- install_execution(conn, versions) do
      if [6] in versions, do: :ok, else: install(conn, 6, Schema.permissions())
    end
  end

  defp install_ledger(conn, versions) do
    if [2] in versions, do: verify_identity(conn), else: install(conn, 2, Schema.device())
  end

  defp install_catalog(conn, versions) do
    if [3] in versions, do: :ok, else: install(conn, 3, Schema.catalog())
  end

  defp install_link(conn, versions) do
    if [4] in versions, do: :ok, else: install(conn, 4, Schema.link())
  end

  defp install_execution(conn, versions) do
    if [5] in versions, do: :ok, else: install(conn, 5, Schema.execution())
  end

  defp install(conn, version, schema) do
    with :ok <- Sqlite3.execute(conn, schema) do
      execute(conn, "INSERT INTO schema_migrations VALUES (?)", [version])
    end
  end

  defp verify_identity(conn) do
    case executor_id(conn) do
      {:ok, _id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec executor_id(term()) :: {:ok, String.t()} | {:error, term()}
  def executor_id(conn) do
    case query_all(conn, "SELECT executor_id FROM coding_executor WHERE singleton=1", []) do
      {:ok, [["ex_" <> suffix = id]]} when byte_size(suffix) == 32 -> {:ok, id}
      {:ok, _rows} -> {:error, :invalid_executor_identity}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Every mark, keyed by agent."
  @spec marks(term()) :: {:ok, %{String.t() => map()}} | {:error, term()}
  def marks(conn) do
    sql = "SELECT vendor, marked_at, run_id, sign_in_file, file_stat FROM coding_agent_marks"

    with {:ok, rows} <- query_all(conn, sql, []) do
      collect(rows, %{})
    end
  end

  @doc """
  Writes `vendor`'s mark, replacing the one it had. The caller has checked
  its shape (`Harness.MachineStore.put_mark/3`).
  """
  @spec put_mark(term(), String.t(), map()) :: :ok | {:error, term()}
  def put_mark(conn, vendor, %{marked_at: %DateTime{} = at, run_id: run_id} = mark) do
    sql =
      "INSERT INTO coding_agent_marks (vendor, marked_at, run_id, sign_in_file, file_stat) " <>
        "VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT(vendor) DO UPDATE SET " <>
        "marked_at = excluded.marked_at, run_id = excluded.run_id, " <>
        "sign_in_file = excluded.sign_in_file, file_stat = excluded.file_stat"

    with {:ok, stat} <- encode_stat(Map.get(mark, :file_stat)) do
      params = [vendor, DateTime.to_iso8601(at), run_id, Map.get(mark, :sign_in_file), stat]
      execute(conn, sql, params)
    end
  end

  @doc """
  Deletes the marks of `vendors` (one not marked is not an error). The caller
  has checked each is an agent's tag.
  """
  @spec delete_marks(term(), [String.t()]) :: :ok | {:error, term()}
  def delete_marks(conn, vendors) when is_list(vendors) do
    Enum.reduce_while(vendors, :ok, fn vendor, :ok ->
      case execute(conn, "DELETE FROM coding_agent_marks WHERE vendor = ?1", [vendor]) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # --- rows ---------------------------------------------------------------------

  defp collect([], acc), do: {:ok, acc}

  defp collect([[vendor, at, run_id, file, stat] | rest], acc) do
    case decode_stat(stat) do
      {:ok, decoded} ->
        mark = %{
          vendor: vendor,
          marked_at: at,
          run_id: run_id,
          sign_in_file: file,
          file_stat: decoded
        }

        collect(rest, Map.put(acc, vendor, mark))

      {:error, reason} ->
        {:error, {:unreadable_mark, vendor, reason}}
    end
  end

  defp encode_stat(nil), do: {:ok, nil}

  defp encode_stat(%{} = stat) do
    case Jason.encode(stat) do
      {:ok, text} -> {:ok, text}
      {:error, error} -> {:error, {:unencodable_stat, Exception.message(error)}}
    end
  end

  defp decode_stat(nil), do: {:ok, nil}

  defp decode_stat(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = stat} -> {:ok, stat}
      {:ok, _other} -> {:error, :not_a_stat}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end
end
