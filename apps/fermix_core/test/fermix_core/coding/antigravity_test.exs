defmodule FermixCore.Coding.AntigravityTest do
  @moduledoc """
  What Antigravity answers for itself: where its things are, whose sign-in it has, and who
  has one of its sessions open. The sign-in is asked of the stand-in for its program, through
  the real worker, and a terminal here holds a real lock. Its turns are in
  `FermixCore.Coding.ProgramTurnTest`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import FermixTestSupport.ProgramTurns

  alias FermixCoding.Acp.Choices
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness.Antigravity
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Identity
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.SignIn
  alias FermixCore.Harness.Vendors
  alias FermixCore.Management.Computer
  alias FermixTestSupport.FakeAgy
  alias FermixTestSupport.ThirdHarness
  alias FermixTestSupport.WireSchema

  @turn_ms turn_ms()
  @session session()

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}
  setup ctx, do: computer!("antigravity", ctx.worker)

  describe "its folder" do
    test "is the one below the home, which no variable moves", ctx do
      assert Identity.profile_dir("antigravity", home: ctx.home) == Path.join(ctx.home, ".gemini")
      assert Identity.vendor_config_env("antigravity", home: ctx.home) == %{}
    end

    # Google's other programs have parts of the same folder, and no file of it says whose
    # sign-in there is.
    test "says that someone may be signed in only by its own part of it", ctx do
      state = fn -> Vendors.auth_state("antigravity", home: ctx.home) end
      assert state.() == :absent
      File.mkdir_p!(Path.join(ctx.home, ".gemini/tmp"))
      assert state.() == :absent
      File.mkdir_p!(Path.join(ctx.home, ".gemini/antigravity-cli"))
      assert state.() == :unverified
    end
  end

  describe "whose sign-in it has" do
    test "is what its program says, by an account that no app is shown whole", ctx do
      assert %{ready: true, state: :ready, billing: :subscription} = found = check(ctx)
      assert %{version: "9.9.9", account_label: label} = found
      refute inspect(found) =~ "gardener@example.test"
      assert label =~ "example.test"

      says!(ctx, "Signed in as beekeeper@example.test (Google OAuth).\n")
      assert %{ready: true, account_id: another} = check(ctx)
      assert another != found.account_id
    end

    test "is none where it says so", ctx do
      File.write!(Path.join(ctx.home, "signed-out"), "")
      assert %{ready: false, state: :signed_out, version: "9.9.9"} = check(ctx)
    end

    # What Fermix cannot read says nothing of a sign-in, and is no sign-out either.
    test "is not known from words that name no account, or a way in that nobody here knows",
         ctx do
      for said <- [
            "",
            "Signed in.\n",
            "Signed in as gardener@example.test\n",
            "Signed in as gardener@example.test (Google OAuth).\nAnd another line\n",
            "Signed in as gardener@example.test (a key).\n"
          ] do
        says!(ctx, said)
        assert %{ready: false, state: :unverified} = check(ctx), inspect(said)
      end
    end

    test "is not known where its program ends with no answer, and the log says at what step",
         ctx do
      File.write!(Path.join(ctx.home, "no-answer"), "")

      log =
        capture_log(fn ->
          assert %{ready: false, state: :unverified, version: "9.9.9"} = check(ctx)
        end)

      assert log =~ "for antigravity failed at login --status: :unreadable_answer"
    end

    # On a Mac it is in the Keychain, so no file shows that it is still the same one.
    test "is asked for each time, though its version is known", ctx do
      checks = start_supervised!({AccountCheck, name: nil}, id: :checks)
      key = {ctx.s.home, ctx.s.owner, "antigravity"}
      vendor = ctx.s.opts[:vendor_opts]
      asked = fn -> AccountCheck.current(key, vendor, account_check: checks) end
      assert {:asked, %{ready: true}} = asked.()
      File.write!(Path.join(ctx.home, "signed-out"), "")
      assert {:asked, %{state: :signed_out}} = asked.()
    end

    # As Claude Code's is on a Mac: no file of it changes as the owner signs in again.
    test "that a run found missing is marked until the owner asks again, or a turn works", ctx do
      path = MachineStore.path(ctx.home)
      store = start_supervised!({MachineStore, name: nil, path: path, open?: true}, id: :marks)
      opts = [store: store, path: path, vendor_opts: ctx.s.opts[:vendor_opts]]
      failed = %{vendor: "antigravity", id: "run-1", status: "failed", reason: "signed_out"}

      for cleared <- [
            fn -> SignIn.clear(["antigravity"], opts) end,
            fn -> SignIn.checked("antigravity", opts) end,
            fn -> SignIn.record_outcome(%{failed | status: "completed", reason: nil}, opts) end
          ] do
        assert :ok = SignIn.record_outcome(failed, opts)
        File.mkdir_p!(Path.join(ctx.home, ".gemini/antigravity-cli/another"))
        assert {:ok, %{"antigravity" => %{sign_in_file: nil}}} = SignIn.marks(opts)
        assert :ok = cleared.()
        assert SignIn.marks(opts) == {:ok, %{}}
      end
    end

    # It names no folder, as the program goes by the home alone.
    test "is given it by its own command in a terminal, which an app asks for by its name" do
      params = %{"vendor" => "antigravity"}
      found = [find_executable: fn "agy" -> "/opt/tools/agy" end]

      assert {:ok, %{"argv" => ["/usr/bin/env", "/opt/tools/agy", "login"]}} =
               Computer.sign_in_command(params, found)

      schema =
        :fermix_core
        |> Application.app_dir("priv/management/protocol.schema.json")
        |> File.read!()
        |> Jason.decode!()

      ask = WireSchema.ref("computer_sign_in_command_params")
      assert WireSchema.errors(params, ask, schema) == []
      refute WireSchema.errors(%{"vendor" => "Agy"}, ask, schema) == []
    end
  end

  describe "what can be chosen in a session of it" do
    # There is no program where this one is said to be, so none was started.
    test "is what its program offered as it last opened one", ctx do
      folder = %{cwd: ctx.dir, offered: Choices.offer(FakeAgy.options())}
      levels = ~w(low medium high xhigh)

      assert Antigravity.facts("/not/there/agy", folder, []) ==
               {:ok,
                %{
                  default_model: "marble-2",
                  config: %{},
                  models: [
                    row("marble-2", "Marble 2", levels, true),
                    row("slate-4", "Slate 4", levels, false)
                  ]
                }}

      # Its own settings moved, and another model of it takes no level.
      [models, _levels] = Choices.offer(FakeAgy.options(%{"model" => "slate-4"}))
      assert {:ok, facts} = Antigravity.facts("/not/there/agy", %{folder | offered: [models]}, [])
      assert facts.default_model == "slate-4"

      assert facts.models == [
               row("marble-2", "Marble 2", [], false),
               row("slate-4", "Slate 4", [], true)
             ]
    end

    test "is nothing where it offered none, and no permissions either way", ctx do
      none = {:ok, %{models: [], default_model: nil, config: %{}}}

      for folder <- [%{cwd: ctx.dir}, %{cwd: ctx.dir, offered: nil}, %{cwd: ctx.dir, offered: []}],
          do: assert(Antigravity.facts("/not/there/agy", folder, []) == none)

      assert Harnesses.can?("antigravity", :facts)
      refute Harnesses.can?("antigravity", :permission_fields)
    end

    test "is nothing to another account than it was offered to", ctx do
      folder = %{"agent" => "antigravity", "folder_id" => ctx.c.folder}
      ends = [FakeAgy.reply(@session, "step-1", "Wet."), FakeAgy.ends("end_turn")]
      plays(ctx, opens("session/new", @session) ++ ends)
      id = start!(ctx, "Water it")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert %{"models" => [_marble, _slate]} = ThirdHarness.options!(ctx.s, folder)

      says!(ctx, "Signed in as beekeeper@example.test (Google OAuth).\n")
      assert %{ready: true} = check(ctx)
      assert %{"models" => []} = ThirdHarness.options!(ctx.s, folder)
    end

    defp row(model, label, efforts, default),
      do: %{model: model, label: label, efforts: efforts, default: default, overflow: false}
  end

  describe "who has its sessions open" do
    test "is said by the locks that terminals hold, and by no file of one that ended", ctx do
      assert held(ctx) == %{}
      terminal = terminal!(ctx, @session)
      File.write!(lock(ctx, "ended"), "")
      assert held(ctx) == %{@session => :quiet}
      leaves!(terminal)
      assert held(ctx) == %{}
      assert File.regular?(lock(ctx, @session))
    end

    # A look that took the lock would send away whoever opens the session then.
    test "is found out without taking the lock", ctx do
      free = lock(ctx, @session)
      File.write!(free, "")
      # In this order: a change of the mode sets the time too.
      File.chmod!(free, 0o444)
      File.touch!(free, 1_700_000_000)
      before = File.stat!(free, time: :posix)
      assert held(ctx) == %{}
      assert File.stat!(free, time: :posix) == before
      leaves!(tap(terminal!(ctx, "other"), fn _ -> assert held(ctx) == %{"other" => :quiet} end))
    end

    test "is not to be had where the folder cannot be read", ctx do
      assert {:error, _why} = Antigravity.holds(home: unreadable!(ctx))
    end

    # Each look answers for one harness's sessions.
    test "moves no hold of another harness", ctx do
      now = System.os_time(:second)

      row = %{
        native_id: "slate",
        cwd: ctx.dir,
        root: ctx.dir,
        source: "cli",
        updated_at: now,
        folder_id: ctx.c.folder,
        title: "Slate"
      }

      assert {:ok, 1} = catalog(ctx, {:page, ctx.c.source, [row], nil, :complete})
      open = {%{"slate" => :quiet}, now + 60}
      assert :ok = Shown.take(ctx.c.source, open, ctx.store, ctx.s.opts[:registry])
      assert [%{"restriction" => "held_elsewhere", "task_id" => slate}] = rows(ctx)

      looked(ctx, 120)
      assert %{"restriction" => "held_elsewhere"} = row!(ctx, slate)
    end
  end

  # A turn may have begun before a terminal opened its session, so its program is asked for
  # the session first and is given the message only if nobody has it then.
  describe "a message on its way into a session" do
    test "goes in where no terminal has the session, whatever file one left", ctx do
      assert claim(ctx) == :ok
      File.write!(lock(ctx, @session), "")
      assert claim(ctx) == :ok
      terminal!(ctx, "another")
      assert claim(ctx) == :ok
    end

    test "does not where one has it, or where that cannot be found out", ctx do
      terminal = terminal!(ctx, @session)
      assert claim(ctx) == {:error, :held_elsewhere}
      leaves!(terminal)
      assert {:error, _why} = claim(ctx, unreadable!(ctx))
    end

    # A Mac opens a file to look at its lock. Linux lists every lock there is.
    test "does not where that one lock cannot be looked at", ctx do
      file = lock(ctx, @session)
      File.write!(file, "")
      File.chmod!(file, 0)

      {held, said} =
        if :os.type() == {:unix, :darwin},
          do: {%{@session => :unsaid}, {:error, :resume_unconfirmed}},
          else: {%{}, :ok}

      assert held(ctx) == held
      assert claim(ctx) == said
    end

    test "is never sent once a terminal opened the session since the last look", ctx do
      ends = [FakeAgy.reply(@session, "step-1", "Wet."), FakeAgy.ends("end_turn")]
      plays(ctx, opens("session/new", @session) ++ ends)
      id = start!(ctx, "Water it")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      row = row!(ctx, id)
      terminal!(ctx, @session)
      assert %{"restriction" => nil} = row
      turn = plays(ctx, opens("session/resume", @session) ++ ends)
      sent!(ctx, row, "continue", "Drain it")
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      assert %{"failure" => "held_elsewhere"} = view!(ctx, id)
      assert methods(turn) == ["initialize", "session/resume"]
    end
  end

  # --- the harness ----------------------------------------------------------------

  defp check(ctx), do: Host.check("antigravity", ctx.s.opts[:vendor_opts])

  # What its program says of its sign-in from now on.
  defp says!(ctx, said), do: File.write!(Path.join(ctx.home, "signed-in"), said)

  defp held(ctx) do
    assert {:ok, %{held: held, processes: []}} = Antigravity.holds(home: ctx.home)
    held
  end

  defp claim(ctx, home \\ nil),
    do: Antigravity.claim("agy", @session, self(), home: home || ctx.home)

  # A home in which the folder of the locks is no folder.
  defp unreadable!(ctx) do
    home = Path.join(ctx.home, "unreadable")
    File.mkdir_p!(Path.join(home, ".gemini/antigravity-cli"))
    File.write!(Path.join(home, ".gemini/antigravity-cli/presence"), "")
    home
  end
end
