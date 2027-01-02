defmodule FermixChannels.Harness.RunQuestionWholeWayTest do
  @moduledoc """
  What the harness of a coding run asks, from its program to the chat that the run is from, and
  the answer from the command that is typed there back to the program. The run manager, Code with
  its stores and its worker, the gateway's commands and their tokens are the ones an engine
  runs. Only the harness's program is a script, and the chat is the test's own process.
  """
  # Who owns the chat is the application's to say.
  use ExUnit.Case, async: false

  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixChannels.Gateway.Authorizer
  alias FermixChannels.Gateway.Commands
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Source
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.Ledger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Manager
  alias FermixCore.Harness.RunSupervisor
  alias FermixCore.Memory.ConversationStore
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm

  @moduletag :capture_log

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000
  @root Path.expand("../../../../..", __DIR__)
  @answered "That was answered already, or the harness no longer asks for it."
  @over "That run waits for no answer any more."
  @card %{
    type: "decision",
    ref: "ask-1",
    kind: "command",
    title: "Run a command",
    detail: "paper crease --twice",
    choices: [
      %{id: "yes", kind: "allow_once", label: "Allow once"},
      %{id: "no", kind: "deny", label: "Deny"}
    ]
  }

  # The channel of the chat, whose address is the test's own process.
  defmodule Post do
    def address, do: self() |> :erlang.term_to_binary() |> Base.encode64()

    def send_message(address, text, _opts) do
      address |> Base.decode64!() |> :erlang.binary_to_term() |> send({:delivered, text})
      :ok
    end
  end

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup ctx do
    Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-pear")
    c = CodeProjects.start!()
    script = start_supervised!({Agent, fn -> nil end}, id: :script)

    more = [
      harnesses: [PaperHarness],
      total_memory_bytes: 64 * 1024 ** 3,
      check: fn vendor, _ -> %{ready: true, state: :ready, account_id: "a", vendor: vendor} end,
      prepare: fn task, _request, _opts -> program(task, Agent.get(script, & &1)) end
    ]

    runtime = CodingDriver.options(worker: ctx.worker)
    s = %{c.s | opts: c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)}
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, :phone)
    source = {:catalog, {:activate, Map.merge(c.source, %{vendor: "paper", account_id: "a"})}}
    assert {:ok, :active} = MachineStore.operation(source, server: c.store)
    runs_root = SafeRm.make_tmp_dir!("run-questions")
    on_exit(fn -> SafeRm.rm_rf!(runs_root) end)
    gate = Path.join(c.dir, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    %{s: s, dir: c.dir, gate: gate, script: script, manager: manager!(s, c.store, runs_root)}
  end

  test "a yes or a no typed in the chat of a run reaches its harness, once", ctx do
    for {command, given, said} <- [
          {"confirm", "yes", "Allowed once."},
          {"deny", "no", "Refused."}
        ] do
      %{id: id, token: token, text: text} = asked!(ctx)

      assert text == """
             [run #{id}] Paper Harness, in the folder #{Path.basename(ctx.dir)}, asks:
             ```
             Run a command
             paper crease --twice
             ```
             Allow it once with `/confirm #{token}`, or refuse it with `/deny #{token}`. You can \
             also answer in Code. The run's time goes on while it waits.\
             """

      assert typed!(ctx, "/#{command} #{token}") == said
      assert %{status: "completed"} = let_end!(ctx, id)
      assert given(ctx) == given
      for late <- ~w(confirm deny), do: assert(typed!(ctx, "/#{late} #{token}") == @answered)
    end

    # None of it is in what the chat's agent reads.
    assert ConversationStore.get_history({"telegram", Post.address(), :root}) == []
  end

  test "an answer in Code takes the chat's place, and of both at once one counts", ctx do
    %{id: id, token: token, task: task} = asked!(ctx)
    assert {:ok, %{"accepted" => true}} = in_code!(ctx, task, "deny")
    assert typed!(ctx, "/confirm #{token}") == @answered
    assert %{status: "completed"} = let_end!(ctx, id)
    assert given(ctx) == "no"

    %{id: id, token: token, task: task} = asked!(ctx)
    card = card!(ctx, task)
    there = Task.async(fn -> in_code!(ctx, task, card, "deny") end)
    here = typed!(ctx, "/confirm #{token}")
    there = Task.await(there, @turn_ms)
    assert %{status: "completed"} = let_end!(ctx, id)
    accepted? = match?({:ok, %{"accepted" => true}}, there)
    assert {given(ctx), here, accepted?} in [{"yes", "Allowed once.", false}, {"no", here, true}]
    if accepted?, do: assert(here != "Allowed once.")
  end

  test "a request of a run that is stopped can be answered no more", ctx do
    %{id: id, token: token} = asked!(ctx)
    assert :ok = Manager.cancel(id, :owner, ctx.manager)
    assert %{status: "cancelled"} = over!(ctx, id)
    assert typed!(ctx, "/confirm #{token}") == @over
  end

  # A run that asks, once its chat has the message, with the token that is in it.
  defp asked!(ctx) do
    :ok = Agent.update(ctx.script, fn _ -> asks() end)

    request = %{
      vendor: "paper",
      prompt: "Fold a crane",
      cwd: ctx.dir,
      ctx: %{},
      snapshot: %{
        origin_kind: "chat",
        parent_job_id: nil,
        delivery_mode: "channel",
        platform: "telegram",
        destination: Post.address()
      },
      origin_session_id: "telegram:#{Post.address()}:root"
    }

    assert {:ok, id} = Manager.start_run(request, ctx.manager)
    assert_receive {:coding_activity, _, task, :needs_input}, @turn_ms
    assert_receive {:delivered, text}, @turn_ms
    assert [_, token] = Regex.run(~r|/confirm ([A-Z2-7]{8})`|, text)
    %{id: id, task: task, token: token, text: text}
  end

  # What the chat's owner types there, and what the chat is told.
  defp typed!(ctx, text) do
    test = self()

    message =
      Message.new!(%{
        id: "msg-#{System.unique_integer([:positive])}",
        content: text,
        sender: "pear",
        channel: "telegram",
        chat_id: Post.address(),
        reply_target: Post.address(),
        metadata: %{user_id: "owner-pear"}
      })

    {:ok, authorization} =
      message |> Map.from_struct() |> Source.from_message() |> Authorizer.resolve()

    context = %{
      conversation_key: {"telegram", Post.address(), :root},
      authorization: authorization,
      harness_manager: ctx.manager
    }

    say = fn {:text, said} -> send(test, {:said, said}) end
    assert :ok = Commands.dispatch(Commands.parse(message), say, context)
    assert_receive {:said, said}, @turn_ms
    said
  end

  defp let_end!(ctx, id) do
    open = CodingDriver.open_gate(ctx.gate)
    row = over!(ctx, id)
    File.close(open)
    row
  end

  # The run's row once the chat has its end.
  defp over!(ctx, id) do
    assert_receive {:delivered, "[run " <> _}, @turn_ms
    assert :sys.get_state(ctx.manager, @turn_ms).runs == %{}
    assert {:ok, row} = Ledger.get(id, server: ctx.s.repo)
    row
  end

  defp in_code!(ctx, task, kind), do: in_code!(ctx, task, card!(ctx, task), kind)

  defp in_code!(ctx, task, {card, revision}, kind) do
    assert %{"id" => choice} = Enum.find(card["choices"], &(&1["kind"] == kind))
    answer = Map.take(card, ~w(turn_id decision_id digest))

    answer =
      Map.merge(answer, %{"task_id" => task, "choice_id" => choice, "expected_rev" => revision})

    Service.call(ctx.s, request(ctx.s, "answer", answer))
  end

  defp card!(ctx, task) do
    open = request(ctx.s, "open", %{"task_id" => task})
    assert {:ok, %{"pending" => [card], "revision" => revision}} = Service.call(ctx.s, open)
    {card, revision}
  end

  defp given(ctx), do: ctx.dir |> Path.join("given") |> File.read!()

  # It asks, keeps the choice it is given in the folder it works in, and waits to be let to its end.
  defp asks do
    kept = ~S{printf '%s' "$line" | sed -E 's/.*"choice":"([^"]+)".*/\1/' | tr -d '\n' > given}

    [
      print(@card),
      "IFS= read -r line",
      kept,
      print(%{type: "resolved", ref: @card.ref}),
      print(%{type: "item", kind: "reply", phase: "final", text: "A folded crane."}),
      # Where it was stopped, this is what the stop is answered with.
      ~s(case "$line" in *interrupt*\) #{print(%{type: "result", outcome: "interrupted"})}; exit;; esac),
      "IFS= read -r passed < gate",
      print(%{type: "result", outcome: "completed"})
    ]
  end

  defp program(task, says) do
    bound = print(%{type: "bound", native_id: task[:native_id] || "sheet-#{task.task_id}"})
    started = print(%{type: "started", native_turn: "f-1", model: "folder-2"})
    script = Enum.join(["IFS= read -r line", bound, "IFS= read -r line", started | says], "\n")
    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    launch = %{CodingDriver.stays_up() | stop_ms: 60_000}
    {:ok, Map.merge(program, %{launch: launch, interrupt: true})}
  end

  defp print(event), do: "printf '%s\\n' '#{Jason.encode!(event)}'"

  # Who gives it its tokens is what the configuration that a release has says.
  defp manager!(s, store, runs_root) do
    unique = System.unique_integer([:positive])
    supervisor = :"run_question_runs_#{unique}"
    start_supervised!({RunSupervisor, name: supervisor}, id: supervisor)

    shipped = Config.Reader.read!(Path.expand("config/config.exs", @root), env: :prod)
    named = get_in(shipped, [:fermix_core, :harness_request_confirmations])
    Application.put_env(:fermix_core, :harness_request_confirmations, named)

    opts = [
      name: :"run_question_manager_#{unique}",
      repo: s.repo,
      run_supervisor: supervisor,
      artifacts_opts: [runs_root: runs_root, quota_gb: 1000, min_free_gb: 0],
      delivery_opts: [adapter: Post],
      sign_in: [store: store],
      code: s.opts
    ]

    start_supervised!(%{id: :manager, start: {Manager, :start_link, [opts]}})
    _ = :sys.get_state(opts[:name])
    opts[:name]
  end
end
