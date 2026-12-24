defmodule FermixCore.Coding.SessionExchangeTest do
  @moduledoc """
  Two sessions of one computer write to each other through the real store, the
  real worker, the real live owner and the real delivery. Each CLI is a script
  that speaks the worker's own events, so it calls a tool as Claude Code's
  driver relays one.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    root = SafeRm.make_tmp_dir!("code-exchange")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    for name <- ~w(orchard harbour), do: File.mkdir_p!(Path.join([root, "code", name, ".git"]))
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    store = CodingStore.start!()
    path = Path.join(private, "home.db")
    child = {Repo, name: nil, enabled: true, coding_store: store, database_path: path}
    repo = start_supervised!(child)
    scripts = start_supervised!({Agent, fn -> %{} end})
    runtime = CodingDriver.options(worker: ctx.worker)
    check = fn v, _ -> %{vendor: v, account_id: "userA", ready: true, state: :ready} end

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

    opts =
      Keyword.merge(runtime,
        repo: repo,
        store: store,
        index: index,
        epoch: 1,
        check: check,
        passive: check,
        prepare: &prepare(scripts, &1, &2, &3),
        computer_name: "Lab",
        always_on?: false,
        enabled?: fn -> true end,
        computers: fn -> {:ok, []} end,
        os_home: Path.join(root, "code"),
        home: private,
        protected: []
      )

    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    {:ok, s, _} = Service.open(who, opts)
    {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, :phone)
    %{s: s, opts: opts, store: store, root: root, scripts: scripts}
  end

  # The CLI of a folder's next turn is the next script the test gave it.
  defp prepare(scripts, task, _request, _opts) do
    name = Path.basename(task.cwd)

    case Agent.get_and_update(scripts, &Map.pop_lazy(&1, name, fn -> [] end)) do
      [] ->
        {:error, :cli_unavailable}

      [{:refuse, reason} | rest] ->
        :ok = Agent.update(scripts, &Map.put(&1, name, rest))
        {:error, reason}

      [script | rest] ->
        :ok = Agent.update(scripts, &Map.put(&1, name, rest))
        env = %{"LANG" => "C", "PATH" => "/usr/bin:/bin"}
        program = %{program: "/bin/sh", argv: ["-c", script], env: env, cwd: task.cwd}
        {:ok, Map.merge(program, %{steer: true, interrupt: true, session_tools: true})}
    end
  end

  defp next_turn(ctx, name, steps) do
    script = if is_list(steps), do: script(name, steps), else: steps
    Agent.update(ctx.scripts, &Map.update(&1, name, [script], fn given -> given ++ [script] end))
  end

  # A CLI that opens its session, reads its prompt into `prompts` of its
  # folder, names its native turn and goes on with `steps`.
  defp script(name, steps) do
    opening = [
      {:hear, "opens"},
      {:say, %{type: "bound", native_id: "native-#{name}"}},
      {:hear, "prompts"},
      {:say, %{type: "started", native_turn: "t#{System.unique_integer([:positive])}"}}
    ]

    Enum.join(["set -eu" | Enum.map(opening ++ steps, &step/1)], "\n")
  end

  defp step({:say, event}), do: "printf '%s\\n' " <> quoted(Jason.encode!(event))
  defp step({:hear, file}), do: ~s(IFS= read -r line; printf '%s\\n' "$line" >> #{file})
  defp step({:gate, name}), do: "IFS= read -r passed < #{name}"

  defp quoted(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  defp calls(name, arguments) do
    call = %{type: "tool_call", ref: "c1", name: name, arguments: arguments}
    [{:say, call}, {:hear, "answers"}]
  end

  defp sends(to, message, reply \\ true),
    do: calls("message_session", %{session: to, message: message, reply: reply})

  defp says(text), do: [{:say, %{type: "item", kind: "reply", phase: "final", text: text}}]

  defp ends(text \\ "Done."),
    do: says(text) ++ [{:say, %{type: "result", outcome: "completed"}}]

  defp heard(ctx, name, file) do
    [ctx.root, "code", name, file]
    |> Path.join()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # A session of the folder, whose first turn has ended.
  defp session(ctx, name) do
    {:ok, %{"folders" => folders}} = Service.call(ctx.s, request(ctx.s, "folders"))
    %{"folder_id" => folder, "revision" => rev} = Enum.find(folders, &(&1["name"] == name))
    grant = request(ctx.s, "grant", %{"folder_id" => folder, "expected_rev" => rev})
    {:ok, _} = Service.call(ctx.s, grant)
    next_turn(ctx, name, ends())

    turn = %{
      "text" => "Look at the #{name}",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => folder,
      "expected_rev" => 0
    }

    {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", turn))
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  defp continue(ctx, id, text \\ "Go on") do
    attrs = %{"text" => text, "intent" => "continue", "task_id" => id}
    attrs = Map.put(attrs, "expected_rev", row(ctx, id)["revision"])
    assert {:ok, receipt} = Service.call(ctx.s, request(ctx.s, "turn", attrs))
    receipt
  end

  defp row(ctx, id) do
    {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  defp delivering(ctx, opts \\ []) do
    start_supervised!({Delivery, Keyword.merge([name: nil] ++ ctx.opts, opts)})
  end

  defp next(ctx, id) do
    {:ok, found} = MachineStore.operation({:message, {:next, id}}, server: ctx.store)
    found
  end

  test "a message starts the other session, whose answer starts the first one again", ctx do
    apples = session(ctx, "orchard")
    boats = session(ctx, "harbour")
    delivering(ctx)
    next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends("Asked."))
    next_turn(ctx, "harbour", ends("The hull is done."))
    next_turn(ctx, "orchard", ends("Then I go on."))
    continue(ctx, apples)
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
    assert_receive {:coding_activity, _, ^boats, :completed}, @turn_ms
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms

    assert [%{"type" => "tool_answer", "ref" => "c1", "error" => false, "text" => sent}] =
             heard(ctx, "orchard", "answers")

    assert sent =~ boats

    assert %{"text" => asked} = List.last(heard(ctx, "harbour", "prompts"))
    assert {:ok, %{from: from, text: "Is the hull done?"}} = SessionMessage.read(asked)
    assert %{task_id: ^apples, title: "Look at the orchard", agent: "codex"} = from
    assert from.kind == "message"

    assert %{"text" => answered} = List.last(heard(ctx, "orchard", "prompts"))
    assert {:ok, %{from: from, text: "The hull is done."}} = SessionMessage.read(answered)
    assert %{task_id: ^boats, kind: "answer"} = from
    assert next(ctx, apples) == nil and next(ctx, boats) == nil
  end
end
