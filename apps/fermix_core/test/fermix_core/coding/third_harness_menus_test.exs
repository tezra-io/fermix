defmodule FermixCore.Coding.ThirdHarnessMenusTest do
  @moduledoc """
  What only some harnesses can do, asked of two that nothing else in the tree names. Paper
  (`FermixTestSupport.PaperHarness`) can do none of it, so each part of Code goes without
  it: no menus, no rename, no picture, a recap that says only how the session stands, and
  nothing started for a terminal. Pencil (`FermixTestSupport.PencilHarness`) has menus, in
  words of its own that no other harness has.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Recap
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.ThirdHarness
  import FermixTestSupport.CodingDriver, only: [request: 3]

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  defp tmp!(name) do
    dir = SafeRm.make_tmp_dir!("third-harness-#{name}")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    dir
  end

  # A program there is no reason to start: one that is started leaves a file.
  defp untouched!(dir, name) do
    cli = Path.join(dir, name)
    File.write!(cli, "#!/bin/sh\ntouch '#{dir}/started'\n")
    File.chmod!(cli, 0o755)
    [home: dir, path: "/usr/bin:/bin", user: "someone", find_executable: fn _name -> cli end]
  end

  describe "a recap" do
    defp job(dir, agent) do
      %{
        task_id: "task",
        agent: agent,
        native_id: "s-1",
        source_path: nil,
        cwd: dir,
        root: dir,
        model: nil,
        holder: "idle",
        turn_at: 100,
        outcome: "completed",
        attempts: 1,
        quiet_s: 300,
        last: nil
      }
    end

    defp here do
      %{
        store: CodingStore.start!(),
        home: "home",
        owner: "owner",
        executor_id: "lab",
        opts: [registry: nil]
      }
    end

    test "is not asked for where no copy of a session can be asked" do
      dir = tmp!("recap")

      assert Recap.ask(here(), job(dir, "paper"), untouched!(dir, "paper")) ==
               {:error, :recap_unsupported}

      refute File.exists?(Path.join(dir, "started"))
    end

    test "is asked of a copy as its harness asks one", ctx do
      dir = tmp!("recap")
      cli = Path.join(dir, "pencil")

      File.write!(cli, """
      #!/bin/sh
      printf '%s' "$2" > '#{dir}/question'
      echo "Recap: A crane, on both sides."
      echo "Next: Shade it."
      """)

      File.chmod!(cli, 0o755)
      opts = [home: dir, path: "/usr/bin:/bin", user: "someone", worker: ctx.worker]
      opts = Keyword.put(opts, :find_executable, &if(&1 == "pencil", do: cli))
      assert {:ok, answer} = Recap.ask(here(), job(dir, "pencil"), opts)
      assert {answer.text, answer.next_step} == {"A crane, on both sides.", "Shade it."}
      assert {answer.model, answer.outcome} == {"2H", "completed"}
      assert File.read!(Path.join(dir, "question")) =~ "This request stands outside the session"
    end
  end

  describe "a picture" do
    test "is refused before it is copied, whatever it is" do
      copy = fn id -> flunk("copied #{id}") end
      s = %{opts: [home: tmp!("picture"), attachments: %{max_bytes: 20_971_520, copy: copy}]}
      File.mkdir_p!(Attachments.copies_dir(s.opts))
      send = %{"type" => "coding_turn", "intent" => "start", "attach_ids" => ["shot_01"]}
      assert Attachments.take(s, send, "paper") == {:error, :attachments_unsupported}
    end
  end

  describe "the sentence for a session that is open elsewhere" do
    test "says to fork it only where its harness can" do
      assert Protocol.failure_message("held_elsewhere", "claude") =~ "Fork it, or close it there"
      said = Protocol.failure_message("held_elsewhere", "paper")
      refute said =~ ~r/fork/i
      assert said =~ "Close it there to continue here."
    end
  end

  describe "the menus" do
    # The program is asked its version and its account, as for any harness, and no more.
    test "are empty where a harness says nothing of itself", ctx do
      dir = tmp!("menus")
      {s, fields} = computer(ctx, "paper", dir, ~s(printf '%s\\n' "$@" >> "$HOME/asked"))
      view = ThirdHarness.options!(s, fields)
      assert %{"models" => [], "permissions" => [], "permission_fields" => []} = view
      assert %{"selected_permission_id" => nil, "policy_revision" => <<_, _::binary>>} = view
      refute File.exists?(Path.join(dir, "asked"))
    end

    test "are what a harness says they are, in its own words", ctx do
      {s, fields} = computer(ctx, "pencil", tmp!("menus"), "exit 1")
      view = ThirdHarness.options!(s, fields)
      assert %{"models" => [hard, soft], "permissions" => [own, front, both]} = view
      assert {hard["label"], hard["default"]} == {"Hard", true}
      assert Enum.map(hard["efforts"], & &1["name"]) == ["Light", "Firm"]
      assert {soft["label"], soft["default"]} == {"Soft", false}

      assert Enum.map([own, front, both], & &1["label"]) ==
               ["Use host settings", "Draw on front", "Draw on both"]

      # A soft pencil smudges, so it is not offered both sides.
      assert hard["permission_ids"] == Enum.map([own, front, both], & &1["id"])
      assert soft["permission_ids"] == Enum.map([own, front], & &1["id"])

      assert [%{"id" => "side", "label" => "Side", "editable" => true} = side] =
               view["permission_fields"]

      assert side["reported"] == "front"

      assert Enum.map(side["choices"], &{&1["label"], &1["permission_ids"]}) ==
               [{"Both sides", [both["id"]]}, {"The front only", [front["id"]]}]
    end

    test "that are empty take no choice, and are still what a Send was made from", ctx do
      {s, fields} = computer(ctx, "paper", tmp!("menus"), "exit 1")
      view = ThirdHarness.options!(s, fields)
      turn = %{"intent" => "start", "expected_rev" => 0, "text" => "Fold a crane"}
      turn = fields |> Map.merge(turn) |> ThirdHarness.chosen(view)

      for {field, why} <- [
            {%{"permission_id" => "front"}, :invalid_permission},
            {%{"model_id" => "2H"}, :invalid_model},
            {%{"policy_revision" => "another"}, :stale_options}
          ],
          do: assert(Service.call(s, request(s, "turn", Map.merge(turn, field))) == {:error, why})
    end
  end

  describe "a request from the owner's terminal" do
    test "has a door for each harness whose terminals can ask, and no other" do
      assert [_ | _] = claude = Harnesses.fetch!("claude").terminal_children()
      assert [_ | _] = codex = Harnesses.fetch!("codex").terminal_children()
      assert Executor.Supervisor.terminals() == codex ++ claude
      assert Executor.Supervisor.terminals(harnesses: [Harness.Claude, PaperHarness]) == claude
      assert Executor.Supervisor.terminals(harnesses: [PaperHarness]) == []
    end

    # The store that would know of a denied step is not even asked.
    test "leaves a failed step as it is where there is no such door" do
      items = [%{kind: "tool_result", status: "failed", item_id: "c1", call_id: "c1"}]
      s = %{store: :no_store_of_that_name}

      for agent <- ["paper", "pencil"],
          do:
            assert(TerminalCards.denied(s, %{agent: agent, task_id: "t"}, items) == {:ok, items})

      for agent <- ["codex", "claude"],
          do: assert({:error, _} = TerminalCards.denied(s, %{agent: agent, task_id: "t"}, items))
    end
  end

  describe "the files a harness reads as it starts" do
    test "are reviewed for every harness, its own beside the others'" do
      dir = tmp!("startup")
      File.mkdir_p!(Path.join(dir, ".pencil"))
      File.mkdir_p!(Path.join(dir, ".paper"))
      before = VendorConfig.files(dir)
      File.write!(Path.join(dir, ".paper/paper.toml"), "side = 1")
      assert VendorConfig.files(dir) == before
      File.write!(Path.join(dir, ".pencil/desk.json"), "{}")
      assert %{".pencil/desk.json" => "sha256:" <> _} = VendorConfig.files(dir)
    end

    test "take no rule of a harness that saves none in a project" do
      dir = tmp!("rule")
      rule = %{"toolName" => "Bash", "ruleContent" => "make test"}

      update = %{
        "type" => "addRules",
        "behavior" => "allow",
        "destination" => "localSettings",
        "rules" => [rule]
      }

      dirs = %{personal: dir, shared: dir}
      saved = &VendorConfig.saved_rule(&1, update, "Bash(make test)", dirs)
      assert {:ok, ^dir, %{file: ".claude/settings.local.json"}} = saved.("claude")
      for agent <- ["codex", "paper", "pencil"], do: assert(saved.(agent) == :none)
    end
  end

  # The project's folder of `ctx`, with `script` as the program of `agent` in `home`.
  defp computer(ctx, agent, home, script) do
    c = CodeProjects.start!()
    opts = CodingDriver.options(worker: ctx.worker)
    source = Map.merge(c.source, %{vendor: agent, account_id: "a"})
    operation = {:catalog, {:activate, source}}
    assert {:ok, :active} = MachineStore.operation(operation, server: c.store)
    s = ThirdHarness.computer(%{c.s | opts: Keyword.merge(c.s.opts, opts)}, home, script)
    {s, %{"folder_id" => c.folder, "agent" => agent}}
  end
end
