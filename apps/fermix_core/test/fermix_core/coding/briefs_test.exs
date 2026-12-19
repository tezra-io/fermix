defmodule FermixCore.Coding.BriefsTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Home.BriefBatch
  alias FermixCore.Coding.Home.Briefs
  alias FermixCore.Coding.Home.BriefScheduler
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  import FermixTestSupport.CodeBriefs

  setup do
    start!()
  end

  defmodule BadSummary do
    def chat(_, [], _), do: {:ok, %{content: ~s({"sources":["invented"]})}}
  end

  defmodule Revoking do
    def chat([_, _], [], opts) do
      :ok = Keyword.fetch!(opts, :revoke).()
      {:ok, %{content: ~s({"sources":[]})}}
    end
  end

  test "a device leaving an unused home never creates the memory database", c do
    path = Path.join(c.dir, "no-code.db")
    repo = start_supervised!({Repo, name: nil, enabled: false, database_path: path}, id: :empty)
    assert :ok = Service.revoke("removed", repo: repo, registry: nil)
    assert {:ok, false} = Repo.coding(:present?, server: repo)
    refute File.exists?(path)
  end

  test "a home with durable memory disabled still serves Code, without enabling personal storage",
       c do
    path = Path.join(c.dir, "memory-off.db")

    repo =
      start_supervised!(
        {Repo, name: nil, enabled: false, coding_store: c.store, database_path: path},
        id: :private_repo
      )

    refute File.exists?(path)
    opts = Keyword.merge(c.opts, repo: repo, brief_enabled?: fn -> false end)

    who = %{
      role: :primary,
      caller: :independent,
      device: "desktop",
      client: :desktop,
      owner: "main"
    }

    assert {:ok, s, _} = Service.open(who, opts)

    assert {:ok, _} =
             Service.call(
               s,
               CodingDriver.request(s, "continue", %{"expected_rev" => 0})
             )

    assert {:ok, %{"rows" => []}} = Service.call(s, CodingDriver.request(s, "list"))
    assert {:error, :briefs_disabled} = call(%{c | s: s}, "options")
    assert {:error, :disabled} = Repo.get_harness_run("missing", server: repo)
    assert %{enabled: false} = :sys.get_state(repo)
  end

  test "the scheduler runs one batch at a time, disarms when sharing ends and never owns the CLI",
       c do
    test = self()
    flag = start_supervised!({Agent, fn -> true end})

    runner = fn _ ->
      send(test, {:sweep, self()})

      receive do
        :finish -> {:ok, %{calls: 0, saved: 0, errors: 0}}
      after
        10_000 -> {:error, :timed_out}
      end
    end

    scheduler =
      start_supervised!(
        {BriefScheduler,
         name: nil, repo: c.s.repo, brief_enabled?: fn -> Agent.get(flag, & &1) end, run: runner}
      )

    assert_receive {:sweep, pid}
    send(scheduler, :sweep)
    assert %{job: %{pid: ^pid}} = :sys.get_state(scheduler)
    refute_received {:sweep, _}
    ref = Process.monitor(pid)
    Agent.update(flag, fn _ -> false end)
    BriefScheduler.changed(false, scheduler)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert %{timer: nil} = :sys.get_state(scheduler)
  end

  test "a computer coming back after sharing is off still receives the queued erasure", c do
    c = select(c)
    owner = self()
    restored = start_supervised!({Agent, fn -> false end})

    online = fn ->
      if Agent.get(restored, & &1) do
        true
      else
        send(owner, {:online_check, self()})

        receive do
          {:online, answer} -> answer
        after
          10_000 -> flunk("missing availability answer")
        end
      end
    end

    opts = Keyword.merge(c.opts, name: nil, enabled?: online, brief_enabled?: fn -> false end)
    scheduler = start_supervised!({BriefScheduler, opts})
    assert_receive {:online_check, first}
    ref = Process.monitor(first)
    send(first, {:online, false})
    assert_receive {:DOWN, ^ref, :process, ^first, _}

    assert {:ok, [{_, %{route_id: nil, dirty: true}}]} =
             Briefs.home(opts, :work)

    send(scheduler, :reconcile)
    assert_receive {:online_check, second}
    ref = Process.monitor(second)
    Agent.update(restored, fn _ -> true end)
    send(second, {:online, true})
    assert_receive {:DOWN, ^ref, :process, ^second, _}, 10_000
    assert {:ok, []} = Briefs.home(opts, :work)
    refute_received {:brief_call, _, _}
  end

  test "using Code never spends on a summary, sharing requires a project and a named route", c do
    observe(c, 1)
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 600))
    off = disable(c)
    assert {:error, :briefs_disabled} = call(off, "options")
    assert {:error, :project_unavailable} = call(%{c | project: "missing"}, "options")

    assert {:ok, %{"enabled" => false, "revision" => 0, "routes" => [choice], "day_limit" => 12}} =
             call(c, "options")

    assert choice["model"] == "fixture" and choice["provider"] == "openai"
    assert [%{"model" => "fixture"}] = choice["recipients"]
    refute inspect(choice) =~ ~s("recipient")

    assert {:error, :route_changed} =
             call(c, "select", %{"route_id" => "wrong", "expected_rev" => 0})

    c = select(c)
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 900))
    assert {:ok, %{"rows" => []}} = call(c, "list")
    refute_received {:brief_call, _, _}
  end

  test "only the selected summary provider receives safe evidence, never tools or cross-task history",
       c do
    c = select(c)
    observe(c, 1)
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 300))
    assert {:ok, %{calls: 1, saved: 1}} = BriefBatch.run(at(c, 301))
    assert_received {:brief_call, messages, opts}
    assert opts[:agent] == "code_brief" and is_binary(opts[:session_id])
    assert inspect(messages) =~ "Delay the rollout."
    refute inspect(messages) =~ c.dir
    refute inspect(messages) =~ c.s.home
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 1000))

    assert {:ok,
            %{
              "rows" => [row],
              "category" => "coding_task",
              "spent" => %{"calls" => 1, "input" => 40, "output" => 12}
            }} =
             call(c, "list")

    assert row["status"] == "current" and row["covered"] == 1

    assert {:ok, %{"revision" => next}} =
             call(c, "correct", %{
               "expected_rev" => row["revision"],
               "task_id" => row["task_id"],
               "text" => "Decide in March."
             })

    assert {:ok, %{"rows" => [%{"facts" => [%{"text" => "Decide in March."}]}]}} =
             call(c, "list")

    assert {:ok, %{"forgotten" => true}} =
             call(c, "forget", %{"expected_rev" => next, "task_id" => row["task_id"]})

    assert {:ok, %{"rows" => []}} = call(c, "list")
  end

  test "replacing the provider endpoint or adding another recipient invalidates consent", c do
    c = select(c)
    observe(c, 1)
    opts = at(c, 600)
    moved = %{c.key | base_url: "https://other.invalid"}

    for routes <- [[{moved, []}], [{c.key, []}, {moved, []}]] do
      changed = Keyword.put(opts, :brief_routes, fn -> {:ok, routes} end)
      assert {:ok, %{calls: 0}} = BriefBatch.run(changed)
    end

    refute_received {:brief_call, _, _}
    assert {:ok, %{"revision" => 2}} = call(c, "exclude", %{"expected_rev" => 1})
    assert {:error, :brief_revoked} = call(c, "list")
    assert {:ok, %{calls: 0}} = BriefBatch.run(opts)
  end

  defmodule RejectedSummary do
    def chat(_, [], _), do: {:error, {:remote, "private provider text"}}
  end

  test "coverage reports a safe failure category without exposing provider text", c do
    c = select(c)
    observe(c, 1)
    opts = Keyword.put(at(c, 400), :brief_adapter, RejectedSummary)

    assert {:ok, %{calls: 1, saved: 0, errors: 1, reasons: %{summary_failed: 1}} = state} =
             BriefBatch.run(opts)

    refute inspect(state) =~ "private provider text"
  end

  defmodule LostCall do
    def chat(_, [], _), do: exit(:lost_answer)
  end

  test "a restart after a charged request cannot spend a second time on that attempt", c do
    c = select(c)
    observe(c, 1)
    opts = Keyword.put(at(c, 400), :brief_adapter, LostCall)
    assert catch_exit(BriefBatch.run(opts)) == :lost_answer
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 500))
    assert {:ok, %{calls: 1, saved: 1}} = BriefBatch.run(at(c, 800))
    assert {:ok, %{"spent" => %{"calls" => 2, "unreported" => 1}}} = call(c, "list")
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 1100))
  end

  test "the primary enforces a four-task batch and durable daily budget including rejected results",
       c do
    c = select(c)
    for n <- 1..15, do: observe(c, n)
    opts = at(c, 600) |> Keyword.put(:brief_adapter, BadSummary)

    for n <- 1..3 do
      assert {:ok, %{calls: 4, saved: 0, errors: 4, reasons: %{invalid_summary: 4}}} =
               BriefBatch.run(opts)

      assert {:ok, %{"spent" => %{"calls" => spent}}} = call(c, "list")
      assert spent == 4 * n
    end

    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 1500))
    assert {:ok, %{calls: 4, saved: 4}} = BriefBatch.run(at(c, 86_500))
  end

  test "consent revoked during a call fences publication and clears evidence on the executor",
       c do
    c = select(c)
    observe(c, 1)

    revoke = fn ->
      assert {:ok, _} = call(c, "exclude", %{"expected_rev" => 1})
      :ok
    end

    routes = fn -> {:ok, [{c.key, [revoke: revoke]}]} end

    assert {:ok, %{calls: 1, saved: 0}} =
             BriefBatch.run(
               Keyword.merge(at(c, 600), brief_routes: routes, brief_adapter: Revoking)
             )

    c = select(c, 2)
    assert {:ok, %{"rows" => []}} = call(c, "list")
  end

  test "turning off global memory or the machine switch severs the permission, including after restart",
       c do
    c = select(c)
    observe(c, 1)
    off = disable(c)
    assert {:ok, %{calls: 0}} = BriefBatch.run(off.s.opts)
    assert {:error, :brief_revoked} = call(c, "list")
    assert {:ok, %{calls: 0}} = BriefBatch.run(at(c, 600))
    assert {:ok, %{"enabled" => false, "revision" => 2}} = call(c, "options")
    assert :ok = Service.revoke(c.s.device, c.s.opts)
    assert {:error, :continue_required} = call(c, "options")
  end

  defp disable(c), do: put_in(c.s.opts[:brief_enabled?], fn -> false end)
end
