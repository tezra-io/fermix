defmodule FermixCore.Coding.HarnessesTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Driver
  alias FermixCoding.FileName
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness

  describe "names/1" do
    test "is what Fermix ships, in the order the harnesses are offered" do
      assert Harnesses.names() == ["codex", "claude", "antigravity"]
    end

    test "is what the caller says this computer offers" do
      assert Harnesses.names(harnesses: [Harness.Claude, PaperHarness]) == ["claude", "paper"]
      assert Harnesses.names(harnesses: []) == []
    end
  end

  describe "a name's harness" do
    test "is the module that answers for it" do
      assert Harnesses.fetch("codex") == {:ok, Harness.Codex}
      assert Harnesses.fetch("claude") == {:ok, Harness.Claude}
      assert Harnesses.fetch("antigravity") == {:ok, Harness.Antigravity}
      assert Harnesses.fetch!("paper") == PaperHarness
    end

    test "is not there for a name on no list" do
      for unknown <- ["cursor", "Codex", "", nil, :codex, 7] do
        assert Harnesses.fetch(unknown) == :error
        refute Harnesses.member?(unknown)
        assert_raise ArgumentError, ~r/no coding harness/, fn -> Harnesses.fetch!(unknown) end
        assert_raise ArgumentError, ~r/no coding harness/, fn -> Harnesses.known!(unknown) end
      end
    end

    test "is itself, for a caller that only passes it on" do
      assert Enum.map(~w(codex claude paper pencil), &Harnesses.known!/1) ==
               ~w(codex claude paper pencil)
    end

    test "is told by its shown name" do
      assert Enum.map(["codex", "claude", "antigravity", "paper"], &Harnesses.label/1) ==
               ["Codex", "Claude Code", "Antigravity", "Paper Harness"]

      assert_raise ArgumentError, fn -> Harnesses.label("cursor") end
    end

    test "stands in a sentence for whichever there are" do
      codex = Harness.Codex
      claude = Harness.Claude

      assert Harnesses.one_of() == "Codex, Claude Code or Antigravity"
      assert Harnesses.one_of(harnesses: [claude]) == "Claude Code"

      assert Harnesses.one_of(harnesses: [codex, claude, PaperHarness]) ==
               "Codex, Claude Code or Paper Harness"
    end
  end

  describe "what a harness can do" do
    test "is what its module answers of the questions that only some can" do
      can = fn question ->
        Enum.filter(~w(codex claude antigravity paper), &Harnesses.can?(&1, question))
      end

      assert can.(:login) == ["codex"]
      assert can.(:terminal_login) == ["claude", "antigravity"]
    end

    # Paper lists no sessions of its own, and Antigravity's and Pencil's are not files.
    test "is told of its sessions too" do
      can = fn question ->
        Enum.filter(~w(codex claude antigravity paper pencil), &Harnesses.can?(&1, question))
      end

      for question <- [:source, :scan],
          do: assert(can.(question) == ~w(codex claude antigravity pencil))

      for question <- [:folders, :files, :refresh], do: assert(can.(question) == ~w(codex claude))
      assert Harnesses.source("paper") == nil
      assert_raise ArgumentError, fn -> Harnesses.source("cursor") end
    end

    # Codex tells nobody who asks which of its sessions are open. Nobody but Fermix
    # opens Paper's.
    test "is told of who has a session open too" do
      can = fn question ->
        Enum.filter(~w(codex claude antigravity paper pencil), &Harnesses.can?(&1, question))
      end

      assert can.(:holds) == ~w(claude antigravity pencil)
      assert can.(:live_session) == ~w(claude)
    end

    # Codex opens a session or says it cannot, and refuses a second process of one itself.
    # The other two let two processes have one.
    test "is told of how a turn runs too" do
      can = fn question ->
        Enum.filter(~w(codex claude antigravity paper pencil), &Harnesses.can?(&1, question))
      end

      assert can.(:fork) == ~w(codex claude antigravity pencil)
      assert can.(:claim) == ~w(claude antigravity)
      for question <- [:resumable, :readable], do: assert(can.(question) == ~w(claude))
      assert can.(:title_from) == ~w(claude)

      assert Enum.map(~w(codex claude antigravity paper pencil), &Harnesses.tools/1) == [
               :address,
               :driver,
               nil,
               nil,
               nil
             ]
    end

    # Pencil's menus have words of their own, and nothing but its driver tells what holds.
    # Chalk has models to choose and no permissions.
    test "is told of its menus, and of what else only some offer" do
      can = fn question ->
        all = ~w(codex claude antigravity paper pencil chalk)
        Enum.filter(all, &Harnesses.can?(&1, question))
      end

      assert can.(:facts) == ~w(codex claude antigravity pencil chalk)
      permissions = [:permission_fields, :permission_choices, :permission_label, :permits?]

      for question <- permissions,
          do: assert(can.(question) == ~w(codex claude antigravity pencil))

      # Paper has no permissions to choose, and can work with nobody there all the same.
      assert can.(:unattended) == ~w(codex claude antigravity paper pencil)
      assert_raise ArgumentError, fn -> Harnesses.can?("cursor", :unattended) end

      assert can.(:aside) == ~w(codex claude pencil)

      assert can.(:ran_with) == ~w(codex claude)

      for question <- [:rename, :rename_opens?],
          do: assert(can.(question) == ~w(codex claude chalk))

      assert can.(:image_limits) == ~w(codex claude antigravity)

      assert can.(:terminal_children) == ~w(codex claude)
      assert can.(:rule_files) == ~w(claude)
    end

    test "is told of how the owner can have a session shortened, and whether with words" do
      said = for name <- ~w(codex claude antigravity paper pencil), do: Harnesses.compact(name)
      assert said == [%{words: false}, %{words: true}, %{words: false}, nil, nil]
      assert_raise ArgumentError, fn -> Harnesses.compact("cursor") end
    end

    test "is told whether a session can work in more folders than its own" do
      names = ~w(codex claude antigravity paper pencil chalk)
      said = for name <- names, do: Harnesses.extra_folders(name)
      kept = %{remove: false}
      assert said == [%{remove: true}, %{remove: true}, kept, nil, nil, kept]
      assert_raise ArgumentError, fn -> Harnesses.extra_folders("cursor") end
      # Codex keeps the list with the session, so a terminal's own can be read there. Antigravity
      # keeps the folders too, and says them to nobody.
      assert Enum.filter(names, &Harnesses.can?(&1, :kept_folders)) == ~w(codex)
    end

    test "is told whether a session can go back to an earlier message, and its files with it" do
      names = ~w(codex claude antigravity paper pencil chalk)
      said = for name <- names, do: Harnesses.rewind(name)
      assert said == [%{files: false}, %{files: true}, nil, nil, nil, nil]
      assert_raise ArgumentError, fn -> Harnesses.rewind("cursor") end
      # One that says it can is asked for the place.
      for name <- names,
          do: assert(Harnesses.can?(name, :rewind) == Harnesses.can?(name, :rewind_point))

      # One that says so of the files is asked which.
      for name <- names,
          do: assert(said_of(name) == true == Harnesses.can?(name, :rewind_files))
    end

    defp said_of(name), do: Harnesses.rewind(name)[:files]

    test "is told whether a session can be given a goal, and where the goal would be left alone" do
      names = ~w(codex claude antigravity paper pencil chalk)
      said = for name <- names, do: Harnesses.goal(name)
      assert said == [%{not_with: %{"mode" => "plan"}}, nil, nil, nil, nil, nil]
      assert_raise ArgumentError, fn -> Harnesses.goal("cursor") end
      # One that says it can is asked how the goal stands, and has it changed.
      for name <- names,
          question <- [:goal_now, :change_goal],
          do: assert(Harnesses.can?(name, :goal) == Harnesses.can?(name, question))
    end

    # Two of them are asked for their list. The others say it in each of their sessions.
    test "is told of the commands and skills its program lists, and of who says them unasked" do
      can = fn question ->
        all = ~w(codex claude antigravity paper pencil chalk)
        Enum.filter(all, &Harnesses.can?(&1, question))
      end

      assert can.(:command) == ~w(codex claude antigravity pencil)
      assert can.(:commands_said) == ~w(antigravity pencil)
    end

    test "is told of what is left of the owner's plan too" do
      can = fn question ->
        Enum.filter(~w(codex claude antigravity paper pencil), &Harnesses.can?(&1, question))
      end

      assert can.(:usage) == ~w(codex claude antigravity paper)
      # Only a harness that answers what is left can say a part of it unasked.
      assert can.(:usage_note) == ~w(codex claude)
    end

    # Codex's mode comes first in its menu, and the row goes on saying its access.
    test "is said in a session's row by the part of its permissions that is for it" do
      codex = %{"mode" => "plan", "sandbox" => "read-only", "approval" => "on-request"}
      assert Harnesses.mode("codex", codex) == "read-only"
      assert Harnesses.mode("claude", %{"mode" => "plan"}) == "plan"
      assert Harnesses.mode("antigravity", %{"mode" => "accept-edits"}) == "accept-edits"
      assert Harnesses.mode("antigravity", %{}) == nil
      assert Harnesses.mode("chalk", %{"mode" => "plan"}) == nil
      assert Harnesses.mode("pencil", %{"side" => "both", "mode" => "plan"}) == "both"
      assert Harnesses.mode("paper", %{"mode" => "plan"}) == nil
      for name <- ~w(codex claude paper), do: assert(Harnesses.mode(name, nil) == nil)
      assert_raise ArgumentError, fn -> Harnesses.mode("cursor", %{}) end
    end

    test "is asked of a known name, and only where a harness may answer no" do
      assert_raise ArgumentError, fn -> Harnesses.can?("cursor", :login) end
      assert_raise KeyError, fn -> Harnesses.can?("codex", :account) end
      assert_raise KeyError, fn -> Harnesses.can?("codex", :sing) end
    end
  end

  describe "where a session came from" do
    test "is what its own harness means by the word" do
      assert Harnesses.origin("codex", "exec") == :program
      assert Harnesses.origin("claude", "automation") == :program
      assert Harnesses.origin("pencil", "margin") == :helper

      for {vendor, word} <- [{"claude", "exec"}, {"codex", "appServer"}, {"codex", nil}],
          do: assert(Harnesses.origin(vendor, word) == nil)

      assert Harnesses.origin("paper", "cli") == nil
    end
  end

  describe "an action an app is offered" do
    test "is left out only for a harness that has no way to take it" do
      asked = fn action ->
        Enum.filter(~w(codex claude paper pencil), &Harnesses.offers?(&1, action))
      end

      assert asked.("fork") == ~w(codex claude pencil)
      assert asked.("compact") == ~w(codex claude)
      assert asked.("restore_files") == ~w(claude)
      assert asked.("goal") == ~w(codex)
      # What any harness's session can do is no question of its harness's.
      for action <- ~w(open turn update forget),
          do: assert(asked.(action) == ~w(codex claude paper pencil))

      assert_raise ArgumentError, fn -> Harnesses.offers?("cursor", "fork") end
    end

    # nil is a program that says nothing of what it can do, as Codex and Claude Code.
    test "is left out too where its program says it cannot do that" do
      for {can, offered} <- [{nil, true}, {["fork"], true}, {[], false}],
          do: assert(Harnesses.offers?("chalk", "fork", can) == offered)

      # A program cannot give its harness what it has no way to take, nor take away the rest.
      refute Harnesses.offers?("paper", "fork", ["fork"])
      assert Harnesses.offers?("chalk", "update", [])

      # Its driver has words for more than an app is offered, and none for the rest of these.
      assert Harnesses.reported(["close", "list", "fork"]) == ["fork"]
      assert Harnesses.reported(["compact", "list"]) == []
      assert Harnesses.reported(["list"]) == []
    end

    # A program that says which of its own words it can do has said nothing of these.
    test "is the harness's alone to say where no program has a word for it" do
      able = %{
        "compact" => ~w(codex claude antigravity chalk),
        "goal" => ~w(codex),
        "restore_files" => ~w(claude)
      }

      for {action, names} <- able,
          name <- ~w(codex claude antigravity chalk paper pencil),
          can <- [nil, [], ["fork"]] do
        offered = {action, name, can, Harnesses.offers?(name, action, can)}
        assert offered == {action, name, can, name in names}
      end
    end
  end

  describe "a planned launch" do
    @home [home: "/invented/home", path: "/usr/bin:/bin", user: "someone"]

    defp planned(name, more, opts \\ []) do
      session = Map.merge(%{agent: name, native_id: nil, cwd: "/work"}, more)
      chosen = %{model: nil, effort: nil, permissions: %{}}
      Provider.plan(session, host([]), chosen, opts ++ @home)
    end

    defp host(models),
      do: %{binary: "/bin/sh", models: models, default_model: nil, config: %{}, auto: false}

    # Those Fermix ships are spoken with and end with a result, or have failed.
    test "says what holds for it, whichever session its turn is in" do
      spoken = CodingDriver.stays_up()
      once = %{runs: :once, message: :argument, no_result: :unknown, stop_ms: 0}
      facts = Map.new(~w(codex claude pencil), &{&1, spoken})

      # Its program ends the command it runs before it says that the turn is over.
      facts =
        Map.merge(facts, %{
          "antigravity" => %{spoken | stop_ms: 10_000},
          "chalk" => %{spoken | stop_ms: 7_000},
          "paper" => once
        })

      assert Enum.sort(Map.keys(facts)) == Enum.sort(Enum.map(Harnesses.all(), & &1.name()))

      for {name, launch} <- facts, session <- [%{}, %{native_id: "n-1"}, %{fork_of: "n-0"}] do
        if session[:fork_of] == nil or Harnesses.can?(name, :fork) do
          assert {:ok, %{launch: ^launch, driver: ^name, program: _}} = planned(name, session)
        end
      end
    end

    # The driver and the turn's live owner both read them there, and no harness passes them on.
    test "has what was chosen and the session's folder, whichever harness it is" do
      chosen = %{model: "m-1", effort: "low", permissions: %{"side" => "both"}, mode_id: "both"}
      row = %{model: "m-1", resolved: nil, label: "M 1", efforts: ["low"]}
      host = host([Map.merge(row, %{default: true, overflow: false})])

      for harness <- Harnesses.all(), name = harness.name() do
        session = %{agent: name, native_id: nil, cwd: "/work"}
        assert {:ok, plan} = Provider.plan(session, host, chosen, @home)
        assert Map.take(plan, Map.keys(chosen)) == chosen, name
        assert plan.cwd == "/work", name
      end
    end

    # What can be chosen is then not known, or was just refused. The model that a session last
    # ran on is no choice of its owner's, and setting it could end each of its turns.
    test "names no model where its program offers none to choose" do
      chosen = %{model: "m-1", effort: "low", permissions: %{}}
      host = host([])

      for name <- ~w(antigravity chalk), more <- [%{native_id: "n-1"}, %{fork_of: "n-0"}] do
        session = Map.merge(%{agent: name, native_id: nil, cwd: "/work"}, more)

        assert {:ok, %{model: nil, effort: nil}} = Provider.plan(session, host, chosen, @home),
               name
      end
    end

    # A program that runs once is never sent anything, so its message would reach nobody.
    test "that leaves a fact out, or that no message could reach, is refused loudly" do
      for {runs, message, stop} <- [
            {:on, :nowhere, 2_000},
            {:on, nil, 2_000},
            {:once, :sent, 0},
            {:twice, :sent, 2_000},
            {:on, :sent, nil},
            {:on, :sent, 0},
            {:once, :argument, 2_000}
          ] do
        opts = [pencil_runs: runs, pencil_message: message, pencil_stop_ms: stop]

        assert_raise ArgumentError, ~r/pencil planned a launch/, fn ->
          planned("pencil", %{}, opts)
        end
      end
    end
  end

  describe "every known harness" do
    # A harness that lists sessions says what holds for them, and one whose sessions are
    # files says which they are. Its words stand in the store's SQL as they are.
    test "answers all that is asked of the sessions it lists, or nothing" do
      for name <- Enum.map(Harnesses.all(), & &1.name()) do
        [source, scan, folders, files, refresh] =
          for question <- [:source, :scan, :folders, :files, :refresh],
              do: Harnesses.can?(name, question)

        assert source == scan, name
        assert Enum.uniq([folders, files, refresh]) in [[true], [false]], name
        assert scan or not refresh, name
        %{origins: origins} = Harnesses.source(name) || %{origins: %{}}
        assert Enum.all?(Map.keys(origins), &(&1 =~ ~r/\A[A-Za-z]+\z/)), name

        assert Enum.uniq(Map.values(origins)) -- [:terminal, :editor, :program, :helper] == [],
               name
      end
    end

    # One that cannot be known to be free is not free because a list says so.
    test "says of who has a session open no more than it can know" do
      sources = for harness <- Harnesses.all(), s = Harnesses.source(harness.name()), do: s
      assert Enum.any?(sources, &(not &1.free_known))
      for source <- sources, do: assert(source.free_known or not source.free_trusted)
    end

    # The menu of permissions is made of several answers, and one without the others would
    # draw half of it. Each rests on the facts, which can also have models alone. One that
    # renames says what that takes.
    test "answers all that a menu is made of, or nothing" do
      parts = [:permission_fields, :permission_choices, :permission_label, :permits?]

      for name <- Enum.map(Harnesses.all(), & &1.name()) do
        answers = Enum.uniq(Enum.map(parts, &Harnesses.can?(name, &1)))
        assert answers in [[true], [false]], name
        assert answers == [false] or Harnesses.can?(name, :facts), name
        assert Harnesses.can?(name, :rename) == Harnesses.can?(name, :rename_opens?), name
      end
    end

    # A list nobody could choose from, or that no facts hold until a session says it, is none.
    test "that is told its commands by its sessions offers them, and has none before one" do
      for harness <- Harnesses.all(),
          name = harness.name(),
          Harnesses.can?(name, :commands_said) do
        assert Harnesses.can?(name, :command), name
        assert [row] = harness.commands_said([%{"name" => "prune", "description" => "Cut back"}])
        assert %{name: "prune", description: "Cut back", kind: kind, sign: sign} = row
        assert kind in ["command", "skill"] and sign =~ ~r/\A\S+\z/, name
        assert harness.commands_said([]) == []
      end
    end

    # Of those that nothing else in the tree names, one does not.
    test "says whether it works in its session's folder" do
      all = ~w(codex claude antigravity paper pencil chalk)
      works = Enum.filter(all, &Harnesses.works_in_folder?/1)
      assert works == ~w(codex claude antigravity pencil chalk)
      assert_raise ArgumentError, fn -> Harnesses.works_in_folder?("cursor") end
    end

    # What a folder's review watches is one list, whichever harness runs, by paths in it.
    test "says which files of a project it reads as it starts, or that it reads none" do
      for harness <- Harnesses.all(), name = harness.name() do
        files = harness.startup_files()
        assert Enum.all?(files, fn {kind, _} -> kind in [:file, :tree, :checkout] end), name
        assert Enum.all?(files, fn {_, path} -> Path.type(path) == :relative end), name
        rules = if Harnesses.can?(name, :rule_files), do: harness.rule_files(), else: %{}
        assert Map.values(rules) -- Enum.map(files, &elem(&1, 1)) == [], name
      end
    end

    # A file its processes keep is only a sign to ask who has what, so one that keeps
    # them can be asked, and says what such a file tells.
    test "can be asked who has a session open where its processes keep files" do
      for harness <- Harnesses.all(), name = harness.name() do
        kept = harness.profile().live != nil
        assert Harnesses.can?(name, :live_session) == kept, name
        assert Harnesses.can?(name, :holds) or not kept, name
      end
    end

    # Nothing else in the tree says which module of the coding worker reads its records.
    test "names the driver that reads its records" do
      asked = Driver.behaviour_info(:callbacks) -- Driver.behaviour_info(:optional_callbacks)
      assert {:items, 3} in asked and {:step, 2} in asked

      for harness <- Harnesses.all() do
        driver = harness.driver()
        assert Code.ensure_loaded?(driver), inspect(driver)
        assert Enum.all?(asked, fn {name, arity} -> function_exported?(driver, name, arity) end)
      end
    end

    # Code shows no file a harness keeps of itself, a project's own included.
    test "keeps its files where Code shows none" do
      for harness <- Harnesses.all() do
        %{folder: folder} = harness.profile()
        refute FileName.visible?(Path.join(folder, "notes.md")), folder
      end
    end

    # What a run reads to sign in is what no task may read, and one that names no file of it
    # may keep it anywhere in its folder.
    test "keeps its sign-in in a place that is protected" do
      for harness <- Harnesses.all() do
        %{folder: folder, sign_in_file: name} = harness.profile()
        file = Path.join(["/home/someone", folder, name || "."])
        stores = harness.sign_in_stores("/home/someone")
        assert Enum.any?(stores, &(file == &1 or String.starts_with?(file, &1 <> "/"))), file
      end
    end

    test "answers each question under a name of its own" do
      known = Harnesses.all()
      ours = [PaperHarness, PencilHarness, ChalkHarness]
      assert [Harness.Codex, Harness.Claude, Harness.Antigravity | ours] == known
      names = Enum.map(known, & &1.name())
      assert names == Enum.uniq(names)

      for harness <- known do
        assert Enum.all?([harness.name(), harness.label(), harness.short_label()], &said?/1)
        assert said?(harness.login_command())
        assert [_ | _] = stores = harness.sign_in_stores("/home/someone")
        assert Enum.all?(stores, &(Path.type(&1) == :absolute))
      end
    end
  end

  defp said?(value), do: is_binary(value) and value != ""
end
