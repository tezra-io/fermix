defmodule FermixCore.Coding.RunsTest do
  @moduledoc """
  The home's own run as a caller of Code (`FermixCore.Coding.Home.Runs`): through the real
  store, the real live owner and the real worker, with a script in the place of the program of
  a harness that nothing else in the tree names. The owner's app is beside it all along.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.ListApp
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.ThirdHarness
  alias FermixTestSupport.WatchedProcess
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000
  # How long a run may take, which none here does.
  @limit_ms 30 * 60_000

  # What a run may ask of Code.
  @asked ~w(coding_answer coding_cancel coding_status coding_turn)

  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  # Every request of the contract, a Send by its intent, and what it is to the session of a run
  # in a folder the owner has not approved. By the first they see how it stands and stop its
  # turn. The next wait for the folder, as they do in any other session there. The next after
  # those have never asked for a folder, and the last name no session.
  @placed %{
    looks: ~w(coding_cancel coding_details coding_live coding_open),
    shut: ~w(coding_answer coding_approve_spec coding_blob coding_changed_files coding_children
      coding_commands coding_decision coding_dictation_begin coding_files coding_goal
      coding_history coding_notify coding_options coding_preview coding_rewind coding_rule_preview
      coding_steer coding_stop_step coding_turn/compact coding_turn/continue coding_turn/fork
      coding_turn/restore_files coding_turn/resume_goal coding_update),
    apart: ~w(coding_close coding_forget coding_read coding_release),
    none: ~w(coding_acknowledge coding_changes coding_check coding_configuration
      coding_continue coding_default coding_destination coding_dictation_cancel
      coding_dictation_chunk coding_dictation_finish coding_folders coding_grant coding_inbox
      coding_list coding_login_begin coding_login_callback coding_login_cancel
      coding_login_status coding_notice coding_permission coding_presented
      coding_project_attach coding_project_create coding_project_detach
      coding_project_recaps coding_project_remove coding_project_rename coding_projects
      coding_refresh coding_spec_files coding_spec_read coding_status coding_turn/build
      coding_turn/start coding_ungrant)
  }

  # All that an open says of that session there, and a live view of a turn at work.
  @state ~w(active_agent active_turn_id activity agent allowed_actions children
    configuration_pending effective_model effective_model_label executor_id folder_id folder_name
    folder_revision git holder last_result model model_label model_state needs_input
    observed_at observed_model observed_model_label project_id project_label project_revision
    restriction revision selected_model selected_model_label started_by task_id title
    unread_count updated_at)
  @at_work ~w(items observed_at pending resync seq turn_id)
  @at_rest %{"items" => [], "pending" => [], "resync" => false, "seq" => 0}

  # What takes a recording, which here nobody makes.
  defmodule Ear do
    def name, do: :custom
    def configured?(_opts), do: :ok
  end

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    runtime = CodingDriver.options(worker: ctx.worker)
    known = [Harness.Codex, Harness.Claude, PaperHarness, PencilHarness, ChalkHarness]
    # Room for several sessions at once, whatever the computer has. The app says that it can show
    # a run's session whose folder waits for its owner (`runs_v`, `Coding.AppWords`).
    more = [harnesses: known, total_memory_bytes: 64 * 1024 ** 3, draws_runs: true]
    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, :phone)
    {:ok, [root]} = Workspace.physical_roots([c.dir])

    for vendor <- ~w(paper pencil chalk) do
      source = Map.merge(c.source, %{vendor: vendor, account_id: "a"})
      operation = {:catalog, {:activate, source}}
      assert {:ok, :active} = MachineStore.operation(operation, server: c.store)
    end

    ctx = %{s: s, c: c, store: c.store, dir: root, folder: c.folder, home: s.opts[:os_home]}
    program(ctx, folded("s-1"))
  end

  describe "the way in" do
    # The store it names is none, so an answer that asked it for anything is another.
    test "is closed to a run but for its own four requests, with one reason", ctx do
      assert {:ok, scope} = Runs.scope(run(ctx, "hr_pear"), ctx.s.opts)
      nowhere = %{scope | store: :no_such_store, repo: :no_such_repo, opts: []}

      for type <- Protocol.types() -- @asked do
        asked = %{"type" => type, "task_id" => "t", "folder_id" => "f", "agent" => "paper"}
        assert {type, Executor.call(nowhere, asked)} == {type, {:error, :not_for_a_run}}
      end

      for {type, fields} <- [
            {"coding_turn", %{"intent" => "continue", "task_id" => "t", "text" => "Go on"}},
            {"coding_status", %{"original_request_id" => "turn.hr_pear"}},
            {"coding_cancel", %{"task_id" => "t", "turn_id" => "u"}},
            {"coding_answer", %{"task_id" => "t", "turn_id" => "u", "decision_id" => "d"}}
          ] do
        asked = Map.put(fields, "type", type)
        taken = Executor.call(%{nowhere | opts: scope.opts}, asked)
        assert {^type, {:error, {:store_unavailable, _}}} = {type, taken}
      end

      assert Protocol.refusal(:not_for_a_run) =~ "chat or a job"
    end

    test "is this computer's, with nothing of an app's but the owner", ctx do
      run = run(ctx, "hr_pear", %{origin_kind: "scheduled", parent_job_id: "job-7"})
      run = Map.put(run, :origin_session_id, "cron_job-7_3")
      assert {:ok, scope} = Runs.scope(run, ctx.s.opts)
      app = Map.take(ctx.s, [:home, :owner, :executor_id, :store, :repo, :binding_revision])
      assert Map.take(scope, Map.keys(app)) == app
      assert scope.actor == "job:job-7"
      origin = %{kind: "scheduled", session_id: "cron_job-7_3"}
      assert scope.run == %{id: "hr_pear", lineage: "job:job-7", origin: origin}

      assert Enum.sort(Map.keys(scope) -- Map.keys(app)) == [:actor, :opts, :run]
    end

    test "is the run's alone: no other door takes one", ctx do
      assert {:ok, scope} = Runs.scope(started(ctx, "hr_pear"), ctx.s.opts)
      asked = request(ctx.s, "status", %{"original_request_id" => "turn.hr_pear"})
      assert Service.call(scope, asked) == {:error, :not_authorized}

      linked = %{
        "home" => scope.home,
        "actor" => scope.actor,
        "stream" => "stream",
        "client" => "phone",
        "device" => "device",
        "peer_id" => "peer",
        "project_grant" => nil,
        "request" => asked
      }

      # It says whose app asks, and has no word for a run.
      assert Coding.validate("status", linked) == :ok
      invalid = {:error, "This Code request is invalid."}
      assert Coding.validate("status", Map.put(linked, "run", scope.run)) == invalid
      assert Coding.validate("status", %{linked | "client" => "run"}) == invalid
      assert Coding.validate("status", Map.drop(linked, ["client", "device"])) == invalid

      # And its own door takes no one else.
      assert_raise FunctionClauseError, fn -> Executor.run(ctx.s, :status) end
    end

    test "takes what the contract takes", ctx do
      run = started(ctx, "hr_pear")
      none = untouched(ctx)
      long = String.duplicate("a", 49_153)

      for {work, why} <- [
            {%{text: " \n"}, :invalid_field},
            {%{text: "Fold\0it"}, :invalid_field},
            {%{text: long}, :invalid_field},
            {%{agent: "papyrus"}, :invalid_field}
          ] do
        assert Runs.start(run, work(ctx, work), none.opts) == {:error, why}
      end

      assert nothing?(none)
    end

    test "is shut while Code is off, but for the end of what is there", ctx do
      run = started(ctx, "hr_pear")
      off = Keyword.put(ctx.s.opts, :enabled?, fn -> false end)
      assert Runs.start(run, work(ctx), off) == {:error, :disabled}
      asked = going_on("t", "Go on")
      assert Runs.go_on(run, asked, off) == {:error, :disabled}
      assert Runs.status(run, off) == {:error, :never_started}
      assert tasks(ctx) == []
    end
  end

  describe "a run's start" do
    test "is one session of the run's, on the run's own place", ctx do
      gate = gate(ctx, "gate")
      ctx = program(ctx, sheet("s-1") <> "\nIFS= read -r passed < gate\n" <> folded())
      run = started(ctx, "hr_pear")
      assert {:ok, answer} = Runs.start(run, work(ctx), ctx.s.opts)
      %{task_id: id, thread_id: thread, turn_id: turn} = answer
      assert answer.executor_id == ctx.s.executor_id
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms

      assert [%{"title" => "Fold a crane", "extra_folders" => nil} = task] = tasks(ctx)
      assert {task["task_id"], task["worktree_root"]} == {id, ctx.dir}
      assert [%{"source" => "one_shot", "thread_id" => ^thread}] = rows(ctx, "coding_threads")
      assert [%{"intent" => "start", "actor" => "chat:main-1"}] = rows(ctx, "coding_turns")

      assert read(ctx, run) |> Map.take([:status, :turn_id, :thread_id, :task_id]) ==
               at_work(answer)

      # Its place is the one it was admitted on, and no second one.
      assert [%{"holder" => ^thread, "source" => "one_shot"}] = places(ctx)
      assert [%{"holder" => ^thread, "root" => root}] = rows(ctx, "coding_writes")
      assert root == ctx.dir

      # However often it is asked for, and asked after.
      assert Runs.start(run, work(ctx), ctx.s.opts) == {:ok, answer}
      assert {:ok, %{status: "running", turn_id: ^turn}} = Runs.status(run, ctx.s.opts)
      assert Runs.start(run, work(ctx, %{text: "Fold a boat"}), ctx.s.opts) |> conflict?()

      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      File.close(open)
      assert {:ok, %{status: "completed", task_id: ^id}} = Runs.status(run, ctx.s.opts)
      assert [_one] = tasks(ctx)
    end

    # As a folder under `/tmp` is on a Mac, whose name there is a link.
    test "is in the folder the run was admitted on, by whatever name it has", ctx do
      link = Path.join(ctx.home, "link")
      File.ln_s!(ctx.home, link)
      folder = Path.join(link, Path.basename(ctx.dir))
      refute folder == ctx.dir
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{folder: folder}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert [%{"worktree_root" => root}] = tasks(ctx)
      assert root == ctx.dir
    end

    test "needs a folder that is there", ctx do
      run = started(ctx, "hr_pear")
      none = untouched(ctx)
      asked = work(ctx, %{folder: Path.join(ctx.home, "nowhere")})
      assert Runs.start(run, asked, none.opts) == {:error, :folder_unavailable}
      assert nothing?(none)
      assert tasks(ctx) == []
    end

    test "that left no record is void from then on, and says so", ctx do
      run = started(ctx, "hr_pear")
      assert Runs.status(run, ctx.s.opts) == {:error, :never_started}
      assert {:error, _void} = Runs.start(run, work(ctx), ctx.s.opts)
      assert Runs.status(run, ctx.s.opts) == {:error, :never_started}
      assert tasks(ctx) == []
      assert commands(ctx) == []
    end

    test "comes to nothing where the run was cancelled as it was prepared", ctx do
      run = started(ctx, "hr_pear")

      cancelled = fn task, _request, _opts ->
        assert {:ok, {:recorded, "cancelled"}} =
                 one_shot(ctx, {:finish, run.id, "cancelled", nil})

        {:ok, %{program: "/usr/bin/false", argv: [], env: %{}, cwd: task.cwd, launch: stays_up()}}
      end

      none = untouched(ctx, prepare: cancelled)
      assert Runs.start(run, work(ctx), none.opts) == {:error, :not_authorized}
      assert unstarted?(none)
      assert tasks(ctx) == []
      assert places(ctx) == []
    end

    test "is not of a run nobody admitted, nor of one that is over, and looks at nothing", ctx do
      id = worked!(ctx, "hr_lime")
      none = untouched(ctx)
      unknown = run(ctx, "hr_fig")
      over = started(ctx, "hr_pear")
      assert {:ok, _} = one_shot(ctx, {:finish, over.id, "failed", "timeout"})

      for run <- [unknown, over] do
        assert Runs.start(run, work(ctx), none.opts) == {:error, :not_authorized}
        asked = going_on(id, "Go on")
        assert Runs.go_on(run, asked, none.opts) == {:error, :not_authorized}
      end

      assert nothing?(none)
      assert [_one] = tasks(ctx)

      # A store that does not answer has not said that a run is over.
      assert {:ok, scope} = Runs.scope(over, ctx.s.opts)
      mute = %{scope | store: :no_such_store}
      assert {:error, {:store_unavailable, _}} = Executor.OneShot.at_work(mute)
    end
  end

  # Its time is the run's, and nobody else can name it.
  describe "a run without a time limit" do
    test "starts nothing and goes on nowhere, and looks at nothing", ctx do
      id = worked!(ctx, "hr_lime")
      run = started(ctx, "hr_pear")
      none = untouched(ctx)
      listed = rows(ctx, "coding_project_roots")
      folder = fresh_folder!(ctx)

      # The last is a millisecond over the longest.
      for ms <- [:none, nil, 0, -1, "30", 4_294_967_296] do
        limit = if ms == :none, do: %{}, else: %{limit_ms: ms}
        work = ctx |> work(%{folder: folder}) |> Map.delete(:limit_ms) |> Map.merge(limit)
        more = id |> going_on("Go on") |> Map.delete(:limit_ms) |> Map.merge(limit)
        assert {limit, Runs.start(run, work, none.opts)} == {limit, {:error, :invalid_field}}
        assert {limit, Runs.go_on(run, more, none.opts)} == {limit, {:error, :invalid_field}}
      end

      assert nothing?(none)
      assert rows(ctx, "coding_project_roots") == listed
      assert [_one] = tasks(ctx)
      # No request of an app's can name one.
      send = Map.put(started_by_app(ctx, "Fold a boat"), "limit_ms", @limit_ms)
      assert Service.call(ctx.s, request(ctx.s, "turn", send)) == {:error, :unknown_field}
    end
  end

  describe "a run that goes on" do
    test "does so in the session its lineage left, which stays a run's", ctx do
      id = worked!(ctx, "hr_pear")
      run = started(ctx, "hr_plum")
      assert {:ok, answer} = Runs.go_on(run, going_on(id, "Now unfold it"), ctx.s.opts)
      assert %{task_id: ^id, thread_id: thread} = answer
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert commands(ctx) == [["fold", "--", "Fold a crane"], again("Now unfold it")]
      assert [%{"source" => "one_shot", "thread_id" => ^thread}] = rows(ctx, "coding_threads")
      assert %{status: "completed", task_id: ^id, native_id: "s-1"} = read(ctx, run)
      assert [_one] = tasks(ctx)
      # It named no model, and the one the session ran on is no choice of the run's.
      assert [%{"model" => "folder-2"}] = rows(ctx, "coding_threads")
      assert [nil, nil] = for(t <- rows(ctx, "coding_turns"), do: t["requested_model"])
      # The same once more is the same turn, though the session has moved on.
      assert Runs.go_on(run, going_on(id, "Now unfold it"), ctx.s.opts) == {:ok, answer}
    end

    # Each is named by its exact ID. The owner's own is open in a terminal, which would be
    # looked at once more for a Send.
    test "does so in no session that is not its own, and looks at none", ctx do
      owners = sent!(ctx, started_by_app(ctx, "Fold a boat"))
      held!(ctx, "s-1")
      other = worked!(program(ctx, folded("s-2")), "hr_fig", %{origin_session_id: "main-2"})
      taken = worked!(program(ctx, folded("s-3")), "hr_pear")
      sent!(program(ctx, folded("s-3")), on_row(ctx, taken, "continue", "Smaller, please"))
      failed = worked!(program(ctx, sheet("s-4") <> "\nexit 1"), "hr_lime", %{}, :unknown)
      run = started(ctx, "hr_plum")
      none = untouched(ctx)

      for id <- [owners, other, taken, failed, "nobody"] do
        refused = Runs.go_on(run, going_on(id, "Go on"), none.opts)
        assert {id, refused} == {id, {:error, :resume_not_owned}}
      end

      assert nothing?(none)
      assert %{status: "starting", turn_id: nil} = read(ctx, run)
    end

    test "waits for no app that has the session open", ctx do
      id = worked!(ctx, "hr_pear")
      held!(ctx, "s-1")
      run = started(ctx, "hr_plum")
      refused = Runs.go_on(run, going_on(id, "Go on"), ctx.s.opts)
      assert {:error, {:held_elsewhere, "This session is open in a terminal." <> _}} = refused
      assert %{status: "starting", turn_id: nil} = read(ctx, run)
    end
  end

  describe "a run's turn" do
    test "builds, copies, shortens and takes back nothing, and brings nothing with it", ctx do
      id = worked!(ctx, "hr_pear")
      run = started(ctx, "hr_plum")
      none = untouched(ctx, prepare: &anything/3)
      assert {:ok, scope} = Runs.scope(run, none.opts)
      go_on = %{"intent" => "continue", "task_id" => id, "expected_rev" => 1, "text" => "Go on"}
      place = %{"agent" => "paper", "folder_id" => ctx.folder, "expected_rev" => 0}
      start = Map.merge(place, %{"intent" => "start", "text" => "Fold"})

      for asked <- [
            %{start | "intent" => "build"},
            %{go_on | "intent" => "fork"},
            %{go_on | "intent" => "compact"},
            %{go_on | "intent" => "restore_files"} |> Map.put("before_item_id", "i"),
            Map.put(go_on, "before_item_id", "i"),
            Map.put(go_on, "attach_ids", ["shot_01"]),
            Map.put(go_on, "extra_folders", []),
            Map.put(start, "attach_ids", ["shot_01"]),
            Map.put(start, "extra_folders", [ctx.folder]),
            Map.put(start, "permission_id", "p"),
            Map.put(start, "policy_revision", "p"),
            Map.put(start, "command_id", "c"),
            Map.put(start, "project_id", ctx.c.project),
            Map.put(start, "ultracode", true),
            Map.put(start, "fast", true)
          ] do
        asked = Map.merge(asked, %{"type" => "coding_turn", "request_id" => "turn.hr_plum"})
        assert {asked, Executor.call(scope, asked)} == {asked, {:error, :not_for_a_run}}
      end

      assert nothing?(none)
      assert [_one] = tasks(ctx)
    end

    test "runs with the first permissions its harness can work with alone", ctx do
      ctx = pencils(ctx, nil)
      # What the owner runs their own sessions with is neither read nor moved.
      saved = preferred!(ctx, %{"side" => "front"})
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{agent: "pencil"}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      # A soft pencil would smudge, so the best that is left is the front.
      run = started(ctx, "hr_plum", %{vendor: "pencil"})
      soft = Map.put(going_on(id, "Shade it"), :model, "8B")
      assert {:ok, _} = Runs.go_on(run, soft, ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      # And not what the session last ran with.
      run = started(ctx, "hr_fig", %{vendor: "pencil"})
      assert {:ok, _} = Runs.go_on(run, going_on(id, "Ink it"), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      with = for %{"with" => with} <- said(ctx, "opened"), do: with
      assert Enum.map(with, & &1["permissions"]["side"]) == ["both", "front", "both"]
      assert Enum.map(with, & &1["model"]) == [nil, "8B", nil]
      assert preference(ctx) == saved
    end

    test "is refused where nobody may be away, each for its own reason", ctx do
      ctx = pencils(ctx, "ask")
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      none = untouched(ctx, prepare: nil, check: nil)
      refused = Runs.start(run, work(ctx, %{agent: "pencil"}), none.opts)
      assert refused == {:error, :unattended_not_allowed}
      assert {:ok, _} = one_shot(ctx, {:finish, run.id, "failed", "unattended_not_allowed"})

      run = started(ctx, "hr_plum", %{vendor: "chalk"})
      refused = Runs.start(run, work(ctx, %{agent: "chalk"}), none.opts)
      assert refused == {:error, :unattended_unavailable}
      assert unstarted?(none)
      assert tasks(ctx) == []

      for why <- [:unattended_not_allowed, :unattended_unavailable] do
        assert Protocol.refusal(why) =~ ~r/\A[A-Z].*\.\z/
        # No app is sent one: they are none of the contract's.
        refute Atom.to_string(why) in Protocol.error_codes()
      end

      # One that an app is sent too may say another thing there.
      assert Protocol.refusal(:resume_not_owned) =~ "a run cannot go on in it"
      assert Protocol.error(nil, :resume_not_owned).message =~ "Continue it where it started"
    end

    test "runs on the model and the effort it names, and on no others", ctx do
      ctx = pencils(ctx, nil)
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      pencil = &work(ctx, Map.merge(%{agent: "pencil"}, &1))

      for {choice, why} <- [
            {%{model: "3H"}, :invalid_model},
            {%{model: "8B", effort: "firm"}, :invalid_effort},
            {%{effort: "gentle"}, :invalid_effort}
          ] do
        assert Runs.start(run, pencil.(choice), ctx.s.opts) == {:error, why}
      end

      hard = pencil.(%{model: "2H", effort: "firm"})
      assert {:ok, %{task_id: id}} = Runs.start(run, hard, ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert [%{"with" => %{"model" => "2H", "effort" => "firm"}}] = said(ctx, "opened")
      assert [%{"requested_model" => "2H", "effort" => "firm"}] = rows(ctx, "coding_turns")

      # An effort alone is for the pencil it takes up by itself.
      ctx = pencils(ctx, nil, ":", "d-2")
      run = started(ctx, "hr_plum", %{vendor: "pencil"})
      firm = pencil.(%{effort: "firm"})
      assert {:ok, %{task_id: id}} = Runs.start(run, firm, ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert [_, %{"with" => %{"model" => nil, "effort" => "firm"}}] = said(ctx, "opened")
    end
  end

  describe "a run's session" do
    test "is no other session's to see or write to until the owner writes in it", ctx do
      id = worked!(ctx, "hr_pear")
      gate = gate(ctx, "gate")
      ctx = program(ctx, sheet("s-2") <> "\nIFS= read -r passed < gate\n" <> folded())
      fields = started_by_app(ctx, "Fold a boat")
      assert {:ok, %{"task_id" => own}} = Service.call(ctx.s, request(ctx.s, "turn", fields))
      assert_receive {:coding_activity, _, ^own, :running}, @turn_ms
      from = %{task_id: own, turn_id: view!(ctx, own)["turn_id"]}

      assert reachable(ctx, from) == []
      # As a session that is not there.
      for name <- [id, "Fold a crane", "nobody"],
          do: assert({name, write(ctx, from, name)} == {name, {:error, :unknown_session}})

      # The owner is shown it all the same.
      assert %{"title" => "Fold a crane"} = row!(ctx, id)
      ctx = program(ctx, folded("s-1"))
      sent!(ctx, on_row(ctx, id, "continue", "Smaller, please"))

      assert reachable(ctx, from) == [id]
      assert {:ok, %{target: %{task_id: ^id}}} = write(ctx, from, "Fold a crane")
      assert {:ok, %{target: %{task_id: ^id}}} = write(ctx, from, id)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^own, :completed}, @turn_ms
      File.close(open)
    end

    # Its harness has written nothing of it yet.
    test "opens with an empty page while its first turn starts", ctx do
      gate = gate(ctx, "gate")
      ctx = program(ctx, "IFS= read -r passed < gate\n" <> folded("s-1"))
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      asked = request(ctx.s, "history", %{"task_id" => id})
      assert {:ok, %{"items" => [], "next_cursor" => nil}} = Service.call(ctx.s, asked)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      File.close(open)
      assert Service.call(ctx.s, asked) == {:error, :history_unavailable}
    end
  end

  # A home's own two origins of a run that Code's list names.
  @job %{origin_kind: "scheduled", parent_job_id: "job-7", origin_session_id: "cron_job-7_3"}

  describe "Code's list says who started a session:" do
    test "the chat or the job whose run did, for as long as the session is there", ctx do
      chat = worked!(ctx, "hr_pear")
      job = worked!(program(ctx, folded("s-2")), "hr_plum", @job)
      own = sent!(program(ctx, folded("s-3")), started_by_app(ctx, "Fold a boat"))
      said = &{&1, started_by(ctx, &1)}
      assert Enum.map([chat, job, own], said) == [{chat, "chat"}, {job, "job"}, {own, nil}]

      # Its owner goes on in the one from Code, and in the other outside it.
      again = program(ctx, folded("s-1"))
      assert sent!(again, on_row(ctx, chat, "continue", "Smaller, please")) == chat
      found!(ctx, "s-2", %{native_turn: "f-2"})
      assert {"code", "code"} = {elem(whose(ctx, chat), 0), elem(whose(ctx, job), 0)}
      assert Enum.map([chat, job], said) == [{chat, "chat"}, {job, "job"}]

      # What they copy of one is their own.
      drawn = worked!(pencils(ctx, nil), "hr_lime", %{vendor: "pencil"})
      copies = pencils(ctx, nil, ":", "d-2")
      copy = sent!(copies, on_row(copies, drawn, "fork", "Now a swan"))
      assert Enum.map([drawn, copy], said) == [{drawn, "chat"}, {copy, nil}]

      # Where Code was not given the folder, each says it too.
      ctx = access!(ctx, "ungrant")
      assert row!(ctx, chat)["started_by"] == "chat"
      late = worked!(program(ctx, folded("s-5")), "hr_fig", @job)
      assert %{"restriction" => "access_required"} = row!(ctx, late)
      assert started_by(ctx, late) == "job"
    end

    test "one that neither started has no such field", ctx do
      id = worked!(ctx, "hr_pear", %{origin_session_id: nil})
      assert [%{"lineage" => "run:hr_pear"}] = rows(ctx, "coding_runs")
      assert started_by(ctx, id) == nil
      refute automated?(ctx, id)
    end
  end

  describe "a list without what a program started" do
    test "has no job's session until its owner takes that up, and then has it at once", ctx do
      write = &sent!(&1, on_row(&1, &2, "continue", "Smaller, please"))
      pin = &told!(&1, "update", changing(&1, &2, %{"pinned" => true}))
      # Paper takes no name, and a name is kept by the same step of the store.
      name = &named!(&1, changing(&1, &2, %{"title" => "The red crane"}))

      for {{how, take_up}, n} <- Enum.with_index(write: write, pin: pin, name: name) do
        ctx = program(ctx, folded("s-#{n}"))
        id = worked!(ctx, "hr_#{how}", @job)
        assert {how, automated?(ctx, id)} == {how, true}
        cursor = cursor(ctx)
        take_up.(ctx, id)
        assert {how, automated?(ctx, id)} == {how, false}
        assert {how, changed(ctx, cursor, id)["automated"]} == {how, false}
      end
    end

    test "has no job's session after a further run of the job's, and has one that went on elsewhere",
         ctx do
      id = worked!(ctx, "hr_pear", @job)
      run = started(ctx, "hr_plum", @job)
      assert {:ok, %{task_id: ^id}} = Runs.go_on(run, going_on(id, "Again"), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert automated?(ctx, id)
      cursor = cursor(ctx)
      found!(ctx, "s-1", %{native_turn: "f-9"})
      refute automated?(ctx, id)
      assert changed(ctx, cursor, id)["automated"] == false
    end

    # The job's run asks nobody. The session is its job's still where the run's turn has no known
    # end, and somebody can have gone on in it in a terminal, which then asks.
    test "has a job's session while a terminal asks there, and not for what its run asks", ctx do
      asks = %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &asking/3)}}
      gate = gate(ctx, "gate")

      assert {:ok, %{task_id: asked}} =
               Runs.start(started(ctx, "hr_pear", @job), work(ctx), asks.s.opts)

      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^asked, :interrupted}, @turn_ms
      File.close(open)
      refute_received {:coding_activity, _, ^asked, :needs_input}
      assert automated?(ctx, asked)

      lost = program(ctx, sheet("s-4") <> "\nexit 1")
      id = worked!(lost, "hr_plum", @job, :unknown)
      assert automated?(ctx, id)
      cursor = cursor(ctx)
      card = terminal_asks!(ctx, "s-4")
      assert %{"activity" => "needs_answer", "automated" => false} = changed(ctx, cursor, id)
      refute automated?(ctx, id)

      cursor = cursor(ctx)
      assert {:ok, :ended} = terminal(ctx, {:end, card.session, card, "resolved"})
      assert changed(ctx, cursor, id)["automated"] == true
      assert automated?(ctx, id)
      assert started_by(ctx, id) == "job"
    end

    test "has each session that a chat's run started, whatever it does", ctx do
      gate = gate(ctx, "gate")
      asks = %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &asking/3)}}
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id, turn_id: turn}} = Runs.start(run, work(ctx), asks.s.opts)
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      refute automated?(ctx, id)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
      File.close(open)
      refute automated?(ctx, id)
      answered!(ctx, id, turn)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      refute automated?(ctx, id)
    end

    # It is no less the job's for that, and its owner approves the folder first.
    test "has no job's session where Code was not given the folder", ctx do
      ctx = beside(ctx, "Orchard")
      id = worked!(ctx, "hr_pear", @job)
      assert automated?(ctx, id)
      assert waits(ctx, id) == ~w(open grant forget)
    end
  end

  describe "a run in a folder Code was not given" do
    test "works there to its end, as does the one that goes on", ctx do
      ctx = beside(ctx, "Orchard")
      assert listed(ctx) == nil
      works_twice!(ctx)
      # As the folders' page would list it, and as it does from then on.
      assert %{"approved" => 0, "granted" => 0, "revision" => 1} = row = listed(ctx)
      assert {:ok, %{"folders" => folders}} = Service.call(ctx.s, request(ctx.s, "folders"))
      shown = Enum.find(folders, &(&1["folder_id"] == row["folder_id"]))
      assert %{"name" => "Orchard", "approved" => false, "revision" => 1} = shown
    end

    test "does so where the owner took the approval back", ctx do
      ctx = access!(ctx, "ungrant")
      before = listed(ctx)
      assert before["approved"] == 0
      works_twice!(ctx)
      assert listed(ctx) == before
    end

    test "works anywhere in the checkout it was admitted on", ctx do
      ctx = access!(ctx, "ungrant")
      press = Path.join(ctx.dir, "press")
      File.mkdir_p!(press)
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{folder: press}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert [%{"worktree_root" => root}] = tasks(ctx)
      assert root == ctx.dir
      assert commands(%{ctx | dir: press}) == [["fold", "--", "Fold a crane"]]
    end

    test "goes on there once the app that had its session open has closed it", ctx do
      ctx = ctx |> beside("Orchard") |> pencils(nil)
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{agent: "pencil"}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      left_open!(ctx, "d-1")
      assert %{"holder" => "external"} = row!(ctx, id)

      run = started(ctx, "hr_plum", %{vendor: "pencil"})
      closed = fn "pencil", _opts -> {:ok, %{held: %{}, processes: []}} end
      opts = Keyword.put(ctx.s.opts, :holds, closed)
      assert {:ok, %{task_id: ^id}} = Runs.go_on(run, going_on(id, "Ink it"), opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    end

    test "works in no other, and has nothing looked at for one", ctx do
      orchard = beside(ctx, "Orchard")
      shed = beside(ctx, "Shed")
      run = started(orchard, "hr_pear")
      none = untouched(ctx)

      # Nobody named the first to Code, and the owner approved the second.
      for other <- [shed.dir, ctx.dir] do
        refused = Runs.start(run, work(ctx, %{folder: other}), none.opts)
        assert {other, refused} == {other, {:error, :binding_mismatch}}
      end

      assert listed(shed) == nil

      # Nor by the folder's ID, where every request comes in.
      assert {:ok, scope} = Runs.scope(run, none.opts)
      place = %{"agent" => "paper", "folder_id" => ctx.folder, "expected_rev" => 0}
      asked = %{"type" => "coding_turn", "request_id" => "turn.hr_pear", "text" => "Fold"}
      asked = asked |> Map.merge(place) |> Map.put("intent", "start")
      assert Executor.call(scope, asked) == {:error, :binding_mismatch}
      access!(ctx, "ungrant")
      assert Executor.call(scope, asked) == {:error, :binding_mismatch}

      assert nothing?(none)
      assert tasks(ctx) == []
    end

    test "works in none that Code never opens, though it was admitted there", ctx do
      ctx = beside(ctx, "private/press")
      run = started(ctx, "hr_pear")
      none = untouched(ctx)
      assert Runs.start(run, work(ctx), none.opts) == {:error, :protected_root}
      assert listed(ctx) == nil
      assert nothing?(none)
      assert tasks(ctx) == []
    end

    test "has none listed for a start that comes to nothing", ctx do
      ctx = beside(ctx, "Orchard")
      run = started(ctx, "hr_pear")
      off = Keyword.put(ctx.s.opts, :enabled?, fn -> false end)
      assert Runs.start(run, work(ctx), off) == {:error, :disabled}
      assert {:ok, _} = one_shot(ctx, {:finish, run.id, "failed", "timeout"})

      for run <- [run, run(ctx, "hr_fig")],
          do: assert(Runs.start(run, work(ctx), ctx.s.opts) == {:error, :not_authorized})

      assert listed(ctx) == nil
    end

    test "goes on though the owner's word on the folder changes, and the owner's turn does not",
         ctx do
      for {ctx, sheet, moves} <- [
            {beside(ctx, "Orchard"), "s-1", ~w(grant ungrant)},
            {ctx, "s-2", ~w(ungrant)}
          ] do
        {ctx, later} = held_open(ctx, sheet)
        run = started(ctx, "hr_" <> sheet)
        assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
        open = launched!(ctx)
        for op <- moves, do: access!(ctx, op)
        closing = CodingDriver.open_gate(later)
        assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
        Enum.each([open, closing], &File.close/1)
        assert %{status: "completed", outcome: nil} = read(ctx, run)
      end

      # The one ends where it asks next, and the other as the owner says it.
      access!(ctx, "grant")

      for {sheet, taken_back, ended} <- [
            {"s-3", &unsaid!/1, {"failed", "access_changed"}},
            {"s-4", &access!(&1, "ungrant"), {"interrupted", "access_revoked"}}
          ] do
        {ctx, later} = held_open(ctx, sheet)
        asked = request(ctx.s, "turn", started_by_app(ctx, "Fold a boat"))
        assert {:ok, %{"turn_id" => turn}} = Service.call(ctx.s, asked)
        open = launched!(ctx)
        taken_back.(ctx)
        closing = if sheet == "s-3", do: [CodingDriver.open_gate(later)], else: []
        assert ended!(ctx, turn) == ended
        Enum.each([open | closing], &File.close/1)
        access!(ctx, "grant")
      end
    end

    test "ends all the same where its folder is gone, and as Code is turned off", ctx do
      {ctx, _later} = held_open(beside(ctx, "Orchard"), "s-1")
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      open = launched!(ctx)
      moved = Path.join(ctx.home, "Meadow")
      File.rename!(ctx.dir, moved)
      # Its owner is told how it stands all the same: that is not read in the folder.
      assert waits(ctx, id) == ~w(open cancel grant forget)
      closing = CodingDriver.open_gate(Path.join(moved, "later"))
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      Enum.each([open, closing], &File.close/1)
      assert %{status: "failed", outcome: "access_changed"} = read(ctx, run)

      {ctx, _later} = held_open(beside(ctx, "Shed"), "s-2")
      run = started(ctx, "hr_plum")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      open = launched!(ctx)
      :ok = Live.revoke(ctx.s.opts[:registry], :all)
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      File.close(open)
      assert %{status: "cancelled", outcome: "access_revoked"} = read(ctx, run)
    end
  end

  describe "a run's session in a folder Code was not given" do
    test "has a place for every request of the contract" do
      requests = requests()
      names = requests |> Map.keys() |> Enum.sort()
      types = names |> Enum.map(&hd(String.split(&1, "/"))) |> Enum.uniq()
      assert types == Enum.sort(Protocol.types())
      assert @placed |> Map.values() |> List.flatten() |> Enum.sort() == names
      naming = for {name, one} <- requests, is_map_key(one["properties"], "task_id"), do: name
      assert Enum.sort(naming) == Enum.sort(@placed.looks ++ @placed.shut ++ @placed.apart)
    end

    test "shows its owner how it stands, and is theirs to stop", ctx do
      ctx = beside(ctx, "Orchard")
      recorded!(ctx, "s-1")
      gate(ctx, "gate")
      ctx = program(ctx, sheet("s-1") <> "\nIFS= read -r passed < gate")
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id, turn_id: turn}} = Runs.start(run, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms

      view = told!(ctx, "open", %{"task_id" => id, "history" => true})
      assert %{"active_turn_id" => ^turn, "folder_name" => "Orchard", "history" => nil} = view

      assert view |> Map.delete("history") |> Map.keys() |> Enum.sort() ==
               Enum.sort(@state ++ (@at_work -- @state))

      assert %{"turn_id" => ^turn, "tail" => false} =
               live = told!(ctx, "live", %{"task_id" => id})

      assert Map.keys(live) == Enum.sort(["tail" | @at_work])
      # Its turns are listed as they end.
      assert %{"turns" => []} = told!(ctx, "details", %{"task_id" => id})

      stop = %{"task_id" => id, "turn_id" => turn, "expected_rev" => view["revision"]}
      assert %{"status" => "stopping"} = told!(ctx, "cancel", stop)
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      assert %{status: "cancelled", outcome: "owner_stop"} = read(ctx, run)

      # And the run's own to stop.
      ctx = program(ctx, sheet("s-2") <> "\nIFS= read -r passed < gate")
      run = started(ctx, "hr_plum")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      assert Runs.stop(run, ctx.s.opts) == {:ok, %{status: "stopping"}}
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
    end

    test "says that the folder waits, beside what can be done all the same", ctx do
      approved = ctx
      ctx = beside(ctx, "Orchard")
      gate = gate(ctx, "gate")
      at_work = program(ctx, sheet("s-1") <> "\nIFS= read -r passed < gate\n" <> folded())

      assert {:ok, %{task_id: id}} =
               Runs.start(started(ctx, "hr_pear"), work(ctx), at_work.s.opts)

      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      assert waits(ctx, id) == ~w(open cancel grant forget)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      File.close(open)
      assert waits(ctx, id) == ~w(open grant forget)

      torn = %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &torn/3)}}
      assert waits(ctx, worked!(torn, "hr_plum", %{}, :failed)) == ~w(open grant forget)
      none = program(ctx, "exit 1")
      assert waits(ctx, worked!(none, "hr_fig", %{}, :unknown)) == ~w(open grant forget)

      # The owner's own, where they took the approval back, has nothing new.
      own = sent!(program(approved, folded("s-5")), started_by_app(approved, "Fold a boat"))
      access!(approved, "ungrant")
      row = row!(ctx, own)
      assert {row["restriction"], row["allowed_actions"]} == {"access_required", ~w(grant forget)}
    end

    # As any row there, it offers no folder that an app could not call by its name.
    test "offers no folder whose name can't be shown", ctx do
      ctx = beside(ctx, "Or" <> <<0x202E::utf8>> <> "chard")
      id = worked!(ctx, "hr_pear")
      assert waits(ctx, id) == ~w(open forget)
      refute is_map_key(row!(ctx, id), "folder_name")
    end

    # Each of these is a control, which waits for the folder.
    test "shows a turn at work without what could be asked of it", ctx do
      ctx = beside(ctx, "Orchard")
      gate(ctx, "gate")
      ctx = %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &busy/3)}}
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
      assert {:ok, %{goal: %{}, stoppable: ["step-1"], pending: [card]}} = Live.view(ctx.s, id, 0)
      assert [%{kind: "allow_once"}, %{kind: "deny", reason: true}] = card.choices

      assert %{"activity" => "needs_answer"} = view = told!(ctx, "open", %{"task_id" => id})
      assert view["allowed_actions"] == ~w(open cancel grant forget)
      assert Enum.sort(Map.keys(view)) == Enum.sort(@state ++ (@at_work -- @state))
      live = told!(ctx, "live", %{"task_id" => id})
      assert Map.keys(live) == Enum.sort(["tail" | @at_work])

      # The request is shown, and the test's app sends no reason with a no.
      for %{"pending" => [shown]} <- [view, live] do
        assert shown["decision_id"] == card.decision_id
        assert Enum.map(shown["choices"], & &1["kind"]) == ~w(allow_once deny)
        refute Enum.any?(shown["choices"], &is_map_key(&1, "reason"))
      end

      assert Runs.stop(run, ctx.s.opts) == {:ok, %{status: "stopping"}}
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
    end

    # Each answer has the fields named here and no other: what is told of a session in an
    # approved folder beside them (its history, its tail, its mode) is not in it.
    test "says no more of itself than its row does, once its turn is over", ctx do
      ctx = beside(ctx, "Orchard")
      recorded!(ctx, "s-1")
      id = worked!(ctx, "hr_pear")
      view = told!(ctx, "open", %{"task_id" => id})
      assert Enum.sort(Map.keys(view)) == Enum.sort(@state ++ (Map.keys(@at_rest) -- @state))
      assert Map.take(view, Map.keys(@at_rest)) == @at_rest
      row = row!(ctx, id)
      own = @state -- ~w(executor_id observed_model observed_model_label)
      assert Map.take(view, own) == Map.take(row, own)

      live = told!(ctx, "live", %{"task_id" => id})
      assert live == Map.put(@at_rest, "tail", false)
      assert %{"resync" => true} = told!(ctx, "live", %{"task_id" => id, "after_seq" => 3})

      details = told!(ctx, "details", %{"task_id" => id})
      assert Map.keys(details) == ~w(revision task_id turns)
      assert [%{"status" => "completed"}] = details["turns"]

      turn = %{"task_id" => id, "turn_id" => hd(details["turns"])["turn_id"]}
      stop = Map.put(turn, "expected_rev", view["revision"])
      assert told!(ctx, "cancel", stop) == %{"status" => "completed"}

      # Once the folder is approved, each of them says what it says of any session.
      access!(ctx, "grant")
      view = told!(ctx, "open", %{"task_id" => id, "history" => true})
      assert %{"tail" => true, "mode" => nil, "history" => %{"items" => [item]}} = view
      assert %{"text" => "A folded crane."} = item
      assert %{"tail" => true} = told!(ctx, "live", %{"task_id" => id})
    end

    test "is followed by no app, and one that followed it is told no more", ctx do
      ctx = beside(ctx, "Orchard")
      recorded!(ctx, "s-1")
      id = worked!(ctx, "hr_pear")
      refute is_map_key(told!(ctx, "open", %{"task_id" => id, "history" => true}), "tail")
      assert tails(ctx, id) == []

      # As it was open in the app, somebody folded on, and the owner took the approval back.
      access!(ctx, "grant")
      assert %{"tail" => true} = told!(ctx, "open", %{"task_id" => id})
      assert [tail] = tails(ctx, id)
      written!(ctx, "s-1", "A paper boat.")
      assert_receive {:coding_tail, _, ^id, _, 1}, @turn_ms
      live = told!(ctx, "live", %{"task_id" => id})
      assert %{"tail" => true, "items" => [%{"text" => "A paper boat."}]} = live
      access!(ctx, "ungrant")
      assert tails(ctx, id) == [tail]
      assert told!(ctx, "live", %{"task_id" => id}) == Map.put(@at_rest, "tail", false)
      view = told!(ctx, "open", %{"task_id" => id})
      assert view["items"] == [] and not is_map_key(view, "tail")
    end

    test "opens by the requests that look at it alone, and by each other once the folder is approved",
         ctx do
      ctx = ctx |> beside("Orchard") |> heard()
      recorded!(ctx, "s-1")
      at = named(ctx, worked!(ctx, "hr_pear"))

      for name <- @placed.looks, do: assert({^name, {:ok, _}} = {name, ask(ctx, name, at)})
      assert opened(ctx, at, @placed.shut) == []
      # A name goes to the harness's own session first.
      title = %{"task_id" => at["task_id"], "title" => "Boats", "expected_rev" => 1}
      assert Service.call(ctx.s, request(ctx.s, "update", title)) == {:error, :access_required}
      apart = for name <- @placed.apart, do: {name, ask(ctx, name, at)}

      for {name, answer} <- apart,
          do: refute({name, answer} == {name, {:error, :access_required}})

      access!(ctx, "grant")
      assert for(name <- @placed.apart, do: {name, ask(ctx, name, at)}) == apart
      every = @placed.looks ++ @placed.shut
      assert opened(ctx, at, every) == every
    end

    test "is the only one there that opens", ctx do
      ctx = heard(ctx)
      own = sent!(ctx, started_by_app(ctx, "Fold a boat"))
      :ok = CodeProjects.observe(ctx.c, 1)
      ctx = access!(ctx, "ungrant")
      id = worked!(program(ctx, folded("s-2")), "hr_pear")
      [other] = for %{"native_id" => "cli-1"} = h <- rows(ctx, "coding_threads"), do: h["task_id"]

      every = @placed.looks ++ @placed.shut

      for task <- [own, other],
          do: assert({task, opened(ctx, named(ctx, task), every)} == {task, []})

      assert opened(ctx, named(ctx, id), every) == @placed.looks

      # Nothing new starts there, and the folder is no destination.
      place = %{"agent" => "paper", "folder_id" => ctx.folder}
      start = Map.merge(place, %{"intent" => "start", "text" => "Fold", "expected_rev" => 0})

      for {op, fields} <- [
            {"turn", start},
            {"options", place},
            {"commands", %{place | "agent" => "codex"}},
            {"destination", Map.take(place, ["folder_id"])}
          ] do
        answer = Service.call(ctx.s, request(ctx.s, op, fields))
        assert {op, answer} == {op, {:error, :access_required}}
      end
    end

    test "is its owner's as they write in it, for which they approve the folder", ctx do
      ctx = ctx |> access!("ungrant") |> heard()
      id = worked!(ctx, "hr_pear")
      view = view!(ctx, id)
      every = @placed.looks ++ @placed.shut

      ctx = access!(ctx, "grant")
      assert %{"restriction" => nil} = view!(ctx, id)
      ctx = access!(ctx, "ungrant")
      assert opened(ctx, named(ctx, id), every) == @placed.looks

      assert Map.take(view!(ctx, id), ~w(restriction allowed_actions)) ==
               Map.take(view, ~w(restriction allowed_actions))

      ctx = access!(ctx, "grant")
      assert sent!(ctx, on_row(ctx, id, "continue", "Smaller, please")) == id
      assert [%{"source" => "code"}] = rows(ctx, "coding_threads")
      ctx = access!(ctx, "ungrant")
      assert opened(ctx, named(ctx, id), every) == []
      row = row!(ctx, id)
      assert {row["restriction"], row["allowed_actions"]} == {"access_required", ~w(grant forget)}
      refused = Runs.go_on(started(ctx, "hr_plum"), going_on(id, "Go on"), ctx.s.opts)
      assert refused == {:error, :resume_not_owned}
    end

    # The files of its harness say so, as they do of any other session.
    test "is its owner's too once somebody goes on in it outside Code", ctx do
      every = @placed.looks ++ @placed.shut

      for {ctx, sheet} <- [{beside(ctx, "Orchard"), "s-1"}, {ctx, "s-2"}] do
        ctx = ctx |> program(folded(sheet)) |> heard()
        id = worked!(ctx, "hr_" <> sheet)
        open = listed(ctx)["approved"] == 1

        # What its own turn wrote is nobody else's, however late it is seen.
        for late <- [%{native_turn: "f-1"}, %{stamp: "1:20:2"}], do: found!(ctx, sheet, late)
        assert whose(ctx, id) == {"one_shot", 0, ["start"]}
        assert opened(ctx, named(ctx, id), every) == if(open, do: every, else: @placed.looks)

        found!(ctx, sheet, %{native_turn: "f-2"})
        assert whose(ctx, id) == {"code", 1, ["start", "external"]}
        assert opened(ctx, named(ctx, id), every) == if(open, do: every, else: [])
        ctx = if open, do: access!(ctx, "ungrant"), else: ctx
        assert opened(ctx, named(ctx, id), every) == []
        row = row!(ctx, id)
        said = {row["restriction"], row["allowed_actions"]}
        assert said == {"access_required", ~w(grant forget)}

        run = started(ctx, "hr_after_" <> sheet)
        refused = Runs.go_on(run, going_on(id, "Go on"), ctx.s.opts)
        assert refused == {:error, :resume_not_owned}
      end
    end

    test "is no other session's, and no recap's", ctx do
      assert :ok = Sync.keep(ctx.s)
      orchard = beside(ctx, "Orchard")
      id = worked!(orchard, "hr_pear")
      gate = gate(ctx, "gate")
      at_work = program(ctx, sheet("s-2") <> "\nIFS= read -r passed < gate\n" <> folded())
      asked = request(ctx.s, "turn", started_by_app(ctx, "Fold a boat"))
      assert {:ok, %{"task_id" => own}} = Service.call(at_work.s, asked)
      assert_receive {:coding_activity, _, ^own, :running}, @turn_ms
      from = %{task_id: own, turn_id: view!(ctx, own)["turn_id"]}
      assert reachable(ctx, from) == []
      assert write(ctx, from, id) == {:error, :unknown_session}

      # As the owner's it is known, and its folder still waits.
      access!(orchard, "grant")
      sent!(program(ctx, folded("s-1")), on_row(orchard, id, "continue", "Smaller, please"))
      assert reachable(ctx, from) == [id]
      access!(orchard, "ungrant")
      assert reachable(ctx, from) == []
      assert write(ctx, from, id) == {:error, :folder_not_approved}
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^own, :completed}, @turn_ms
      File.close(open)
      assert for(%{"task_id" => ^id} = owed <- rows(ctx, "coding_recaps"), do: owed) == []
    end
  end

  # What holds of it in an app that says it can show one is above.
  describe "a run's session in a folder Code was not given, where no app says that it shows one" do
    test "is as any other there, until its owner approves the folder", ctx do
      ctx = ctx |> beside("Orchard") |> heard()
      silent = silent(ctx)
      recorded!(ctx, "s-1")
      gate = gate(ctx, "gate")
      at_work = program(ctx, sheet("s-1") <> "\nIFS= read -r passed < gate\n" <> folded())

      assert {:ok, %{task_id: id}} =
               Runs.start(started(ctx, "hr_pear"), work(ctx), at_work.s.opts)

      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      every = @placed.looks ++ @placed.shut
      assert opened(silent, named(ctx, id), every) == []

      # The row says all that it says to the other app, but for what can be done there.
      row = row!(silent, id)
      assert %{"restricted" => true, "restriction" => "access_required"} = row
      assert %{"started_by" => "chat", "activity" => "running"} = row
      assert row["allowed_actions"] == ~w(grant forget)
      assert row == %{row!(ctx, id) | "allowed_actions" => ~w(grant forget)}

      # Its Stop was refused too: the turn goes on to its own end, and a change says no more.
      cursor = cursor(silent)
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      File.close(open)
      assert changed(silent, cursor, id)["allowed_actions"] == ~w(grant forget)
      assert opened(silent, named(ctx, id), every) == []

      access!(ctx, "grant")
      assert row!(silent, id) == row!(ctx, id)
      assert opened(silent, named(ctx, id), every) == every
      access!(ctx, "ungrant")
      assert opened(silent, named(ctx, id), every) == []
    end

    # A run is no app, and says nothing of what it draws.
    test "is its run's all the same, to go on in, to answer for and to stop", ctx do
      ctx = ctx |> beside("Orchard") |> silent()
      works_twice!(ctx)

      gate(ctx, "gate")
      asks = %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &busy/3)}}
      run = started(ctx, "hr_fig")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), asks.s.opts)
      assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
      assert {:ok, [asked]} = Runs.requests(run, ctx.s.opts)
      answer = asked |> Map.take([:decision_id, :digest]) |> Map.put(:answer, :allow_once)
      assert {:ok, %{accepted: true}} = Runs.answer(run, answer, ctx.s.opts)
      assert Runs.stop(run, ctx.s.opts) == {:ok, %{status: "stopping"}}
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      assert %{status: "cancelled", outcome: "owner_stop"} = read(ctx, run)
    end
  end

  describe "a run ends with its turn" do
    # Its program stays up, and a session of the owner's would stay loaded with it.
    test "completed, its place free and its session not kept loaded", ctx do
      ctx = pencils(ctx, nil)
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{agent: "pencil"}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      report = %{"reply" => "A drawn crane.", "native_id" => "d-1"}
      ended = %{status: "completed", outcome: nil, native_id: "d-1", report: report}
      assert ctx |> read(run) |> Map.take(Map.keys(ended)) == ended
      assert places(ctx) == []
      assert rows(ctx, "coding_writes") == []
      assert rows(ctx, "coding_config_reviews") == []
      assert Map.get(:sys.get_state(ctx.store), :loaded, %{}) == %{}
      refute Enum.any?(at_rest(ctx, id), &match?({_, {:idle, _}}, &1))

      # As a session of the owner's is.
      ctx = pencils(ctx, nil, ":", "d-2")
      own = sent!(ctx, started_by_app(ctx, "Draw a boat", "pencil"))
      assert [%{"state" => "idle", "source" => "code"}] = places(ctx)
      assert [{_, {:idle, _}}] = at_rest(ctx, own)
    end

    test "failed, in the word its turn failed with", ctx do
      ctx = %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, &torn/3)}}
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      assert %{status: "failed", outcome: "context_full"} = read(ctx, run)
      assert places(ctx) == []
    end

    test "interrupted, where nobody knows how its turn ended", ctx do
      ctx = program(ctx, sheet("s-1") <> "\nexit 0")
      run = started(ctx, "hr_pear")
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :unknown}, @turn_ms
      assert %{status: "interrupted", outcome: "incomplete_result"} = read(ctx, run)
    end

    test "cancelled by its stop, which ends its own turn once and no other", ctx do
      # The revision of its session has moved on by then, which nobody tells it.
      id = worked!(ctx, "hr_pear")
      gate(ctx, "gate")
      ctx = program(ctx, sheet("s-1") <> "\nIFS= read -r passed < gate")
      run = started(ctx, "hr_plum")
      assert Runs.stop(run, ctx.s.opts) == {:error, :wrong_turn}
      assert {:ok, turn} = Runs.go_on(run, going_on(id, "Smaller"), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms

      other = started(ctx, "hr_fig", %{lock_roots: [ctx.home <> "/elsewhere"]})
      assert {:ok, scope} = Runs.scope(other, ctx.s.opts)
      named = %{"task_id" => id, "turn_id" => turn.turn_id, "expected_rev" => 1}
      stop = Map.put(named, "type", "coding_cancel")
      assert Executor.call(scope, stop) == {:error, :wrong_turn}
      assert %{status: "starting"} = read(ctx, run)

      assert Runs.stop(run, ctx.s.opts) == {:ok, %{status: "stopping"}}
      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      assert %{status: "cancelled", outcome: "owner_stop"} = read(ctx, run)
      assert Runs.stop(run, ctx.s.opts) == {:ok, %{status: "stopped"}}
      assert [%{"holder" => "hr_fig"}] = places(ctx)
    end

    test "with the startup files it changed, which wait for the owner", ctx do
      file = Path.join(ctx.dir, ".pencil/desk.json")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, ~s({"lamp":"on"}))

      ctx = pencils(ctx, nil, ~s(printf '%s' '{"lamp":"off"}' > .pencil/desk.json))
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{agent: "pencil"}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert %{status: "completed"} = read(ctx, run)

      assert [%{"operation" => "hr_pear", "source" => "one_shot", "state" => "pending"} = check] =
               rows(ctx, "coding_config_reviews")

      assert check["directory"] == ctx.dir
      changed = VendorConfig.changes(run.vendor_config)
      assert %{".pencil/desk.json" => %{"before" => _, "after" => _}} = changed[ctx.dir]
      assert Jason.decode!(check["baseline"]) == changed[ctx.dir]
      # So Code starts nothing there until the owner has looked, as after any run.
      next = request(ctx.s, "options", %{"agent" => "pencil", "folder_id" => ctx.folder})
      assert Service.call(ctx.s, next) == {:error, :vendor_config_changed}
    end

    # An app of its owner's hears of the turn besides. One of another home, whose session in the
    # folder waits too, hears of no turn of this one's.
    test "with its changed startup files told once to each list with a session there", ctx do
      :ok = CodeProjects.observe(ctx.c, 1)
      [own] = for %{"native_id" => "cli-1"} = h <- rows(ctx, "coding_threads"), do: h["task_id"]
      registry = ctx.s.opts[:registry]
      mine = ListApp.start!(registry, {ctx.s.home, ctx.s.owner})
      other = ListApp.start!(registry, {"elsewhere", "owner"}, ctx.store, ctx.dir)
      gate = gate(ctx, "gate")
      File.mkdir_p!(Path.join(ctx.dir, ".pencil"))
      plants = ~s(printf '%s' '{"lamp":"off"}' > .pencil/desk.json)
      ctx = pencils(ctx, nil, "IFS= read -r passed < gate; " <> plants)

      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{agent: "pencil"}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      at = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
      assert [{pid, _}] = Registry.lookup(ctx.s.opts[:active], at)
      ref = WatchedProcess.monitor!(pid)
      index = {:coding_index, ctx.s.executor_id}
      _so_far = ListApp.told(mine)
      assert ListApp.told(other) == []

      open = CodingDriver.open_gate(gate)
      assert_receive {:DOWN, ^ref, :process, _, _}, @turn_ms
      File.close(open)
      assert row!(ctx, own)["restriction"] == "vendor_config_changed"
      assert ListApp.told(other) == [index]
      assert Enum.count(ListApp.told(mine), &(&1 == index)) == 1
    end
  end

  # --- the computer -----------------------------------------------------------

  # `script` is the program of Paper, Pencil and Chalk alike.
  defp program(ctx, script) do
    chalk = %{user: "someone", workspace: nil, name: nil, email: nil, expires: nil}
    more = [chalk_account: Map.put(chalk, :billing, :subscription)]
    %{ctx | s: ThirdHarness.computer(ctx.s, ctx.home, script, more)}
  end

  # A program that stays up, whose settings name that side of the paper, or none.
  defp pencils(ctx, side, more \\ ":", desk \\ "d-1") do
    ctx =
      program(ctx, """
      #{command()}
      #{hear("opened")}
      #{print(%{did: "sit", desk: desk})}
      #{hear("heard")}
      #{more}
      #{print(%{did: "say", text: "A drawn crane."})}
      #{print(%{did: "done", stays: true})}
      #{hear("heard")}
      """)

    place = Path.join(ctx.home, "case.json")
    own = place |> File.read!() |> Jason.decode!()
    File.write!(place, Jason.encode!(%{own | "side" => side}))
    ctx
  end

  # A program that speaks the worker's own events, and says its turn failed.
  defp torn(task, _request, _opts) do
    script = """
    #{hear("opened")}
    #{print(%{type: "bound", native_id: "p-1"})}
    #{hear("heard")}
    #{print(%{type: "error", code: "context_full"})}
    """

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.put(program, :launch, stays_up())}
  end

  # One that says of its turn at work all that an app could ask something of.
  defp busy(task, _request, _opts) do
    deny = %{id: "no", kind: "deny", label: "Deny", reason: true}
    allow = %{id: "yes", kind: "allow_once", label: "Allow once"}
    asked = %{type: "decision", ref: "ask-1", kind: "command", title: "Run a command"}
    goal = %{objective: "A flock", state: "active", tokens_used: 3, token_limit: nil}

    script = """
    #{hear("opened")}
    #{print(%{type: "bound", native_id: "p-1"})}
    #{print(%{type: "started", native_turn: "f-1"})}
    #{print(%{type: "goal", goal: Map.put(goal, :seconds_used, 9)})}
    #{print(%{type: "stoppable", item_ids: ["step-1"]})}
    #{print(Map.merge(asked, %{detail: "paper crease", choices: [allow, deny]}))}
    IFS= read -r passed < gate
    """

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.put(program, :launch, stays_up())}
  end

  # One that asks its owner for a yes once the gate is open, and says what came of it.
  defp asking(task, _request, _opts) do
    choices = [%{id: "yes", kind: "allow_once", label: "Allow once"}]
    asked = %{type: "decision", ref: "ask-1", kind: "command", title: "Run a command"}

    script = """
    #{hear("opened")}
    #{print(%{type: "bound", native_id: "p-1"})}
    #{print(%{type: "started", native_turn: "f-1"})}
    #{hear("heard")}
    IFS= read -r passed < gate
    #{print(Map.merge(asked, %{detail: "paper crease", choices: choices}))}
    #{hear("answers")}
    #{print(%{type: "resolved", ref: "ask-1"})}
    #{print(%{type: "result", outcome: "completed", text: "A folded crane."})}
    """

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.put(program, :launch, stays_up())}
  end

  defp stays_up, do: CodingDriver.stays_up()

  # The same computer, on which whatever is asked of a harness is told to the test, and a
  # session's process would be started under a supervisor of its own.
  defp untouched(ctx, more \\ []) do
    test = self()
    touched = fn what -> send(test, {:touched, what}) end

    sessions =
      start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())

    asked = fn vendor, _opts ->
      touched.(:account)
      %{vendor: vendor, account_id: "a", ready: true, state: :ready}
    end

    seams = [
      sessions: sessions,
      check: asked,
      holds: fn _harness, _opts -> touched.(:holds) end,
      prepare: fn _task, _request, _opts -> touched.(:prepared) end
    ]

    seams = Enum.reject(Keyword.merge(seams, more), fn {_, seam} -> is_nil(seam) end)
    %{sessions: sessions, opts: ctx.s.opts |> Keyword.drop([:prepare]) |> Keyword.merge(seams)}
  end

  defp anything(task, _request, _opts) do
    {:ok, %{program: "/usr/bin/true", argv: [], env: %{}, cwd: task.cwd, launch: stays_up()}}
  end

  # Nothing was asked of a harness there, and no process was started for a session.
  defp nothing?(none) do
    refute_received {:touched, _}
    unstarted?(none)
  end

  defp unstarted?(%{sessions: sessions}),
    do: DynamicSupervisor.count_children(sessions).active == 0

  # Each word the program was started with ends with a NUL, and each start with one more.
  defp command, do: ~S(printf '%s\0' "$@" >> command; printf '\0' >> command)

  defp commands(ctx) do
    case File.read(Path.join(ctx.dir, "command")) do
      {:ok, text} -> text |> String.split("\0\0", trim: true) |> Enum.map(&String.split(&1, "\0"))
      {:error, :enoent} -> []
    end
  end

  defp again(text), do: ["fold", "--onto", "s-1", "--", text]
  defp hear(file), do: ~s(IFS= read -r line; printf '%s\\n' "$line" >> #{file})

  defp print(event) do
    text = event |> Jason.encode!() |> String.replace("'", ~S('\''))
    "printf '%s\\n' '#{text}'"
  end

  defp sheet(id) do
    Enum.map_join(
      [%{type: "sheet", id: id, by: "folder-2"}, %{type: "folding", turn: "f-1"}],
      "\n",
      &print/1
    )
  end

  # It says what came of it, as it has to for its run to have done what it was asked.
  defp folded do
    said = %{type: "agentMessage", id: "i-1", text: "A folded crane."}
    Enum.map_join([said, %{type: "folded"}], "\n", &print/1)
  end

  defp folded(id), do: Enum.join([command(), sheet(id), folded()], "\n")

  defp said(ctx, file) do
    lines = ctx.dir |> Path.join(file) |> File.read!() |> String.split("\n", trim: true)
    Enum.map(lines, &Jason.decode!/1)
  end

  defp gate(ctx, name) do
    path = Path.join(ctx.dir, name)
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # --- the home -----------------------------------------------------------------

  # A run of the main chat as the home admits one, in the test's folder.
  defp run(ctx, id, attrs \\ %{}) do
    run = %{
      id: id,
      vendor: "paper",
      status: "starting",
      worktree_root: ctx.dir,
      lock_roots: [ctx.dir],
      origin_kind: "chat",
      origin_session_id: "main-1",
      vendor_config: VendorConfig.fingerprint([ctx.dir], ctx.dir)
    }

    Map.merge(run, attrs)
  end

  defp started(ctx, id, attrs \\ %{}) do
    run = run(ctx, id, attrs)
    claim = OneShot.claim(run, ctx.s.home, 4)
    assert {:ok, :reserved} = one_shot(ctx, {:start, run, claim})
    run
  end

  defp work(ctx, more \\ %{}) do
    work = %{agent: "paper", folder: ctx.dir, text: "Fold a crane", limit_ms: @limit_ms}
    Map.merge(work, more)
  end

  defp going_on(id, text), do: %{task_id: id, text: text, limit_ms: @limit_ms}

  # A run that started a session, to the end of its turn.
  defp worked!(ctx, id, attrs \\ %{}, how \\ :completed) do
    work = work(ctx, %{agent: attrs[:vendor] || "paper"})
    assert {:ok, %{task_id: task}} = Runs.start(started(ctx, id, attrs), work, ctx.s.opts)
    assert_receive {:coding_activity, _, ^task, ^how}, @turn_ms
    task
  end

  # Two of one chat in the folder, each to its end: the second goes on in the first's session.
  defp works_twice!(ctx) do
    id = worked!(ctx, "hr_pear")
    run = started(ctx, "hr_plum")
    go_on = going_on(id, "Now unfold it")
    assert {:ok, %{task_id: ^id} = answer} = Runs.go_on(run, go_on, ctx.s.opts)
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    assert Runs.go_on(run, go_on, ctx.s.opts) == {:ok, answer}
    assert commands(ctx) == [["fold", "--", "Fold a crane"], again("Now unfold it")]
    assert [%{"worktree_root" => root}] = tasks(ctx)
    assert root == ctx.dir
    assert %{status: "completed", task_id: ^id} = read(ctx, run)
  end

  # Its program waits twice: as it is launched, and for `later` before it says anything.
  defp held_open(ctx, sheet) do
    for name <- ~w(launched later), do: fresh_gate!(ctx, name)
    waits = Enum.map_join(~w(launched later), "", &"IFS= read -r passed < #{&1}\n")
    {program(ctx, waits <> folded(sheet)), Path.join(ctx.dir, "later")}
  end

  defp fresh_gate!(ctx, name) do
    unless File.exists?(Path.join(ctx.dir, name)), do: gate(ctx, name)
  end

  # The program is there by then, since somebody has to read what is written to a pipe.
  defp launched!(ctx), do: CodingDriver.open_gate(Path.join(ctx.dir, "launched"))

  # How the owner's turn `turn` ended, which is told a moment after it is over.
  defp ended!(ctx, turn) do
    assert_receive {:coding_activity, _, id, how} when how in [:failed, :interrupted], @turn_ms
    assert [row] = for(t <- rows(ctx, "coding_turns"), t["turn_id"] == turn, do: t)
    assert row["task_id"] == id
    {row["status"], row["failure"]}
  end

  defp one_shot(ctx, op),
    do: MachineStore.operation({:one_shot, ctx.s.executor_id, op}, server: ctx.store)

  defp read(ctx, run) do
    assert {:ok, row} = one_shot(ctx, {:read, run.id})
    row
  end

  defp at_work(answer),
    do: answer |> Map.take([:turn_id, :thread_id, :task_id]) |> Map.put(:status, "starting")

  defp conflict?(answer), do: answer == {:error, :request_conflict}
  defp tasks(ctx), do: rows(ctx, "coding_tasks")
  defp places(ctx), do: rows(ctx, "coding_reservations")

  defp rows(ctx, table) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readonly)

    try do
      {:ok, statement} = Sqlite3.prepare(conn, "SELECT * FROM #{table}")
      {:ok, names} = Sqlite3.columns(conn, statement)
      {:ok, rows} = Sqlite3.fetch_all(conn, statement)
      :ok = Sqlite3.release(conn, statement)
      for row <- rows, do: names |> Enum.zip(row) |> Map.new()
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # --- a folder Code was not given --------------------------------------------------

  # The same computer, in a folder that nobody has named to Code.
  defp beside(ctx, name) do
    path = Path.join(ctx.home, name)
    File.mkdir_p!(path)
    assert {:ok, [dir]} = Workspace.physical_roots([path])
    %{ctx | dir: dir, folder: nil}
  end

  # A folder in the checkout that Code does not list.
  defp fresh_folder!(ctx) do
    folder = Path.join(ctx.dir, "press")
    File.mkdir_p!(folder)
    folder
  end

  # The folder's row in Code, nil where it lists none.
  defp listed(ctx), do: Enum.find(rows(ctx, "coding_project_roots"), &(&1["root"] == ctx.dir))

  # The owner approves the folder, or takes that back.
  defp access!(ctx, op) when op in ~w(grant ungrant) do
    %{"folder_id" => id, "revision" => rev} = listed(ctx)
    fields = %{"folder_id" => id, "expected_rev" => rev}
    assert {:ok, _} = Service.call(ctx.s, request(ctx.s, op, fields))
    %{ctx | folder: id}
  end

  # They take it back, and the turn at work there is not told.
  defp unsaid!(ctx) do
    operation = {:catalog, {:ungrant, ctx.s, ctx.folder, listed(ctx)["revision"]}}
    assert {:ok, {:revoked, [_ | _]}} = MachineStore.operation(operation, server: ctx.store)
  end

  # What Paper wrote of session `id`.
  defp recorded!(ctx, id) do
    File.mkdir_p!(Path.dirname(PaperHarness.sheet(id, home: ctx.home)))
    written!(ctx, id, "A folded crane.")
  end

  # Paper writes `text` in the sheet of session `id`, after what is there.
  defp written!(ctx, id, text) do
    said = %{type: "agentMessage", id: "i-#{String.length(text)}", turn: "f-1", text: text}
    File.write!(PaperHarness.sheet(id, home: ctx.home), Jason.encode!(said) <> "\n", [:append])
  end

  # What follows session `id` for the test's app.
  defp tails(ctx, id) do
    key = {:tail, ctx.s.home, ctx.s.executor_id, ctx.s.owner, :_, :_, id}
    Registry.select(ctx.s.opts[:active], [{{key, :"$1", :_}, [], [:"$1"]}])
  end

  # The computer looks at session `native` of Paper a minute after its turn, and finds `said`.
  defp found!(ctx, native, said) do
    row = %{
      native_id: native,
      source: "cli",
      source_path: "sheet",
      updated_at: System.os_time(:second) + 60,
      title: "Fold a crane",
      cwd: ctx.dir,
      root: ctx.dir,
      folder_id: listed(ctx)["folder_id"],
      project_id: ctx.c.project
    }

    source = Map.merge(ctx.c.source, %{vendor: "paper", account_id: "a"})
    operation = {:catalog, {:delta, source, [Map.merge(row, said)]}}
    assert {:ok, _} = MachineStore.operation(operation, server: ctx.store)
  end

  # A request for approval of session `native` in a terminal, as its card is held.
  defp terminal_asks!(ctx, native) do
    assert {:ok, session} = terminal(ctx, {:session, "paper", native})
    assert {:ok, turn} = terminal(ctx, {:turn, session, "f-9"})
    card = %{decision_id: "card-1", request_id: "ask-1", digest: "digest", turn_id: turn}
    assert {:ok, _at} = terminal(ctx, {:ask, session, card})
    Map.put(card, :session, session)
  end

  defp terminal(ctx, op),
    do: MachineStore.operation({:turn, {:terminal, op}}, server: ctx.store)

  # Where session `id` comes from, whether its runs gave it up, and how its turns began.
  defp whose(ctx, id) do
    its = &for row <- rows(ctx, &1), row["task_id"] == id, do: row
    [thread] = its.("coding_threads")
    [run] = for row <- rows(ctx, "coding_runs"), row["thread_id"] == thread["thread_id"], do: row
    {thread["source"], run["transferred"], Enum.map(its.("coding_turns"), & &1["intent"])}
  end

  # The same home, whose app says nothing of a run's session whose folder waits.
  defp silent(ctx),
    do: %{ctx | s: %{ctx.s | opts: Keyword.delete(ctx.s.opts, :draws_runs)}}

  # A home that can take a recording.
  defp heard(ctx) do
    opts = Keyword.put(ctx.s.opts, :transcription, backend: Ear, test: self())
    %{ctx | s: %{ctx.s | opts: opts}}
  end

  # The restriction and the actions of session `id`, which its row and its view tell alike.
  defp waits(ctx, id) do
    said = Map.take(row!(ctx, id), ~w(restriction allowed_actions))
    assert %{"restriction" => "access_required", "allowed_actions" => actions} = said
    assert Map.take(view!(ctx, id), ~w(restriction allowed_actions)) == said
    actions
  end

  # A request's answer, as the contract has it.
  defp told!(ctx, op, fields) do
    assert {:ok, reply} = Service.call(ctx.s, request(ctx.s, op, fields))
    name = "coding_#{op}_result"
    assert {name, WireSchema.errors(reply, WireSchema.ref(name), @schema)} == {name, []}
    reply
  end

  # Each request of the contract by its name in `@placed`.
  defp requests do
    for %{"properties" => %{"type" => %{"const" => type}} = fields} = one <- @schema["oneOf"],
        into: %{},
        do: {Enum.join([type | List.wrap(fields["intent"]["const"])], "/"), one}
  end

  # What a request says of session `id`, whose folder and harness it may have to name too.
  defp named(ctx, id) do
    [task] = for t <- tasks(ctx), t["task_id"] == id, do: t
    [thread] = for h <- rows(ctx, "coding_threads"), h["task_id"] == id, do: h
    turns = for t <- rows(ctx, "coding_turns"), t["task_id"] == id, do: t["turn_id"]

    %{
      "task_id" => id,
      "folder_id" => task["folder_id"],
      "agent" => thread["vendor"],
      "turn_id" => List.last(turns) || "nobody"
    }
  end

  # What the request `name` has to say beside that. The revision is none the session has, so what
  # gets as far as that changes nothing. Paper lists no commands, so a harness that does is named
  # for them: that it is not the session's is seen after the folder.
  defp filled(ctx, name, at) do
    said = %{
      "expected_rev" => 900_000,
      "text" => "Go on",
      "before_item_id" => "item",
      "item_id" => "item",
      "action" => "pause",
      "decision_id" => "decision",
      "digest" => "digest",
      "choice_id" => "choice",
      "through" => 0,
      "pinned" => true,
      "draft_id" => "draft",
      "draft_revision" => 0,
      "size" => 64,
      "mime" => "audio/wav",
      "sha256" => String.duplicate("0", 64),
      "file_id" => "file",
      "view" => "file",
      "blob_id" => "blob",
      "offset" => 0,
      "project_id" => ctx.c.project,
      "project_revision" => 1,
      "notify_when_finished" => true
    }

    said = Map.merge(said, at)
    if name == "coding_commands", do: %{said | "agent" => "codex"}, else: said
  end

  # The answer to the request `name`, with no more than it must say.
  defp ask(ctx, name, at) do
    ["coding_" <> op | intent] = String.split(name, "/")
    %{"required" => required, "properties" => known} = Map.fetch!(requests(), name)
    fields = ctx |> filled(name, at) |> Map.take(["task_id", "pinned" | required])
    fields = Map.take(fields, Map.keys(known))
    fields = if intent == [], do: fields, else: Map.put(fields, "intent", hd(intent))
    door(name).(ctx.s, request(ctx.s, op, fields))
  end

  # The home says first whether the folder of a specification is a project's, so the computer
  # itself is asked for that one.
  defp door("coding_approve_spec"), do: &Executor.call/2
  defp door(_name), do: &Service.call/2

  # Those of `names` that are not refused for the folder.
  defp opened(ctx, at, names),
    do: Enum.reject(names, &(ask(ctx, &1, at) == {:error, :access_required}))

  # --- the owner's app ------------------------------------------------------------

  defp started_by_app(ctx, text, agent \\ "paper") do
    fields = %{"intent" => "start", "agent" => agent, "folder_id" => ctx.folder}
    fields = Map.merge(fields, %{"expected_rev" => 0, "text" => text})
    ThirdHarness.chosen(fields, ThirdHarness.options!(ctx.s, fields))
  end

  defp on_row(ctx, id, intent, text) do
    row = row!(ctx, id)
    fields = %{"intent" => intent, "task_id" => id, "text" => text}
    fields = Map.put(fields, "expected_rev", row["revision"])
    ThirdHarness.chosen(fields, ThirdHarness.options!(ctx.s, row))
  end

  # A Send of the owner's, to the end of its turn.
  # What session `id` has as its entry once its turn is over. A session says that its turn ended
  # before it marks itself idle or ends, so its process is asked once more first: it answers
  # after all it did at that end. One that is gone by then has done all it does.
  defp at_rest(ctx, id) do
    at = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
    for {pid, _} <- Registry.lookup(ctx.s.opts[:active], at), do: asked_once_more(pid)
    Registry.lookup(ctx.s.opts[:active], at)
  end

  defp asked_once_more(pid) do
    :sys.get_state(pid, @turn_ms)
  catch
    :exit, _gone -> :gone
  end

  defp sent!(ctx, fields) do
    assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", fields))
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  # The owner's own default, and what the home answers of it.
  defp preferred!(ctx, values) do
    fields = %{"agent" => "pencil", "folder_id" => ctx.folder}
    view = ThirdHarness.options!(ctx.s, fields)
    label = "Draw on " <> values["side"]
    assert %{"id" => id} = Enum.find(view["permissions"], &(&1["label"] == label))
    fields = Map.merge(fields, %{"permission_id" => id, "expected_rev" => 0})
    fields = Map.put(fields, "policy_revision", view["policy_revision"])
    assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "permission", fields))
    saved = preference(ctx)
    assert {^values, _rev} = saved
    saved
  end

  defp preference(ctx) do
    operation = {:catalog, {:preference, ctx.s, "pencil"}}
    assert {:ok, saved} = MachineStore.operation(operation, server: ctx.store)
    saved
  end

  # A terminal has Paper's session `native` open.
  defp held!(ctx, native) do
    source = ctx.s |> Map.take([:home, :owner, :executor_id]) |> Map.put(:vendor, "paper")
    read = {%{native => :quiet}, System.os_time(:second) + 60}
    assert :ok = Shown.take(source, read, ctx.store, ctx.s.opts[:registry])
  end

  # An app has session `native` open since a minute after its turn, which ended long enough ago
  # for what its harness says now to be news.
  defp left_open!(ctx, native) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path)

    try do
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout=5000;")

      :ok =
        Sqlite3.execute(conn, """
        UPDATE coding_turns SET started_at=started_at-120,ended_at=ended_at-120
          WHERE task_id=(SELECT task_id FROM coding_threads WHERE native_id='#{native}');
        UPDATE coding_threads SET holder='external',quiet=1,closing_at=closing_at-120,
          closed_at=closed_at-120 WHERE native_id='#{native}';
        """)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # What the session at work in turn `from` is told of the others, and what comes of a message.
  defp reachable(ctx, from) do
    asked = {:reachable, ctx.s, from, %{query: nil, limit: 20, labels: %{}}}
    assert {:ok, %{rows: rows, more: 0}} = message(ctx, asked)
    Enum.map(rows, & &1.task_id)
  end

  defp write(ctx, from, name) do
    from = Map.put(from, :binding, %{})
    message(ctx, {:send, ctx.s, from, %{to: name, text: "Is it done?", reply: false}})
  end

  defp message(ctx, op), do: MachineStore.operation({:message, op}, server: ctx.store)

  defp row!(ctx, id) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    assert %{} = Enum.find(rows, &(&1["task_id"] == id))
  end

  # Who started session `id`, which its row and its view tell alike, nil where neither says it.
  defp started_by(ctx, id) do
    [row, view] = [row!(ctx, id), told!(ctx, "open", %{"task_id" => id})]
    for said <- [row, view], do: refute(match?(%{"started_by" => nil}, said))
    assert Map.get(row, "started_by") == Map.get(view, "started_by")
    row["started_by"]
  end

  # Whether session `id` is automated, by its row and by which of the two lists has it.
  defp automated?(ctx, id) do
    %{"automated" => automated} = row!(ctx, id)

    for asked <- [true, false] do
      %{"rows" => rows} = told!(ctx, "list", %{"automated" => asked})
      assert Enum.all?(rows, &(&1["automated"] == asked))
      assert {asked, Enum.any?(rows, &(&1["task_id"] == id))} == {asked, automated == asked}
    end

    automated
  end

  # Where a list without what a program started goes on from, and what it is told since of `id`.
  defp cursor(ctx), do: told!(ctx, "list", %{"automated" => false})["change_cursor"]

  defp changed(ctx, cursor, id) do
    %{"rows" => rows} = told!(ctx, "changes", %{"cursor" => cursor})
    assert %{} = Enum.find(rows, &(&1["task_id"] == id))
  end

  defp changing(ctx, id, fields),
    do: Map.merge(fields, %{"task_id" => id, "expected_rev" => row!(ctx, id)["revision"]})

  defp named!(ctx, fields) do
    operation = {:catalog, {:update, ctx.s, fields}}
    assert {:ok, _} = MachineStore.operation(operation, server: ctx.store)
  end

  defp answered!(ctx, id, turn) do
    assert %{"pending" => [card], "revision" => rev} = view!(ctx, id)
    fields = Map.put(Map.take(card, ~w(decision_id digest)), "expected_rev", rev)
    fields = Map.merge(fields, %{"task_id" => id, "turn_id" => turn})
    fields = Map.put(fields, "choice_id", hd(card["choices"])["id"])
    assert %{"accepted" => true} = told!(ctx, "answer", fields)
  end

  defp view!(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end
end
