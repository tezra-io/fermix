defmodule FermixCore.Coding.ObservedPolicyTest do
  @moduledoc "What another app runs a session with, read from the end of the session's own file."
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.ObservedPolicy
  alias FermixCore.Coding.Executor.Permissions
  alias FermixCore.Coding.Harness.Codex
  alias FermixTestSupport.SafeRm

  @id "0a1b2c3d-1111-4222-8333-444455556666"

  setup do
    dir = SafeRm.make_tmp_dir!("code-observed-policy")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    sessions = Path.join([dir, "sessions", "2031", "05", "14"])
    File.mkdir_p!(sessions)
    project = Path.join([dir, "projects", "-orchard"])
    File.mkdir_p!(project)

    %{
      codex: %{vendor: "codex", dir: dir},
      claude: %{vendor: "claude", dir: Path.join(dir, "projects")},
      rollout: Path.join(sessions, "rollout-2031-05-14T09-00-00-#{@id}.jsonl"),
      transcript: Path.join(project, @id <> ".jsonl")
    }
  end

  defp write(path, rows), do: File.write!(path, Enum.map(rows, &[Jason.encode!(&1), "\n"]))

  # Codex names a record's type before what it holds, which no map keeps.
  defp rollout(path, records), do: File.write!(path, Enum.map(records, &line/1))

  defp line({type, payload}) do
    held = Jason.encode!(payload)
    ~s({"timestamp":"2031-05-14T09:00:00.000Z","type":"#{type}","payload":#{held}}\n)
  end

  defp started(turn), do: {"event_msg", %{"type" => "task_started", "turn_id" => turn}}
  defp said(text), do: {"event_msg", %{"type" => "agent_message", "message" => text}}

  defp context(turn, sandbox, approval, reviewer \\ "user") do
    {"turn_context",
     %{
       "turn_id" => turn,
       "cwd" => "/orchard",
       "approval_policy" => approval,
       "approvals_reviewer" => reviewer,
       "sandbox_policy" => sandbox
     }}
  end

  @writes %{"type" => "workspace-write", "network_access" => false}

  defp codex(ctx), do: ObservedPolicy.read(ctx.codex, session(ctx.rollout))
  defp claude(ctx), do: ObservedPolicy.read(ctx.claude, session(ctx.transcript))
  defp session(path), do: %{task_id: "task-1", native_id: @id, source_path: path}

  test "Codex's newest turn says what it runs with, in Codex's own words", ctx do
    rollout(ctx.rollout, [
      started("t1"),
      context("t1", %{"type" => "danger-full-access"}, "never"),
      started("t2"),
      context("t2", @writes, "on-request", "auto_review"),
      said("Counting the crates")
    ])

    assert codex(ctx) ==
             {:ok,
              %{
                "sandbox" => "workspace-write",
                "approval" => "on-request",
                "reviewer" => "auto_review",
                "network" => false
              }}
  end

  # Codex says it at the start of every turn, and in what the turn runs with only where its
  # owner had named one.
  test "Codex's mode is the one its newest turn started in", ctx do
    started_in = fn {"event_msg", began}, mode ->
      {"event_msg", Map.put(began, "collaboration_mode_kind", mode)}
    end

    ran = fn mode ->
      {"turn_context", held} = context("t2", @writes, "on-request")
      modes = %{"collaboration_mode" => %{"mode" => "default"}}

      rollout(ctx.rollout, [
        started_in.(started("t1"), "default"),
        context("t1", @writes, "on-request"),
        started_in.(started("t2"), mode),
        {"turn_context", Map.merge(held, modes)}
      ])

      {:ok, said} = codex(ctx)
      {said["mode"], Permissions.observed("codex", said).label}
    end

    assert ran.("plan") == {"plan", "Plan · Workspace write · You"}
    assert ran.("default") == {"default", "Workspace write · You"}
    assert ran.(nil) == {nil, "Workspace write · You"}
  end

  test "a policy of the owner's own making is custom, and what is not said is nil", ctx do
    granular = %{"granular" => %{"sandbox_approval" => false, "rules" => false}}
    rollout(ctx.rollout, [started("t1"), context("t1", %{"type" => "read-only"}, granular, nil)])

    assert codex(ctx) ==
             {:ok,
              %{
                "sandbox" => "read-only",
                "approval" => "custom",
                "reviewer" => nil,
                "network" => nil
              }}
  end

  test "a policy of a shape Fermix does not know says nothing", ctx do
    for policy <- ["of a later Codex", %{"type" => ""}, %{"type" => %{"of" => "a later one"}}] do
      rollout(ctx.rollout, [started("t1"), context("t1", policy, "never")])
      assert codex(ctx) == {:ok, nil}
    end
  end

  # What Codex tells beside the short name: the profile in effect, by its name
  # and with each place it reaches.
  defp profiled(ctx, sandbox, id, entries) do
    files = %{"type" => "restricted", "entries" => entries}

    beside(ctx, sandbox, %{
      "active_permission_profile" => id && %{"id" => id},
      "permission_profile" => %{"type" => "managed", "file_system" => files}
    })["sandbox"]
  end

  defp beside(ctx, sandbox, more) do
    {type, said} = context("t1", sandbox, "on-request")
    rollout(ctx.rollout, [started("t1"), {type, Map.merge(said, more)}])
    assert {:ok, %{"sandbox" => _} = values} = codex(ctx)
    values
  end

  defp place(access, "/" <> _ = path),
    do: %{"access" => access, "path" => %{"type" => "path", "path" => path}}

  defp place(access, kind),
    do: %{"access" => access, "path" => %{"type" => "special", "value" => %{"kind" => kind}}}

  test "a profile of the owner's own making is custom, whatever Codex's short name for it", ctx do
    entries = [place("read", "root"), place("write", "/orchard")]
    assert profiled(ctx, @writes, ":workspace", entries) == "workspace-write"
    assert profiled(ctx, @writes, nil, entries) == "workspace-write"
    assert profiled(ctx, @writes, "harvest", entries) == "custom"
    assert profiled(ctx, %{"type" => "read-only"}, "harvest", []) == "custom"
  end

  test "an access that writes past what Codex's short name says is custom", ctx do
    temporary = [place("write", "slash_tmp"), place("write", "tmpdir")]
    held = [place("read", "root"), place("read", "/orchard/.git"), place("deny", "/keys")]
    usual = [place("write", "/orchard") | temporary ++ held]
    assert profiled(ctx, @writes, ":workspace", usual) == "workspace-write"

    for everywhere <- [place("write", "root"), place("write", "/"), place("write", "barn")],
        do: assert(profiled(ctx, @writes, ":workspace", [everywhere | usual]) == "custom")

    # Read only is no place at all, and full access is all of them.
    reads = %{"type" => "read-only"}
    assert profiled(ctx, reads, ":read-only", held) == "read-only"
    assert profiled(ctx, reads, ":read-only", [place("write", "/orchard")]) == "custom"
    full = %{"type" => "danger-full-access"}
    assert profiled(ctx, full, nil, [place("write", "root")]) == "danger-full-access"
  end

  # Codex goes on calling an access a workspace with folders the owner added to it, and so does
  # its own menu. A place that is no folder's name is not one of those.
  test "a folder beside the session's own leaves the access what Codex calls it", ctx do
    access = fn roots, more ->
      beside(ctx, Map.put(@writes, "writable_roots", roots), more)["sandbox"]
    end

    named = ["/orchard", "/orchard/rows", "/barn", "/orchards"]
    listed = Enum.map(named, &place("write", &1))
    assert profiled(ctx, @writes, ":workspace", listed) == "workspace-write"
    for roots <- [[], nil, "/barn", named], do: assert(access.(roots, %{}) == "workspace-write")
    assert access.(["/orchard"], %{"cwd" => nil}) == "workspace-write"

    for root <- ["/", "/orchard/../barn", "barn", 7],
        do: assert(access.(["/orchard", root], %{}) == "custom")

    ran = beside(ctx, Map.put(@writes, "writable_roots", ["/barn"]), %{})
    assert Permissions.observed("codex", ran).label == "Workspace write · You"
  end

  # The list a terminal gave a session, which Code shows until its owner sends one of their own.
  test "the folders Codex's newest turn could write in are told by their paths", ctx do
    kept = fn sandbox, more ->
      beside(ctx, sandbox, more)
      assert {:ok, folders} = Codex.kept_folders(ctx.codex, session(ctx.rollout))
      folders
    end

    writes = &Map.put(@writes, "writable_roots", &1)
    entries = [place("write", "/silo"), place("read", "/keys"), place("write", "tmpdir")]
    files = %{"type" => "restricted", "entries" => entries}
    profile = %{"permission_profile" => %{"type" => "managed", "file_system" => files}}
    assert kept.(writes.(["/orchard", "/barn"]), %{}) == ["/orchard", "/barn"]
    assert kept.(writes.(["/barn"]), profile) == ["/barn", "/silo"]
    assert kept.(writes.(["/silo"]), profile) == ["/silo"]
    assert kept.(writes.(["/", "barn", 7, "/barn/../silo"]), %{}) == []
    assert kept.(@writes, %{}) == []
    # A turn that writes nowhere, or anywhere, says nothing of folders.
    for type <- ~w(read-only danger-full-access), do: assert(kept.(%{"type" => type}, %{}) == nil)

    rollout(ctx.rollout, [
      started("t1"),
      context("t1", writes.(["/barn"]), "never"),
      started("t2"),
      context("t2", writes.(["/silo"]), "never")
    ])

    assert Codex.kept_folders(ctx.codex, session(ctx.rollout)) == {:ok, ["/silo"]}
    rollout(ctx.rollout, [started("t1")])
    assert Codex.kept_folders(ctx.codex, session(ctx.rollout)) == {:ok, nil}
    gone = session(Path.join(Path.dirname(ctx.rollout), "#{@id}.jsonl"))
    assert {:error, _unread} = Codex.kept_folders(ctx.codex, gone)
  end

  test "a profile that is no list of places is custom, but for full access", ctx do
    unlisted = [
      %{"type" => "disabled"},
      %{"type" => "managed", "file_system" => %{"type" => "unrestricted", "entries" => []}},
      %{"type" => "managed", "file_system" => %{"type" => "restricted"}},
      "of a later Codex"
    ]

    for profile <- unlisted, name <- ~w(read-only workspace-write danger-full-access) do
      said = beside(ctx, %{"type" => name}, %{"permission_profile" => profile})["sandbox"]
      assert said == if(name == "danger-full-access", do: name, else: "custom")
    end

    none = %{"permission_profile" => nil}
    assert beside(ctx, %{"type" => "read-only"}, none)["sandbox"] == "read-only"
  end

  test "the network is told only where all the turn says of it agrees", ctx do
    network = fn access, more ->
      beside(ctx, Map.put(@writes, "network_access", access), more)["network"]
    end

    profile = &%{"permission_profile" => %{"type" => "managed", "network" => &1}}

    for {access, word, other} <- [
          {false, "restricted", "enabled"},
          {true, "enabled", "restricted"}
        ] do
      assert network.(access, %{}) == access
      assert network.(access, Map.put(profile.(word), "network", nil)) == access
      assert network.(access, profile.(other)) == nil
      assert network.(access, profile.(%{"of" => "a later Codex"})) == nil
      domains = %{"allowed_domains" => ["orchard.example"]}
      assert network.(access, Map.put(profile.(word), "network", domains)) == nil
    end

    assert network.(nil, profile.("restricted")) == nil
  end

  test "a word Codex left empty is not said", ctx do
    rollout(ctx.rollout, [started("t1"), context("t1", @writes, "", "")])
    assert {:ok, %{"approval" => nil, "reviewer" => nil} = values} = codex(ctx)
    assert %{label: "Workspace write", fields: fields} = Permissions.observed("codex", values)
    assert for(field <- fields, do: field.id) == ["sandbox", "network"]
  end

  # A turn writes its permissions again as it goes, after a compaction for one.
  test "the last permissions a turn wrote count", ctx do
    rollout(ctx.rollout, [
      started("t1"),
      context("t1", %{"type" => "read-only"}, "never"),
      context("t1", @writes, "never")
    ])

    assert {:ok, %{"sandbox" => "workspace-write"}} = codex(ctx)
  end

  test "an earlier turn's permissions are never given for the newest turn", ctx do
    rollout(ctx.rollout, [started("t1"), context("t1", @writes, "never"), started("t2")])
    assert codex(ctx) == {:ok, nil}

    rollout(ctx.rollout, [started("t2"), context("t1", @writes, "never")])
    assert codex(ctx) == {:ok, nil}
  end

  test "words of the conversation that look like the record are none", ctx do
    quoted = line(context("t1", %{"type" => "danger-full-access"}, "never"))

    rollout(ctx.rollout, [
      started("t1"),
      context("t1", @writes, "on-request"),
      said(quoted),
      {"response_item", %{"type" => "message", "text" => ~s("turn_context" "task_started")}}
    ])

    assert {:ok, %{"sandbox" => "workspace-write"}} = codex(ctx)
  end

  # Past two gigabytes, and none of it on the disk: the gap is a hole.
  test "a file of gigabytes is read from its end alone", ctx do
    rollout(ctx.rollout, [started("t1"), context("t1", @writes, "never")])
    far = 2_200_000_000
    ending = Enum.map([started("t2"), context("t2", %{"type" => "read-only"}, "never")], &line/1)
    {:ok, fd} = :file.open(ctx.rollout, [:read, :write, :raw, :binary])
    :ok = :file.pwrite(fd, far, ["\n" | ending])
    :ok = :file.close(fd)
    assert {:ok, %{"sandbox" => "read-only"}} = codex(ctx)

    # The turn has written more than a read goes back over.
    {:ok, fd} = :file.open(ctx.rollout, [:read, :write, :raw, :binary])
    :ok = :file.pwrite(fd, far + 70_000_000, ["\n", line(said("Counting the crates"))])
    :ok = :file.close(fd)
    assert codex(ctx) == {:ok, nil}
  end

  # Each line is shorter than the longest one read, so only the limit on a
  # whole read can hide what stands before them.
  test "a read goes back 64 MiB and no further", ctx do
    for {megabytes, says} <- [{60, "read-only"}, {68, nil}] do
      rollout(ctx.rollout, [started("t1"), context("t1", %{"type" => "read-only"}, "never")])
      from = File.stat!(ctx.rollout).size
      {:ok, fd} = :file.open(ctx.rollout, [:read, :write, :raw, :binary])

      for n <- 4..megabytes//4, do: :ok = :file.pwrite(fd, from + n * 1_048_576 - 1, "\n")
      :ok = :file.close(fd)
      assert {:ok, values} = codex(ctx)
      assert values["sandbox"] == says
    end
  end

  defp prompt(mode, more \\ %{}),
    do: Map.merge(%{"type" => "user", "sessionId" => @id, "permissionMode" => mode}, more)

  defp mode(mode, id \\ @id),
    do: %{"type" => "permission-mode", "permissionMode" => mode, "sessionId" => id}

  test "Claude Code's mode is its newest prompt's, its default one named as Code names it",
       ctx do
    answer = %{"type" => "assistant", "sessionId" => @id, "message" => %{"content" => []}}
    write(ctx.transcript, [prompt("plan"), prompt("default"), answer])
    assert claude(ctx) == {:ok, %{"mode" => "manual"}}

    write(ctx.transcript, [prompt("bypassPermissions")])
    assert claude(ctx) == {:ok, %{"mode" => "bypassPermissions"}}

    # One it cannot read is no reason to go by an older one.
    for unsaid <- ["", nil, 7] do
      write(ctx.transcript, [prompt("plan"), prompt(unsaid)])
      assert claude(ctx) == {:ok, nil}
    end
  end

  # The owner changed it in the terminal since, or a process of Fermix's that
  # ended late wrote its own.
  test "a mode written behind the newest prompt that is another leaves it unknown", ctx do
    helper = prompt("auto", %{"isSidechain" => true})

    for {behind, mode} <- [
          {[mode("default")], "manual"},
          {[mode("acceptEdits"), mode("default"), helper], "manual"},
          {[mode("acceptEdits", "another")], "manual"},
          {[mode("acceptEdits")], nil},
          {[mode("default"), helper, mode("acceptEdits")], nil},
          {[mode("")], nil}
        ] do
      write(ctx.transcript, [mode("plan"), prompt("default") | behind])
      assert claude(ctx) == {:ok, mode && %{"mode" => mode}}
    end
  end

  test "a mode of another session, of a helper or in the words of a message is none", ctx do
    write(ctx.transcript, [
      %{"type" => "user", "permissionMode" => "plan", "sessionId" => @id},
      %{"type" => "user", "permissionMode" => "auto", "sessionId" => "another"},
      %{"type" => "user", "permissionMode" => "auto", "sessionId" => @id, "isSidechain" => true},
      %{"type" => "user", "sessionId" => @id, "message" => %{"content" => ~s("permissionMode")}}
    ])

    assert claude(ctx) == {:ok, %{"mode" => "plan"}}
  end

  test "they are named as Code's own choices are, and in the agent's words where there is none" do
    label = fn agent, values -> Permissions.observed(agent, values).label end
    codex = %{"sandbox" => "workspace-write", "approval" => "on-request", "reviewer" => "user"}
    assert label.("codex", codex) == "Workspace write · You"
    assert label.("codex", %{codex | "reviewer" => nil}) == "Workspace write"
    open = %{codex | "sandbox" => "danger-full-access", "approval" => "never"}
    assert label.("codex", open) == "Full access · Never asks"
    # Who is asked is named only where Codex is known to ask.
    later = %{codex | "approval" => "always-allow"}
    assert label.("codex", later) == "Workspace write · always-allow"
    assert label.("codex", %{later | "approval" => nil}) == "Workspace write"

    for asks <- ~w(untrusted on-failure custom),
        do: assert(label.("codex", %{codex | "approval" => asks}) == "Workspace write · You")

    assert label.("claude", %{"mode" => "bypassPermissions"}) == "Bypass permissions"

    assert Permissions.observed("claude", %{"mode" => "of a later Claude"}) == %{
             label: "of a later Claude",
             fields: [%{id: "mode", label: "Mode", value: "of a later Claude"}]
           }

    for agent <- ~w(codex claude),
        do: assert(Permissions.observed(agent, nil) == %{label: "Not known", fields: []})
  end

  test "a file that says nothing, is gone or is no session's is not known", ctx do
    write(ctx.transcript, [%{"type" => "user", "sessionId" => @id}])
    assert claude(ctx) == {:ok, nil}

    assert {:error, _} = codex(ctx)
    outside = Path.join(ctx.codex.dir, "notes.jsonl")
    rollout(outside, [started("t1"), context("t1", @writes, "never")])

    # Another session's file, though Codex keeps it where this one's is.
    theirs = String.replace(ctx.rollout, @id, "0a1b2c3d-1111-4222-8333-000000000000")
    rollout(theirs, [started("t1"), context("t1", @writes, "never")])
    lost = %{session(theirs) | task_id: "task-lost"}
    assert {:error, _} = ObservedPolicy.read(ctx.codex, lost)
    known = fn -> assert ObservedPolicy.known(ctx.codex, lost, :warning) == nil end
    assert capture_log(known) =~ "cannot read what another app runs session task-lost with"
    assert {:error, _} = ObservedPolicy.read(ctx.codex, session(outside))
    assert ObservedPolicy.read(ctx.codex, session(nil)) == {:ok, nil}
  end
end
