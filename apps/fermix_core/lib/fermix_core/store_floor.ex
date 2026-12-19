defmodule FermixCore.StoreFloor do
  @moduledoc """
  The oldest engines a store lets read it: its floors, one row each in the
  store's own `store_floor` table, made by a migration (`memory.db` 86,
  `coding.db` 19, `history.db` 3). A floor is the version of a migration a
  reader must know to read the store correctly; a store with no floor is one
  every engine that checks floors can read.

  **Each migration declares a floor.** One an older engine reads past (a new
  table, a new nullable or defaulted column, an index, a trigger on its own new
  table) declares 0 and adds none. One an older engine would misread (rows it
  reads moved elsewhere, a column it reads renamed, dropped or retyped, a
  constraint its writes break) declares its own version, and the store keeps
  that version as one of its floors from then on. Floors are only added,
  never removed, so no number of engines going back and forth lowers them.

  **The open rule.** An engine opens a store when every floor it holds is a
  migration this engine knows, and refuses any other before it writes a byte,
  `{:store_too_new, store, floor}`, naming the lowest floor it does not know.
  Every floor, not the largest: version numbers are reserved across lines of
  development that ship at different times, so an engine can know a higher
  floor without knowing a lower one's migration, and a single largest number
  would hide the lower one. A store with no floor table was last opened by an
  engine from before floors, whose migrations every engine that checks floors
  knows, so it holds none.

  This shape is what the first floor-aware release reads: every later engine
  keeps writing one row per floor-raising migration it applied, in this table,
  under this column.
  """

  import FermixCore.StoreSql, only: [execute: 3, query_all: 3]

  @schema """
  CREATE TABLE IF NOT EXISTS store_floor (
    floor INTEGER PRIMARY KEY CHECK (floor > 0)
  );
  """

  @type refusal :: {:store_too_new, String.t(), pos_integer()}

  @doc "The floor table's DDL, safe to run again; the migration that makes it runs this."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc "The store's floors, lowest first: none when it has no floor table yet."
  @spec read(term()) :: {:ok, [pos_integer()]} | {:error, term()}
  def read(conn) do
    table = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'store_floor'"

    case query_all(conn, table, []) do
      {:ok, []} -> {:ok, []}
      {:ok, [[1]]} -> stored(conn)
      {:error, reason} -> {:error, reason}
    end
  end

  defp stored(conn) do
    with {:ok, rows} <- query_all(conn, "SELECT floor FROM store_floor ORDER BY floor", []) do
      if Enum.all?(rows, &match?([floor] when is_integer(floor) and floor > 0, &1)),
        do: {:ok, List.flatten(rows)},
        else: {:error, {:invalid_store_floor, rows}}
    end
  end

  @doc """
  `:ok` when an engine knowing the migrations `known` may read the store
  (the moduledoc's open rule); `store` names it in the refusal.
  """
  @spec check(term(), String.t(), [pos_integer()]) :: :ok | {:error, refusal() | term()}
  def check(conn, store, known) when is_binary(store) and is_list(known) do
    with {:ok, floors} <- read(conn) do
      case floors -- known do
        [] -> :ok
        [lowest | _unknown] -> {:error, {:store_too_new, store, lowest}}
      end
    end
  end

  @doc """
  The floors every migration in `floors` (`version => floor`) adds once
  applied, lowest first: each one that declares its own version. A migration
  declares 0 or its own version, and any other floor raises.
  """
  @spec required(%{pos_integer() => non_neg_integer()}) :: [pos_integer()]
  def required(floors) when is_map(floors) do
    floors
    |> Enum.flat_map(fn
      {_version, 0} -> []
      {version, version} when is_integer(version) and version > 0 -> [version]
      {version, floor} -> raise ArgumentError, "migration #{version} declares floor #{floor}"
    end)
    |> Enum.sort()
  end

  @doc "Adds each of `floors` to the store's floors; one already there stays."
  @spec record(term(), [pos_integer()]) :: :ok | {:error, term()}
  def record(conn, floors) when is_list(floors) do
    Enum.reduce_while(floors, :ok, fn floor, :ok when is_integer(floor) and floor > 0 ->
      case execute(conn, "INSERT OR IGNORE INTO store_floor (floor) VALUES (?1)", [floor]) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc "What an engine refused by a store's floor says."
  @spec sentence(refusal()) :: String.t()
  def sentence({:store_too_new, store, floor}) when is_binary(store) and is_integer(floor) do
    "#{store} was last opened by a newer Fermix: reading it needs that version's " <>
      "migration #{floor}, which this Fermix does not have. Nothing in the file was " <>
      "changed; run the newer Fermix again."
  end
end
