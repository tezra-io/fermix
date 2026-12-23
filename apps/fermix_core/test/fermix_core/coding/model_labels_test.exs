defmodule FermixCore.Coding.ModelLabelsTest do
  # The vendor's own name for each model id, as the computer's CLI last
  # listed it: kept in the executor's store, so a page reads the same words
  # after a restart and for a session Fermix never started.
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-model-labels")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    folder = Path.join(home, "orchard")
    File.mkdir_p!(Path.join(folder, ".git"))
    moment = start_supervised!({Agent, fn -> 1_797_400_000 end})
    path = MachineStore.path(home)

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "claude",
      generation: "binding1"
    }

    %{path: path, folder: folder, moment: moment, source: s}
  end

  defp store!(ctx, id) do
    clock = fn -> Agent.get(ctx.moment, & &1) end
    child = {MachineStore, name: nil, path: ctx.path, open?: true, clock: clock}
    start_supervised!(Supervisor.child_spec(child, id: id))
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  defp claude(model, resolved, label, default \\ false),
    do: %{model: model, resolved: resolved, label: label, efforts: [], default: default}

  test "a row names its own model, and its resolved one unless another row lists that id as its own" do
    rows = [
      claude("default", "claude-opus-5-5", "Default (recommended)", true),
      claude("opus", "claude-opus-5-5", "Opus 5.5"),
      claude("sonnet", "claude-sonnet-5", "Sonnet 5"),
      claude("claude-sonnet-5", "claude-sonnet-5", "Sonnet 5 (pinned)"),
      claude("haiku", "claude-haiku-5", "Haiku 5"),
      claude("haiku-fast", "claude-haiku-5", "Haiku 5 Fast")
    ]

    assert ModelLabels.entries(rows) == %{
             "default" => "Default (recommended)",
             "opus" => "Opus 5.5",
             "claude-opus-5-5" => "Opus 5.5",
             "sonnet" => "Sonnet 5",
             "claude-sonnet-5" => "Sonnet 5 (pinned)",
             "haiku" => "Haiku 5",
             "haiku-fast" => "Haiku 5 Fast",
             "claude-haiku-5" => "Haiku 5"
           }

    # The default alias names the model it resolves to when no other row
    # resolves there, wherever it stands in the list.
    alone = [claude("sonnet", "claude-sonnet-5", "Sonnet 5"), hd(rows)]
    assert ModelLabels.entries(alone)["claude-opus-5-5"] == "Default (recommended)"
    assert ModelLabels.entries(Enum.reverse(rows)) == ModelLabels.entries(rows)

    codex = [%{model: "gpt-6.3-astra", label: "GPT-6.3-Astra", efforts: [], default: true}]
    assert ModelLabels.entries(codex) == %{"gpt-6.3-astra" => "GPT-6.3-Astra"}
    labels = ModelLabels.entries(codex)
    assert ModelLabels.label(labels, "gpt-6.3-astra") == "GPT-6.3-Astra"
    assert ModelLabels.label(labels, "gpt-6.2") == "gpt-6.2"
    assert ModelLabels.label(labels, nil) == nil
  end

  test "labels outlive the store and name the models of a session's row, its open and its turns",
       ctx do
    store = store!(ctx, :before)
    s = ctx.source
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    s = Map.put(s, :executor_id, executor)

    row = %{
      native_id: "native-1",
      title: "Check totals",
      cwd: ctx.folder,
      root: ctx.folder,
      agent: "claude",
      source: "cli",
      model: "claude-opus-5-5",
      holder: "idle",
      updated_at: 10,
      project_id: "orchard",
      folder_id: "folder",
      archived: false
    }

    assert {:ok, :active} = catalog(store, {:activate, s})
    assert {:ok, 1} = catalog(store, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = catalog(store, {:grant, s, "folder", 1})
    assert {:ok, %{rows: [unnamed]}} = catalog(store, {:list, s, %{}})
    assert unnamed.model_label == "claude-opus-5-5"

    labels = %{"claude-opus-5-5" => "Opus 5.5", "sonnet" => "Sonnet 5"}
    # The answer counts the sessions whose rows changed: one names the model.
    assert {:ok, 1} = catalog(store, {:model_labels, "claude", labels})
    # Another agent's words never name this one's models.
    assert {:ok, 0} = catalog(store, {:model_labels, "codex", %{"claude-sonnet-5" => "Wrong"}})
    :ok = stop_supervised(:before)

    {:ok, db} = Sqlite3.open(ctx.path)

    :ok =
      Sqlite3.execute(db, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,
        observed_model,status,started_at,ended_at)
      SELECT 'turn-1',task_id,1,thread_id,'code','start','sonnet','claude-sonnet-5','completed',11,12
      FROM coding_threads WHERE native_id='native-1'
      """)

    :ok = Sqlite3.close(db)
    store = store!(ctx, :after)
    assert {:ok, %{rows: [listed]}} = catalog(store, {:list, s, %{}})
    assert listed.model_label == "Opus 5.5"
    assert {listed.selected_model, listed.selected_model_label} == {"sonnet", "Sonnet 5"}
    assert listed.effective_model == "claude-sonnet-5"
    assert listed.effective_model_label == "claude-sonnet-5"

    assert {:ok, opened} = catalog(store, {:open, s, listed.task_id})
    fields = ~w(model_label selected_model_label effective_model_label observed_model_label)a

    assert Map.take(opened, fields) == %{
             model_label: "Opus 5.5",
             selected_model_label: "Sonnet 5",
             effective_model_label: "claude-sonnet-5",
             observed_model_label: "claude-sonnet-5"
           }

    assert {:ok, %{turns: [turn]}} = catalog(store, {:details, opened, nil, 10})
    assert turn.requested_model_label == "Sonnet 5"
    assert turn.observed_model_label == "claude-sonnet-5"

    # A model nobody named has no label.
    {:ok, db} = Sqlite3.open(ctx.path)

    :ok = Sqlite3.execute(db, "UPDATE coding_threads SET model=NULL")
    :ok = Sqlite3.execute(db, "UPDATE coding_turns SET observed_model=NULL,requested_model=NULL")

    :ok = Sqlite3.close(db)
    assert {:ok, %{rows: [blank]}} = catalog(store, {:list, s, %{}})
    labels = ~w(model_label selected_model_label effective_model_label)a
    assert Map.take(blank, labels) == Map.new(labels, &{&1, nil})
  end

  test "a session's row changes when the CLI first names its model or renames it, and only then",
       ctx do
    store = store!(ctx, :first)
    s = ctx.source
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    s = Map.put(s, :executor_id, executor)

    row = %{
      native_id: "native-2",
      title: "Weigh the pears",
      cwd: ctx.folder,
      root: ctx.folder,
      agent: "claude",
      source: "cli",
      model: "claude-opus-5-5",
      holder: "idle",
      updated_at: 10,
      project_id: "orchard",
      folder_id: "folder",
      archived: false
    }

    assert {:ok, :active} = catalog(store, {:activate, s})
    assert {:ok, 1} = catalog(store, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = catalog(store, {:grant, s, "folder", 1})
    {first, cursor} = revision(store, s)

    # A name for a model no session uses, or another agent's name, changes nothing.
    assert {:ok, 0} = catalog(store, {:model_labels, "claude", %{"sonnet" => "Sonnet 5"}})
    assert {:ok, 0} = catalog(store, {:model_labels, "codex", %{"claude-opus-5-5" => "Wrong"}})
    assert {[], cursor} = changed(store, s, cursor)

    # The first list that names the session's model changes its row, at its
    # revision; the same names again change nothing; a new name changes it
    # again.
    assert {:ok, 1} =
             catalog(store, {:model_labels, "claude", %{"claude-opus-5-5" => "Opus 5.5"}})

    assert {[%{revision: ^first, model_label: "Opus 5.5"}], cursor} = changed(store, s, cursor)

    assert {:ok, 0} =
             catalog(store, {:model_labels, "claude", %{"claude-opus-5-5" => "Opus 5.5"}})

    assert {[], cursor} = changed(store, s, cursor)
    renamed = %{"claude-opus-5-5" => "Opus 5.5 (1M)"}
    assert {:ok, 1} = catalog(store, {:model_labels, "claude", renamed})
    assert {[%{revision: ^first, model_label: "Opus 5.5 (1M)"}], _} = changed(store, s, cursor)
    :ok = stop_supervised(:first)

    # A turn's requested and observed models count as the session's own.
    {:ok, db} = Sqlite3.open(ctx.path)

    :ok =
      Sqlite3.execute(db, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,
        observed_model,status,started_at,ended_at)
      SELECT 'turn-2',task_id,1,thread_id,'code','start','haiku','claude-haiku-5','completed',11,12
      FROM coding_threads WHERE native_id='native-2'
      """)

    :ok = Sqlite3.close(db)
    store = store!(ctx, :turns)
    {turned, cursor} = revision(store, s)
    assert {:ok, 1} = catalog(store, {:model_labels, "claude", %{"haiku" => "Haiku 5"}})
    assert {[%{revision: ^turned}], cursor} = changed(store, s, cursor)
    assert {:ok, 1} = catalog(store, {:model_labels, "claude", %{"claude-haiku-5" => "Haiku 5"}})
    assert {[%{revision: ^turned}], _} = changed(store, s, cursor)
  end

  # Stop, an answer and a steer carry the revision the app last read, which
  # a name never moves, so the row reads a new name while Fermix runs a turn.
  test "a new name changes the row of a session with a Fermix turn running, at its revision",
       ctx do
    store = store!(ctx, :named)
    s = ctx.source
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    s = Map.put(s, :executor_id, executor)

    row = %{
      native_id: "native-3",
      title: "Stack the crates",
      cwd: ctx.folder,
      root: ctx.folder,
      agent: "claude",
      source: "cli",
      model: "claude-opus-5-5",
      holder: "idle",
      updated_at: 10,
      project_id: "orchard",
      folder_id: "folder",
      archived: false
    }

    assert {:ok, :active} = catalog(store, {:activate, s})
    assert {:ok, 1} = catalog(store, {:page, s, [row], nil, :complete})
    :ok = stop_supervised(:named)
    {:ok, db} = Sqlite3.open(ctx.path)

    :ok =
      Sqlite3.execute(db, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,
        status,started_at)
      SELECT 'turn-3',task_id,1,thread_id,'code','start','sonnet','running',11
      FROM coding_threads WHERE native_id='native-3'
      """)

    :ok = Sqlite3.close(db)
    store = store!(ctx, :running)
    {running, cursor} = revision(store, s)
    labels = %{"claude-opus-5-5" => "Opus 5.5", "sonnet" => "Sonnet 5"}
    assert {:ok, 1} = catalog(store, {:model_labels, "claude", labels})
    assert {[listed], _} = changed(store, s, cursor)
    assert {listed.revision, listed.model_label} == {running, "Opus 5.5"}
  end

  # The one session's revision, and the list's change cursor.
  defp revision(store, s) do
    assert {:ok, %{rows: [%{revision: revision}], change_cursor: cursor}} =
             catalog(store, {:list, s, %{}})

    {revision, cursor}
  end

  # The rows changed since `cursor`, and the cursor after them.
  defp changed(store, s, cursor) do
    assert {:ok, %{rows: rows, change_cursor: next}} = catalog(store, {:changes, s, cursor, 50})
    {rows, next}
  end

  test "an agent keeps the words for its 1,000 most recently listed models", ctx do
    store = store!(ctx, :capped)
    first = Map.new(1..1_000, &{"model-#{pad(&1)}", "Model #{&1}"})
    assert {:ok, 0} = catalog(store, {:model_labels, "codex", first})
    assert {:ok, 0} = catalog(store, {:model_labels, "claude", %{"opus" => "Opus 5.5"}})

    Agent.update(ctx.moment, &(&1 + 60))
    again = Map.new([1, 2], &{"model-#{pad(&1)}", "Model #{&1} again"})
    fresh = Map.new(1_001..1_003, &{"model-#{pad(&1)}", "Model #{&1}"})
    assert {:ok, 0} = catalog(store, {:model_labels, "codex", Map.merge(again, fresh)})

    kept = labels(ctx.path, "codex")
    assert map_size(kept) == 1_000
    assert kept["model-0001"] == "Model 1 again" and kept["model-1003"] == "Model 1003"

    # Of the models last listed at the same moment, the last in id order go first.
    assert Enum.filter(~w(model-0998 model-0999 model-1000), &Map.has_key?(kept, &1)) == []
    assert Map.has_key?(kept, "model-0997")
    assert labels(ctx.path, "claude") == %{"opus" => "Opus 5.5"}
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(4, "0")

  defp labels(path, agent) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      {:ok, stmt} =
        Sqlite3.prepare(db, "SELECT model,label FROM coding_model_labels WHERE agent=?")

      try do
        :ok = Sqlite3.bind(stmt, [agent])
        {:ok, rows} = Sqlite3.fetch_all(db, stmt)
        Map.new(rows, fn [model, label] -> {model, label} end)
      after
        :ok = Sqlite3.release(db, stmt)
      end
    after
      :ok = Sqlite3.close(db)
    end
  end
end
