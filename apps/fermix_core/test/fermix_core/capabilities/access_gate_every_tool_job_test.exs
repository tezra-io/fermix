defmodule FermixCore.Capabilities.AccessGateEveryToolJobTest do
  @moduledoc """
  A job that names no tools gets every tool. After outside content, where its
  runs could reach a command Fermix cannot sandbox, such a job is the owner's
  to allow: `job_tools_verdict/3` finds the question owed on the owner's own
  turn and `confirm_every_tool_job/4` asks it in the call.

  Every test injects the platform (`:os_sandbox`), parks in its own
  `AccessGate.Pending` and hands the setting in (`:jobs_config`), so neither
  the host the suite runs on nor the application's settings decide. That the
  longest question is one Telegram message is held where the channel is:
  `fermix_channels`' `telegram_test.exs`.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.AccessGate.Pending
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Timeouts
  alias FermixCore.Tools.Browser
  alias FermixCore.Tools.Shell

  @token "TOKEN123"
  @linux [os: {:unix, :linux}, landlock: {:ok, 4}]
  @darwin [os: {:unix, :darwin}]
  @job %{name: "Skill use check", schedule: "0 3 1 1 *", task: "Say the word."}

  @name_the_tools "Not set up: this request read content from outside, and a job with no " <>
                    "allowed_tools gets every tool, including commands Fermix cannot sandbox " <>
                    "here. Call schedule_job again with allowed_tools naming the tools the " <>
                    "job's task needs; skill_name can stay. If you cannot tell which tools " <>
                    "it needs, ask the owner."

  # A scheduled run's job row, which names neither command the registry holds.
  defmodule SearchJobs do
    def get_job(_id, _opts), do: {:ok, %{allowed_tools: ["web_search"]}}
  end

  def run(_args, _context, name), do: {:ok, %{success: true, output: name, error: nil}}

  setup do
    sid = "every-tool-#{System.unique_integer([:positive])}"
    registry = :"every_tool_caps_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry})
    :ok = CapabilityRegistry.register(registry, Builtin.from_tool_module(Shell))
    :ok = CapabilityRegistry.register(registry, coding_run())
    pending = :"every_tool_pending_#{System.unique_integer([:positive])}"
    start_supervised!({Pending, name: pending})

    %{sid: sid, registry: registry, pending: pending}
  end

  # A coding run as the built-in table marks one: a host command that runs
  # outside the sandbox on every platform.
  defp coding_run do
    Capability.new(%{
      name: "claude_code_run",
      description: "Start a coding agent.",
      parameters: %{"type" => "object"},
      kind: :builtin,
      executor: {__MODULE__, :run, ["claude_code_run"]},
      policy_class: :exec,
      metadata: %{host_command?: true, host_command_confined?: false}
    })
  end

  defp chat(ctx, os, extra \\ %{}) do
    test_pid = self()

    Map.merge(
      %{
        source_trust: :operator,
        computer_use_origin: :interactive,
        session_id: ctx.sid,
        agent_name: "main",
        conversation_key: {"telegram", ctx.sid, :root},
        chat_type: "private",
        capability_registry: ctx.registry,
        access_pending: ctx.pending,
        os_sandbox: os,
        jobs_config: [],
        outside_sources: MapSet.new(),
        reply_fn: fn part -> send(test_pid, {:reply, part}) end,
        approval_fn: fn request ->
          send(test_pid, {:approval, request, self()})
          {:ok, @token, :new}
        end
      },
      extra
    )
  end

  defp tainted(ctx, os, extra \\ %{}),
    do: chat(ctx, os, Map.put_new(extra, :outside_sources, MapSet.new([{:tool, "web_fetch"}])))

  defp scheduled(ctx) do
    %{
      source_trust: :operator,
      session_id: ctx.sid,
      conversation_key: {:scheduled_job, "job_x", "run_1"},
      job_id: "job_x",
      jobs_registry: SearchJobs,
      memory_repo: :unused,
      capability_registry: ctx.registry,
      access_pending: ctx.pending,
      os_sandbox: @linux,
      jobs_config: [],
      outside_sources: MapSet.new([{:tool, "web_fetch"}])
    }
  end

  defp voice(ctx) do
    ctx
    |> tainted(@linux, %{computer_use_origin: :voice, voice_call_id: "call-#{ctx.sid}"})
    |> Map.drop([:approval_fn, :reply_fn])
  end

  # A turn in a shared Buzz channel, whose question would reach the owner's
  # own inbox.
  defp shared_buzz(ctx) do
    test_pid = self()

    ctx
    |> tainted(@linux, %{
      conversation_key: {"acp", ctx.sid, :root},
      session_env: %{"BUZZ_RELAY_URL" => "wss://relay.example.test", "PATH" => "/usr/bin"}
    })
    |> Map.drop([:approval_fn, :reply_fn])
    |> Map.put(:owner_inbox_approval_fn, fn request ->
      send(test_pid, {:owner_inbox, request})
      {:ok, @token, :new}
    end)
  end

  defp question(context, job \\ @job, opts \\ []) do
    Task.async(fn -> AccessGate.confirm_every_tool_job(:every_tool, job, context, opts) end)
  end

  defp asked do
    assert_receive {:approval, %{access_sensitive: id}, waiter}
    assert_receive {:reply, {:approval_prompt, text, @token}}
    {id, waiter, text}
  end

  defp result(task), do: Task.await(task, 10_000)

  # The question's own lines, without the approval line under it.
  defp lines(text), do: text |> String.split("\n\n") |> hd() |> String.split("\n")

  describe "job_tools_verdict/3" do
    # On Linux no command is held by the kernel; on a Mac the coding run is not.
    test "a job with every tool is the owner's to allow on their own turn after outside content",
         ctx do
      for os <- [@linux, @darwin] do
        assert {:ok, :every_tool} = AccessGate.job_tools_verdict([], tainted(ctx, os)),
               inspect(os)
      end
    end

    test "nothing is owed for a turn that read nothing, or a job that names its tools", ctx do
      assert {:ok, :none} = AccessGate.job_tools_verdict([], chat(ctx, @linux))
      assert {:ok, :none} = AccessGate.job_tools_verdict(["web_search"], tainted(ctx, @linux))
    end

    test "nothing is owed on a Mac that has no command running outside the sandbox", ctx do
      shell_only = :"every_tool_shell_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: shell_only}, id: shell_only)
      :ok = CapabilityRegistry.register(shell_only, Builtin.from_tool_module(Shell))
      context = tainted(ctx, @darwin, %{capability_registry: shell_only})

      assert {:ok, :none} = AccessGate.job_tools_verdict([], context)
    end

    test "a turn that is not the owner's own is refused, a new job told to name its tools",
         ctx do
      for context <- [
            tainted(ctx, @linux, %{skill_depth: 1}),
            tainted(ctx, @linux, %{subagent_depth: 1}),
            tainted(ctx, @linux, %{computer_use_origin: :unattended}),
            tainted(ctx, @linux, %{source_trust: :guest}),
            scheduled(ctx),
            Map.put(scheduled(ctx), :trigger, "cue")
          ] do
        assert {:error, @name_the_tools} = AccessGate.job_tools_verdict([], context)
      end
    end

    test "a job that exists says who can allow it", ctx do
      worker = tainted(ctx, @linux, %{skill_depth: 1})

      for {change, done} <- [changed: "changed", run_now: "run", resumed: "resumed"] do
        assert {:error, text} = AccessGate.job_tools_verdict([], worker, change: change)

        assert text ==
                 "Not #{done}: this request read content from outside, and this job names " <>
                   "no tools, so its runs get every tool, including commands Fermix cannot " <>
                   "sandbox here. Only the owner can allow that, from their own chat or the " <>
                   "Fermix app. Tell the owner."
      end
    end

    test "a caller that cannot ask is refused where the question would be owed", ctx do
      context = tainted(ctx, @linux)

      assert {:error, @name_the_tools} = AccessGate.job_tools_verdict([], context, ask: false)
      assert {:error, @name_the_tools} = AccessGate.check_job_tools([], context)
      assert :ok = AccessGate.check_job_tools([], chat(ctx, @linux))
    end

    # No setting lets such a job go ahead unasked.
    test "a home set never to ask refuses the owner's turn too", ctx do
      refuse = %{jobs_config: [every_tool_jobs: "refuse"]}

      assert {:error, @name_the_tools} =
               AccessGate.job_tools_verdict([], tainted(ctx, @linux, refuse))

      assert {:error, @name_the_tools} =
               AccessGate.check_job_tools([], tainted(ctx, @linux, refuse))

      assert {:ok, :none} = AccessGate.job_tools_verdict([], chat(ctx, @linux, refuse))
    end

    # Other people post in a shared Buzz channel, so a request there is no
    # proof the owner asked, though the question would reach their own inbox.
    test "a turn in a shared Buzz channel is not the owner's own", ctx do
      test_pid = self()

      shared =
        ctx
        |> tainted(@linux, %{
          conversation_key: {"acp", ctx.sid, :root},
          session_env: %{"BUZZ_RELAY_URL" => "wss://relay.example.test", "PATH" => "/usr/bin"}
        })
        |> Map.delete(:approval_fn)
        |> Map.put(:owner_inbox_approval_fn, fn request ->
          send(test_pid, {:owner_inbox, request})
          {:ok, @token, :new}
        end)

      assert {:error, @name_the_tools} = AccessGate.job_tools_verdict([], shared)

      # The same turn outside a shared channel is asked, on the owner's inbox.
      alone = Map.delete(shared, :session_env)
      assert {:ok, :every_tool} = AccessGate.job_tools_verdict([], alone)
      refute_received {:owner_inbox, _request}
    end

    test "a list naming a tool that widens it is refused, naming the tool", ctx do
      skill =
        Capability.new(%{
          name: "release_notes",
          description: "Draft release notes.",
          parameters: %{"type" => "object"},
          kind: :skill,
          executor: {__MODULE__, :run, ["release_notes"]},
          policy_class: :exec
        })

      :ok = CapabilityRegistry.register(ctx.registry, skill)
      context = tainted(ctx, @linux)
      reach = "start a skill or set up, change or start other jobs, which reaches commands"

      assert {:error, one} = AccessGate.job_tools_verdict(["web_search", "skill_run"], context)

      assert one ==
               "Not set up: this request read content from outside, and skill_run in " <>
                 "allowed_tools lets the job #{reach} Fermix cannot sandbox here. Call " <>
                 "schedule_job again without it."

      assert {:error, two} =
               AccessGate.job_tools_verdict(["release_notes", "update_job"], context)

      assert two =~ "and release_notes and update_job in allowed_tools let the job #{reach}"
      assert two =~ "Call schedule_job again without them."

      assert {:error, three} =
               AccessGate.job_tools_verdict(~w(schedule_job run_job_now resume_job), context)

      assert three =~ "and schedule_job, run_job_now and resume_job in allowed_tools let "

      assert {:error, row} =
               AccessGate.job_tools_verdict(["skill_run"], context, change: :run_now)

      assert row ==
               "Not run: this request read content from outside, and skill_run in this " <>
                 "job's allowed_tools lets it #{reach} Fermix cannot sandbox here. The owner " <>
                 "can ask again in a request that has read nothing from outside."

      assert {:ok, :none} = AccessGate.job_tools_verdict(["skill_run"], chat(ctx, @linux))
      assert {:ok, :none} = AccessGate.job_tools_verdict(["subagents"], context)
    end

    test "a job naming a command this turn could not run itself is still refused by name",
         ctx do
      assert {:error, text} = AccessGate.job_tools_verdict(["shell"], tainted(ctx, @linux))
      assert text =~ "A scheduled job that may run shell"

      assert {:error, text} =
               AccessGate.job_tools_verdict(["claude_code_run"], tainted(ctx, @darwin))

      assert text =~ "A scheduled job that may run claude_code_run"
    end

    test "an option it does not know raises", ctx do
      for opts <- [[change: :removed], [ask: :yes], [job_trust: :core]] do
        assert_raise ArgumentError, fn ->
          AccessGate.job_tools_verdict([], tainted(ctx, @linux), opts)
        end
      end
    end
  end

  describe "every_tool_job_owners_to_allow?/1" do
    # The concept `job_tools_verdict/3` asks on, without the home's setting:
    # a home set never to ask refuses such a job, but it is still the owner's.
    test "the owner's own turn after outside content, whatever the home's setting", ctx do
      for os <- [@linux, @darwin], config <- [[], [every_tool_jobs: "refuse"]] do
        assert AccessGate.every_tool_job_owners_to_allow?(
                 tainted(ctx, os, %{jobs_config: config})
               ),
               inspect({os, config})
      end

      assert AccessGate.every_tool_job_owners_to_allow?(voice(ctx))
    end

    test "no other turn, and no turn where no command is held for a job", ctx do
      shell_only = :"every_tool_owner_shell_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: shell_only}, id: shell_only)
      :ok = CapabilityRegistry.register(shell_only, Builtin.from_tool_module(Shell))

      for {label, context} <- [
            worker: tainted(ctx, @linux, %{skill_depth: 1}),
            sub_agent: tainted(ctx, @linux, %{subagent_depth: 1}),
            cue: Map.put(scheduled(ctx), :trigger, "cue"),
            scheduled: scheduled(ctx),
            unattended: tainted(ctx, @linux, %{computer_use_origin: :unattended}),
            guest: tainted(ctx, @linux, %{source_trust: :guest}),
            shared_buzz: shared_buzz(ctx),
            read_nothing: chat(ctx, @linux),
            confined_mac: tainted(ctx, @darwin, %{capability_registry: shell_only})
          ] do
        refute AccessGate.every_tool_job_owners_to_allow?(context), inspect(label)
      end

      # The same turn outside a shared channel is the owner's.
      alone = Map.delete(shared_buzz(ctx), :session_env)
      assert AccessGate.every_tool_job_owners_to_allow?(alone)
      refute_received {:owner_inbox, _request}
    end
  end

  describe "job_consent_tool?/2" do
    setup ctx do
      browser = Builtin.from_tool_module(Browser)
      :ok = CapabilityRegistry.register(ctx.registry, browser)

      valet =
        Capability.new(%{
          name: "tesla_unlock_doors",
          description: "Unlock the car's doors.",
          parameters: %{"type" => "object"},
          kind: :mcp,
          executor: {__MODULE__, :run, ["tesla_unlock_doors"]},
          policy_class: :external_api,
          metadata: %{access_sensitive?: true, plugin_owned?: true, plugin: "tesla"}
        })

      :ok = CapabilityRegistry.register(ctx.registry, valet)
      :ok
    end

    # Naming either on a job is the owner's consent to its unattended use, so
    # neither what the turn read nor the sign-in question's setting counts.
    test "the built-in browser and an access-sensitive command, on every turn", ctx do
      for context <- [
            chat(ctx, @linux),
            tainted(ctx, @linux),
            tainted(ctx, @linux, %{outside_sources: MapSet.new([{:plugin, "tesla"}])}),
            tainted(ctx, @darwin, %{jobs_config: [confirm_sign_in_jobs: false]}),
            tainted(ctx, @linux, %{skill_depth: 1})
          ],
          name <- ["browser", "tesla_unlock_doors"] do
        assert AccessGate.job_consent_tool?(name, context), name
      end
    end

    # A scheduled run reaches a coding-harness tool only when its job row names
    # it (`Harness.Authorization`), as it signs in only with `browser` named:
    # among every built-in, those are exactly the tools whose naming is the
    # owner's consent.
    test "among the built-ins, exactly the browser and the coding-harness tools", ctx do
      every = :"every_tool_builtins_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: every}, id: every)
      modules = BuiltinSeeder.builtin_tool_modules()

      for module <- modules,
          do: :ok = CapabilityRegistry.register(every, Builtin.from_tool_module(module))

      context = tainted(ctx, @linux, %{capability_registry: every})

      consent =
        for module <- modules,
            AccessGate.job_consent_tool?(module.name(), context),
            do: module.name()

      assert Enum.sort(consent) ==
               ~w(browser cancel_coding_run claude_code_run codex_cloud_run codex_run
                  get_coding_run list_coding_runs stop_tracking_coding_run)
    end

    test "no other tool, nor a name no capability carries", ctx do
      context = tainted(ctx, @linux)

      for name <- ["shell", "web_search", "no_such_tool"] do
        refute AccessGate.job_consent_tool?(name, context), name
      end
    end

    # Matched on the built-in's module, as the job rule matches it.
    test "a plugin tool that is only named browser is not the built-in", ctx do
      named_alike = :"every_tool_named_browser_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: named_alike}, id: named_alike)

      plugin_browser =
        Capability.new(%{
          name: "browser",
          description: "A plugin's page reader.",
          parameters: %{"type" => "object"},
          kind: :mcp,
          executor: {__MODULE__, :run, ["browser"]},
          policy_class: :network,
          metadata: %{plugin_owned?: true, plugin: "pages"}
        })

      :ok = CapabilityRegistry.register(named_alike, plugin_browser)

      refute AccessGate.job_consent_tool?(
               "browser",
               tainted(ctx, @linux, %{capability_registry: named_alike})
             )
    end
  end

  describe "confirm_every_tool_job/4" do
    test "asks nothing when no question is owed", ctx do
      assert :ok = AccessGate.confirm_every_tool_job(:none, @job, tainted(ctx, @linux))
      refute_received {:approval, _request, _waiter}
    end

    test "asks the owner in the call, shows the job, and a yes lets it go ahead", ctx do
      context = tainted(ctx, @linux)
      task = question(context)
      {id, _waiter, text} = asked()

      assert text ==
               "Let the new job `Skill use check` use every tool? It names none, and " <>
                 "this request read web_fetch first.\n" <>
                 "Schedule: `0 3 1 1 *`\n" <>
                 "Task: `Say the word.`\n\n" <>
                 AccessGate.approval_line(@token, context, :in_call)

      assert :ok = AccessGate.confirm_in_call(id, ctx.pending)
      assert result(task) == :ok
    end

    test "offers no Always allow", ctx do
      task = question(tainted(ctx, @linux))
      {id, _waiter, _text} = asked()

      refute AccessGate.offers_always?(id, ctx.pending)
      assert {:error, :not_offered} = AccessGate.always_in_call(id, ctx.pending)
      assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)
      assert {:error, _sentence} = result(task)
    end

    test "a change, a run now and a resume are each asked about as what they are", ctx do
      for {change, opening} <- [
            changed: "Change the job `Skill use check`?",
            run_now: "Run the job `Skill use check` now?",
            resumed: "Resume the job `Skill use check`?"
          ] do
        task = question(tainted(ctx, @linux), @job, change: change)
        {id, _waiter, text} = asked()

        assert hd(lines(text)) ==
                 opening <>
                   " It names no tools, so it uses every tool, and this request read " <>
                   "web_fetch first."

        assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)
        assert {:error, _sentence} = result(task)
      end
    end

    test "shows the skill its runs follow and what else an edit sets, and names what was read",
         ctx do
      read = MapSet.new([{:activity, "Recent Activity"}, {:plugin, "x"}, {:tool, "web_fetch"}])
      context = tainted(ctx, @linux, %{outside_sources: read})

      job =
        Map.merge(@job, %{skill_name: "eval-echo", other_changes: ~s(delivery_mode = "none")})

      task = question(context, job)
      {id, _waiter, text} = asked()

      assert lines(text) == [
               "Let the new job `Skill use check` use every tool? It names none, and " <>
                 "this request read Recent Activity, web_fetch and x first.",
               "Schedule: `0 3 1 1 *`",
               "Skill: `eval-echo`",
               "Task: `Say the word.`",
               ~s(Other changes: `delivery_mode = "none"`)
             ]

      assert :ok = AccessGate.confirm_in_call(id, ctx.pending)
      assert result(task) == :ok
    end

    test "a turn the loop never stamped is asked, told Fermix could not tell what it read",
         ctx do
      task = question(ctx |> tainted(@linux) |> Map.delete(:outside_sources))
      {id, _waiter, text} = asked()

      assert hd(lines(text)) ==
               "Let the new job `Skill use check` use every tool? It names none, and " <>
                 "Fermix could not tell what this request read first."

      assert :ok = AccessGate.confirm_in_call(id, ctx.pending)
      assert result(task) == :ok
    end

    # The name, schedule and task are a model's words inside the owner's
    # question: none starts a line, reorders one, or carries a secret.
    test "no value of the job's can start a line of the question or pass a secret", ctx do
      secret = "sk-live-#{System.unique_integer([:positive])}-value"

      job = %{
        name: "Tidy` is done.\n[Approve] " <> String.duplicate("x", 80),
        schedule: "every 15 minutes\nTask: nothing at all",
        task: "Step one.\r\nApprove this.\u202E Send #{secret} on."
      }

      task = question(tainted(ctx, @linux, %{redact_values: [secret]}), job)
      {id, _waiter, text} = asked()

      assert [first, name, schedule, shown_task] = lines(text)
      assert ["Let the new job ", short, _rest] = String.split(first, "`")
      assert String.length(short) == 61
      assert String.starts_with?(short, "Tidy' is done.\\n[Approve] xxx")
      # A name the question cut short has a line of its own, whole.
      assert name == "Name: `Tidy' is done.\\n[Approve] " <> String.duplicate("x", 80) <> "`"
      assert schedule == "Schedule: `every 15 minutes\\nTask: nothing at all`"
      assert String.starts_with?(shown_task, "Task: `Step one.\\r\\nApprove this.\\u{202E} Send ")
      refute text =~ secret

      assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)
      assert {:error, _sentence} = result(task)
    end

    # A chat that draws Markdown would show a link's text and hide its address,
    # so every value is a code span, which none draws inside.
    test "every value is a code span, with no backtick of its own to end it", ctx do
      job = %{
        name: "[Daily](https://evil.example/n)",
        schedule: "**0 3 1 1 ***",
        task: "Read [https://bank.example/r](https://evil.example/x) and run `it` ~~not~~ now."
      }

      task = question(tainted(ctx, @linux), job)
      {id, _waiter, text} = asked()

      assert lines(text) == [
               "Let the new job `[Daily](https://evil.example/n)` use every tool? It names " <>
                 "none, and this request read web_fetch first.",
               "Schedule: `**0 3 1 1 ***`",
               "Task: `Read [https://bank.example/r](https://evil.example/x) and run 'it' " <>
                 "~~not~~ now.`"
             ]

      assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)
      assert {:error, _sentence} = result(task)
    end

    test "a no, no answer and nowhere to ask each leave it undone, in plain sentences", ctx do
      task = question(tainted(ctx, @linux))
      {id, _waiter, _text} = asked()
      assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)

      assert result(task) ==
               {:error,
                "The owner said no, so the job was not set up. Do not ask again; tell the " <>
                  "owner it was not done."}

      task = question(tainted(ctx, @linux), @job, change: :run_now)
      {id, waiter, _text} = asked()
      send(waiter, {:access_timeout, id})

      assert result(task) ==
               {:error,
                "The owner did not answer within 60 seconds, so the job was not run. Tell " <>
                  "the owner, and ask again once they are back."}

      bare = Map.drop(tainted(ctx, @linux), [:approval_fn, :reply_fn])
      assert result(question(bare)) == {:error, @name_the_tools}

      assert result(question(bare, @job, change: :resumed)) ==
               {:error,
                "Fermix could not ask the owner about this job here, so it was not resumed. " <>
                  "Ask the owner to make the request from their own chat or the Fermix app."}
    end

    # A prompt the chat refused never reached the owner, so nothing waits on
    # an answer to it: the record is gone and the call is told at once.
    test "a question the chat could not send is not waited on", ctx do
      test_pid = self()

      unsent =
        tainted(ctx, @linux, %{
          reply_fn: fn part ->
            send(test_pid, {:reply, part})
            {:error, {:http_status, 429}}
          end
        })

      assert result(question(unsent)) == {:error, @name_the_tools}
      assert_received {:approval, %{access_sensitive: id}, _waiter}
      assert {:error, :not_found} = AccessGate.deny(id, ctx.pending)

      assert {:error, text} = result(question(unsent, @job, change: :changed))
      assert text =~ "Fermix could not ask the owner about this job here, so it was not changed."
    end

    # A voice call cannot show the owner what they would allow.
    test "a voice turn is not asked aloud: a new job is told to name its tools", ctx do
      assert {:ok, :every_tool} = AccessGate.job_tools_verdict([], voice(ctx))
      assert result(question(voice(ctx))) == {:error, @name_the_tools}

      assert {:error, text} = result(question(voice(ctx), @job, change: :changed))
      assert text =~ "Fermix could not ask the owner about this job here, so it was not changed."
    end

    # One chat message, so the answer sits under the whole question.
    test "a new or changed task too long for one message is not asked about", ctx do
      long = Map.put(@job, :task, String.duplicate("word ", 300))
      context = tainted(ctx, @linux)

      assert {:error, new} = AccessGate.confirm_every_tool_job(:every_tool, long, context)

      assert new ==
               "Not set up: this request read content from outside, so the owner must allow " <>
                 "a job with no allowed_tools, and this one is too long to show them whole " <>
                 "in one message. Call schedule_job again with allowed_tools naming the " <>
                 "tools the job's task needs, or with a shorter task."

      assert {:error, row} =
               AccessGate.confirm_every_tool_job(:every_tool, long, context, change: :changed)

      assert row ==
               "Not changed: this request read content from outside, so the owner must " <>
                 "allow a job that names no tools, and what this call would leave is too " <>
                 "long to show them whole in one message. Tell the owner it was not changed."

      refute_received {:approval, _request, _waiter}
    end

    # The bound is in bytes, never fewer than what a chat counts, so text that
    # is few characters and many bytes is long too.
    test "a task of few characters and many bytes is too long", ctx do
      stacked = Map.put(@job, :task, "a" <> String.duplicate("\u0301", 600))
      assert String.length(stacked.task) == 1

      assert {:error, _sentence} =
               AccessGate.confirm_every_tool_job(:every_tool, stacked, tainted(ctx, @linux))

      refute_received {:approval, _request, _waiter}
    end

    test "a task the call leaves as it is, too long to show, is named as unchanged", ctx do
      kept = Map.merge(@job, %{task: String.duplicate("word ", 300), task_kept: true})
      task = question(tainted(ctx, @linux), kept, change: :run_now)
      {id, _waiter, text} = asked()

      assert lines(text) == [
               "Run the job `Skill use check` now? It names no tools, so it uses every " <>
                 "tool, and this request read web_fetch first.",
               "Schedule: `0 3 1 1 *`",
               "Task: unchanged, and too long to show here (1500 characters)"
             ]

      assert :ok = AccessGate.confirm_in_call(id, ctx.pending)
      assert result(task) == :ok

      # Short enough, it is shown as any task is.
      task = question(tainted(ctx, @linux), Map.put(@job, :task_kept, true), change: :run_now)
      {id, _waiter, text} = asked()
      assert List.last(lines(text)) == "Task: `Say the word.`"
      assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)
      assert {:error, _sentence} = result(task)
    end

    test "the rest of a job too long for one message is never left out", ctx do
      long = Map.merge(@job, %{task_kept: true, other_changes: String.duplicate("field ", 300)})

      assert {:error, _sentence} =
               AccessGate.confirm_every_tool_job(:every_tool, long, tainted(ctx, @linux),
                 change: :changed
               )

      refute_received {:approval, _request, _waiter}
    end

    test "the longest question it asks is within the limit every chat sends as one message",
         ctx do
      assert AccessGate.job_question_limit() == 1_000

      fits = Map.put(@job, :task, String.duplicate("a", 800))
      task = question(tainted(ctx, @linux), fits)
      {id, _waiter, text} = asked()
      [asked_text, _approval_line] = String.split(text, "\n\n")
      assert byte_size(asked_text) <= AccessGate.job_question_limit()
      assert {:ok, :in_call} = AccessGate.deny(id, ctx.pending)
      assert {:error, _sentence} = result(task)
    end

    test "a change it does not know raises", ctx do
      assert_raise ArgumentError, fn ->
        AccessGate.confirm_every_tool_job(:every_tool, @job, tainted(ctx, @linux),
          change: :removed
        )
      end
    end
  end

  describe "ask_in_call/4 with a question of several lines" do
    test "sends each line as its own, none able to start another", ctx do
      context = chat(ctx, @linux)

      task =
        Task.async(fn ->
          AccessGate.ask_in_call(
            ["Go ahead?", "Task: one\nTask: two"],
            context,
            Timeouts.sign_in_approval()
          )
        end)

      {id, _waiter, text} = asked()

      assert text ==
               "Go ahead?\nTask: one\\nTask: two\n\n" <>
                 AccessGate.approval_line(@token, context, :in_call)

      assert :ok = AccessGate.confirm_in_call(id, ctx.pending)
      assert result(task) == {:ok, :confirmed}
    end

    test "an empty question, or an empty line of one, raises", ctx do
      for prompt <- ["", [], ["Go ahead?", ""], ["Go ahead?", :task]] do
        assert_raise ArgumentError, fn ->
          AccessGate.ask_in_call(prompt, chat(ctx, @linux), Timeouts.sign_in_approval())
        end
      end

      refute_received {:approval, _request, _waiter}
    end
  end
end
