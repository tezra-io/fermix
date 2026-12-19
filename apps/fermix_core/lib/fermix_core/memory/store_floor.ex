defmodule FermixCore.Memory.StoreFloor do
  @moduledoc """
  The oldest engine a store lets read it: its floor, one row in the store's
  own `store_floor` table, made by a migration (`memory.db` 86, `coding.db`
  19). The floor is the version of a migration a reader must know to read the
  store correctly, or 0 when every engine that checks a floor can.

  **Each migration declares a floor.** One an older engine reads past (a new
  table, a new nullable or defaulted column, an index, a trigger on its own new
  table) keeps it and declares 0. One an older engine would misread (rows it
  reads moved elsewhere, a column it reads renamed, dropped or retyped, a
  constraint its writes break) declares its own version. The stored floor is
  the largest floor of every migration applied, and never goes down.

  **The open rule.** An engine opens a store whose floor is 0 or names a
  migration this engine knows, and refuses any other before it writes a byte,
  `{:store_too_new, store, floor}`. Membership, not "floor at most my newest":
  version numbers are reserved across lines of development that ship at
  different times, so an engine can know a higher number than a floor without
  knowing the floor's own migration. A store with no floor table was last
  opened by an engine from before floors, whose migrations every engine that
  checks a floor knows, so its floor is 0.
  """

  import FermixCore.Memory.Repo.KeptSql, only: [execute: 3, query_all: 3]

  @schema """
  CREATE TABLE IF NOT EXISTS store_floor (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    floor INTEGER NOT NULL CHECK (floor >= 0)
  );
  INSERT OR IGNORE INTO store_floor (singleton, floor) VALUES (1, 0);
  """

  @type refusal :: {:store_too_new, String.t(), pos_integer()}

  @doc "The floor table's DDL, safe to run again; the migration that makes it runs this."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc "The store's floor: 0 when it has no floor table yet."
  @spec read(term()) :: {:ok, non_neg_integer()} | {:error, term()}
  def read(conn) do
    table = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'store_floor'"

    case query_all(conn, table, []) do
      {:ok, []} -> {:ok, 0}
      {:ok, [[1]]} -> stored(conn)
      {:error, reason} -> {:error, reason}
    end
  end

  defp stored(conn) do
    case query_all(conn, "SELECT floor FROM store_floor WHERE singleton = 1", []) do
      {:ok, [[floor]]} when is_integer(floor) and floor >= 0 -> {:ok, floor}
      {:ok, rows} -> {:error, {:invalid_store_floor, rows}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  `:ok` when an engine knowing the migrations `known` may read the store
  (the moduledoc's open rule); `store` names it in the refusal.
  """
  @spec check(term(), String.t(), [pos_integer()]) :: :ok | {:error, refusal() | term()}
  def check(conn, store, known) when is_binary(store) and is_list(known) do
    with {:ok, floor} <- read(conn) do
      if floor == 0 or floor in known,
        do: :ok,
        else: {:error, {:store_too_new, store, floor}}
    end
  end

  @doc """
  The floor every migration in `floors` (`version => floor`) sets once
  applied: the largest of them, 0 for none.
  """
  @spec required(%{pos_integer() => non_neg_integer()}) :: non_neg_integer()
  def required(floors) when is_map(floors), do: floors |> Map.values() |> Enum.max(fn -> 0 end)

  @doc "Raises the stored floor to `floor`; a floor already higher stays."
  @spec raise_to(term(), non_neg_integer()) :: :ok | {:error, term()}
  def raise_to(conn, floor) when is_integer(floor) and floor >= 0,
    do:
      execute(conn, "UPDATE store_floor SET floor = MAX(floor, ?1) WHERE singleton = 1", [floor])

  @doc "What an engine refused by a store's floor says."
  @spec sentence(refusal()) :: String.t()
  def sentence({:store_too_new, store, floor}) when is_binary(store) and is_integer(floor) do
    "#{store} was last opened by a newer Fermix: reading it needs that version's " <>
      "migration #{floor}, which this Fermix does not have. Nothing in the file was " <>
      "changed; run the newer Fermix again."
  end
end
