defmodule FermixCore.Capabilities.Builtin do
  @moduledoc """
  Wraps a `FermixCore.Capabilities.Builtin.Tool` module as a `%Capability{}`
  with `kind: :builtin` and `executor: {ToolModule, :execute, []}`.

  Policy class defaults are pinned per built-in so the §4.6 sub-agent gate
  has stable metadata to filter against. Built-ins not listed here default
  to `:read_only` — fail closed.

  `host_command?: true` marks a built-in that starts a host process whose effect
  the model chooses (`shell`; `git_write`, whose git runs the repository's
  hooks; `codex_run` and `claude_code_run`, which start a coding agent on a
  model-written task). `host_command_confined?` says whether the OS sandbox
  wraps it where the kernel enforces: true for `shell` and `git_write`, false
  for the coding agents, which run outside it. `coding_run?: true` marks those
  two, whose confirmation shows every argument handed to the vendor CLI and
  whose chain a run's follow-up turn may continue in the same folder. All three
  reach the capability's metadata, where `Capabilities.AccessGate` reads them: a
  host command in a turn that read outside content waits for the owner where
  the call is not confined or the host has no kernel enforcement.

  `metadata.external_effect?` marks a built-in whose call makes an effect
  outside the machine that the owner confirms when the turn read outside
  content (`phone_call`, which places a call). It is no host command: no
  sandbox holds it or is asked about it. It is set here, and only from the
  tool module: a module that implements `Capabilities.ExternalEffect` builds
  a capability that carries it, and no table entry does.
  """

  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.ExternalEffect

  @policy_defaults %{
    "shell" => %{
      policy_class: :exec,
      hidden_from_agent?: false,
      owner_only?: false,
      host_command?: true,
      host_command_confined?: true
    },
    "file_read" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    # Returns the owner's own image files, exactly like `file_read` returns their
    # text — so it carries the same owner-only bound and a guest never sees it.
    "view_image" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "file_write" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "file_edit" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "glob_search" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "content_search" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "git_read" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "git_write" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: false,
      host_command?: true,
      host_command_confined?: true
    },
    "web_fetch" => %{policy_class: :network, hidden_from_agent?: false, owner_only?: false},
    "web_search" => %{policy_class: :network, hidden_from_agent?: false, owner_only?: false},
    # Provider place data, not owner data: the owner's saved default location is
    # only ever an outbound request parameter and never appears in the result
    # (MILESTONE_31 §13.2). Seeded always; `advertise?/1` hides it without a key.
    "place_search" => %{policy_class: :network, hidden_from_agent?: false, owner_only?: false},
    # Owner-only on-device activity recall (MILESTONE_32 §11.2); the Gate is the
    # real barrier, this pins the guest filter and classification.
    "coding_brief" => %{
      policy_class: :read_only,
      hidden_from_agent?: false,
      owner_only?: true,
      private_result?: true
    },
    "recall_activity" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    # What was said on the owner's own voice call (M56 §4.4): the owner's data.
    "voice_call_context" => %{
      policy_class: :read_only,
      hidden_from_agent?: false,
      owner_only?: true
    },
    # The run's own tool results, read back by call id after in-loop compaction
    # (docs/design/IN_LOOP_CONTEXT_OVERFLOW.md §3.1): what the model already
    # received on this run, never another surface's data.
    "tool_result_recall" => %{
      policy_class: :read_only,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "skill_create" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "skill_reload" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "skill_view" => %{policy_class: :exec, hidden_from_agent?: false, owner_only?: false},
    "skill_run" => %{policy_class: :exec, hidden_from_agent?: false, owner_only?: false},
    "skill_list" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "subagents" => %{policy_class: :external_api, hidden_from_agent?: false, owner_only?: false},
    # Owner-only, like subagents: `:external_api` is in the operator's default
    # policy but the guest deny-list, so a guest never gets this control tool in
    # their surface (the advertise?/execute gates are the hard barriers regardless).
    "request_directory_access" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "model_routing_config" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "tool_help" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "tool_search" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "tool_describe" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "tool_call" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "memory_recall" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "memory_store" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "memory_forget" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "schedule_job" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "update_job" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "list_jobs" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "pause_job" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "resume_job" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "remove_job" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "run_job_now" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: false},
    "list_job_runs" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "get_job_run" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    # A job's heal run's one exit (M106 §5.5), as `open_loop_respond` is a
    # check-in's: owner-only, and its `advertise?/execute` gate (the heal
    # run's own context key) is the hard barrier.
    "job_heal_respond" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "memory_sources_list" => %{
      policy_class: :read_only,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "browser" => %{policy_class: :network, hidden_from_agent?: false, owner_only?: false},
    # Uploads any file under the owner's sandbox roots into the chat the turn
    # replies to: the bytes `file_read` returns, so the same owner-only bound.
    # A guest turn replies into the guest's own chat.
    "send_attachment" => %{
      policy_class: :read_only,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "react" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    # Keeps the answers a reply offers for its own blocks, as `react` shapes
    # how a reply is shown: nothing is read, written to disk or sent when it
    # runs, and it returns no owner data.
    "offer_replies" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    # Keeps an email draft for the reply's card, as `offer_replies` keeps its
    # answers: nothing is sent, saved in a mailbox or written to disk when it
    # runs, and it returns only the draft the model gave it.
    "email_draft" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    # Writes to the owner's own inbox on another channel (M56 §4.7): a write, so
    # neither a guest nor a delegated worker gets it, and the owner's alone.
    "send_to_channel" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "generate_image" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: false
    },
    # Computer use. `:gui_control` buys ZERO sandbox enforcement (COMPUTER_USE.md
    # §7.1) — it labels the blast class and routes to the §7 action-boundary layer.
    # Operator-only (registry.ex), never delegated to subagents (subagents.ex). Only
    # seeded when `ComputerUse.ready?()` (BuiltinSeeder), so an unready/disabled
    # daemon never advertises it.
    "computer_use" => %{policy_class: :gui_control, hidden_from_agent?: false, owner_only?: false},
    # Window control on a voice call (M119 section 12): the same blast class,
    # carried out by Fermix itself on the call's scope. No registry holds it
    # and no agent is offered it: the call that opened the scope builds it
    # from this entry (`Tools.ComputerTask`), the owner's alone.
    "computer_task" => %{policy_class: :gui_control, hidden_from_agent?: true, owner_only?: true},
    # Coding harness (design §7.1). The run tools are `:exec` — dispatchable inside
    # an operator's `:exec` ceiling — but the execute-time `Harness.Authorization`
    # gate (attended operator or allowlisted cron) is the real barrier, not the
    # policy class. Only seeded when the harness is enabled AND the vendor CLI is
    # present (BuiltinSeeder), so a disabled daemon never advertises them. The two
    # local run tools start a vendor CLI on a model-written task with the owner's
    # account authority, outside Fermix's sandbox on every platform: unconfined
    # host commands. `codex_cloud_run` runs remotely and is not one.
    "codex_run" => %{
      policy_class: :exec,
      hidden_from_agent?: false,
      owner_only?: false,
      host_command?: true,
      host_command_confined?: false,
      coding_run?: true
    },
    "claude_code_run" => %{
      policy_class: :exec,
      hidden_from_agent?: false,
      owner_only?: false,
      host_command?: true,
      host_command_confined?: false,
      coding_run?: true
    },
    "codex_cloud_run" => %{policy_class: :exec, hidden_from_agent?: false, owner_only?: false},
    # Phone calls (M94 §06). A call is an effect outside the machine the model
    # steers: a `start` in a turn that read outside content waits for the
    # owner's confirmation of the brief the tool renders (its module is a
    # `Capabilities.ExternalEffect`).
    # Owner-only: every row is the owner's call. The execute-time attended gate
    # (`Tools.PhoneCall`) is the barrier for every other turn.
    "phone_call" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: true
    },
    # A phone call's in-call controls (M94 §07): a key press and the hang-up,
    # each a side effect on the line, run on the handle its worker minted. No
    # registry holds them: only that call's backend turn builds them, from
    # these entries (`Agents.PhoneCallTurn`).
    "phone_call_press_keys" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "phone_call_end" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "list_coding_runs" => %{
      policy_class: :read_only,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "get_coding_run" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: false},
    "cancel_coding_run" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: false
    },
    "stop_tracking_coding_run" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: false
    },
    # Temporal events (MILESTONE_30 §12.1). Owner-only because every row is the
    # owner's own calendar data; the attended-origin advertise?/execute gate in
    # `Temporal.Access` is the hard barrier, and these registry fields do not
    # replace it.
    "event_store" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    "event_list" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "event_update" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    "event_remove" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    "reminder_snooze" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: true
    },
    # Open loops (MILESTONE_78 §08). Owner-only because every row is an
    # intention the owner stated; the advertise?/execute gates (`OpenLoops.Access`
    # and `[fermix_core.open_loops] enabled`) are the hard barrier, and these
    # registry fields do not replace it.
    "open_loop_note" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    "open_loop_update" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "open_loop_list" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "open_loop_respond" => %{
      policy_class: :read_write,
      hidden_from_agent?: false,
      owner_only?: true
    },
    # The owner's lists (MILESTONE_85 §11). Owner-only because every row is the
    # owner's; the advertise?/execute gates (`Kept.Access`) are the hard
    # barrier, and these registry fields do not replace it.
    "checklist_read" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "checklist_edit" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    # The owner's trips (M89 §14), as the lists: every row is the owner's, and
    # the advertise?/execute gates (`Kept.Access`) are the hard barrier.
    "trip_read" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    "trip_edit" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    # Meetings notetaker (MILESTONE_21 C2 §14.1). `:external_api` sits in the
    # operator's default policy and the guest deny-list, and owner-only keeps
    # the owner's own meetings out of a guest's surface; the attended-operator
    # advertise?/execute gate these three share with the temporal family — and
    # `Meetings.join/2` repeats — is the hard barrier. Only seeded when
    # `Meetings.offered?/1` (BuiltinSeeder), so a disabled daemon, or a
    # lane-less one off an Always On server, never advertises them.
    "join_meeting" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "leave_meeting" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: true
    },
    "list_meetings" => %{
      policy_class: :external_api,
      hidden_from_agent?: false,
      owner_only?: true
    },
    # Watchers (M60 §8): the owner's own settings for what reaches a task. A
    # write, owner-only; the attended advertise?/execute gate and the consent
    # turn (S6) are the hard barriers. Only seeded while cues are enabled.
    "manage_watcher" => %{policy_class: :read_write, hidden_from_agent?: false, owner_only?: true},
    # What the watchers received and did (M60 §9.5): the owner's data, read-only,
    # behind the same attended advertise?/execute gate; it relays cue text, so it
    # taints the turn (UntrustedContent). Only seeded while cues are enabled.
    "list_cues" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true},
    # A cue run's own watcher's deliveries (M60 §9.10): offered and run only in a
    # run a cue woke. Only seeded while cues are enabled.
    "cue_history" => %{policy_class: :read_only, hidden_from_agent?: false, owner_only?: true}
  }

  @private_results for {name, %{private_result?: true}} <- @policy_defaults, do: name

  @doc "A private result and anything derived from it stay out of previews and compaction."
  @spec private_result?(term()) :: boolean()
  def private_result?(name), do: name in @private_results

  @spec private_turn?(map()) :: boolean()
  def private_turn?(%{outside_sources: %MapSet{} = sources}),
    do: Enum.any?(@private_results, &MapSet.member?(sources, {:tool, &1}))

  def private_turn?(ctx) when is_map(ctx), do: false

  @doc """
  Names with an explicit `policy_class` classification. A built-in NOT in this
  set silently defaults to `:read_only` (`from_tool_module/1`), which would let a
  forgotten write-capable tool join the read-only-derived subagent surface — so a
  test asserts every seeded built-in appears here. Exposed for that guard.
  """
  @spec classified_names() :: [String.t()]
  def classified_names, do: Map.keys(@policy_defaults)

  @doc """
  Whether `name` states an explicit `owner_only?` decision.

  `owner_only?` marks a capability whose return value is the OWNER's own data
  (their workspace files, scheduled jobs, memory sources) so the registry can
  keep it out of a guest's surface — `:read_only` bounds what a caller may do,
  not whose data comes back. The default is `false`, which is fail-open on
  exactly the axis that matters, so a test asserts every seeded built-in makes
  the decision deliberately. Exposed for that guard.
  """
  @spec owner_only_declared?(String.t()) :: boolean()
  def owner_only_declared?(name) when is_binary(name) do
    case Map.fetch(@policy_defaults, name) do
      {:ok, defaults} -> Map.has_key?(defaults, :owner_only?)
      :error -> false
    end
  end

  @spec from_tool_module(module()) :: Capability.t()
  def from_tool_module(tool_module) when is_atom(tool_module) do
    name = tool_module.name()
    defaults = Map.get(@policy_defaults, name, %{policy_class: :read_only})

    Capability.new(%{
      name: name,
      description: tool_module.description(),
      parameters: tool_module.parameters(),
      kind: :builtin,
      executor: {tool_module, :execute, []},
      policy_class: defaults.policy_class,
      hidden_from_agent?: Map.get(defaults, :hidden_from_agent?, false),
      owner_only?: Map.get(defaults, :owner_only?, false),
      metadata:
        Map.merge(
          metadata(tool_module),
          Map.take(defaults, [
            :host_command?,
            :host_command_confined?,
            :coding_run?,
            :private_result?
          ])
        )
    })
  end

  # A tool a computer of the home can run carries its capability module as
  # `computer` (M97 §6.5): `Computers.Argument` and `Computers.Choice` read it.
  # Skill and MCP capabilities are never built here, so they never carry it.
  defp metadata(tool_module) do
    %{
      tool_module: tool_module,
      when_to_use: callback_or(tool_module, :when_to_use, tool_module.description()),
      examples: callback_or(tool_module, :examples, []),
      failure_modes: callback_or(tool_module, :failure_modes, []),
      requires_setup: callback_or(tool_module, :requires_setup, nil),
      category: callback_or(tool_module, :category, :system)
    }
    |> put_computer(callback_or(tool_module, :computer_capability, nil))
    |> put_external_effect(ExternalEffect.implemented_by?(tool_module))
  end

  defp put_computer(metadata, nil), do: metadata

  defp put_computer(metadata, module) when is_atom(module),
    do: Map.put(metadata, :computer, module)

  # An effect outside the machine (`Capabilities.AccessGate`, kind
  # `:external_effect`): its module says so by implementing the behaviour.
  defp put_external_effect(metadata, true), do: Map.put(metadata, :external_effect?, true)
  defp put_external_effect(metadata, false), do: metadata

  defp callback_or(module, function, default) do
    if function_exported?(module, function, 0) do
      apply(module, function, [])
    else
      default
    end
  end
end
