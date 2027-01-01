defmodule FermixCore.Coding.RecapAskTest do
  @moduledoc """
  A recap asked of a scripted Claude Code and Codex (`Executor.Recap`)
  through the real worker: what the copy is started with, what it is asked,
  and which answers are none.
  """
  use ExUnit.Case, async: true

  defmodule Refusing do
    @moduledoc "A worker that starts nothing and says what it was asked to start."
    use GenServer

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    @impl true
    def init(test), do: {:ok, test}

    @impl true
    def handle_call({:launch, spec, _lease}, _from, test) do
      send(test, {:launch, spec})
      {:reply, {:error, :worker_unavailable}, test}
    end
  end

  alias FermixCore.Coding
  alias FermixCore.Coding.Executor.Recap
  alias FermixCore.Coding.Executor.RecapQuestion
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Store.Recaps
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.ClaudeRequests
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @claude "5a1d2c3b-4e5f-4a6b-8c9d-0e1f2a3b4c5d"
  @codex "019b2c3d-4e5f-7a6b-8c9d-0e1f2a3b4c5d"
  @said "Counting the pears. The scale is still broken."
  @answer "Recap: #{@said}\nSettled: The pears weigh 12 kilos.\nNext: Buy a scale."
  # The CLI counts on from what the whole session used before the copy.
  @before %{inputTokens: 500, outputTokens: 2_710, cacheReadInputTokens: 252_746}
  @after_it %{
    inputTokens: 678,
    outputTokens: 2_983,
    cacheReadInputTokens: 325_381,
    cacheCreationInputTokens: 16_489
  }

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup %{worker: worker} do
    host = SafeRm.make_tmp_dir!("coding-recap-host")
    on_exit(fn -> SafeRm.rm_rf!(host) end)
    work = Path.join(host, "work")
    File.mkdir_p!(work)
    {:ok, work} = PathPolicy.resolve_links(work)

    for {name, script} <- [{"claude", claude_cli()}, {"codex", codex_cli()}] do
      File.write!(Path.join(host, name), script)
      File.chmod!(Path.join(host, name), 0o700)
    end

    opts = [
      worker: worker,
      home: host,
      user: "fixture",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(host, ".claude"),
      codex_home: Path.join(host, ".codex"),
      find_executable: fn name -> Path.join(host, name) end
    ]

    scope = %{
      store: CodingStore.start!(),
      home: "home-a",
      owner: "owner",
      executor_id: "executor",
      opts: [registry: nil]
    }

    c = %{host: host, work: work, opts: opts, scope: scope}
    owners(c, [])
    replies(c, "ready", %{subtype: "success", response: %{}})
    usage(c, "used-before", %{"small-model" => @before})
    usage(c, "used-after", %{"small-model" => @after_it})
    claude_says(c, @answer)
    forked(c, %{thread: %{id: "copy", ephemeral: true}, model: "small-model"})
    c
  end

  defp claude_cli do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = agents ]; then cat "$HOME/owners"; exit 0; fi
    printf '%s\n' "$PWD" "$@" > "$HOME/launch"
    printf '%s' "${DISABLE_TELEMETRY-}" > "$HOME/telemetry-off"
    used="$HOME/used-before"
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$HOME/heard"
      id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      case "$line" in
        *'"subtype":"side_question"'*) reply="$HOME/reply"; used="$HOME/used-after" ;;
        *'"subtype":"get_usage"'*) reply=$used ;;
        *) reply="$HOME/ready" ;;
      esac
      cat "$HOME/first" 2>/dev/null || true
      [ -s "$reply" ] || continue
      printf '{"type":"control_response","response":{"request_id":"%s",%s}}\n' "$id" "$(cat "$reply")"
    done
    """
  end

  defp codex_cli do
    ~S"""
    #!/bin/sh
    set -eu
    [ "$1" = app-server ]
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$HOME/frames"
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      case "$line" in
        *'"method":"initialized"'*) ;;
        *'"method":"initialize"'*) printf '{"id":%s,"result":{}}\n' "$id" ;;
        *'"method":"config/read"'*)
          printf '{"id":%s,"result":{"config":{"mcp_servers":{"orchard":{},"two words":{}}}}}\n' "$id" ;;
        *'"method":"thread/fork"'*) printf '{"id":%s,"result":%s}\n' "$id" "$(cat "$HOME/forked")" ;;
        *'"method":"turn/start"'*)
          printf '{"id":%s,"result":{"turn":{"id":"t"}}}\n' "$id"
          cat "$HOME/answer" ;;
      esac
    done
    """
  end

  defp forked(c, reply), do: File.write!(Path.join(c.host, "forked"), Jason.encode!(reply))
  defp owners(c, entries), do: File.write!(Path.join(c.host, "owners"), Jason.encode!(entries))

  defp says(c, lines),
    do: File.write!(Path.join(c.host, "answer"), Enum.map(lines, &[Jason.encode!(&1), "\n"]))

  # What Claude Code answers a request with; the stand-in adds the request's ID.
  defp replies(c, name, reply) do
    fields = reply |> Jason.encode!() |> String.slice(1..-2//1)
    File.write!(Path.join(c.host, name), fields)
  end

  defp claude_says(c, text, more \\ %{}) do
    answer = Map.merge(%{response: text, synthetic: false}, more)
    replies(c, "reply", %{subtype: "success", response: answer})
  end

  defp usage(c, name, models),
    do: replies(c, name, %{subtype: "success", response: %{session: %{model_usage: models}}})

  defp codex_says(c, text, status \\ "completed") do
    says(c, [
      %{
        method: "item/completed",
        params: %{threadId: "copy", item: %{type: "agentMessage", text: text}}
      },
      %{
        method: "thread/tokenUsage/updated",
        params: %{
          threadId: "copy",
          # The total is the copied session's and the copy's together.
          tokenUsage: %{
            total: %{inputTokens: 5_900, cachedInputTokens: 4_800, outputTokens: 360},
            last: %{inputTokens: 900, cachedInputTokens: 800, outputTokens: 60}
          }
        }
      },
      %{method: "turn/completed", params: %{threadId: "copy", turn: %{status: status}}}
    ])
  end

  defp job(c, agent, attrs \\ %{}) do
    id = if agent == "claude", do: @claude, else: @codex

    Map.merge(
      %{
        task_id: "task",
        agent: agent,
        native_id: id,
        source_path: nil,
        cwd: c.work,
        root: c.work,
        model: "small-model",
        holder: "idle",
        turn_at: 100,
        outcome: "completed",
        attempts: 1,
        quiet_s: 300,
        last: nil
      },
      attrs
    )
  end

  defp ask(c, job, more \\ []), do: Recap.ask(c.scope, job, more ++ c.opts)

  defp launch(c),
    do: c.host |> Path.join("launch") |> File.read!() |> String.split("\n", trim: true)

  defp frames(c) do
    for line <- c.host |> Path.join("frames") |> File.stream!(), do: Jason.decode!(line)
  end

  # A Claude session's file whose last turn ended as `stop` says.
  defp transcript(c, stop) do
    path = Path.join([c.host, ".claude", "projects", "work", @claude <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    base = %{sessionId: @claude, cwd: c.work, isSidechain: false}

    rows = [
      %{type: "user", uuid: "u1", parentUuid: nil, message: %{content: "Count them"}},
      %{type: "assistant", uuid: "a1", parentUuid: "u1", message: %{stop_reason: stop}}
    ]

    File.write!(path, for(row <- rows, do: [Jason.encode!(Map.merge(base, row)), "\n"]))
    path
  end

  defp heard(c, subtype) do
    for line <- c.host |> Path.join("heard") |> File.stream!(),
        %{"request" => %{"subtype" => ^subtype} = request} <- [Jason.decode!(line)],
        do: request
  end

  test "Claude answers a side question in a copy that saves nothing and lets nothing act", c do
    assert {:ok, answer} = ask(c, job(c, "claude"))

    assert %{text: @said, next_step: "Buy a scale.", outcome: "completed", branch: nil} = answer
    assert answer.settled == ["The pears weigh 12 kilos."]
    assert answer.tokens == %{input: 89_302, cached: 72_635, output: 273}
    assert answer.model == "small-model"

    assert [folder | argv] = launch(c)
    assert Path.basename(folder) == "work"
    assert ["--resume", @claude | _] = Enum.drop_while(argv, &(&1 != "--resume"))

    for flag <- ~w(--fork-session --no-session-persistence --strict-mcp-config),
        do: assert(flag in argv)

    # The copy keeps the session's own model, tools and effort.
    refute Enum.any?(argv, &(&1 in ~w(--model --effort --tools --append-system-prompt)))

    assert ["--settings", settings | _] = Enum.drop_while(argv, &(&1 != "--settings"))

    assert Jason.decode!(settings) == %{
             "crossSessionInbound" => "refuse",
             "disableAllHooks" => true
           }

    assert ["--permission-mode", "manual" | _] =
             Enum.drop_while(argv, &(&1 != "--permission-mode"))

    # Asked as a message, a session could run what the owner's settings allow.
    assert [%{"question" => question}] = heard(c, "side_question")
    assert question == RecapQuestion.ask(nil)
    refute File.read!(Path.join(c.host, "heard")) =~ ~s("type":"user")
  end

  # Asked the other way, the provider would hold nothing of a long session but
  # its instructions, and the owner's choice would not be kept (`ClaudeFlags`).
  test "a copy runs with telemetry off exactly where its session did", c do
    path = transcript(c, "end_turn")
    off? = fn -> File.read!(Path.join(c.host, "telemetry-off")) end

    for {rows, said} <- [
          {[], ""},
          {ClaudeRequests.rows(:off), "1"},
          {ClaudeRequests.rows(:on), ""}
        ] do
      ClaudeRequests.append!(path, rows)
      assert {:ok, %{text: @said}} = ask(c, job(c, "claude", %{source_path: path}))
      assert off?.() == said
    end
  end

  # A tool its model tried, a plan's limit, a sign-in that ended: Claude Code
  # answers each in words of its own, and says so.
  test "an answer that is Claude Code's own and not its model's is no recap", c do
    words = "(API error: Request rejected (429))"
    claude_says(c, words, %{synthetic: true})
    assert {:error, {:recap_refused, ^words}} = ask(c, job(c, "claude"))

    claude_says(c, "  ")
    assert {:error, :empty_recap} = ask(c, job(c, "claude"))
  end

  test "a Claude Code that knows no side question is one that can't give recaps", c do
    unknown = "Unsupported control request subtype: side_question"
    replies(c, "reply", %{subtype: "error", error: unknown, error_code: "unsupported_request"})
    assert {:error, :recap_unsupported} = ask(c, job(c, "claude"))

    replies(c, "reply", %{subtype: "error", error: "Shutting down", error_code: "closing"})
    assert {:error, :request_failed} = ask(c, job(c, "claude"))
  end

  # The model is what the CLI says answered, whatever the session's was.
  test "a Claude recap names the model that made it", c do
    used = &%{inputTokens: 5, outputTokens: &1, cacheReadInputTokens: 50}
    before = %{"small-model" => @before}
    usage(c, "used-after", Map.merge(before, %{"tiny-model" => used.(2), "large" => used.(90)}))

    assert {:ok, %{model: "large", tokens: tokens}} = ask(c, job(c, "claude"))
    assert tokens == %{input: 110, cached: 100, output: 92}
  end

  # What the ask used is only told of; the recap is there and paid for.
  test "a Claude Code that does not say what it used still gives its recap", c do
    replies(c, "used-after", %{subtype: "error", error: "Unsupported"})
    assert {:ok, %{text: @said, model: nil, tokens: %{}}} = ask(c, job(c, "claude"))
  end

  test "a copy that asks to use a tool gets no recap", c do
    asks = %{type: "control_request", request_id: "r", request: %{subtype: "can_use_tool"}}
    File.write!(Path.join(c.host, "first"), [Jason.encode!(asks), "\n"])
    assert {:error, :unavailable} = ask(c, job(c, "claude"))
  end

  test "a copy that never answers is given up", c do
    File.write!(Path.join(c.host, "reply"), "")
    assert {:error, :recap_timeout} = ask(c, job(c, "claude"), answer_ms: 50)

    says(c, [])
    assert {:error, :recap_timeout} = ask(c, job(c, "codex"), answer_ms: 50)
  end

  # It was asked nothing yet, so what it ran out of is no answer's time.
  test "a CLI slow to start is no session that ran out of time", c do
    File.write!(Path.join(c.host, "codex"), String.replace(codex_cli(), "thread/fork", "none"))
    assert {:error, :rpc_timeout} = ask(c, job(c, "codex"), network_ms: 50)
    refute Enum.any?(frames(c), &(&1["method"] == "turn/start"))
  end

  test "a CLI that ends while it is asked is no session that ran out of time", c do
    ends = &String.replace(&1, &2, "exit 3")
    File.write!(Path.join(c.host, "claude"), ends.(claude_cli(), ~S(reply="$HOME/reply")))
    File.write!(Path.join(c.host, "codex"), ends.(codex_cli(), ~S(cat "$HOME/answer")))
    for agent <- ~w(claude codex), do: assert({:error, :cli_exited} = ask(c, job(c, agent)))

    # Claude Code is asked what it used before, which costs no recap unless it ends there.
    File.write!(Path.join(c.host, "claude"), ends.(claude_cli(), "reply=$used"))
    assert {:error, :cli_exited} = ask(c, job(c, "claude"))
  end

  # Long sessions' answers were cut at a minute and a half, each paid for and lost.
  test "an answer has minutes, and ends before its session is handed out again", c do
    worker = start_supervised!({Refusing, self()})

    for agent <- ~w(claude codex) do
      assert {:error, :worker_unavailable} = ask(c, job(c, agent), worker: worker)
      assert_receive {:launch, %{timeout_ms: limit}}
      assert limit in 600_000..(Recaps.asking_s() * 1_000 - 120_000)//1
    end
  end

  test "a Claude session at work in a terminal is asked later, and none is started", c do
    owners(c, [%{sessionId: @claude, status: "busy", pid: 99}])
    path = transcript(c, "tool_use")
    assert :later = ask(c, job(c, "claude", %{outcome: nil, source_path: path}))
    refute File.exists?(Path.join(c.host, "launch"))
  end

  # A session a terminal has open takes no message, and a recap is none: a copy
  # that is saved nowhere answers it.
  test "a Claude session a terminal has at its prompt is asked in its copy all the same", c do
    owners(c, [%{sessionId: @claude, status: "idle", pid: 99}])
    assert {:ok, %{text: @said}} = ask(c, job(c, "claude"))
    assert "--fork-session" in launch(c)
  end

  test "how a terminal's last Claude turn ended is read from its file", c do
    for {stop, outcome} <- [{"end_turn", "completed"}, {"tool_use", "interrupted"}] do
      path = transcript(c, stop)

      assert {:ok, %{outcome: ^outcome}} =
               ask(c, job(c, "claude", %{outcome: nil, source_path: path}))
    end

    # One whose file cannot be read ended in a way nobody knows.
    assert {:ok, %{outcome: nil}} = ask(c, job(c, "claude", %{outcome: nil}))
  end

  test "Codex answers a question in a fork it keeps nowhere, with its tools off", c do
    codex_says(c, @answer)
    assert {:ok, answer} = ask(c, job(c, "codex"))

    assert %{text: @said, next_step: "Buy a scale.", outcome: "completed"} = answer
    assert answer.tokens == %{input: 900, cached: 800, output: 60}
    assert answer.model == "small-model"

    assert [_, _, %{"method" => "config/read"}, fork, turn] = frames(c)

    assert %{
             "threadId" => @codex,
             "ephemeral" => true,
             "excludeTurns" => true,
             "model" => "small-model",
             "sandbox" => "read-only",
             "approvalPolicy" => "never",
             "config" => config
           } = fork["params"]

    assert config["notify"] == []
    assert config["mcp_servers.orchard.enabled"] == false
    assert config[~s(mcp_servers."two words".enabled)] == false

    for tool <- ~w(hooks apps plugins shell_tool unified_exec),
        do: assert(config["features." <> tool] == false)

    assert %{"threadId" => "copy", "effort" => "low", "input" => [%{"text" => asked}]} =
             turn["params"]

    assert asked == RecapQuestion.ask(nil)
    refute Map.has_key?(turn["params"], "outputSchema")
  end

  # Either agent may have been compacted since, and not remember it.
  test "the question brings what the agent wrote before, the same for both", c do
    last = %{text: "Counting.", next_step: nil, at: 100, settled: [], older: nil}
    kept = %{last: Coding.Recap.to_kept(last)}
    codex_says(c, @answer)
    for agent <- ["claude", "codex"], do: assert({:ok, _} = ask(c, job(c, agent, kept)))

    assert [%{"question" => asked}] = heard(c, "side_question")
    assert %{"params" => %{"input" => [%{"text" => ^asked}]}} = List.last(frames(c))
    assert asked == RecapQuestion.ask(last)
    assert asked =~ ~s("Counting.")
  end

  test "a Codex copy that fails or says nothing readable gives no recap", c do
    codex_says(c, @answer, "failed")
    assert {:error, :recap_failed} = ask(c, job(c, "codex"))

    codex_says(c, "plain words")
    assert {:error, :empty_recap} = ask(c, job(c, "codex"))

    codex_says(c, "Recap:  \nNext: Buy a scale.")
    assert {:error, :empty_recap} = ask(c, job(c, "codex"))
  end

  # Named none, Codex starts the copy on the account's default model.
  test "a Codex session whose model is not known is not asked", c do
    assert {:error, :unknown_model} = ask(c, job(c, "codex", %{model: nil}))
    refute File.exists?(Path.join(c.host, "frames"))
    assert {:ok, %{text: @said}} = ask(c, job(c, "claude", %{model: nil}))
  end

  test "a Codex that would keep the copy is not asked in it", c do
    for thread <- [%{id: "copy"}, %{id: "copy", ephemeral: false}] do
      forked(c, %{thread: thread, model: "small-model"})
      assert {:error, :recap_unsupported} = ask(c, job(c, "codex"))
    end

    refute Enum.any?(frames(c), &(&1["method"] == "turn/start"))
  end

  # Waited out, it would hold one of the two places until the answer's limit.
  test "a Codex copy that asks for anything is ended there", c do
    says(c, [
      %{id: 9, method: "item/commandExecution/requestApproval", params: %{threadId: "copy"}}
    ])

    assert {:error, :unexpected_request} = ask(c, job(c, "codex"))
  end

  test "a Codex answer that comes in many small parts is heard to its end", c do
    part = %{method: "item/agentMessage/delta", params: %{threadId: "copy", delta: "pear "}}
    codex_says(c, @answer)
    answer = Path.join(c.host, "answer")
    File.write!(answer, [List.duplicate([Jason.encode!(part), "\n"], 3_000), File.read!(answer)])

    assert {:ok, %{text: @said}} = ask(c, job(c, "codex"))
  end

  test "a Codex turn still running in a terminal is asked later, for half an hour", c do
    codex_says(c, @answer)
    path = Path.join([c.host, ".codex", "sessions", "rollout-#{@codex}.jsonl"])
    File.mkdir_p!(Path.dirname(path))

    rows = [
      %{type: "session_meta", payload: %{cwd: c.work, id: @codex}},
      %{type: "event_msg", payload: %{type: "task_started", turn_id: "t1"}}
    ]

    File.write!(path, for(row <- rows, do: [Jason.encode!(row), "\n"]))
    job = job(c, "codex", %{outcome: nil, source_path: path})
    assert :later = ask(c, job)
    assert {:ok, %{outcome: nil}} = ask(c, %{job | quiet_s: 1_800})
  end

  defp settings(c) do
    File.mkdir_p!(Path.join(c.work, ".claude"))
    File.write!(Path.join(c.work, ".claude/settings.json"), "{}")
  end

  # A review can wait for days, and is no failure of the session's.
  test "a folder whose startup files wait for a review is asked later, and starts no CLI", c do
    CodingStore.lose_turn!(c.scope.store, "home-a", c.work)
    settings(c)
    SafeRm.rm!(Path.join(c.host, "owners"))

    for agent <- ["claude", "codex"],
        do: assert(:later = ask(c, job(c, agent, %{outcome: nil})))

    refute File.exists?(Path.join(c.host, "launch"))
    refute File.exists?(Path.join(c.host, "frames"))
  end

  # The owner has several sessions in one folder all day, and a copy writes nothing.
  test "a turn of Fermix's at work in the folder holds no recap back", c do
    CodingStore.begin_turn!(c.scope.store, "home-a", c.work)
    assert {:ok, %{text: @said}} = ask(c, job(c, "claude"))
    codex_says(c, @answer)
    assert {:ok, %{text: @said}} = ask(c, job(c, "codex"))
  end

  # The folder is the one the session names, by whatever path leads there.
  test "a startup file that turn changed does, before anyone has compared it", c do
    CodingStore.begin_turn!(c.scope.store, "home-a", c.work)
    settings(c)
    linked = Path.join(c.host, "linked")
    File.ln_s!(c.work, linked)
    for root <- [c.work, linked], do: assert(:later = ask(c, job(c, "claude", %{root: root})))
    refute File.exists?(Path.join(c.host, "launch"))
  end

  # Its process may write there yet, so nobody compares its files for good, but
  # a copy starts on what they hold now.
  test "a lost turn whose process may still run holds a recap back only by a change", c do
    turn = c.scope.store |> CodingStore.begin_turn!("home-a", c.work) |> Map.put(:failure, "lost")
    keep = {:turn, {:settle, turn, "unknown", :fence}}
    assert {:ok, _} = MachineStore.operation(keep, server: c.scope.store)
    assert {:ok, %{text: @said}} = ask(c, job(c, "claude"))

    settings(c)
    SafeRm.rm!(Path.join(c.host, "launch"))
    assert :later = ask(c, job(c, "claude"))
    refute File.exists?(Path.join(c.host, "launch"))
  end

  # The CLI's list of who works, asked first, can take seconds.
  test "a startup file changed just before the copy would start holds it back", c do
    CodingStore.begin_turn!(c.scope.store, "home-a", c.work)
    cli = Path.join(c.host, "claude")
    script = File.read!(cli)

    changed =
      "mkdir -p '#{c.work}/.claude'; printf '{}' > '#{c.work}/.claude/settings.json'; exit 0"

    File.write!(
      cli,
      String.replace(script, ~s(cat "$HOME/owners"; exit 0), ~s(cat "$HOME/owners"; ) <> changed)
    )

    assert :later = ask(c, job(c, "claude", %{outcome: nil}))
    refute File.exists?(Path.join(c.host, "launch"))
  end

  test "another app's session at work in the folder holds no recap back", c do
    busy = "7c1d2c3b-4e5f-4a6b-8c9d-0e1f2a3b4c5d"
    s = %{home: "home-a", owner: "owner", vendor: "claude", account_id: "a", generation: "p"}
    op = &MachineStore.operation({:catalog, &1}, server: c.scope.store)

    row = %{
      native_id: busy,
      source: "cli",
      updated_at: System.os_time(:second),
      title: "Label the crates",
      cwd: c.work,
      root: c.work,
      folder_id: "folder"
    }

    folder = %{folder_id: "folder", project_id: "project", cwd: c.work}
    assert {:ok, :active} = op.({:activate, s})
    assert {:ok, [_]} = op.({:folders, s, [folder]})
    assert {:ok, 1} = op.({:delta, s, [row]})
    live = {%{busy => :working}, System.os_time(:second) + 5}
    source = %{home: "home-a", owner: "owner", executor_id: "executor", vendor: "claude"}
    Shown.take(source, live, c.scope.store, nil)
    assert {:ok, %{rows: [%{activity: "open_elsewhere"}]}} = op.({:list, s, %{limit: 5}})

    assert {:ok, %{text: @said}} = ask(c, job(c, "claude"))
  end

  test "what an agent repeats of a key never leaves the computer", c do
    key = "sk-" <> String.duplicate("a1B2", 8)
    claude_says(c, "Recap: The export works with #{key} now.\nSettled: The key is #{key}.")
    assert {:ok, %{text: text, settled: [line]}} = ask(c, job(c, "claude"))
    refute text =~ key or line =~ key
    assert text =~ "The export works with"
  end
end
