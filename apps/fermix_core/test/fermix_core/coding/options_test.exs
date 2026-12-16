defmodule FermixCore.Coding.OptionsTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Folders
  alias FermixCore.Coding.Options
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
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

    opts = [
      store: store,
      inspect_agent: &agent/2,
      check: check,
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
        account_id: "acct",
        native_id: nil,
        fingerprint: Protocol.digest(VendorConfig.fingerprint([f.root], f.cwd)),
        folder_revision: 2
      })

    req = %{"agent" => "codex", "account_id" => "acct", "folder_id" => f.folder_id}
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
           default: true
         }
       ]
     }}
  end

  defp agent(_, _) do
    {:ok,
     %{
       version: "0.177.4",
       binary: "/bin/cat",
       config: %{},
       default_model: "alpha",
       models: [%{model: "alpha", label: "Model A", efforts: ["medium", "high"], default: true}]
     }}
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

    assert {:ok, plan} = Options.prepare(task, selected, ctx.scope)
    assert plan.driver == "claude"
    assert "--session-id" in plan.argv
    assert "auto" in plan.argv and "stdio" in plan.argv
    refute "--resume" in plan.argv
    refute "--dangerously-skip-permissions" in plan.argv
    assert plan.expected_model == "actual"

    assert {:error, :invalid_permission} =
             Options.prepare(
               task,
               %{selected | "permission_id" => "bypassPermissions"},
               ctx.scope
             )
  end

  test "one model handle cannot be reused for a different task revision", ctx do
    assert {:ok, v} = Options.describe(ctx.scope, ctx.req)

    req =
      Map.merge(ctx.req, %{"policy_revision" => v.policy_revision, "model_id" => hd(v.models).id})

    assert {:error, :stale_options} =
             Options.prepare(Map.put(ctx.task, :revision, 3), req, ctx.scope)
  end

  test "a saved permission is a local account preference and never a CLI configuration edit",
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

    assert {:ok, spec} = Options.prepare(ctx.task, send, ctx.scope)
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
end
