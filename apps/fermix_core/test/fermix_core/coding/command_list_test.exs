defmodule FermixCore.Coding.CommandListTest do
  # The list an app reads to write a message with a command or a skill: of which folder and
  # account it is, what it waits for, and what a Send makes of the entry that was chosen.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("code-commands")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    work = Path.join(root, "project")
    File.mkdir_p!(Path.join(work, ".git"))
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    unique = System.unique_integer([:positive])
    registry = :"command_list_#{unique}"
    active = :"command_list_active_#{unique}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "h", "main"}, :desktop)
    start_supervised!({Registry, keys: :unique, name: active}, id: :active)
    said = start_supervised!({Agent, fn -> ["orchard"] end})
    clock = :atomics.new(1, [])
    tasks = start_supervised!(Task.Supervisor)
    test = self()

    inspect_agent = fn task, _opts ->
      send(test, {:asked, task.agent, task.cwd})
      facts(task.agent, Agent.get(said, & &1), root)
    end

    facts = {AgentFacts, name: nil, task_supervisor: tasks, now: fn -> :atomics.get(clock, 1) end}

    opts = [
      active: active,
      registry: registry,
      store: store,
      agent_facts: start_supervised!(facts),
      account_check: start_supervised!({AccountCheck, name: nil, task_supervisor: tasks}),
      inspect_agent: inspect_agent,
      check: fn vendor, _ -> %{vendor: vendor, ready: true, account_id: "acct"} end,
      profile_mark: fn _ -> :fixture end,
      vendor_opts: for(k <- ~w(codex_home claude_config_dir system_root)a, do: {k, root}),
      home: Path.join(root, "private"),
      os_home: root,
      protected: []
    ]

    s = %{home: "h", owner: "main", store: store, opts: opts}
    s = Map.merge(s, %{executor_id: executor, binding_revision: 2})
    {:ok, folder} = Folders.folder(work, s, opts)
    {:ok, [_]} = MachineStore.operation({:catalog, {:folders, s, [folder]}}, server: store)
    req = %{"folder_id" => folder.folder_id}
    %{scope: s, folder: folder, said: said, req: req, root: root, clock: clock}
  end

  defp grant(ctx) do
    op = {:catalog, {:grant, ctx.scope, ctx.folder.folder_id, 1}}
    assert {:ok, :approved} = MachineStore.operation(op, server: ctx.scope.store)
    ctx
  end

  # What a program says of a folder. One that lists nothing of this kind says no word of it.
  defp facts(_agent, nil, _root), do: {:ok, base()}

  defp facts(agent, names, root) do
    rows =
      for name <- names do
        row = %{name: name, description: "Count the crates"}

        if agent == "codex",
          do: Map.merge(row, %{kind: "skill", sign: "$", path: skill_file(root, name)}),
          else: Map.merge(row, %{kind: "command", sign: "/"})
      end

    {:ok, Map.put(base(), :commands, Commands.kept(agent, rows))}
  end

  defp skill_file(root, name), do: Path.join([root, "shelf", name, "SKILL.md"])

  defp base do
    row = %{model: "alpha", label: "Model A", efforts: [], default: true, overflow: false}
    config = %{"mode" => "manual", "bash_sandbox" => nil}
    base = %{version: "0.180.0", binary: "/bin/cat", config: config, auto: false}
    Map.merge(base, %{default_model: "alpha", models: [row]})
  end

  defp listed(ctx, agent), do: Options.commands(ctx.scope, Map.put(ctx.req, "agent", agent))

  test "is the folder's, whole, in the program's order and without a path", ctx do
    Agent.update(ctx.said, fn _ -> ~w(pears orchard) end)
    grant(ctx)

    assert {:ok, %{commands: [pears, orchard]}} = listed(ctx, "codex")
    assert %{name: "pears", insert: "$pears ", kind: "skill"} = pears
    assert %{name: "orchard", description: "Count the crates"} = orchard
    for entry <- [pears, orchard], do: refute(is_map_key(entry, :path))

    assert {:ok, %{commands: [%{insert: "/pears ", kind: "command"}, _]}} = listed(ctx, "claude")
    cwd = ctx.folder.cwd
    assert_received {:asked, "codex", ^cwd}
    assert_received {:asked, "claude", ^cwd}
  end

  test "waits for the same as the menus: the folder's approval and a CLI that is signed in",
       ctx do
    assert {:error, :access_required} = listed(ctx, "codex")
    grant(ctx)
    out = fn vendor, _ -> %{vendor: vendor, ready: false, state: :signed_out} end
    signed_out = put_in(ctx.scope.opts[:check], out)
    assert {:error, :signed_out} = listed(signed_out, "codex")
    refute_received {:asked, _, _}
  end

  # A project's startup files are settings its program runs by.
  test "is not read while the folder's startup files wait for a review", ctx do
    grant(ctx)
    assert {:ok, _} = listed(ctx, "claude")
    assert_received {:asked, _, _}
    changed(ctx)
    assert {:error, :vendor_config_changed} = listed(ctx, "claude")
    refute_received {:asked, _, _}
  end

  # Code ran a turn there, so what its startup files said is known. Now they say more.
  defp changed(ctx) do
    :ok = CodingStore.lose_turn!(ctx.scope.store, ctx.scope.home, ctx.folder.root)
    File.write!(Path.join(ctx.folder.root, ".mcp.json"), ~s({"mcpServers":{"shelf":{}}}))
  end

  test "is refused for a harness that has none, and for a program that says nothing of one",
       ctx do
    grant(ctx)
    assert {:error, :unsupported_operation} = listed(ctx, "antigravity")
    refute_received {:asked, _, _}
    Agent.update(ctx.said, fn _ -> nil end)
    assert {:error, :unsupported_operation} = listed(ctx, "codex")
  end

  describe "a Send" do
    setup ctx do
      grant(ctx)
      file = skill_file(ctx.root, "orchard")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "Count the crates")
      files = VendorConfig.fingerprint([ctx.folder.root], ctx.folder.cwd)
      more = %{native_id: nil, fingerprint: Protocol.digest(files), folder_revision: 2}
      task = ctx.folder |> Map.merge(more) |> Map.merge(%{extra_folders: nil, extras: []})
      %{task: task, skill_path: file}
    end

    defp send_it(ctx, agent, more) do
      req = Map.put(ctx.req, "agent", agent)
      assert {:ok, view} = Options.describe(ctx.scope, req)
      choice = %{"policy_revision" => view.policy_revision}
      choice = Map.put(choice, "permission_id", hd(view.permissions).id)
      task = Map.put(ctx.task, :agent, agent)
      Options.prepare(task, Map.merge(choice, more), ctx.scope)
    end

    test "takes with it what its harness needs for the entry, and nothing where none was chosen",
         ctx do
      {:ok, %{commands: [skill]}} = listed(ctx, "codex")
      {:ok, %{commands: [command]}} = listed(ctx, "claude")
      beside = %{skill: %{name: "orchard", path: ctx.skill_path}}
      text = %{"text" => "$orchard north"}

      assert {:ok, %{beside: ^beside}, _, _} =
               send_it(ctx, "codex", Map.put(text, "command_id", skill.id))

      for {agent, more} <- [
            {"codex", text},
            {"codex", %{"text" => "Go", "command_id" => skill.id}},
            {"claude", %{"text" => "/orchard", "command_id" => command.id}}
          ] do
        assert {:ok, plan, _, _} = send_it(ctx, agent, more)
        assert plan.beside == %{}
      end
    end

    test "starts nothing with an entry that is gone, or that is another harness's", ctx do
      {:ok, %{commands: [skill]}} = listed(ctx, "codex")
      {:ok, %{commands: [command]}} = listed(ctx, "claude")
      text = %{"text" => "$orchard"}
      gone = {:error, :command_unavailable}
      assert send_it(ctx, "codex", Map.put(text, "command_id", command.id)) == gone
      assert send_it(ctx, "claude", Map.put(text, "command_id", skill.id)) == gone

      Agent.update(ctx.said, fn _ -> ["pears"] end)
      :ok = AgentFacts.forget({"h", "main", "codex"}, ctx.scope.opts)
      assert send_it(ctx, "codex", Map.put(text, "command_id", skill.id)) == gone
    end

    # The list it is found on was read minutes ago, and Codex would run the words without it.
    test "starts nothing with a skill whose file is gone since the list was read", ctx do
      {:ok, %{commands: [skill]}} = listed(ctx, "codex")
      assert_received {:asked, "codex", _}
      :atomics.add(ctx.clock, 1, 30)
      SafeRm.rm!(ctx.skill_path)
      Agent.update(ctx.said, fn _ -> [] end)
      send = %{"text" => "$orchard north", "command_id" => skill.id}
      assert send_it(ctx, "codex", send) == {:error, :command_unavailable}
      refute_received {:asked, _, _}

      # The app reads the list again, which is asked for behind what is kept.
      assert {:ok, %{commands: [^skill]}} = listed(ctx, "codex")
      assert_receive {:asked, "codex", _}
      assert_receive {:coding_commands, _, "codex", _}
      assert {:ok, %{commands: []}} = listed(ctx, "codex")
    end
  end
end
