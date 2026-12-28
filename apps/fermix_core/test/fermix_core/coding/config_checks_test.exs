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
  alias FermixTestSupport.SafeRm

  @rule "Bash(make check)"
  @local ".claude/settings.local.json"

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

    {:ok, %{folder_id: folder}} = Folders.folder(root, s, s.opts)
    source = Map.take(s, [:home, :owner])
    source = Map.merge(source, %{vendor: "claude", account_id: "account", generation: "profile"})
    listed = %{folder_id: folder, project_id: "project", cwd: root}
    ctx = %{store: store, repo: repo, root: root, folder: folder, s: s, proofs: proofs}
    {:ok, :active} = machine(ctx, {:catalog, {:activate, source}})
    {:ok, [_]} = machine(ctx, {:catalog, {:folders, source, [listed]}})
    {:ok, :approved} = machine(ctx, {:catalog, {:grant, source, folder, 1}})
    ctx
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)
  defp launch(ctx), do: ConfigReview.before_launch(ctx.s, ctx.root)

  defp files(ctx) do
    assert {:ok, files} = VendorConfig.project(ctx.root, ctx.root)
    files
  end

  # A Code turn at work in the folder, admitted on `held`.
  defp turn(ctx, name, held \\ nil) do
    held = held || files(ctx)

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
      roots: [ctx.root],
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

    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, claim}})
    r
  end

  # Whether the turn may go on: what it answers, steers and resumes by.
  defp goes_on?(ctx, r) do
    assert {:ok, held?} = ConfigReview.holds(ctx.store, ctx.root, r.turn_id, files(ctx))
    held?
  end

  # A turn's end, as its owner makes it: by what the check holds by now.
  defp ended(ctx, r) do
    _ = goes_on?(ctx, r)
    ended = Map.put(r, :after_config, files(ctx))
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

    place = Map.merge(%{root: ctx.root, cwd: ctx.root}, place)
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
        assert {:ok, true} = ConfigReview.holds(ctx.store, ctx.root, r.turn_id, files)
      end
    end

    test "is the main checkout's from a linked worktree", ctx do
      r = turn(ctx, "main")
      tree = Path.join(Path.dirname(ctx.root), "tree")
      metadata = Path.join(ctx.root, ".git/worktrees/tree")
      Enum.each([tree, metadata], &File.mkdir_p!/1)
      File.write!(Path.join(tree, ".git"), "gitdir: #{metadata}\n")
      File.write!(Path.join(metadata, "commondir"), "../..\n")
      File.write!(Path.join(metadata, "gitdir"), Path.join(tree, ".git") <> "\n")

      assert {:ok, 1} = always(ctx, %{root: tree, cwd: tree})
      save(ctx, [@rule])
      assert goes_on?(ctx, r)
      assert :ok = launch(ctx)
    end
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
      accept = {:accept, ctx.s, ctx.root, rows, files(ctx), %{read | revision: revision}}
      assert {:error, :stale_config} = machine(ctx, {:config_review, accept})
      assert held_by(ctx, r) == %{".mcp.json" => "sha256:other"}
    end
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
    assert {:ok, :clear, 1} = ConfigReview.check(ctx.store, ctx.root)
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
