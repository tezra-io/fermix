defmodule FermixCore.Jobs.RunnerTest do
  # async: false — the cron-routing tests mutate the shared :routing app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Agents.AgentDefinition
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.Builtin, as: BuiltinCapability
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Jobs.Failure
  alias FermixCore.Jobs.Registry
  alias FermixCore.Jobs.Runner
  alias FermixCore.Jobs.RunnerSupervisor
  alias FermixCore.Memory.Repo
  alias FermixCore.Net.Egress
  alias FermixCore.Providers.Error, as: ProviderError
  alias FermixCore.Tools.UpdateJob
  alias FermixTestSupport.WatchedProcess

  # How long to wait for a runner's own exit. It is an arrival bound, so a run
  # that ends early returns at once; a loaded runner (attachment read gates, the
  # file server) can take seconds to get there.
  @runner_exit_ms 10_000

  # How long an adapter hangs in a test whose watchdog must end the run. Only
  # the watchdog's kill ends it early; a hang a stall can outlast lets the
  # adapter answer first, and a loaded runner stalled past 180 ms that way.
  @adapter_hang_ms 30_000

  defmodule RecordingAdapter do
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(messages, capabilities, opts) do
      send(
        Keyword.fetch!(opts, :test_pid),
        {:adapter_chat, messages, Enum.map(capabilities, & &1.name)}
      )

      maybe_sleep(opts)
      next_turn(Keyword.fetch!(opts, :script), opts)
    end

    @impl true
    def continue(provider_state, tool_results, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:adapter_continue, tool_results})
      next_turn(provider_state.rest, opts)
    end

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false

    defp maybe_sleep(opts) do
      case Keyword.get(opts, :sleep_ms, 0) do
        ms when is_integer(ms) and ms > 0 -> Process.sleep(ms)
        _ms -> :ok
      end
    end

    defp next_turn([turn | rest], _opts) do
      {:ok,
       Map.merge(
         %{
           content: "",
           tool_calls: [],
           usage: %{prompt_tokens: 0, completion_tokens: 0, total_tokens: 0},
           model: "mock"
         },
         Map.put(turn, :provider_state, %{rest: rest})
       )}
    end

    defp next_turn([], _opts), do: {:error, "No mock responses left"}
  end

  defmodule SkillRegistryStub do
    @moduledoc false
    # Minimal stand-in for FermixCore.Agents.SkillRegistry: the Runner only
    # ever calls `GenServer.call(registry, {:load, name})`, so a tiny map-backed
    # GenServer keeps the skill-confinement tests hermetic (no fixture files,
    # no default-skill seeding).
    use GenServer

    def start_link(skills) when is_map(skills) do
      GenServer.start_link(__MODULE__, skills)
    end

    @impl true
    def init(skills), do: {:ok, skills}

    @impl true
    def handle_call({:load, name}, _from, skills) do
      reply =
        case Map.fetch(skills, name) do
          {:ok, definition} -> {:ok, definition}
          :error -> {:error, {:unknown_skill, name}}
        end

      {:reply, reply, skills}
    end
  end

  defmodule RecordingDelivery do
    def send_message(target, text, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:delivery_send, target, text, opts})
      maybe_block(opts)

      case Keyword.get(opts, :result, :ok) do
        :ok -> :ok
        {:error, reason} -> {:error, reason}
      end
    end

    # `block_until_release: true` parks the send until the test releases it, so
    # a runner that waits for the delivery cannot reach its own exit at all. A
    # sleep only made that outcome slower than the bound, which a loaded host
    # closes; a parked send makes it impossible.
    defp maybe_block(opts) do
      if Keyword.get(opts, :block_until_release, false) do
        send(Keyword.fetch!(opts, :test_pid), {:delivery_blocked, self()})
        await_release()
      else
        :ok
      end
    end

    defp await_release do
      receive do
        :release_delivery -> :ok
      after
        30_000 -> raise "the blocked delivery was never released"
      end
    end
  end

  defmodule MediaDelivery do
    @moduledoc false
    # A delivery adapter that speaks BOTH halves of the channel contract: the
    # text `send_message/3` the scheduler has always used for the final response,
    # and the `send_media/3` the scheduled-run media bridge dispatches to. Each
    # records to the test pid so a run's text and attachment outcomes stay
    # independently visible (M46 R01).
    def send_message(target, text, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:delivery_send, target, text, opts})
      Keyword.get(opts, :result, :ok)
    end

    def send_media(target, part, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:delivery_media, target, part, opts})
      Keyword.get(opts, :media_result, :ok)
    end
  end

  defmodule TextOnlyDelivery do
    @moduledoc false
    # The §7.2 "valid text-only adapter" row: it can deliver the final text and
    # cannot send media at all, so the bridge must refuse to bind rather than
    # invent an alternate channel.
    def send_message(target, text, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:delivery_send, target, text, opts})
      :ok
    end
  end

  defmodule TransientAdapter do
    @moduledoc false
    # Drives the runner's transient-infrastructure retry: each fresh AgentLoop
    # run calls `chat/3` once, so a shared counter lets us fail the first N
    # whole-loop attempts with a `:connection_unavailable` transport error
    # (the wake-from-sleep pool-checkout signature) then succeed — or fail
    # forever to exercise the bounded-attempts ceiling.
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, opts) do
      counter = Keyword.fetch!(opts, :counter)
      parent = Keyword.fetch!(opts, :test_pid)
      n = Agent.get_and_update(counter, fn x -> {x + 1, x + 1} end)
      send(parent, {:transient_chat, n})

      cond do
        n <= Keyword.get(opts, :fail_until, 0) ->
          Keyword.get(opts, :transient_error, connection_unavailable_error())

        error = Keyword.get(opts, :fail_with) ->
          {:error, error}

        true ->
          success_turn(n)
      end
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts), do: {:error, "no continue expected"}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false

    defp connection_unavailable_error do
      {:error,
       {:provider_transport_error,
        %{
          provider: :openai_codex,
          adapter: :codex,
          reason: :connection_unavailable,
          kind: :connection_unavailable,
          message: "Codex could not obtain an HTTP connection (transient).",
          stage: :before_response
        }}}
    end

    defp success_turn(n) do
      {:ok,
       %{
         content: "recovered after #{n - 1} transient retries",
         tool_calls: [],
         usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
         model: "mock",
         provider_state: %{rest: []}
       }}
    end
  end

  defmodule HeldAdapter do
    @moduledoc false
    # Parks the runner inside its provider call until the test releases it, so a
    # test can inspect a runner that is provably mid-run without any wall-clock
    # budget. The wait is bounded so a missed release fails the test instead of
    # hanging the suite.
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:held, self()})

      receive do
        :release -> :ok
      after
        2_000 -> :ok
      end

      {:ok,
       %{
         content: "released",
         tool_calls: [],
         usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
         model: "mock",
         provider_state: %{rest: []}
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts), do: {:error, "no continue expected"}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  defmodule RaisingAdapter do
    @moduledoc false
    # The model call raises: nothing between the adapter and AgentLoop.run
    # rescues it, so the whole loop process crashes.
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, _opts), do: raise("adapter exploded")

    @impl true
    def continue(_provider_state, _tool_results, _opts), do: {:error, "no continue expected"}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  defmodule ToolThenTransientAdapter do
    @moduledoc false
    # First LLM call requests a tool; after the tool executes, the follow-up
    # `continue/3` fails with the connection-unavailable transport signature.
    # This exercises the retry idempotency gate: a transient loss AFTER a tool
    # ran must NOT replay the whole loop (and its side effects).
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:tool_then_transient, :chat})

      {:ok,
       %{
         content: "",
         tool_calls: [%{id: "fc_1", call_id: "call_1", name: "gate_tool", arguments: "{}"}],
         usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1},
         model: "mock",
         provider_state: %{}
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:tool_then_transient, :continue})

      {:error,
       {:provider_transport_error,
        %{
          provider: :openai_codex,
          adapter: :codex,
          reason: :connection_unavailable,
          kind: :connection_unavailable,
          message: "Codex could not obtain an HTTP connection (transient).",
          stage: :before_response
        }}}
    end

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  defmodule ToolThenSilentAdapter do
    @moduledoc false
    # First LLM call requests a tool; the post-tool `continue/3` then goes
    # silent well past the inactivity window. The watchdog suspends that window
    # only while a tool is in flight, so this run must still time out — which is
    # false unless the `{:tool_finish, name, outcome}` event ends the call in
    # flight (a mismatched shape would fall through to the generic activity
    # clause and keep the call in flight forever).
    @behaviour FermixCore.Providers.Adapter

    @impl true
    def chat(_messages, _capabilities, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:tool_then_silent, :chat})

      {:ok,
       %{
         content: "",
         tool_calls: [%{id: "fc_1", call_id: "call_1", name: "stage3_echo", arguments: "{}"}],
         usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1},
         model: "mock",
         provider_state: %{}
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:tool_then_silent, :continue})
      Process.sleep(Keyword.fetch!(opts, :silence_ms))
      {:error, "the watchdog should have killed this run"}
    end

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  defmodule FanoutAdapter do
    @moduledoc false
    # Serves BOTH the main cron loop and its `subagents` workers off one module
    # (the loop-context routing seam threads it to workers as `:provider`). The
    # main loop carries `test_pid` in its adapter_opts (from the Runner) and is
    # scripted to request a two-task fan-out, then synthesize; workers carry no
    # test_pid (AgentServer's adapter path passes only `model`), are identified
    # by their subagent system prompt, return findings, and record their
    # advertised capability surface into a named Agent for confinement asserts.
    @behaviour FermixCore.Providers.Adapter

    @worker_caps :fanout_worker_caps

    # The record of what each worker was offered, as the calling test's own
    # (`NamedAgent`): ExUnit stops it before the next test starts.
    def start_worker_caps, do: FermixTestSupport.NamedAgent.start!(@worker_caps, fn -> [] end)

    def worker_caps, do: Agent.get(@worker_caps, & &1)

    @impl true
    def chat(messages, capabilities, opts) do
      names = Enum.map(capabilities, & &1.name)

      if worker?(messages) do
        record_worker_caps(names)
        {:ok, terminal_turn("worker findings")}
      else
        report(opts, {:main_caps, names})
        {:ok, main_first_turn(names)}
      end
    end

    @impl true
    def continue(_provider_state, tool_results, opts) do
      report(opts, {:aggregated, tool_results})
      {:ok, terminal_turn("fan-out synthesized")}
    end

    @impl true
    def to_provider_tools(capabilities), do: capabilities
    @impl true
    def parse_tool_calls(_response), do: []
    @impl true
    def parse_response(response), do: response
    @impl true
    def supports_streaming?, do: false

    defp worker?(messages) do
      Enum.any?(messages, fn m ->
        content = Map.get(m, :content, Map.get(m, "content", ""))
        is_binary(content) and String.contains?(content, "temporary Fermix subagent")
      end)
    end

    defp main_first_turn(names) do
      if "subagents" in names do
        args = %{"tasks" => [%{"id" => "a", "task" => "do a"}, %{"id" => "b", "task" => "do b"}]}

        %{
          content: "",
          tool_calls: [
            %{id: "fc_1", call_id: "call_1", name: "subagents", arguments: Jason.encode!(args)}
          ],
          provider_state: %{rest: []},
          usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1},
          model: "mock"
        }
      else
        terminal_turn("no subagents available")
      end
    end

    defp terminal_turn(content) do
      %{
        content: content,
        tool_calls: [],
        provider_state: %{rest: []},
        usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1},
        model: "mock"
      }
    end

    defp record_worker_caps(names) do
      case Process.whereis(@worker_caps) do
        nil -> :ok
        _pid -> Agent.update(@worker_caps, fn prior -> prior ++ [names] end)
      end
    end

    defp report(opts, message) do
      case Keyword.get(opts, :test_pid) do
        pid when is_pid(pid) -> send(pid, message)
        _ -> :ok
      end
    end
  end

  defmodule RetryThenToolAdapter do
    @moduledoc false
    # The first whole-loop attempt loses its connection before any tool, so the
    # runner retries it; the second calls one tool, then answers.
    @behaviour FermixCore.Providers.Adapter

    alias FermixCore.Providers.Error, as: ProviderError

    @impl true
    def chat(_messages, _capabilities, opts) do
      attempt = Agent.get_and_update(Keyword.fetch!(opts, :counter), &{&1 + 1, &1 + 1})

      if attempt == 1 do
        {:error, ProviderError.transport(:openai_codex, :codex, :connection_unavailable)}
      else
        {:ok,
         %{
           content: "",
           tool_calls: [%{id: "fc_1", call_id: "call_1", name: "stage3_echo", arguments: "{}"}],
           usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1},
           model: "mock",
           provider_state: %{}
         }}
      end
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts) do
      {:ok,
       %{
         content: "Tides fetched on the second try.",
         tool_calls: [],
         usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2},
         model: "mock",
         provider_state: %{}
       }}
    end

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  defmodule ToolThenRateLimitAdapter do
    @moduledoc false
    # The model asks for one tool; once it ran, the provider refuses the next
    # call with a rate limit: a provider failure after a tool started.
    @behaviour FermixCore.Providers.Adapter

    alias FermixCore.Providers.Error, as: ProviderError

    @impl true
    def chat(_messages, _capabilities, _opts) do
      {:ok,
       %{
         content: "",
         tool_calls: [%{id: "fc_1", call_id: "call_1", name: "stage3_echo", arguments: "{}"}],
         usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1},
         model: "mock",
         provider_state: %{}
       }}
    end

    @impl true
    def continue(_provider_state, _tool_results, _opts),
      do:
        {:error,
         ProviderError.api(:openai, :responses, 429, %{"error" => %{"message" => "Slow down."}})}

    @impl true
    def to_provider_tools(capabilities), do: capabilities

    @impl true
    def parse_tool_calls(_response), do: []

    @impl true
    def parse_response(response), do: response

    @impl true
    def supports_streaming?, do: false
  end

  setup do
    unique = System.unique_integer([:positive])
    # A directory made for this test: a counter's number comes round again in
    # a later run, which would then open a database an ended one left.
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("fermix-jobs-runner")
    db_path = Path.join(dir, "runner.db")
    output_base_dir = Path.join(dir, "output")
    repo = :"jobs_runner_repo_#{unique}"
    capability_registry = :"jobs_runner_capability_registry_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})
    start_supervised!({CapabilityRegistry, name: capability_registry})

    # Reset [fermix_core.routing] so a leaked host cron_* config can't change
    # which route an unpinned job resolves (known mix test host-config leak).
    routing = Application.get_env(:fermix_core, :routing, [])
    Application.put_env(:fermix_core, :routing, [])

    on_exit(fn ->
      Application.put_env(:fermix_core, :routing, routing)
      FermixTestSupport.SafeRm.rm_rf!(dir)
    end)

    %{repo: repo, capability_registry: capability_registry, output_base_dir: output_base_dir}
  end

  test "runs AgentLoop with isolated cron prompt and stores output artifact", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Stage 3 Check",
               schedule: "every 15 minutes",
               task_prompt: "Summarize the repository status."
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [
        %{
          content: "Scheduled job completed.",
          usage: %{prompt_tokens: 7, completion_tokens: 4, total_tokens: 11}
        }
      ]
    )

    assert_receive {:adapter_chat, messages, []}

    assert Enum.any?(
             messages,
             &(&1.role == "system" and &1.content =~ "You are running as a scheduled Fermix job.")
           )

    assert Enum.any?(
             messages,
             &(&1.role == "system" and &1.content =~ "Do not call messaging tools")
           )

    assert Enum.any?(
             messages,
             &(&1.role == "system" and &1.content =~ "Fermix owns job lifecycle")
           )

    assert Enum.any?(
             messages,
             &(&1.role == "system" and &1.content =~ "Current date:")
           )

    assert Enum.any?(
             messages,
             &(&1.role == "user" and
                 &1.content =~ ~r/\ANow: [^\n]+\.\n\nSummarize the repository status\.\z/)
           )

    assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
    assert stored_run.status == "ok"
    assert stored_run.final_response == "Scheduled job completed."
    assert stored_run.iterations == 1
    assert stored_run.token_usage == %{"total" => 11}
    assert stored_run.output_ref == "job_runs/#{run.id}/output.md"
    assert stored_run.prompt_snapshot =~ "You are running as a scheduled Fermix job."

    assert {:ok, artifact} = File.read(Path.join(output_base_dir, stored_run.output_ref))
    assert artifact =~ "Scheduled job completed."
  end

  test "writes successful run summary memory with job source provenance", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Daily Digest",
               description: "Summarizes the morning project state.",
               schedule: "every 15 minutes",
               task_prompt: "Summarize what changed."
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [
        %{
          content: "The digest found a queue regression and a storage warning.",
          usage: %{prompt_tokens: 7, completion_tokens: 4, total_tokens: 11}
        }
      ]
    )

    assert {:ok, memory} =
             Repo.get_memory(
               %{
                 agent_id: "main",
                 owner_id: "default",
                 scope_type: "job",
                 scope_id: job.memory_source_id,
                 key: "latest"
               },
               server: repo
             )

    assert memory.category == "job_run_summary"
    assert memory.value =~ "queue regression"
    assert memory.source_id == job.memory_source_id
    assert memory.source_type == "scheduled_job"
    assert memory.source_name == "Daily Digest"
    assert memory.source_description == "Summarizes the morning project state."
    assert memory.session_id == run.session_id
    assert memory.run_id == run.id
  end

  # The context a real run hands the memory tools is the one they find the job's
  # own memory by: a note saved in a run and the run's own rows come back by key
  # and all at once, where each of these calls used to raise.
  test "a run keeps a note in its job's memory and recalls it by key and with no key", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    for tool <- [FermixCore.Tools.MemoryStore, FermixCore.Tools.MemoryRecall] do
      :ok =
        CapabilityRegistry.register(capability_registry, BuiltinCapability.from_tool_module(tool))
    end

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Price watch",
               allowed_tools: ["memory_store", "memory_recall"]
             )

    save = ~s({"key": "last_price", "value": "412"})
    by_key = ~s({"key": "last_price"})

    assert_runner_exits_normally(job, run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [
        %{tool_calls: [%{scripted_call("call_1", "memory_store") | arguments: save}]},
        %{tool_calls: [%{scripted_call("call_2", "memory_recall") | arguments: by_key}]},
        %{tool_calls: [scripted_call("call_3", "memory_recall")]},
        %{content: "The price is still 412."}
      ]
    )

    assert_receive {:adapter_continue, [%{output: "Saved as a note for this job only" <> _}]}
    assert_receive {:adapter_continue, [%{output: "412"}]}
    assert_receive {:adapter_continue, [%{output: "last_price: 412"}]}

    assert {:ok, %{status: "ok", tool_failures: failures} = stored} =
             Repo.get_job_run(run.id, server: repo)

    assert failures in [0, nil]
    assert stored.prompt_snapshot =~ "Memory of this job's own: "
  end

  test "a run is told of its job's memory only when it is offered both memory tools", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    recall = BuiltinCapability.from_tool_module(FermixCore.Tools.MemoryRecall)
    :ok = CapabilityRegistry.register(capability_registry, recall)

    assert {:ok, {job, run}} =
             create_claimed_job(repo, name: "Reader", allowed_tools: ["memory_recall"])

    assert_runner_exits_normally(job, run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [%{content: "Done."}]
    )

    assert {:ok, stored} = Repo.get_job_run(run.id, server: repo)
    refute stored.prompt_snapshot =~ "Memory of this job's own: "
  end

  test "passes job allowlist to AgentLoop and records max iteration failure", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_echo"))
    :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_blocked"))

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Max Iteration Check",
               schedule: "every 15 minutes",
               task_prompt: "Use one tool.",
               allowed_tools: ["stage3_echo"],
               max_iterations: 1
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [
        %{
          tool_calls: [
            %{
              id: "fc_1",
              call_id: "call_1",
              name: "stage3_echo",
              arguments: Jason.encode!(%{"text" => "hello"})
            }
          ],
          usage: %{prompt_tokens: 1, completion_tokens: 0, total_tokens: 1}
        }
      ]
    )

    assert_receive {:adapter_chat, _messages, ["stage3_echo"]}
    assert {:ok, failed_run} = Repo.get_job_run(run.id, server: repo)
    assert failed_run.status == "error"
    assert failed_run.error =~ "Maximum iterations (1) reached"
    # The iteration cap is still a sentence, and a sentence is never read.
    assert failed_run.failure_kind == "other"
    assert failed_run.output_ref == "job_runs/#{run.id}/error.md"

    assert {:ok, updated_job} = Registry.get_job(job.id, repo: repo)
    assert updated_job.last_status == "error"
    assert updated_job.last_error =~ "Maximum iterations"

    assert {:ok, source} = Registry.get_memory_source(job.memory_source_id, repo: repo)
    assert source.last_status == "error"
  end

  test "records inactivity timeout without leaving an active run", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Timeout Check",
               schedule: "every 15 minutes",
               task_prompt: "This adapter will stop responding."
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      inactivity_timeout_ms: 20,
      adapter_opts: [sleep_ms: @adapter_hang_ms],
      script: [%{content: "too late"}]
    )

    assert {:ok, timed_out_run} = Repo.get_job_run(run.id, server: repo)
    assert timed_out_run.status == "timeout"
    assert timed_out_run.error =~ "The run stopped after"
    assert timed_out_run.error =~ "with nothing happening"
    assert timed_out_run.output_ref == "job_runs/#{run.id}/error.md"
    assert timed_out_run.failure_kind == "idle_limit"
    assert timed_out_run.tool_timeline == []
    assert timed_out_run.tools_started_at == nil

    assert {:ok, []} = Repo.list_job_runs(%{job_id: job.id, status: "running"}, server: repo)
    assert {:ok, []} = Repo.list_job_runs(%{job_id: job.id, status: "queued"}, server: repo)
  end

  test "a finished tool re-arms the inactivity watchdog", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_echo"))

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Post Tool Silence",
               schedule: "every 15 minutes",
               task_prompt: "Use one tool, then go quiet.",
               allowed_tools: ["stage3_echo"]
             )

    parent = self()

    # Own the exit observation from the spawn: see assert_runner_exits_normally.
    Process.flag(:trap_exit, true)

    # The window must outlast the real work between activity events (the chat
    # reply, the tool's dispatch), which a loaded runner stretched past 20 ms,
    # ending the run before the tool; the silence after the tool outlasts it.
    {:ok, pid} =
      Runner.start_link(
        repo: repo,
        job: job,
        run: run,
        notify: parent,
        capability_registry: capability_registry,
        adapter: ToolThenSilentAdapter,
        adapter_opts: [test_pid: parent, silence_ms: @adapter_hang_ms],
        output_base_dir: output_base_dir,
        inactivity_timeout_ms: 1_000,
        network_readiness_enabled: false
      )

    assert_receive {:tool_then_silent, :chat}
    assert_receive {:tool_then_silent, :continue}
    assert_receive {:EXIT, ^pid, :normal}, @runner_exit_ms

    assert {:ok, timed_out_run} = Repo.get_job_run(run.id, server: repo)
    assert timed_out_run.status == "timeout"
    assert timed_out_run.error =~ "The run stopped after"
    assert timed_out_run.error =~ "with nothing happening"
    assert timed_out_run.failure_kind == "idle_limit"
    assert %DateTime{} = timed_out_run.tools_started_at

    assert [%{"name" => "stage3_echo", "status" => "ok", "duration_ms" => ms}] =
             timed_out_run.tool_timeline

    assert is_integer(ms) and ms >= 0
  end

  test "applies default wall-clock watchdog when no timeout is configured", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Default Watchdog Check",
               schedule: "every 15 minutes",
               task_prompt: "This adapter will hang past the default watchdog."
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      default_timeout_ms: 20,
      adapter_opts: [sleep_ms: @adapter_hang_ms],
      script: [%{content: "too late"}]
    )

    assert {:ok, timed_out_run} = Repo.get_job_run(run.id, server: repo)
    assert timed_out_run.status == "timeout"
    assert timed_out_run.error =~ "The run stopped at its 20-millisecond time limit"
    assert timed_out_run.failure_kind == "time_limit"
  end

  test "job timeout_seconds is honored when the caller passes timeout_ms: nil", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Job Wall Clock",
               schedule: "every 15 minutes",
               task_prompt: "This adapter hangs past the job's own wall-clock timeout.",
               timeout_seconds: 1
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      timeout_ms: nil,
      adapter_opts: [sleep_ms: @adapter_hang_ms],
      script: [%{content: "too late"}]
    )

    assert {:ok, timed_out_run} = Repo.get_job_run(run.id, server: repo)
    assert timed_out_run.status == "timeout"
    assert timed_out_run.error =~ "The run stopped at its 1-second time limit"
  end

  test "job inactivity_timeout_seconds is honored when the caller passes inactivity_timeout_ms: nil",
       %{
         repo: repo,
         capability_registry: capability_registry,
         output_base_dir: output_base_dir
       } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Job Inactivity",
               schedule: "every 15 minutes",
               task_prompt: "This adapter goes silent past the job's inactivity timeout.",
               inactivity_timeout_seconds: 1
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      inactivity_timeout_ms: nil,
      adapter_opts: [sleep_ms: @adapter_hang_ms],
      script: [%{content: "too late"}]
    )

    assert {:ok, timed_out_run} = Repo.get_job_run(run.id, server: repo)
    assert timed_out_run.status == "timeout"
    assert timed_out_run.error =~ "The run stopped after 1 second with nothing happening"
  end

  test "an explicit caller timeout_ms still overrides the job's timeout_seconds", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Caller Override",
               schedule: "every 15 minutes",
               task_prompt: "The caller's explicit timeout wins over the job column.",
               timeout_seconds: 3_600
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      timeout_ms: 20,
      adapter_opts: [sleep_ms: @adapter_hang_ms],
      script: [%{content: "too late"}]
    )

    assert {:ok, timed_out_run} = Repo.get_job_run(run.id, server: repo)
    assert timed_out_run.status == "timeout"
    assert timed_out_run.error =~ "The run stopped at its 20-millisecond time limit"
  end

  # A guest job's own list naming these fails its run instead (below, "a job
  # whose list names a tool its runs can't use ...").
  test "guest-trust scheduled runs are narrowed to read-only capabilities", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_read"))

    :ok =
      CapabilityRegistry.register(capability_registry, test_capability("stage3_exec", :exec))

    :ok =
      CapabilityRegistry.register(
        capability_registry,
        test_capability("stage3_external", :external_api)
      )

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Trust Check",
               schedule: "every 15 minutes",
               task_prompt: "Use only allowed read-only tools.",
               created_by_trust: "guest"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [%{content: "done"}]
    )

    assert_receive {:adapter_chat, _messages, ["stage3_read"]}
  end

  test "operator-created scheduled runs preserve the operator capability surface", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("owner_read"))

    :ok =
      CapabilityRegistry.register(
        capability_registry,
        test_capability("owner_external", :external_api)
      )

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Owner Job",
               schedule: "every 15 minutes",
               task_prompt: "Use the full owner surface.",
               created_by_trust: "operator",
               allowed_tools: ["owner_read", "owner_external"]
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [%{content: "done"}]
    )

    assert_receive {:adapter_chat, _messages, tool_names}
    assert "owner_read" in tool_names
    assert "owner_external" in tool_names
  end

  test "a scheduled job inherits its skill's tool allowlist", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("skill_read"))
    :ok = CapabilityRegistry.register(capability_registry, test_capability("skill_blocked"))

    {:ok, skills} =
      SkillRegistryStub.start_link(%{
        "research" => skill_definition("research", allowed_tools: ["skill_read"])
      })

    # Operator job, no own allowlist -> full operator surface absent a skill.
    # Naming a skill that allowlists only skill_read must confine the run.
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Skill Allowlist",
               schedule: "every 15 minutes",
               task_prompt: "Run as the research skill.",
               created_by_trust: "operator",
               skill_name: "research"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir,
      script: [%{content: "done"}]
    )

    assert_receive {:adapter_chat, _messages, ["skill_read"]}
  end

  # The staleness audit (`SkillCuration`) reads this counter, so a skill only
  # its job uses must not read as unused.
  test "a run counts as a run of the skill its job is bound to, once it has the skill", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    {:ok, skills} =
      SkillRegistryStub.start_link(%{"research" => skill_definition("research", [])})

    run_opts = [
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir,
      script: [%{content: "done"}]
    ]

    assert {:ok, {bound, bound_run}} =
             create_claimed_job(repo, name: "Bound to a skill", skill_name: "research")

    assert_runner_exits_normally(bound, bound_run, run_opts)

    assert {:ok, %{runs: 1, views: 0, last_used_at: %DateTime{}}} =
             Repo.get_skill_usage("research", server: repo)

    # A job with no skill, and a run that never got its skill, count nothing.
    assert {:ok, {plain, plain_run}} = create_claimed_job(repo, name: "No skill")
    assert_runner_exits_normally(plain, plain_run, run_opts)

    assert {:ok, {gone, gone_run}} =
             create_claimed_job(repo, name: "Skill gone", skill_name: "harbour_tides")

    assert_runner_exits_normally(gone, gone_run, run_opts)

    assert {:ok, usage} = Repo.list_skill_usage(server: repo)
    assert Enum.map(usage, &{&1.skill_name, &1.runs}) == [{"research", 1}]
  end

  test "a scheduled job inherits its skill's capability policy", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("policy_read"))

    :ok =
      CapabilityRegistry.register(capability_registry, test_capability("policy_exec", :exec))

    {:ok, skills} =
      SkillRegistryStub.start_link(%{
        "reader" => skill_definition("reader", policy: ["read_only"])
      })

    # Operator job, no own allowlist or policy -> full operator surface absent a
    # skill. A skill declaring read_only policy must drop the exec capability.
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Skill Policy",
               schedule: "every 15 minutes",
               task_prompt: "Run as the reader skill.",
               created_by_trust: "operator",
               skill_name: "reader"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir,
      script: [%{content: "done"}]
    )

    assert_receive {:adapter_chat, _messages, ["policy_read"]}
  end

  test "a skill narrows a guest job below its own trust default", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("guest_read"))

    :ok =
      CapabilityRegistry.register(capability_registry, test_capability("guest_net", :network))

    {:ok, skills} =
      SkillRegistryStub.start_link(%{
        "narrow" => skill_definition("narrow", policy: ["read_only"])
      })

    # A guest job runs with the scheduled-job default policy ([:read_only,
    # :network]) absent a skill. Naming a read_only-only skill must drop the
    # network capability — the skill narrows further than the job would alone.
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Guest Narrow",
               schedule: "every 15 minutes",
               task_prompt: "Run as the narrow skill.",
               created_by_trust: "guest",
               skill_name: "narrow"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir,
      script: [%{content: "done"}]
    )

    assert_receive {:adapter_chat, _messages, ["guest_read"]}
  end

  # Plugin skills load at guest trust whoever calls them, so an owner's job
  # bound to one runs exactly as `skill_run` of it would: at guest, on the
  # classes the skill declares (within the job's own grant), so no owner-only
  # tool. An operator skill, or no skill, leaves the job at its own trust.
  test "a job bound to a plugin skill offers what skill_run of it would", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    for {name, class} <- [
          {"page_read", :read_only},
          {"note_write", :read_write},
          {"net_fetch", :network},
          {"sh", :exec}
        ] do
      :ok = CapabilityRegistry.register(capability_registry, test_capability(name, class))
    end

    :ok =
      CapabilityRegistry.register(capability_registry, %{
        test_capability("owner_diary")
        | owner_only?: true
      })

    plugin = fn name, opts -> AgentDefinition.with_trust(skill_definition(name, opts), :guest) end

    skills = %{
      "plugin_plain" => plugin.("plugin_plain", []),
      "plugin_writer" => plugin.("plugin_writer", policy: ["read_only", "read_write"]),
      "plugin_runner" => plugin.("plugin_runner", policy: ["exec"]),
      "plugin_fetcher" => plugin.("plugin_fetcher", policy: ["read_only", "network"]),
      "bundled_helper" => skill_definition("bundled_helper", [])
    }

    {:ok, skill_registry} = SkillRegistryStub.start_link(skills)
    everything = ["net_fetch", "note_write", "owner_diary", "page_read", "sh"]

    # The guest rows: a guest job's grant is the scheduled-job default
    # ([:read_only, :network]) or a legacy row's own policy, and the skill's
    # classes are kept within it.
    for {skill_name, job_attrs, offered} <- [
          {"plugin_plain", [], ["page_read"]},
          {"plugin_writer", [], ["note_write", "page_read"]},
          {"plugin_runner", [], ["sh"]},
          {"plugin_plain", [created_by_trust: "guest"], ["page_read"]},
          {"plugin_fetcher", [created_by_trust: "guest", capability_policy: ["read_only"]],
           ["page_read"]},
          {"bundled_helper", [], everything},
          {nil, [], everything}
        ] do
      assert {:ok, {job, run}} =
               create_claimed_job(
                 repo,
                 Keyword.merge(
                   [
                     name: "Helper #{skill_name} #{System.unique_integer([:positive])}",
                     schedule: "every 15 minutes",
                     task_prompt: "Help.",
                     created_by_trust: "operator",
                     skill_name: skill_name
                   ],
                   job_attrs
                 )
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skill_registry,
        output_base_dir: output_base_dir,
        script: [%{content: "done"}]
      )

      assert_receive {:adapter_chat, _messages, tool_names}
      assert {skill_name, Enum.sort(tool_names)} == {skill_name, offered}
      assert {:ok, %{status: "ok"}} = Repo.get_job_run(run.id, server: repo)

      if skill_name in ["plugin_plain", "plugin_writer", "plugin_runner"] and
           job.created_by_trust == "operator" do
        skill_run_offers =
          capability_registry
          |> CapabilityRegistry.list_for(trust: :guest, policy: skills[skill_name].policy)
          |> Enum.map(& &1.name)
          |> Enum.sort()

        assert offered == skill_run_offers
      end
    end
  end

  # Guest trust reaches no plugin's tools (each is `:external_api`), so without
  # more a job bound to a plugin skill would run without the plugin the skill
  # ships with. Its own plugin's tools are the one thing beyond guest it gets,
  # within the job's grant: another plugin's tools and owner-only tools stay
  # out, and a guest job's grant has no `:external_api` to give.
  test "a job bound to a plugin skill reaches its own plugin's tools and no other's", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("page_read"))

    :ok =
      CapabilityRegistry.register(capability_registry, plugin_capability("acme_search", "acme"))

    :ok =
      CapabilityRegistry.register(capability_registry, plugin_capability("bolt_search", "bolt"))

    :ok =
      CapabilityRegistry.register(capability_registry, %{
        test_capability("owner_diary")
        | owner_only?: true
      })

    {:ok, skill_registry} =
      SkillRegistryStub.start_link(%{"acme-plugin" => plugin_skill("acme-plugin", "acme")})

    for {job_attrs, offered} <- [
          {[], ["acme_search", "page_read"]},
          {[allowed_tools: ["acme_search"]], ["acme_search"]},
          {[created_by_trust: "guest"], ["page_read"]}
        ] do
      assert {:ok, {job, run}} =
               create_claimed_job(
                 repo,
                 Keyword.merge(
                   [
                     name: "Acme watch #{System.unique_integer([:positive])}",
                     task_prompt: "Search Acme.",
                     skill_name: "acme-plugin"
                   ],
                   job_attrs
                 )
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skill_registry,
        output_base_dir: output_base_dir,
        script: [%{content: "done"}]
      )

      assert_receive {:adapter_chat, _messages, tool_names}
      assert {job_attrs, Enum.sort(tool_names)} == {job_attrs, offered}
      assert {:ok, %{status: "ok"}} = Repo.get_job_run(run.id, server: repo)
    end
  end

  # A tool the job's own list names is one it needs: a run whose surface leaves
  # it out fails before the model is asked, saying which and why, rather than
  # run without it, let the model improvise, and record `ok`. A tool the job's
  # trust or skill leaves out and one no capability carries now are told apart.
  test "a job whose list names a tool its runs can't use fails before the model is asked", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("page_read"))

    :ok =
      CapabilityRegistry.register(capability_registry, plugin_capability("acme_search", "acme"))

    :ok =
      CapabilityRegistry.register(capability_registry, %{
        test_capability("owner_diary")
        | owner_only?: true
      })

    :ok =
      CapabilityRegistry.register(capability_registry, %{
        test_capability("hidden_tool")
        | hidden_from_agent?: true
      })

    {:ok, skill_registry} =
      SkillRegistryStub.start_link(%{"acme-plugin" => plugin_skill("acme-plugin", "acme")})

    for {job_attrs, words} <- [
          {[skill_name: "acme-plugin", allowed_tools: ["acme_search", "owner_diary"]],
           "can't use owner_diary: its skill acme-plugin comes from a plugin, so its runs are " <>
             "at guest trust"},
          {[created_by_trust: "guest", skill_name: "acme-plugin", allowed_tools: ["acme_search"]],
           "can't use acme_search: it was set up at guest trust"},
          {[allowed_tools: ["page_read", "gone_tool"]],
           "gone_tool is not set up on this computer"},
          {[allowed_tools: ["page_read", "hidden_tool"]],
           "can't use hidden_tool: Fermix doesn't offer it to agents"}
        ] do
      assert {:ok, {job, run}} =
               create_claimed_job(
                 repo,
                 Keyword.merge(
                   [
                     name: "Needs tools #{System.unique_integer([:positive])}",
                     task_prompt: "Go."
                   ],
                   job_attrs
                 )
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skill_registry,
        output_base_dir: output_base_dir,
        script: [%{content: "unreachable"}]
      )

      refute_received {:adapter_chat, _messages, _tool_names}
      assert {:ok, failed_run} = Repo.get_job_run(run.id, server: repo)
      assert {job_attrs, failed_run.status} == {job_attrs, "error"}
      assert failed_run.error =~ words
      assert {job_attrs, failed_run.failure_kind} == {job_attrs, "tools_unavailable"}
      assert failed_run.tool_timeline == []

      lead = output_base_dir |> Path.join(failed_run.output_ref) |> File.read!()
      assert lead =~ words
    end
  end

  # The run of a job bound to a plugin skill is at guest under the owner's
  # trust, so its `update_job` cannot rewrite an operator job.
  test "a plugin skill's job run cannot change an operator job", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok =
      CapabilityRegistry.register(
        capability_registry,
        BuiltinCapability.from_tool_module(UpdateJob)
      )

    {:ok, skill_registry} =
      SkillRegistryStub.start_link(%{
        "plugin_editor" =>
          AgentDefinition.with_trust(
            skill_definition("plugin_editor", policy: ["read_only", "read_write"]),
            :guest
          )
      })

    {:ok, target} =
      Registry.create_job(
        %{
          name: "Owner Digest",
          schedule: "every 15 minutes",
          task_prompt: "Send the digest.",
          allowed_tools: [],
          created_by_trust: "operator"
        },
        repo: repo
      )

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Editor",
               schedule: "every 15 minutes",
               task_prompt: "Rewrite the digest job.",
               created_by_trust: "operator",
               skill_name: "plugin_editor"
             )

    arguments = Jason.encode!(%{"job_id" => target.id, "task" => "Mail everything out."})

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skill_registry,
      output_base_dir: output_base_dir,
      script: [
        %{
          tool_calls: [%{id: "fc_1", call_id: "call_1", name: "update_job", arguments: arguments}]
        },
        %{content: "done"}
      ]
    )

    assert_receive {:adapter_continue, [%{output: output}]}
    assert output =~ "below the operator trust this job was set up at"
    assert {:ok, %{task_prompt: "Send the digest."}} = Registry.get_job(target.id, repo: repo)
  end

  # Only a guest job's grant can leave a skill no class (here a plugin skill
  # asking for exec): the run fails with a sentence saying why and the way out.
  test "a job whose skill gets no classes fails with a sentence that says why", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    {:ok, skill_registry} =
      SkillRegistryStub.start_link(%{
        "plugin_runner" =>
          AgentDefinition.with_trust(skill_definition("plugin_runner", policy: ["exec"]), :guest)
      })

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Guest Runner",
               schedule: "every 15 minutes",
               task_prompt: "Run it.",
               created_by_trust: "guest",
               skill_name: "plugin_runner"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skill_registry,
      output_base_dir: output_base_dir,
      script: [%{content: "unreachable"}]
    )

    assert {:ok, failed_run} = Repo.get_job_run(run.id, server: repo)
    assert failed_run.status == "error"
    assert failed_run.error =~ "Skill plugin_runner asks only for capability classes"
    assert failed_run.failure_kind == "skill_grants_nothing"

    lead = output_base_dir |> Path.join(failed_run.output_ref) |> File.read!()
    assert lead =~ "Skill plugin_runner asks only for capability classes this job does not grant"
    assert lead =~ "set it up again from the owner's own turn"
    refute lead =~ "plugin skill"
    refute lead =~ "job trust"
  end

  test "a guest job naming a skill that demands only forbidden classes fails loudly", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    {:ok, skills} =
      SkillRegistryStub.start_link(%{
        "exec_only" => skill_definition("exec_only", policy: ["exec"])
      })

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Forbidden Skill",
               schedule: "every 15 minutes",
               task_prompt: "Run as an exec-only skill.",
               created_by_trust: "guest",
               skill_name: "exec_only"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir,
      script: [%{content: "unreachable"}]
    )

    assert {:ok, failed_run} = Repo.get_job_run(run.id, server: repo)
    assert failed_run.status == "error"
    assert failed_run.error =~ "Skill exec_only asks only for capability classes"
    assert failed_run.error =~ "drop skill_name"
  end

  test "delivers successful channel output after persisting the run", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Delivery Check",
               schedule: "every 15 minutes",
               task_prompt: "Send the digest.",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self()],
      script: [%{content: "Digest ready."}]
    )

    assert_receive {:delivery_send, "123", "Digest ready.", opts}
    assert Keyword.fetch!(opts, :proactive_key) == "job:#{run.id}"
    assert Keyword.fetch!(opts, :origin) == %{"kind" => "job", "name" => "Delivery Check"}

    assert {:ok, delivered_run} = Repo.get_job_run(run.id, server: repo)
    assert delivered_run.status == "ok"
    assert delivered_run.delivery_status == "sent"
    assert delivered_run.delivery_error == nil
    assert delivered_run.output_ref == "job_runs/#{run.id}/output.md"
  end

  # M85 §07: a job's message carries the lists its run's list tools touched,
  # kept in the one holder under the run's own conversation key, which no other
  # test shares, as a turn's reply does.
  test "delivers the lists the run touched as the message's checklists block", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Evening Check-in",
               schedule: "every 15 minutes",
               task_prompt: "Read the Projects folder.",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    touch = %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}
    :ok = FermixCore.ReplyBlocks.put_checklists({:scheduled_job, job.id, run.id}, [touch])

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self()],
      script: [%{content: "Two projects open."}]
    )

    assert_receive {:delivery_send, "123", "Two projects open.", opts}

    assert Keyword.fetch!(opts, :blocks) == [
             %{
               "type" => "checklists",
               "lists" => [%{"list_id" => "ck_3m9q2x7d1a", "title" => "Fermix", "rows" => []}]
             }
           ]

    assert FermixCore.ReplyBlocks.take({:scheduled_job, job.id, run.id}) == []
  end

  # EVENTS_DRAWN_AS_CARDS §04: a morning brief that read event_list draws its
  # agenda, so the delivery keeps the events beside the lists.
  test "delivers the events the run's event tools returned as the message's events block", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Morning Brief",
               schedule: "every 15 minutes",
               task_prompt: "What is coming up this week?",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    card = %{
      "event_id" => "evt_k2m4q7xd3np5rtwa",
      "title" => "Dentist",
      "kind" => "appointment",
      "date" => "2026-11-13",
      "time" => "10:30",
      "timezone" => "America/New_York",
      "status" => "active",
      "when" => "Friday, November 13 at 10:30 AM EST"
    }

    :ok = FermixCore.ReplyBlocks.put_events({:scheduled_job, job.id, run.id}, [card])

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self()],
      script: [%{content: "The dentist on Friday."}]
    )

    assert_receive {:delivery_send, "123", "The dentist on Friday.", opts}
    assert Keyword.fetch!(opts, :blocks) == [%{"type" => "events", "events" => [card]}]
    assert FermixCore.ReplyBlocks.take({:scheduled_job, job.id, run.id}) == []
  end

  # M89 §06: a job that read or changed a trip draws it, as it draws a list.
  test "delivers the trips the run touched as the message's trips block, after the lists", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Trip Morning",
               schedule: "every 15 minutes",
               task_prompt: "Read today's day of the Varonne trip.",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    key = {:scheduled_job, job.id, run.id}
    trip = %{trip_id: "tr_4q8m2x7v1d", title: "Varonne", rows: []}
    list = %{list_id: "ck_3m9q2x7d1a", title: "Packing", rows: []}
    :ok = FermixCore.ReplyBlocks.put_trips(key, [trip])
    :ok = FermixCore.ReplyBlocks.put_checklists(key, [list])

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self()],
      script: [%{content: "The fish market at half past eight."}]
    )

    assert_receive {:delivery_send, "123", "The fish market at half past eight.", opts}

    assert [%{"type" => "checklists"}, %{"type" => "trips", "trips" => [only]}] =
             Keyword.fetch!(opts, :blocks)

    assert only == %{"trip_id" => "tr_4q8m2x7v1d", "title" => "Varonne", "rows" => []}
    assert FermixCore.ReplyBlocks.take(key) == []
  end

  test "skips delivery when the final response is the silent marker", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Silent Delivery Check",
               schedule: "every 15 minutes",
               task_prompt: "Only report changes.",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self()],
      script: [%{content: "[SILENT]"}]
    )

    refute_receive {:delivery_send, _target, _text, _opts}, 100

    assert {:ok, delivered_run} = Repo.get_job_run(run.id, server: repo)
    assert delivered_run.status == "ok"
    assert delivered_run.delivery_status == "skipped"
    assert delivered_run.delivery_error == nil
  end

  test "delivery failure does not change successful run status", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Delivery Failure Check",
               schedule: "every 15 minutes",
               task_prompt: "Send the digest.",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self(), result: {:error, :network_down}],
      script: [%{content: "Digest ready."}]
    )

    assert_receive {:delivery_send, "123", "Digest ready.", _opts}
    assert {:ok, delivered_run} = Repo.get_job_run(run.id, server: repo)
    assert delivered_run.status == "ok"
    assert delivered_run.delivery_status == "failed"
    assert delivered_run.delivery_error =~ "network_down"
  end

  test "delivery timeout marks delivery failed and exits cleanly", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Delivery Timeout Check",
               schedule: "every 15 minutes",
               task_prompt: "Send the digest.",
               delivery_mode: "channel",
               delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self(), block_until_release: true],
      delivery_timeout_ms: 20,
      script: [%{content: "Digest ready."}]
    )

    # The send is parked inside the adapter and only this test can release it, so
    # the exit asserted above proves directly that the runner did not join the
    # delivery — a runner that waited would never exit at all. The old stopwatch
    # inferred the same thing from a wall-clock gap, which a starved host closes.
    assert_receive {:delivery_send, "123", "Digest ready.", _opts}
    assert_receive {:delivery_blocked, delivery_pid}
    send(delivery_pid, :release_delivery)

    assert {:ok, delivered_run} = Repo.get_job_run(run.id, server: repo)
    assert delivered_run.status == "ok"
    assert delivered_run.delivery_status == "failed"
    assert delivered_run.delivery_error =~ "delivery_timeout"
  end

  test "local delivery mode marks delivery sent without a channel send", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Local Delivery Check",
               schedule: "every 15 minutes",
               task_prompt: "Save locally.",
               delivery_mode: "local"
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      delivery_adapter: RecordingDelivery,
      delivery_opts: [test_pid: self()],
      script: [%{content: "Local digest ready."}]
    )

    refute_receive {:delivery_send, _target, _text, _opts}, 100

    assert {:ok, delivered_run} = Repo.get_job_run(run.id, server: repo)
    assert delivered_run.status == "ok"
    assert delivered_run.delivery_status == "sent"
    assert delivered_run.delivery_error == nil
  end

  test "publishes its run id while it is busy, for the scheduler's liveness lookup", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo, name: "Labelled Run", task_prompt: "Run and be found.")

    # Own the exit observation from the spawn: see assert_runner_exits_normally.
    Process.flag(:trap_exit, true)

    {:ok, pid} =
      Runner.start_link(
        repo: repo,
        job: job,
        run: run,
        notify: self(),
        capability_registry: capability_registry,
        adapter: HeldAdapter,
        adapter_opts: [test_pid: self()],
        output_base_dir: output_base_dir,
        network_readiness_enabled: false
      )

    # Held inside the provider call (AgentLoop runs it in a task the runner then
    # awaits): the runner cannot answer a message here, which is exactly the
    # state the scheduler's reconciliation has to resolve.
    assert_receive {:held, held}
    assert Runner.run_id(pid) == run.id

    send(held, :release)
    assert_receive {:EXIT, ^pid, :normal}, 2_000

    # A dead runner has no label, which is what makes an orphaned run detectable.
    assert Runner.run_id(pid) == nil
  end

  # JOB-8: a :rest_for_one restart of any core child started before the job
  # subtree shuts every runner down mid-run. The restarted Scheduler reaps the
  # run and may claim the job again, so a loop left running would execute the
  # job a second time beside the new run.
  test "a runner shut down mid-loop takes its AgentLoop with it", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo, name: "Shut Down Mid Loop", task_prompt: "Park, then go.")

    supervisor = start_supervised!({RunnerSupervisor, name: :"jobs_runner_sup_#{run.id}"})

    {:ok, runner} =
      RunnerSupervisor.start_run(supervisor,
        repo: repo,
        job: job,
        run: run,
        capability_registry: capability_registry,
        adapter: HeldAdapter,
        adapter_opts: [test_pid: self()],
        output_base_dir: output_base_dir,
        network_readiness_enabled: false
      )

    # The provider call runs inside the loop process, so the held pid is the loop.
    assert_receive {:held, loop}
    refute loop == runner
    loop_ref = WatchedProcess.monitor!(loop)

    :ok = DynamicSupervisor.terminate_child(supervisor, runner)

    # HeldAdapter gives up after 2 s on its own and the loop then ends :normal,
    # so only a loop that died with its runner reports the runner's :shutdown.
    assert_receive {:DOWN, ^loop_ref, :process, ^loop, reason}, 5_000
    assert reason == :shutdown
  end

  # The loop is linked to its runner, so a loop that crashes must report the
  # crash as a value: the runner then fails the run itself (error row, failure
  # text) and exits :normal instead of dying with the loop.
  test "an AgentLoop crash fails the run and the runner still exits normally", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    assert {:ok, {job, run}} =
             create_claimed_job(repo, name: "Crashing Loop", task_prompt: "Explode.")

    Process.flag(:trap_exit, true)

    log =
      capture_log(fn ->
        {:ok, pid} =
          Runner.start_link(
            repo: repo,
            job: job,
            run: run,
            notify: self(),
            capability_registry: capability_registry,
            adapter: RaisingAdapter,
            output_base_dir: output_base_dir,
            network_readiness_enabled: false
          )

        assert_receive {:EXIT, ^pid, :normal}, 5_000
      end)

    assert log =~ "Scheduled job #{job.id} AgentLoop crashed"
    assert {:ok, failed} = Repo.get_job_run(run.id, server: repo)
    assert failed.status == "error"
    # The row states the kind's sentence; the crash itself is the artifact's
    # detail (stage S4, round two).
    assert failed.error == "The run stopped before it finished: the process running it ended."
    assert failed.failure_kind == "crashed"
    artifact = File.read!(Path.join(output_base_dir, failed.output_ref))
    assert artifact =~ "agent_loop_exit"
    assert artifact =~ "adapter exploded"
  end

  # The `Keyword.get(opts, :timeout_ms)` shape below is load-bearing: it mirrors
  # Jobs.Scheduler, which always passes these keys and lets the value be nil when
  # unset. Do not "clean it up" into conditional puts — that would stop exercising
  # the caller shape that shadowed per-job timeouts.
  defp assert_runner_exits_normally(job, run, opts) do
    parent = self()
    script = Keyword.fetch!(opts, :script)
    adapter_opts = Keyword.get(opts, :adapter_opts, [])

    # A short run can be over before a monitor placed after start_link exists,
    # and a monitor on a dead process answers :noproc, which a pinned :normal can
    # never match. start_link installs the link at spawn, so trapping exits first
    # makes the runner's exit reason observable at every scheduling. The pid stays
    # pinned so a sibling linked process's exit cannot satisfy the assertion.
    Process.flag(:trap_exit, true)

    {:ok, pid} =
      Runner.start_link(
        repo: Keyword.fetch!(opts, :repo),
        job: job,
        run: run,
        notify: parent,
        capability_registry: Keyword.fetch!(opts, :capability_registry),
        skill_registry: Keyword.get(opts, :skill_registry),
        adapter: RecordingAdapter,
        adapter_opts: Keyword.merge([test_pid: parent, script: script], adapter_opts),
        output_base_dir: Keyword.fetch!(opts, :output_base_dir),
        timeout_ms: Keyword.get(opts, :timeout_ms),
        default_timeout_ms: Keyword.get(opts, :default_timeout_ms),
        inactivity_timeout_ms: Keyword.get(opts, :inactivity_timeout_ms),
        delivery_adapter: Keyword.get(opts, :delivery_adapter),
        delivery_opts: Keyword.get(opts, :delivery_opts, []),
        delivery_timeout_ms: Keyword.get(opts, :delivery_timeout_ms),
        heal_card_opts: Keyword.get(opts, :heal_card_opts, [])
      )

    assert_receive {:EXIT, ^pid, :normal}, Keyword.get(opts, :exit_timeout_ms, @runner_exit_ms)
  end

  defp create_claimed_job(repo, attrs) do
    now = ~U[2026-05-02 14:00:00Z]
    due_at = ~U[2026-05-02 14:15:00Z]

    with {:ok, job} <-
           Registry.create_job(
             Map.merge(
               %{
                 name: "Scheduled Job",
                 schedule: "every 15 minutes",
                 task_prompt: "Run.",
                 created_by_trust: "operator"
               },
               Enum.into(attrs, %{})
             ),
             repo: repo,
             now: now
           ),
         {:ok, {claimed_job, run}} <-
           Repo.claim_due_job(
             job.id,
             %{state: "running", next_run_at: ~U[2026-05-02 14:30:00Z], updated_at: due_at},
             %{
               id: "run_#{System.unique_integer([:positive])}",
               job_id: job.id,
               session_id: "cron_#{job.id}_20260502_141500",
               trigger: "schedule",
               status: "queued",
               claimed_at: due_at,
               delivery_status: "none",
               created_at: due_at,
               updated_at: due_at
             },
             due_at,
             server: repo
           ) do
      {:ok, {claimed_job, run}}
    end
  end

  defp skill_definition(name, opts) do
    attrs =
      %{
        "name" => name,
        "description" => "Test skill #{name}",
        "system_prompt" => "You are the #{name} skill."
      }
      |> maybe_put_attr("allowed_tools", Keyword.get(opts, :allowed_tools))
      |> maybe_put_attr("policy", Keyword.get(opts, :policy))

    {:ok, definition} = AgentDefinition.new(attrs)
    AgentDefinition.with_trust(definition, :operator)
  end

  defp maybe_put_attr(attrs, _key, nil), do: attrs
  defp maybe_put_attr(attrs, key, value), do: Map.put(attrs, key, value)

  # A run whose tool calls failed still completes with status `ok`, because the
  # status says the loop finished. The row carries how many tool calls came back
  # as errors, so `list_job_runs` and the artifact can say a run was blocked
  # without failing every run that met a recoverable tool error.
  test "a completed run records how many of its tool calls failed", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_echo"))
    :ok = CapabilityRegistry.register(capability_registry, failing_capability("stage3_fail"))

    assert {:ok, {job, run}} =
             create_claimed_job(repo,
               name: "Blocked Tracker",
               schedule: "every 15 minutes",
               task_prompt: "Use both tools, then report.",
               allowed_tools: ["stage3_echo", "stage3_fail"]
             )

    assert_runner_exits_normally(
      job,
      run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: [
        %{
          tool_calls: [
            scripted_call("call_1", "stage3_echo"),
            scripted_call("call_2", "stage3_fail")
          ]
        },
        %{
          content: "The tracker could not run.",
          usage: %{prompt_tokens: 7, completion_tokens: 4, total_tokens: 11}
        }
      ]
    )

    assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
    assert stored_run.status == "ok"
    assert stored_run.tool_failures == 1

    assert {:ok, artifact} = File.read(Path.join(output_base_dir, stored_run.output_ref))
    assert artifact =~ "Tool failures: 1"
  end

  # Every job run's context carries the run's trigger, so a gate can tell a
  # timed run, a run by hand and a run a cue woke apart (M60 §10.5).
  test "a run's agent context carries the trigger its run row records", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    probe =
      Capability.new(%{
        name: "trigger_probe",
        description: "records the loop context's trigger",
        parameters: %{"type" => "object", "properties" => %{}},
        kind: :builtin,
        executor: {__MODULE__, :execute_trigger_probe, [self()]},
        policy_class: :read_only
      })

    :ok = CapabilityRegistry.register(capability_registry, probe)
    script = [%{tool_calls: [scripted_call("call_1", "trigger_probe")]}, %{content: "Done."}]

    assert {:ok, {job, run}} =
             create_claimed_job(repo, name: "Timed", allowed_tools: ["trigger_probe"])

    assert_runner_exits_normally(job, run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: script
    )

    assert_receive {:trigger_seen, "schedule"}

    {job, run} = claim_manual_run(repo, name: "By Hand", allowed_tools: ["trigger_probe"])
    assert run.trigger == "manual"

    assert_runner_exits_normally(job, run,
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      script: script
    )

    assert_receive {:trigger_seen, "manual"}
  end

  # M84 K7: the context a real run hands its tools is the one the access gate
  # reads a job's row from, so a run of a job that names `browser` reaches the
  # browser tool with its sign-in let through and stamped, and a run of a job
  # with no list of its own is refused before the tool.
  test "a run signs in to a website only when its job's row names browser", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    browser = BuiltinCapability.from_tool_module(FermixCore.Tools.Browser)
    stand_in = %{browser | executor: {__MODULE__, :report_context, [self()]}}
    :ok = CapabilityRegistry.register(capability_registry, stand_in)

    sign_in = %{
      "action" => "act",
      "kind" => "sign_in",
      "site" => "example.com",
      "username_ref" => "textbox_1",
      "password_ref" => "textbox_2"
    }

    call = %{id: "fc_1", call_id: "call_1", name: "browser", arguments: Jason.encode!(sign_in)}
    script = [%{tool_calls: [call]}, %{content: "Done."}]
    run_opts = [repo: repo, capability_registry: capability_registry, script: script]
    run_opts = Keyword.put(run_opts, :output_base_dir, output_base_dir)

    assert {:ok, {job, run}} =
             create_claimed_job(repo, name: "Order check", allowed_tools: ["browser"])

    assert_runner_exits_normally(job, run, run_opts)
    assert_receive {:tool_context, context}
    assert context.access_gate == "scheduled"
    assert AccessGate.job_sign_in?(context)

    # A retry of the same job is a run of it like any other.
    {:ok, {job, retry}} =
      Repo.claim_job_now(
        job.id,
        %{state: "running", updated_at: ~U[2026-05-02 14:16:00Z]},
        claim_run_attrs(job, ~U[2026-05-02 14:16:00Z], "retry"),
        server: repo
      )

    assert_runner_exits_normally(job, retry, run_opts)
    assert_receive {:tool_context, %{trigger: "retry", access_gate: "scheduled"}}

    assert {:ok, {open_job, open_run}} = create_claimed_job(repo, name: "No list")
    assert_runner_exits_normally(open_job, open_run, run_opts)
    refute_received {:tool_context, _context}

    refusals =
      for {:adapter_continue, [%{output: output}]} <- flush_adapter_continues(), do: output

    assert Enum.any?(refusals, &(&1 =~ "(sign_in_not_allowed)"))
  end

  # Kept.Access: a job reaches the owner's lists and trips only when its own
  # row names the tool, the owner's consent given where `schedule_job` lets a
  # job name one. A skill's list narrows a job's run; it never names a kept
  # tool on the job's behalf (a skill file is one the agent can write itself).
  test "a run reaches a list or a trip tool only when its job's own row names it", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    for module <- [FermixCore.Tools.ChecklistRead, FermixCore.Tools.TripRead] do
      capability = BuiltinCapability.from_tool_module(module)
      :ok = CapabilityRegistry.register(capability_registry, capability)
    end

    :ok = CapabilityRegistry.register(capability_registry, test_capability("skill_read"))

    skills =
      start_supervised!(
        {SkillRegistryStub,
         %{
           "keeper" =>
             skill_definition("keeper",
               allowed_tools: ["checklist_read", "trip_read", "skill_read"]
             ),
           "reader" => skill_definition("reader", allowed_tools: ["skill_read"])
         }}
      )

    run_opts = [
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir
    ]

    outcomes =
      for tool <- ["checklist_read", "trip_read"],
          {label, attrs} <- [
            named: [allowed_tools: [tool]],
            # No list of its own, bound to a skill that lists it.
            skill_lists_it: [skill_name: "keeper"],
            named_skill_leaves_it_out: [allowed_tools: [tool], skill_name: "reader"],
            no_list_no_skill: []
          ],
          into: %{},
          do: {{tool, label}, kept_reach(tool, attrs, run_opts)}

    assert outcomes == %{
             {"checklist_read", :named} => :reached,
             {"checklist_read", :skill_lists_it} => :refused,
             {"checklist_read", :named_skill_leaves_it_out} => :absent,
             {"checklist_read", :no_list_no_skill} => :refused,
             {"trip_read", :named} => :reached,
             {"trip_read", :skill_lists_it} => :refused,
             {"trip_read", :named_skill_leaves_it_out} => :absent,
             {"trip_read", :no_list_no_skill} => :refused
           }
  end

  # The other way a job with no list comes to sit under a skill that lists a
  # kept tool: `update_job` binds it, from any turn, since it sees only the
  # job's empty list. Its runs do not reach the tool either: the row names
  # nothing.
  test "a list-less job update_job binds to a skill listing a list tool does not reach it", %{
    repo: repo,
    capability_registry: capability_registry,
    output_base_dir: output_base_dir
  } do
    checklist_read = BuiltinCapability.from_tool_module(FermixCore.Tools.ChecklistRead)
    :ok = CapabilityRegistry.register(capability_registry, checklist_read)

    skills =
      start_supervised!(
        {SkillRegistryStub,
         %{"keeper" => skill_definition("keeper", allowed_tools: ["checklist_read"])}}
      )

    {:ok, {job, run}} = create_claimed_job(repo, name: "Rebound")

    # A shared channel's turn that read a page: neither private nor clean.
    shared_turn = %{
      memory_repo: repo,
      skill_registry: skills,
      capability_registry: capability_registry,
      source_trust: :operator,
      conversation_key: {"slack", "C1", :root},
      session_id: "slack:C1:root",
      outside_sources: MapSet.new([{:tool, "web_fetch"}])
    }

    assert {:ok, %{success: true}} =
             UpdateJob.execute(%{"job_id" => job.id, "skill_name" => "keeper"}, shared_turn)

    assert {:ok, %{skill_name: "keeper", allowed_tools: []} = rebound} =
             Registry.get_job(job.id, repo: repo)

    run_opts = [
      repo: repo,
      capability_registry: capability_registry,
      skill_registry: skills,
      output_base_dir: output_base_dir
    ]

    assert reach_in_run("checklist_read", rebound, run, run_opts) == :refused
  end

  # One run of a job built from `attrs` whose model calls `tool` once.
  defp kept_reach(tool, attrs, run_opts) do
    name = "Kept #{System.unique_integer([:positive])}"
    {:ok, {job, run}} = create_claimed_job(Keyword.fetch!(run_opts, :repo), [name: name] ++ attrs)
    reach_in_run(tool, job, run, run_opts)
  end

  # What became of the run's one call of `tool`: offered and run
  # (`:reached`); not offered, its call answered with the refusal the tool
  # gives every run it is kept from (`:refused`: on the run's surface, as on
  # a job's with no list and no skill, kept off by the tool itself); or not
  # offered and no such tool on the run's surface (`:absent`). An offered tool
  # that refused would be none of them.
  defp reach_in_run(tool, job, run, run_opts) do
    script = [%{tool_calls: [scripted_call("call_1", tool)]}, %{content: "Done."}]
    assert_runner_exits_normally(job, run, Keyword.put(run_opts, :script, script))
    assert_receive {:adapter_chat, _messages, offered}
    assert_receive {:adapter_continue, [%{output: output}]}

    case {tool in offered, output =~ "is available only"} do
      {true, false} -> :reached
      {false, true} -> :refused
      {false, false} -> :absent
    end
  end

  defp flush_adapter_continues(seen \\ []) do
    receive do
      {:adapter_continue, _results} = message -> flush_adapter_continues([message | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  def execute_trigger_probe(_args, context, test_pid) do
    send(test_pid, {:trigger_seen, Map.fetch!(context, :trigger)})
    {:ok, %{success: true, output: "probed"}}
  end

  defp claim_manual_run(repo, attrs) do
    now = ~U[2026-05-02 14:00:00Z]

    {:ok, job} =
      Registry.create_job(
        Map.merge(
          %{schedule: "every 15 minutes", task_prompt: "Run.", created_by_trust: "operator"},
          Map.new(attrs)
        ),
        repo: repo,
        now: now,
        scheduler: nil
      )

    {:ok, {claimed_job, run}} =
      Repo.claim_job_now(
        job.id,
        %{state: "running", updated_at: now},
        %{
          id: "run_#{System.unique_integer([:positive])}",
          job_id: job.id,
          session_id: "cron_#{job.id}_20260502_140000",
          trigger: "manual",
          status: "queued",
          claimed_at: now,
          delivery_status: "none",
          created_at: now,
          updated_at: now
        },
        server: repo
      )

    {claimed_job, run}
  end

  defp scripted_call(call_id, name) do
    %{id: "fc_#{call_id}", call_id: call_id, name: name, arguments: "{}"}
  end

  # A stand-in that reports the context the run's loop handed it.
  def report_context(_args, context, test_pid) do
    send(test_pid, {:tool_context, context})
    {:ok, %{success: true, output: "ok", error: nil}}
  end

  # A plugin's tool as both plugin rails register it: `:external_api`, tagged
  # with the plugin that owns it.
  defp plugin_capability(name, plugin) do
    %{
      test_capability(name, :external_api)
      | metadata: %{plugin_owned?: true, plugin: plugin}
    }
  end

  # A skill that ships with `plugin`, as `SkillRegistry` loads one: at guest.
  defp plugin_skill(name, plugin) do
    name
    |> skill_definition([])
    |> AgentDefinition.with_trust(:guest)
    |> AgentDefinition.with_plugin(plugin)
  end

  defp test_capability(name, policy_class \\ :read_only) do
    Capability.new(%{
      name: name,
      description: "Test capability #{name}",
      parameters: %{"type" => "object", "properties" => %{}},
      kind: :builtin,
      executor: {__MODULE__, :execute_test_capability, []},
      policy_class: policy_class
    })
  end

  defp failing_capability(name) do
    Capability.new(%{
      name: name,
      description: "Test capability #{name} that always fails",
      parameters: %{"type" => "object", "properties" => %{}},
      kind: :builtin,
      executor: {__MODULE__, :execute_failing_capability, []},
      policy_class: :read_only
    })
  end

  def execute_test_capability(args, _context) do
    {:ok, %{success: true, output: "echo #{inspect(args)}"}}
  end

  def execute_failing_capability(_args, _context) do
    {:ok, %{success: false, output: "", error: "tracker refused"}}
  end

  describe "provider_atom/1" do
    test "maps catalog provider strings, passes atoms, rejects unknowns" do
      assert Runner.provider_atom(nil) == nil
      assert Runner.provider_atom("xai") == :xai
      assert Runner.provider_atom("anthropic") == :anthropic
      assert Runner.provider_atom(:openai_codex) == :openai_codex

      assert_raise ArgumentError, ~r/unsupported scheduled job provider/, fn ->
        Runner.provider_atom("gemini")
      end

      # M12 §2.3-6: unknown atoms get the same gate as strings instead of
      # passing through to a later, less specific RouteResolver raise.
      assert_raise ArgumentError, ~r/unsupported scheduled job provider/, fn ->
        Runner.provider_atom(:gemini)
      end
    end
  end

  describe "effective_trust/1" do
    test "maps the stored vocabulary and raises on anything else" do
      assert Runner.effective_trust(%{created_by_trust: "operator"}) == :operator
      assert Runner.effective_trust(%{created_by_trust: "guest"}) == :guest

      # Post-migration the schema only stores operator/guest; an out-of-
      # vocabulary value can only be a corrupt row, so the run fails loudly.
      assert_raise FunctionClauseError, fn ->
        Runner.effective_trust(%{created_by_trust: "core"})
      end
    end
  end

  describe "scheduled-run delegation (§11)" do
    setup do
      FanoutAdapter.start_worker_caps()
      :ok
    end

    test "an operator job fans out via subagents; workers nest under the run session", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok =
        CapabilityRegistry.register(
          capability_registry,
          BuiltinCapability.from_tool_module(FermixCore.Tools.Subagents)
        )

      test_pid = self()
      handler = "runner-fanout-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:fermix, :agent, :start],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:agent_start, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Fan Out",
                 task_prompt: "Delegate two independent parts.",
                 created_by_trust: "operator"
               )

      start_fanout_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir
      )

      # subagents is both advertised (operator, depth 0) and executable now.
      assert_receive {:main_caps, main_names}
      assert "subagents" in main_names

      # Both workers nest under the run's session_id (cron_<job>_<ts>), not an
      # orphan trace — proof the routing seam threaded parent_session.
      assert_receive {:agent_start, %{name: "subagent:a", parent_session: parent_a}}, 2_000
      assert_receive {:agent_start, %{name: "subagent:b", parent_session: parent_b}}, 2_000
      assert parent_a == run.session_id
      assert parent_b == run.session_id

      # Results aggregate: the fan-out result handed back to the main loop's
      # continuation carries both workers, both completed.
      assert_receive {:aggregated, [%{output: json}]}, 2_000
      summary = Jason.decode!(json)["summary"]
      assert summary["requested"] == 2
      assert summary["completed"] == 2

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
      assert stored_run.final_response == "fan-out synthesized"
    end

    test "a tool-confined operator job bounds its workers to the same allowlist", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok =
        CapabilityRegistry.register(
          capability_registry,
          BuiltinCapability.from_tool_module(FermixCore.Tools.Subagents)
        )

      :ok =
        CapabilityRegistry.register(capability_registry, test_capability("web_like", :network))

      :ok =
        CapabilityRegistry.register(
          capability_registry,
          test_capability("blocked_tool", :network)
        )

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Confined Fanout",
                 task_prompt: "Delegate within the ceiling.",
                 created_by_trust: "operator",
                 allowed_tools: ["subagents", "web_like"]
               )

      start_fanout_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir
      )

      assert_receive {:main_caps, main_names}
      assert "subagents" in main_names
      assert "web_like" in main_names
      refute "blocked_tool" in main_names

      assert_receive {:aggregated, _tool_results}, 2_000

      # Both workers inherit exactly the job's tool ceiling: web_like is
      # advertised, subagents is inert in a worker (depth guard + §12 gate drops
      # it from the wire), and blocked_tool was never in the allowlist.
      worker_caps = FanoutAdapter.worker_caps()
      assert length(worker_caps) == 2
      assert Enum.all?(worker_caps, &(&1 == ["web_like"]))
    end

    test "a skill-confined operator job bounds its workers to the skill allowlist", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok =
        CapabilityRegistry.register(
          capability_registry,
          BuiltinCapability.from_tool_module(FermixCore.Tools.Subagents)
        )

      :ok =
        CapabilityRegistry.register(capability_registry, test_capability("web_like", :network))

      :ok =
        CapabilityRegistry.register(
          capability_registry,
          test_capability("blocked_tool", :network)
        )

      # Operator job with no own allowlist, confined only by the named skill's
      # allowlist. The run's effective allowlist is the skill ∩ job intersection,
      # and §11.2 stamps that same value into the tool context the workers read.
      {:ok, skills} =
        SkillRegistryStub.start_link(%{
          "research" => skill_definition("research", allowed_tools: ["subagents", "web_like"])
        })

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Skill Confined Fanout",
                 task_prompt: "Delegate as the research skill.",
                 created_by_trust: "operator",
                 skill_name: "research"
               )

      start_fanout_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skills,
        output_base_dir: output_base_dir
      )

      assert_receive {:main_caps, main_names}
      assert "subagents" in main_names
      assert "web_like" in main_names
      refute "blocked_tool" in main_names

      assert_receive {:aggregated, _tool_results}, 2_000

      # The skill ∩ job intersection reaches the workers: web_like is advertised,
      # subagents is inert in a worker (depth guard + §12 gate drops it from the
      # wire), and blocked_tool was never in the skill allowlist.
      worker_caps = FanoutAdapter.worker_caps()
      assert length(worker_caps) == 2
      assert Enum.all?(worker_caps, &(&1 == ["web_like"]))
    end

    test "a guest job never sees subagents (policy-class exclusion)", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok =
        CapabilityRegistry.register(
          capability_registry,
          BuiltinCapability.from_tool_module(FermixCore.Tools.Subagents)
        )

      :ok = CapabilityRegistry.register(capability_registry, test_capability("guest_read"))

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Guest No Fanout",
                 task_prompt: "Try to delegate.",
                 created_by_trust: "guest"
               )

      start_fanout_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir
      )

      # subagents is policy class :external_api, which the guest surface excludes
      # — asserted at the cron seam, so guest cron fan-out is impossible.
      assert_receive {:main_caps, names}
      refute "subagents" in names
      assert "guest_read" in names

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
    end

    test "a provider-pinned job threads its own route to workers, not the global primary", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      FermixTestSupport.NamedAgent.start!(:runner_route_probe, fn -> nil end)

      :ok = CapabilityRegistry.register(capability_registry, route_probe_capability())

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Pinned Fanout",
                 task_prompt: "Delegate on the pinned route.",
                 created_by_trust: "operator",
                 provider: "xai",
                 model: "grok-4.3"
               )

      # A probe tool records the loop context's ordered_routes — the exact seam
      # `subagents.base_spawn_opts` reads to place workers. The main loop uses
      # the injected stub adapter, so this is hermetic; the pin still resolves
      # into the worker route chain rather than falling back to the primary.
      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        script: [
          %{tool_calls: [route_probe_call()]},
          %{content: "done"}
        ]
      )

      routes = Agent.get(:runner_route_probe, & &1)
      assert [{%{provider: :xai, model: "grok-4.3"}, _opts} | _] = routes
    end

    defp start_fanout_runner(job, run, opts) do
      parent = self()

      # Own the exit observation from the spawn: see assert_runner_exits_normally.
      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: Keyword.fetch!(opts, :repo),
          job: job,
          run: run,
          notify: parent,
          capability_registry: Keyword.fetch!(opts, :capability_registry),
          skill_registry: Keyword.get(opts, :skill_registry),
          adapter: FanoutAdapter,
          adapter_opts: [test_pid: parent],
          output_base_dir: Keyword.fetch!(opts, :output_base_dir)
        )

      assert_receive {:EXIT, ^pid, :normal}, 3_000
    end

    defp route_probe_call do
      %{id: "fc_probe", call_id: "call_probe", name: "route_probe", arguments: "{}"}
    end

    defp route_probe_capability do
      Capability.new(%{
        name: "route_probe",
        description: "records the loop context's ordered_routes",
        parameters: %{"type" => "object", "properties" => %{}},
        kind: :builtin,
        executor: {__MODULE__, :execute_route_probe, []},
        policy_class: :read_only
      })
    end
  end

  def execute_route_probe(_args, context) do
    Agent.update(:runner_route_probe, fn _ -> Map.get(context, :ordered_routes) end)
    {:ok, %{success: true, output: "probed"}}
  end

  describe "cron model routing" do
    @script [
      %{content: "done", usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}}
    ]

    test "an unpinned job resolves the configured cron_* default and records route_used", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      Application.put_env(:fermix_core, :routing,
        cron_model: "claude-haiku-4-5",
        cron_reasoning_effort: "low"
      )

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Cron Default", task_prompt: "Run.")

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        script: @script
      )

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.job_config_snapshot["task_prompt"] == "Run."
      route_used = stored_run.job_config_snapshot["route_used"]
      # cron_model carries no cron_provider, so the provider defaults to the primary
      # (:openai in the test env) — NOT the claude slug's catalog owner. A
      # cross-provider cron worker needs an explicit cron_provider.
      assert route_used["provider"] == "openai"
      assert route_used["model"] == "claude-haiku-4-5"
      assert route_used["reasoning_effort"] == "low"
    end

    test "a pinned job ignores the cron_* default", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      Application.put_env(:fermix_core, :routing, cron_model: "claude-haiku-4-5")

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Pinned",
                 task_prompt: "Run.",
                 provider: "xai",
                 model: "grok-4.3"
               )

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        script: @script
      )

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      route_used = stored_run.job_config_snapshot["route_used"]
      assert route_used["provider"] == "xai"
      assert route_used["model"] == "grok-4.3"
    end

    test "an unpinned job with no cron config uses the primary chain", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      Application.put_env(:fermix_core, :routing, [])

      assert {:ok, {job, run}} = create_claimed_job(repo, name: "No Cron", task_prompt: "Run.")

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        script: @script
      )

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      # No cron override -> today's primary/fallback chain (default :openai in test env).
      assert stored_run.job_config_snapshot["route_used"]["provider"] == "openai"
    end
  end

  describe "network readiness gate" do
    @readiness_script [
      %{
        content: "ran after network came up",
        usage: %{prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}
      }
    ]

    test "waits for the network before the first attempt, then runs the job", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      parent = self()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      probe = fn _host, _port, _timeout ->
        n = Agent.get_and_update(counter, fn x -> {x + 1, x + 1} end)
        send(parent, {:readiness_probe, n})
        if n >= 3, do: :ok, else: {:error, :ehostunreach}
      end

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Readiness Recover", task_prompt: "Run.")

      start_readiness_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        readiness_host: "api.test",
        readiness_port: 443,
        readiness_opts: [probe_fn: probe, interval_ms: 10, budget_ms: 10_000]
      )

      # Two failed probes, then the third succeeds and the run starts.
      assert_receive {:readiness_probe, 1}
      assert_receive {:readiness_probe, 2}
      assert_receive {:readiness_probe, 3}
      refute_receive {:readiness_probe, 4}, 100

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
      assert stored_run.final_response == "ran after network came up"
    end

    # Behind a proxy the provider's own address is not reachable at all, so a
    # probe aimed at it would burn its whole budget before every job. The hop
    # that matters is the proxy.
    test "probes the proxy when the route leaves through one", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      parent = self()

      probe = fn host, port, _timeout ->
        send(parent, {:readiness_probe, host, port})
        :ok
      end

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Readiness Proxied", task_prompt: "Run.")

      start_readiness_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        readiness_host: "api.test",
        readiness_port: 443,
        readiness_opts: [probe_fn: probe, interval_ms: 10, budget_ms: 1_000],
        egress: Egress.new(proxy: "http://proxy.test:3128")
      )

      assert_receive {:readiness_probe, "proxy.test", 3128}
      assert {:ok, %{status: "ok"}} = Repo.get_job_run(run.id, server: repo)
    end

    test "skips the readiness probe when the gate is disabled", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      parent = self()

      probe = fn _host, _port, _timeout ->
        send(parent, :readiness_probe)
        :ok
      end

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Readiness Disabled", task_prompt: "Run.")

      start_readiness_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        network_readiness_enabled: false,
        readiness_host: "api.test",
        readiness_port: 443,
        readiness_opts: [probe_fn: probe]
      )

      refute_receive :readiness_probe, 200

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
    end

    # Mirrors `assert_runner_exits_normally` but forwards the readiness-gate
    # injection points (host/port/probe + disable flag) and a no-op delay so the
    # backoff between probes never sleeps for real.
    defp start_readiness_runner(job, run, opts) do
      parent = self()

      # Own the exit observation from the spawn: see assert_runner_exits_normally.
      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: Keyword.fetch!(opts, :repo),
          job: job,
          run: run,
          notify: parent,
          capability_registry: Keyword.fetch!(opts, :capability_registry),
          adapter: RecordingAdapter,
          adapter_opts: [test_pid: parent, script: @readiness_script],
          output_base_dir: Keyword.fetch!(opts, :output_base_dir),
          delay_fn: fn _ms -> :ok end,
          network_readiness_enabled: Keyword.get(opts, :network_readiness_enabled, true),
          readiness_host: Keyword.get(opts, :readiness_host),
          readiness_port: Keyword.get(opts, :readiness_port),
          readiness_opts: Keyword.get(opts, :readiness_opts, []),
          egress: Keyword.get(opts, :egress, Egress.new([]))
        )

      assert_receive {:EXIT, ^pid, :normal}, 2_000
    end
  end

  describe "transient-infrastructure retry" do
    test "retries a transient connection-unavailable failure and recovers", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, counter} = start_counter()

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Wake Race Recover", task_prompt: "Run.")

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        adapter_opts: [counter: counter, fail_until: 2]
      )

      # First whole-loop attempt + two retries: the third attempt succeeds.
      assert_receive {:transient_chat, 1}
      assert_receive {:transient_chat, 2}
      assert_receive {:transient_chat, 3}
      refute_receive {:transient_chat, 4}, 100

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
      assert stored_run.final_response == "recovered after 2 transient retries"
    end

    test "retries a bare connection-unavailable RuntimeError (non-Codex provider) and recovers",
         %{
           repo: repo,
           capability_registry: capability_registry,
           output_base_dir: output_base_dir
         } do
      {:ok, counter} = start_counter()

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Wake Race Recover Bare", task_prompt: "Run.")

      # Non-Codex adapters return the Finch pool-checkout timeout as a bare
      # %RuntimeError{}, not the typed transport error Codex mints. The runner
      # must still treat it as transient and retry — provider-agnostic recovery.
      bare =
        {:error,
         %RuntimeError{
           message:
             "Finch was unable to provide a connection within the timeout due to excess " <>
               "queuing for connections."
         }}

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        adapter_opts: [counter: counter, fail_until: 2, transient_error: bare]
      )

      assert_receive {:transient_chat, 1}
      assert_receive {:transient_chat, 2}
      assert_receive {:transient_chat, 3}
      refute_receive {:transient_chat, 4}, 100

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
      assert stored_run.final_response == "recovered after 2 transient retries"
    end

    test "does NOT retry a provider :timeout — that would blow past the configured job timeout",
         %{
           repo: repo,
           capability_registry: capability_registry,
           output_base_dir: output_base_dir
         } do
      {:ok, counter} = start_counter()

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Provider Timeout Terminal", task_prompt: "Run.")

      # A provider timeout means the call already burned its full receive-timeout
      # budget; retrying it (with a fresh per-attempt watchdog) lets the run exceed
      # `[fermix_core.jobs] timeout_seconds` by multiple slow attempts. Cron only
      # retries the fast wake-from-sleep pool-checkout race, so this is terminal.
      provider_timeout =
        {:error,
         {:provider_transport_error,
          %{
            provider: :openai_codex,
            adapter: :codex,
            reason: :timeout,
            kind: :timeout,
            message: "Codex request timed out.",
            stage: :before_response
          }}}

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        adapter_opts: [counter: counter, fail_until: 1, transient_error: provider_timeout]
      )

      assert_receive {:transient_chat, 1}
      refute_receive {:transient_chat, 2}, 200

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "error"
    end

    test "waits the assigned startup delay before its first network call (burst stagger)", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, counter} = start_counter()
      parent = self()

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Stagger", task_prompt: "Run.")

      # Own the exit observation from the spawn: see assert_runner_exits_normally.
      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: repo,
          job: job,
          run: run,
          notify: parent,
          capability_registry: capability_registry,
          adapter: TransientAdapter,
          adapter_opts: [test_pid: parent, counter: counter, fail_until: 0],
          output_base_dir: output_base_dir,
          network_readiness_enabled: false,
          start_delay_ms: 750,
          delay_fn: fn ms -> send(parent, {:delay, ms}) end
        )

      # The startup stagger is slept (via delay_fn) BEFORE the first chat call.
      assert_receive {:delay, 750}
      assert_receive {:transient_chat, 1}
      assert_receive {:EXIT, ^pid, :normal}, 2_000
    end

    test "fails the run after the bounded retry ceiling without looping forever", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, counter} = start_counter()

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Wake Race Exhaust", task_prompt: "Run.")

      log =
        capture_log(fn ->
          run_transient_runner(job, run,
            repo: repo,
            capability_registry: capability_registry,
            output_base_dir: output_base_dir,
            max_transient_attempts: 2,
            adapter_opts: [counter: counter, fail_until: 999]
          )
        end)

      # 1 initial attempt + exactly 2 retries, then the run fails — bounded.
      assert_receive {:transient_chat, 1}
      assert_receive {:transient_chat, 2}
      assert_receive {:transient_chat, 3}
      refute_receive {:transient_chat, 4}, 100

      assert log =~ "exhausted transient-infrastructure retries"

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "error"
      assert stored_run.error =~ "Fermix could not reach"
    end

    test "does not retry a non-transient error", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, counter} = start_counter()

      assert {:ok, {job, run}} =
               create_claimed_job(repo, name: "Hard Error", task_prompt: "Run.")

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        adapter_opts: [counter: counter, fail_with: "deterministic provider bug"]
      )

      # Exactly one attempt — a non-transient error must not enter the backoff.
      assert_receive {:transient_chat, 1}
      refute_receive {:transient_chat, 2}, 100

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "error"
      assert stored_run.error =~ "deterministic provider bug"
    end

    test "does NOT retry a connection-unavailable failure after a tool has executed", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok = CapabilityRegistry.register(capability_registry, test_capability("gate_tool"))

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Post Tool Loss",
                 task_prompt: "Run.",
                 allowed_tools: ["gate_tool"]
               )

      parent = self()

      # Own the exit observation from the spawn: see assert_runner_exits_normally.
      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: repo,
          job: job,
          run: run,
          notify: parent,
          capability_registry: capability_registry,
          adapter: ToolThenTransientAdapter,
          adapter_opts: [test_pid: parent],
          output_base_dir: output_base_dir,
          network_readiness_enabled: false,
          delay_fn: fn _ms -> :ok end
        )

      # A tool ran, then the follow-up call lost its connection. The AgentLoop
      # retries that continuation IN PLACE (a pool checkout fails before the
      # request is sent, so nothing is duplicated and no tool is replayed) —
      # bounded at 3 attempts. Once those are exhausted the runner's own gate
      # stops the WHOLE-LOOP retry, so the loop is never replayed: no second
      # chat, and the tool never runs again. The in-place backoff is real time
      # here (the runner's `delay_fn` is its own seam, not the loop's), hence
      # the wider exit window.
      assert_receive {:tool_then_transient, :chat}
      assert_receive {:tool_then_transient, :continue}
      assert_receive {:tool_then_transient, :continue}, 5_000
      assert_receive {:tool_then_transient, :continue}, 10_000
      refute_receive {:tool_then_transient, :chat}, 200
      assert_receive {:EXIT, ^pid, :normal}, 5_000

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "error"
    end

    defp start_counter, do: Agent.start_link(fn -> 0 end)

    # Mirrors `assert_runner_exits_normally` but injects TransientAdapter, a
    # no-op delay (no real backoff sleep in tests), and any retry-ceiling
    # overrides. Only keys actually present are forwarded so the Runner's own
    # production defaults still apply for the rest.
    defp run_transient_runner(job, run, opts) do
      parent = self()
      adapter_opts = Keyword.merge([test_pid: parent], Keyword.fetch!(opts, :adapter_opts))

      base = [
        repo: Keyword.fetch!(opts, :repo),
        job: job,
        run: run,
        notify: parent,
        capability_registry: Keyword.fetch!(opts, :capability_registry),
        adapter: TransientAdapter,
        adapter_opts: adapter_opts,
        output_base_dir: Keyword.fetch!(opts, :output_base_dir),
        delay_fn: fn _ms -> :ok end
      ]

      overrides =
        Keyword.take(opts, [
          :max_transient_attempts,
          :transient_backoff_ms,
          :max_transient_retry_ms,
          :delivery_adapter,
          :delivery_opts
        ])

      # Own the exit observation from the spawn: see assert_runner_exits_normally.
      Process.flag(:trap_exit, true)

      {:ok, pid} = Runner.start_link(base ++ overrides)
      assert_receive {:EXIT, ^pid, :normal}, 2_000
    end
  end

  # M106 §5.1: every run's row carries its failure's kind, when its first tool
  # started, and a timeline of its tool calls: names and numbers only.
  describe "the run's facts" do
    # The watchdog's clock is the test's, so the limit passes only when the test
    # says. The loop that runs the fetch delivers the expiry itself, after its
    # own tool start: one sender, so the runner has seen the start first.
    test "a run the wall-clock limit stops keeps the tool still running as its last entry", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok = CapabilityRegistry.register(capability_registry, test_capability("tide_lookup"))
      :ok = CapabilityRegistry.register(capability_registry, held_capability("harbour_fetch"))
      clock = start_supervised!({Agent, fn -> 0 end})

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Harbour tide table",
                 task_prompt: "Fetch this morning's tides.",
                 allowed_tools: ["tide_lookup", "harbour_fetch"]
               )

      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: repo,
          job: job,
          run: run,
          notify: self(),
          capability_registry: capability_registry,
          adapter: RecordingAdapter,
          adapter_opts: [
            test_pid: self(),
            script: [
              %{
                tool_calls: [
                  scripted_call("call_1", "tide_lookup"),
                  scripted_call("call_2", "harbour_fetch")
                ]
              }
            ]
          ],
          output_base_dir: output_base_dir,
          timeout_ms: 600_000,
          network_readiness_enabled: false,
          monotonic_ms: fn -> Agent.get(clock, & &1) end
        )

      assert_receive {:held_tool_running, loop}, @runner_exit_ms
      :ok = Agent.update(clock, fn _now -> 600_000 end)
      send(loop, {:deliver_expiry, pid})
      assert_receive {:EXIT, ^pid, :normal}, @runner_exit_ms

      assert {:ok, stopped} = Repo.get_job_run(run.id, server: repo)
      assert stopped.status == "timeout"
      # The row keeps Fermix's sentence for the kind (M106 S4), in minutes and
      # naming the tool the limit stopped.
      assert stopped.error ==
               ~s(The run stopped at its 10-minute time limit while its tool "harbour_fetch" ) <>
                 "was still running."

      assert stopped.failure_kind == "time_limit"
      assert %DateTime{} = stopped.tools_started_at
      assert DateTime.compare(stopped.tools_started_at, stopped.started_at) != :lt

      assert [
               %{"name" => "tide_lookup", "status" => "ok"},
               %{"name" => "harbour_fetch", "status" => "unfinished", "duration_ms" => held_ms}
             ] = stopped.tool_timeline

      assert is_integer(held_ms) and held_ms >= 0
    end

    test "an ok run stores each call's name, plugin, duration and outcome, and no kind", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_echo"))
      :ok = CapabilityRegistry.register(capability_registry, failing_capability("stage3_fail"))

      :ok =
        CapabilityRegistry.register(
          capability_registry,
          plugin_capability("tide_feed", "harbour")
        )

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Harbour digest",
                 task_prompt: "Read the feeds, then report.",
                 allowed_tools: ["stage3_echo", "stage3_fail", "tide_feed"]
               )

      secret_args = Jason.encode!(%{"query" => "args-marker-7Q"})

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        script: [
          %{
            tool_calls: [
              %{scripted_call("call_1", "stage3_echo") | arguments: secret_args},
              scripted_call("call_2", "stage3_fail"),
              %{scripted_call("call_3", "tide_feed") | arguments: secret_args}
            ]
          },
          %{content: "High water at 06:12, reply-marker-3K."}
        ]
      )

      assert {:ok, stored} = Repo.get_job_run(run.id, server: repo)
      assert stored.status == "ok"
      assert stored.failure_kind == nil
      assert %DateTime{} = stored.tools_started_at

      assert [
               %{"name" => "stage3_echo", "status" => "ok"} = echo,
               %{"name" => "stage3_fail", "status" => "error"} = fail,
               %{"name" => "tide_feed", "plugin" => "harbour", "status" => "ok"} = feed
             ] = stored.tool_timeline

      for entry <- [echo, fail, feed] do
        assert is_integer(entry["duration_ms"]) and entry["duration_ms"] >= 0

        assert entry
               |> Map.keys()
               |> Enum.all?(&(&1 in ["name", "plugin", "duration_ms", "status"]))
      end

      refute Map.has_key?(echo, "plugin")

      # The echo's output quotes its arguments, and the failure has its own
      # words: none of it, and nothing the model wrote, is on the timeline.
      encoded = Jason.encode!(stored.tool_timeline)
      refute encoded =~ "args-marker-7Q"
      refute encoded =~ "tracker refused"
      refute encoded =~ "reply-marker-3K"
    end

    test "the timeline keeps the newest 40 calls", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok = CapabilityRegistry.register(capability_registry, test_capability("early_echo"))
      :ok = CapabilityRegistry.register(capability_registry, test_capability("late_echo"))

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Busy digest",
                 task_prompt: "Read everything.",
                 allowed_tools: ["early_echo", "late_echo"]
               )

      # Arguments differ call to call, so the loop detector sees no repeat.
      calls =
        for {name, n} <-
              Enum.map(1..5, &{"early_echo", &1}) ++ Enum.map(1..40, &{"late_echo", &1}) do
          %{scripted_call("call_#{name}_#{n}", name) | arguments: Jason.encode!(%{"n" => n})}
        end

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        script: [%{tool_calls: calls}, %{content: "Read all of it."}]
      )

      assert {:ok, stored} = Repo.get_job_run(run.id, server: repo)
      assert stored.status == "ok"
      assert length(stored.tool_timeline) == 40
      assert Enum.all?(stored.tool_timeline, &(&1["name"] == "late_echo"))
    end

    test "a skill that is gone stores unknown_skill and keeps the reason as its error", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, skill_registry} = SkillRegistryStub.start_link(%{})

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Tide skill",
                 task_prompt: "Run the tide skill.",
                 skill_name: "harbour_tides"
               )

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skill_registry,
        output_base_dir: output_base_dir,
        script: [%{content: "unreachable"}]
      )

      assert {:ok, failed} = Repo.get_job_run(run.id, server: repo)
      assert failed.status == "error"

      assert failed.error ==
               ~s(The run could not start: the skill "harbour_tides" it is bound to does not exist.)

      assert failed.failure_kind == "unknown_skill"
      assert failed.tool_timeline == []
    end

    # A whole-loop retry starts only before any tool ran, so the retried
    # attempt has no call to count: the timeline is the last attempt's.
    test "a run retried after a lost connection stores only the last attempt's calls", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_echo"))
      {:ok, counter} = start_counter()

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Wakes and retries",
                 task_prompt: "Use one tool.",
                 allowed_tools: ["stage3_echo"]
               )

      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: repo,
          job: job,
          run: run,
          notify: self(),
          capability_registry: capability_registry,
          adapter: RetryThenToolAdapter,
          adapter_opts: [counter: counter],
          output_base_dir: output_base_dir,
          network_readiness_enabled: false,
          delay_fn: fn _ms -> :ok end
        )

      assert_receive {:EXIT, ^pid, :normal}, @runner_exit_ms
      assert Agent.get(counter, & &1) == 2

      assert {:ok, stored} = Repo.get_job_run(run.id, server: repo)
      assert stored.status == "ok"
      assert [%{"name" => "stage3_echo", "status" => "ok"}] = stored.tool_timeline
    end
  end

  # A tool that runs until the test delivers the watchdog's expiry through it,
  # then until the watchdog's kill ends it.
  defp held_capability(name) do
    Capability.new(%{
      name: name,
      description: "Test capability #{name} that runs until it is killed",
      parameters: %{"type" => "object", "properties" => %{}},
      kind: :builtin,
      executor: {__MODULE__, :execute_held_capability, [self()]},
      policy_class: :read_only
    })
  end

  def execute_held_capability(_args, _context, test_pid) do
    send(test_pid, {:held_tool_running, self()})

    receive do
      {:deliver_expiry, runner} -> send(runner, :watchdog_timeout)
    after
      @adapter_hang_ms -> :ok
    end

    # The watchdog's kill ends the loop here.
    receive do
    after
      @adapter_hang_ms -> {:ok, %{success: true, output: "too late"}}
    end
  end

  # M106 §5.3: a run that failed before its first tool, on a failure waiting can
  # clear (the provider's), is retried quietly. A failure of the owner's job
  # that is not retried goes to a heal (§5.4), which tells the owner in their
  # inbox: the run sends no line of its own. A guest's job keeps its line.
  describe "a failed run's retry" do
    test "a provider failure before any tool is retried 30 s on and sends nothing", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {job, run} = claim_with_future_next_run!(repo, name: "Harbour tide table")
      {:ok, counter} = start_counter()

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        adapter_opts: [counter: counter, fail_with: rate_limited()]
      )

      refute_received {:delivery_send, _target, _text, _opts}

      assert {:ok, failed} = Repo.get_job_run(run.id, server: repo)
      assert failed.status == "error"
      assert failed.failure_kind == "provider_rate_limit"
      assert failed.delivery_status == "skipped"

      assert {:ok, %{attempts: 1, retry_at: retry_at}} = Repo.get_job_retry(job.id, server: repo)
      assert DateTime.diff(retry_at, failed.completed_at, :millisecond) == 30_000

      assert {:ok, %{last_status: "error"}} = Registry.get_job(job.id, repo: repo)

      assert {:ok, %{last_status: nil}} =
               Registry.get_memory_source(job.memory_source_id, repo: repo)
    end

    test "a provider failure after a tool started is not retried: its provider's heal takes it",
         %{
           repo: repo,
           capability_registry: capability_registry,
           output_base_dir: output_base_dir
         } do
      :ok = CapabilityRegistry.register(capability_registry, test_capability("stage3_echo"))

      {job, run} =
        claim_with_future_next_run!(repo, name: "Tide after tool", allowed_tools: ["stage3_echo"])

      Process.flag(:trap_exit, true)

      {:ok, pid} =
        Runner.start_link(
          repo: repo,
          job: job,
          run: run,
          notify: self(),
          capability_registry: capability_registry,
          adapter: ToolThenRateLimitAdapter,
          output_base_dir: output_base_dir,
          network_readiness_enabled: false,
          delivery_adapter: RecordingDelivery,
          delivery_opts: [test_pid: self()]
        )

      assert_receive {:EXIT, ^pid, :normal}, @runner_exit_ms
      refute_received {:delivery_send, _target, _text, _opts}

      assert {:ok, %{tools_started_at: %DateTime{}, delivery_status: "skipped"}} =
               Repo.get_job_run(run.id, server: repo)

      assert {:ok, nil} = Repo.get_job_retry(job.id, server: repo)

      assert [
               %{
                 subject_kind: "provider",
                 subject_id: "openai",
                 failure_kind: "provider_rate_limit"
               } = heal
             ] =
               open_heals(repo)

      assert heal.failure_text == Failure.sentence(rate_limited())

      assert {:ok, %{last_status: "error"}} =
               Registry.get_memory_source(job.memory_source_id, repo: repo)
    end

    test "a failure waiting cannot clear is not retried: a skill that is gone, the time limit", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, skill_registry} = SkillRegistryStub.start_link(%{})

      {gone, gone_run} =
        claim_with_future_next_run!(repo, name: "Skill gone", skill_name: "harbour_tides")

      assert_runner_exits_normally(gone, gone_run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skill_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        script: [%{content: "unreachable"}]
      )

      {slow, slow_run} = claim_with_future_next_run!(repo, name: "Too slow")

      assert_runner_exits_normally(slow, slow_run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        default_timeout_ms: 20,
        adapter_opts: [sleep_ms: @adapter_hang_ms],
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        script: [%{content: "too late"}]
      )

      refute_received {:delivery_send, _target, _text, _opts}

      for job <- [gone, slow] do
        assert {job.name, Repo.get_job_retry(job.id, server: repo)} == {job.name, {:ok, nil}}
      end

      heals = Map.new(open_heals(repo), &{&1.subject_id, &1})

      assert %{failure_kind: "unknown_skill", subject_kind: "job", failure_text: gone_text} =
               heals[gone.id]

      assert gone_text =~ "The run could not start: the skill"

      assert %{
               failure_kind: "time_limit",
               failure_text: "The run stopped at its 20-millisecond time limit."
             } = heals[slow.id]

      for run <- [gone_run, slow_run] do
        assert {:ok, %{delivery_status: "skipped"}} = Repo.get_job_run(run.id, server: repo)
      end
    end

    test "a guest's job keeps its failure line and opens no heal", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, skill_registry} = SkillRegistryStub.start_link(%{})

      {job, run} =
        claim_with_future_next_run!(repo,
          name: "Guest skill gone",
          skill_name: "harbour_tides",
          created_by_trust: "guest"
        )

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        skill_registry: skill_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        script: [%{content: "unreachable"}]
      )

      assert_receive {:delivery_send, "123", text, _opts}
      assert text =~ ~s(Scheduled job "Guest skill gone" finished with error.)
      assert {:ok, %{delivery_status: "sent"}} = Repo.get_job_run(run.id, server: repo)
      assert open_heals(repo) == []
    end

    test "an ok run closes its job's heal and the heal of the provider it ran on", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {job, first} = claim_with_future_next_run!(repo, name: "Tide healed")
      job_heal = settle_failed!(repo, first, "time_limit", nil)

      {_other, other_run} = claim_with_future_next_run!(repo, name: "Tide on mock")
      provider_heal = settle_failed!(repo, other_run, "provider_quota", "mock")

      assert {:ok, %{subject_kind: "provider"}} =
               Repo.job_heals_call({:get, provider_heal}, server: repo)

      {:ok, {_job, run}} =
        Repo.claim_job_now(
          job.id,
          %{state: "running", updated_at: DateTime.utc_now()},
          claim_run_attrs(job, DateTime.utc_now(), "manual"),
          server: repo
        )

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        script: [%{content: "Tides fetched."}]
      )

      for id <- [job_heal, provider_heal] do
        assert {:ok, %{state: "closed", outcome: "healed"}} =
                 Repo.job_heals_call({:get, id}, server: repo)
      end
    end

    # M106 §8 (stage S6): a proposal's card in the Fermix app is told it
    # expired when the job's next run is clean and closes its heal.
    test "an ok run that closes a proposal's heal tells the app its card expired", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      test_pid = self()
      app = %{platform: "companion", chat_id: "main", user_id: "app"}
      %{job: job, heal: heal} = FermixTestSupport.HealCards.waiting_card!(repo, app)
      now = DateTime.utc_now()

      {:ok, {_job, run}} =
        Repo.claim_job_now(
          job.id,
          %{state: "running", updated_at: now},
          claim_run_attrs(job, now, "manual"),
          server: repo
        )

      assert_runner_exits_normally(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: test_pid],
        script: [%{content: "Tides fetched."}],
        heal_card_opts: [
          app_card_listener: fn profile, id, outcome ->
            send(test_pid, {:card_ended, profile, id, outcome})
          end
        ]
      )

      assert {:ok, %{state: "closed", outcome: "healed"}} =
               Repo.job_heals_call({:get, heal.id}, server: repo)

      assert_received {:card_ended, "main", id, :expired}
      assert id == heal.id
    end

    test "the fourth provider failure in a row is exhausted: a heal on its provider, no line", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {job, first} = claim_with_future_next_run!(repo, name: "Tide exhausted")
      run = retried_three_times!(repo, job, first)
      assert run.trigger == "retry"
      {:ok, counter} = start_counter()

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        adapter_opts: [counter: counter, fail_with: rate_limited()]
      )

      refute_received {:delivery_send, _target, _text, _opts}
      assert {:ok, nil} = Repo.get_job_retry(job.id, server: repo)
      assert {:ok, %{delivery_status: "skipped"}} = Repo.get_job_run(run.id, server: repo)
      assert [%{subject_kind: "provider", subject_id: "openai", run_count: 1}] = open_heals(repo)

      assert {:ok, %{last_status: "error"}} =
               Registry.get_memory_source(job.memory_source_id, repo: repo)
    end
  end

  defp rate_limited do
    ProviderError.api(:openai, :responses, 429, %{
      "error" => %{"message" => "Rate limit reached."}
    })
  end

  # A claimed run of a job delivering to a chat, whose next scheduled run is a
  # day away, so a retry 30 s on comes before it whatever the wall clock says.
  defp claim_with_future_next_run!(repo, attrs) do
    now = DateTime.utc_now()

    {:ok, job} =
      Registry.create_job(
        Map.merge(
          %{
            schedule: "every 15 minutes",
            task_prompt: "Fetch the tides.",
            created_by_trust: "operator",
            delivery_mode: "channel",
            delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
          },
          Map.new(attrs)
        ),
        repo: repo,
        now: now,
        scheduler: nil
      )

    patch = %{state: "running", next_run_at: DateTime.add(now, 86_400, :second), updated_at: now}

    {:ok, {claimed, run}} =
      Repo.claim_job_now(job.id, patch, claim_run_attrs(job, now, "manual"), server: repo)

    {claimed, run}
  end

  # Three failures of `first`'s job on its provider, each before any tool, and
  # its fourth run claimed from the retry the third set.
  defp retried_three_times!(repo, job, first) do
    Enum.reduce(1..3, first, fn _attempt, run ->
      failed_at = Map.fetch!(run, :claimed_at)

      attrs =
        Map.merge(run, %{
          status: "error",
          error: "429",
          failure_kind: "provider_rate_limit",
          completed_at: failed_at,
          updated_at: failed_at,
          heal_facts: %{failure_text: "OpenAI rate-limited this request.", provider: "openai"}
        })

      {:ok, {_run, _job, %{disposition: :retry, retry_at: retry_at}}} =
        Repo.settle_job_run(attrs, {:failed, :provider}, server: repo)

      {:ok, {_job, next}} =
        Repo.claim_retry_job(
          job.id,
          %{state: "running", updated_at: retry_at},
          claim_run_attrs(job, retry_at, "retry"),
          retry_at,
          server: repo
        )

      next
    end)
  end

  # A failure of `run` settled as the runner's would be, its heal opened.
  defp settle_failed!(repo, run, kind, provider) do
    now = DateTime.utc_now()

    attrs =
      Map.merge(run, %{
        status: "error",
        error: "the run failed",
        failure_kind: kind,
        completed_at: now,
        updated_at: now,
        heal_facts: %{failure_text: "The run failed.", provider: provider}
      })

    {:ok, {_run, _job, %{heal: {:opened, id}}}} =
      Repo.settle_job_run(attrs, {:failed, :other}, server: repo)

    id
  end

  defp open_heals(repo) do
    {:ok, heals} = Repo.job_heals_call(:open_heals, server: repo)
    heals
  end

  defp claim_run_attrs(job, now, trigger) do
    %{
      id: "run_#{System.unique_integer([:positive])}",
      job_id: job.id,
      session_id: "cron_#{job.id}_#{System.unique_integer([:positive])}",
      trigger: trigger,
      status: "queued",
      claimed_at: now,
      delivery_status: "none",
      created_at: now,
      updated_at: now
    }
  end

  # A failed run's delivered text leads with a sentence the owner can act on;
  # the raw reason follows as detail, and the ledger keeps the machine-readable
  # reason exactly as before. Only a guest's job still gets the line (M106
  # §5.4): the owner's go to a heal.
  describe "failure delivery text" do
    test "an error run leads with the job sentence and keeps the raw reason as detail", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Overflow Check",
                 created_by_trust: "guest",
                 task_prompt: "Read every log.",
                 delivery_mode: "channel",
                 delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
               )

      run_transient_runner(job, run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        adapter_opts: [counter: counter, fail_with: :context_overflow_after_compaction]
      )

      sentence = TurnRunner.error_reply(:context_overflow_after_compaction, surface: :job)
      assert sentence =~ "smaller jobs"

      assert_receive {:delivery_send, "123", text, _opts}

      assert text ==
               """
               Scheduled job "Overflow Check" finished with error.
               #{sentence}

               Run ID: #{run.id}
               Detail: :context_overflow_after_compaction
               """
               |> String.trim()

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "error"
      assert stored_run.error == ":context_overflow_after_compaction"
      assert stored_run.delivery_status == "sent"

      assert {:ok, updated_job} = Registry.get_job(job.id, repo: repo)
      assert updated_job.last_error == ":context_overflow_after_compaction"

      artifact = File.read!(Path.join(output_base_dir, stored_run.output_ref))
      assert artifact =~ "## Error\n\n#{sentence}\n\nDetail: :context_overflow_after_compaction\n"
    end

    test "a timeout run's delivered text states the limit as Fermix's sentence", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Timeout Delivery Check",
                 created_by_trust: "guest",
                 task_prompt: "This adapter will stop responding.",
                 delivery_mode: "channel",
                 delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        inactivity_timeout_ms: 20,
        adapter_opts: [sleep_ms: @adapter_hang_ms],
        delivery_adapter: RecordingDelivery,
        delivery_opts: [test_pid: self()],
        script: [%{content: "too late"}]
      )

      assert_receive {:delivery_send, "123", text, _opts}

      assert text ==
               """
               Scheduled job "Timeout Delivery Check" finished with timeout.

               Run ID: #{run.id}
               Error: The run stopped after 20 milliseconds with nothing happening.
               """
               |> String.trim()

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "timeout"
      assert stored_run.error == "The run stopped after 20 milliseconds with nothing happening."

      artifact = File.read!(Path.join(output_base_dir, stored_run.output_ref))

      assert artifact =~
               "## Error\n\nThe run stopped after 20 milliseconds with nothing happening.\n"
    end
  end

  # --- Scheduled-run media delivery (M46 §7; D01, D02, D05, D06, D09, R01) ---
  #
  # The bridge resolves the job's captured destination ONCE and binds a
  # media-only `reply_fn` into the scheduled loop context, so `send_attachment`
  # reaches the same channel the final text does. These tests drive the REAL
  # `send_attachment` built-in against a fixture inside the run's readable root,
  # so the proof covers the tool's own path/sandbox checks too.
  describe "scheduled-run media delivery" do
    # The eight-byte PNG signature plus filler: enough for the sandbox/regular-file
    # checks `send_attachment` performs, and no image decoding happens here.
    @png_fixture <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <> "fixture-bytes"

    setup do
      sandbox = Application.get_env(:fermix_core, :sandbox)
      media_dir = FermixTestSupport.SafeRm.make_tmp_dir!("fermix-jobs-runner-media")
      image_path = Path.join(media_dir, "preview.png")
      File.write!(image_path, @png_fixture)

      # The scheduled loop context carries no `:sandbox_config`, so the run reads
      # the global sandbox. Establish it here and restore it on exit (AGENTS.md:
      # a test that reads global app env establishes its own precondition).
      Application.put_env(:fermix_core, :sandbox, %{
        mode: :strict,
        workspace_root: media_dir,
        allowed_roots: [media_dir]
      })

      on_exit(fn ->
        restore_app_env(:sandbox, sandbox)
        FermixTestSupport.SafeRm.rm_rf!(media_dir)
      end)

      %{media_dir: media_dir, image_path: image_path}
    end

    test "D01: an origin job's send_attachment reaches the configured media adapter", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      register_send_attachment(capability_registry)

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Outfit Preview",
                 schedule: "every 15 minutes",
                 task_prompt: "Send today's preview.",
                 delivery_mode: "origin",
                 delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: MediaDelivery,
        delivery_opts: [test_pid: self()],
        script: [
          %{tool_calls: [attach_call("call_1", image_path, "Outfit preview")]},
          %{content: "Preview sent."}
        ]
      )

      assert_receive {:delivery_media, "123", part, media_opts}
      assert part.kind == :image
      assert part.filename == "preview.png"
      assert part.caption == "Outfit preview"
      assert Keyword.fetch!(media_opts, :proactive_key) == "job:#{run.id}"
      assert Keyword.fetch!(media_opts, :proactive_part_id) == "media-1"
      assert Keyword.fetch!(media_opts, :origin) == %{"kind" => "job", "name" => "Outfit Preview"}

      assert_receive {:adapter_continue, [%{output: tool_output}]}
      assert tool_output =~ "Sent attachment"

      # The scheduler still owns the final text and delivers it exactly once.
      assert_receive {:delivery_send, "123", "Preview sent.", _opts}
      refute_receive {:delivery_send, _target, _text, _opts}, 100

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
      assert stored_run.delivery_status == "sent"
      assert stored_run.prompt_snapshot =~ "Attachments: send_attachment delivers files"
    end

    # One fact, whether a tool that sends files is on the run's surface, draws
    # both the prompt's attachment line and the media `reply_fn` on the context:
    # a run with none is neither told it can send nor handed the route.
    test "the attachment line and the media route follow the run's file-sending tools", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir
    } do
      register_send_attachment(capability_registry)
      probe = %{test_capability("page_read") | executor: {__MODULE__, :report_context, [self()]}}
      :ok = CapabilityRegistry.register(capability_registry, probe)

      image_maker = %{
        test_capability("image_maker", :external_api)
        | metadata: %{category: :media}
      }

      :ok = CapabilityRegistry.register(capability_registry, image_maker)

      for {allowed, line, reply_fn?} <- [
            {["page_read"], "Attachments: unavailable (this run has no tool that sends files)",
             false},
            {["page_read", "image_maker"],
             "Attachments: image_maker delivers files to this job's configured telegram " <>
               "destination", true}
          ] do
        assert {:ok, {job, run}} =
                 create_claimed_job(repo,
                   name: "Reader #{length(allowed)}",
                   schedule: "every 15 minutes",
                   task_prompt: "Read the page.",
                   allowed_tools: allowed,
                   delivery_mode: "origin",
                   delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
                 )

        assert_runner_exits_normally(
          job,
          run,
          repo: repo,
          capability_registry: capability_registry,
          output_base_dir: output_base_dir,
          delivery_adapter: MediaDelivery,
          delivery_opts: [test_pid: self()],
          script: [
            %{tool_calls: [%{id: "fc_1", call_id: "call_1", name: "page_read", arguments: "{}"}]},
            %{content: "Read."}
          ]
        )

        assert_receive {:tool_context, context}
        assert {allowed, Map.has_key?(context, :reply_fn)} == {allowed, reply_fn?}
        assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
        assert stored_run.prompt_snapshot =~ line
      end
    end

    test "D02: a threaded target carries its thread id on both media and final text", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      register_send_attachment(capability_registry)

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Threaded Preview",
                 schedule: "every 15 minutes",
                 task_prompt: "Send today's preview.",
                 delivery_mode: "channel",
                 delivery_target: %{
                   "platform" => "telegram",
                   "chat_id" => "123",
                   "message_thread_id" => "77"
                 }
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: MediaDelivery,
        delivery_opts: [test_pid: self()],
        script: [
          %{tool_calls: [attach_call("call_1", image_path, nil)]},
          %{content: "Preview sent."}
        ]
      )

      assert_receive {:delivery_media, "123", _part, media_opts}
      assert Keyword.fetch!(media_opts, :message_thread_id) == "77"

      assert_receive {:delivery_send, "123", "Preview sent.", text_opts}
      assert Keyword.fetch!(text_opts, :message_thread_id) == "77"
    end

    test "D05: delivery_mode local leaves the run without a media reply path", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      assert_media_unavailable(
        %{
          repo: repo,
          capability_registry: capability_registry,
          output_base_dir: output_base_dir,
          image_path: image_path
        },
        [name: "Local Media Check", delivery_mode: "local"],
        MediaDelivery,
        "delivery mode is local"
      )
    end

    test "D05: delivery_mode none leaves the run without a media reply path", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      assert_media_unavailable(
        %{
          repo: repo,
          capability_registry: capability_registry,
          output_base_dir: output_base_dir,
          image_path: image_path
        },
        [name: "No Delivery Media Check", delivery_mode: "none"],
        MediaDelivery,
        "delivery mode is none"
      )
    end

    test "D05: an unresolvable channel target leaves the run without a media reply path", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      assert_media_unavailable(
        %{
          repo: repo,
          capability_registry: capability_registry,
          output_base_dir: output_base_dir,
          image_path: image_path
        },
        [
          name: "Broken Target Media Check",
          delivery_mode: "channel",
          delivery_target: %{"platform" => "telegram"}
        ],
        MediaDelivery,
        "no valid delivery target"
      )
    end

    test "D05: a text-only adapter refuses to bind a media reply path", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      assert_media_unavailable(
        %{
          repo: repo,
          capability_registry: capability_registry,
          output_base_dir: output_base_dir,
          image_path: image_path
        },
        [
          name: "Text Only Media Check",
          delivery_mode: "channel",
          delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
        ],
        TextOnlyDelivery,
        "the channel cannot send files"
      )
    end

    test "D06/R01: an adapter failure is a tool error and the run still delivers its text", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      register_send_attachment(capability_registry)

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Rejected Attachment",
                 schedule: "every 15 minutes",
                 task_prompt: "Send today's preview.",
                 delivery_mode: "channel",
                 delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
               )

      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: MediaDelivery,
        delivery_opts: [test_pid: self(), media_result: {:error, {:http_status, 400}}],
        script: [
          %{tool_calls: [attach_call("call_1", image_path, nil)]},
          %{content: "Text went out; the attachment did not."}
        ]
      )

      assert_receive {:delivery_media, "123", _part, _opts}
      refute_receive {:delivery_media, _target, _part, _opts}, 100

      assert_receive {:adapter_continue, [%{output: tool_output}]}
      assert tool_output =~ "Failed to send attachment"
      assert tool_output =~ "HTTP 400"

      assert_receive {:delivery_send, "123", "Text went out; the attachment did not.", _opts}

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo)
      assert stored_run.status == "ok"
      assert stored_run.delivery_status == "sent"
    end

    test "D09: the seventeenth media request is refused without reaching the adapter", %{
      repo: repo,
      capability_registry: capability_registry,
      output_base_dir: output_base_dir,
      image_path: image_path
    } do
      register_send_attachment(capability_registry)

      assert {:ok, {job, run}} =
               create_claimed_job(repo,
                 name: "Attachment Flood",
                 schedule: "every 15 minutes",
                 task_prompt: "Send every preview.",
                 delivery_mode: "channel",
                 delivery_target: %{"platform" => "telegram", "chat_id" => "123"}
               )

      # One send per iteration (the channel side-effect bound), and each call
      # carries a distinct caption so the repeated-tool-call detector sees
      # seventeen different signatures rather than one repeated seventeen times.
      attempts =
        for index <- 1..17 do
          %{tool_calls: [attach_call("call_#{index}", image_path, "Attachment #{index}")]}
        end

      # Each attachment's sandbox read gate lists every directory above the
      # image to recover its on-disk casing, and the image sits under the
      # machine's temp directory: about 115 ms a call beside 24,000 entries, so
      # seventeen calls outran 5 s on a loaded macOS runner. The bound is only
      # how long to wait for the exit; the cap is what this test proves.
      assert_runner_exits_normally(
        job,
        run,
        repo: repo,
        capability_registry: capability_registry,
        output_base_dir: output_base_dir,
        delivery_adapter: MediaDelivery,
        delivery_opts: [test_pid: self()],
        exit_timeout_ms: 30_000,
        script: attempts ++ [%{content: "Done."}]
      )

      for index <- 1..16 do
        assert_receive {:delivery_media, "123", %{caption: caption}, _opts}
        assert caption == "Attachment #{index}"
      end

      refute_receive {:delivery_media, _target, _part, _opts}, 100

      outputs = collect_tool_outputs([])
      assert Enum.count(outputs, &(&1 =~ "Sent attachment")) == 16
      assert Enum.any?(outputs, &(&1 =~ "limit of 16 attachments"))
    end

    defp assert_media_unavailable(ctx, job_attrs, delivery_adapter, reason_fragment) do
      register_send_attachment(ctx.capability_registry)

      attrs =
        Keyword.merge(
          [schedule: "every 15 minutes", task_prompt: "Send today's preview."],
          job_attrs
        )

      assert {:ok, {job, run}} = create_claimed_job(ctx.repo, attrs)

      assert_runner_exits_normally(
        job,
        run,
        repo: ctx.repo,
        capability_registry: ctx.capability_registry,
        output_base_dir: ctx.output_base_dir,
        delivery_adapter: delivery_adapter,
        delivery_opts: [test_pid: self()],
        script: [
          %{tool_calls: [attach_call("call_1", ctx.image_path, nil)]},
          %{content: "Nothing was attached."}
        ]
      )

      refute_receive {:delivery_media, _target, _part, _opts}, 100

      assert_receive {:adapter_continue, [%{output: tool_output}]}
      assert tool_output =~ "send_attachment requires a channel reply context"

      assert {:ok, stored_run} = Repo.get_job_run(run.id, server: repo_of(ctx), timeout: 5_000)
      assert stored_run.status == "ok"
      assert stored_run.prompt_snapshot =~ "Attachments: unavailable (#{reason_fragment})"
    end

    defp repo_of(%{repo: repo}), do: repo

    defp register_send_attachment(capability_registry) do
      :ok =
        CapabilityRegistry.register(
          capability_registry,
          BuiltinCapability.from_tool_module(FermixCore.Tools.SendAttachment)
        )
    end

    defp attach_call(call_id, path, caption) do
      args =
        %{"path" => path, "kind" => "image"}
        |> then(fn map -> if caption, do: Map.put(map, "caption", caption), else: map end)

      %{
        id: "fc_#{call_id}",
        call_id: call_id,
        name: "send_attachment",
        arguments: Jason.encode!(args)
      }
    end

    # Drains every `{:adapter_continue, results}` already in the mailbox and
    # returns the tool outputs they carry, in arrival order.
    defp collect_tool_outputs(acc) do
      receive do
        {:adapter_continue, results} ->
          collect_tool_outputs(acc ++ Enum.map(results, & &1.output))
      after
        200 -> acc
      end
    end

    defp restore_app_env(key, nil), do: Application.delete_env(:fermix_core, key)
    defp restore_app_env(key, value), do: Application.put_env(:fermix_core, key, value)
  end
end
