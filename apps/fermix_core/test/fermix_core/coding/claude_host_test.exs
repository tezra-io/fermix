defmodule FermixCore.Coding.ClaudeHostTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.SafeRm

  @host %{binary: "/bin/sh", models: []}
  @models Path.expand("../../fixtures/harness/claude_2_1_353_initialize_models.json", __DIR__)
  @selected %{model: "chosen", effort: nil, permissions: %{"mode" => "manual"}}

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  defp plan(task) do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    assert {:ok, %{argv: argv, session_id: id}} = ClaudeHost.plan(task, @host, @selected, opts)
    {Enum.drop_while(argv, &(&1 != "--resume" and &1 != "--session-id")), id}
  end

  test "a fork resumes the source into a session of its own ID, and a resume keeps the source's" do
    {argv, id} = plan(%{native_id: nil, fork_of: "source-id", cwd: "/work"})
    refute id == "source-id"
    assert ["--resume", "source-id", "--fork-session", "--session-id", ^id | _] = argv

    {argv, id} = plan(%{native_id: "source-id", cwd: "/work"})
    assert id == "source-id"
    assert ["--resume", "source-id" | rest] = argv
    refute "--fork-session" in rest or "--session-id" in rest

    {argv, id} = plan(%{native_id: nil, cwd: "/work"})
    assert ["--session-id", ^id | rest] = argv
    refute "--resume" in rest
  end

  test "a running session takes a steer" do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    task = %{native_id: nil, cwd: "/work"}
    assert {:ok, %{steer: true}} = ClaudeHost.plan(task, @host, @selected, opts)
  end

  # Another session's message is on the stream only when Claude Code repeats
  # what it reads. The probe and a rename have no turn to show one in.
  test "a session repeats the messages it reads, whichever way it is launched" do
    for task <- [
          %{native_id: nil, cwd: "/work"},
          %{native_id: "source-id", cwd: "/work"},
          %{native_id: nil, fork_of: "source-id", cwd: "/work"}
        ] do
      opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
      assert {:ok, %{argv: argv}} = ClaudeHost.plan(task, @host, @selected, opts)
      assert Enum.count(argv, &(&1 == "--replay-user-messages")) == 1
    end
  end

  # Added to Claude Code's own instructions and the owner's, never in their
  # place (`--system-prompt`), and to a session a terminal started too.
  test "a session is told that its background commands end with its turn" do
    for task <- [%{native_id: nil, cwd: "/work"}, %{native_id: "source-id", cwd: "/work"}] do
      {argv, _} = plan(task)

      assert ["--append-system-prompt", note | _] =
               Enum.drop_while(argv, &(&1 != "--append-system-prompt"))

      assert note =~ "background"
      refute "--system-prompt" in argv
    end
  end

  # Claude Code's own menu puts its pinned older models under More models:
  # its initialize rows say so in `overflow`, true there and null or absent
  # on the rest. Only a true goes under More models.
  # Its `default` row names no model, and what it resolves to is not always
  # what Claude Code runs for it, so that row is not offered.
  test "a model row goes under More models exactly when Claude Code's own row says overflow" do
    row = fn value, label, extra ->
      Map.merge(%{"value" => value, "displayName" => label, "resolvedModel" => value}, extra)
    end

    rows = [
      row.("default", "Default (recommended)", %{"overflow" => nil}),
      row.("meadow", "Meadow", %{}),
      row.("meadow-4-9", "Meadow 4.9", %{"overflow" => true}),
      row.("meadow-4-8", "Meadow 4.8", %{"overflow" => false}),
      row.("meadow-4-7", "Meadow 4.7", %{"overflow" => "true"})
    ]

    assert Enum.map(ClaudeHost.models(rows), &{&1.model, &1.overflow}) == [
             {"meadow", false},
             {"meadow-4-9", true},
             {"meadow-4-8", false},
             {"meadow-4-7", false}
           ]
  end

  # The `models` Claude Code 2.1.353's initialize answered in a clean
  # environment: five aliases with no `overflow`, `default` among them, then
  # nine pinned ids with `overflow: true`, each its own resolved id. The
  # five-row list in
  # claude_2_1_353_interactive_refused.jsonl came from a throwaway VM whose
  # sign-in the API refused (the fixtures' README), and has only the aliases,
  # with no `overflow`.
  test "Claude Code 2.1.353's own list puts exactly its nine pinned models under More models" do
    models = @models |> File.read!() |> Jason.decode!() |> ClaudeHost.models()
    {under, top} = Enum.split_with(models, & &1.overflow)
    assert Enum.map(top, & &1.model) == ~w(opus fable sonnet haiku)

    assert Enum.map(under, & &1.label) == [
             "Fable 5.1",
             "Haiku 4.5",
             "Sonnet 5",
             "Opus 5",
             "Fable 5",
             "Opus 4.8",
             "Opus 4.7",
             "Opus 4.6",
             "Sonnet 4.6"
           ]

    assert Enum.all?(under, &(&1.model == &1.resolved))
  end

  test "Claude Code's live list says which sessions a process holds, and which one it works in" do
    entries = [
      %{"sessionId" => "at-prompt", "pid" => 11, "status" => "idle"},
      %{"sessionId" => "answering", "pid" => 12, "status" => "busy"},
      %{"sessionId" => "both", "pid" => 13, "status" => "idle"},
      %{"sessionId" => "both", "pid" => 14, "status" => "busy"},
      %{"sessionId" => "new-word", "pid" => 15, "status" => "thinking"},
      %{
        "sessionId" => "background",
        "kind" => "background",
        "status" => "idle",
        "state" => "running"
      },
      %{"sessionId" => "ended", "kind" => "background", "state" => "completed"},
      %{"sessionId" => "closed", "pid" => 16, "status" => "stopped"}
    ]

    assert ClaudeHost.live(entries) == %{
             "at-prompt" => :quiet,
             "answering" => :working,
             "both" => :working,
             "new-word" => :working,
             "background" => :working
           }
  end

  # What `get_settings` answers about Ultracode, Claude Code's own switch
  # for a session: whether it can be offered, whether it was asked for, and
  # whether it is in effect.
  test "the settings probe reads whether Claude Code offers Ultracode, and whether it is on",
       %{worker: worker} do
    probed = &Map.fetch!(probe(worker, &1, %{}), :ultracode)
    on = %{"ultracodeAvailable" => true, "ultracodeRequested" => true, "ultracode" => true}

    assert probed.(on) == true
    assert probed.(%{on | "ultracodeRequested" => false, "ultracode" => false}) == false
    # Asked for but not in effect is off.
    assert probed.(%{on | "ultracode" => false}) == false
    assert probed.(%{on | "ultracodeAvailable" => false}) == nil
    # An older Claude Code says nothing of it.
    assert probed.(%{}) == nil
  end

  # The facts are kept in memory for as long as they hold, and an owner's
  # settings may name a key: that they changed is all that is kept of them.
  test "the settings probe tells one set of settings from another without holding them", ctx do
    env = &%{"env" => %{"SOME_API_KEY" => &1}}
    keys = ~w(key-one key-one key-two)
    [first, again, other] = for key <- keys, do: probe(ctx.worker, %{}, env.(key))
    assert first == again
    assert first.config != other.config
    assert Map.delete(first, :config) == Map.delete(other, :config)
    for facts <- [first, other], do: refute(inspect(facts) =~ "key-")
  end

  defp probe(worker, applied, effective) do
    home = SafeRm.make_tmp_dir!("code-claude-probe")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    cli = Path.join(home, "claude")
    File.write!(cli, settings_script())
    File.chmod!(cli, 0o700)
    applied = Map.merge(%{"model" => "meadow-5-2", "effort" => "low"}, applied)
    File.write!(Path.join(home, "applied"), Jason.encode!(applied))
    File.write!(Path.join(home, "effective"), Jason.encode!(effective))
    opts = [worker: worker, home: home, user: "fixture", path: "/bin:/usr/bin"]
    opts = Keyword.put(opts, :claude_config_dir, Path.join(home, "claude-state"))
    assert {:ok, facts} = ClaudeHost.probe(%{cwd: home}, cli, opts)
    facts
  end

  defp settings_script do
    ~S"""
    #!/bin/sh
    set -eu
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      case "$line" in
        *'"subtype":"initialize"'*) body='{"models":[],"current_permission_mode":"default"}' ;;
        *'"subtype":"get_settings"'*) body=$(printf '{"applied":%s,"effective":%s}' "$(cat "$HOME/applied")" "$(cat "$HOME/effective")") ;;
      esac
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$body"
    done
    """
  end

  # A session at work takes a message from another of the owner's Claude Code
  # sessions, whatever the CLI's own settings say of a headless one.
  test "a launch says Ultracode on or off wherever Claude Code offers it, and nothing elsewhere" do
    open = %{"crossSessionInbound" => "accept"}
    assert settings(true) == [Map.put(open, "ultracode", true)]
    assert settings(false) == [Map.put(open, "ultracode", false)]
    assert settings(nil) == [open]
  end

  defp settings(position) do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    chosen = Map.put(@selected, :ultracode, position)
    task = %{native_id: "source-id", cwd: "/work"}
    assert {:ok, %{argv: argv}} = ClaudeHost.plan(task, @host, chosen, opts)
    for ["--settings", json] <- Enum.chunk_every(argv, 2, 1), do: Jason.decode!(json)
  end
end
