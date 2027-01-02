defmodule FermixCore.Coding.RunsTest do
  @moduledoc """
  The home's own run as a caller of Code (`FermixCore.Coding.Home.Runs`): through the real
  store, the real live owner and the real worker, with a script in the place of the program of
  a harness that nothing else in the tree names. The owner's app is beside it all along.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.ThirdHarness
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000

  # What a run may ask of Code.
  @asked ~w(coding_cancel coding_status coding_turn)

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    runtime = CodingDriver.options(worker: ctx.worker)
    known = [Harness.Codex, Harness.Claude, PaperHarness, PencilHarness, ChalkHarness]
    # Room for several sessions at once, whatever the computer has.
    more = [harnesses: known, total_memory_bytes: 64 * 1024 ** 3]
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
    test "is closed to a run but for its own three requests, with one reason", ctx do
      assert {:ok, scope} = Runs.scope(run(ctx, "hr_pear"), ctx.s.opts)
      nowhere = %{scope | store: :no_such_store, repo: :no_such_repo, opts: []}

      for type <- Protocol.types() -- @asked do
        asked = %{"type" => type, "task_id" => "t", "folder_id" => "f", "agent" => "paper"}
        assert {type, Executor.call(nowhere, asked)} == {type, {:error, :not_for_a_run}}
      end

      for {type, fields} <- [
            {"coding_turn", %{"intent" => "continue", "task_id" => "t", "text" => "Go on"}},
            {"coding_status", %{"original_request_id" => "turn.hr_pear"}},
            {"coding_cancel", %{"task_id" => "t", "turn_id" => "u"}}
          ] do
        asked = Map.put(fields, "type", type)
        taken = Executor.call(%{nowhere | opts: scope.opts}, asked)
        assert {^type, {:error, {:store_unavailable, _}}} = {type, taken}
      end

      assert Protocol.refusal(:not_for_a_run) =~ "chat or a job"
    end

    test "is this computer's, with nothing of an app's but the owner", ctx do
      run = run(ctx, "hr_pear", %{origin_kind: "scheduled", parent_job_id: "job-7"})
      assert {:ok, scope} = Runs.scope(run, ctx.s.opts)
      app = Map.take(ctx.s, [:home, :owner, :executor_id, :store, :repo, :binding_revision])
      assert Map.take(scope, Map.keys(app)) == app
      assert scope.actor == "job:job-7"
      assert scope.run == %{id: "hr_pear", lineage: "job:job-7"}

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
      asked = %{task_id: "t", text: "Go on"}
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

    test "needs a folder the owner approved in Code", ctx do
      run = started(ctx, "hr_pear")
      none = untouched(ctx)
      unknown = Path.join(ctx.home, "Orchard")
      File.mkdir_p!(unknown)
      asked = work(ctx, %{folder: unknown})
      assert Runs.start(run, asked, none.opts) == {:error, :unknown_folder}
      asked = work(ctx, %{folder: Path.join(ctx.home, "nowhere")})
      assert Runs.start(run, asked, none.opts) == {:error, :folder_unavailable}

      assert {:ok, %{"folders" => folders}} = Service.call(ctx.s, request(ctx.s, "folders"))
      assert %{"revision" => rev} = Enum.find(folders, &(&1["folder_id"] == ctx.folder))
      gone = %{"folder_id" => ctx.folder, "expected_rev" => rev}
      assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "ungrant", gone))
      assert Runs.start(run, work(ctx), none.opts) == {:error, :access_required}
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
        asked = %{task_id: id, text: "Go on"}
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

  describe "a run that goes on" do
    test "does so in the session its lineage left, which stays a run's", ctx do
      id = worked!(ctx, "hr_pear")
      run = started(ctx, "hr_plum")
      assert {:ok, answer} = Runs.go_on(run, %{task_id: id, text: "Now unfold it"}, ctx.s.opts)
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
      assert Runs.go_on(run, %{task_id: id, text: "Now unfold it"}, ctx.s.opts) == {:ok, answer}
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
        refused = Runs.go_on(run, %{task_id: id, text: "Go on"}, none.opts)
        assert {id, refused} == {id, {:error, :resume_not_owned}}
      end

      assert nothing?(none)
      assert %{status: "starting", turn_id: nil} = read(ctx, run)
    end

    test "waits for no app that has the session open", ctx do
      id = worked!(ctx, "hr_pear")
      held!(ctx, "s-1")
      run = started(ctx, "hr_plum")
      refused = Runs.go_on(run, %{task_id: id, text: "Go on"}, ctx.s.opts)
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
      soft = %{task_id: id, text: "Shade it", model: "8B"}
      assert {:ok, _} = Runs.go_on(run, soft, ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      # And not what the session last ran with.
      run = started(ctx, "hr_fig", %{vendor: "pencil"})
      assert {:ok, _} = Runs.go_on(run, %{task_id: id, text: "Ink it"}, ctx.s.opts)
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

      assert Protocol.refusal(:resume_not_owned) == Protocol.error(nil, :resume_not_owned).message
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

  describe "a run ends with its turn" do
    # Its program stays up, and a session of the owner's would stay loaded with it.
    test "completed, its place free and its session not kept loaded", ctx do
      ctx = pencils(ctx, nil)
      run = started(ctx, "hr_pear", %{vendor: "pencil"})
      assert {:ok, %{task_id: id}} = Runs.start(run, work(ctx, %{agent: "pencil"}), ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      ended = %{status: "completed", outcome: nil, native_id: "d-1", report: %{}}
      assert ctx |> read(run) |> Map.take(Map.keys(ended)) == ended
      assert places(ctx) == []
      assert rows(ctx, "coding_writes") == []
      assert rows(ctx, "coding_config_reviews") == []
      assert Map.get(:sys.get_state(ctx.store), :loaded, %{}) == %{}
      at = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
      refute Enum.any?(Registry.lookup(ctx.s.opts[:active], at), &match?({_, {:idle, _}}, &1))

      # As a session of the owner's is.
      ctx = pencils(ctx, nil, ":", "d-2")
      own = sent!(ctx, started_by_app(ctx, "Draw a boat", "pencil"))
      assert [%{"state" => "idle", "source" => "code"}] = places(ctx)
      assert [{_, {:idle, _}}] = Registry.lookup(ctx.s.opts[:active], put_elem(at, 3, own))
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
      assert {:ok, turn} = Runs.go_on(run, %{task_id: id, text: "Smaller"}, ctx.s.opts)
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

  defp folded, do: print(%{type: "folded"})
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

  defp work(ctx, more \\ %{}),
    do: Map.merge(%{agent: "paper", folder: ctx.dir, text: "Fold a crane"}, more)

  # A run that started a session, to the end of its turn.
  defp worked!(ctx, id, attrs \\ %{}, how \\ :completed) do
    assert {:ok, %{task_id: task}} = Runs.start(started(ctx, id, attrs), work(ctx), ctx.s.opts)
    assert_receive {:coding_activity, _, ^task, ^how}, @turn_ms
    task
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

  defp view!(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end
end
