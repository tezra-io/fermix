defmodule FermixCore.Coding.BriefCaptureTest do
  # A real Code turn on a shared project, from the owner's words and the
  # agent's final reply through the summary call to the saved brief.
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Home.BriefBatch
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeBriefs
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import FermixTestSupport.CodingDriver, only: [request: 3]

  @goal "Prevent duplicate charges when a phone retries while offline. Keep the check on the server, because phones can retry without a connection."
  @reply "I added an idempotency check to `charge/2` in lib/payments/retry.ex.\n\nThe retry now looks up the payment key before it charges, so a reconnecting phone cannot pay twice. Next step: run the full suite before the March rollout.\n\n```\nmix test\n```"

  setup do
    root = SafeRm.make_tmp_dir!("brief-capture")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "Checkout")
    File.mkdir_p!(Path.join(project, ".git"))
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         coding_store: store,
         database_path: Path.join(private, "home.db")}
      )

    runtime = CodingDriver.options()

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

    check = fn v, _ -> %{vendor: v, account_id: "userA", ready: true, state: :ready} end
    test = self()

    key = %{
      provider: :openai,
      model: "fixture",
      auth_mode: :api_key,
      base_url: "https://t.invalid"
    }

    # The turn's settlement stamps its evidence with the system clock, so the
    # summary clock starts a minute before it and only ever moves far ahead.
    clock = start_supervised!({Agent, fn -> System.system_time(:second) - 60 end})

    opts =
      Keyword.merge(runtime,
        repo: repo,
        index: index,
        check: check,
        passive: check,
        computer_name: "Lab",
        always_on?: false,
        enabled?: fn -> true end,
        computers: fn -> {:ok, []} end,
        os_home: root,
        home: private,
        protected: [],
        prepare: &prepare/3,
        brief_enabled?: fn -> true end,
        brief_now: fn -> Agent.get(clock, & &1) end,
        brief_routes: fn -> {:ok, [{key, [recipient: test]}]} end,
        brief_adapter: CodeBriefs
      )

    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, s.device)

    assert {:ok, %{"folders" => [%{"folder_id" => folder, "revision" => rev}]}} =
             Service.call(s, CodingDriver.request(s, "folders"))

    grant = %{"folder_id" => folder, "expected_rev" => rev}
    assert {:ok, _} = Service.call(s, request(s, "grant", grant))

    assert {:ok, %{"projects" => [%{"project_id" => id}]}} =
             Service.call(s, CodingDriver.request(s, "projects"))

    c = CodeBriefs.select(%{s: s, project: id})
    %{c: c, s: s, folder: folder, clock: clock}
  end

  def prepare(task, _request, _opts) do
    final = Jason.encode!(%{type: "item", kind: "reply", phase: "final", text: @reply})

    script = """
    set -eu
    IFS= read -r open
    printf '%s\\n' '{"type":"bound","native_id":"session-B"}'
    IFS= read -r prompt
    printf '%s\\n' '#{final}'
    printf '%s\\n' '{"type":"result","outcome":"completed","text":"Done"}'
    """

    {:ok, %{program: "/bin/sh", argv: ["-c", script], env: %{"LANG" => "C"}, cwd: task.cwd}}
  end

  defp turn(ctx, attrs) do
    assert {:ok, %{"task_id" => task}} = Service.call(ctx.s, request(ctx.s, "turn", attrs))
    assert_receive {:coding_activity, _, ^task, :completed}, 15_000
    task
  end

  defp start(ctx, text) do
    turn(ctx, %{
      "text" => text,
      "intent" => "start",
      "agent" => "codex",
      "account_id" => "userA",
      "folder_id" => ctx.folder,
      "expected_rev" => 0
    })
  end

  defp continue(ctx, task, text) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => task}))

    turn(ctx, %{
      "text" => text,
      "intent" => "continue",
      "task_id" => task,
      "expected_rev" => view["revision"]
    })
  end

  defp summarize(ctx) do
    Agent.update(ctx.clock, &(&1 + 3_600))
    assert {:ok, %{saved: 1}} = BriefBatch.run(ctx.s.opts)
    assert {:ok, %{"rows" => [row]}} = CodeBriefs.call(ctx.c, "list")
    row
  end

  defp texts(row, kind), do: for(%{"kind" => ^kind, "text" => t} <- row["facts"], do: t)

  test "the owner's goal and reason and the agent's conclusion reach the brief, redacted", ctx do
    start(ctx, @goal)
    row = summarize(ctx)
    assert texts(row, "owner") == [@goal]

    assert texts(row, "agent") == [
             "The retry now looks up the payment key before it charges, so a reconnecting phone cannot pay twice. Next step: run the full suite before the March rollout."
           ]

    refute inspect(row) =~ "retry.ex"
    refute inspect(row) =~ "mix test"
  end

  test "an owner correction survives a later ordinary owner prompt in that session", ctx do
    task = start(ctx, @goal)
    row = summarize(ctx)

    edit = %{
      "task_id" => task,
      "expected_rev" => row["revision"],
      "text" => "Do not deploy until Monday."
    }

    assert {:ok, _} = CodeBriefs.call(ctx.c, "correct", edit)
    continue(ctx, task, "Add a test for the retry path.")
    row = summarize(ctx)
    assert "Do not deploy until Monday." in texts(row, "owner")
    assert "Add a test for the retry path." in texts(row, "owner")
  end
end
