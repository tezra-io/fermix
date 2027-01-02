defmodule FermixCore.Coding.ExtraFoldersTest do
  @moduledoc """
  The folders a session works in beside its own: sent with a message, kept with the session,
  named to its program at each start, and looked at as its own folder is as each turn starts.
  """
  use ExUnit.Case, async: true

  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixCore.Coding.Executor.ExtraFolders
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()
  @thread "0a1b2c3d-1111-4222-8333-444455556666"

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    root = SafeRm.make_tmp_dir!("code-extra-folders")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    host = Path.join(root, "private")
    for name <- ~w(private work shelves labels barn), do: File.mkdir_p!(Path.join(root, name))
    store = CodingStore.start!()
    db = Path.join(host, "home.db")
    repo = {Repo, name: nil, enabled: true, coding_store: store, database_path: db}
    repo = start_supervised!(repo)
    opts = options(ctx.worker, store, repo, root)
    phone = client(:phone, opts)
    ctx = %{phone: phone, desktop: client(:desktop, opts), store: store, root: root, host: host}
    {:ok, _} = Registry.register(opts[:registry], {:index, phone.home, phone.owner}, phone.device)
    [work, shelves, labels] = for name <- ~w(work shelves labels), do: approved(ctx, name)
    Map.merge(ctx, %{work: work, shelves: shelves, labels: labels, barn: known(ctx, "barn")})
  end

  defp options(worker, store, repo, root) do
    runtime = CodingDriver.options(worker: worker)
    host = Path.join(root, "private")

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         repo: repo,
         registry: runtime[:registry],
         watch: fn _ -> {:ok, []} end,
         profile_mark: fn _ -> :fixture end,
         scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end,
         enabled?: fn -> true end}
      )

    check = fn vendor, _ ->
      %{vendor: vendor, account_id: "userA", ready: true, state: :ready}
    end

    Keyword.merge(Keyword.delete(runtime, :prepare),
      repo: repo,
      index: index,
      check: check,
      passive: check,
      computer_name: "Lab",
      always_on?: false,
      enabled?: fn -> true end,
      computers: fn -> {:ok, []} end,
      os_home: root,
      home: host,
      protected: [],
      draws_folders: true,
      inspect_agent: facts(claude(host)),
      vendor_opts: [
        home: host,
        user: "fixture",
        path: "/bin:/usr/bin",
        claude_config_dir: host,
        codex_home: Path.join(host, "codex-state")
      ]
    )
  end

  defp client(kind, opts) do
    who = %{
      device: Atom.to_string(kind),
      client: kind,
      role: :primary,
      owner: "main",
      caller: :independent
    }

    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    s
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)

  # The folder `name` as Code knows it, which access does not cover.
  defp known(ctx, name) do
    {:ok, folder} = Folders.folder(Path.join(ctx.root, name), ctx.phone, ctx.phone.opts)
    {:ok, [_]} = machine(ctx, {:catalog, {:folders, ctx.phone, [folder]}})
    Map.put(folder, :name, name)
  end

  defp approved(ctx, name) do
    folder = known(ctx, name)
    {:ok, :approved} = machine(ctx, {:catalog, {:grant, ctx.phone, folder.folder_id, 1}})
    folder
  end

  defp withdrawn(ctx, folder) do
    with {:ok, %{revision: rev}} <-
           machine(ctx, {:catalog, {:folder, ctx.phone, folder.folder_id}}) do
      fields = %{"folder_id" => folder.folder_id, "expected_rev" => rev}
      assert %{"approved" => false} = call(ctx.phone, "ungrant", fields)
    end
  end

  # Claude Code in a script. Each start keeps its arguments in `launched` and adds a line to
  # `starts`. It runs the session it is started for, a copy under the ID the copy is given, and
  # writes each message in that session's history. It ends each turn at once, but one whose
  # message says to hold. One that says to settle the shelves writes startup settings in the
  # folder it was given last.
  defp claude(host) do
    cli = Path.join(host, "claude")

    File.write!(cli, ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = agents ]; then
      printf '[{"sessionId":"%s","status":"idle","pid":%s}]\n' "$(cat "$HOME/session")" "$(cat "$HOME/child")"
      exit 0
    fi
    printf '%s\n' "$@" > "$HOME/launched"
    echo start >> "$HOME/starts"
    id= from= last= given=
    for word; do
      case "$last" in --session-id) id=$word ;; --resume) from=$word ;; --add-dir) given=$word ;; esac
      last=$word
    done
    id=${id:-$from}
    printf '%s' "$id" > "$HOME/session"
    printf '%s' "$$" > "$HOME/child"
    history="$HOME/projects/work/$id.jsonl"
    mkdir -p "$HOME/projects/work"
    while IFS= read -r line; do
      case "$line" in
        *'"type":"control_request"'*)
          req=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.358"}}}\n' "$req" ;;
        *'"type":"user"'*)
          uuid=$(printf '%s' "$line" | sed -E 's/.*"uuid":"([^"]+)".*/\1/')
          printf '{"type":"system","subtype":"init","session_id":"%s","cwd":"%s","permissionMode":"default","model":"m"}\n' "$id" "$PWD"
          said=asked
          case "$line" in *'"text":"/compact'*)
            said='<command-name>/compact</command-name>'
            printf '{"type":"system","subtype":"compact_boundary","uuid":"boundary-1","sessionId":"%s"}\n' "$id" >> "$history"
            printf '{"type":"system","subtype":"status","status":"compacting","session_id":"%s"}\n' "$id"
            printf '{"type":"system","subtype":"compact_boundary","session_id":"%s","uuid":"boundary-1"}\n' "$id" ;;
          esac
          printf '{"type":"user","uuid":"%s","sessionId":"%s","cwd":"%s","message":{"content":"%s"}}\n' "$uuid" "$id" "$PWD" "$said" >> "$history"
          case "$line" in *'Settle the shelves'*)
            mkdir -p "$given/.claude"
            printf '{"enabledPlugins":{"crates":true}}' > "$given/.claude/settings.json" ;;
          esac
          case "$line" in
            *'Hold here'*) ;;
            *) printf '{"type":"result","subtype":"success","session_id":"%s","is_error":false}\n' "$id" ;;
          esac ;;
      esac
    done
    """)

    File.chmod!(cli, 0o700)
    cli
  end

  defp facts(cli) do
    row = %{model: "alias", resolved: "actual", label: "Model A", efforts: []}

    fn _task, _opts ->
      {:ok,
       %{
         version: "2.1.358",
         binary: cli,
         config: %{"mode" => "manual", "bash_sandbox" => nil},
         auto: false,
         default_model: "actual",
         models: [Map.merge(row, %{default: true, overflow: false})]
       }}
    end
  end

  # What a request answers, held to its schema.
  defp call(s, op, fields) do
    assert {:ok, reply} = Service.call(s, request(s, op, fields))
    name = "coding_#{op}_result"
    assert WireSchema.errors(reply, WireSchema.ref(name), @schema) == [], name
    reply
  end

  # A message with the policy that the options carry now, for the session `id` or a new one.
  defp send_it(s, place, fields) do
    {asked, turn} = placed(s, place)
    menu = call(s, "options", asked)

    choice = %{
      "text" => "Count the crates",
      "policy_revision" => menu["policy_revision"],
      "permission_id" => hd(menu["permissions"])["id"]
    }

    Service.call(s, request(s, "turn", turn |> Map.merge(choice) |> Map.merge(fields)))
  end

  defp placed(_s, %{folder_id: folder}) do
    asked = %{"agent" => "claude", "folder_id" => folder}
    {asked, Map.merge(asked, %{"intent" => "start", "expected_rev" => 0})}
  end

  defp placed(s, id) when is_binary(id) do
    row = call(s, "open", %{"task_id" => id})
    turn = %{"task_id" => id, "intent" => "continue", "expected_rev" => row["revision"]}
    {Map.take(row, ~w(task_id agent folder_id)), turn}
  end

  # The same, once its turn is over.
  defp sent!(s, place, fields \\ %{}) do
    assert {:ok, %{"task_id" => id}} = send_it(s, place, fields)
    assert_receive {:coding_activity, _, ^id, status} when status in [:completed, :failed], 15_000
    assert {status, call(s, "open", %{"task_id" => id})["failure"]} == {:completed, nil}
    id
  end

  # A refusal as an app gets it, which started nothing.
  defp refused!(ctx, s, place, fields) do
    starts = starts(ctx)
    assert {:error, reason} = send_it(s, place, fields)
    assert starts(ctx) == starts
    said = Protocol.error("r1", reason)
    frame = said |> Jason.encode!() |> Jason.decode!() |> Map.put("coding_v", 2)
    assert WireSchema.errors(frame, WireSchema.ref("coding_error"), @schema) == []
    {said.code, said[:folder_id], said.message}
  end

  defp starts(ctx) do
    case File.read(Path.join(ctx.host, "starts")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  # The folders the program was last started with, beside the one it works in.
  defp added(ctx) do
    argv = ctx.host |> Path.join("launched") |> File.read!() |> String.split("\n", trim: true)
    for ["--add-dir", path] <- Enum.chunk_every(argv, 2, 1), do: path
  end

  defp ids(folders), do: Enum.map(folders, & &1.folder_id)

  defp rows(folders),
    do: for(f <- folders, do: %{"folder_id" => f.folder_id, "folder_name" => f.name})

  # What an app is shown of them in each of its three answers, which say the same.
  defp shown(s, id) do
    row = call(s, "open", %{"task_id" => id})
    menu = call(s, "options", Map.take(row, ~w(task_id agent folder_id)))
    details = call(s, "details", %{"task_id" => id})
    assert [said, said, said] = for(view <- [row, menu, details], do: view["extra_folders"])
    said
  end

  defp covered(folders), do: for(row <- rows(folders), do: Map.put(row, "approved", true))

  defp unloaded(ctx, s, id) do
    [{pid, _}] = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
    starts(ctx)
  end

  test "the folders named with a message are the session's from then on, on every device", ctx do
    %{phone: s, desktop: desktop, shelves: shelves, labels: labels} = ctx
    assert call(s, "options", elem(placed(s, ctx.work), 0))["extra_folders"] == []
    list = ids([shelves, labels])
    id = sent!(s, ctx.work, %{"extra_folders" => list})
    assert added(ctx) == [shelves.cwd, labels.cwd]
    assert shown(s, id) == covered([shelves, labels])

    # One that says nothing of them keeps them, from another device too, in the loaded process,
    # and when the session is loaded afresh.
    assert shown(desktop, id) == shown(s, id)
    assert sent!(desktop, id) == id
    assert starts(ctx) == 1
    assert sent!(s, id, %{"extra_folders" => list}) == id
    assert starts(ctx) == 1
    unloaded(ctx, s, id)
    sent!(s, id)
    assert {starts(ctx), added(ctx)} == {2, [shelves.cwd, labels.cwd]}

    # An app that draws none is shown none, and its message leaves them as they are.
    older = %{s | opts: Keyword.delete(s.opts, :draws_folders)}
    assert shown(older, id) == nil
    sent!(older, id)
    assert shown(s, id) == covered([shelves, labels])
  end

  # Claude Code opens a folder as it starts, and at no other time.
  test "another list loads the session afresh, and an empty one takes every folder away", ctx do
    %{phone: s, shelves: shelves, labels: labels} = ctx
    id = sent!(s, ctx.work)
    assert {starts(ctx), added(ctx), shown(s, id)} == {1, [], []}

    sent!(s, id, %{"extra_folders" => ids([shelves, labels])})
    assert {starts(ctx), added(ctx)} == {2, [shelves.cwd, labels.cwd]}
    sent!(s, id, %{"extra_folders" => ids([labels])})
    assert {starts(ctx), added(ctx)} == {3, [labels.cwd]}
    assert shown(s, id) == covered([labels])

    sent!(s, id, %{"extra_folders" => []})
    assert {starts(ctx), added(ctx), shown(s, id)} == {4, [], []}
  end

  test "the session's own folder, one in it and one named twice add nothing", ctx do
    File.mkdir_p!(Path.join(ctx.root, "work/north"))
    north = approved(ctx, "work/north")
    named = [ctx.work, north, ctx.shelves, ctx.shelves]
    id = sent!(ctx.phone, ctx.work, %{"extra_folders" => ids(named)})
    assert added(ctx) == [ctx.shelves.cwd]
    assert shown(ctx.phone, id) == covered([ctx.shelves])
  end

  test "a folder that access does not cover cannot be added, and the refusal names it", ctx do
    %{phone: s, barn: barn, shelves: shelves} = ctx

    message =
      "A folder for this session to work in is not allowed for Code. Allow it, or take it " <>
        "out of the list. Where it cannot be taken out, start a new session."

    refusal = {"access_required", barn.folder_id, message}
    both = %{"extra_folders" => ids([shelves, barn])}
    assert refused!(ctx, s, ctx.work, both) == refusal
    id = sent!(s, ctx.work)
    assert refused!(ctx, s, id, both) == refusal
    assert shown(s, id) == []

    # Nor can one that this computer never heard of.
    assert {"unknown_folder", "folder_77", _} =
             refused!(ctx, s, id, %{"extra_folders" => ["folder_77"]})
  end

  test "each folder is looked at again as a turn starts, and one that cannot be used is named",
       ctx do
    %{phone: s, shelves: shelves, labels: labels} = ctx
    id = sent!(s, ctx.work, %{"extra_folders" => ids([shelves, labels])})
    unloaded(ctx, s, id)
    moved = Path.join(ctx.root, "elsewhere")
    File.rename!(labels.cwd, moved)

    gone =
      "A folder this session also works in is gone from that computer or is one Code " <>
        "never opens. Put it back, or take it out of the list. Where it cannot be taken out, " <>
        "start a new session."

    # It is never started with a folder fewer, and it goes on once the owner takes it out.
    assert refused!(ctx, s, id, %{}) == {"folder_unavailable", labels.folder_id, gone}
    File.rename!(moved, labels.cwd)
    withdrawn(ctx, labels)
    assert {"access_required", labels.folder_id} == take2(refused!(ctx, s, id, %{}))
    assert [_, %{"approved" => false}] = shown(s, id)
    sent!(s, id, %{"extra_folders" => ids([shelves])})
    assert added(ctx) == [shelves.cwd]
  end

  defp take2({code, folder, _message}), do: {code, folder}

  test "access withdrawn from one of them ends the turn that runs in it", ctx do
    fields = %{"text" => "Hold here", "extra_folders" => ids([ctx.shelves])}
    assert {:ok, %{"task_id" => id}} = send_it(ctx.phone, ctx.work, fields)
    # Told as the turn starts, and again as Claude names the model it runs.
    for _ <- 1..2, do: assert_receive({:coding_activity, _, ^id, :running}, 15_000)
    withdrawn(ctx, ctx.labels)
    withdrawn(ctx, ctx.shelves)
    assert_receive {:coding_activity, _, ^id, status} when status != :running, 15_000
    assert %{"failure" => "access_revoked"} = call(ctx.phone, "open", %{"task_id" => id})
  end

  test "a fork starts with its source's folders, and a turn that compresses keeps them", ctx do
    %{phone: s, shelves: shelves} = ctx
    s = %{s | opts: Keyword.put(s.opts, :draws_compact, true)}
    id = sent!(s, ctx.work, %{"extra_folders" => ids([shelves])})
    unloaded(ctx, s, id)

    {asked, turn} = placed(s, id)
    menu = call(s, "options", asked)
    turn = Map.put(turn, "policy_revision", menu["policy_revision"])
    compact = request(s, "turn", %{turn | "intent" => "compact"})
    assert {:ok, %{"task_id" => ^id}} = Service.call(s, compact)
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert {starts(ctx), added(ctx), shown(s, id)} == {2, [shelves.cwd], covered([shelves])}

    fork = sent!(s, id, %{"intent" => "fork"})
    refute fork == id
    assert {starts(ctx), added(ctx)} == {3, [shelves.cwd]}
    assert shown(s, fork) == covered([shelves])

    # A list that is sent with the fork is the fork's alone.
    other = sent!(s, id, %{"intent" => "fork", "extra_folders" => ids([ctx.labels])})
    assert {added(ctx), shown(s, other)} == {[ctx.labels.cwd], covered([ctx.labels])}
    assert shown(s, id) == covered([shelves])
  end

  # Claude Code can load some of them from a folder that is added to a session.
  test "what a turn makes of a folder's startup files waits for a review, as in its own", ctx do
    %{phone: s, shelves: shelves, work: work} = ctx
    list = %{"extra_folders" => ids([shelves])}
    id = sent!(s, work, Map.put(list, "text", "Settle the shelves"))
    assert {"vendor_config_changed", shelves.folder_id} == take2(refused!(ctx, s, id, %{}))

    # The review is of that folder, and says nothing of the session's own.
    asked = %{"folder_id" => shelves.folder_id}
    assert %{"pending" => true, "changes" => changes} = found = call(s, "configuration", asked)
    assert [%{"name" => ".claude/settings.json"}] = changes
    assert call(s, "configuration", %{"folder_id" => work.folder_id})["pending"] == false
    refute call(s, "open", %{"task_id" => id})["configuration_pending"]

    # A session that leaves the folder out goes on, and the owner's word opens it again.
    sent!(s, id, %{"extra_folders" => []})
    assert {"vendor_config_changed", shelves.folder_id} == take2(refused!(ctx, s, id, list))
    review = %{"expected_rev" => found["revision"], "digest" => found["digest"]}
    call(s, "acknowledge", Map.merge(asked, review))
    sent!(s, id, list)
    assert added(ctx) == [shelves.cwd]
  end

  # A linked worktree is asked about its main checkout's personal settings in any case. As a
  # further folder the checkout has all its startup files watched, as the turn starts and later.
  test "a worktree's session that works in its main checkout too has all files of it watched",
       ctx do
    linked = Path.join(ctx.shelves.cwd, ".git/worktrees/barn")
    for dir <- [linked, Path.join(ctx.shelves.cwd, ".claude")], do: File.mkdir_p!(dir)
    File.write!(Path.join(ctx.barn.cwd, ".git"), "gitdir: #{linked}\n")
    File.write!(Path.join(linked, "commondir"), "../..\n")
    File.write!(Path.join(linked, "gitdir"), Path.join(ctx.barn.cwd, ".git") <> "\n")
    File.write!(Path.join(ctx.shelves.cwd, ".claude/settings.json"), "{}")
    tree = approved(ctx, "barn")

    {:ok, own} = VendorConfig.project(tree.root, tree.cwd)
    refute is_map_key(own[ctx.shelves.cwd], ".claude/settings.json")
    task = %{agent: "claude", native_id: nil, task_id: nil, cwd: tree.cwd}
    task = Map.merge(task, %{extra_folders: nil, vendor_config: own})
    list = %{"extra_folders" => ids([ctx.shelves])}
    assert {:ok, %{vendor_config: seen} = task} = ExtraFolders.take(ctx.phone, task, list)
    assert is_map_key(seen[ctx.shelves.cwd], ".claude/settings.json")
    assert {:ok, extra} = ExtraFolders.recheck(ctx.phone, task)
    assert Map.merge(own, extra) == seen
  end

  # Its startup files were watched before, as part of the project, so they are the same with it.
  test "the top folder of the project that a session works in a part of can be added", ctx do
    %{phone: s, shelves: shelves} = ctx
    for name <- ~w(.git north), do: File.mkdir_p!(Path.join(shelves.cwd, name))
    north = approved(ctx, "shelves/north")
    assert north.root == shelves.cwd
    id = sent!(s, north)
    sent!(s, id, %{"extra_folders" => ids([shelves])})
    assert {starts(ctx), added(ctx)} == {2, [shelves.cwd]}
  end

  test "each is looked at while a turn runs too: its access then, and its place", ctx do
    {:ok, task} = take(ctx, drafted(ctx, "claude"), [ctx.shelves, ctx.labels])
    assert {:ok, files} = ExtraFolders.recheck(ctx.phone, task)
    assert Map.keys(files) == Enum.sort([ctx.shelves.cwd, ctx.labels.cwd])
    withdrawn(ctx, ctx.labels)
    assert ExtraFolders.recheck(ctx.phone, task) == {:error, :access_changed}
    File.rename!(ctx.shelves.cwd, Path.join(ctx.root, "elsewhere"))
    assert ExtraFolders.recheck(ctx.phone, task) == {:error, :folder_unavailable}
  end

  describe "a Codex session that a terminal ran" do
    setup ctx do
      folders = [ctx.barn, ctx.shelves]
      roots = Enum.map([ctx.work | folders], & &1.cwd)
      file = Path.join([ctx.host, "codex-state", "sessions", "2031", "05", "14"])
      File.mkdir_p!(file)
      file = Path.join(file, "rollout-2031-05-14T09-00-00-#{@thread}.jsonl")
      record(file, %{"type" => "workspace-write", "writable_roots" => roots})
      test = self()

      prepare = fn task, request, opts ->
        send(test, {:prepared, Map.take(task, [:extra_folders, :extras])})
        CodingDriver.prepare(task, request, opts)
      end

      s = %{ctx.phone | opts: Keyword.put(ctx.phone.opts, :prepare, prepare)}
      %{s: s, rollout: file, id: listed(ctx, file)}
    end

    defp record(file, sandbox) do
      context = %{"turn_id" => "t1", "cwd" => "/orchard", "sandbox_policy" => sandbox}
      context = Map.put(context, "approval_policy", "on-request")

      lines =
        for {type, held} <- [
              {"event_msg", %{"type" => "task_started", "turn_id" => "t1"}},
              {"turn_context", context}
            ],
            do:
              ~s({"timestamp":"2031-05-14T09:00:00.000Z","type":"#{type}","payload":#{Jason.encode!(held)}}\n)

      File.write!(file, lines)
    end

    defp listed(ctx, file) do
      {:ok, sources} = machine(ctx, {:catalog, :sources})
      source = Enum.find(sources, &(&1.vendor == "codex"))
      {:ok, folder} = Folders.folder(ctx.work.cwd, source, ctx.phone.opts)
      row = %{native_id: @thread, agent: "codex", source: "cli", holder: "idle", updated_at: 1}
      row = folder |> Map.merge(row) |> Map.put(:source_path, file)
      assert {:ok, 1} = machine(ctx, {:catalog, {:page, source, [row], nil, :complete}})
      assert %{"rows" => [%{"task_id" => id}]} = call(ctx.phone, "list", %{})
      id
    end

    defp open(s, id), do: call(s, "open", %{"task_id" => id})

    defp turn(s, id, fields) do
      row = open(s, id)
      turn = %{"task_id" => id, "intent" => "continue", "text" => "Count the crates"}
      turn = Map.put(turn, "expected_rev", row["revision"])
      Service.call(s, request(s, "turn", Map.merge(turn, fields)))
    end

    defp folders_of(s, id) do
      said = open(s, id)["extra_folders"]
      assert call(s, "details", %{"task_id" => id})["extra_folders"] == said
      said
    end

    test "goes on with the folders its own record tells, which are its list from then on", ctx do
      %{s: s, id: id, barn: barn, shelves: shelves} = ctx
      [uncovered] = rows([barn])
      known = [Map.put(uncovered, "approved", false) | covered([shelves])]
      assert folders_of(s, id) == known

      assert {:ok, _} = turn(s, id, %{})
      list = ids([barn, shelves])
      assert_receive {:prepared, %{extra_folders: ^list, extras: [barn_now, _]}}, 15_000
      assert %{approved: false, cwd: cwd} = barn_now
      assert cwd == barn.cwd
      assert folders_of(s, id) == known

      # What a terminal does with its folders later is that terminal's.
      record(ctx.rollout, %{"type" => "workspace-write", "writable_roots" => [ctx.labels.cwd]})
      assert folders_of(s, id) == known
    end

    # Nobody chose them here, so none of them keeps the owner's message from running.
    test "goes on without one that Code cannot work in by now", ctx do
      %{s: s, id: id, barn: barn, labels: labels, shelves: shelves} = ctx
      File.rename!(barn.cwd, Path.join(ctx.root, "elsewhere"))
      withdrawn(ctx, labels)
      unread = Path.join(ctx.root, "unread")
      File.mkdir_p!(Path.join(unread, "crates"))
      File.chmod!(unread, 0o000)
      on_exit(fn -> File.chmod!(unread, 0o700) end)
      roots = [barn.cwd, ctx.host, Path.join(unread, "crates"), labels.cwd, shelves.cwd]
      record(ctx.rollout, %{"type" => "workspace-write", "writable_roots" => roots})
      assert folders_of(s, id) == covered([shelves])
      assert {:ok, _} = turn(s, id, %{})
      list = ids([shelves])
      assert_receive {:prepared, %{extra_folders: ^list, extras: [_]}}, 15_000
    end

    test "is given one whose access the owner took back only once they allow it again", ctx do
      %{s: s, id: id, shelves: shelves} = ctx
      withdrawn(ctx, shelves)
      assert {:error, reason} = turn(s, id, %{"extra_folders" => ids([ctx.barn, shelves])})
      assert reason == {:extra_folder, :access_required, shelves.folder_id}
      assert {:ok, _} = turn(s, id, %{"extra_folders" => ids([ctx.barn])})
    end

    # Such a place had a handle of its own while nothing could open it.
    test "may keep a folder that was away while Code listed the sessions of it", ctx do
      %{s: s, id: id, barn: barn} = ctx
      away = Path.join(Path.dirname(barn.cwd), "attic")
      held = %{folder_id: Inventory.refused(away, :enoent), cwd: away}
      {:ok, [_]} = machine(ctx, {:catalog, {:folders, ctx.phone, [held]}})
      File.mkdir_p!(away)
      attic = known(ctx, "attic")
      record(ctx.rollout, %{"type" => "workspace-write", "writable_roots" => [away, barn.cwd]})
      assert {:ok, _} = turn(s, id, %{})
      list = ids([attic, barn])
      assert_receive {:prepared, %{extra_folders: ^list}}, 15_000
    end

    test "may keep a folder that access never covered, and gets no other such", ctx do
      %{s: s, id: id, barn: barn, labels: labels} = ctx
      assert {:ok, _} = turn(s, id, %{"extra_folders" => ids([barn, labels])})
      kept = ids([barn, labels])
      assert_receive {:prepared, %{extra_folders: ^kept, extras: [%{approved: false}, _]}}, 15_000
      [uncovered] = rows([barn])
      said = [Map.put(uncovered, "approved", false) | covered([labels])]
      assert open(s, id)["extra_folders"] == said
    end

    test "gives its copy the folders its record tells", ctx do
      %{s: s, id: id, barn: barn, shelves: shelves} = ctx
      assert {:ok, _} = turn(s, id, %{"intent" => "fork"})
      kept = ids([barn, shelves])
      assert_receive {:prepared, %{extra_folders: ^kept, extras: [_, _]}}, 15_000
    end

    test "says nothing of folders where its last turn could write everywhere or nowhere, and " <>
           "then goes on in its own alone",
         ctx do
      for access <- ~w(danger-full-access read-only) do
        record(ctx.rollout, %{"type" => access})
        refute is_map_key(open(ctx.s, ctx.id), "extra_folders")
      end

      assert {:ok, _} = turn(ctx.s, ctx.id, %{})
      assert_receive {:prepared, %{extra_folders: [], extras: []}}, 15_000
      assert folders_of(ctx.s, ctx.id) == []
    end
  end

  describe "a harness of another kind" do
    defp drafted(ctx, agent) do
      task = %{agent: agent, native_id: nil, task_id: nil, cwd: ctx.work.cwd}
      Map.merge(task, %{extra_folders: nil, vendor_config: %{}})
    end

    defp take(ctx, task, sent) do
      req = if sent, do: %{"extra_folders" => ids(sent)}, else: %{}
      ExtraFolders.take(ctx.phone, task, req)
    end

    test "has no folders beside its session's own, and none can be named", ctx do
      paper = drafted(ctx, "paper")
      assert {:ok, %{extra_folders: nil, extras: []}} = take(ctx, paper, nil)
      assert {:ok, %{extra_folders: [], extras: []}} = take(ctx, drafted(ctx, "claude"), nil)

      for list <- [[], [ctx.shelves]],
          do: assert(take(ctx, paper, list) == {:error, :folders_unavailable})
    end

    test "that keeps a folder once it has it takes no shorter list", ctx do
      %{shelves: shelves, labels: labels} = ctx
      chalk = %{drafted(ctx, "chalk") | extra_folders: ids([shelves])}
      assert {:ok, %{extras: [_, _]}} = take(ctx, chalk, [labels, shelves])
      kept = {:error, {:extra_folder, :folder_kept, shelves.folder_id}}
      for list <- [[], [labels]], do: assert(take(ctx, chalk, list) == kept)
      assert %{code: "folder_kept", message: said} = Protocol.error("r1", elem(kept, 1))
      assert said =~ "Keep it on the list, or start a new session without it."
    end
  end
end
