defmodule FermixCore.Harness.MachineStore.Sql do
  @moduledoc """
  The SQL of this machine's coding store (`Harness.MachineStore`,
  `device/coding.db`). Every function takes an open connection and answers
  `:ok`, `{:ok, value}` or `{:error, reason}`; none raises on what the
  database says.

  The original `coding_agent_marks` table holds sign-in file metadata
  (size, mtime and inode, never the file contents). The ordered migrations
  below also own the executor identity, workspace reservations, native
  session index, turns, decision receipts and machine-local project evidence.
  The home stores the separate routing and delivery projection.
  """

  import FermixCore.StoreSql, only: [execute: 3, query_all: 3]

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.StoreFloor

  # Each migration: its version, the floor it adds (`StoreFloor`: the
  # migration an engine must know to read this store once it ran, or 0 when
  # an older engine reads past it) and its DDL. 1, the sign-in marks, is the
  # first schema and sets none. 2 is the ledger move: one-shot runs, their
  # reservations and their fences live here from then on, and an engine from
  # before it would run from the ledger memory.db kept and never see a run
  # started after it, so it must find Code unavailable here: floor 2. 3-17
  # add tables, columns with a default or none, indexes and triggers that an
  # engine knowing 2 reads past, and all of them first ship with 2, so no
  # released engine knows 2 without them. 18 adds the boot a writer's
  # process group was started in, a column with no default that an engine
  # without it never reads. 19 makes the floor table itself. 20 adds the
  # provider's own words for a turn's failure, a column with no default that
  # an engine without it never reads: floor 0. 21 adds the vendor's own
  # names for its models, a table an engine without it never reads: floor 0.
  # 22 marks another app's hold quiet, a column whose default reads as the
  # working hold an engine without it assumes for every hold: floor 0. 23
  # marks a title as the owner's, a column with a default an engine without
  # it never reads, which reads the title from the owner's filing as
  # before: floor 0. 24 marks when Fermix last named a session in its CLI, a
  # column with no default that an engine without it never reads, which
  # reads the CLI's own write of the name as another app's as before:
  # floor 0. 25 keeps each session's Git state, a column with no default
  # that an engine without it never reads: floor 0. 26 keys sessions,
  # sources, preferences and discovery without the CLI's account, merging
  # the rows a session had under two accounts; an engine without it asks
  # for the account column it dropped: floor 26. 27 keeps the Ultracode
  # position a turn ran with, a column with no default that an engine
  # without it never reads: floor 0. 28 marks when Fermix last closed the
  # process it ran a session on, two columns with no default that an engine
  # without them never reads, which reads what that process wrote last as
  # another app's as before: floor 0. 29 drops the review children and their
  # table; an engine without it asks for the table it dropped: floor 29. 30
  # adds a session's agent and time to each change the home is told, columns
  # with no default that an engine without it never reads, and first ships
  # with 29, so no released engine writes a change without them: floor 0. 31
  # adds two indexes, which an engine without it keeps up and never names:
  # floor 0. 32 adds the messages between sessions and the parts of a turn,
  # tables an engine without it never reads, and three columns of a turn, two
  # with a default that reads as none and one with none: floor 0. 33 drops
  # the tables of the summaries a model wrote and adds the recaps a session
  # is owed; an engine without it asks for the tables it dropped: floor 33. 34
  # keeps what a session's next recap is asked with, a column with no default
  # that an engine without it never reads, and how often the home had dropped
  # this computer's recaps of a project, whose default is what such an engine
  # leaves: floor 0. 35 keeps when another app's work in a Codex session ended,
  # a column with no default that an engine without it never reads: floor 0. 36
  # keeps whether another app's hold lets no one else write, which an engine
  # without it neither reads nor sets and the next look at Codex's locks sets
  # right, and indexes the list's order: floor 0. 37 keeps the rules an owner
  # confirmed with a turn's open check of the startup files, and since it a run
  # at work has such a check too. An engine from before it takes that for a turn
  # writing in the folder and never closes it, so it is its own floor. 38
  # indexes the requests for approval that still wait, which an engine without it
  # keeps up and never names: floor 0. 39 keeps which call of a terminal's an app
  # denied, a column with no default that an engine without it never reads, and
  # its index: floor 0. 40 keeps until when a session is asked for no recap, a
  # column with no default that an engine without it never reads: floor 0. 42
  # keeps whether a turn takes more words while it runs, whose default is what an
  # engine without it takes for granted: floor 0. 44 keeps what a harness's program said it
  # can do, a column with no default that an engine without it never reads: floor 0. 45 keeps
  # the limits of the plan that a turn ran into, a column with no default that an engine
  # without it never reads: floor 0. 46 adds what a harness's program last offered to choose
  # from, a table an engine without it never reads: floor 0. 47 keeps whether a turn was sent
  # fast mode, a column with no default that an engine without it never reads: floor 0. 48
  # keeps the folders a session works in beside its own, a column with no default that an
  # engine without it never reads, which runs a Claude Code session in its own folder alone,
  # refuses a Codex one that has any, and shows none of those that Antigravity itself keeps with
  # one: floor 0. 49 keeps the turn of a session that is a run's
  # work and what the run left for the home, columns with no default that an engine without them
  # never reads, and their index, which it keeps up and never names. Such an engine finds the
  # run's place under its session and settles the turn as any other, by its receipt, and it
  # refuses to end the run, which a later engine does (`Store.OneShot`): floor 0.
  @migrations [
    {2, 2, &Schema.device/0},
    {3, 0, &Schema.catalog/0},
    {4, 0, &Schema.link/0},
    {5, 0, &Schema.execution/0},
    {6, 0, &Schema.permissions/0},
    {7, 0, &Schema.project_receipts/0},
    {8, 0, &Schema.details/0},
    {9, 0, &Schema.handoffs/0},
    {10, 0, &Schema.reviews/0},
    {11, 0, &Schema.briefs/0},
    {12, 0, &Schema.native_outcomes/0},
    {13, 0, &Schema.row_changes/0},
    {14, 0, &Schema.login_status/0},
    {15, 0, &Schema.config_reviews/0},
    {16, 0, &Schema.folder_grants/0},
    {17, 0, &Schema.coverage_reason/0},
    {18, 0, &Schema.boot_identity/0},
    {19, 0, &StoreFloor.schema/0},
    {20, 0, &Schema.vendor_message/0},
    {21, 0, &Schema.model_labels/0},
    {22, 0, &Schema.quiet_hold/0},
    {23, 0, &Schema.owner_titles/0},
    {24, 0, &Schema.rename_marks/0},
    {25, 0, &Schema.git_state/0},
    {26, 26, &Schema.any_account/0},
    {27, 0, &Schema.ultracode/0},
    {28, 0, &Schema.closing_marks/0},
    {29, 29, &Schema.drop_reviews/0},
    {30, 0, &Schema.change_facts/0},
    {31, 0, &Schema.read_indexes/0},
    {32, 0, &Schema.messages/0},
    {33, 33, &Schema.recaps/0},
    {34, 0, &Schema.carried_recaps/0},
    {35, 0, &Schema.work_ends/0},
    {36, 0, &Schema.exclusive_holds/0},
    {37, 37, &Schema.confirmed_rules/0},
    {38, 0, &Schema.waiting_requests/0},
    {39, 0, &Schema.denied_calls/0},
    {40, 0, &Schema.held_recaps/0},
    {41, 0, &Schema.newest_lists/0},
    {42, 0, &Schema.steered_turns/0},
    {43, 0, &Schema.any_mark/0},
    {44, 0, &Schema.abilities/0},
    {45, 0, &Schema.limits_reached/0},
    {46, 0, &Schema.program_offers/0},
    {47, 0, &Schema.fast/0},
    {48, 0, &Schema.extra_folders/0},
    {49, 0, &Schema.run_turns/0}
  ]
  @schema_version elem(List.last(@migrations), 0)
  @floors Map.new([{1, 0} | Enum.map(@migrations, fn {v, floor, _ddl} -> {v, floor} end)])
  @known_versions @floors |> Map.keys() |> Enum.sort()

  @schema_sql """
  CREATE TABLE IF NOT EXISTS coding_agent_marks (
    vendor TEXT PRIMARY KEY,
    marked_at TEXT NOT NULL,
    run_id TEXT NOT NULL,
    sign_in_file TEXT,
    file_stat TEXT
  );
  """

  @doc """
  `:ok` when this engine may read the store: every floor it holds names a
  migration this engine knows (`StoreFloor`). Any other store a newer engine
  left is refused before anything touches it, even by a standalone check, as
  `{:store_too_new, "coding.db", floor}`.
  """
  @spec readable(term()) :: :ok | {:error, term()}
  def readable(conn), do: StoreFloor.check(conn, "coding.db", @known_versions)

  @doc "The schema version this module writes."
  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc "Each migration this engine knows, with the floor it adds (`StoreFloor`)."
  @spec migration_floors() :: %{pos_integer() => non_neg_integer()}
  def migration_floors, do: @floors

  @doc """
  Advance an empty or v1 file without recreating its installation identity,
  and record the floors this engine's migrations add, all in the caller's one
  transaction, on a store the caller found `readable/1` before it wrote
  anything.
  """
  @spec migrate(term()) :: :ok | {:error, term()}
  def migrate(conn) do
    with :ok <- Sqlite3.execute(conn, @schema_sql),
         :ok <- execute(conn, "INSERT OR IGNORE INTO schema_migrations VALUES (1)", []),
         {:ok, versions} <- query_all(conn, "SELECT version FROM schema_migrations", []),
         :ok <- advance(conn, versions),
         :ok <- StoreFloor.record(conn, StoreFloor.required(@floors)) do
      verify_identity(conn)
    end
  end

  defp advance(conn, versions) do
    pending = Enum.reject(@migrations, fn {v, _floor, _ddl} -> [v] in versions end)

    result =
      Enum.reduce_while(pending, :ok, fn {v, _floor, ddl}, :ok ->
        case install(conn, v, ddl.()) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    if result == :ok and pending != [], do: references(conn), else: result
  end

  # Migrations run with foreign keys off, so a table others reference can be
  # rebuilt (26) without cascading deletes; before they commit, every
  # reference must still hold.
  defp references(conn) do
    case query_all(conn, "PRAGMA foreign_key_check", []) do
      {:ok, []} -> :ok
      {:ok, [first | _]} -> {:error, {:foreign_key_check, first}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp install(conn, version, schema) do
    with :ok <- Sqlite3.execute(conn, schema),
         :ok <- renamed(conn, version) do
      execute(conn, "INSERT INTO schema_migrations VALUES (?)", [version])
    end
  end

  # 33 adds the last of the fields a waiting change is known by, 30 two others.
  defp renamed(conn, 33), do: Journal.identify(conn)
  defp renamed(_conn, _version), do: :ok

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

  @doc """
  Every mark, keyed by harness. One a newer engine left of a harness this one does not
  have says nothing of those it has.
  """
  @spec marks(term()) :: {:ok, %{String.t() => map()}} | {:error, term()}
  def marks(conn) do
    sql = "SELECT vendor, marked_at, run_id, sign_in_file, file_stat FROM coding_agent_marks"

    with {:ok, rows} <- query_all(conn, sql, []) do
      rows |> Enum.filter(fn [vendor | _] -> Harnesses.member?(vendor) end) |> collect(%{})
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
