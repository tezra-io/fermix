defmodule FermixCore.Coding.AntigravityTest do
  @moduledoc """
  What Antigravity answers for itself: where its things are, whose sign-in it has, and who
  has one of its sessions open. The sign-in is asked of the stand-in for its program, through
  the real worker, and a terminal here holds a real lock. Its turns are in
  `FermixCore.Coding.ProgramTurnTest`, all but what only it has to choose and to send.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import FermixTestSupport.CodingDriver, only: [request: 3]
  import FermixTestSupport.ProgramTurns

  alias FermixCoding.Acp.Choices
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness.Antigravity
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.Identity
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.SignIn
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Vendors
  alias FermixCore.Management.Computer
  alias FermixTestSupport.AttachmentFixtures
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
                  config: %{"mode" => "default"},
                  modes: ~w(default accept-edits auto plan),
                  commands: [],
                  models: [
                    row("marble-2", "Marble 2", levels, true),
                    row("slate-4", "Slate 4", levels, false)
                  ]
                }}

      # Its own settings moved, and another model of it takes no level.
      [models, _levels, _modes] = Choices.offer(FakeAgy.options(%{"model" => "slate-4"}))
      assert {:ok, facts} = Antigravity.facts("/not/there/agy", %{folder | offered: [models]}, [])
      assert facts.default_model == "slate-4"

      assert facts.models == [
               row("marble-2", "Marble 2", [], false),
               row("slate-4", "Slate 4", [], true)
             ]
    end

    test "is nothing where it offered none", ctx do
      none = {:ok, %{models: [], default_model: nil, config: %{}, modes: [], commands: []}}

      for folder <- [%{cwd: ctx.dir}, %{cwd: ctx.dir, offered: nil}, %{cwd: ctx.dir, offered: []}],
          do: assert(Antigravity.facts("/not/there/agy", folder, []) == none)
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

  describe "the mode of a session of it" do
    test "is one that its program offered, or the one it starts in by itself" do
      assert offered([]) == %{own: %{}, sets: [%{}]}

      assert offered(FakeAgy.options(%{"mode" => "plan"})) == %{
               own: %{"mode" => "plan"},
               sets: [
                 %{} | for(mode <- ~w(default accept-edits auto plan), do: %{"mode" => mode})
               ]
             }

      # In the order its program has them, and without one it does not have here.
      modes = [{"plan", "Plan"}, {"default", "Default"}]
      assert offered(moded(modes)).sets == [%{}, %{"mode" => "plan"}, %{"mode" => "default"}]
    end

    test "is called what its program calls it" do
      assert [%{id: "mode", label: "Mode", set_by: :choice}] = Antigravity.permission_fields()

      for %{"category" => "mode", "options" => modes} <- FakeAgy.options(),
          %{"value" => mode, "name" => name} <- modes,
          do: assert(Antigravity.permission_label(%{"mode" => mode}) == name)

      # What it ran with is shown by its own word where there is no name for it here.
      assert Antigravity.permission_label(%{"mode" => "dusk"}) == "dusk"

      assert %{fields: [%{value: "dusk"}]} =
               Permissions.observed("antigravity", %{"mode" => "dusk"})
    end

    # A menu could only show the program's own word for it, and a program newer than this may
    # have one that nobody here knows.
    test "is none that there is no word for here, and the menu is drawn without it", ctx do
      newer = moded([{"default", "Default"}, {"dusk", "Dusk"}], "dusk")
      assert offered(newer) == %{own: %{"mode" => "dusk"}, sets: [%{}, %{"mode" => "default"}]}

      opened = %{FakeAgy.opened(@session) | "configOptions" => newer}
      steps = FakeAgy.greets() ++ FakeAgy.answers("session/new", opened)
      plays(ctx, steps ++ [FakeAgy.hears("session/prompt") | ends("step-1")])
      id = start!(ctx, "Water it")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      assert %{"mode" => "dusk"} = view!(ctx, id)
      view = ThirdHarness.options!(ctx.s, row!(ctx, id))
      assert ["Use host settings", "Default"] == Enum.map(view["permissions"], & &1["label"])
      assert [%{"reported" => "dusk", "effective" => "dusk"}] = view["permission_fields"]
      assert view["selected_permission_id"] == nil
    end

    test "is the one that was chosen, set last before the message of that turn and of the next",
         ctx do
      id = watered(ctx)
      view = ThirdHarness.options!(ctx.s, row!(ctx, id))
      assert view["selected_permission_id"] == set(view, "Default")["id"]
      assert %{"mode" => "default"} = view!(ctx, id)

      stands = %{"model" => "slate-4", "thought_level" => "low"}

      all =
        FakeAgy.sets(@session, "model", "slate-4") ++
          FakeAgy.sets(@session, "thought_level", "low", %{"model" => "slate-4"}) ++
          FakeAgy.sets(@session, "mode", "accept-edits", stands)

      for {text, picks} <- [{"Again", [{"Slate 4", "Low"}, "Accept edits"]}, {"And again", []}] do
        turn = plays(ctx, opens("session/resume", @session, all) ++ ends("step-2"))
        sent!(ctx, row!(ctx, id), "continue", text, picks)
        assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
        set = List.duplicate("session/set_config_option", 3)
        assert methods(turn) == ["initialize", "session/resume"] ++ set ++ ["session/prompt"]

        assert %{"mode" => "accept-edits"} = view!(ctx, id)
        view = ThirdHarness.options!(ctx.s, row!(ctx, id))
        assert view["selected_permission_id"] == set(view, "Accept edits")["id"]

        assert [%{"effective" => "accept-edits", "reported" => "default"}] =
                 view["permission_fields"]
      end
    end

    # The sentence for a model that is gone would name the wrong thing.
    test "that the program refuses ends the turn in its words, and nothing is offered till the next",
         ctx do
      id = watered(ctx)

      no = [
        FakeAgy.hears_choice(@session, "mode", "auto"),
        FakeAgy.fails(-32_602, "No such mode.")
      ]

      turn = plays(ctx, opens("session/resume", @session, no))
      sent!(ctx, row!(ctx, id), "continue", "Again", "Auto")
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      assert %{"failure" => "incompatible", "vendor_message" => "No such mode."} = view!(ctx, id)
      assert List.last(methods(turn)) == "session/set_config_option"

      view = ThirdHarness.options!(ctx.s, row!(ctx, id))
      assert ["Use host settings"] == Enum.map(view["permissions"], & &1["label"])
      assert unpicked(ctx, row!(ctx, id), view) == {:error, :permission_required}

      next = plays(ctx, opens("session/resume", @session) ++ ends("step-3"))
      sent!(ctx, row!(ctx, id), "continue", "Go on", "Use host settings")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert methods(next) == ["initialize", "session/resume", "session/prompt"]
      view = ThirdHarness.options!(ctx.s, row!(ctx, id))
      assert view["selected_permission_id"] == set(view, "Default")["id"]
    end

    # Before there was a menu, no turn said which mode it ran in, and what was kept of an
    # opening had no modes.
    test "is its owner's to choose first in a session that ran before there was a choice", ctx do
      without = %{FakeAgy.opened(@session) | "configOptions" => Enum.take(FakeAgy.options(), 2)}

      opened =
        &(FakeAgy.greets() ++ FakeAgy.answers(&1, without) ++ [FakeAgy.hears("session/prompt")])

      plays(ctx, opened.("session/new") ++ ends("step-1"))
      id = start!(ctx, "Water it")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      view = ThirdHarness.options!(ctx.s, row!(ctx, id))
      assert ["Use host settings"] == Enum.map(view["permissions"], & &1["label"])
      assert %{"selected_permission_id" => nil, "effective" => nil} = view
      assert unpicked(ctx, row!(ctx, id), view) == {:error, :permission_required}

      next = plays(ctx, opens("session/resume", @session) ++ ends("step-2"))
      sent!(ctx, row!(ctx, id), "continue", "Again", "Use host settings")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert methods(next) == ["initialize", "session/resume", "session/prompt"]
      assert %{"mode" => "default"} = view!(ctx, id)
    end

    # As with every harness: there the program's own settings are what is selected.
    test "is its program's own where a first message names none", ctx do
      folder = %{"agent" => "antigravity", "folder_id" => ctx.c.folder}
      view = ThirdHarness.options!(ctx.s, folder)
      assert [%{"id" => id}] = view["permissions"]
      assert %{"selected_permission_id" => ^id, "source" => "host"} = view
      turn = plays(ctx, opens("session/new", @session) ++ ends("step-1"))

      fields =
        Map.merge(folder, %{"intent" => "start", "expected_rev" => 0, "text" => "Water it"})

      fields = Map.put(fields, "policy_revision", view["policy_revision"])
      assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", fields))
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert methods(turn) == ["initialize", "session/new", "session/prompt"]
    end

    # The mode its program reports is the one it opens a session in, and no setting of the
    # owner's. Before a first message nothing is kept of it at all.
    test "is Auto with nobody there, whatever its program said it starts in" do
      for options <- [[], FakeAgy.options(), FakeAgy.options(%{"mode" => "auto"})],
          model <- [nil, "marble-2"] do
        {:ok, facts} = Antigravity.facts("/not/there/agy", %{offered: Choices.offer(options)}, [])
        assert Permissions.unattended("antigravity", facts, model) == [%{"mode" => "auto"}]
      end

      {:ok, nothing} = Antigravity.facts("/not/there/agy", %{offered: nil}, [])
      assert Permissions.unattended("antigravity", nothing, nil) == [%{"mode" => "auto"}]
    end

    # What a program that says this of itself can be let do.
    defp offered(options) do
      {:ok, facts} = Antigravity.facts("/not/there/agy", %{offered: Choices.offer(options)}, [])
      %{own: own, choices: choices} = Antigravity.permission_choices(facts)
      for choice <- choices, do: assert(choice.brings == %{})
      for %{sets: set} <- choices, do: assert(Antigravity.permits?(facts, set, nil))
      %{own: own, sets: Enum.map(choices, & &1.sets)}
    end

    # Its options, with these modes and the one of them that stands.
    defp moded(modes, now \\ "default") do
      modes = for {mode, name} <- modes, do: %{"value" => mode, "name" => name}
      {others, [option]} = Enum.split_with(FakeAgy.options(), &(&1["category"] != "mode"))
      others ++ [%{option | "options" => modes, "currentValue" => now}]
    end

    defp set(view, label), do: Enum.find(view["permissions"], &(&1["label"] == label))

    # A session with one turn behind it, in which nothing was chosen. `says` is what its program
    # says as it opens it.
    defp watered(ctx, says \\ []) do
      plays(ctx, opens("session/new", @session, says) ++ ends("step-1"))
      id = start!(ctx, "Water it")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      id
    end

    # What a message of an app that has those menus, and chose no permissions, is answered.
    defp unpicked(ctx, row, view) do
      fields = %{
        "intent" => "continue",
        "task_id" => row["task_id"],
        "expected_rev" => row["revision"],
        "policy_revision" => view["policy_revision"],
        "text" => "Again"
      }

      Service.call(ctx.s, request(ctx.s, "turn", fields))
    end
  end

  describe "the commands and skills it lists" do
    @shelf [
      %{"name" => "prune", "description" => "Cut back what has flowered"},
      %{"name" => "beds:sow", "description" => "Sow what the bed is for"}
    ]

    setup ctx, do: put_in(ctx.s.opts[:draws_commands], true)

    # Its program is asked for none, so there are none before a session of it said them. An app
    # that has them on its screen is told of the first.
    test "are what its program says as it opens a session, and none before one did", ctx do
      assert listed(ctx) == []
      wrong = [%{"name" => "two words", "description" => "No message could start with it"}]
      id = watered(ctx, [FakeAgy.commands(@session, wrong ++ @shelf)])
      told!(ctx)

      assert [prune, sow] = entries = listed(ctx)
      keys = ~w(description id insert kind name)
      for entry <- entries, do: assert(Enum.sort(Map.keys(entry)) == keys)
      assert %{"name" => "prune", "insert" => "/prune ", "kind" => "command"} = prune
      assert %{"description" => "Cut back what has flowered"} = prune
      assert %{"name" => "beds:sow", "insert" => "/beds:sow "} = sow
      assert listed(ctx, row!(ctx, id)) == entries

      # The choices that its program offered are kept with the session. This list is in memory.
      assert Enum.any?(stored(ctx), &(&1 =~ "Marble 2"))
      refute Enum.any?(stored(ctx), &(&1 =~ "has flowered"))
    end

    test "are told of again where its program lists others, and only then", ctx do
      id = watered(ctx, [FakeAgy.commands(@session, @shelf)])
      told!(ctx)
      assert [_prune, _sow] = listed(ctx)

      again!(ctx, id, [FakeAgy.commands(@session, @shelf)])
      refute_received {:coding_commands, _, _, _}

      again!(ctx, id, [FakeAgy.commands(@session, tl(@shelf))])
      told!(ctx)
      assert [%{"name" => "beds:sow"}] = listed(ctx)
      refute_received {:coding_commands, _, _, _}
    end

    # It runs the command that a message starts with.
    test "are run by the words alone, and one that is gone starts nothing", ctx do
      id = watered(ctx, [FakeAgy.commands(@session, @shelf)])
      assert [%{"id" => prune}, _sow] = listed(ctx)
      turn = plays(ctx, opens("session/resume", @session) ++ ends("step-2"))
      assert {:ok, %{"task_id" => ^id}} = with_it(ctx, id, "/prune the roses", prune)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert %{"method" => "session/prompt", "params" => params} = List.last(FakeAgy.heard(turn))
      assert params["prompt"] == [%{"type" => "text", "text" => "/prune the roses"}]

      again!(ctx, id, [FakeAgy.commands(@session, tl(@shelf))])
      turn = plays(ctx, opens("session/resume", @session) ++ ends("step-4"))
      assert with_it(ctx, id, "/prune the roses", prune) == {:error, :command_unavailable}
      assert FakeAgy.heard(turn) == []
    end

    defp listed(ctx, place \\ nil) do
      fields = place || %{"agent" => "antigravity", "folder_id" => ctx.c.folder}
      ask = request(ctx.s, "commands", Map.take(fields, ~w(task_id agent folder_id)))
      assert {:ok, %{"commands" => entries}} = Service.call(ctx.s, ask)
      entries
    end

    # By the connection that has this folder's list on its screen.
    defp told!(ctx) do
      folder = ctx.c.folder
      assert_receive {:coding_commands, _, "antigravity", ^folder}, @turn_ms
    end

    # What was said of the folder in that turn is taken in once this is over.
    defp again!(ctx, id, says) do
      plays(ctx, opens("session/resume", @session, says) ++ ends("step-3"))
      sent!(ctx, row!(ctx, id), "continue", "Again")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      _done = :sys.get_state(ctx.s.opts[:agent_facts])
    end

    # A message written with the entry `command`.
    defp with_it(ctx, id, text, command) do
      %{"revision" => rev} = row = row!(ctx, id)
      fields = %{"intent" => "continue", "task_id" => id, "expected_rev" => rev, "text" => text}
      fields = Map.put(fields, "command_id", command)
      turn = ThirdHarness.chosen(fields, ThirdHarness.options!(ctx.s, row))
      Service.call(ctx.s, request(ctx.s, "turn", turn))
    end

    # All that the store has written, in its file and in the log beside it.
    defp stored(ctx) do
      path = :sys.get_state(ctx.store).path
      for file <- [path, path <> "-wal"], File.regular?(file), do: File.read!(file)
    end
  end

  describe "the folders a session of it works in beside its own" do
    # Its program takes none away again, and its list of sessions says of no session which it has.
    test "stay with the session, and nothing tells the ones a terminal gave it" do
      assert Antigravity.extra_folders() == %{remove: false}
      refute Harnesses.can?("antigravity", :kept_folders)
    end

    test "are in the launch of each turn, for its driver", ctx do
      host = %{binary: "/bin/sh", models: [], default_model: nil, config: %{}}

      for session <- [%{}, %{native_id: @session}, %{fork_of: @session}],
          folders <- [[], ["/shelves", "/labels"]] do
        task = Map.merge(%{agent: "antigravity", native_id: nil, cwd: ctx.dir}, session)
        chosen = %{model: nil, effort: nil, permissions: %{}, extra_folders: folders}
        assert {:ok, plan} = Provider.plan(task, host, chosen, ctx.s.opts[:vendor_opts])
        assert %{extra_folders: ^folders, driver: "antigravity"} = plan
      end
    end
  end

  describe "a message with files to a session of it" do
    @words "What grows here?"

    # Its program asks before it reads a file of no folder of the session's. The owner handed
    # this one over, so they are asked nothing.
    test "has its pictures beside the words, and a file it names is read with no card", ctx do
      png = picture(40, 30)
      gif = AttachmentFixtures.animated_gif()

      held = %{
        "bed" => {"bed.png", png},
        "plan" => {"plan.txt", "Sage."},
        "rows" => {"r.gif", gif}
      }

      ctx = holds!(ctx, held)
      pending = %{"status" => "pending"}
      read = &FakeAgy.reads("call-1", FakeAgy.attached(), &1)
      # It asks by the path the file has with every link followed, as its program did.
      asked = Map.put(pending, "locations", [%{"path" => FakeAgy.attached(:real)}])

      steps = [
        FakeAgy.update(@session, "tool_call", read.(%{})),
        FakeAgy.update(@session, "tool_call_update", read.(asked)),
        FakeAgy.asks(@session, "ask-1", read.(asked)),
        {:hear, ~s("optionId":"allow")},
        FakeAgy.update(@session, "tool_call_update", read.(%{"status" => "completed"}))
      ]

      turn = plays(ctx, opens("session/new", @session) ++ steps ++ ends("step-2"))
      id = start!(ctx, @words, ~w(bed plan rows))
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      refute_received {:coding_activity, _, ^id, :needs_input}

      assert %{"id" => "ask-1"} = List.last(FakeAgy.heard(turn))
      assert [_greeting, _new, %{"params" => %{"prompt" => prompt}}, _] = FakeAgy.heard(turn)
      assert [%{"type" => "text", "text" => text} | pictures] = prompt

      assert pictures == [
               %{"type" => "image", "mimeType" => "image/png", "data" => Base.encode64(png)},
               %{"type" => "image", "mimeType" => "image/gif", "data" => Base.encode64(gif)}
             ]

      assert @words <> "\n\nAttached files:\n- plan.txt: " <> path = text
      assert Path.basename(path) == "plan.txt"
      assert path |> Path.dirname() |> Path.dirname() == Attachments.copies_dir(ctx.s.opts)

      # The words come back as the owner wrote them and the file by its name. Its program says
      # the words of a message again and no picture of it, as it did when it was read back on
      # 1 January, so history has none to count.
      plays(
        ctx,
        says([
          FakeAgy.asked(@session, text),
          FakeAgy.update(@session, "tool_call", FakeAgy.reads("call-1", path, done())),
          FakeAgy.reply(@session, "step-2", "Sage.")
        ])
      )

      assert {:ok, %{"items" => [said, read, reply]}} = history(ctx, id)
      assert %{"kind" => "user", "text" => @words, "attachments" => attached} = said

      assert attached == [%{"kind" => "file", "name" => "plan.txt"}]

      assert %{"kind" => "tool", "category" => "read", "status" => "completed"} = read
      assert %{"kind" => "reply", "text" => "Sage."} = reply
    end

    test "asks its owner before it reads any other file", ctx do
      ctx = holds!(ctx, %{"plan" => {"plan.txt", "Sage."}})
      ask = FakeAgy.reads("call-1", Path.join(ctx.home, "secrets.txt"), %{"status" => "pending"})
      steps = [FakeAgy.asks(@session, "ask-1", ask), {:hear, ~s("optionId":"deny")}]
      plays(ctx, opens("session/new", @session) ++ steps ++ [FakeAgy.ends("end_turn")])
      id = start!(ctx, @words, ["plan"])
      assert_receive {:coding_activity, _, ^id, :needs_input}, @turn_ms
      assert %{"pending" => [card]} = view = view!(ctx, id)
      assert card["detail"] =~ "secrets.txt"
      answer!(ctx, view, card, "Deny and stop")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    end

    defp done, do: %{"status" => "completed"}

    defp picture(w, h),
      do:
        <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", w::32, h::32, 8, 6, 0, 0, 0, 0::32, 0::32,
          "IEND", 0::32>>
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

  # It ends such a turn as done, with a sentence of its own, which nothing here reads.
  describe "a turn that its plan stopped" do
    test "fails at the limit of each family, in a new session and again in the same", ctx do
      ctx = with_plan(ctx, %{"Marble Models" => 0, "Pebble Models" => 0})
      plays(ctx, opens("session/new", @session) ++ FakeAgy.refuses(@session, "step-1"))
      id = start!(ctx, "Water it")
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      refused!(ctx, id)

      plays(ctx, opens("session/resume", @session) ++ FakeAgy.refuses(@session, "step-2"))
      sent!(ctx, row!(ctx, id), "continue", "Water it now")
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      refused!(ctx, id)
      refute_received {:coding_activity, _, ^id, :completed}
    end

    # Which family the turn ran on is not said, so a limit of one proves nothing of it.
    test "is done where a family has something left", ctx do
      ctx = with_plan(ctx, %{"Marble Models" => 0, "Pebble Models" => 0.4})
      plays(ctx, opens("session/new", @session) ++ FakeAgy.refuses(@session, "step-1"))
      done!(ctx, start!(ctx, "Water it"))
    end

    test "is not one that a model ended, whatever its words say and the plan has left", ctx do
      ctx = with_plan(ctx, %{"Marble Models" => 0, "Pebble Models" => 0})
      quoted = FakeAgy.reply(@session, "step-1", ~s(It says: "Your quota is used up."))
      plays(ctx, opens("session/new", @session) ++ [quoted, FakeAgy.ends("end_turn")])
      done!(ctx, start!(ctx, "What does the gate say?"))
    end

    # The plan is asked of its program, as on a computer.
    defp with_plan(ctx, left) do
      answer =
        "../../fixtures/harness/antigravity_1_6_7_usage.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()

      answer =
        for {family, share} <- left, reduce: answer do
          answer ->
            group = Access.filter(&(&1["name"] == family))
            bucket = ["buckets", Access.all(), "remaining_fraction"]
            put_in(answer, ["command", "data", "groups", group | bucket], share)
        end

      File.write!(Path.join(ctx.home, "usage"), Jason.encode!(answer))
      update_in(ctx.s.opts, &Keyword.delete(&1, :ask_usage))
    end

    # Its limits are kept once it is told, so an app reads it again at a change of its row.
    defp refused!(ctx, id) do
      case view!(ctx, id) do
        %{"limits_reached" => limits} = view ->
          assert %{"last_result" => "failed", "failure" => "quota"} = view
          assert Enum.map(limits, & &1["model"]) == ["Marble Models", "Pebble Models"]
          assert Enum.all?(limits, &(&1["mark"] == "used_up" and is_integer(&1["opens_at"])))

        %{"failure" => "quota"} ->
          assert_receive {:coding_index, _}, @turn_ms
          refused!(ctx, id)
      end
    end

    defp done!(ctx, id) do
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert %{"last_result" => "completed", "failure" => nil} = view = view!(ctx, id)
      refute is_map_key(view, "limits_reached")
    end
  end

  describe "the session of a run in a folder its owner has not approved" do
    # Its app says that it can show such a session (`runs_v`, `Coding.AppWords`).
    setup ctx, do: put_in(ctx.s.opts[:draws_runs], true)

    # What the program says of a session it says only once it is started in the session's folder.
    test "is shown with no start of its program, which says its history after the approval",
         ctx do
      access!(ctx, "ungrant")
      sets = FakeAgy.sets(@session, "mode", "auto")
      plays(ctx, opens("session/new", @session, sets) ++ ends("step-1"))
      work = %{agent: "antigravity", folder: ctx.dir, text: "Water it", limit_ms: 1_800_000}
      assert {:ok, %{task_id: id, turn_id: turn}} = Runs.start(admitted!(ctx), work, ctx.s.opts)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      # Whoever starts it from now on is heard by it.
      said = [FakeAgy.asked(@session, "Water it"), FakeAgy.reply(@session, "step-1", "All wet.")]
      next = plays(ctx, says(said))
      opened = looks!(ctx, "open", id, %{"history" => true})
      live = looks!(ctx, "live", id)
      details = looks!(ctx, "details", id)
      stopped = looks!(ctx, "cancel", id, %{"turn_id" => turn, "expected_rev" => 1})
      assert methods(next) == []
      assert %{"history" => nil, "items" => []} = opened
      assert %{"items" => [], "tail" => false} = live
      assert Map.keys(details) == ~w(revision task_id turns)
      assert stopped == %{"status" => "completed"}
      assert history(ctx, id) == {:error, :access_required}

      access!(ctx, "grant")
      assert {:ok, %{"items" => [_asked, %{"text" => "All wet."}]}} = history(ctx, id)
      assert methods(next) == ["initialize", "session/load"]
    end

    defp looks!(ctx, op, id, more \\ %{}) do
      asked = request(ctx.s, op, Map.put(more, "task_id", id))
      assert {:ok, view} = Service.call(ctx.s, asked)
      view
    end

    # The owner approves the test's folder, or takes that back.
    defp access!(ctx, op) do
      {:ok, %{revision: rev}} = catalog(ctx, {:folder, ctx.s, ctx.c.folder})
      asked = request(ctx.s, op, %{"folder_id" => ctx.c.folder, "expected_rev" => rev})
      assert {:ok, _} = Service.call(ctx.s, asked)
    end

    # A run of the main chat as the home admits one, in that folder.
    defp admitted!(ctx) do
      run = %{
        id: "hr_pear",
        vendor: "antigravity",
        status: "starting",
        worktree_root: ctx.dir,
        lock_roots: [ctx.dir],
        origin_kind: "chat",
        origin_session_id: "main-1",
        vendor_config: VendorConfig.fingerprint([ctx.dir], ctx.dir)
      }

      admit = {:one_shot, ctx.s.executor_id, {:start, run, OneShot.claim(run, ctx.s.home, 4)}}
      assert {:ok, :reserved} = MachineStore.operation(admit, server: ctx.store)
      run
    end
  end

  # --- the harness ----------------------------------------------------------------

  defp ends(step), do: [FakeAgy.reply(@session, step, "All wet."), FakeAgy.ends("end_turn")]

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
