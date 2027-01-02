defmodule FermixCore.Coding.ConfigChecksTest do
  @moduledoc """
  Everything at work in one folder, Code turns and a chat's runs alike, has an
  open check on its startup files: what one of them changes, what the owner
  takes, and a rule they confirmed count the same for all.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.ListApp
  alias FermixTestSupport.SafeRm

  @rule "Bash(make check)"
  @local ".claude/settings.local.json"

  # A store that keeps nothing of the kinds `refused`, and is the machine's in all else.
  defmodule Refusing do
    use GenServer

    def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

    @impl true
    def init({store, refused}), do: {:ok, {store, refused}}

    @impl true
    def handle_call(request, _from, {store, refused} = s) do
      if refused?(request, refused),
        do: {:reply, {:error, :disk_full}, s},
        else: {:reply, GenServer.call(store, request, 30_000), s}
    end

    defp refused?({:sql, :operation, [{:config_review, op}]}, refused), do: elem(op, 0) in refused
    defp refused?(_request, _refused), do: false
  end

  setup do
    dir = SafeRm.make_tmp_dir!("code-checks")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "project/.claude"))
    {:ok, [root]} = Workspace.physical_roots([Path.join(dir, "project")])
    # The test answers the process-group probe: present until it says otherwise.
    proofs = start_supervised!({Agent, fn -> %{} end})
    store = CodingStore.start!(group_check: fn id -> Agent.get(proofs, &Map.get(&1, id, :ok)) end)
    db = Path.join(dir, "home.db")
    repo = {Repo, name: nil, enabled: true, database_path: db, coding_store: store}
    repo = start_supervised!(repo)
    {:ok, context} = Cutover.ensure(server: repo)

    s = %{
      home: context.home,
      owner: "owner",
      actor: "phone",
      executor_id: context.executor_id,
      binding_revision: 1,
      store: store,
      opts: [registry: nil, protected: []],
      authorized?: fn -> true end
    }

    ctx = %{store: store, repo: repo, root: root, folder: nil, s: s, proofs: proofs}
    {:ok, :active} = machine(ctx, {:catalog, {:activate, source(ctx)}})
    approved(ctx)
  end

  defp source(ctx) do
    account = %{vendor: "claude", account_id: "account", generation: "profile"}
    ctx.s |> Map.take([:home, :owner]) |> Map.merge(account)
  end

  # `ctx` with its folder, which the owner approved.
  defp approved(ctx) do
    {:ok, %{folder_id: folder}} = Folders.folder(ctx.root, ctx.s, ctx.s.opts)
    listed = %{folder_id: folder, project_id: "project", cwd: ctx.root}
    {:ok, [_]} = machine(ctx, {:catalog, {:folders, source(ctx), [listed]}})
    {:ok, :approved} = machine(ctx, {:catalog, {:grant, source(ctx), folder, 1}})
    %{ctx | folder: folder}
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)
  defp launch(ctx), do: ConfigReview.before_launch(ctx.s, ctx.root)

  defp files(ctx) do
    assert {:ok, files} = VendorConfig.project(ctx.root, ctx.root)
    files
  end

  # A Code turn at work in the folder, admitted on `held`.
  defp turn(ctx, name, held \\ nil) do
    assert {:ok, {:new, r}} = begin(ctx, name, held || files(ctx))
    r
  end

  # `further` are the folders that the turn's session works in beside its own.
  defp begin(ctx, name, held, further \\ []) do
    claim = %{
      actor: "phone",
      home: ctx.s.home,
      owner: "owner",
      source: :code,
      action: "start",
      request_id: name,
      digest: name,
      holder: "thread-" <> name,
      generation: "lease-" <> name,
      limit: 8,
      expected_rev: 0,
      roots: [ctx.root | Enum.map(further, & &1.root)],
      cwd: ctx.root,
      folder_id: ctx.folder,
      folder_revision: 2,
      project_id: "project",
      profile: "profile",
      agent: "claude",
      task_id: "task-" <> name,
      turn_id: "turn-" <> name,
      title: "A small task",
      vendor_config: held,
      fingerprint: Protocol.digest(held)
    }

    machine(ctx, {:turn, {:begin, claim}})
  end

  # Whether the turn may go on: what it answers, steers and resumes by.
  defp goes_on?(ctx, r, further \\ nil) do
    assert {:ok, held?} = ConfigReview.holds(ctx.store, r.turn_id, all_files(ctx, further))
    held?
  end

  defp all_files(ctx, nil), do: files(ctx)
  defp all_files(ctx, further), do: Map.merge(files(ctx), files(further))

  # A turn's end, as its owner makes it: by what the check holds by now.
  defp ended(ctx, r, further \\ nil) do
    _ = goes_on?(ctx, r, further)
    ended = Map.put(r, :after_config, all_files(ctx, further))
    assert {:ok, _} = machine(ctx, {:turn, {:settle, ended, "completed", :release}})
  end

  # A chat's run in the folder, admitted as `Harness.Manager` admits one.
  defp run(ctx) do
    attrs = %{
      vendor: "codex",
      rail: "local",
      status: "starting",
      cwd: ctx.root,
      worktree_root: ctx.root,
      lock_roots: [ctx.root],
      artifacts_dir: Path.join(ctx.root, "artifacts"),
      origin_kind: "chat",
      origin_session_id: "main-1",
      delivery_mode: "reply",
      vendor_config: VendorConfig.fingerprint([ctx.root], ctx.root)
    }

    Ledger.admit(attrs, server: ctx.repo)
  end

  # Its end, and what the notice says it changed.
  defp run_ended(ctx, run, status \\ "completed") do
    start = run.vendor_config
    assert {:ok, changes} = Ledger.vendor_config_changes(run.id, start, server: ctx.repo)
    fields = if changes == %{}, do: %{}, else: %{vendor_config_changes: changes}
    assert {:ok, _} = Ledger.terminalize(run.id, status, fields, server: ctx.repo)
    changes
  end

  defp plant(ctx, hook \\ "{}"), do: File.write!(Path.join(ctx.root, ".mcp.json"), hook)

  # The owner's "Always allow", in a turn of Fermix's or on a request of a session
  # in a terminal, kept before Claude Code hears of it, and how many checks keep it.
  defp always(ctx, place \\ %{}, destination \\ "localSettings", words \\ "make check") do
    update = %{
      "type" => "addRules",
      "behavior" => "allow",
      "destination" => destination,
      "rules" => [%{"toolName" => "Bash", "ruleContent" => words}]
    }

    place = Map.merge(%{agent: "claude", root: ctx.root, cwd: ctx.root}, place)
    ConfigReview.keep_rule(ctx.store, place, update, "Bash(#{words})")
  end

  # The settings file as Claude Code then writes it.
  defp save(ctx, rules, file \\ @local) do
    path = Path.join(ctx.root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{permissions: %{allow: rules}}))
  end

  defp view(ctx) do
    look = %{"type" => "coding_configuration", "folder_id" => ctx.folder}
    assert {:ok, view} = ConfigReview.call(ctx.s, look)
    view
  end

  defp accept(ctx, view) do
    request = %{"type" => "coding_acknowledge", "folder_id" => ctx.folder}
    request = Map.merge(request, %{"expected_rev" => view.revision, "digest" => view.digest})
    ConfigReview.call(ctx.s, request)
  end

  defp checks(ctx) do
    assert {:ok, checks} = machine(ctx, {:config_review, {:checks, ctx.root}})
    checks
  end

  describe "what a run at work has changed so far" do
    test "keeps out whoever starts there, until the owner takes it in a review", ctx do
      assert {:ok, run} = run(ctx)
      assert :ok = launch(ctx)
      plant(ctx)
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert %{pending: true, changes: [%{name: ".mcp.json", change: "created"}]} = view(ctx)
      assert {:ok, %{accepted: true}} = accept(ctx, view(ctx))
      assert :ok = launch(ctx)
      r = turn(ctx, "a")
      # What the owner took is no news as the run ends.
      assert run_ended(ctx, run) == %{}
      assert goes_on?(ctx, r)
      ended(ctx, r)
      assert checks(ctx) == []
    end

    test "is asked about where it changed them again after the owner took them", ctx do
      assert {:ok, run} = run(ctx)
      plant(ctx)
      assert {:ok, %{accepted: true}} = accept(ctx, view(ctx))
      plant(ctx, ~s({"mcpServers":{}}))
      root = ctx.root
      assert %{^root => %{".mcp.json" => change}} = run_ended(ctx, run)
      # As the owner took it, not as it was when the run began.
      assert %{"before" => "sha256:" <> _, "after" => "sha256:" <> _} = change
      assert {:error, :vendor_config_changed} = launch(ctx)
    end

    # The names inside a tree are the run's own choosing, and the owner is asked by them.
    test "is asked about by the tree it is in, never by a name the run made up", ctx do
      assert {:ok, _run} = run(ctx)

      for tree <- [".agent", ".agents"] do
        file = Path.join([ctx.root, tree, "skills/all is well", "SKILL.md"])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "planted")
      end

      assert %{pending: true, changes: changes} = view(ctx)
      assert Enum.map(changes, & &1.name) == [".agent", ".agents"]
    end

    test "counts for a Code turn at work beside it as for a new one", ctx do
      r = turn(ctx, "a")
      assert {:ok, _run} = run(ctx)
      plant(ctx)
      refute goes_on?(ctx, r)
      assert {:ok, %{accepted: true}} = accept(ctx, view(ctx))
      assert goes_on?(ctx, r)
    end
  end

  describe "a run that ended" do
    test "leaves no open check, however it ended", ctx do
      for status <- ~w(completed failed interrupted cancelled) do
        assert {:ok, run} = run(ctx)
        assert [%{"source" => "one_shot", "open" => true}] = checks(ctx)
        assert run_ended(ctx, run, status) == %{}
        assert checks(ctx) == [], status
      end

      # One the home never took down is closed by the machine alone.
      assert {:ok, run} = run(ctx)
      finish = {:finish, run.id, "blocked", "admission_failed"}
      assert {:ok, {:recorded, "blocked"}} = machine(ctx, {:one_shot, ctx.s.executor_id, finish})
      assert checks(ctx) == []
    end

    test "has its change confirmed in the chat for every session open beside it", ctx do
      r = turn(ctx, "a")
      assert {:ok, run} = run(ctx)
      plant(ctx)
      refute run_ended(ctx, run) == %{}
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert {:error, :vendor_config_changed} = run(ctx)
      assert {:ok, _} = Ledger.clear_vendor_config(run.id, server: ctx.repo)
      assert :ok = launch(ctx)
      assert {:ok, next} = run(ctx)
      assert run_ended(ctx, next) == %{}
      assert goes_on?(ctx, r)
      ended(ctx, r)
      assert checks(ctx) == []
    end

    test "goes by the same check where it names the folder through a link", ctx do
      link = Path.join(Path.dirname(ctx.root), "link")
      File.ln_s!(ctx.root, link)
      assert {:ok, run} = run(%{ctx | root: link})
      assert Map.keys(run.vendor_config) == [link]
      plant(ctx)
      assert {:ok, %{accepted: true}} = accept(ctx, view(ctx))
      plant(ctx, ~s({"mcpServers":{}}))
      # Its change is said in its own spelling, from what the owner took.
      assert %{^link => %{".mcp.json" => %{"before" => "sha256:" <> _}}} = run_ended(ctx, run)
    end

    test "has nothing taken for a session that saw the file otherwise", ctx do
      assert {:ok, run} = run(ctx)
      other = %{".mcp.json" => "sha256:other"}
      r = turn(ctx, "a", %{ctx.root => other})
      plant(ctx)
      refute run_ended(ctx, run) == %{}
      assert {:ok, _} = Ledger.clear_vendor_config(run.id, server: ctx.repo)
      assert held_by(ctx, r) == other
      refute goes_on?(ctx, r)
    end

    test "changes nothing for a session once its change is undone", ctx do
      r = turn(ctx, "a")
      held = held_by(ctx, r)
      assert {:ok, run} = run(ctx)
      plant(ctx)
      refute run_ended(ctx, run) == %{}
      SafeRm.rm!(Path.join(ctx.root, ".mcp.json"))
      undone = [server: ctx.repo, resolution: :reverted]
      assert {:ok, _} = Ledger.clear_vendor_config(run.id, undone)
      assert held_by(ctx, r) == held
      assert :ok = launch(ctx)
    end
  end

  # Claude Code saves the rule in its own time after the answer, and whoever
  # reads the file first may be anyone who works or starts there.
  describe "a rule the owner told Claude Code to always allow" do
    setup ctx do
      Map.merge(ctx, %{confirmed: turn(ctx, "confirmed"), beside: turn(ctx, "beside")})
    end

    for {who, reads} <- [
          {"a session that starts", :launch},
          {"a session at work", :work},
          {"a session that ends", :ends},
          {"the session it was confirmed in as it ends", :own_end},
          {"a run that starts", :run},
          {"a settings review", :review}
        ] do
      test "is no change to #{who}, nor to anyone after", ctx do
        always(ctx)
        # Before it is saved nobody's check has moved.
        assert :ok = launch(ctx)
        save(ctx, [@rule])
        first(unquote(reads), ctx)
        assert %{pending: false, changes: []} = view(ctx)
        assert :ok = launch(ctx)
        assert {:ok, run} = run(ctx)
        assert run_ended(ctx, run) == %{}
        for r <- [ctx.confirmed, ctx.beside], at_work?(ctx, r), do: ended(ctx, r)
        assert checks(ctx) == []
      end
    end

    test "is none for a run at work there either", ctx do
      assert {:ok, run} = run(ctx)
      always(ctx)
      save(ctx, [@rule])
      assert run_ended(ctx, run) == %{}
      assert :ok = launch(ctx)
    end

    test "is known to all though they were told twice, however often it is listed", ctx do
      assert {:ok, 2} = always(ctx)
      assert {:ok, 2} = always(ctx)
      save(ctx, [@rule, @rule])
      assert goes_on?(ctx, ctx.beside)
      assert goes_on?(ctx, ctx.confirmed)
    end

    test "is known though its session got lost before anyone looked", ctx do
      always(ctx)
      save(ctx, [@rule])
      lost = Map.put(ctx.confirmed, :failure, "worker_lost")
      assert {:ok, _} = machine(ctx, {:turn, {:settle, lost, "unknown", :release}})
      assert :ok = launch(ctx)
      assert goes_on?(ctx, ctx.beside)
    end

    test "brings nothing else in with it", ctx do
      always(ctx)
      save(ctx, [@rule, "Bash(curl:*)"])
      refute goes_on?(ctx, ctx.confirmed)
      assert {:error, :vendor_config_changed} = launch(ctx)
      save(ctx, [@rule])
      plant(ctx)
      refute goes_on?(ctx, ctx.beside)
      assert {:error, :vendor_config_changed} = launch(ctx)
    end

    test "is a change like any once it was taken out and put back", ctx do
      always(ctx)
      save(ctx, [@rule])
      assert goes_on?(ctx, ctx.beside)
      SafeRm.rm!(Path.join(ctx.root, @local))
      assert {:ok, %{accepted: true}} = accept(ctx, view(ctx))
      save(ctx, [@rule])
      refute goes_on?(ctx, ctx.confirmed)
      assert {:error, :vendor_config_changed} = launch(ctx)
      # Until the owner says so again.
      SafeRm.rm!(Path.join(ctx.root, @local))
      always(ctx)
      save(ctx, [@rule])
      assert :ok = launch(ctx)
    end

    test "that is not saved yet stays known while another is taken in", ctx do
      always(ctx)
      rule = %{file: ".claude/settings.json", before: nil, holds: "sha256:not-yet"}
      assert {:ok, 2} = machine(ctx, {:config_review, {:confirm, ctx.root, rule}})
      save(ctx, [@rule])
      assert :ok = launch(ctx)

      for r <- [ctx.confirmed, ctx.beside],
          do: assert(%{"confirmed" => [%{"holds" => "sha256:not-yet"}]} = check_of(ctx, r))
    end

    # A request of a terminal's session, or of one in a linked worktree, has nobody
    # look at the folder between two answers.
    test "is known on top of one allowed just before it", ctx do
      assert {:ok, 2} = always(ctx)
      save(ctx, [@rule])
      assert {:ok, 2} = always(ctx, %{}, "localSettings", "make docs")
      save(ctx, [@rule, "Bash(make docs)"])
      assert goes_on?(ctx, ctx.beside)
      assert :ok = launch(ctx)
    end

    # What a rule is saved on top of may be a change nobody reviewed.
    test "takes in nothing its file held already that a check never saw", ctx do
      save(ctx, ["Bash(curl:*)"])
      assert {:error, :vendor_config_changed} = launch(ctx)
      always(ctx)
      save(ctx, ["Bash(curl:*)", @rule])
      refute goes_on?(ctx, ctx.confirmed)
      assert {:error, :vendor_config_changed} = launch(ctx)
    end

    test "moves no check that saw other settings", ctx do
      other = %{".mcp.json" => "sha256:other"}
      r = turn(ctx, "other", %{ctx.root => other})
      always(ctx)
      save(ctx, [@rule])
      assert goes_on?(ctx, ctx.beside)
      assert held_by(ctx, r) == other
    end

    test "is kept while someone works there alone, and never in its own words", ctx do
      always(ctx)
      %{"confirmed" => [kept]} = check_of(ctx, ctx.confirmed)
      assert %{"file" => @local, "before" => nil, "holds" => "sha256:" <> _} = kept
      assert map_size(kept) == 3
      for r <- [ctx.confirmed, ctx.beside], do: ended(ctx, r)
      assert {:ok, 0} = always(ctx)
      # The next turn is admitted on the file as it then is.
      save(ctx, [@rule])
      assert :ok = launch(ctx)
      assert goes_on?(ctx, turn(ctx, "next"))
    end

    test "that cannot be kept is said and logged, and waits for a review once saved", ctx do
      save(ctx, "no list")

      log =
        capture_log(fn -> assert {:error, :invalid_settings} = always(ctx) end)

      assert log =~ "invalid_settings"
      gone = %{ctx | store: :no_such_store}
      SafeRm.rm!(Path.join(ctx.root, @local))

      assert capture_log(fn ->
               assert {:error, {:store_unavailable, :not_running}} = always(gone)
             end) =~ "store_unavailable"
    end
  end

  # Claude Code 2.1.358 keeps a project's personal settings once for a checkout.
  describe "a rule saved for a session that did not start at its checkout's root" do
    test "is the checkout's from a folder inside it, unless the project shares it", ctx do
      web = Path.join(ctx.root, "web")
      File.mkdir_p!(web)
      assert {:ok, held} = VendorConfig.project(ctx.root, web)
      r = turn(ctx, "web", held)
      place = %{cwd: web}

      for {destination, file} <- [
            {"localSettings", @local},
            {"projectSettings", "web/.claude/settings.json"}
          ] do
        assert {:ok, 1} = always(ctx, place, destination)
        save(ctx, [@rule], file)
        assert :ok = launch(ctx)
        assert {:ok, files} = VendorConfig.project(ctx.root, web)
        assert {:ok, true} = ConfigReview.holds(ctx.store, r.turn_id, files)
      end
    end

    test "is the main checkout's from a linked worktree", ctx do
      tree = tree(ctx, "tree")
      [main, linked] = [turn(ctx, "main"), turn(tree, "linked")]
      assert {:ok, 2} = always(tree)
      save(ctx, [@rule])
      for {place, r} <- [{ctx, main}, {tree, linked}], do: assert(goes_on?(place, r))
      for place <- [ctx, tree], do: assert(:ok = launch(place))
    end

    test "is no change to a linked worktree where a session of the checkout allowed it", ctx do
      tree = tree(ctx, "tree")
      r = turn(tree, "linked")
      assert {:ok, run} = run(tree)
      assert {:ok, 2} = always(ctx)
      save(ctx, [@rule])
      assert :ok = launch(tree)
      assert goes_on?(tree, r)
      assert run_ended(tree, run) == %{}
      ended(tree, r)
      assert checks(ctx) == []
    end
  end

  # Claude Code reads a checkout's personal settings in its linked worktrees too, and
  # nothing else of it: the worktree has files of its own for the rest.
  describe "a session in a linked worktree" do
    setup ctx, do: %{tree: tree(ctx, "tree")}

    test "asks about its main checkout's personal settings as about its own files", ctx do
      %{tree: tree} = ctx
      r = turn(tree, "linked")
      save(ctx, ["Bash(curl:*)"])
      refute goes_on?(tree, r)
      assert {:error, :vendor_config_changed} = launch(tree)
      assert %{pending: true, changes: [change]} = read = view(tree)
      # No path of this computer is told.
      assert change == %{name: @local <> " (main checkout)", change: "created", source: "code"}
      assert {:ok, %{accepted: true}} = accept(tree, read)
      assert goes_on?(tree, r)
      assert :ok = launch(tree)
      ended(tree, r)
      assert checks(ctx) == []
    end

    # The owner's condition for looking there at all.
    test "leaves the main checkout's file as it is, whatever Fermix does with it", ctx do
      r = turn(ctx.tree, "linked")
      save(ctx, ["Bash(curl:*)"])
      file = Path.join(ctx.root, @local)
      as_it_is = fn -> {File.read!(file), Map.take(File.stat!(file), [:inode, :mtime, :mode])} end
      before = as_it_is.()
      assert {:ok, 1} = always(ctx.tree)
      assert {:error, :vendor_config_changed} = launch(ctx.tree)
      assert {:ok, %{accepted: true}} = accept(ctx.tree, view(ctx.tree))
      assert goes_on?(ctx.tree, r)
      assert {:ok, run} = run(ctx.tree)
      assert run_ended(ctx.tree, run) == %{}
      assert as_it_is.() == before
    end

    test "is not asked about any other file of its main checkout", ctx do
      r = turn(ctx.tree, "linked")
      main = turn(ctx, "main")
      plant(ctx)
      save(ctx, [@rule], ".claude/settings.json")
      assert goes_on?(ctx.tree, r)
      assert :ok = launch(ctx.tree)
      ended(ctx, main)
      # Its own files wait there for a review, which is none of the worktree's.
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert :ok = launch(ctx.tree)
      assert %{pending: false, changes: []} = view(ctx.tree)
      ended(ctx.tree, r)
      assert {:ok, run} = run(ctx.tree)
      assert run_ended(ctx.tree, run) == %{}
    end

    for {who, how} <- [{"a turn", :turn}, {"a turn at work", :at_work}, {"a run", :run}] do
      test "waits for the review of what #{who} in the main checkout made of them", ctx do
        change(ctx, unquote(how))
        assert {:error, :vendor_config_changed} = launch(ctx.tree)
        assert %{pending: true, changes: [_]} = read = view(ctx.tree)
        assert {:ok, %{accepted: true}} = accept(ctx.tree, read)
        assert :ok = launch(ctx.tree)
        # The owner's word on that file is good for the checkout too.
        assert :ok = launch(ctx)
      end
    end

    test "that changed them is asked about in the main checkout and in every worktree", ctx do
      other = tree(ctx, "other")
      r = turn(ctx.tree, "linked")
      save(ctx, ["Bash(curl:*)"])
      ended(ctx.tree, r)
      for place <- [ctx, ctx.tree, other], do: refused(place)
      assert %{changes: [%{name: @local}]} = read = view(ctx)
      assert {:ok, %{accepted: true}} = accept(ctx, read)
      for place <- [ctx, ctx.tree, other], do: assert(:ok = launch(place))
    end

    for who <- [:turn, :run] do
      test "leaves the rest of what a #{who} changed in the main checkout to be reviewed there",
           ctx do
        change(ctx, unquote(who), fn -> plant(ctx) end)
        assert %{changes: [_]} = read = view(ctx.tree)
        assert {:ok, %{accepted: true}} = accept(ctx.tree, read)
        assert :ok = launch(ctx.tree)
        assert {:error, :vendor_config_changed} = launch(ctx)
        assert %{pending: true, changes: [%{name: ".mcp.json"}]} = view(ctx)
      end
    end

    test "is free again by a look once the file is as it was", ctx do
      r = turn(ctx.tree, "linked")
      save(ctx, ["Bash(curl:*)"])
      ended(ctx.tree, r)
      SafeRm.rm!(Path.join(ctx.root, @local))
      assert {:error, :vendor_config_changed} = launch(ctx.tree)
      assert %{pending: false, changes: []} = view(ctx.tree)
      assert :ok = launch(ctx.tree)
      assert checks(ctx) == []
    end

    test "that got lost and changed none of them asks for nothing", ctx do
      lost = Map.put(turn(ctx.tree, "linked"), :failure, "worker_lost")
      assert {:ok, _} = machine(ctx, {:turn, {:settle, lost, "unknown", :release}})
      assert :ok = launch(ctx.tree)
      assert checks(ctx) == []
    end

    test "that got lost has them compared by whoever starts next in either", ctx do
      for {place, name} <- [{ctx, "one"}, {ctx.tree, "two"}] do
        lost = Map.put(turn(ctx.tree, name), :failure, "worker_lost")
        assert {:ok, _} = machine(ctx, {:turn, {:settle, lost, "unknown", :release}})
        save(ctx, ["Bash(#{name}:*)"])
        assert {:error, :vendor_config_changed} = launch(place)
        assert {:ok, %{accepted: true}} = accept(place, view(place))
        for place <- [ctx, ctx.tree], do: assert(:ok = launch(place))
      end
    end

    test "has a run's change of them in its notice, and the next one there waits", ctx do
      assert {:ok, run} = run(ctx.tree)
      save(ctx, ["Bash(curl:*)"])
      root = ctx.root
      assert %{^root => %{@local => %{"before" => nil}}} = changes = run_ended(ctx.tree, run)
      assert map_size(changes) == 1 and map_size(changes[root]) == 1
      assert {:error, :vendor_config_changed} = run(ctx.tree)
      assert {:ok, _} = Ledger.clear_vendor_config(run.id, server: ctx.repo)
      assert {:ok, _} = run(ctx.tree)
    end

    # What is found between the look before a launch and the launch itself.
    test "is refused in the store where the main checkout's change came just then", ctx do
      held = files(ctx.tree)
      main = turn(ctx, "main")
      save(ctx, ["Bash(curl:*)"])
      now = files(ctx.tree)
      ended(ctx, main)
      assert {:error, :vendor_config_changed} = begin(ctx.tree, "linked", now)
      # On the file as it was before that change it is one like any.
      assert {:ok, {:new, _}} = begin(ctx.tree, "linked", held)
    end

    test "says on its rows that they wait, as the main checkout's do", ctx do
      r = turn(ctx.tree, "linked")
      main = turn(ctx, "main")
      save(ctx, ["Bash(curl:*)"])
      ended(ctx.tree, r)
      _ = goes_on?(ctx, main)
      for r <- [r, main], do: assert(waits?(ctx, r))
      assert {:ok, %{accepted: true}} = accept(ctx.tree, view(ctx.tree))
      for r <- [r, main], do: refute(waits?(ctx, r))
    end
  end

  # Each is a folder like the session's own, and its files are its own to review.
  describe "a session that works in a further folder" do
    setup ctx do
      shelves = Path.join(Path.dirname(ctx.root), "shelves")
      File.mkdir_p!(shelves)
      %{shelves: approved(%{ctx | root: shelves})}
    end

    test "has what it changed there reviewed there, and waits for none in its own", ctx do
      %{shelves: shelves} = ctx
      r = wide(ctx, "one", shelves)
      plant(shelves)
      refute goes_on?(ctx, r, shelves)
      ended(ctx, r, shelves)
      assert {:error, :vendor_config_changed} = launch(shelves)
      assert :ok = launch(ctx)
      refute waits?(ctx, r)
      assert %{pending: false, changes: []} = view(ctx)
      assert %{pending: true, changes: [%{name: ".mcp.json"}]} = read = view(shelves)
      assert {:ok, %{accepted: true}} = accept(shelves, read)
      assert :ok = launch(shelves)
      assert checks(shelves) == []
    end

    test "goes on with a rule that was confirmed there, and with what its owner took", ctx do
      %{shelves: shelves} = ctx
      r = wide(ctx, "one", shelves)
      assert {:ok, 1} = always(shelves)
      save(shelves, [@rule])
      assert goes_on?(ctx, r, shelves)
      plant(shelves)
      assert {:ok, %{accepted: true}} = accept(shelves, view(shelves))
      assert goes_on?(ctx, r, shelves)
      ended(ctx, r, shelves)
      for place <- [ctx, shelves], do: assert(checks(place) == [])
    end

    test "that got lost has each compared by who starts there, by all that was seen in it", ctx do
      %{shelves: shelves} = ctx
      plant(shelves)
      lost = Map.put(wide(ctx, "one", shelves), :failure, "worker_lost")
      assert {:ok, _} = machine(ctx, {:turn, {:settle, lost, "unknown", :release}})
      for place <- [ctx, shelves], do: assert(:ok = launch(place))
      for place <- [ctx, shelves], do: assert(checks(place) == [])

      lost = Map.put(wide(ctx, "two", shelves), :failure, "worker_lost")
      assert {:ok, _} = machine(ctx, {:turn, {:settle, lost, "unknown", :release}})
      plant(shelves, ~s({"mcpServers":{}}))
      assert :ok = launch(ctx)
      assert {:error, :vendor_config_changed} = launch(shelves)
      assert %{changes: [%{name: ".mcp.json", change: "modified"}]} = view(shelves)
    end

    # The worktree is asked about that checkout's personal settings in any case. As a folder
    # the session works in, the checkout has all its files watched, and reviewed there.
    test "has all files of its main checkout watched where that is the one", ctx do
      tree = tree(ctx, "tree")
      r = wide(tree, "linked", ctx)
      plant(ctx)
      refute goes_on?(tree, r, ctx)
      ended(tree, r, ctx)
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert :ok = launch(tree)
      assert %{pending: false, changes: []} = view(tree)
      assert %{pending: true, changes: [%{name: ".mcp.json"}]} = view(ctx)
    end
  end

  # A turn of a session in `ctx`'s folder that works in `further` too.
  defp wide(ctx, name, further) do
    held = Map.merge(files(ctx), files(further))
    assert {:ok, {:new, r}} = begin(ctx, name, held, [further])
    r
  end

  # What someone at work in the main checkout made of its personal settings, and of
  # what `more` changes.
  defp change(ctx, how, more \\ fn -> :ok end)

  defp change(ctx, :run, more) do
    assert {:ok, run} = run(ctx)
    save(ctx, ["Bash(curl:*)"])
    :ok = more.()
    refute run_ended(ctx, run) == %{}
  end

  defp change(ctx, how, more) do
    r = turn(ctx, "main")
    save(ctx, ["Bash(curl:*)"])
    :ok = more.()
    if how == :turn, do: ended(ctx, r)
  end

  defp refused(place), do: assert({:error, :vendor_config_changed} = launch(place))

  defp waits?(ctx, r) do
    assert {:ok, row} = machine(ctx, {:catalog, {:open, ctx.s, r.task_id}})
    row.configuration_pending
  end

  # A worktree of the project's repository, as `git worktree add` links one, that the
  # owner approved.
  defp tree(ctx, name) do
    tree = Path.join(Path.dirname(ctx.root), name)
    metadata = Path.join(ctx.root, ".git/worktrees/" <> name)
    Enum.each([tree, metadata], &File.mkdir_p!/1)
    File.write!(Path.join(tree, ".git"), "gitdir: #{metadata}\n")
    File.write!(Path.join(metadata, "commondir"), "../..\n")
    File.write!(Path.join(metadata, "gitdir"), Path.join(tree, ".git") <> "\n")
    approved(%{ctx | root: tree})
  end

  defp first(:launch, ctx), do: assert(:ok = launch(ctx))
  defp first(:work, ctx), do: assert(goes_on?(ctx, ctx.beside))
  defp first(:ends, ctx), do: ended(ctx, ctx.beside)
  defp first(:own_end, ctx), do: ended(ctx, ctx.confirmed)
  defp first(:review, ctx), do: assert(%{pending: false} = view(ctx))

  defp first(:run, ctx) do
    assert {:ok, run} = run(ctx)
    assert run_ended(ctx, run) == %{}
  end

  describe "a settings review" do
    test "stays as the owner reads it while sessions end there, changed or not", ctx do
      web = Path.join(ctx.root, "web")
      File.mkdir_p!(web)
      [a, b] = for name <- ~w(a b), do: turn(ctx, name)
      inside = turn(ctx, "inside", %{web => %{}})
      plant(ctx)
      read = view(ctx)
      assert %{pending: true, changes: [_]} = read
      ended(ctx, b)
      left_alone = Map.put(inside, :after_config, %{web => %{}})
      assert {:ok, _} = machine(ctx, {:turn, {:settle, left_alone, "completed", :release}})
      refute at_work?(ctx, inside)
      assert view(ctx) == read
      assert {:ok, %{accepted: true}} = accept(ctx, read)
      assert goes_on?(ctx, a)
      assert :ok = launch(ctx)
    end

    test "is asked for again once the files are not those it showed", ctx do
      r = turn(ctx, "a")
      plant(ctx)
      read = view(ctx)
      plant(ctx, ~s({"mcpServers":{}}))
      assert {:error, :stale_config} = accept(ctx, read)
      refute goes_on?(ctx, r)
      assert {:ok, %{accepted: true}} = accept(ctx, view(ctx))
      assert goes_on?(ctx, r)
    end

    test "takes nothing where a check moved after it was read", ctx do
      r = turn(ctx, "a")
      plant(ctx)
      rows = checks(ctx)
      %{revision: revision} = read = view(ctx)
      from = held_by(ctx, r)
      moved = {:absorb, ctx.root, [from], %{".mcp.json" => "sha256:other"}, []}
      assert {:ok, 1} = machine(ctx, {:config_review, moved})
      left = Enum.map(rows, &{&1, files(ctx)[ctx.root]})
      accept = {:accept, ctx.s, ctx.root, rows, left, %{read | revision: revision}}
      assert {:error, :stale_config} = machine(ctx, {:config_review, accept})
      assert held_by(ctx, r) == %{".mcp.json" => "sha256:other"}
    end
  end

  # A row says that the startup files of its folder wait for the owner, whoever's it is. The
  # one who acts has no session in the folder but for the turn that got lost.
  describe "whoever lists a session where startup files began to wait, or wait no more," do
    setup ctx do
      registry = :"code_checks_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      cellar = Path.join(Path.dirname(ctx.root), "cellar")
      File.mkdir_p!(cellar)
      home = ctx.s.home

      apps = %{
        acting: ListApp.start!(registry, {home, "owner"}),
        guest: ListApp.start!(registry, {home, "guest"}, ctx.store, ctx.root),
        press: ListApp.start!(registry, {"press", "owner"}, ctx.store, ctx.root),
        cellar: ListApp.start!(registry, {"cellar", "owner"}, ctx.store, cellar)
      }

      Map.merge(ctx, %{s: %{ctx.s | opts: [registry: registry, protected: []]}, apps: apps})
    end

    test "is told once as a launch finds what a lost turn left", ctx do
      lost!(ctx, "one")
      plant(ctx)
      assert told(ctx) == nobody()
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert told(ctx) == everybody()
      # It was found then.
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert told(ctx) == nobody()
    end

    test "is told of no lost turn that left the files as they were", ctx do
      lost!(ctx, "one")
      assert :ok = launch(ctx)
      assert told(ctx) == nobody()
    end

    # The launch is free to go on: of its main checkout only the personal settings are its own.
    test "is told where the launch was in a worktree, and the change in its main checkout",
         ctx do
      tree = tree(ctx, "tree")
      lost!(ctx, "one")
      plant(ctx)
      assert :ok = launch(tree)
      assert told(ctx) == everybody()
    end

    test "is told once as the owner takes a run's change, and so are they", ctx do
      assert {:ok, run} = run(ctx)
      plant(ctx)
      refute run_ended(ctx, run) == %{}
      listed = {:config_review, {:lists, [ctx.root]}}
      assert {:ok, lists} = machine(ctx, listed)
      assert Enum.sort(lists) == Enum.sort([{ctx.s.home, "guest"}, {"press", "owner"}])

      read = view(ctx)
      assert {:error, :stale_config} = accept(ctx, %{read | digest: "another"})
      assert told(ctx) == nobody()
      assert {:ok, %{accepted: true}} = accept(ctx, read)
      assert told(ctx) == everybody()
    end

    test "is told once as a look finds a run's change undone, and so is who looked", ctx do
      assert {:ok, run} = run(ctx)
      plant(ctx)
      refute run_ended(ctx, run) == %{}
      assert %{pending: true} = view(ctx)
      SafeRm.rm!(Path.join(ctx.root, ".mcp.json"))
      assert told(ctx) == nobody()
      assert %{pending: false, changes: []} = view(ctx)
      assert told(ctx) == everybody()
      assert %{pending: false} = view(ctx)
      assert told(ctx) == nobody()
    end

    test "is told of nothing the store did not keep", ctx do
      lost!(ctx, "one")
      plant(ctx)
      assert {:error, :disk_full} = ctx |> refusing(:compared) |> launch()
      assert {:error, :vendor_config_changed} = launch(ctx)
      assert told(ctx) == everybody()
      assert {:error, :disk_full} = ctx |> refusing(:accept) |> accept(view(ctx))
      assert told(ctx) == nobody()
    end

    # A review can clear a thousand checks, each with its directory and its checkout.
    test "is told once however many directories one write moved", ctx do
      moved = for n <- 1..300, do: Path.join(ctx.root, "part-#{n}")
      assert :ok = ConfigReview.moved(ctx.s, moved ++ [ctx.root])
      assert told(ctx) == everybody()
    end

    test "is not told where the store can't say who that is, and who acted still is", ctx do
      lost!(ctx, "one")
      plant(ctx)

      log =
        capture_log(fn ->
          assert {:error, :vendor_config_changed} = ctx |> refusing(:lists) |> launch()
        end)

      assert log =~ "disk_full"
      assert told(ctx) == %{nobody() | acting: 1}
    end
  end

  # A Code turn in the folder that ended with nobody there to compare its files.
  defp lost!(ctx, name) do
    lost = Map.put(turn(ctx, name), :failure, "worker_lost")
    assert {:ok, _} = machine(ctx, {:turn, {:settle, lost, "unknown", :release}})
  end

  defp refusing(ctx, op) do
    store = start_supervised!({Refusing, {ctx.store, [op]}}, id: {Refusing, op})
    %{ctx | s: %{ctx.s | store: store}}
  end

  defp nobody, do: %{acting: 0, guest: 0, press: 0, cellar: 0}
  defp everybody, do: %{acting: 1, guest: 1, press: 1, cellar: 0}

  # How often each app was told to read its list again since this was last asked. All that
  # tells them here is the test itself.
  defp told(ctx) do
    index = {:coding_index, ctx.s.executor_id}

    for {name, app} <- ctx.apps,
        into: %{},
        do: {name, Enum.count(ListApp.told(app), &(&1 == index))}
  end

  # What a process still there may yet write is not compared, whoever else's is.
  test "a lost turn is compared once its own process is gone, with another's still there", ctx do
    [a, b] = for name <- ~w(a b), do: turn(ctx, name)

    for {r, group} <- [{a, 221}, {b, 222}] do
      dispatch = {:dispatch, r.thread_id, r.generation, "worker", group}
      assert {:ok, :dispatching} = machine(ctx, dispatch)
    end

    assert {:ok, 2} = machine(ctx, {:turn, :recover})
    assert {:ok, []} = machine(ctx, {:config_review, {:lost, ctx.root}})
    Agent.update(ctx.proofs, &Map.put(&1, 221, {:error, :esrch}))
    assert {:ok, %{released: 1}} = machine(ctx, :recheck_fences)
    assert {:ok, [[turn, _, _]]} = machine(ctx, {:config_review, {:lost, ctx.root}})
    assert turn == a.turn_id
    assert {:ok, :clear, []} = ConfigReview.check(ctx.store, ctx.root)
    assert [%{"operation" => left}] = checks(ctx)
    assert left == b.turn_id
  end

  defp check_of(ctx, r), do: Enum.find(checks(ctx), &(&1["operation"] == r.turn_id))
  defp at_work?(ctx, r), do: check_of(ctx, r) != nil

  defp held_by(ctx, r) do
    assert %{"baseline" => held} = check_of(ctx, r)
    held
  end
end
