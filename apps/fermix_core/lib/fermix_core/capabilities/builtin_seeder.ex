defmodule FermixCore.Capabilities.BuiltinSeeder do
  @moduledoc """
  Synchronous one-shot seeder that registers Fermix's built-in tools as
  `kind: :builtin` capabilities.

  Listed in the supervision tree between `CapabilityRegistry` and
  `SkillRegistry` so built-ins land first. Skill discovery refuses names that
  collide with registered capabilities, which prevents an operator skill named
  "shell" from silently shadowing the built-in shell tool.

  `start_link/1` returns `:ignore` so the supervisor records no child pid —
  the work happens before `start_link` returns.
  """

  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Deferral
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerUse
  alias FermixCore.Cues
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Harness.Vendors
  alias FermixCore.Meetings
  alias FermixCore.PhoneCalls.Tools, as: PhoneCallTools

  require Logger

  @compiled_env Mix.env()

  # The temporal-event family (MILESTONE_30 §12.1, §20). Named as its own list so
  # the whole-feature attended-owner invariant loops over the authoritative source
  # rather than a list rewritten inside the test. Its members are also seeded
  # from `@builtin_tool_modules` below; `event_tools_trust_invariant_test.exs`
  # asserts both directions of that membership for every `event_*`/`reminder_*`
  # built-in, so a sixth member added to either list alone fails rather than
  # slipping past the gate.
  @event_tool_modules [
    FermixCore.Tools.EventStore,
    FermixCore.Tools.EventList,
    FermixCore.Tools.EventUpdate,
    FermixCore.Tools.EventRemove,
    FermixCore.Tools.ReminderSnooze
  ]

  # Open loops (MILESTONE_78 §07, §10), named as its own list for the same
  # reason: `open_loop_tools_trust_invariant_test.exs` loops over it and asserts
  # both directions of its membership for every `open_loop_*` built-in. Seeded
  # always, like the event family: every member's `advertise?/1` and
  # `execute/2` gate on `[fermix_core.open_loops] enabled`, so a disabled
  # install offers none of them, and `open_loop_respond` is offered only inside
  # a check-in run.
  @open_loop_tool_modules [
    FermixCore.Tools.OpenLoopNote,
    FermixCore.Tools.OpenLoopUpdate,
    FermixCore.Tools.OpenLoopList,
    FermixCore.Tools.OpenLoopRespond
  ]

  # The owner's lists (MILESTONE_85 §11), named as its own list for the same
  # reason: `checklist_tools_trust_invariant_test.exs` loops over it and asserts
  # both directions of its membership for every `checklist_*` built-in. Seeded
  # always; every member's `advertise?/1` and `execute/2` ask
  # `Kept.Access`, so only the owner's private turn or voice call, or a
  # job whose allowed tools name it, is offered one.
  @checklist_tool_modules [
    FermixCore.Tools.ChecklistRead,
    FermixCore.Tools.ChecklistEdit
  ]

  # The owner's trips (M89 §14), named as its own list for the same reason:
  # `trip_tools_trust_invariant_test.exs` loops over it. Seeded always, gated
  # by `Kept.Access` as the lists' tools are.
  @trip_tool_modules [
    FermixCore.Tools.TripRead,
    FermixCore.Tools.TripEdit
  ]

  @builtin_tool_modules [
    FermixCore.Tools.Shell,
    FermixCore.Tools.FileRead,
    FermixCore.Tools.ViewImage,
    FermixCore.Tools.FileWrite,
    FermixCore.Tools.FileEdit,
    FermixCore.Tools.GlobSearch,
    FermixCore.Tools.ContentSearch,
    FermixCore.Tools.GitRead,
    FermixCore.Tools.GitWrite,
    FermixCore.Tools.WebFetch,
    FermixCore.Tools.WebSearch,
    # Seeded unconditionally; `advertise?/1` hides it from a daemon with no Brave
    # key (MILESTONE_31 §14.1) and `execute/2` repeats that guard, so a boot-time
    # seed decision would only make readiness stale until the next restart.
    FermixCore.Tools.PlaceSearch,
    FermixCore.Tools.SkillCreate,
    FermixCore.Tools.SkillReload,
    FermixCore.Tools.SkillView,
    FermixCore.Tools.SkillRun,
    FermixCore.Tools.SkillList,
    FermixCore.Tools.Subagents,
    FermixCore.Tools.ModelRoutingConfig,
    FermixCore.Tools.ToolHelp,
    FermixCore.Tools.MemoryStore,
    FermixCore.Tools.MemoryForget,
    FermixCore.Tools.MemoryRecall,
    FermixCore.Tools.CodingBrief,
    FermixCore.Tools.RecallActivity,
    # Seeded unconditionally; `advertise?/1` offers it only while a Live call in
    # the chat is up (M56 §4.4), and `execute/2` re-checks the call.
    FermixCore.Tools.VoiceCallContext,
    FermixCore.Tools.ToolResultRecall,
    FermixCore.Tools.ScheduleJob,
    FermixCore.Tools.UpdateJob,
    FermixCore.Tools.ListJobs,
    FermixCore.Tools.PauseJob,
    FermixCore.Tools.ResumeJob,
    FermixCore.Tools.RemoveJob,
    FermixCore.Tools.RunJobNow,
    FermixCore.Tools.ListJobRuns,
    FermixCore.Tools.GetJobRun,
    # Seeded unconditionally; `advertise?/1` offers it only inside a job's
    # heal run (M106 §5.5), and `execute/2` repeats that gate.
    FermixCore.Tools.JobHealRespond,
    FermixCore.Tools.MemorySourcesList,
    FermixCore.Tools.Browser,
    FermixCore.Tools.SendAttachment,
    FermixCore.Tools.React,
    # Seeded unconditionally; `advertise?/1` offers it only to a turn whose
    # app session draws chips, and `execute/2` repeats that gate.
    FermixCore.Tools.OfferReplies,
    # Seeded unconditionally; `advertise?/1` offers it only to a turn whose
    # app session draws email drafts, a mail plugin ready or none, and
    # `execute/2` repeats that gate.
    FermixCore.Tools.EmailDraft,
    # Seeded unconditionally; `advertise?/1` offers it only while a delivery
    # channel has an inbox of the owner's (M56 §4.7).
    FermixCore.Tools.SendToChannel,
    FermixCore.Tools.GenerateImage,
    FermixCore.Tools.RequestDirectoryAccess,
    # The temporal-event family; keep `@event_tool_modules` in step.
    FermixCore.Tools.EventStore,
    FermixCore.Tools.EventList,
    FermixCore.Tools.EventUpdate,
    FermixCore.Tools.EventRemove,
    FermixCore.Tools.ReminderSnooze,
    # The open-loop family; keep `@open_loop_tool_modules` in step.
    FermixCore.Tools.OpenLoopNote,
    FermixCore.Tools.OpenLoopUpdate,
    FermixCore.Tools.OpenLoopList,
    FermixCore.Tools.OpenLoopRespond,
    # The lists family; keep `@checklist_tool_modules` in step.
    FermixCore.Tools.ChecklistRead,
    FermixCore.Tools.ChecklistEdit,
    # The trips family; keep `@trip_tool_modules` in step.
    FermixCore.Tools.TripRead,
    FermixCore.Tools.TripEdit
  ]

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :transient
    }
  end

  @spec start_link(keyword()) :: :ignore
  def start_link(opts \\ []) do
    server = Keyword.get(opts, :capability_registry, CapabilityRegistry)

    Enum.each(builtin_modules(opts), fn tool_module ->
      capability = Builtin.from_tool_module(tool_module)

      case CapabilityRegistry.register(server, capability) do
        :ok ->
          :ok

        {:error, {:duplicate_name, name}} ->
          Logger.warning(
            "BuiltinSeeder: capability #{inspect(name)} already registered before " <>
              "built-in seed; leaving existing entry untouched."
          )
      end
    end)

    :ignore
  end

  # The M10 bridge tools: seeded only when tool-schema deferral is enabled
  # (off = zero residue — absent from registry, prompt, and wire).
  @bridge_tool_modules [
    FermixCore.Tools.ToolSearch,
    FermixCore.Tools.ToolDescribe,
    FermixCore.Tools.ToolCall
  ]

  # Computer use: the single tool is seeded only when `ComputerUse.ready?()`
  # (enabled + sidecar installed + OS permissions granted), or on a primary that
  # may drive a computer's screen (`ComputerUse.drives_computers?/1`, M97 §6.4),
  # where each turn offers it only while a screen is in reach (its
  # `advertise?/1`). Neither = zero residue: the LLM never sees a tool it cannot
  # run. Re-evaluated each boot, which (with the save+restart enable flow) is the
  # readiness-transition trigger.
  @computer_use_tool_modules [FermixCore.Tools.ComputerUse]

  # Meetings notetaker (MILESTONE_21 C2 §14.1): seeded only when
  # `Meetings.offered?/1` — the subsystem enabled AND a lane that can actually
  # place a meeting (the Meet sidecar installed, or the Zoom RTMS credentials
  # complete), or an Always On server, where Google Meet's refusal must reach
  # the model (M102 D5). Elsewhere a config-only enable advertises nothing, so
  # the model is never offered a notetaker that would refuse every URL.
  # Re-evaluated each boot, which (with the save+restart enable flow) is the
  # readiness transition.
  # Named as its own list so the whole-surface invariant test loops over the
  # authoritative source rather than a hand-written list of today's three tools.
  @meetings_tool_modules [
    FermixCore.Tools.JoinMeeting,
    FermixCore.Tools.LeaveMeeting,
    FermixCore.Tools.ListMeetings
  ]

  # Cues and watchers (M60 §15): seeded only when `Cues.enabled?()` —
  # `[fermix_core.cues] enabled` and memory on. Off is zero
  # residue; on, `manage_watcher` and `list_cues` are offered only on an attended
  # operator turn and `cue_history` only in a run a cue woke, each `execute/2`
  # refusing any other turn. Re-evaluated each boot, which is when the cue
  # subsystem itself starts or not.
  @cue_tool_modules [
    FermixCore.Tools.ManageWatcher,
    FermixCore.Tools.ListCues,
    FermixCore.Tools.CueHistory
  ]

  # Coding harness: seeded only when the harness is enabled (config) AND the
  # relevant vendor CLI is detected at boot — the §7.3 boot snapshot. The two run
  # tools seed per-vendor (codex_run needs `codex`, claude_code_run needs
  # `claude`); the history/manage tools seed whenever EITHER CLI is present, since
  # they operate on run history. Availability is snapshotted here: installing a
  # CLI or changing config takes effect on the next daemon restart.
  @harness_local_run_modules [
    {"codex", FermixCore.Tools.CodexRun},
    {"claude", FermixCore.Tools.ClaudeCodeRun}
  ]
  # The cloud run + its stop-tracking manage tool ride the codex CLI (cloud is a
  # `codex cloud` subcommand + ChatGPT auth), so both seed with the `codex` vendor
  # — but ONLY when `[fermix_core.harness] cloud_enabled` is true. The cloud rail
  # is off by default this release: with it off these tools never seed, so they
  # never advertise or dispatch (the manager cloud lifecycle stays in-tree, simply
  # never entered). Flip the flag + restart to revive it.
  @harness_cloud_run_modules [
    {"codex", FermixCore.Tools.CodexCloudRun},
    {"codex", FermixCore.Tools.StopTrackingCodingRun}
  ]
  @harness_history_modules [
    FermixCore.Tools.ListCodingRuns,
    FermixCore.Tools.GetCodingRun,
    FermixCore.Tools.CancelCodingRun
  ]
  @harness_tool_modules [
    FermixCore.Tools.CodexRun,
    FermixCore.Tools.CodexCloudRun,
    FermixCore.Tools.ClaudeCodeRun,
    FermixCore.Tools.ListCodingRuns,
    FermixCore.Tools.GetCodingRun,
    FermixCore.Tools.CancelCodingRun,
    FermixCore.Tools.StopTrackingCodingRun
  ]

  @doc """
  Every built-in tool module that can be seeded into the capability registry —
  the unconditional ones plus the conditionally-seeded bridge, computer-use,
  harness, and meetings tools — and two families that are never seeded: the
  phone call's in-call controls, which its backend turn builds through
  `Builtin` itself (`Agents.PhoneCallTurn`), and a voice call's window
  control (`Tools.ComputerTask`), which the call builds the same way.
  Exposed for the classification guard test that asserts every built-in has
  an explicit `policy_class` (see `FermixCore.Capabilities.Builtin`);
  membership here is about classification coverage, not whether a tool is
  seeded on a given boot.
  """
  @spec builtin_tool_modules() :: [module()]
  def builtin_tool_modules,
    do:
      @builtin_tool_modules ++
        phone_call_modules() ++
        [FermixCore.Tools.ComputerTask] ++
        @bridge_tool_modules ++
        @computer_use_tool_modules ++
        @harness_tool_modules ++ @meetings_tool_modules ++ @cue_tool_modules

  @doc """
  The temporal-event tool family (MILESTONE_30 §12.1). Exposed so the
  attended-owner invariant test gates the WHOLE feature surface rather than a
  hand-written list of today's four tools.
  """
  @spec event_tool_modules() :: [module()]
  def event_tool_modules, do: @event_tool_modules

  @doc """
  The open-loop tool family (MILESTONE_78 §07, §10). Exposed so the
  whole-surface invariant test gates EVERY member: none is offered while the
  feature is off, none outside an attended owner turn or a check-in run.
  """
  @spec open_loop_tool_modules() :: [module()]
  def open_loop_tool_modules, do: @open_loop_tool_modules

  @doc """
  The list tool family (MILESTONE_85 §11). Exposed so the whole-surface
  invariant test gates EVERY member: none is offered outside the owner's
  private turn or voice call and a job that names it.
  """
  @spec checklist_tool_modules() :: [module()]
  def checklist_tool_modules, do: @checklist_tool_modules

  @doc """
  The trip tool family (M89 §14). Exposed so the whole-surface invariant test
  gates EVERY member: none is offered outside the owner's private turn or
  voice call and a job that names it.
  """
  @spec trip_tool_modules() :: [module()]
  def trip_tool_modules, do: @trip_tool_modules

  @doc """
  The meetings notetaker tool family (MILESTONE_21 C2 §14.1). Exposed so the
  not-offered invariant test gates the WHOLE feature surface: the assertion is
  that NO member is advertised when `Meetings.offered?/1` is false, looped over
  this list, so a fourth meetings tool either joins the invariant or fails it.
  """
  @spec meetings_tool_modules() :: [module()]
  def meetings_tool_modules, do: @meetings_tool_modules

  @doc """
  The cue tool family (M60 §15), seeded only while `Cues.enabled?()`. Exposed so
  a whole-surface test asserts none of them is advertised on a turn that is
  neither an attended operator turn nor (for `cue_history`) a cue run.
  """
  @spec cue_tool_modules() :: [module()]
  def cue_tool_modules, do: @cue_tool_modules

  defp builtin_modules(opts) do
    case Keyword.fetch(opts, :tool_modules) do
      {:ok, modules} ->
        modules

      :error ->
        @builtin_tool_modules ++
          PhoneCallTools.registered() ++
          bridge_modules() ++
          computer_use_modules([]) ++
          auto_harness_modules() ++ meetings_modules(opts) ++ cue_modules()
    end
  end

  # `mix test` boots the app tree, and ConfigStore replaces `:harness` at boot
  # (defaulting `enabled: true`) while both vendor CLIs are typically on the
  # dev/CI PATH — so auto-seeding would pull the harness tools into the shared
  # test registry and perturb registry-wide tests. Suppress that on the
  # compile-time env (release-safe; the FermixOpik.enabled? pattern). Production
  # seeds normally, and `harness_modules/1` stays directly callable so the
  # gating logic is still exercised hermetically.
  defp auto_harness_modules do
    if @compiled_env == :test, do: [], else: harness_modules()
  end

  defp bridge_modules do
    if Deferral.enabled?(), do: @bridge_tool_modules, else: []
  end

  # Phone calls (M94 §06, §07): the family `PhoneCalls.Tools.modules/0`
  # names, for classification coverage. Only `phone_call` is seeded
  # (`PhoneCalls.Tools.registered/0`, `builtin_modules/1`), and always, like
  # the open-loop family, because the switch is live both ways
  # (`Management.PhoneCalls.apply_enabled/2`): a boot-time decision would leave
  # calls turned on with no tool, or turned off with no status or stop. Its `advertise?/1` offers it only on the owner's
  # attended turn, with `start` only while phone calls are on (and, while they
  # are off, status and stop only while a call holds the one-call slot); its
  # `execute/2` repeats that gate, and no catalog names it
  # (`Prompt.RuntimeSections`). The two in-call controls are never seeded: a
  # phone call's backend turn builds them itself (`Agents.PhoneCallTurn`).
  defp phone_call_modules, do: PhoneCallTools.modules()

  @doc """
  The computer-use tool, when this boot can reach a screen: its own
  (`:ready?`, `ComputerUse.ready?/0`) or a computer's (`:drives_computers?`,
  `ComputerUse.drives_computers?/1`). The second is off under `mix test`
  (compile-time env), so the shared test registry is not perturbed; a test
  passes it.
  """
  @spec computer_use_modules(keyword()) :: [module()]
  def computer_use_modules(opts) when is_list(opts) do
    ready? = Keyword.get_lazy(opts, :ready?, &ComputerUse.ready?/0)

    computers? =
      Keyword.get_lazy(opts, :drives_computers?, fn ->
        @compiled_env != :test and ComputerUse.drives_computers?()
      end)

    if ready? or computers?, do: @computer_use_tool_modules, else: []
  end

  # `opts`' `:always_on_server` stands for that fact in a test (`Meetings.meet_here/1`).
  defp meetings_modules(opts) do
    if Meetings.offered?(Keyword.take(opts, [:always_on_server])),
      do: @meetings_tool_modules,
      else: []
  end

  defp cue_modules do
    if Cues.enabled?(), do: @cue_tool_modules, else: []
  end

  @doc """
  The coding-harness tool modules that would be seeded given the current config
  and vendor detection — `[]` when the harness is disabled or no vendor CLI is
  present. The cloud run + stop-tracking tools are additionally gated on
  `cloud_enabled?` (off by default this release). Exposed (with injectable
  `:harness_enabled`/`:cloud_enabled`/`:vendor_available_fn` seams) so the
  seeding-gating test stays hermetic.
  """
  @spec harness_modules(keyword()) :: [module()]
  def harness_modules(opts \\ []) when is_list(opts) do
    if harness_enabled?(opts), do: detected_harness_modules(opts), else: []
  end

  defp harness_enabled?(opts) do
    Keyword.get_lazy(opts, :harness_enabled, &HarnessConfig.enabled?/0)
  end

  defp cloud_enabled?(opts) do
    Keyword.get_lazy(opts, :cloud_enabled, &HarnessConfig.cloud_enabled?/0)
  end

  defp detected_harness_modules(opts) do
    available? = Keyword.get(opts, :vendor_available_fn, &Vendors.available?/1)

    run_modules =
      opts
      |> run_module_specs()
      |> Enum.filter(fn {vendor, _module} -> available?.(vendor) end)
      |> Enum.map(fn {_vendor, module} -> module end)

    run_modules ++ history_modules(run_modules)
  end

  defp run_module_specs(opts) do
    if cloud_enabled?(opts) do
      @harness_local_run_modules ++ @harness_cloud_run_modules
    else
      @harness_local_run_modules
    end
  end

  defp history_modules([]), do: []
  defp history_modules(_run_modules), do: @harness_history_modules
end
