defmodule FermixCore.Coding.OptionsTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCoding.Codex
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.ProgramOffers
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("code-options")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    work = Path.join(root, "project")
    File.mkdir_p!(Path.join(work, ".git"))
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    check = fn v, _ -> %{vendor: v, ready: true, account_id: "acct"} end
    active = :"options_active_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})

    opts = [
      active: active,
      store: store,
      agent_facts: agent_facts(),
      account_check: account_check(),
      inspect_agent: &agent/2,
      check: check,
      profile_mark: fn _ -> :fixture end,
      vendor_opts: for(k <- ~w(codex_home claude_config_dir system_root)a, do: {k, root}),
      home: Path.join(root, "private"),
      os_home: root,
      protected: []
    ]

    s = %{
      home: "h",
      owner: "main",
      store: store,
      opts: opts,
      executor_id: executor,
      binding_revision: 2
    }

    {:ok, f} = Folders.folder(work, s, opts)
    {:ok, [_]} = MachineStore.operation({:catalog, {:folders, s, [f]}}, server: store)

    {:ok, :approved} =
      MachineStore.operation({:catalog, {:grant, s, f.folder_id, 1}}, server: store)

    t =
      Map.merge(f, %{
        agent: "codex",
        native_id: nil,
        fingerprint: Protocol.digest(VendorConfig.fingerprint([f.root], f.cwd)),
        folder_revision: 2,
        extra_folders: nil,
        extras: []
      })

    req = %{"agent" => "codex", "folder_id" => f.folder_id}
    %{scope: s, task: t, req: req}
  end

  defp agent(%{agent: "claude"}, _) do
    {:ok,
     %{
       version: "2.1.348",
       binary: "/bin/cat",
       config: %{"mode" => "manual", "bash_sandbox" => nil},
       auto: true,
       default_model: "actual",
       models: [
         %{
           model: "alias",
           resolved: "actual",
           label: "Model A",
           efforts: ["medium"],
           default: true,
           overflow: false
         }
       ]
     }}
  end

  defp agent(%{agent: "antigravity"} = task, _) do
    said = %{version: "1.0.3", binary: "/bin/cat"}
    {:ok, Map.merge(said, ProgramOffers.facts(task[:offered]))}
  end

  defp agent(_, _) do
    {:ok,
     %{
       version: "0.177.4",
       binary: "/bin/cat",
       config: %{},
       default_model: "alpha",
       models: [
         %{
           model: "alpha",
           label: "Model A",
           efforts: ["medium", "high"],
           default: true,
           overflow: false
         }
       ]
     }}
  end

  test "an options read that first names a session's model tells the session list to read again",
       ctx do
    registry = :"options_index_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    s = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :registry, registry)}
    {:ok, _} = Registry.register(registry, {:index, s.home, s.owner}, :desktop)
    source = Map.merge(s, %{account_id: "acct", vendor: "codex", generation: "g1"})

    row = %{
      native_id: "native-1",
      title: "Sort the plums",
      cwd: ctx.task.cwd,
      root: ctx.task.root,
      agent: "codex",
      source: "cli",
      model: "alpha",
      holder: "idle",
      updated_at: 10,
      project_id: ctx.task.project_id,
      folder_id: ctx.task.folder_id,
      archived: false
    }

    assert {:ok, :active} =
             MachineStore.operation({:catalog, {:activate, source}}, server: s.store)

    page = {:catalog, {:page, source, [row], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: s.store)
    executor = s.executor_id

    assert {:ok, _view} = Options.describe(s, ctx.req)
    assert_received {:coding_index, ^executor}

    # The same names again change no row, so nothing reads the list again.
    assert {:ok, _view} = Options.describe(s, ctx.req)
    refute_received {:coding_index, _}
  end

  test "a session Fermix keeps loaded is described by the facts it was loaded with, not a new probe",
       ctx do
    active = ctx.scope.opts[:active]
    test = self()

    probe = fn task, opts ->
      send(test, :probed)
      agent(task, opts)
    end

    s = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :inspect_agent, probe)}
    t = Map.merge(ctx.task, %{task_id: "task-1", thread_id: "thread-1", native_id: "native-1"})
    stale = %{"policy_revision" => "elsewhere"}

    # No kept answer stands in for the CLI below: whether it was asked says
    # whether the loaded facts were taken.
    forget = fn -> :ok = AgentFacts.forget({s.home, s.owner, "codex"}, s.opts) end

    assert {:error, :stale_options} = Options.prepare(t, stale, s)
    assert_received :probed

    {:ok, host} = agent(t, [])
    {:ok, files} = VendorConfig.project(t.root, t.cwd)
    loaded = %{thread_id: "thread-1", agent: "codex", login: "acct", host: host}
    loaded = Map.put(loaded, :entered, Protocol.digest(files))
    key = {s.home, s.executor_id, s.owner, "task-1"}
    {:ok, _} = Registry.register(active, key, {:idle, loaded})
    forget.()
    assert {:error, :stale_options} = Options.prepare(t, stale, s)
    refute_received :probed

    # Another thread of the same task is not what was loaded.
    other = %{t | thread_id: "thread-2"}
    assert {:error, :stale_options} = Options.prepare(other, stale, s)
    assert_received :probed

    # The CLI signed in to another account since it loaded: the next Send loads afresh.
    other = fn v, _ -> %{vendor: v, ready: true, account_id: "other"} end
    switched = %{s | opts: Keyword.put(s.opts, :check, other)}
    assert {:error, :stale_options} = Options.prepare(t, stale, switched)
    assert_received :probed

    # Project settings changed since it loaded: the next Send loads afresh.
    forget.()

    {_, _} =
      Registry.update_value(active, key, fn _ -> {:idle, %{loaded | entered: "old"}} end)

    assert {:error, :stale_options} = Options.prepare(t, stale, s)
    assert_received :probed
  end

  test "Claude uses its own host-reported modes, keeps native permissions separate from the Bash sandbox, and never takes free-form flags",
       ctx do
    req = %{ctx.req | "agent" => "claude"}
    task = %{ctx.task | agent: "claude"}
    assert {:ok, view} = Options.describe(ctx.scope, req)

    assert Enum.map(view.permissions, & &1.values["mode"]) == [
             nil,
             "manual",
             "acceptEdits",
             "auto",
             "plan"
           ]

    choice = Enum.find(view.permissions, &(&1.values["mode"] == "auto"))

    selected =
      Map.merge(req, %{
        "policy_revision" => view.policy_revision,
        "permission_id" => choice.id,
        "model_id" => hd(view.models).id
      })

    assert {:ok, plan, _host, _login} = Options.prepare(task, selected, ctx.scope)
    assert plan.driver == "claude"
    assert "--session-id" in plan.argv
    assert "auto" in plan.argv and "stdio" in plan.argv
    refute "--resume" in plan.argv
    refute "--dangerously-skip-permissions" in plan.argv
    assert plan.expected_model == "actual"
    # Its driver carries the calls, so nothing of the engine's need be up.
    assert plan.session_tools
    assert Enum.any?(plan.argv, &(&1 =~ "message_session"))

    assert {:error, :invalid_permission} =
             Options.prepare(
               task,
               %{selected | "permission_id" => "bypassPermissions"},
               ctx.scope
             )
  end

  # A session that is a run's is a matter of its chat or its job alone. The same one has
  # both tools in its owner's own turn, by the driver or at the engine's listener.
  test "a run's turn has no tools to the owner's other sessions, and is told of none", ctx do
    registry = :"options_run_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    start_supervised!({SessionDoor, name: nil, registry: registry})

    served = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :registry, registry)}
    run = Map.put(served, :run, %{id: "hr_pear", lineage: "chat:main-1"})

    for agent <- ~w(claude codex) do
      task = %{ctx.task | agent: agent}
      assert {:ok, plan, _host, _login} = Options.unattended(task, %{}, run)
      assert {agent, plan.session_tools} == {agent, false}
      refute inspect(plan, limit: :infinity, printable_limit: :infinity) =~ "message_session"

      assert {:ok, view} = Options.describe(served, %{ctx.req | "agent" => agent})
      asked = %{"policy_revision" => view.policy_revision}
      asked = Map.put(asked, "permission_id", hd(view.permissions).id)
      assert {:ok, plan, _host, _login} = Options.prepare(task, asked, served)
      assert plan.session_tools
      assert inspect(plan, limit: :infinity, printable_limit: :infinity) =~ "message_session"
    end
  end

  # Settings that say nothing have a turn of Codex's ask its owner, who is not there, and its
  # menu has no other reviewer to choose then.
  test "a run's turn of Codex's has its requests reviewed by Codex itself", ctx do
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    refute Enum.any?(view.permissions, &(&1.values["reviewer"] == "auto_review"))

    run = Map.put(ctx.scope, :run, %{id: "hr_pear", lineage: "chat:main-1"})
    task = %{ctx.task | extra_folders: []}
    assert {:ok, plan, _host, _login} = Options.unattended(task, %{}, run)
    reviewed = %{"sandbox" => "workspace-write", "approval" => "on-request"}
    assert plan.permissions == Map.put(reviewed, "reviewer", "auto_review")

    spec = plan |> Jason.encode!() |> Jason.decode!()
    assert {:ok, s, _} = Codex.control(Codex.new(spec), %{"type" => "open", "native_id" => nil})
    hello = %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}
    assert {:ok, _, [_, {:write, %{"params" => opened}}]} = Codex.native(s, hello)
    assert %{"approvalsReviewer" => "auto_review", "approvalPolicy" => "on-request"} = opened
    assert opened["sandbox"] == "workspace-write"
  end

  test "an effort a run names alone is for the model its harness runs by itself", ctx do
    beta = %{model: "beta", label: "B", efforts: ["low"], default: false, overflow: false}

    with_default = fn own ->
      fn task, opts ->
        {:ok, %{models: [alpha]} = facts} = agent(task, opts)
        {:ok, %{facts | models: [%{alpha | default: own == "alpha"}, beta]}}
      end
    end

    asked = fn own, effort ->
      opts = Keyword.put(ctx.scope.opts, :inspect_agent, with_default.(own))
      opts = Keyword.put(opts, :agent_facts, agent_facts())
      run = Map.merge(ctx.scope, %{opts: opts, run: %{id: "hr_pear", lineage: "chat:main-1"}})
      Options.unattended(ctx.task, Options.named(nil, effort), run)
    end

    # That model goes unnamed, as it does where the run names no effort either.
    assert {:ok, %{model: nil, effort: "high"}, _, _} = asked.("alpha", "high")
    assert {:ok, %{model: nil, effort: nil}, _, _} = asked.("alpha", nil)
    assert asked.("alpha", "low") == {:error, :invalid_effort}
    assert asked.(nil, "high") == {:error, :invalid_effort}

    # A Send of an app names the model with it.
    alone = Map.put(Options.named(nil, "high"), "policy_revision", revision(ctx))
    assert Options.prepare(ctx.task, alone, ctx.scope) == {:error, :invalid_effort}
  end

  defp revision(ctx) do
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    view.policy_revision
  end

  # What the owner's settings say holds, and is no permission on a model that has none of it.
  test "a run's turn is refused on a model its settings let do nothing alone", ctx do
    inspected = fn task, opts ->
      {:ok, facts} = agent(task, opts)
      plain = %{hd(facts.models) | model: "plain", resolved: "plain", default: false}
      models = [Map.put(hd(facts.models), :auto, true), Map.put(plain, :auto, false)]
      {:ok, %{facts | config: %{"mode" => "auto", "set_mode" => "auto"}, models: models}}
    end

    opts = Keyword.put(ctx.scope.opts, :inspect_agent, inspected)
    run = Map.merge(ctx.scope, %{opts: opts, run: %{id: "hr_pear", lineage: "chat:main-1"}})
    task = %{ctx.task | agent: "claude"}
    assert {:ok, %{permissions: set}, _, _} = Options.unattended(task, %{}, run)
    assert set == %{}
    plain = Options.named("plain", nil)
    assert Options.unattended(task, plain, run) == {:error, :unattended_not_allowed}
  end

  # The driver goes by the paths alone, and has no way to run a turn that is given no list.
  test "a turn of Codex's is given the paths of its session's further folders", ctx do
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    req = Map.put(ctx.req, "policy_revision", view.policy_revision)

    for folders <- [[], ["/shelves", "/labels"]] do
      extras = Enum.map(folders, &%{folder_id: "of " <> &1, cwd: &1})
      task = %{ctx.task | extra_folders: Enum.map(extras, & &1.folder_id), extras: extras}
      assert {:ok, plan, _host, _login} = Options.prepare(task, req, ctx.scope)
      spec = plan |> Jason.encode!() |> Jason.decode!()
      assert {:ok, s, _} = Codex.control(Codex.new(spec), %{"type" => "open", "native_id" => nil})
      hello = %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}
      assert {:ok, _, [_, {:write, %{"params" => opened}}]} = Codex.native(s, hello)
      assert opened["runtimeWorkspaceRoots"] == [task.cwd | folders]
    end
  end

  test "one model handle cannot be reused for a different task revision", ctx do
    assert {:ok, v} = Options.describe(ctx.scope, ctx.req)

    req =
      Map.merge(ctx.req, %{"policy_revision" => v.policy_revision, "model_id" => hd(v.models).id})

    assert {:error, :stale_options} =
             Options.prepare(Map.put(ctx.task, :revision, 3), req, ctx.scope)
  end

  test "managed access and approvals restrict valid bundles and expose only safe fields", ctx do
    config = %{
      "sandbox_mode" => "read-only",
      "approval_policy" => "on-request",
      "approvals_reviewer" => "user",
      "sandbox_workspace_write" => %{"network_access" => false},
      "ignored" => "unpublished"
    }

    policy = %{
      "allowedApprovalPolicies" => ["on-request"],
      "allowedSandboxModes" => ["read-only"]
    }

    current = adjusted(ctx.scope, %{config: config, requirements: policy})
    assert {:ok, v} = Options.describe(current, ctx.req)

    assert v.binding.folder_id == ctx.req["folder_id"] and
             not Map.has_key?(v.binding, :account_id)

    assert v.host["sandbox"] == "read-only"
    assert v.effective == nil
    refute inspect(v) =~ "unpublished"
    assert Enum.map(v.permission_fields, & &1.id) == ~w(sandbox approval reviewer network)
    restricted = hd(v.permission_fields)
    assert restricted.label == "Access" and not restricted.editable
    assert restricted.reason == "managed_policy"
    assert restricted.reported == "read-only"
    assert restricted.effective == nil
    refute Enum.any?(v.permissions, &(&1.values["sandbox"] == "workspace-write"))
    assert Enum.all?(v.permissions, &is_binary(&1.label))
    assert hd(v.permissions).label == "Use host settings"

    locked =
      adjusted(ctx.scope, %{
        config: config,
        requirements: %{policy | "allowedApprovalPolicies" => ["never"]}
      })

    assert {:ok, blocked} = Options.describe(locked, ctx.req)
    assert blocked.permissions == []
    assert blocked.policy_revision != v.policy_revision

    assert {:error, :permission_required} =
             Options.prepare(ctx.task, %{"policy_revision" => blocked.policy_revision}, locked)
  end

  test "a broader host default cannot silently apply and a saved override must still be offered",
       ctx do
    cfg = %{"sandbox_mode" => "danger-full-access", "approval_policy" => "never"}
    s = adjusted(ctx.scope, %{config: cfg})
    assert {:ok, v} = Options.describe(s, ctx.req)
    assert v.host["sandbox"] == "danger-full-access"
    refute Enum.any?(v.permissions, &(&1.values == %{}))

    assert {:error, :permission_required} =
             Options.prepare(ctx.task, %{"policy_revision" => v.policy_revision}, s)

    choice = Enum.find(v.permissions, &(&1.values["sandbox"] == "workspace-write"))

    save =
      Map.merge(ctx.req, %{
        "policy_revision" => v.policy_revision,
        "permission_id" => choice.id,
        "expected_rev" => 0
      })

    assert {:ok, _} = Options.save(s, save)
    current = adjusted(ctx.scope, %{requirements: %{"allowedSandboxModes" => ["read-only"]}})
    assert {:ok, preview} = Options.describe(current, ctx.req)

    assert preview.selected["sandbox"] == "workspace-write" and
             preview.selected_permission_id == nil

    assert {:error, :permission_required} =
             Options.prepare(ctx.task, %{"policy_revision" => preview.policy_revision}, current)
  end

  test "Claude Auto must be supported by the chosen model and cannot be inferred from another one",
       ctx do
    {:ok, host} = agent(%{agent: "claude"}, [])
    [m] = host.models
    other = m |> Map.merge(%{model: "limited", label: "Limited", default: false, auto: false})
    s = adjusted(ctx.scope, %{models: [Map.put(m, :auto, true), other]})
    req = %{ctx.req | "agent" => "claude"}
    assert {:ok, view} = Options.describe(s, req)

    assert [
             %{id: "mode", reported: "manual"},
             %{id: "bash_sandbox", editable: false, reported: nil}
           ] =
             view.permission_fields

    auto = Enum.find(view.permissions, &(&1.values["mode"] == "auto"))
    model = List.last(view.models)
    refute auto.id in model.permission_ids

    send = %{
      "policy_revision" => view.policy_revision,
      "permission_id" => auto.id,
      "model_id" => model.id
    }

    assert {:error, :permission_unavailable} =
             Options.prepare(%{ctx.task | agent: "claude"}, send, s)
  end

  defp adjusted(scope, fields) do
    inspect_agent = fn task, opts ->
      {:ok, host} = agent(task, opts)
      {:ok, Map.merge(host, fields)}
    end

    said = [inspect_agent: inspect_agent, agent_facts: agent_facts()]
    %{scope | opts: Keyword.merge(scope.opts, said)}
  end

  # What a CLI said is kept by its own process: a CLI that says something
  # else here is another computer's.
  defp agent_facts, do: start_supervised!({AgentFacts, name: nil}, id: make_ref())

  test "a large native model catalog pages by revision, even across non-ASCII names", ctx do
    rows =
      for n <- 1..120,
          do: %{
            model: "model-#{n}",
            label: String.duplicate("🌐", 120),
            default: n == 1,
            overflow: false,
            efforts: ~w(low medium high xhigh)
          }

    target = adjusted(ctx.scope, %{models: rows})
    target = planned(target, [week(%{label: "Model", names: ["model-120"]}, 41, :ok)])
    first = ctx.req
    # The plan is read behind the first look, and every page has it from then on.
    assert {:ok, _menu} = Options.describe(target, first)
    assert_receive {:coding_usage, _, "codex", %{limits: [_]}}
    assert {:ok, %{next_cursor: after_first} = one} = Options.describe(target, first)
    assert is_binary(after_first)
    assert byte_size(Jason.encode!(one)) < 32_000

    assert {:error, :stale_page} =
             Options.describe(ctx.scope, Map.put(first, "cursor", after_first))

    {keys, nil} =
      Enum.reduce_while(1..12, {[], nil}, fn _, {ids, cursor} ->
        assert {:ok, v} = Options.describe(target, Map.put(first, "cursor", cursor))
        assert v.policy_revision == one.policy_revision
        assert v.usage == one.usage
        assert byte_size(Jason.encode!(v)) < 32_000

        {if(v.next_cursor, do: :cont, else: :halt),
         {ids ++ Enum.map(v.models, & &1.id), v.next_cursor}}
      end)

    assert length(Enum.uniq(keys)) == 120
    # A limit names its model's row, whichever page that is on.
    assert [%{model_ids: [named]}] = one.usage.limits
    assert named == List.last(keys)

    send =
      Map.merge(first, %{"model_id" => List.last(keys), "policy_revision" => one.policy_revision})

    assert {:ok, %{model: "model-120"}, _host, _login} = Options.prepare(ctx.task, send, target)
  end

  test "an unknown native session policy requires a deliberate choice", ctx do
    catalog = fn op -> MachineStore.operation({:catalog, op}, server: ctx.scope.store) end
    source = Map.merge(ctx.scope, %{vendor: "codex", account_id: "acct", generation: "profile"})

    observed =
      Map.merge(ctx.task, %{native_id: "foreign", source: "cli", holder: "idle", updated_at: 10})

    assert {:ok, :active} = catalog.({:activate, source})
    assert {:ok, 1} = catalog.({:page, source, [observed], nil, :complete})
    assert {:ok, %{rows: [row]}} = catalog.({:list, source, %{}})
    assert {:ok, t} = catalog.({:open, source, row.task_id})
    req = Map.put(ctx.req, "task_id", row.task_id)

    assert {:ok, %{source: "session", selected_permission_id: nil} = view} =
             Options.describe(ctx.scope, req)

    attrs = %{"policy_revision" => view.policy_revision}
    assert {:error, :permission_required} = Options.prepare(t, attrs, ctx.scope)

    asked = Map.put(attrs, "permission_id", hd(view.permissions).id)
    assert {:ok, plan, _host, _login} = Options.prepare(t, asked, ctx.scope)
    assert plan.driver == "codex"
    # Codex reaches the owner's other sessions at a listener of the engine's:
    # while none is up it is neither given the tools nor told of them.
    assert plan.session_tools == false
    refute plan[:note] && plan.note =~ "message_session"
    registry = :"options_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    start_supervised!({SessionDoor, name: nil, registry: registry})
    served = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :registry, registry)}
    assert {:ok, plan, _host, _login} = Options.prepare(t, asked, served)
    assert plan.session_tools
    assert plan.note =~ "message_session"
  end

  test "a session Fermix has not run yet starts on what its terminal ran it with", ctx do
    s = terminal(ctx.scope)
    {req, t, file} = terminal_ran(ctx, s, "claude", "auto")
    assert {:ok, %{source: "session", effective: nil} = view} = Options.describe(s, req)
    assert %{label: "Auto", id: auto} = selected_choice(view)

    # An app sends the choice it shows, and one that names none runs it too.
    for named <- [%{}, %{"permission_id" => auto}] do
      send = Map.put(named, "policy_revision", view.policy_revision)
      assert {:ok, %{argv: argv}, _host, _login} = Options.prepare(t, send, s)

      assert ["--permission-mode", "auto" | _] =
               Enum.drop_while(argv, &(&1 != "--permission-mode"))
    end

    # What the terminal runs with since then is another choice than the one shown.
    File.write!(file, session_rows("claude", t.native_id, t.cwd, "plan"), [:append])
    shown = %{"policy_revision" => view.policy_revision, "permission_id" => auto}
    assert {:error, :stale_options} = Options.prepare(t, shown, s)
    assert {:ok, view} = Options.describe(s, req)
    assert selected_choice(view).label == "Plan"
  end

  test "a Codex session starts on its terminal's access and reviewer, and so does a fork", ctx do
    s = terminal(ctx.scope)
    {req, t, _file} = terminal_ran(ctx, s, "codex", {"workspace-write", "on-request"})
    assert {:ok, view} = Options.describe(s, req)
    assert selected_choice(view).label == "Workspace write · You"

    fork = Map.merge(t, %{task_id: "fork", native_id: nil, fork_of: t.native_id})
    send = %{"policy_revision" => view.policy_revision}
    assert {:ok, %{driver: "codex"}, _host, _login} = Options.prepare(fork, send, s)
  end

  # The network comes from the owner's Codex settings, never from the choice, so
  # a choice of the same name can give a session more than its terminal did.
  test "a Codex session is never started on a network its terminal did not have", ctx do
    s = terminal(ctx.scope)
    settings = &adjusted(s, %{config: %{"sandbox_workspace_write" => %{"network_access" => &1}}})

    starts_on = fn s, ran ->
      {req, _t, _file} = terminal_ran(ctx, s, "codex", ran)
      assert {:ok, view} = Options.describe(s, req)
      if choice = selected_choice(view), do: choice.label
    end

    for unlike <- [%{network_access: false}, %{}] do
      ran = {"workspace-write", "on-request", unlike}
      assert starts_on.(settings.(true), ran) == nil
      assert starts_on.(settings.(false), ran) == "Workspace write · You"
    end

    ran = {"workspace-write", "on-request", %{network_access: true}}
    assert starts_on.(settings.(true), ran) == "Workspace write · You"
    assert starts_on.(settings.(false), ran) == "Workspace write · You"
    # Read-only never has it, whatever the settings say of a workspace.
    assert starts_on.(settings.(true), {"read-only", "on-request", %{}}) == "Read-only · You"
  end

  test "what a terminal ran a session with that Code does not offer is the owner's to choose",
       ctx do
    s = terminal(ctx.scope)

    for {agent, ran} <- [
          {"claude", "bypassPermissions"},
          {"claude", "dontAsk"},
          {"codex", {"danger-full-access", "never"}},
          {"codex", {"workspace-write", "never"}}
        ] do
      {req, t, _file} = terminal_ran(ctx, s, agent, ran)

      assert {:ok, %{selected_permission_id: nil, selected: nil} = view} =
               Options.describe(s, req)

      refute inspect(view) =~ "ypass"
      send = %{"policy_revision" => view.policy_revision}
      assert {:error, :permission_required} = Options.prepare(t, send, s)
    end
  end

  test "a Codex with a plan mode offers every set in Default and in Plan", ctx do
    s = adjusted(ctx.scope, %{plan_mode: true})
    assert {:ok, view} = Options.describe(s, ctx.req)
    assert [mode | rest] = view.permission_fields
    assert %{id: "mode", label: "Mode", editable: true, reason: nil, reported: nil} = mode
    assert Enum.map(rest, & &1.id) == ~w(sandbox approval reviewer network)

    # The owner's own settings name no mode, and come first as before.
    assert [%{values: none} | sets] = view.permissions
    assert none == %{}
    {default, plan} = Enum.split_with(sets, &(&1.values["mode"] == "default"))
    assert Enum.all?(plan, &(&1.values["mode"] == "plan"))
    assert sets == default ++ plan
    without = fn rows -> Enum.map(rows, &Map.delete(&1.values, "mode")) end
    assert without.(default) == without.(plan)
    assert Enum.map(plan, & &1.label) == Enum.map(default, &("Plan · " <> &1.label))
    assert "Workspace write · You" in Enum.map(default, & &1.label)

    # An app fills the parts its owner left open from the first that fits.
    order = Enum.map(view.permissions, & &1.id)
    for %{permission_ids: ids} <- view.models, do: assert(ids == Enum.filter(order, &(&1 in ids)))

    for field <- view.permission_fields,
        %{permission_ids: ids} <- field.choices,
        do: assert(ids == Enum.filter(order, &(&1 in ids)))

    reviewed = adjusted(ctx.scope, %{config: %{"approvals_reviewer" => "auto_review"}})
    assert {:ok, %{permissions: [_settings | sets]}} = Options.describe(reviewed, ctx.req)
    assert ["user", "auto_review" | _] = Enum.map(sets, & &1.values["reviewer"])

    # One that has none is offered as it was.
    for facts <- [%{plan_mode: false}, %{}] do
      assert {:ok, before} = Options.describe(adjusted(ctx.scope, facts), ctx.req)
      assert Enum.map(before.permission_fields, & &1.id) == Enum.map(rest, & &1.id)
      assert Enum.map(before.permissions, & &1.values) == [%{} | without.(default)]
    end
  end

  test "Codex is told whether to name a mode, and the mode that was chosen", ctx do
    s = adjusted(ctx.scope, %{plan_mode: true})
    assert {:ok, view} = Options.describe(s, ctx.req)

    sent = fn view, s, choice ->
      send = %{"policy_revision" => view.policy_revision, "permission_id" => choice.id}
      assert {:ok, spec, _host, _login} = Options.prepare(ctx.task, send, s)
      {spec.plan_mode, spec.permissions["mode"]}
    end

    picked = fn view, label -> Enum.find(view.permissions, &(&1.label == label)) end
    assert sent.(view, s, picked.(view, "Plan · Read-only · You")) == {true, "plan"}
    assert sent.(view, s, picked.(view, "Read-only · You")) == {true, "default"}
    assert sent.(view, s, hd(view.permissions)) == {true, nil}

    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    assert sent.(view, ctx.scope, picked.(view, "Read-only · You")) == {false, nil}
  end

  # A Codex that is updated to one with modes changes none of its owner's choices.
  test "a set kept from before Codex had a plan mode goes on in Default", ctx do
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    choice = Enum.find(view.permissions, &(&1.label == "Workspace write · You"))
    revision = %{"policy_revision" => view.policy_revision, "expected_rev" => 0}
    save = ctx.req |> Map.merge(revision) |> Map.put("permission_id", choice.id)
    assert {:ok, _} = Options.save(ctx.scope, save)

    s = adjusted(ctx.scope, %{plan_mode: true})
    assert {:ok, %{source: "preference"} = view} = Options.describe(s, ctx.req)
    assert %{label: "Workspace write · You", values: values} = selected_choice(view)
    assert values["mode"] == "default" and view.selected == values

    # And so does a session that ran on it.
    s = terminal(s)
    {req, t, _file} = terminal_ran(ctx, s, "codex", {"read-only", "on-request"})
    ran_with(s, t.task_id, choice.values)
    assert {:ok, %{source: "session"} = view} = Options.describe(s, req)
    assert selected_choice(view).values == values

    # What is offered no more is the owner's to choose, as it was.
    policy = %{"allowedSandboxModes" => ["read-only"]}
    narrow = adjusted(s, %{plan_mode: true, requirements: policy})
    assert {:ok, view} = Options.describe(narrow, req)
    assert selected_choice(view) == nil and view.selected["sandbox"] == "workspace-write"
  end

  # An older Codex put back does in every turn what Default is, and cannot plan.
  test "a set kept from a Codex with a plan mode goes on in one without it, but for Plan", ctx do
    with_modes = terminal(adjusted(ctx.scope, %{plan_mode: true}))
    without = terminal(ctx.scope)
    assert {:ok, view} = Options.describe(with_modes, ctx.req)
    chosen = fn label -> Enum.find(view.permissions, &(&1.label == label)).values end

    label = fn t, req ->
      assert {:ok, view} = Options.describe(without, req)
      choice = selected_choice(view)
      {choice && choice.label, is_map(t) and is_map_key(view.selected || %{}, "mode")}
    end

    {req, t, _file} = terminal_ran(ctx, with_modes, "codex", {"read-only", "on-request"})
    ran_with(with_modes, t.task_id, chosen.("Workspace write · You"))
    assert label.(t, req) == {"Workspace write · You", false}
    ran_with(with_modes, t.task_id, chosen.("Plan · Workspace write · You"))
    assert label.(t, req) == {nil, true}

    # So is one that a terminal ran.
    for {mode, found} <- [{"default", "Workspace write · You"}, {"plan", nil}] do
      ran = {"workspace-write", "on-request", mode}
      {req, t, _file} = terminal_ran(ctx, with_modes, "codex", ran)
      assert {^found, false} = label.(t, req)
    end
  end

  test "a Codex session goes on in the mode its terminal ran it in", ctx do
    s = terminal(adjusted(ctx.scope, %{plan_mode: true}))

    starts_on = fn s, mode ->
      {req, _t, _file} = terminal_ran(ctx, s, "codex", {"workspace-write", "on-request", mode})
      assert {:ok, view} = Options.describe(s, req)
      if choice = selected_choice(view), do: choice.label
    end

    assert starts_on.(s, "plan") == "Plan · Workspace write · You"
    assert starts_on.(s, "default") == "Workspace write · You"
    # One that said no mode ran in the only one there was.
    assert starts_on.(s, %{}) == "Workspace write · You"
    # One Fermix does not know is none it offers.
    assert starts_on.(s, "of a later Codex") == nil
  end

  test "once Fermix ran a session, what the owner chose there stands", ctx do
    s = terminal(ctx.scope)
    {req, t, _file} = terminal_ran(ctx, s, "claude", "auto")
    ran_with(s, t.task_id, %{"mode" => "manual", "bash_sandbox" => nil})
    assert {:ok, view} = Options.describe(s, req)
    assert selected_choice(view).label == "Manual"
  end

  # The owner has yet to send anything from here, so no other session may
  # start a turn there on what the terminal had.
  test "a message from another session never runs on what a terminal ran with", ctx do
    s = terminal(ctx.scope)
    {_req, t, _file} = terminal_ran(ctx, s, "claude", "auto")
    assert {:error, :permission_required} = Options.keep(t, s)
    ran_with(s, t.task_id, %{"mode" => "manual"})
    {:ok, t} = MachineStore.operation({:catalog, {:open, s, t.task_id}}, server: s.store)
    t = Map.put(t, :folder_revision, ctx.task.folder_revision)
    assert {:ok, %{driver: "claude"}, _host, _login} = Options.keep(t, s)
  end

  defp selected_choice(view),
    do: Enum.find(view.permissions, &(&1.id == view.selected_permission_id))

  # Each agent's own folder, where its sessions' files are.
  defp terminal(s) do
    home = s.opts[:os_home]
    vendor = [codex_home: Path.join(home, "codex"), claude_config_dir: Path.join(home, "claude")]
    vendor = Keyword.merge(s.opts[:vendor_opts], vendor)
    %{s | opts: Keyword.put(s.opts, :vendor_opts, vendor)}
  end

  # A session of `agent` which a terminal ran with `ran`, and Fermix never:
  # the request for its options, the session and its file.
  defp terminal_ran(ctx, s, agent, ran) do
    id = "0b5c6a2e-4d8f-4a1b-9c3d-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    file = session_file(s, agent, id)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, session_rows(agent, id, ctx.task.cwd, ran))
    catalog = fn op -> MachineStore.operation({:catalog, op}, server: s.store) end
    source = Map.merge(s, %{vendor: agent, account_id: "acct", generation: "profile"})

    seen = %{
      agent: agent,
      native_id: id,
      title: id,
      source: "cli",
      holder: "idle",
      updated_at: 10
    }

    seen = Map.put(seen, :source_path, file)
    assert {:ok, _} = catalog.({:activate, source})
    assert {:ok, 1} = catalog.({:page, source, [Map.merge(ctx.task, seen)], nil, :complete})
    assert {:ok, %{rows: rows}} = catalog.({:list, source, %{}})
    %{task_id: task_id} = Enum.find(rows, &(&1.title == id))
    assert {:ok, %{effective: nil} = task} = catalog.({:open, source, task_id})
    req = Map.merge(ctx.req, %{"agent" => agent, "task_id" => task_id})
    {req, Map.put(task, :folder_revision, ctx.task.folder_revision), file}
  end

  defp session_file(s, "claude", id),
    do: Path.join(s.opts[:vendor_opts][:claude_config_dir], "projects/work/#{id}.jsonl")

  defp session_file(s, "codex", id),
    do: Path.join(s.opts[:vendor_opts][:codex_home], "sessions/2031/05/14/rollout-#{id}.jsonl")

  defp session_rows("claude", id, cwd, mode) do
    row = %{type: "user", sessionId: id, cwd: cwd, uuid: "u1", permissionMode: mode}
    Jason.encode!(Map.put(row, :message, %{content: "Go"})) <> "\n"
  end

  # Codex names a record's type before what it holds, which no map keeps.
  defp session_rows("codex", id, cwd, {access, approval}),
    do: session_rows("codex", id, cwd, {access, approval, %{}})

  defp session_rows("codex", id, cwd, {access, approval, more}) when is_map(more),
    do: codex_rows(id, cwd, {access, approval, more}, %{})

  defp session_rows("codex", id, cwd, {access, approval, mode}),
    do: codex_rows(id, cwd, {access, approval, %{}}, %{collaboration_mode_kind: mode})

  defp codex_rows(_id, cwd, {access, approval, more}, start) do
    began = Map.merge(%{type: "task_started", turn_id: "t1"}, start)
    context = %{turn_id: "t1", cwd: cwd, approval_policy: approval, approvals_reviewer: "user"}
    context = Map.put(context, :sandbox_policy, Map.put(more, :type, access))

    for {type, held} <- [{"event_msg", began}, {"turn_context", context}],
        do: ~s({"type":"#{type}","payload":#{Jason.encode!(held)}}\n)
  end

  # What Fermix last ran session `task_id` with, as its turn there confirmed.
  defp ran_with(s, task_id, effective) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(s.store).path, mode: :readwrite)
    said = Jason.encode!(effective)

    :ok =
      Sqlite3.execute(
        conn,
        "UPDATE coding_threads SET effective='#{said}' WHERE task_id='#{task_id}'"
      )

    :ok = Sqlite3.close(conn)
  end

  test "a session another app holds offers its choices for a fork, which keeps them", ctx do
    catalog = fn op -> MachineStore.operation({:catalog, op}, server: ctx.scope.store) end
    source = Map.merge(ctx.scope, %{vendor: "codex", account_id: "acct", generation: "profile"})

    held =
      Map.merge(ctx.task, %{native_id: "held", source: "cli", holder: "external", updated_at: 10})

    assert {:ok, :active} = catalog.({:activate, source})
    assert {:ok, 1} = catalog.({:page, source, [held], nil, :complete})
    assert {:ok, %{rows: [row]}} = catalog.({:list, source, %{}})
    assert {:ok, t} = catalog.({:open, source, row.task_id})
    assert {:ok, view} = Options.describe(ctx.scope, Map.put(ctx.req, "task_id", row.task_id))
    assert view.source == "session"

    fork = Map.merge(t, %{task_id: "fork", native_id: nil, fork_of: "held"})

    attrs = %{
      "policy_revision" => view.policy_revision,
      "permission_id" => hd(view.permissions).id
    }

    assert {:ok, %{driver: "codex"}, _host, _login} = Options.prepare(fork, attrs, ctx.scope)
  end

  test "a saved permission is a local preference and never a CLI configuration edit",
       ctx do
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    assert view.preference_revision == 0 and view.source == "host"

    choice =
      Enum.find(
        view.permissions,
        &(&1.values["sandbox"] == "read-only" and &1.values["reviewer"] == "user")
      )

    assert choice
    assert Enum.all?(view.permissions, &(&1.values["sandbox"] != "danger-full-access"))

    save =
      Map.merge(ctx.req, %{
        "expected_rev" => 0,
        "permission_id" => choice.id,
        "policy_revision" => view.policy_revision
      })

    assert {:ok, %{revision: 1}} = Options.save(ctx.scope, save)
    assert {:ok, next} = Options.describe(ctx.scope, ctx.req)
    assert next.source == "preference"
    assert next.selected["sandbox"] == "read-only"
    assert {:error, :stale_options} = Options.prepare(ctx.task, save, ctx.scope)
    refute File.exists?(Path.join(ctx.task.cwd, ".codex"))
  end

  test "after the CLI signs in to another account, options read and the saved permission holds",
       ctx do
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    choice = Enum.find(view.permissions, &(&1.values["sandbox"] == "read-only"))

    save =
      Map.merge(ctx.req, %{
        "expected_rev" => 0,
        "permission_id" => choice.id,
        "policy_revision" => view.policy_revision
      })

    assert {:ok, %{revision: 1}} = Options.save(ctx.scope, save)
    other = fn v, _ -> %{vendor: v, ready: true, account_id: "other"} end
    switched = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :check, other)}
    assert {:ok, next} = Options.describe(switched, ctx.req)
    assert next.source == "preference" and next.preference_revision == 1
    assert next.selected["sandbox"] == "read-only"
    refute Map.has_key?(next.binding, :account_id)
  end

  # Claude Code keeps its macOS login in the keychain, so a switch there
  # changes no file the Index watches: the check every options read and Send
  # already makes is what moves the sign-in alert.
  test "the sign-in check an options read makes moves the alert to the account signed in now",
       ctx do
    s = Map.put(ctx.scope, :vendor, "codex")
    login = fn info -> MachineStore.operation({:catalog, {:login, s, info}}, server: s.store) end

    kinds = fn ->
      {:ok, events} = MachineStore.operation({:journal, {:pending, "h"}}, server: s.store)
      Enum.map(events, & &1.kind)
    end

    assert {:ok, :recorded} = login.(%{ready: true, account_id: "acct"})
    assert {:ok, :recorded} = login.(%{ready: false, state: :signed_out})
    assert kinds.() == ["login"]

    other = fn v, _ -> %{vendor: v, ready: true, account_id: "other"} end
    switched = %{s | opts: Keyword.put(s.opts, :check, other)}
    assert {:ok, _view} = Options.describe(switched, ctx.req)
    assert kinds.() == ["login", "login_cleared"]

    out = fn v, _ -> %{vendor: v, ready: false, state: :signed_out} end
    signed_out = %{s | opts: Keyword.put(s.opts, :check, out)}
    assert {:error, :signed_out} = Options.describe(signed_out, ctx.req)
    assert kinds.() == ["login", "login_cleared", "login"]
  end

  # The scope with a Codex sign-in file whose mark is the first value kept in
  # `sign_in`, and the account its check answers the second.
  defp keeping(s, home) do
    sign_in = start_supervised!({Agent, fn -> {1, "acct"} end}, id: :sign_in)
    test = self()

    check = fn vendor, _ ->
      send(test, {:asked, vendor})
      %{vendor: vendor, ready: true, account_id: Agent.get(sign_in, &elem(&1, 1))}
    end

    more = [
      account_check: account_check(),
      check: check,
      profile_mark: fn _ -> {{1}, {Agent.get(sign_in, &elem(&1, 0))}, :file} end,
      vendor_opts: [codex_home: Path.join(home, "codex-state")]
    ]

    {%{s | opts: Keyword.merge(s.opts, more)}, sign_in}
  end

  # The owner of the sign-ins, whose checks behind a view end with the test.
  defp account_check do
    tasks = start_supervised!(Task.Supervisor, id: make_ref())
    start_supervised!({AccountCheck, name: nil, task_supervisor: tasks}, id: make_ref())
  end

  # Every check left behind a view has ended, and what it found is taken in.
  defp checked_behind(s) do
    %{task_supervisor: tasks} = :sys.get_state(s.opts[:account_check])

    for check <- Task.Supervisor.children(tasks) do
      ref = Process.monitor(check)
      assert_receive {:DOWN, ^ref, :process, ^check, _}, 20_000
    end

    assert :sys.get_state(s.opts[:account_check]).checks == %{}
  end

  # Codex asks OpenAI for its account over the network, which can take many
  # seconds: nothing an owner waits on asks again while the sign-in stands.
  test "options and a Send ask Codex for its account once per sign-in", ctx do
    {s, sign_in} = keeping(ctx.scope, ctx.scope.opts[:os_home])
    assert {:ok, view} = Options.describe(s, ctx.req)
    assert_received {:asked, "codex"}

    choice = %{
      "policy_revision" => view.policy_revision,
      "permission_id" => hd(view.permissions).id
    }

    assert {:ok, _, _, "acct"} = Options.prepare(ctx.task, choice, s)
    refute_received {:asked, _}

    Agent.update(sign_in, fn _ -> {2, "other"} end)
    assert {:ok, _, _, "other"} = Options.prepare(ctx.task, choice, s)
    assert_received {:asked, "codex"}
  end

  # The scope of an account with a plan, whose harness answers `limits` of it, for an app that
  # draws that.
  defp planned(s, limits) do
    registry = :"options_usage_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, s.home, s.owner}, :desktop)
    test = self()

    more = [
      draws_usage: true,
      registry: registry,
      usage_check: start_supervised!({UsageCheck, name: nil, now: fn -> 1_900_000_000 end}),
      ask_usage: fn vendor, _ -> send(test, {:usage_asked, vendor}) && {:ok, limits} end,
      check: fn v, _ ->
        %{vendor: v, ready: true, state: :ready, billing: :subscription, account_id: "acct"}
      end
    ]

    %{s | opts: Keyword.merge(s.opts, more)}
  end

  defp week(model, used, mark),
    do: %{minutes: 10_080, model: model, used: used, opens_at: 1_900_300_000, mark: mark}

  # Claude Code's rows go by an alias and by the model it resolves to.
  test "what is left of the plan comes with the choices, and names the rows a limit counts for",
       ctx do
    s =
      planned(ctx.scope, [
        week(nil, 41, :ok),
        week(%{label: "Meadow", names: ["actual"]}, 78, :close),
        week(%{label: "Meadow", names: ["alias", "another"]}, 79, :close),
        week(%{label: "Fern", names: ["another"]}, 90, :close),
        week(%{label: "Moss", names: []}, 100, :used_up)
      ])

    req = %{ctx.req | "agent" => "claude"}
    # A menu waits for no harness: the numbers come behind it, and the apps are told.
    assert {:ok, before} = Options.describe(s, req)
    refute Map.has_key?(before, :usage)
    assert_receive {:coding_usage, _, "claude", %{state: :read, limits: told}}
    # An app that lists the harnesses has no rows to name.
    refute Enum.any?(told, &is_map_key(&1, :model_ids))
    assert {:ok, view} = Options.describe(s, req)
    assert [%{id: id}] = view.models

    assert %{state: :read, read_at: 1_900_000_000, limits: limits} = view.usage
    every = %{length: "Week", used: 41, mark: :ok, opens_at: 1_900_300_000}
    assert hd(limits) == every

    assert for(l <- limits, do: {l[:model], l[:model_ids], l.mark}) == [
             {nil, nil, :ok},
             {"Meadow", [id], :close},
             {"Meadow", [id], :close},
             {"Fern", [], :close},
             {"Moss", [], :used_up}
           ]

    # It is no choice: a Send on the view from before it came goes through.
    assert view.policy_revision == before.policy_revision
    assert_received {:usage_asked, "claude"}
    refute_received {:usage_asked, _}
    refute_received {:coding_usage, _, _, _}
    refute_received {:coding_options, _, _, _}
  end

  test "an app that draws no plan has none in its choices, and asks for none", ctx do
    s = planned(ctx.scope, [week(nil, 41, :ok)])
    plain = %{s | opts: Keyword.delete(s.opts, :draws_usage)}
    assert {:ok, before} = Options.describe(plain, ctx.req)
    assert :sys.get_state(s.opts[:usage_check]).questions == %{}
    refute_received {:usage_asked, _}

    # What another app had asked is none of its business either.
    assert {:ok, ^before} = Options.describe(s, ctx.req)
    assert_receive {:coding_usage, _, "codex", _}
    assert_received {:usage_asked, "codex"}
    assert {:ok, %{usage: _}} = Options.describe(s, ctx.req)
    assert {:ok, ^before} = Options.describe(plain, ctx.req)
    refute_received {:usage_asked, _}
    refute Map.has_key?(before, :usage)
  end

  test "only a view asks what is left of a plan: a Send and a saved choice do not", ctx do
    s = planned(ctx.scope, [week(nil, 41, :ok)])
    # The view is given by another owner, so that this one holds nothing.
    other = Keyword.merge(s.opts, CodingDriver.usage())
    {:ok, view} = Options.describe(%{s | opts: other}, ctx.req)
    on = %{"policy_revision" => view.policy_revision, "permission_id" => hd(view.permissions).id}
    save = Map.merge(ctx.req, Map.put(on, "expected_rev", 0))
    assert {:ok, _plan, _host, _login} = Options.prepare(ctx.task, on, s)
    assert {:ok, %{revision: 1}} = Options.save(s, save)
    refute_received {:usage_asked, _}
  end

  # The scope whose CLIs are the scripts below, found, checked and probed as
  # installed ones are. Each start of one adds its arguments to `starts`.
  defp installed(s, home) do
    for {name, script} <- [{"codex", codex_cli()}, {"claude", claude_cli()}] do
      file = Path.join(home, name)
      File.write!(file, script)
      File.chmod!(file, 0o700)
    end

    File.mkdir_p!(Path.join(home, "codex-state"))
    File.write!(Path.join(home, "codex-state/auth.json"), "{}")
    codex_says(home, %{})
    claude_says(home, [%{value: "alpha", displayName: "Model A"}], "alpha")

    vendor = [
      home: home,
      user: "fixture",
      path: "/bin:/usr/bin",
      find_executable: &Path.join(home, &1),
      codex_home: Path.join(home, "codex-state"),
      claude_config_dir: Path.join(home, "claude-state"),
      system_root: Path.join(home, "system")
    ]

    more = [
      worker: start_supervised!({WorkerManager, name: nil}),
      account_check: account_check(),
      vendor_opts: vendor
    ]

    opts = s.opts |> Keyword.drop([:inspect_agent, :check, :profile_mark]) |> Keyword.merge(more)
    %{s | opts: opts}
  end

  # What the scripted Codex reads as its config.
  defp codex_says(home, config),
    do: File.write!(Path.join(home, "codex-config"), Jason.encode!(config))

  # The models the scripted Claude Code lists, and the one its settings run.
  defp claude_says(home, rows, model) do
    File.write!(Path.join(home, "claude-models"), Jason.encode!(rows))
    File.write!(Path.join(home, "claude-model"), Jason.encode!(model))
  end

  # The rows Claude Code 2.1.353 lists, its own `default` row the first.
  defp recorded do
    capture = Path.expand("../../fixtures/harness/claude_2_1_353_initialize_models.json", __DIR__)
    capture |> File.read!() |> Jason.decode!()
  end

  defp codex_cli do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo version >> "$HOME/starts"; echo 'codex-cli 0.177.4'; exit 0; fi
    asked=
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      case "$line" in
        *'"method":"initialized"'*) continue ;;
        *'"method":"initialize"'*) body='{"userAgent":"fermix/0.177.4"}' ;;
        *'"method":"account/read"'*) asked=account; body='{"account":{"type":"chatgpt","email":"wren@example.test"}}' ;;
        *'"method":"config/read"'*) asked=settings; body=$(printf '{"config":%s}' "$(cat "$HOME/codex-config")") ;;
        *'"method":"configRequirements/read"'*) body='{"requirements":null}' ;;
        *'"method":"skills/list"'*) body='{"data":[{"cwd":"/","errors":[],"skills":[]}]}' ;;
        *'"method":"model/list"'*) body='{"data":[{"model":"alpha","displayName":"Model A","supportedReasoningEfforts":[],"isDefault":true}],"nextCursor":null}' ;;
        *'"method":"collaborationMode/list"'*) body='{"data":[]}' ;;
      esac
      case "$line" in *account/read*|*config/read*) echo "$asked" >> "$HOME/starts" ;; esac
      printf '{"id":%s,"result":%s}\n' "$id" "$body"
    done
    """
  end

  defp claude_cli do
    ~S"""
    #!/bin/sh
    set -eu
    case "$*" in
      --version) echo version >> "$HOME/starts"; echo '2.1.348 (Claude Code)'; exit 0 ;;
      'auth status --json') echo account >> "$HOME/starts"; echo '{"loggedIn":true,"authMethod":"api_key"}'; exit 0 ;;
      agents*) echo agents >> "$HOME/starts"; echo '[]'; exit 0 ;;
    esac
    echo settings >> "$HOME/starts"
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      case "$line" in
        *'"subtype":"initialize"'*) body=$(printf '{"models":%s,"current_permission_mode":"default"}' "$(cat "$HOME/claude-models")") ;;
        *'"subtype":"get_settings"'*) body=$(printf '{"applied":{"model":%s},"effective":{}}' "$(cat "$HOME/claude-model")") ;;
        *) continue ;;
      esac
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$body"
    done
    """
  end

  # What was started since this was last read, a version and an account asked
  # for at once in either order.
  defp starts(home) do
    file = Path.join(home, "starts")
    lines = file |> File.read!() |> String.split()
    File.write!(file, "")
    Enum.sort(lines)
  end

  # Asking a CLI for its models and permissions starts it, which took over
  # two seconds: only the first read after a change does. Claude Code answers
  # for its account from this computer, and nothing here shows a change of it:
  # a read has it checked behind it, a Send before it.
  test "a second options read and a Send start no CLI but Claude Code's own account check", ctx do
    home = ctx.scope.opts[:os_home]
    s = installed(ctx.scope, home)

    for {agent, account} <- [{"codex", []}, {"claude", ["account"]}] do
      req = %{ctx.req | "agent" => agent}
      task = %{ctx.task | agent: agent}
      assert {:ok, view} = Options.describe(s, req)
      assert starts(home) == ~w(account settings version)
      assert {:ok, ^view} = Options.describe(s, req)
      checked_behind(s)
      assert starts(home) == account
      assert {:ok, %{argv: [_ | _]}, _facts, _login} = Options.prepare(task, first(view), s)
      assert starts(home) == account
    end

    # The owner's own settings changed, so the CLI is asked for them once.
    File.write!(Path.join(home, "codex-state/config.toml"), "sandbox_mode = 'read-only'")
    for asked <- [["settings"], []], do: assert(described(s, ctx.req, home) == asked)
  end

  defp first(view),
    do: %{
      "policy_revision" => view.policy_revision,
      "permission_id" => hd(view.permissions).id
    }

  defp described(s, req, home) do
    assert {:ok, _view} = Options.describe(s, req)
    starts(home)
  end

  # Claude Code would start, find no such session and end the turn: it is
  # refused while there is still nothing to undo.
  test "a Claude session with no transcript on this computer is refused before the CLI is asked",
       ctx do
    home = ctx.scope.opts[:os_home]
    s = installed(ctx.scope, home)
    id = "0b5c6a2e-4d8f-4a1b-9c3d-2e7f6a5b4c3d"
    catalog = fn op -> MachineStore.operation({:catalog, op}, server: s.store) end
    source = Map.merge(s, %{vendor: "claude", account_id: "acct", generation: "profile"})
    seen = %{agent: "claude", native_id: id, source: "cli", holder: "idle", updated_at: 10}
    assert {:ok, :active} = catalog.({:activate, source})

    assert {:ok, 1} =
             catalog.({:page, source, [Map.merge(ctx.task, seen)], nil, :complete})

    assert {:ok, %{rows: [row]}} = catalog.({:list, source, %{}})
    assert {:ok, task} = catalog.({:open, source, row.task_id})
    task = Map.put(task, :folder_revision, ctx.task.folder_revision)
    req = Map.merge(ctx.req, %{"agent" => "claude", "task_id" => row.task_id})
    assert {:ok, view} = Options.describe(s, req)
    assert starts(home) == ~w(account settings version)
    assert {:error, :resume_unconfirmed} = Options.prepare(task, first(view), s)
    assert starts(home) == []

    transcript(s, id, ctx.task.cwd)
    assert {:ok, %{argv: argv}, _, _} = Options.prepare(task, first(view), s)
    assert [_, ^id | _] = Enum.drop_while(argv, &(&1 != "--resume"))
    # Who else works in the session is asked once Fermix's own CLI holds it.
    assert starts(home) == ["account"]
  end

  # Claude Code lists a `default` row of its own, which resolves to the model
  # it recommends, not to the one the owner's settings run: here Opus 5.5 and
  # Fable 5.2. A launch as `default` runs the settings' model, not the row's.
  test "a new Claude session starts on the row that runs the model Claude Code's settings run",
       ctx do
    {s, view} = claude_draft(ctx, "claude-fable-5-2")
    refute "Default (recommended)" in Enum.map(view.models, & &1.label)

    assert [%{label: "Fable 5.2", id: id, overflow: false}] =
             Enum.filter(view.models, & &1.default)

    send = Map.put(first(view), "model_id", id)
    assert {:ok, plan, _, _} = Options.prepare(%{ctx.task | agent: "claude"}, send, s)
    assert ["--model", "fable" | _] = Enum.drop_while(plan.argv, &(&1 != "--model"))
    assert plan.expected_model == "claude-fable-5-2"
  end

  # The owner's settings can name a model Claude Code lists no row for.
  test "no row is marked where none runs the CLI's own model, and a Send that names none runs it",
       ctx do
    {s, view} = claude_draft(ctx, "orchard-large")
    assert [_ | _] = view.models
    assert Enum.filter(view.models, & &1.default) == []
    assert {:ok, plan, _, _} = Options.prepare(%{ctx.task | agent: "claude"}, first(view), s)
    refute "--model" in plan.argv
    assert plan.model == nil and plan.expected_model == nil
  end

  # An owner's config can name a model Codex lists no row for, such as one of a
  # local provider, which could not run the model Codex marks.
  test "a new Codex session starts on Codex's own model only where the config names none", ctx do
    home = ctx.scope.opts[:os_home]
    s = installed(ctx.scope, home)
    assert {:ok, view} = Options.describe(s, ctx.req)
    assert [%{label: "Model A", id: id}] = Enum.filter(view.models, & &1.default)
    send = Map.put(first(view), "model_id", id)
    assert {:ok, %{model: "alpha"}, _, _} = Options.prepare(ctx.task, send, s)

    codex_says(home, %{model: "orchard-large", model_provider: "orchard"})
    afresh = %{s | opts: Keyword.put(s.opts, :agent_facts, agent_facts())}
    assert {:ok, view} = Options.describe(afresh, ctx.req)
    assert [%{label: "Model A", default: false}] = view.models
    assert {:ok, plan, _, _} = Options.prepare(ctx.task, first(view), afresh)
    assert plan.model == nil
    refute plan[:expected_model]
  end

  # What a draft is offered by a Claude Code that lists the recorded rows and
  # whose settings run `model`.
  defp claude_draft(ctx, model) do
    home = ctx.scope.opts[:os_home]
    s = installed(ctx.scope, home)
    claude_says(home, recorded(), model)
    assert {:ok, view} = Options.describe(s, %{ctx.req | "agent" => "claude"})
    {s, view}
  end

  # A store can hold turns sent Claude Code's own `default`, a word no row
  # goes by. The model such a session runs is the one its CLI reported, none
  # where that turn ended before it did.
  test "a session last sent Claude Code's `default` goes on with the model it runs", ctx do
    {s, _draft} = claude_draft(ctx, "claude-fable-5-2")

    ran = last_sent_default(ctx, s, "0b5c6a2e-4d8f-4a1b-9c3d-2e7f6a5b4c3d", "claude-opus-5-5")
    row = Enum.find(ran.view.models, &(&1.id == ran.view.effective_model_id))
    assert row.label == "Opus 5.5" and not row.default
    # Nothing says which row the effort sent with `default` was for.
    refute Map.has_key?(ran.view, :effective_effort_id)
    assert ["--model", "claude-opus-5-5" | _] = Enum.drop_while(ran.argv, &(&1 != "--model"))
    assert ran.expected == "claude-opus-5-5"

    refused = last_sent_default(ctx, s, "1c6d7b3f-5e90-4b2c-8d4e-3f8a7b6c5d4e", nil)
    refute Map.has_key?(refused.view, :effective_model_id)
    refute "--model" in refused.argv
    assert refused.expected == nil
  end

  # Session `id`, which runs `model`, its latest turn sent `default` at high:
  # its options, and what a Send that names no model launches.
  defp last_sent_default(ctx, s, id, model) do
    transcript(s, id, ctx.task.cwd)
    catalog = fn op -> MachineStore.operation({:catalog, op}, server: s.store) end
    source = Map.merge(s, %{vendor: "claude", account_id: "acct", generation: "profile"})
    seen = %{agent: "claude", native_id: id, title: id, model: model, source: "cli"}
    seen = Map.merge(seen, %{holder: "idle", updated_at: 10})
    assert {:ok, _} = catalog.({:activate, source})
    assert {:ok, _} = catalog.({:page, source, [Map.merge(ctx.task, seen)], nil, :indexing})
    assert {:ok, %{rows: rows}} = catalog.({:list, source, %{}})
    %{task_id: task_id} = Enum.find(rows, &(&1.title == id))
    sent_default(s, task_id)

    assert {:ok, %{sent_model: "default"} = task} = catalog.({:open, source, task_id})
    task = Map.put(task, :folder_revision, ctx.task.folder_revision)
    req = Map.merge(ctx.req, %{"agent" => "claude", "task_id" => task_id})
    assert {:ok, view} = Options.describe(s, req)
    assert {:ok, plan, _, _} = Options.prepare(task, first(view), s)
    %{view: view, argv: plan.argv, expected: plan.expected_model}
  end

  defp sent_default(s, task_id) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(s.store).path, mode: :readwrite)

    :ok =
      Sqlite3.execute(conn, """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,requested_model,effort,
        status,started_at,ended_at)
      SELECT 'turn-'||task_id,task_id,1,thread_id,'phone','continue','default','high','failed',11,12
      FROM coding_threads WHERE task_id='#{task_id}'
      """)

    :ok = Sqlite3.close(conn)
  end

  # What Claude Code wrote of session `id` in `cwd`.
  defp transcript(s, id, cwd) do
    file = Path.join(s.opts[:os_home], "claude-state/projects/work/#{id}.jsonl")
    File.mkdir_p!(Path.dirname(file))
    line = %{type: "user", sessionId: id, cwd: cwd, uuid: "u1", message: %{content: "Go"}}
    File.write!(file, Jason.encode!(line) <> "\n")
  end

  # What a read starts before it asks the agent: Git and the CLI, real
  # processes, which a busy computer takes seconds to launch.
  @launched_ms 20_000

  # A phone and a desktop open the same menu at once.
  test "two options reads at once start one settings probe", ctx do
    test = self()

    held = fn task, opts ->
      send(test, {:probed, self()})

      receive do
        :answer -> agent(task, opts)
      after
        2 * @launched_ms -> raise "the test never let the probe answer"
      end
    end

    s = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :inspect_agent, held)}
    phone = Task.async(fn -> Options.describe(s, ctx.req) end)
    assert_receive {:probed, probe}, @launched_ms
    desktop = Task.async(fn -> Options.describe(s, ctx.req) end)
    both_waiting(s.opts[:agent_facts])
    send(probe, :answer)
    assert {:ok, view} = Task.await(phone, @launched_ms)
    assert {:ok, ^view} = Task.await(desktop, @launched_ms)
    refute_received {:probed, _}
  end

  # A kept answer is why the menus of the others show at once.
  test "what one harness is offered has no other one asked again", ctx do
    test = self()

    asked = fn task, opts ->
      send(test, {:probed, task.agent})
      agent(task, opts)
    end

    s = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :inspect_agent, asked)}
    menu = fn name -> Options.describe(s, %{ctx.req | "agent" => name}) end

    kept =
      for name <- ~w(codex claude) do
        assert {:ok, view} = menu.(name)
        assert_received {:probed, ^name}
        {name, view}
      end

    choice = %{"value" => "marble-2", "name" => "Marble 2"}
    model = %{"kind" => "model", "name" => "Model", "value" => "marble-2", "choices" => [choice]}

    for offer <- [[model], [%{model | "value" => "slate-4"}], [], nil] do
      event = %{"type" => "bound", "offer" => offer}

      if offer,
        do: assert(ProgramOffers.keep(s, "antigravity", "acct", event) == :ok),
        else: assert(ProgramOffers.drop(s, "antigravity") == :ok)

      for {name, view} <- kept, do: assert(menu.(name) == {:ok, view})
      refute_received {:probed, _}
      # The one it was made to is asked anew each time.
      assert {:ok, _} = menu.("antigravity")
      assert_received {:probed, "antigravity"}
    end
  end

  defp both_waiting(facts, left \\ div(@launched_ms, 10))

  defp both_waiting(_facts, 0),
    do: flunk("the second read never waited for the first one's probe")

  defp both_waiting(facts, left) do
    case Map.values(:sys.get_state(facts).reads) do
      [%{waiting: [_, _]}] ->
        :ok

      _ ->
        Process.sleep(10)
        both_waiting(facts, left - 1)
    end
  end

  # The scope with a Claude Code whose sign-in no file holds, as on a Mac, one
  # view of whose choices was given, and what a view asks. It is signed in to
  # the account `sign_in` names, and its probes are told to the test.
  defp viewed(ctx) do
    {s, sign_in} = keeping(ctx.scope, ctx.scope.opts[:os_home])
    test = self()
    registry = :"options_view_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, s.home, s.owner}, :desktop)

    probe = fn task, opts ->
      send(test, {:probed, task.agent})
      agent(task, opts)
    end

    more = [
      registry: registry,
      inspect_agent: probe,
      profile_mark: fn _ -> {{1}, :absent, {1}} end
    ]

    s = %{s | opts: Keyword.merge(s.opts, more)}
    req = %{ctx.req | "agent" => "claude"}
    assert {:ok, view} = Options.describe(s, req)
    assert_received {:asked, "claude"}
    assert_received {:probed, "claude"}
    %{s: s, sign_in: sign_in, req: req, view: view, task: %{ctx.task | agent: "claude"}}
  end

  # That scope, its CLI answering each check of its account only once the test
  # sends the checker what it finds.
  defp held(%{s: s}) do
    test = self()

    check = fn vendor, _ ->
      send(test, {:checking, self()})

      receive do
        {:found, found} -> Map.merge(%{vendor: vendor, ready: false}, found)
      after
        2 * @launched_ms -> raise "the test never let the check answer"
      end
    end

    %{s | opts: Keyword.put(s.opts, :check, check)}
  end

  defp login_alerts(s) do
    {:ok, events} = MachineStore.operation({:journal, {:pending, "h"}}, server: s.store)
    Enum.map(events, & &1.kind)
  end

  # Opening a session asked Claude Code for its account first, most of a
  # second that its menus waited for, and a phone and a desktop each asked.
  test "views of a session's choices are given at once, one account check behind them all", ctx do
    %{req: req, view: view} = seen = viewed(ctx)
    slow = held(seen)

    for view_again <- for(_ <- 1..6, do: Task.async(fn -> Options.describe(slow, req) end)) do
      assert {:ok, ^view} = Task.await(view_again, @launched_ms)
    end

    assert_receive {:checking, checker}
    send(checker, {:found, %{ready: true, account_id: "acct"}})
    checked_behind(slow)
    refute_received {:checking, _}
    refute_received {:probed, _}
    refute_received {:coding_options, _, _, _}
  end

  test "another account found behind a view is told, and the next view is of that account", ctx do
    %{s: s, req: req, sign_in: sign_in} = seen = viewed(ctx)

    login =
      {:catalog, {:login, Map.put(s, :vendor, "claude"), %{ready: false, state: :signed_out}}}

    assert {:ok, :recorded} = MachineStore.operation(login, server: s.store)
    Agent.update(sign_in, fn _ -> {1, "other"} end)
    {executor, folder} = {s.executor_id, req["folder_id"]}

    # The check ends once the view is given: before that, it would have the view
    # ask the CLI for its choices anew.
    assert {:ok, _view} = Options.describe(held(seen), req)
    assert_receive {:checking, checker}
    send(checker, {:found, %{ready: true, account_id: "other"}})
    checked_behind(s)
    assert_received {:coding_options, ^executor, "claude", ^folder}
    # What the check found is recorded as a Send's is: the alert is withdrawn.
    assert login_alerts(s) == ["login", "login_cleared"]

    # The new account's choices are asked for, and its own check finds it again.
    refute_received {:probed, _}
    assert {:ok, _view} = Options.describe(s, req)
    assert_received {:probed, "claude"}
    checked_behind(s)
    refute_received {:coding_options, _, _, _}
    assert {:ok, _, _, "other"} = Options.prepare(seen.task, first(seen.view), s)
  end

  test "a sign-out found behind a view is told, and the next view is refused", ctx do
    %{s: s, req: req, view: view} = seen = viewed(ctx)
    out = fn vendor, _ -> %{vendor: vendor, ready: false, state: :signed_out} end
    signed_out = %{s | opts: Keyword.put(s.opts, :check, out)}
    {executor, folder} = {s.executor_id, req["folder_id"]}

    assert {:ok, ^view} = Options.describe(signed_out, req)
    checked_behind(s)
    assert_received {:coding_options, ^executor, "claude", ^folder}
    assert login_alerts(s) == ["login"]
    assert {:error, :signed_out} = Options.describe(signed_out, req)
    assert {:error, :signed_out} = Options.prepare(seen.task, first(view), signed_out)
  end

  # A Send, a saved choice and a message from another session run or keep
  # something: none goes by an account that was not checked for it.
  test "a Send, a message and a saved choice each wait for their own account check", ctx do
    %{s: s, req: req, view: view, task: task} = viewed(ctx)
    save = req |> Map.merge(first(view)) |> Map.put("expected_rev", 0)
    session = Map.merge(task, %{task_id: "task-1", thread_id: "thread-1"})
    out = fn vendor, _ -> %{vendor: vendor, ready: false, state: :signed_out} end
    signed_out = %{s | opts: Keyword.put(s.opts, :check, out)}

    for act <- [
          &Options.account(&1, task),
          &Options.prepare(task, first(view), &1),
          &Options.keep(session, &1),
          &Options.save(&1, save)
        ] do
      refute act.(s) == {:error, :signed_out}
      assert_received {:asked, "claude"}
      refute_received {:asked, _}
      assert {:error, :signed_out} = act.(signed_out)
      # The sign-in is back, and a view is given it again.
      assert {:ok, _} = Options.describe(s, req)
      assert_received {:asked, "claude"}
    end
  end

  # The CLI answered for the account it is signed in to now, while the view
  # went by the one before it.
  test "choices read while a check behind finds another account are not kept for the old one",
       ctx do
    %{s: s, req: req, sign_in: sign_in} = seen = viewed(ctx)
    :ok = AgentFacts.forget({s.home, s.owner, "claude"}, s.opts)
    slow = held(seen)
    assert {:ok, _view} = Options.describe(slow, req)
    assert_received {:probed, "claude"}
    assert_receive {:checking, checker}
    send(checker, {:found, %{ready: true, account_id: "other"}})
    checked_behind(s)

    # Back on the first account, a Send asks for its choices again.
    assert elem(Agent.get(sign_in, & &1), 1) == "acct"
    assert {:ok, _, _, "acct"} = Options.prepare(seen.task, first(seen.view), s)
    assert_received {:probed, "claude"}
  end

  test "a page of the models goes on while a check runs, and ends once the account is another",
       ctx do
    models =
      for n <- 1..120 do
        name = String.duplicate("🌐", 120)
        row = %{model: "model-#{n}", label: name, efforts: ~w(low high), overflow: false}
        Map.put(row, :default, n == 1)
      end

    many = fn task, opts ->
      {:ok, facts} = agent(task, opts)
      {:ok, %{facts | models: models}}
    end

    %{s: s} = seen = viewed(ctx)
    s = %{s | opts: Keyword.merge(s.opts, inspect_agent: many, agent_facts: agent_facts())}
    assert {:ok, %{next_cursor: cursor} = one} = Options.describe(s, seen.req)
    assert is_binary(cursor)
    checked_behind(s)

    page = Map.put(seen.req, "cursor", cursor)
    slow = held(%{s: s})
    assert {:ok, two} = Options.describe(slow, page)
    assert two.policy_revision == one.policy_revision and hd(two.models).id != hd(one.models).id
    assert_receive {:checking, checker}
    send(checker, {:found, %{ready: true, account_id: "other"}})
    checked_behind(s)

    Agent.update(seen.sign_in, fn _ -> {1, "other"} end)
    other = %{s | opts: Keyword.put(s.opts, :inspect_agent, &agent/2)}
    assert {:error, :stale_page} = Options.describe(other, page)
  end

  test "Claude Code is asked for its account each time something acts on it", ctx do
    {s, _sign_in} = keeping(ctx.scope, ctx.scope.opts[:os_home])

    for _ <- 1..2 do
      assert {:ok, _, _} = Options.account(s, %{agent: "claude"})
      assert_received {:asked, "claude"}
    end
  end

  # The answer was recorded when it was new: reusing it proves nothing
  # about a sign-out found since.
  test "a kept answer withdraws no sign-in alert", ctx do
    {s, _sign_in} = keeping(Map.put(ctx.scope, :vendor, "codex"), ctx.scope.opts[:os_home])
    assert {:ok, _, _} = Options.account(s, ctx.task)
    login = {:catalog, {:login, s, %{ready: false, state: :signed_out}}}
    assert {:ok, :recorded} = MachineStore.operation(login, server: s.store)
    assert {:ok, _, _} = Options.account(s, ctx.task)
    {:ok, events} = MachineStore.operation({:journal, {:pending, "h"}}, server: s.store)
    assert Enum.map(events, & &1.kind) == ["login"]
  end

  test "an allowed one-time model, effort and native permission leave future drafts untouched",
       ctx do
    assert {:ok, v} = Options.describe(ctx.scope, ctx.req)
    model = hd(v.models)

    access =
      Enum.find(
        v.permissions,
        &(&1.values["sandbox"] == "workspace-write" and &1.values["reviewer"] == "user")
      )

    send =
      Map.merge(ctx.req, %{
        "policy_revision" => v.policy_revision,
        "permission_id" => access.id,
        "model_id" => model.id,
        "effort_id" => hd(model.efforts).id
      })

    assert {:ok, spec, %{version: "0.177.4"}, "acct"} = Options.prepare(ctx.task, send, ctx.scope)
    assert spec.argv == ~w(app-server --listen stdio://)

    assert spec.model == "alpha" and spec.effort == "medium" and
             spec.permissions["sandbox"] == "workspace-write"

    assert {:ok, ^v} = Options.describe(ctx.scope, ctx.req)

    for key <- ~w(permission_id model_id effort_id) do
      assert {:error, _} = Options.prepare(ctx.task, Map.put(send, key, "untrusted"), ctx.scope)
    end

    File.mkdir_p!(Path.join(ctx.task.cwd, ".codex"))

    File.write!(
      Path.join(ctx.task.cwd, ".codex/config.toml"),
      "sandbox_mode = 'danger-full-access'"
    )

    assert {:error, :stale_options} = Options.prepare(ctx.task, send, ctx.scope)
  end

  # The menu reads the words Fermix's own model settings use; an effort's
  # id and what the CLI is sent stay the vendor's own effort.
  test "efforts read as Fermix's words while their ids and the CLI keep the vendor's", ctx do
    raw = ~w(none minimal low medium high xhigh ultra)
    codex = %{model: "alpha", label: "Model A", efforts: raw, default: true, overflow: false}
    s = adjusted(ctx.scope, %{models: [codex]})
    assert {:ok, %{models: [model]} = view} = Options.describe(s, ctx.req)

    assert Enum.map(model.efforts, & &1.name) ==
             ["None", "Minimal", "Low", "Medium", "High", "Extra high", "Ultra"]

    for {effort, name} <- Enum.zip(model.efforts, raw),
        do: assert(effort.id == Protocol.digest(%{id: model.id, effort: name}))

    access =
      Enum.find(
        view.permissions,
        &(&1.values["sandbox"] == "workspace-write" and &1.values["reviewer"] == "user")
      )

    for {effort, name} <- Enum.zip(model.efforts, raw) do
      send =
        Map.merge(ctx.req, %{
          "policy_revision" => view.policy_revision,
          "permission_id" => access.id,
          "model_id" => model.id,
          "effort_id" => effort.id
        })

      assert {:ok, %{effort: ^name}, _host, _login} = Options.prepare(ctx.task, send, s)
    end

    claude = %{
      model: "opus",
      resolved: "claude-opus-5-5",
      label: "Opus 5.5",
      efforts: ~w(low medium high xhigh max),
      default: false,
      overflow: false,
      auto: true
    }

    s = adjusted(ctx.scope, %{models: [claude]})
    assert {:ok, %{models: [model]}} = Options.describe(s, %{ctx.req | "agent" => "claude"})

    assert Enum.map(model.efforts, & &1.name) == [
             "Low",
             "Medium",
             "High",
             "Extra high",
             "Maximum"
           ]
  end

  # A continuation's model is the id the session reports; the reply names it
  # as the CLI's list does, and the list Options read names it in the store
  # for every page after.
  test "a continuation's model reads in the vendor's words from the list the CLI gives", ctx do
    claude = [
      %{
        model: "alias",
        resolved: "actual",
        label: "Model A",
        efforts: ["medium"],
        default: true,
        overflow: false
      }
    ]

    scopes = %{"codex" => ctx.scope, "claude" => adjusted(ctx.scope, %{models: claude})}

    named =
      for {vendor, model} <- [
            {"codex", "alpha"},
            {"codex", "omega"},
            {"codex", nil},
            {"claude", "actual"}
          ] do
        {row, before} = continuation(ctx, vendor, model)
        req = Map.merge(ctx.req, %{"agent" => vendor, "task_id" => row.task_id})
        assert {:ok, view} = Options.describe(scopes[vendor], req)
        assert view.effective_model == model
        {_, after_options} = continuation(ctx, vendor, model)
        {view.effective_model_label, before, after_options}
      end

    assert named == [
             {"Model A", "alpha", "Model A"},
             {"omega", "omega", "omega"},
             {nil, nil, nil},
             {"Model A", "actual", "Model A"}
           ]
  end

  # Which models go under More models is the vendor's call, except for the
  # ones a draft or a session runs on: the default row, and the model the
  # session runs.
  test "the default row and the session's model stay on top", ctx do
    row = fn model, default, overflow ->
      %{model: model, label: model, efforts: [], default: default, overflow: overflow}
    end

    rows = [
      row.("alpha", false, true),
      row.("beta", false, true),
      row.("gamma", true, true),
      row.("delta", false, false),
      row.("omega", false, true)
    ]

    s = adjusted(ctx.scope, %{default_model: "gamma", models: rows})
    under_more = fn view -> for m <- view.models, m.overflow, do: m.label end

    assert {:ok, draft} = Options.describe(s, ctx.req)
    assert under_more.(draft) == ["alpha", "beta", "omega"]

    {session, _} = continuation(ctx, "codex", "omega")
    assert {:ok, continued} = Options.describe(s, Map.put(ctx.req, "task_id", session.task_id))
    assert continued.effective_model == "omega"
    assert under_more.(continued) == ["alpha", "beta"]
  end

  # Claude Code may name the model a session runs by the id a row resolves to
  # rather than by the row's own alias or id: such a row stays on top too.
  test "a Claude row stays on top when the model it resolves to is the one that runs", ctx do
    row = fn model, resolved, overflow ->
      %{
        model: model,
        resolved: resolved,
        label: model,
        efforts: [],
        default: model == "meadow",
        overflow: overflow
      }
    end

    rows = [
      row.("meadow", "meadow-5-2", false),
      row.("meadow-pinned", "meadow-4-9", true),
      row.("meadow-older", "meadow-4-8", true)
    ]

    claude = %{ctx.req | "agent" => "claude"}
    under_more = fn view -> for m <- view.models, m.overflow, do: m.label end
    s = adjusted(ctx.scope, %{models: rows})
    assert {:ok, draft} = Options.describe(s, claude)
    assert under_more.(draft) == ["meadow-pinned", "meadow-older"]

    {session, _} = continuation(ctx, "claude", "meadow-4-9")
    assert {:ok, continued} = Options.describe(s, Map.put(claude, "task_id", session.task_id))
    assert under_more.(continued) == ["meadow-older"]
  end

  # Claude Code 2.1.353's own list: a session on the model the `opus` alias
  # resolves to keeps it on top, and a session on a pinned older model keeps
  # that row on top though the CLI puts it under More models.
  test "Claude Code's own list keeps the model a session runs on top", ctx do
    rows = ClaudeHost.models(recorded())
    s = adjusted(ctx.scope, %{default_model: nil, models: rows})
    claude = %{ctx.req | "agent" => "claude"}
    pinned = for %{overflow: true, label: label} <- rows, do: label

    labels = fn view, overflow -> for m <- view.models, m.overflow == overflow, do: m.label end

    on = fn model ->
      {session, _} = continuation(ctx, "claude", model)
      assert {:ok, view} = Options.describe(s, Map.put(claude, "task_id", session.task_id))
      assert view.effective_model == model
      view
    end

    current = on.("claude-opus-5-5")
    assert labels.(current, false) == ["Opus 5.5", "Fable 5.2", "Sonnet 5.5", "Haiku 5.5"]
    assert labels.(current, true) == pinned
    older = on.("claude-opus-4-8")
    assert "Opus 4.8" in labels.(older, false)
    assert labels.(older, true) == pinned -- ["Opus 4.8"]
  end

  # Ultracode is Claude Code's own switch for a session, at any effort. The
  # options carry it only while the CLI offers it.
  test "options show the Ultracode switch only while Claude Code offers it", ctx do
    claude = %{ctx.req | "agent" => "claude"}

    for position <- [true, false] do
      s = adjusted(ctx.scope, %{ultracode: position})
      assert {:ok, %{ultracode: ^position}} = Options.describe(s, claude)
    end

    assert {:ok, view} = Options.describe(adjusted(ctx.scope, %{ultracode: nil}), claude)
    refute Map.has_key?(view, :ultracode)
    # What an older Claude Code or Codex reports has no word of it.
    assert {:ok, view} = Options.describe(ctx.scope, claude)
    refute Map.has_key?(view, :ultracode)
    assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
    refute Map.has_key?(view, :ultracode)
  end

  test "a Send takes the switch it names, else the position the options show", ctx do
    for shown <- [true, false], sent <- [nil, true, false] do
      s = adjusted(ctx.scope, %{ultracode: shown})
      expected = if is_nil(sent), do: shown, else: sent
      assert {:ok, plan, _host, _login} = claude_prepare(ctx, s, sent)
      assert plan.ultracode == expected
      [_flag, settings | _] = Enum.drop_while(plan.argv, &(&1 != "--settings"))
      assert %{"ultracode" => ^expected} = Jason.decode!(settings)
    end
  end

  test "a Send naming the switch where it is not offered is refused, on or off", ctx do
    for sent <- [true, false] do
      assert {:error, :ultracode_unavailable} = claude_prepare(ctx, ctx.scope, sent)
      assert {:ok, view} = Options.describe(ctx.scope, ctx.req)
      send = %{"policy_revision" => view.policy_revision, "ultracode" => sent}
      assert {:error, :ultracode_unavailable} = Options.prepare(ctx.task, send, ctx.scope)
    end

    assert {:ok, plan, _host, _login} = claude_prepare(ctx, ctx.scope, nil)
    refute Enum.any?(plan.argv, &(&1 =~ "ultracode"))
  end

  test "a changed answer about the switch makes earlier options stale", ctx do
    claude = %{ctx.req | "agent" => "claude"}

    revisions =
      for position <- [nil, true, false] do
        s = adjusted(ctx.scope, %{ultracode: position})
        assert {:ok, view} = Options.describe(s, claude)
        view.policy_revision
      end

    assert length(Enum.uniq(revisions)) == 3
  end

  # Two models, the first of which can be run faster, and what the program's own settings say.
  defp quick(scope, on, draws? \\ true) do
    row = %{model: "alpha", label: "Model A", efforts: [], default: true, overflow: false}

    rows = [
      Map.put(row, :fast, %{note: "Twice as quick"}),
      %{row | model: "beta", label: "Model B", default: false}
    ]

    s = adjusted(scope, %{models: rows, fast: on})
    %{s | opts: Keyword.put(s.opts, :draws_fast, draws?)}
  end

  defp quick_send(ctx, s, fields) do
    assert {:ok, view} = Options.describe(s, ctx.req)
    named = for %{id: id, label: "Model " <> letter} <- view.models, into: %{}, do: {letter, id}
    fields = Map.replace_lazy(fields, "model_id", &Map.fetch!(named, &1))

    bound = %{
      "policy_revision" => view.policy_revision,
      "permission_id" => hd(view.permissions).id
    }

    Options.prepare(ctx.task, Map.merge(bound, fields), s)
  end

  test "options show fast mode on the rows that have it, and its position beside them", ctx do
    for on <- [true, false] do
      assert {:ok, %{fast: ^on, models: [quick, plain]}} =
               Options.describe(quick(ctx.scope, on), ctx.req)

      assert quick.fast == %{note: "Twice as quick"}
      refute is_map_key(plain, :fast)
    end

    # Where no row has it there is no switch, whatever the settings say.
    s = adjusted(ctx.scope, %{fast: true})
    s = %{s | opts: Keyword.put(s.opts, :draws_fast, true)}
    assert {:ok, view} = Options.describe(s, ctx.req)
    for said <- [view | view.models], do: refute(is_map_key(said, :fast))
  end

  # The same choices, so what it sends back is as good as another app's.
  test "an app that does not draw fast mode is told of none, and its Send keeps the position",
       ctx do
    s = quick(ctx.scope, true, false)
    assert {:ok, view} = Options.describe(s, ctx.req)
    for said <- [view | view.models], do: refute(is_map_key(said, :fast))
    drawn = %{s | opts: Keyword.put(s.opts, :draws_fast, true)}
    assert {:ok, %{policy_revision: key}} = Options.describe(drawn, ctx.req)
    assert view.policy_revision == key
    assert {:ok, %{fast: true}, _host, _login} = quick_send(ctx, s, %{})
  end

  test "a Send runs fast or not as it names, else as the options show, on a model that has it",
       ctx do
    for shown <- [true, false], model <- [%{}, %{"model_id" => "A"}] do
      s = quick(ctx.scope, shown)
      assert {:ok, %{fast: ^shown}, _host, _login} = quick_send(ctx, s, model)

      for on <- [true, false] do
        sent = Map.put(model, "fast", on)
        assert {:ok, %{fast: ^on}, _host, _login} = quick_send(ctx, s, sent)
      end
    end
  end

  test "a Send on a model without fast mode is sent none, and one that names it is refused",
       ctx do
    s = quick(ctx.scope, true)
    other = %{"model_id" => "B"}
    assert {:ok, %{fast: nil, model: "beta"}, _host, _login} = quick_send(ctx, s, other)

    for on <- [true, false],
        do: assert({:error, :fast_unavailable} = quick_send(ctx, s, Map.put(other, "fast", on)))

    # A new session that names no model runs the one its program does.
    plain = adjusted(ctx.scope, %{fast: true})
    assert {:ok, %{fast: nil}, _host, _login} = quick_send(ctx, plain, %{})
    assert {:error, :fast_unavailable} = quick_send(ctx, plain, %{"fast" => false})
  end

  test "another position in the program's settings makes earlier options stale", ctx do
    keys =
      for on <- [true, false] do
        assert {:ok, view} = Options.describe(quick(ctx.scope, on), ctx.req)
        view.policy_revision
      end

    assert length(Enum.uniq(keys)) == 2
  end

  defp claude_prepare(ctx, s, sent) do
    assert {:ok, view} = Options.describe(s, %{ctx.req | "agent" => "claude"})
    choice = hd(view.permissions).id
    send = %{"policy_revision" => view.policy_revision, "permission_id" => choice}
    send = if is_nil(sent), do: send, else: Map.put(send, "ultracode", sent)
    Options.prepare(%{ctx.task | agent: "claude"}, send, s)
  end

  # One session of `vendor` whose model is `model`, and the label its list
  # row reads now.
  defp continuation(ctx, vendor, model) do
    catalog = fn op -> MachineStore.operation({:catalog, op}, server: ctx.scope.store) end
    source = Map.merge(ctx.scope, %{vendor: vendor, account_id: "acct", generation: "profile"})

    row =
      Map.merge(ctx.task, %{
        agent: vendor,
        native_id: "#{vendor}-#{model || "unnamed"}",
        title: "Session on #{vendor} #{model || "unnamed"}",
        model: model,
        source: "cli",
        holder: "idle",
        updated_at: 10
      })

    assert {:ok, _} = catalog.({:activate, source})
    assert {:ok, _} = catalog.({:page, source, [row], nil, :indexing})
    assert {:ok, %{rows: rows}} = catalog.({:list, source, %{}})
    listed = Enum.find(rows, &(&1.title == row.title))
    {listed, listed.model_label}
  end

  test "a launch whose account check fails says why in an operation word", ctx do
    schema = Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")

    words =
      schema |> File.read!() |> Jason.decode!() |> get_in(["$defs", "coding_error_code", "enum"])

    for {state, word} <- [
          unverified: :launch_failed,
          missing: :cli_unavailable,
          worker_unavailable: :worker_unavailable,
          signed_out: :signed_out
        ] do
      check = fn v, _ -> %{vendor: v, ready: false, state: state} end
      scope = %{ctx.scope | opts: Keyword.put(ctx.scope.opts, :check, check)}
      assert {:error, ^word} = Options.account(scope, ctx.task)
      assert Atom.to_string(word) in words
    end
  end
end
