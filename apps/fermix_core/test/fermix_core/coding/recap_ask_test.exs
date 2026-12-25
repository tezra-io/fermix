defmodule FermixCore.Coding.RecapAskTest do
  @moduledoc """
  A recap asked of a scripted Claude Code and Codex (`Executor.Recap`)
  through the real worker: what the copy is started with, what it is asked,
  and which answers are none.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Recap
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @claude "5a1d2c3b-4e5f-4a6b-8c9d-0e1f2a3b4c5d"
  @codex "019b2c3d-4e5f-7a6b-8c9d-0e1f2a3b4c5d"
  @said "Counting the pears. The scale is still broken."

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup %{worker: worker} do
    host = SafeRm.make_tmp_dir!("coding-recap-host")
    on_exit(fn -> SafeRm.rm_rf!(host) end)
    work = Path.join(host, "work")
    File.mkdir_p!(work)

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
    claude_says(c, result(@said))
    c
  end

  defp claude_cli do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = agents ]; then cat "$HOME/owners"; exit 0; fi
    printf '%s\n' "$PWD" "$@" > "$HOME/launch"
    IFS= read -r init
    req=$(printf '%s' "$init" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$req"
    IFS= read -r ask
    printf '%s\n' "$ask" > "$HOME/asked"
    cat "$HOME/answer"
    IFS= read -r more || exit 0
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
        *'"method":"thread/fork"'*) printf '{"id":%s,"result":{"thread":{"id":"copy"}}}\n' "$id" ;;
        *'"method":"turn/start"'*)
          printf '{"id":%s,"result":{"turn":{"id":"t"}}}\n' "$id"
          cat "$HOME/answer" ;;
      esac
    done
    """
  end

  defp owners(c, entries), do: File.write!(Path.join(c.host, "owners"), Jason.encode!(entries))

  defp says(c, lines),
    do: File.write!(Path.join(c.host, "answer"), Enum.map(lines, &[Jason.encode!(&1), "\n"]))

  defp claude_says(c, result), do: says(c, [%{type: "command_lifecycle"}, result])

  # `modelUsage` can hold what the whole session used before the copy: Claude
  # Code restores the total of the session last used in its folder.
  defp result(text, more \\ %{}) do
    used = %{
      inputTokens: 178,
      outputTokens: 273,
      cacheReadInputTokens: 72_635,
      cacheCreationInputTokens: 16_489
    }

    session = %{used | outputTokens: 2_983, cacheReadInputTokens: 325_381}

    Map.merge(
      %{
        type: "result",
        subtype: "success",
        is_error: false,
        result: text,
        modelUsage: %{"small-model" => session},
        model_usage_since_last_result: %{"small-model" => used}
      },
      more
    )
  end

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
        quiet_s: 300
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

  test "Claude's own recap is asked in a copy that saves nothing and lets nothing act", c do
    assert {:ok, answer} = ask(c, job(c, "claude"))

    assert %{text: @said, next_step: nil, outcome: "completed", branch: nil} = answer
    assert answer.tokens == %{input: 89_302, cached: 72_635, output: 273}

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

    assert %{"type" => "user", "message" => %{"content" => "/recap"}} =
             c.host |> Path.join("asked") |> File.read!() |> Jason.decode!()
  end

  # Claude Code calls each of these a success.
  test "an answer Claude Code made without a recap is none", c do
    unasked = %{model_usage_since_last_result: %{}}

    for {text, more, why} <- [
          {"Nothing to recap yet: ask something first.", unasked, :empty_recap},
          {"Unknown command: /recap", unasked, :empty_recap},
          {"Couldn't generate a recap.", %{}, :empty_recap},
          {"Recap cancelled.", %{}, :empty_recap},
          {"You've hit your limit", %{is_error: true}, :recap_failed}
        ] do
      claude_says(c, result(text, more))
      assert {:error, ^why} = ask(c, job(c, "claude"))
    end
  end

  test "a copy that asks to use a tool gets no recap", c do
    says(c, [%{type: "control_request", request_id: "r", request: %{subtype: "can_use_tool"}}])
    assert {:error, :unavailable} = ask(c, job(c, "claude"))
  end

  test "a copy that never answers is given up", c do
    says(c, [])
    assert {:error, :rpc_timeout} = ask(c, job(c, "claude"), answer_ms: 50)
  end

  test "a Claude session at work in a terminal is asked later, and none is started", c do
    owners(c, [%{sessionId: @claude, status: "busy", pid: 99}])
    path = transcript(c, "tool_use")
    assert :later = ask(c, job(c, "claude", %{outcome: nil, source_path: path}))
    refute File.exists?(Path.join(c.host, "launch"))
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
    codex_says(c, Jason.encode!(%{summary: @said, next_action: "Buy a scale."}))
    assert {:ok, answer} = ask(c, job(c, "codex"))

    assert %{text: @said, next_step: "Buy a scale.", outcome: "completed"} = answer
    assert answer.tokens == %{input: 900, cached: 800, output: 60}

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

    assert %{"threadId" => "copy", "effort" => "low", "outputSchema" => _} = turn["params"]
  end

  test "a Codex copy that fails or says nothing readable gives no recap", c do
    codex_says(c, Jason.encode!(%{summary: @said, next_action: nil}), "failed")
    assert {:error, :recap_failed} = ask(c, job(c, "codex"))

    codex_says(c, "plain words")
    assert {:error, :empty_recap} = ask(c, job(c, "codex"))

    codex_says(c, Jason.encode!(%{summary: "  ", next_action: nil}))
    assert {:error, :empty_recap} = ask(c, job(c, "codex"))
  end

  test "a Codex turn still running in a terminal is asked later, for half an hour", c do
    codex_says(c, Jason.encode!(%{summary: @said, next_action: nil}))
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

  test "a folder whose startup files wait for a review starts no copy", c do
    CodingStore.lose_turn!(c.scope.store, "home-a", c.work)
    File.mkdir_p!(Path.join(c.work, ".claude"))
    File.write!(Path.join(c.work, ".claude/settings.json"), "{}")
    assert {:error, :vendor_config_changed} = ask(c, job(c, "claude"))
    refute File.exists?(Path.join(c.host, "launch"))
  end

  test "a folder another session is at work in is asked later, and starts no copy", c do
    CodingStore.begin_turn!(c.scope.store, "home-a", c.work)
    for agent <- ["claude", "codex"], do: assert(:later = ask(c, job(c, agent)))
    refute File.exists?(Path.join(c.host, "launch"))
  end

  test "what an agent repeats of a key never leaves the computer", c do
    key = "sk-" <> String.duplicate("a1B2", 8)
    claude_says(c, result("The export works with #{key} now."))
    assert {:ok, %{text: text}} = ask(c, job(c, "claude"))
    refute text =~ key
    assert text =~ "The export works with"
  end
end
