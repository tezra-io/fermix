defmodule FermixCore.Tools.CodingRunTest do
  # async: false — the advertise?/1 and default-harness tests set the global `:harness`
  # app-env and the detector seam, and restore them. The execute tests stub the manager via
  # the `:harness_manager` context seam, so they touch no OS process or real repo.
  use ExUnit.Case, async: false

  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Harness.Vendors
  alias FermixCore.Tools.CodingRun
  alias FermixTestSupport.PaperAdapter
  alias FermixTestSupport.TelemetryCapture

  # A stub `Harness.Manager`: the real `Manager.start_run/2` is pointed at this pid
  # via the `:harness_manager` context seam, so it must answer its GenServer
  # protocol. It echoes every `start_run` to the test so refusals can assert
  # admission was never reached.
  defmodule StubManager do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))
    def init(state), do: {:ok, state}

    def handle_call({:start_run, request}, _from, state) do
      notify(state, {:start_run, request})
      {:reply, Map.get(state, :start_run_reply, {:ok, "hr_stub000001"}), state}
    end

    def handle_call({:block_scheduled, block}, _from, state) do
      notify(state, {:block_scheduled, block})
      {:reply, :ok, state}
    end

    defp notify(%{sink: pid}, message) when is_pid(pid), do: send(pid, message)
    defp notify(_state, _message), do: :ok
  end

  defmodule EmptyAllowlistRegistry do
    def get_job(_id, _opts), do: {:ok, %{allowed_tools: []}}
  end

  # An allowlisted job row so the scheduled-origin authorization gate passes and
  # consent becomes the gate under test.
  defmodule AllowlistedRegistry do
    def get_job(_id, _opts), do: {:ok, %{allowed_tools: ["coding_run"]}}
  end

  # A `Memory.Repo` stub: the job a scheduled origin resolves its delivery snapshot from,
  # and the finished run a follow-up turn goes on from.
  defmodule MemoryRepoStub do
    use GenServer

    def start_link(rows), do: GenServer.start_link(__MODULE__, rows)
    def init(rows), do: {:ok, rows}

    def handle_call({:get_scheduled_job, _id}, _from, rows),
      do: {:reply, {:ok, Map.fetch!(rows, :job)}, rows}

    def handle_call({:get_harness_run, id}, _from, rows) do
      case rows do
        %{run: %{id: ^id} = run} -> {:reply, {:ok, run}, rows}
        _no_such_run -> {:reply, {:error, :not_found}, rows}
      end
    end
  end

  setup do
    prior = Application.get_env(:fermix_core, :harness)
    prior_detector = Application.get_env(:fermix_core, :harness_vendor_detector)
    # The first-use consent gate (design §23.3) refuses execution until approved;
    # seed it so the attended-execute tests exercise the run path. The consent and
    # advertise describe blocks override `approved` per-test.
    Application.put_env(:fermix_core, :harness, approved: true)
    cwd = FermixTestSupport.SafeRm.make_tmp_dir!("coding-run-cwd")

    on_exit(fn ->
      restore(prior)
      restore_detector(prior_detector)
    end)

    %{cwd: cwd}
  end

  # --- Execute-time authorization refusals (no admission) -----------------

  describe "execute refuses before any admission" do
    test "a delegated worker is refused and never reaches start_run", ctx do
      manager = stub_manager()
      context = worker_context(ctx.cwd, manager)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "subagents"
      refute_received {:start_run, _request}
    end

    test "a guest is refused and never reaches start_run", ctx do
      manager = stub_manager()
      context = guest_context(ctx.cwd, manager)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "owner only"
      refute_received {:start_run, _request}
    end

    test "an unattended operator turn is refused and never reaches start_run", ctx do
      manager = stub_manager()
      context = ctx.cwd |> attended_context(manager) |> Map.delete(:reply_fn)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "attended operator"
      refute_received {:start_run, _request}
    end

    test "a plain operator cron with no allowlist is refused and never reaches start_run", ctx do
      manager = stub_manager()
      context = cron_context(ctx.cwd, manager, EmptyAllowlistRegistry)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "not authorized"
      refute_received {:start_run, _request}
    end
  end

  # --- Attended operator: background-only launch (design §23.1) -----------

  describe "attended operator launch" do
    test "the launch returns immediately with the run id and admits the run", ctx do
      manager = stub_manager(start_run_reply: {:ok, "hr_run00000001"})
      context = attended_context(ctx.cwd, manager)

      assert {:ok, %{success: true, output: output}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert %{"run_id" => "hr_run00000001", "status" => "launched", "detail" => detail} =
               Jason.decode!(output)

      # The guidance removes the reason to poll: the outcome returns on its own.
      assert detail =~ "reports back into this conversation"
      assert detail =~ "end your turn now"
      assert detail =~ "Do not poll get_coding_run"

      assert_received {:start_run, request}
      assert request.vendor == "codex"
      assert request.continuation_depth == 0
      # working_dir/3 resolves symlinks (macOS /var → /private/var), so compare
      # by the sandbox-resolved path, not the raw tmp path.
      assert request.cwd =~ Path.basename(ctx.cwd)
    end

    # One tool starts any harness, so its name no longer says which one was asked for.
    test "the trace holds the call's arguments where content is captured", ctx do
      TelemetryCapture.attach([[:fermix, :tool, :exec]], :emitter)
      capture_content()
      args = run_args(ctx.cwd, "claude")

      assert {:ok, %{success: true}} =
               CodingRun.execute(args, attended_context(ctx.cwd, stub_manager()))

      assert_received {:telemetry, _event, _measured, %{tool: "coding_run", input: input}}
      assert input == inspect(args)
    end

    test "wait_seconds is no longer accepted (unknown-option rejection still works)", ctx do
      manager = stub_manager()
      context = attended_context(ctx.cwd, manager)

      args = ctx.cwd |> run_args() |> Map.put("wait_seconds", 30)
      assert {:ok, %{success: false, error: error}} = CodingRun.execute(args, context)
      assert error =~ "Unknown parameter: wait_seconds"
      refute_received {:start_run, _request}
    end

    test "notify_on_inline is no longer accepted", ctx do
      manager = stub_manager()
      context = attended_context(ctx.cwd, manager)

      args = ctx.cwd |> run_args() |> Map.put("notify_on_inline", true)
      assert {:ok, %{success: false, error: error}} = CodingRun.execute(args, context)
      assert error =~ "Unknown parameter: notify_on_inline"
      refute_received {:start_run, _request}
    end

    # The model may choose how much friction the child works under; it may not
    # choose whether the child has a boundary at all. `workspace-write` keeps
    # codex's sandbox and stays available; `danger-full-access` voids the cwd and
    # add_dirs Fermix just admitted through its own sandbox, so it is refused at
    # the tool boundary before admission.
    test "the model cannot select danger-full-access", ctx do
      manager = stub_manager()
      context = attended_context(ctx.cwd, manager)

      args = ctx.cwd |> run_args() |> Map.put("sandbox", "danger-full-access")

      assert {:ok, %{success: false, error: error}} = CodingRun.execute(args, context)
      assert error =~ "danger-full-access"
      refute_received {:start_run, _request}
    end

    test "the confining sandbox levels still work", ctx do
      manager = stub_manager(start_run_reply: {:ok, "hr_run00000009"})
      context = attended_context(ctx.cwd, manager)

      for level <- ["read-only", "workspace-write"] do
        args = ctx.cwd |> run_args() |> Map.put("sandbox", level)
        assert {:ok, %{success: true}} = CodingRun.execute(args, context)
        assert_received {:start_run, _request}
      end
    end

    test "omitting sandbox stays the default, inheriting the operator's codex config", ctx do
      manager = stub_manager(start_run_reply: {:ok, "hr_run00000010"})
      context = attended_context(ctx.cwd, manager)

      assert {:ok, %{success: true}} = CodingRun.execute(run_args(ctx.cwd), context)
      assert_received {:start_run, request}
      refute Map.has_key?(request.params, :sandbox)
    end

    test "the model cannot skip Claude's permission checks, by either spelling", ctx do
      manager = stub_manager()
      context = attended_context(ctx.cwd, manager)

      skip = ctx.cwd |> run_args("claude") |> Map.put("dangerously_skip_permissions", true)
      assert {:ok, %{success: false, error: skip_error}} = CodingRun.execute(skip, context)
      assert skip_error =~ "dangerously_skip_permissions"
      refute_received {:start_run, _request}

      # The second path the scan missed: permission_mode reaches the same place.
      bypass = ctx.cwd |> run_args("claude") |> Map.put("permission_mode", "bypassPermissions")
      assert {:ok, %{success: false, error: mode_error}} = CodingRun.execute(bypass, context)
      assert mode_error =~ "bypassPermissions"
      refute_received {:start_run, _request}
    end

    test "the non-escalating permission modes still work, including auto", ctx do
      manager = stub_manager(start_run_reply: {:ok, "hr_run00000011"})
      context = attended_context(ctx.cwd, manager)

      for mode <- ["acceptEdits", "auto", "manual", "dontAsk", "plan"] do
        args = ctx.cwd |> run_args("claude") |> Map.put("permission_mode", mode)
        assert {:ok, %{success: true}} = CodingRun.execute(args, context)
        assert_received {:start_run, _request}
      end
    end

    test "a continuation turn's depth rides into the run request", ctx do
      manager = stub_manager(start_run_reply: {:ok, "hr_run00000004"})

      context =
        ctx.cwd |> attended_context(manager) |> Map.put(:harness_continuation_depth, 2)

      assert {:ok, %{success: true}} = CodingRun.execute(run_args(ctx.cwd), context)
      assert_received {:start_run, request}
      assert request.continuation_depth == 2
      assert request.continued_from_run_id == nil

      # On a finished run's follow-up turn, the run it continues rides too, and
      # a run the access gate dispatched as the chain's next asks the Manager to
      # admit it only as that run's sole child.
      followed = follow_up(context, "hr_parent00001", "codex")
      assert {:ok, %{success: true}} = CodingRun.execute(run_args(ctx.cwd), followed)

      assert_received {:start_run,
                       %{continued_from_run_id: "hr_parent00001", sole_continuation: false}}

      chained = Map.put(followed, :access_gate, "chained")
      assert {:ok, %{success: true}} = CodingRun.execute(run_args(ctx.cwd), chained)
      assert_received {:start_run, %{sole_continuation: true}}
    end

    test "a chained run whose finished run already continued is refused in a sentence", ctx do
      manager = stub_manager(start_run_reply: {:error, {:already_continued, "hr_parent00001"}})

      context = ctx.cwd |> attended_context(manager) |> follow_up("hr_parent00001", "codex")

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "hr_parent00001 has already continued as another run"
    end

    test "an unknown vendor param fails loud before admission", ctx do
      manager = stub_manager()
      context = attended_context(ctx.cwd, manager)

      args = ctx.cwd |> run_args() |> Map.put("bogus_flag", "x")
      assert {:ok, %{success: false, error: error}} = CodingRun.execute(args, context)
      assert error =~ "Unknown parameter: bogus_flag"
      assert error =~ "Codex"
      refute_received {:start_run, _request}
    end

    # §23.2's two configurations: only a chat origin re-enters the conversation, so
    # a scheduled launch must not be told the outcome comes back "into this
    # conversation" — it goes to the job's frozen target.
    test "a scheduled launch is told the outcome goes to the job's target", ctx do
      manager = stub_manager(start_run_reply: {:ok, "hr_run00000005"})

      assert {:ok, %{success: true, output: output}} =
               CodingRun.execute(run_args(ctx.cwd), scheduled_context(ctx.cwd, manager))

      assert %{"detail" => detail} = Jason.decode!(output)
      assert detail =~ "delivered to this job's configured target"
      refute detail =~ "into this conversation"
      assert detail =~ "end your turn now"
    end

    test "a start_run refusal surfaces as an honest tool error", ctx do
      manager = stub_manager(start_run_reply: {:error, :max_active})
      context = attended_context(ctx.cwd, manager)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "concurrent-run limit"
    end

    # The adapter's typed param refusals had no rendering, so they reached the
    # model as inspected Elixir — a live trace shows the model handed
    # `{:param_not_supported_with_resume, :sandbox}` as the entire error, which
    # cannot be read as "codex cannot do this" rather than "Fermix is broken".
    # Every reason the adapter can mint must render as prose naming the next move.
    test "an adapter param refusal reaches the model as prose, never an Elixir tuple", ctx do
      cases = [
        {{:param_not_supported_with_resume, :profile}, ["profile", "resum"]},
        {:ephemeral_not_resumable, ["ephemeral", "resum"]},
        {{:invalid_sandbox, "nope"}, ["nope", "read-only"]},
        {{:invalid_param, :effort, "turbo"}, ["effort", "turbo"]},
        {:missing_cwd, ["working directory"]},
        # The refusals the model reads before trying again: each says nothing
        # started and how to launch the second time.
        {{:unknown_codex_model, "lantern gray", [{"gpt-lantern-gray-latest", "Lantern Gray"}]},
         ["lantern gray", "nothing was started", "gpt-lantern-gray-latest (Lantern Gray)", "omit"]},
        {:no_codex_model_list, ["nothing was started", "omit"]},
        {{:codex_model_list_unreadable, :eacces}, ["nothing was started", "omit"]}
      ]

      for {{reason, expected}, index} <- Enum.with_index(cases) do
        # A distinct child id per case: `stub_manager/1` supervises under the
        # module name, which collides on the second start inside one test.
        manager =
          start_supervised!(
            Supervisor.child_spec(
              {StubManager, %{start_run_reply: {:error, reason}, sink: self()}},
              id: {StubManager, index}
            )
          )

        context = attended_context(ctx.cwd, manager)

        assert {:ok, %{success: false, error: error}} =
                 CodingRun.execute(run_args(ctx.cwd), context)

        refute error =~ "{:", "#{inspect(reason)} leaked an Elixir tuple: #{error}"

        for fragment <- expected do
          assert error =~ fragment, "#{inspect(reason)} rendered without #{fragment}: #{error}"
        end
      end
    end

    # Claude Code mints its own refusals. It has no resume-incompatibility class —
    # `claude --resume` is a flat option that coexists with every other flag — but
    # its enums and its resume/continue exclusion leaked the same raw tuples, and
    # `path_denied` is shared by both adapters.
    test "Claude's own param refusals render as prose too", ctx do
      cases = [
        {{:invalid_effort, "turbo"}, ["turbo", "xhigh"]},
        {{:invalid_permission_mode, "yolo"}, ["yolo", "acceptEdits"]},
        {:resume_and_continue, ["resume", "continue"]},
        {{:path_denied, :add_dirs, {:outside_root, "/etc/x"}}, ["add_dirs", "/etc/x", "grant"]}
      ]

      for {{reason, expected}, index} <- Enum.with_index(cases) do
        manager =
          start_supervised!(
            Supervisor.child_spec(
              {StubManager, %{start_run_reply: {:error, reason}, sink: self()}},
              id: {StubManager, {:claude, index}}
            )
          )

        context = attended_context(ctx.cwd, manager)

        assert {:ok, %{success: false, error: error}} =
                 CodingRun.execute(run_args(ctx.cwd, "claude"), context)

        refute error =~ "{:", "#{inspect(reason)} leaked an Elixir tuple: #{error}"

        for fragment <- expected do
          assert error =~ fragment, "#{inspect(reason)} rendered without #{fragment}: #{error}"
        end
      end
    end
  end

  # --- Which harness runs ---------------------------------------------------

  describe "the harness that runs" do
    test "is the owner's default where the call names none, and another only when it is named",
         ctx do
      put_both_installed()
      Application.put_env(:fermix_core, :harness, approved: true, default_vendor: "claude")
      context = attended_context(ctx.cwd, stub_manager())

      assert {:ok, %{success: true}} = CodingRun.execute(unnamed(ctx.cwd), context)
      assert_received {:start_run, %{vendor: "claude", adapter: claude}}
      assert Vendors.adapter("claude") == {:ok, claude}

      assert {:ok, %{success: true}} = CodingRun.execute(run_args(ctx.cwd, "codex"), context)
      assert_received {:start_run, %{vendor: "codex", adapter: codex}}
      assert Vendors.adapter("codex") == {:ok, codex}
    end

    test "is the only one installed where there is no default", ctx do
      put_installed(codex: false, claude: true)
      context = attended_context(ctx.cwd, stub_manager())

      assert {:ok, %{success: true, output: output}} =
               CodingRun.execute(unnamed(ctx.cwd), context)

      assert_received {:start_run, %{vendor: "claude"}}
      # The turn named none, so the answer is where it learns which one it started.
      assert %{"harness" => "claude"} = Jason.decode!(output)
    end

    test "is asked for where several are installed and none is the default", ctx do
      put_both_installed()
      context = attended_context(ctx.cwd, stub_manager())

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(unnamed(ctx.cwd), context)

      assert error =~ "`harness`"
      assert error =~ "`codex` (Codex)"
      assert error =~ "`claude` (Claude Code)"
      refute_received {:start_run, _request}
    end

    test "is none where none is installed, and a name that is not on the list is refused", ctx do
      context = attended_context(ctx.cwd, stub_manager())

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(unnamed(ctx.cwd), context)

      assert error =~ "not installed"

      for name <- ["paper", "antigravity"] do
        assert {:ok, %{success: false, error: error}} =
                 CodingRun.execute(run_args(ctx.cwd, name), context)

        assert error =~ "`codex` (Codex)"
      end

      assert {:ok, %{success: false, error: "Invalid parameter: harness" <> _rest}} =
               CodingRun.execute(run_args(ctx.cwd, 7), context)

      refute_received {:start_run, _request}
    end

    # The owner of a job hears that its run could not start, as before there was one tool.
    test "a job's run with no harness installed is ledgered blocked under the default", ctx do
      Application.put_env(:fermix_core, :harness, approved: true, default_vendor: "claude")
      context = scheduled_context(ctx.cwd, stub_manager())

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(unnamed(ctx.cwd), context)

      assert error =~ "not installed"
      assert_received {:block_scheduled, %{vendor: "claude", reason: :cli_unavailable}}
    end

    test "of a follow-up turn is its finished run's, and no other", ctx do
      put_both_installed()
      Application.put_env(:fermix_core, :harness, approved: true, default_vendor: "codex")

      context =
        ctx.cwd
        |> attended_context(stub_manager())
        |> follow_up("hr_parent00002", "claude")

      assert {:ok, %{success: true}} = CodingRun.execute(unnamed(ctx.cwd), context)
      assert_received {:start_run, %{vendor: "claude"}}

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd, "codex"), context)

      assert error =~ "Claude Code"
      assert error =~ "Codex"
      refute_received {:start_run, _request}
    end

    test "of a follow-up turn whose finished run is gone is unknown, so nothing starts", ctx do
      context =
        ctx.cwd
        |> attended_context(stub_manager())
        |> follow_up("hr_parent00003", "claude")
        |> Map.put(:harness_run_id, "hr_removed0001")

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd, "claude"), context)

      assert error =~ "No coding run found"
      refute_received {:start_run, _request}
    end
  end

  describe "the arguments" do
    test "one that only another harness takes is refused, and the refusal names the harness",
         ctx do
      context = attended_context(ctx.cwd, stub_manager())

      for {harness, label, name, value} <- [
            {"claude", "Claude Code", "sandbox", "read-only"},
            {"codex", "Codex", "permission_mode", "plan"}
          ] do
        args = ctx.cwd |> run_args(harness) |> Map.put(name, value)
        assert {:ok, %{success: false, error: error}} = CodingRun.execute(args, context)
        assert error =~ "Unknown parameter: #{name}"
        assert error =~ label
      end

      refute_received {:start_run, _request}
    end

    test "one that more than one harness takes is the same in each, and none is the tool's own" do
      declared =
        for adapter <- Vendors.adapters(), {key, schema} <- adapter.arguments(), do: {key, schema}

      for {key, schemas} <- Enum.group_by(declared, &elem(&1, 0), &elem(&1, 1)) do
        assert [_one] = Enum.uniq(schemas), "the harnesses say different things of #{key}"
      end

      own = Map.keys(CodingRun.parameters(adapters: []).properties)
      assert Enum.filter(Keyword.keys(declared), &(&1 in own)) == []
    end

    test "one that not every harness takes says which do" do
      properties = CodingRun.parameters().properties

      assert properties.sandbox.description =~ "Codex only"
      assert properties.permission_mode.description =~ "Claude Code only"
      refute properties.add_dirs.description =~ "only"
      assert properties.harness.enum == Vendors.vendors()
    end
  end

  # Read once, when the tool is seeded (`Capabilities.Builtin`), so a chat carries the words
  # of no harness that could not start.
  describe "what a chat is offered" do
    test "is the harnesses that are installed, and their arguments alone" do
      for {installed, offered, mine, others} <- [
            {[codex: true, claude: false], "codex", :sandbox, :permission_mode},
            {[codex: false, claude: true], "claude", :permission_mode, :sandbox}
          ] do
        put_installed(installed)
        %{properties: properties} = CodingRun.parameters()

        assert properties.harness.enum == [offered]
        assert Map.has_key?(properties, mine)
        refute Map.has_key?(properties, others)
        refute Enum.any?(properties, fn {_key, entry} -> entry.description =~ " only. " end)
      end
    end

    test "names them in the tool's description" do
      put_installed(codex: false, claude: true)
      assert CodingRun.description() =~ "a coding harness (Claude Code). "
      refute CodingRun.description() =~ "Codex"

      put_both_installed()
      assert CodingRun.description() =~ "a coding harness (Codex or Claude Code). "
    end

    test "is the whole list where none is installed: there is no chat it is offered to" do
      put_installed(codex: false, claude: false)
      none = {CodingRun.description(), CodingRun.parameters()}

      put_both_installed()
      assert none == {CodingRun.description(), CodingRun.parameters()}
    end

    # The list decides what starts, not what was there when Fermix did.
    test "is no limit on a harness that is named: one installed since starts", ctx do
      put_installed(codex: true, claude: false)
      assert CodingRun.parameters().properties.harness.enum == ["codex"]

      args = run_args(ctx.cwd, "claude")

      assert {:ok, %{success: true}} =
               CodingRun.execute(args, attended_context(ctx.cwd, stub_manager()))

      assert_received {:start_run, %{vendor: "claude"}}
    end
  end

  # What adding a harness takes: its adapter, and its line on the list. Nothing else in the
  # tree knows this one (`FermixTestSupport.PaperAdapter`).
  describe "a harness added to the list" do
    setup ctx do
      context =
        ctx.cwd
        |> attended_context(stub_manager())
        |> Map.merge(%{
          harness_adapters: [PaperAdapter | Vendors.adapters()],
          find_executable: fn name -> if name == "paper", do: "/opt/harnesses/paper" end
        })

      %{context: context}
    end

    test "is offered, with the arguments it takes", ctx do
      %{properties: properties} = CodingRun.parameters(adapters: ctx.context.harness_adapters)

      assert properties.harness.enum == ["paper" | Vendors.vendors()]
      assert properties.harness.description =~ "`paper` (Paper Harness)"
      assert properties.sheet_size.enum == ["a4", "a5"]
      assert properties.sheet_size.description =~ "Paper Harness only"
      assert properties.add_dirs.description =~ "Codex, Claude Code only"
      assert properties.sandbox == CodingRun.parameters().properties.sandbox
    end

    test "is the one that runs, named or not, with its own arguments", ctx do
      args = ctx.cwd |> unnamed() |> Map.put("sheet_size", "a5")

      for args <- [args, Map.put(args, "harness", "paper")] do
        assert {:ok, %{success: true}} = CodingRun.execute(args, ctx.context)

        assert_received {:start_run,
                         %{vendor: "paper", adapter: PaperAdapter, params: %{sheet_size: "a5"}}}
      end
    end

    test "is refused another harness's argument, and another harness its own", ctx do
      for {harness, label, name} <- [
            {"paper", "Paper Harness", "sandbox"},
            {"codex", "Codex", "sheet_size"}
          ] do
        args = ctx.cwd |> run_args(harness) |> Map.put(name, "a4")
        assert {:ok, %{success: false, error: error}} = CodingRun.execute(args, ctx.context)
        assert error =~ "Unknown parameter: #{name}"
        assert error =~ label
      end

      refute_received {:start_run, _request}
    end
  end

  # --- Vendor-config acknowledgment (GAP3-1) --------------------------------

  # A previous run changed config a coding CLI runs at launch, so the Manager
  # refuses the next launch in that root. On a surface with the sandbox `/confirm`
  # flow the tool asks the owner once and the request resumes on its own; without
  # one the refusal names the files and how to clear them.
  describe "vendor-config acknowledgment (GAP3-1)" do
    @change %{
      run_id: "hr_planted0001",
      changes: %{
        "/repo" => %{
          ".claude/settings.local.json" => %{
            "before" => nil,
            "after" => "sha256:bb",
            "commit_clears" => false
          }
        }
      }
    }

    test "an attended turn asks the owner once through the /confirm approval flow", ctx do
      manager = stub_manager(start_run_reply: {:error, {:vendor_config_changed, @change}})
      context = approval_context(ctx.cwd, manager, {:ok, "TOKEN123", :new})

      assert {:ok, %{success: true, output: output}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert %{"status" => "awaiting_acknowledgment", "detail" => detail} = Jason.decode!(output)
      assert detail =~ "resumes"
      refute output =~ "TOKEN123"

      assert_received {:approval, %{acknowledge_vendor_config: "hr_planted0001"}}
      assert_received {:reply, {:approval_prompt, prompt, "TOKEN123"}}
      assert prompt =~ "/repo/.claude/settings.local.json"
      assert prompt =~ "/confirm TOKEN123"
    end

    test "an already-pending acknowledgment is not prompted twice", ctx do
      manager = stub_manager(start_run_reply: {:error, {:vendor_config_changed, @change}})
      context = approval_context(ctx.cwd, manager, {:ok, "TOKEN123", :existing})

      assert {:ok, %{success: true, output: output}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert %{"status" => "awaiting_acknowledgment"} = Jason.decode!(output)
      refute_received {:reply, _part}
    end

    test "a turn with no approval surface is refused with the files and how to clear them",
         ctx do
      manager = stub_manager(start_run_reply: {:error, {:vendor_config_changed, @change}})
      context = attended_context(ctx.cwd, manager)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "/repo/.claude/settings.local.json"
      assert error =~ "ask Fermix in a chat to start the coding run there"
      assert error =~ "revert or commit"
      refute error =~ "{:"
    end
  end

  # --- First-use consent gate (design §23.3) -------------------------------

  describe "first-use consent gate" do
    test "an approved machine runs straight through", ctx do
      # `approved: true` is seeded in setup.
      manager = stub_manager(start_run_reply: {:ok, "hr_consent0001"})
      context = attended_context(ctx.cwd, manager)

      assert {:ok, %{success: true}} = CodingRun.execute(run_args(ctx.cwd), context)
      assert_received {:start_run, _request}
    end

    test "an unapproved attended owner is refused with no prompt, no admission, no block", ctx do
      Application.put_env(:fermix_core, :harness, approved: false)
      manager = stub_manager()
      test_pid = self()

      # An approval seam is present and must stay untouched: consent is a setup
      # decision, never an in-chat ask (design §23.3).
      context =
        ctx.cwd
        |> attended_context(manager)
        |> Map.merge(%{
          reply_fn: fn payload -> send(test_pid, payload) end,
          approval_fn: fn _request -> raise "consent must never be prompted" end
        })

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "Setup → Coding Harnesses"
      refute_received {:approval_prompt, _prompt, _token}
      refute_received {:start_run, _request}
      refute_received {:block_scheduled, _block}
    end

    test "the refusal ends by telling the caller to proceed directly (no dead end)", ctx do
      Application.put_env(:fermix_core, :harness, approved: false)
      manager = stub_manager()

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), attended_context(ctx.cwd, manager))

      assert String.ends_with?(
               error,
               "Do not retry this tool — carry out the work yourself now with your ordinary file and shell tools."
             )
    end

    test "a scheduled unapproved run is ledgered blocked/:consent_required and never admitted",
         ctx do
      Application.put_env(:fermix_core, :harness, approved: false)
      manager = stub_manager()
      context = scheduled_context(ctx.cwd, manager)

      assert {:ok, %{success: false, error: error}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert error =~ "not yet approved"
      assert_received {:block_scheduled, block}
      assert block.reason == :consent_required
      refute_received {:start_run, _request}
    end
  end

  # --- Unapproved advertisement (design §23.4) ------------------------------

  # §23.4 collapses the harness into two states, and the state is a property of
  # the WHOLE surface: unusable ⇒ nothing harness-shaped is advertised and Fermix
  # codes with its own tools, silently. Asserting only the run tools let the three
  # manage tools keep advertising with `approved: false` — a wire that offered
  # `get_coding_run` while the prompt (which drops the entire :harness category
  # when unusable) said nothing about the harness at all. The list is the seeder's
  # own, so the gate cannot drift per-tool again.
  @harness_tools BuiltinSeeder.harness_modules(
                   harness_enabled: true,
                   vendor_available_fn: fn _vendor -> true end
                 )

  describe "advertise?/1 with consent withheld" do
    test "no harness tool is advertised when approved is false", ctx do
      Application.put_env(:fermix_core, :harness, enabled: true, approved: false)
      put_both_installed()
      context = attended_context(ctx.cwd, nil)

      for tool <- @harness_tools do
        refute tool.advertise?(context), "#{inspect(tool)} advertised on an unapproved host"
      end
    end

    test "every harness tool advertises for the same turn once approved is true", ctx do
      Application.put_env(:fermix_core, :harness, enabled: true, approved: true)
      put_both_installed()
      context = attended_context(ctx.cwd, nil)

      for tool <- @harness_tools do
        assert tool.advertise?(context), "#{inspect(tool)} stayed hidden on an approved host"
      end
    end
  end

  # --- advertise?/1 visibility matrix -------------------------------------

  describe "advertise?/1" do
    test "true for a live attended operator when the harness is enabled and approved", ctx do
      Application.put_env(:fermix_core, :harness, enabled: true, approved: true)
      assert CodingRun.advertise?(attended_context(ctx.cwd, nil))
    end

    test "false when the harness is disabled, even for an attended operator", ctx do
      Application.put_env(:fermix_core, :harness, enabled: false, approved: true)
      refute CodingRun.advertise?(attended_context(ctx.cwd, nil))
    end

    test "false for a guest / worker / unattended turn when enabled", ctx do
      Application.put_env(:fermix_core, :harness, enabled: true, approved: true)

      refute CodingRun.advertise?(guest_context(ctx.cwd, nil))
      refute CodingRun.advertise?(worker_context(ctx.cwd, nil))
      refute CodingRun.advertise?(ctx.cwd |> attended_context(nil) |> Map.delete(:reply_fn))
    end

    # One tool starts every harness, so the owner's default hides nothing.
    test "true whichever harness is the default", ctx do
      put_both_installed()

      for default <- ["codex", "claude"] do
        Application.put_env(:fermix_core, :harness,
          enabled: true,
          approved: true,
          default_vendor: default
        )

        assert CodingRun.advertise?(attended_context(ctx.cwd, nil))
      end
    end
  end

  # M56 §4.7: a task asked aloud on a call in the chat runs in the chat's own
  # conversation, so a run it launches is a chat-origin run of the chat: its
  # outcome re-enters the chat, and its origin session is the hand-off's turn.
  describe "a launch from a call's hand-off in the chat" do
    test "is offered, and admits a run that reports back into the chat", ctx do
      Application.put_env(:fermix_core, :harness, enabled: true, approved: true)
      manager = stub_manager(start_run_reply: {:ok, "hr_voice000001"})

      context =
        ctx.cwd
        |> attended_context(manager)
        |> Map.merge(%{
          channel: "voice",
          conversation_key: {"companion", "main", :root},
          session_id: "voice_delegation_7",
          parent_session: "voice_live:3",
          voice_call_id: "voice_live:3"
        })

      assert CodingRun.advertise?(context)

      assert {:ok, %{success: true, output: output}} =
               CodingRun.execute(run_args(ctx.cwd), context)

      assert %{"detail" => detail} = Jason.decode!(output)
      assert detail =~ "reports back into this conversation"

      assert_received {:start_run, request}
      assert request.origin_session_id == "voice_delegation_7"

      assert %{
               origin_kind: "chat",
               delivery_mode: "origin",
               platform: "companion",
               destination: "main",
               client_origin: nil
             } = request.snapshot
    end
  end

  # --- Helpers ------------------------------------------------------------

  defp stub_manager(replies \\ []) do
    opts = replies |> Map.new() |> Map.put(:sink, self())
    start_supervised!({StubManager, opts})
  end

  defp run_args(cwd, harness \\ "codex"), do: Map.put(unnamed(cwd), "harness", harness)

  defp unnamed(cwd), do: %{"prompt" => "fix the bug", "cwd" => cwd}

  # The follow-up turn of the finished run `run_id`, which `harness` did.
  defp follow_up(context, run_id, harness) do
    repo = start_supervised!({MemoryRepoStub, %{run: %{id: run_id, vendor: harness}}})

    context
    |> Map.put_new(:harness_continuation_depth, 1)
    |> Map.merge(%{harness_run_id: run_id, memory_repo: repo})
  end

  defp attended_context(cwd, manager) do
    %{
      agent_name: "main",
      source_trust: :operator,
      subagent_depth: 0,
      reply_fn: fn _text -> :ok end,
      conversation_key: {"telegram", "123", :root},
      session_id: "main-1",
      sandbox_config: %{mode: :open, workspace_root: cwd, allowed_roots: [cwd]},
      harness_manager: manager
    }
  end

  # An attended turn on a channel with the sandbox `/confirm` flow: the gateway's
  # `approval_fn` seam answers `approval_reply` and reports the request, and the
  # reply surface reports every part it is handed.
  defp approval_context(cwd, manager, approval_reply) do
    test_pid = self()

    cwd
    |> attended_context(manager)
    |> Map.merge(%{
      chat_type: "private",
      approval_fn: fn request ->
        send(test_pid, {:approval, request})
        approval_reply
      end,
      reply_fn: fn part ->
        send(test_pid, {:reply, part})
        :ok
      end
    })
  end

  defp guest_context(cwd, manager) do
    attended_context(cwd, manager) |> Map.put(:source_trust, :guest)
  end

  defp worker_context(cwd, manager) do
    attended_context(cwd, manager)
    |> Map.delete(:source_trust)
    |> Map.put(:subagent_depth, 1)
  end

  defp cron_context(cwd, manager, registry) do
    attended_context(cwd, manager)
    |> Map.delete(:reply_fn)
    |> Map.merge(%{
      conversation_key: {:scheduled_job, "job_x", "run_1"},
      job_id: "job_x",
      jobs_registry: registry
    })
  end

  # An unattended scheduled origin that PASSES authorization (allowlisted job row)
  # and resolves a `scheduled` delivery snapshot via the memory-repo stub, so the
  # consent gate reaches its scheduled-block branch.
  defp scheduled_context(cwd, manager) do
    job = %{
      id: "job_x",
      allowed_tools: ["coding_run"],
      delivery_mode: "origin",
      delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
    }

    repo = start_supervised!({MemoryRepoStub, %{job: job}})

    cwd
    |> cron_context(manager, AllowlistedRegistry)
    |> Map.put(:memory_repo, repo)
  end

  defp restore(nil), do: Application.delete_env(:fermix_core, :harness)
  defp restore(prior), do: Application.put_env(:fermix_core, :harness, prior)

  defp capture_content do
    prior = Application.get_env(:fermix_core, :telemetry, [])
    on_exit(fn -> Application.put_env(:fermix_core, :telemetry, prior) end)
    Application.put_env(:fermix_core, :telemetry, Keyword.put(prior, :capture_content, true))
  end

  defp restore_detector(nil), do: Application.delete_env(:fermix_core, :harness_vendor_detector)

  defp restore_detector(prior),
    do: Application.put_env(:fermix_core, :harness_vendor_detector, prior)

  defp put_both_installed, do: put_installed(codex: true, claude: true)

  # Override the hermetic `:harness_vendor_detector` seam (config/test.exs installs
  # an all-absent stub) so the tool sees the given CLI availability
  # without spawning a real probe.
  defp put_installed(codex: codex?, claude: claude?) do
    detections = %{
      "codex" => %{vendor: "codex", available?: codex?},
      "claude" => %{vendor: "claude", available?: claude?}
    }

    Application.put_env(:fermix_core, :harness_vendor_detector, fn -> detections end)
  end
end
