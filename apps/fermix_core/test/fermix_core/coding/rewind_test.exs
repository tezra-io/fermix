defmodule FermixCore.Coding.RewindTest do
  @moduledoc """
  Going back to an earlier message of the owner's: the next one goes in where that one stood,
  in the session or in a copy of it, and the history an app reads follows. And what stands
  beside that: the files given back, and a look at what either would take.
  """
  use ExUnit.Case, async: true

  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    root = SafeRm.make_tmp_dir!("code-rewind")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    host = Path.join(root, "private")
    for name <- ~w(private work), do: File.mkdir_p!(Path.join(root, name))
    store = CodingStore.start!()
    db = Path.join(host, "home.db")
    repo = {Repo, name: nil, enabled: true, coding_store: store, database_path: db}
    s = client(options(ctx.worker, store, start_supervised!(repo), root))
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, s.device)
    {:ok, work} = Folders.folder(Path.join(root, "work"), s, s.opts)
    machine = &MachineStore.operation({:catalog, &1}, server: store)
    {:ok, [%{revision: rev}]} = machine.({:folders, s, [work]})
    {:ok, :approved} = machine.({:grant, s, work.folder_id, rev})
    %{s: s, work: work, root: root, host: host, store: store}
  end

  defp options(worker, store, repo, root) do
    runtime = CodingDriver.options(worker: worker)
    host = Path.join(root, "private")
    cli = claude(host)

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

    check = fn vendor, _ -> %{vendor: vendor, account_id: "userA", ready: true, state: :ready} end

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
      draws_rewind: true,
      draws_compact: true,
      inspect_agent: facts(cli),
      vendor_opts: [
        find_executable: fn name -> if name == "claude", do: cli end,
        home: host,
        user: "fixture",
        path: "/bin:/usr/bin",
        claude_config_dir: host
      ]
    )
  end

  defp client(opts) do
    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    s
  end

  # Claude Code in a script. Each start keeps its arguments in `launched` and adds a line to
  # `starts`. It writes each message and its reply in the session's history, each row under the
  # one before it, and the first of a start under the reply that it was told to go back to. A
  # copy is the session's rows to there, under an ID of its own. It ends each turn at once.
  # It knows the files of any message (`changed`), unless there is a `no-files`, and says so only
  # in a process that was told to keep them. One that is only asked leaves `looked` and nothing
  # else, and what each was asked of files is in `files-asked`.
  defp claude(host) do
    cli = Path.join(host, "claude")

    File.write!(cli, ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = agents ]; then
      printf '[{"sessionId":"%s","status":"idle","pid":%s}]\n' "$(cat "$HOME/session")" "$(cat "$HOME/child")"
      exit 0
    fi
    started=launched
    for word; do [ "$word" != --no-session-persistence ] || started=looked; done
    printf '%s\n' "$@" > "$HOME/$started"
    id= from= at= last=
    for word; do
      case "$last" in --session-id) id=$word ;; --resume) from=$word ;; --resume-session-at) at=$word ;; esac
      last=$word
    done
    id=${id:-$from}
    if [ "$started" = launched ]; then
      echo start >> "$HOME/starts"
      printf '%s' "$id" > "$HOME/session"
      printf '%s' "$$" > "$HOME/child"
    fi
    mkdir -p "$HOME/projects/work"
    history="$HOME/projects/work/$id.jsonl"
    if [ -n "$from" ]; then
      said="$HOME/projects/work/$from.jsonl"
      if [ -n "$at" ] && [ -e "$HOME/refuses" ]; then
        no="No message found with message.uuid of: $at"
        printf '{"type":"result","subtype":"error_during_execution","is_error":true,"session_id":"%s","errors":["%s"]}\n' "$id" "$no"
        echo "$no" >&2; exit 1
      fi
      if [ "$id" != "$from" ]; then
        sed "s/$from/$id/g${at:+;/\"uuid\":\"$at\"/q}" "$said" > "$history"
      fi
      at=${at:-$(tail -n 1 "$said" | sed -E 's/.*"uuid":"([^"]+)".*/\1/')}
    fi
    row() {
      parent=null
      [ -z "$at" ] || parent="\"$at\""
      printf '{"type":"%s","uuid":"%s","parentUuid":%s,"sessionId":"%s","cwd":"%s"%s}\n' "$1" "$2" "$parent" "$id" "$PWD" "$3" >> "$history"
      at=$2
    }
    files() {
      [ "${CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING:-}" = 1 ] || exit 9
      if [ -e "$HOME/no-files" ]; then
        printf '{"canRewind":false,"error":"No file checkpoint found for this message."}'
      elif [ "$started" = looked ]; then
        printf '{"canRewind":true,"filesChanged":%s,"insertions":12,"deletions":3}' "$(cat "$HOME/changed")"
      else
        printf '{"canRewind":true,"skippedLinks":%s}' "$(cat "$HOME/links" 2>/dev/null || echo 0)"
      fi
    }
    while IFS= read -r line; do
      case "$line" in
        *'"rewind_files"'*)
          printf '%s\n' "$line" >> "$HOME/files-asked"
          req=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$req" "$(files)" ;;
        *'"type":"control_request"'*)
          req=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
          printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.358"}}}\n' "$req" ;;
        *'"type":"user"'*)
          uuid=$(printf '%s' "$line" | sed -E 's/.*"uuid":"([^"]+)".*/\1/')
          text=$(printf '%s' "$line" | sed -E 's/.*"text":"([^"]*)".*/\1/')
          printf '{"type":"system","subtype":"init","session_id":"%s","cwd":"%s","permissionMode":"default","model":"m"}\n' "$id" "$PWD"
          case "$text" in
            /compact*)
              at=
              row system "boundary-$uuid" ',"subtype":"compact_boundary"'
              printf '{"type":"system","subtype":"status","status":"compacting","session_id":"%s"}\n' "$id"
              printf '{"type":"system","subtype":"compact_boundary","session_id":"%s","uuid":"boundary-%s"}\n' "$id" "$uuid" ;;
            *)
              row user "$uuid" ",\"message\":{\"content\":\"$text\"}"
              row assistant "reply-$uuid" ",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Done: $text\"}]}" ;;
          esac
          printf '{"type":"result","subtype":"success","session_id":"%s","is_error":false}\n' "$id" ;;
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
  defp sent!(s, place, text, fields \\ %{}) do
    assert {:ok, %{"task_id" => id}} = send_it(s, place, Map.put(fields, "text", text))
    over!(s, id)
  end

  defp over!(s, id) do
    assert_receive {:coding_activity, _, ^id, status} when status in [:completed, :failed], 15_000
    assert {status, call(s, "open", %{"task_id" => id})["failure"]} == {:completed, nil}
    id
  end

  # A session of these messages, each answered.
  defp told!(ctx, [first | rest]) do
    id = sent!(ctx.s, ctx.work, first)
    for text <- rest, do: sent!(ctx.s, id, text)
    id
  end

  # A refusal as an app gets it, which started nothing and left the session as it was.
  defp refused!(ctx, id, fields) do
    {starts, before} = {starts(ctx), stands(ctx.s, id)}
    assert {:error, reason} = send_it(ctx.s, id, Map.put(fields, "text", "Burn them"))
    assert {starts(ctx), stands(ctx.s, id)} == {starts, before}
    frame = Protocol.error("r1", reason) |> Jason.encode!() |> Jason.decode!()
    frame = Map.put(frame, "coding_v", 2)
    assert WireSchema.errors(frame, WireSchema.ref("coding_error"), @schema) == []
    frame["code"]
  end

  # The session as an app opens it, without what the app's tail of it has read by then.
  defp stands(s, id),
    do: s |> call("open", %{"task_id" => id}) |> Map.drop(~w(items seq resync tail))

  defp starts(ctx) do
    ctx.host |> Path.join("starts") |> File.read!() |> String.split("\n", trim: true) |> length()
  end

  # What the program was last started with of the session and the place in it.
  defp launched(ctx) do
    argv = ctx.host |> Path.join("launched") |> File.read!() |> String.split("\n", trim: true)
    words = ~w(--resume --resume-session-at --fork-session)
    for [word, next] <- Enum.chunk_every(argv, 2, 1, [""]), word in words, do: {word, next}
  end

  defp history(s, id), do: call(s, "history", %{"task_id" => id})["items"]

  # The owner's messages in it, in their order, and the ID of one of them.
  defp asked(s, id), do: for(%{"kind" => "user"} = item <- history(s, id), do: item["text"])

  defp item(s, id, text) do
    assert %{"item_id" => item} = Enum.find(history(s, id), &(&1["text"] == text))
    item
  end

  defp back(s, id, text), do: %{"before_item_id" => item(s, id, text)}

  defp loaded(ctx, id) do
    assert [{pid, _}] =
             Registry.lookup(
               ctx.s.opts[:active],
               {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
             )

    pid
  end

  test "a message that names an earlier one goes in where that one stood", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them", "Label them"])
    kept = loaded(ctx, id)
    native = ctx.host |> Path.join("session") |> File.read!()
    "reply-" <> _ = reply = reply_to(ctx, native, "Count the crates")

    # Claude Code is told of the place as it starts, and at no other time.
    assert sent!(s, id, "Weigh them", back(s, id, "Stack them")) == id
    refute loaded(ctx, id) == kept
    assert launched(ctx) == [{"--resume", native}, {"--resume-session-at", reply}]
    assert asked(s, id) == ["Count the crates", "Weigh them"]
    assert List.last(history(s, id))["text"] == "Done: Weigh them"

    # The next one goes on from there, in the process that is at rest there.
    opened = loaded(ctx, id)
    sent!(s, id, "Carry them in")
    assert {loaded(ctx, id), starts(ctx)} == {opened, 2}
    assert asked(s, id) == ["Count the crates", "Weigh them", "Carry them in"]
  end

  defp reply_to(ctx, native, text), do: "reply-" <> uuid(ctx, native, text)

  # What Claude Code calls the message of that text.
  defp uuid(ctx, native, text) do
    rows = ctx |> kept(native) |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    Enum.find(rows, &(&1["message"]["content"] == text))["uuid"]
  end

  defp kept(ctx, native),
    do: File.read!(Path.join([ctx.host, "projects/work", native <> ".jsonl"]))

  # An app that has the session open was sent what a terminal wrote there. It opens the session
  # again as the turn that goes back ends.
  test "what was taken back is in nothing that an opened session shows", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates"])
    unload!(ctx, id)
    typed!(ctx, "Stack them")
    assert_receive {:coding_tail, _, ^id, _, seq} when is_integer(seq), 15_000
    shown = fn -> for i <- call(s, "live", %{"task_id" => id})["items"], do: i["text"] end
    assert "Stack them" in shown.()

    sent!(s, id, "Weigh them", back(s, id, "Stack them"))
    refute "Stack them" in shown.()
    opened = call(s, "open", %{"task_id" => id})
    refute Enum.any?(opened["items"], &(&1["text"] =~ "Stack them"))
    assert asked(s, id) == ["Count the crates", "Weigh them"]
  end

  # A message and its reply, as a terminal writes them under the last there.
  defp typed!(ctx, text) do
    native = ctx.host |> Path.join("session") |> File.read!()
    rows = ctx |> kept(native) |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    row = rows |> List.last() |> Map.take(~w(sessionId cwd))
    [message, reply] = for name <- ~w(typed answered), do: "#{name}-#{length(rows)}"
    user = %{type: "user", uuid: message, parentUuid: List.last(rows)["uuid"]}
    user = Map.put(user, :message, %{content: text})
    said = %{type: "assistant", uuid: reply, parentUuid: message}
    said = Map.put(said, :message, %{content: [%{type: "text", text: "Done: " <> text}]})
    lines = for r <- [user, said], do: Jason.encode!(Map.merge(row, r)) <> "\n"
    File.write!(Path.join([ctx.host, "projects/work", native <> ".jsonl"]), lines, [:append])
  end

  test "a copy goes on from before it, and the session stays whole", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them", "Label them"])
    native = ctx.host |> Path.join("session") |> File.read!()
    reply = reply_to(ctx, native, "Stack them")
    fields = Map.put(back(s, id, "Label them"), "intent", "fork")
    fork = sent!(s, id, "Weigh them", fields)
    refute fork == id
    # The copy's own ID stands after the word that makes it one.
    assert [{"--resume", ^native}, {"--fork-session", _}, {"--resume-session-at", ^reply}] =
             launched(ctx)

    assert asked(s, fork) == ["Count the crates", "Stack them", "Weigh them"]
    assert asked(s, id) == ["Count the crates", "Stack them", "Label them"]
  end

  test "a message that cannot be gone back to is refused, and nothing starts", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    [_first, reply | _] = history(s, id)
    gone = back(s, id, "Stack them")
    sent!(s, id, "Weigh them", gone)

    for {named, fields} <- [
          {"the first, before which Claude Code has no place", back(s, id, "Count the crates")},
          {"a reply", %{"before_item_id" => reply["item_id"]}},
          {"one that was taken back", gone},
          {"one that never was", %{"before_item_id" => "item_77"}}
        ],
        intent <- ~w(continue fork) do
      assert refused!(ctx, id, Map.put(fields, "intent", intent)) == "rewind_unavailable", named
    end
  end

  # Claude Code takes the session itself back to no place before its last compaction.
  test "past a compaction only a copy goes back", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    assert {:ok, %{"task_id" => ^id}} = send_it(s, id, %{"intent" => "compact"})
    over!(s, id)
    for text <- ["Label them", "Weigh them"], do: sent!(s, id, text)

    past = back(s, id, "Stack them")
    assert refused!(ctx, id, past) == "rewind_copy_only"
    fork = sent!(s, id, "Carry them in", Map.put(past, "intent", "fork"))
    assert asked(s, fork) == ["Count the crates", "Carry them in"]
    sent!(s, id, "Carry them in", back(s, id, "Weigh them"))
    assert asked(s, id) == ["Count the crates", "Stack them", "Label them", "Carry them in"]
  end

  # Claude Code says so as it starts, before it reads any message.
  test "a place that Claude Code does not find ends the turn, and the message was not sent",
       ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    File.write!(Path.join(ctx.host, "refuses"), "")
    fields = Map.put(back(s, id, "Stack them"), "text", "Weigh them")
    assert {:ok, %{"task_id" => ^id}} = send_it(s, id, fields)
    assert_receive {:coding_activity, _, ^id, status} when status in [:completed, :failed], 15_000
    row = call(s, "open", %{"task_id" => id})
    assert %{"failure" => "not_rewound", "vendor_message" => "No message found" <> _} = row
    assert asked(s, id) == ["Count the crates", "Stack them"]
  end

  test "a session that another app has open takes the copy alone", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    unload!(ctx, id)
    back = back(s, id, "Stack them")
    assert "restore_files" in call(s, "open", %{"task_id" => id})["allowed_actions"]
    opened_elsewhere(ctx)
    assert refused!(ctx, id, back) in ~w(external_writer held_elsewhere)
    refute "restore_files" in call(s, "open", %{"task_id" => id})["allowed_actions"]
    assert {:error, reason} = send_it(s, id, files_of(back))
    assert Protocol.error("r1", reason).code in ~w(external_writer held_elsewhere)
    assert file_requests(ctx) == []
    fork = sent!(s, id, "Weigh them", Map.put(back, "intent", "fork"))
    assert asked(s, fork) == ["Count the crates", "Weigh them"]
  end

  defp unload!(ctx, id) do
    pid = loaded(ctx, id)
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
  end

  defp files_of(back), do: Map.put(back, "intent", "restore_files")

  # What Claude Code was asked of files, in its order: which message, and whether only to look.
  defp file_requests(ctx) do
    case File.read(Path.join(ctx.host, "files-asked")) do
      {:ok, lines} ->
        for line <- String.split(lines, "\n", trim: true) do
          assert %{"request" => %{"subtype" => "rewind_files"} = asked} = Jason.decode!(line)
          {asked["user_message_id"], asked["dry_run"]}
        end

      {:error, :enoent} ->
        []
    end
  end

  test "the files go back in the process at rest, and the conversation stays", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them", "Label them"])
    {native, open} = {File.read!(Path.join(ctx.host, "session")), loaded(ctx, id)}
    before = {history(s, id), kept(ctx, native)}
    assert {:ok, %{"task_id" => ^id}} = send_it(s, id, files_of(back(s, id, "Stack them")))
    over!(s, id)
    assert file_requests(ctx) == [{uuid(ctx, native, "Stack them"), false}]
    assert {history(s, id), kept(ctx, native)} == before
    assert {loaded(ctx, id), starts(ctx)} == {open, 1}
    # Claude Code reads no message as it does so, and its turn takes none.
    refute :sys.get_state(open).steer

    # The next message runs on where the session stands, in the same process.
    sent!(s, id, "Weigh them")
    assert {loaded(ctx, id), starts(ctx)} == {open, 1}
    assert :sys.get_state(open).steer
    assert asked(s, id) == ["Count the crates", "Stack them", "Label them", "Weigh them"]

    # Going back in the conversation too is the next message's, and starts one that is told where.
    sent!(s, id, "Carry them in", back(s, id, "Stack them"))
    assert asked(s, id) == ["Count the crates", "Carry them in"]
    assert [{"--resume", ^native}, {"--resume-session-at", _}] = launched(ctx)
  end

  # The conversation has no place before the first message of a session. Its files have.
  test "a session that is not loaded is opened for its files, also those of its first message",
       ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    native = File.read!(Path.join(ctx.host, "session"))
    unload!(ctx, id)
    assert {:ok, _} = send_it(s, id, files_of(back(s, id, "Count the crates")))
    over!(s, id)
    assert file_requests(ctx) == [{uuid(ctx, native, "Count the crates"), false}]
    assert {launched(ctx), starts(ctx)} == {[{"--resume", native}], 2}
    open = loaded(ctx, id)
    sent!(s, id, "Weigh them")
    assert {loaded(ctx, id), starts(ctx)} == {open, 2}
  end

  test "files that Claude Code kept none of fail the turn, and the session goes on", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    File.write!(Path.join(ctx.host, "no-files"), "")
    assert {:ok, _} = send_it(s, id, files_of(back(s, id, "Stack them")))
    assert_receive {:coding_activity, _, ^id, status} when status in [:completed, :failed], 15_000
    row = call(s, "open", %{"task_id" => id})
    assert row["failure"] == "files_not_restored"
    assert row["vendor_message"] == "No file checkpoint found for this message."
    sent!(s, id, "Weigh them")
    assert asked(s, id) == ["Count the crates", "Stack them", "Weigh them"]
  end

  # Claude Code writes through no link, and calls it a success all the same.
  test "files that are links now stay as they are, and the turn says so", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    File.write!(Path.join(ctx.host, "links"), "2")
    assert {:ok, _} = send_it(s, id, files_of(back(s, id, "Stack them")))
    assert_receive {:coding_activity, _, ^id, status} when status in [:completed, :failed], 15_000
    assert call(s, "open", %{"task_id" => id})["failure"] == "files_partly_restored"
    sent!(s, id, "Weigh them")
  end

  test "files of what is no message of the owner's are asked of nobody", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates"])
    [_asked, reply] = history(s, id)

    for item <- [reply["item_id"], "item_77"] do
      assert {:error, :rewind_unavailable} = send_it(s, id, files_of(%{"before_item_id" => item}))
      look = request(s, "rewind", %{"task_id" => id, "item_id" => item})
      assert {:error, :rewind_unavailable} = Service.call(s, look)
    end

    assert {file_requests(ctx), starts(ctx)} == {[], 1}
  end

  test "a look says what going back would take, and leaves everything as it is", ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them", "Label them"])
    {native, open} = {File.read!(Path.join(ctx.host, "session")), loaded(ctx, id)}
    work = ctx.work.cwd
    changed!(ctx, [Path.join(work, "rows/north.txt"), "/elsewhere/keys/shelf.txt"])
    was = {kept(ctx, native), shown(s, id)}

    assert look(s, id, "Stack them") == %{
             "conversation" => "itself",
             "turns" => 2,
             "files" => %{
               "changed" => ["rows/north.txt", "shelf.txt"],
               "more" => 0,
               "insertions" => 12,
               "deletions" => 3
             }
           }

    # The process that looks is another one, which keeps no session and runs nothing of theirs.
    assert file_requests(ctx) == [{uuid(ctx, native, "Stack them"), true}]
    argv = ctx.host |> Path.join("looked") |> File.read!() |> String.split("\n", trim: true)
    for word <- [native, "--resume", "--strict-mcp-config"], do: assert(word in argv)
    # One too old to only look would give the files back. It does not know this mode, and ends.
    assert argv |> Enum.drop_while(&(&1 != "--permission-mode")) |> Enum.at(1) == "manual"
    settings = argv |> Enum.drop_while(&(&1 != "--settings")) |> Enum.at(1) |> Jason.decode!()
    assert settings == %{"crossSessionInbound" => "refuse", "disableAllHooks" => true}
    assert {kept(ctx, native), shown(s, id)} == was
    assert {loaded(ctx, id), starts(ctx)} == {open, 1}
  end

  # The session as an app opens it, but for what its tail has read by then: the first open
  # starts that, and it reads in its own time.
  defp shown(s, id),
    do: s |> call("open", %{"task_id" => id}) |> Map.drop(["items", "seq"])

  defp look(s, id, text),
    do: call(s, "rewind", %{"task_id" => id, "item_id" => item(s, id, text)})

  defp changed!(ctx, paths), do: File.write!(Path.join(ctx.host, "changed"), Jason.encode!(paths))

  test "a look names two hundred files and counts the others", ctx do
    id = told!(ctx, ["Count the crates"])
    names = for n <- 1..203, do: "crate-#{n}.txt"
    changed!(ctx, Enum.map(names, &Path.join(ctx.work.cwd, &1)))
    assert %{"files" => %{"changed" => shown, "more" => 3}} = look(ctx.s, id, "Count the crates")
    assert shown == Enum.take(names, 200)
  end

  # Claude Code itself goes back no further than its last compaction, and a copy to any reply.
  test "a look says where only a copy goes back, where nothing does, and where files are gone",
       ctx do
    %{s: s} = ctx
    id = told!(ctx, ["Count the crates", "Stack them"])
    assert {:ok, %{"task_id" => ^id}} = send_it(s, id, %{"intent" => "compact"})
    over!(s, id)
    for text <- ["Label them", "Weigh them"], do: sent!(s, id, text)
    File.write!(Path.join(ctx.host, "no-files"), "")

    for {text, conversation, turns} <- [
          {"Weigh them", "itself", 1},
          {"Label them", "copy", 2},
          {"Stack them", "copy", 3},
          {"Count the crates", nil, 4}
        ] do
      files = %{"unavailable" => true}
      whole = %{"conversation" => conversation, "turns" => turns, "files" => files}
      assert look(s, id, text) == whole
    end
  end

  test "a look that Claude Code does not answer as Fermix knows it is refused, and logged", ctx do
    id = told!(ctx, ["Count the crates"])
    changed!(ctx, %{"north" => 1})
    fields = %{"task_id" => id, "item_id" => item(ctx.s, id, "Count the crates")}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :request_failed} = Service.call(ctx.s, request(ctx.s, "rewind", fields))
      end)

    assert log =~ "Claude Code did not say which files would go back, at rewind_files"
  end

  # What a look at Claude Code's sessions says once a terminal has opened this one.
  defp opened_elsewhere(ctx) do
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    native = ctx.host |> Path.join("session") |> File.read!()
    held = %{native_id: native, agent: "claude", source: "cli", holder: "external"}
    record = ctx.work |> Map.merge(held) |> Map.put(:updated_at, 4_000_000_000_000)
    page = {:catalog, {:page, source, [record], nil, :complete}}
    assert {:ok, _} = MachineStore.operation(page, server: ctx.store)
  end
end
