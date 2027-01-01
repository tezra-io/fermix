defmodule FermixCore.Capabilities.AccessGate do
  @moduledoc """
  The one decision about whether a command that needs the owner's consent may
  run now.

  Four kinds of capability are decided here (`gate_kind/2`). First, a plugin
  manifest marks a changing tool `"access_sensitive": true` (a car unlock); the
  flag reaches the capability as `metadata.access_sensitive?` on both plugin
  rails, and every call of it is decided.

  Second, a built-in that starts a host process the model steers
  (`metadata.host_command?`: `shell`, `git_write`, a command the owner
  declared, and `coding_run`, a local coding run) is
  decided only when the turn read outside content and Fermix cannot sandbox the
  call. The taint is rule 5's `:outside_sources` half alone: a shared Buzz
  channel does not hold one by itself, since a Buzz session answers through
  `shell`. Fermix cannot sandbox the call anywhere but macOS
  (`Sandbox.OsSandbox.seatbelt?/1` false, read through the context's
  `:os_sandbox` seam): on Linux, Landlock holds a command's files but not its
  connect to the account's service manager or session bus, which start what it
  asks for outside the sandbox (`systemd-run --user`), and on any other system
  nothing holds it. Nor can it when the command runs unconfined even on macOS
  (`metadata.host_command_confined?` false: the `codex` and `claude_code`
  presets, and the coding runs, whose vendor CLI acts with the owner's account
  authority outside the sandbox), so those are decided on every platform. A
  confined call on macOS is not decided here, as `shell` is not. A call that
  runs on one of the home's computers (`Computers.Choice`, M97 §6.4) is decided
  with that computer's system, never this host's: a confined command on a Mac
  runs, and every command on a Linux computer waits for the owner's confirm,
  whose prompt names the computer. That confirm is a yes to one call inside
  what that computer allows, never a widening of it.

  Third, a built-in whose module is a `Capabilities.ExternalEffect` (its
  capability carries `metadata.external_effect?`), whose call makes an effect
  outside the machine (`phone_call`'s `start` places a call). It is no command:
  no sandbox holds it or is asked about it, and it is no part of a job's reach
  (`check_job_tools/2`). Only the calls its module names are decided
  (`effect_call?/1`), and only in a turn that read outside content or came
  from a shared Buzz channel; then the owner confirms it in their own chat,
  reading what the module renders (`confirmation/2`, shown whole or not asked
  at all), for `@effect_ttl_ms`. A turn that cannot ask them (a voice call, a delegated
  worker, a cue or scheduled run, any turn that is not the owner's attended
  one) is refused in the kind's own sentences. Every other call goes on to
  the tool, whose own checks stay its barrier.

  `Capability.execute/3` — the single invoke boundary for the agent loop and the
  realtime voice bridge — asks `admit/3` first, and every other capability
  returns on its metadata.

  For a call decided here, in order:

    1. a delegated worker (`Temporal.Access.worker?/1`: `subagent_depth` or
       `skill_depth` above zero) is refused: no owner is in that loop;
    2. a run a cue woke (`trigger: "cue"`) is refused: it read content an
       outsider wrote, and no owner is in that loop (M60 S3);
    3. an operator scheduled run dispatches only when its job row names the tool
       (`Harness.Authorization`'s job-row allowlist, the owner's consent given
       when they set the job up);
    4. the next run of a coding-run chain dispatches, labelled `chained` (owner
       decision, "same folder only"): a finished run's follow-up turn starting
       the same coding agent in that run's own starting folder (both read from
       its ledger row), once per finished run, while the run's report is all
       the turn has read, with nothing but its task, folder, model, effort and limits
       (`chained_run?/3`). The chain stays bounded by `Harness.Continuation`'s
       depth cap;
    5. anything that is not an attended owner turn
       (`Temporal.Access.attended_operator_turn?/1`) is refused;
    6. a turn that read content someone else could have written
       (`:outside_sources`, folded by the agent loop from
       `UntrustedContent.outside_source/3`, minus the target plugin's own reads),
       or any turn from a shared Buzz channel (`Acp.Identity.multi_principal?/1`:
       other people can post there, so the request is not proof the owner asked),
       parks the exact call and asks the owner once, on the surface the turn has
       (for ACP, the owner's own chat, never the channel itself);
    7. otherwise the owner's direct request is the consent, and it runs (a
       host command reaches these rules only after outside content, so it
       parks at 6, and its prompt names what was read, never the channel).

  The fourth kind runs or is refused and never parks (M84): a `browser` call of
  `act` kind `sign_in` (`gate_kind/2`). It runs on the owner's own attended
  turn, and in an operator scheduled run whose job row names `browser` (rule
  3's consent, given when the owner set the job up); never from a delegated
  worker, a cue run, a guest's job or a shared Buzz channel
  (`sign_in_not_allowed`), and never on a voice turn (`sign_in_not_on_voice`):
  the model that read the page would phrase the question, and a page can play a
  spoken yes. On the owner's turn its own call asks them with `ask_in_call/3`
  and waits for the answer in the turn's process, since the pane task, its refs
  and its tab end with the turn. A scheduled run's asks no one
  (`job_sign_in?/1`): the login typed is one the owner saved in the Fermix app
  for the page's own site, and a job naming `browser` is set up, changed or
  started only from a turn that could sign in itself (`check_job_tools/3`).
  When that turn read outside content, setting such a job up or changing its
  task asks the owner first, in the call (`confirm_sign_in_job/4`), with
  Always allow as a third answer, which turns that question off.
  Every confirm and deny path answers a waiting record by message
  (`confirm_in_call/2`, `deny/2`, `always_in_call/2`) instead of running a
  recorded call.

  A job that names no tools gets every tool, so where its runs could reach a
  host command this turn could not run itself, it is the owner's to allow
  (owner decision, `every_tool_job_owners_to_allow?/1`): on their own turn,
  setting it up, changing it, resuming it or running it now asks them first,
  in the call, each time (`job_tools_verdict/3`, then
  `confirm_every_tool_job/4`). The question shows the job's name, schedule,
  skill and task, each as literal text, in one chat message, and offers no
  Always allow. Any other turn is refused, a shared Buzz channel's included,
  and a new job is told to name its tools. On such a turn of the owner's,
  whatever the home's `every_tool_jobs` says, `schedule_job` instead gives a
  new job bound to a skill that lists its own tools exactly that list, asking
  no one, when the whole list passes every check a list the model named
  would and names no tool that gives the job's runs on this computer
  something a job with no list never has (`job_consent_tool?/2`: the
  browser's sign-in, an access-sensitive command, a coding-harness tool);
  otherwise the job is asked about or refused as above. A host command is no
  such tool, which leaves one known limit: a job whose list names a confined
  command (`shell`, `git_write`) may run it after outside content on a Linux
  computer of the same home, where a job with no list is refused it.

  Two related questions live here too: `owner_consent_turn?/1`, whether a turn
  may change what a watcher reads or what a task may do (with
  `owner_private_turn?/1`, the same less its taint condition), and
  `check_attended/2`, the execution check of a tool offered only on an
  attended owner turn.

  A parked call is confirmed only by the owner — `/confirm` (a tap or an app
  card) on their chat, the gateway's owner-inbox delivery, or a spoken yes the
  voice session binds to the daemon's record — and `confirm/2` then runs exactly
  the recorded call. The model never sees the token and never supplies the
  confirmation. Whether a prompt is still live is the channel confirmations
  store's answer (it dedupes per origin), so a call parked again after a `/deny`
  or an expired token prompts afresh against the same record.

  Once a turn's call is parked, that turn may run nothing else while the owner
  decides: the held result carries `access_waiting: true`, the agent loop stamps
  `:access_waiting` on its context from it (the rest of the same step included),
  the Realtime session stamps it while its call's record waits (`waiting?/1`),
  and every capability is then refused here. The content that made the gate ask
  must not be able to answer the owner's prompt itself — click the app card or
  the Telegram button, drive a signed-in chat tab, or play a spoken "yes".

  Every held or refused call is still one model tool call, so it emits exactly
  one `[:fermix, :tool, :exec]` event under the capability's name, with
  `access_gate` naming the outcome and a typed `policy_enforcement` marker that
  proves the executor never ran. A dispatched call is labelled through the
  context (`access_gate`: `direct`, `scheduled` or `confirmed`), which the single
  emitter copies into the executor's own event.
  """

  require Logger

  alias FermixCore.Acp.Identity
  alias FermixCore.Capabilities.AccessGate.Pending
  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.ExternalEffect
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Computers.Computer
  alias FermixCore.Cues.MandateGate
  alias FermixCore.Harness.Authorization
  alias FermixCore.Harness.Ledger
  alias FermixCore.Jobs.EveryToolJobs
  alias FermixCore.Jobs.SignInConfirm
  alias FermixCore.Memory.Repo
  alias FermixCore.Sandbox.CommandTool
  alias FermixCore.Sandbox.OsSandbox
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Temporal.Access
  alias FermixCore.Timeouts
  alias FermixCore.Tools.Browser
  alias FermixCore.Tools.HarnessSupport
  alias FermixCore.Tools.RequestDirectoryAccess
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  @max_args_chars 300
  # A computer's system as `OsSandbox`'s platform seam names it.
  @computer_os %{macos: {:unix, :darwin}, linux: {:unix, :linux}}
  # What the owner is shown of a host command (`shown_command/1`: the command or
  # a coding run's task, every other argument a coding run hands its vendor CLI,
  # the folder) past this is not shown; the call is refused rather than parked on
  # a command the owner cannot read in full.
  @max_command_chars 2_000
  @max_outcome_chars 400
  @max_source_labels 5
  @max_job_name_chars 60
  # A question about a job is one chat message wherever it is sent, so its
  # answer sits under the whole of it: a Telegram card, the tightest, carries
  # 1,400 UTF-16 units, the approval line under the question included. Counted
  # in bytes, which a text never has fewer of than UTF-16 units.
  @max_job_question_bytes 1_000
  # The stamp a decided call carries once a scheduled run's job row let it
  # through (`dispatch_label/1`), which `job_sign_in?/1` reads back.
  @scheduled_label "scheduled"
  @after_confirm "Once you confirm, Fermix runs exactly this command."
  @after_confirm_in_call "Fermix goes ahead only once you confirm."
  # What a card says of its third answer where an app draws it as a button
  # (`always_card_lines/1`).
  @always_card_line "Always allow, or /always, approves and stops this question."
  # An effect outside the machine: the owner reads a whole rendering (a phone
  # call's brief) before answering, so its confirmation waits longer than a
  # command's 60 seconds, and is refused rather than cut when it cannot be
  # shown whole in one message (a chat message carries about 4,000 characters,
  # the reason and the approval line included).
  @effect_ttl_ms 5 * 60_000
  @max_effect_chars 3_500

  @affirmatives MapSet.new(
                  ~w(yes yeah yep yup confirm confirmed) ++
                    ["yes please", "go ahead", "do it", "yes do it", "yes go ahead"]
                )

  # What a confirmed call runs with. The last four are what a host command reads
  # to run where the turn's call would have: its folder (`:cwd`), the sandbox
  # the context named (`:sandbox_config`; a chat turn names none and reads the
  # live one), an ACP session's env and the platform seam (`:os_sandbox`). They
  # are frozen at park time, so a sandbox mode or cwd changed after parking does
  # not reach the confirmed run — acceptable for a one-shot owner confirmation
  # that must come within 60 s. `Pending` holds the snapshot while the record
  # waits, while it runs, and in its done tombstone for another 60 s; it drops
  # an expired record only when it next handles a call, so an idle store keeps
  # the last snapshot in memory until then (`Pending.format_status/1` redacts
  # it from crash reports and `:sys.get_status/1`).
  @snapshot_keys [
    :session_id,
    :parent_session,
    # The owner request's identity (`Agents.RequestIdentity`): a confirmed
    # call is still the request that asked for it.
    :request_id,
    :agent_name,
    :redact_values,
    :conversation_key,
    :capability_registry,
    :computer_use_origin,
    :cwd,
    :sandbox_config,
    :session_env,
    :os_sandbox
  ]

  # What a confirmed coding run (`coding_run`) reads beyond those to start as
  # the turn's would have (`Harness.Authorization`, `Tools.CodingRun`,
  # `Harness.Delivery`): the attended-turn proof and the
  # vendor-config acknowledgment's surface (`:reply_fn`, `:approval_fn`,
  # `:chat_type`, `:private_approval_button?`), where the outcome reports back
  # (`:conversation_store`, `:memory_repo`), the chain depth and finished run
  # (`:harness_continuation_depth`, `:harness_run_id`), what the turn had read
  # (`:outside_sources`, which an acknowledgment hands on so the request it
  # re-runs is the same request), and the manager, list and executable seams
  # (`:harness_manager`, `:harness_adapters`, `:find_executable`).
  # `Pending.format_status/1` redacts the whole snapshot.
  @harness_snapshot_keys [
    :reply_fn,
    :approval_fn,
    :chat_type,
    :private_approval_button?,
    :conversation_store,
    :memory_repo,
    :harness_continuation_depth,
    :harness_run_id,
    :outside_sources,
    :harness_manager,
    :harness_adapters,
    :find_executable
  ]

  @type surface :: :voice | :this_chat | :owner_inbox
  @type refusal ::
          :worker
          | :cue_run
          | :unattended
          | :scheduled
          | :not_allowlisted
          | :no_surface
          | :voice_surface
          | :sign_in_not_allowed
          | :sign_in_not_on_voice
  @type decision :: :dispatch | :chained | {:confirm, surface()} | {:refuse, refusal()}
  @type gate_kind :: :access_sensitive | :host_command | :external_effect | :sign_in | nil
  # What a job tool does to a job, and the question the owner is owed first.
  @type job_change :: :set_up | :changed | :run_now | :resumed
  @type job_question :: :none | :every_tool
  @type in_call_result ::
          {:ok, :confirmed | :always}
          | {:error, :denied | :unanswered | {:not_delivered, term()}}

  @doc """
  Called by `Capability.execute/3` before the executor. `{:dispatch, context}`
  runs the executor with a labelled context; `{:held, result}` is the tool result
  the caller returns instead, and the executor is never called. A result that
  parked the call for the owner carries `access_waiting: true`. Under
  `:access_waiting` every capability is held, flagged or not.

  A run a cue woke (`trigger: "cue"`) meets `Cues.MandateGate` first (M60
  §10.5): it decides the run's mandate calls (checked, recorded and, when
  allowed in `auto` mode, run there on the normalised arguments, so its
  `{:held, result}` then carries the executor's own result), refuses a call
  outside the run's tool set, and keeps a mandated run's file tools inside the
  job's skill folder. Everything else, and every other run, goes on to the
  clauses below unchanged.
  """
  @spec admit(Capability.t(), map(), map()) :: {:dispatch, map()} | {:held, Tool.tool_result()}
  def admit(%Capability{} = capability, args, %{trigger: "cue"} = context) when is_map(args) do
    case MandateGate.admit(capability, args, context) do
      :not_mandated -> admit_standard(capability, args, context)
      decided -> decided
    end
  end

  def admit(%Capability{} = capability, args, context) when is_map(args) and is_map(context),
    do: admit_standard(capability, args, context)

  defp admit_standard(%Capability{} = capability, args, %{access_waiting: true} = context) do
    Logger.info("access_gate: #{capability.name} refused, a parked call is waiting")

    hold(
      %{capability: capability, args: args, context: context},
      waiting_text(waiting_effect(context)),
      "refused_waiting"
    )
  end

  defp admit_standard(%Capability{} = capability, args, context) do
    if gated?(capability, args, context) do
      call = %{capability: capability, args: args, context: context}

      case Map.fetch(context, :access_confirmed) do
        {:ok, digest} -> admit_confirmed(call, digest)
        :error -> apply_decision(decide(capability, context, args), call)
      end
    else
      {:dispatch, context}
    end
  end

  # What waits for the owner, when it is an effect outside the machine: its
  # module's name for one, read from the record this turn parked. Anything
  # else that waits (a command, or nothing this store can name) is `:none`.
  defp waiting_effect(context) do
    with session_id when is_binary(session_id) <- Map.get(context, :session_id),
         {:ok, id} <- Pending.pending_from(session_id, pending(context)),
         {:ok, tool} <- Pending.tool(id, pending(context)),
         {:ok, capability} <- CapabilityRegistry.find(registry(context), tool),
         :external_effect <- gate_kind(capability, %{}) do
      {:ok, effect_module!(capability).effect_name()}
    else
      _command_or_none -> :none
    end
  end

  defp registry(context), do: Map.get(context, :capability_registry) || CapabilityRegistry

  @doc """
  Whether a call `admit/3` decides here (any of the moduledoc's four kinds) may
  run now in `context`, must wait for the owner on a surface, or is refused.
  `args` are the call's arguments; without them (a job's tools, checked before
  any call) a call is never the next run of a chain. Pure apart from the job-row read a
  scheduled run makes and the link resolution a chained run's folder takes.
  """
  @spec decide(Capability.t(), map(), map()) :: decision()
  def decide(%Capability{} = capability, context, args \\ %{})
      when is_map(context) and is_map(args) do
    case gate_kind(capability, args) do
      :sign_in -> sign_in_decision(context)
      :external_effect -> effect_decision(capability, context)
      _command -> command_decision(capability, context, args)
    end
  end

  defp command_decision(capability, context, args) do
    cond do
      Access.worker?(context) -> {:refuse, :worker}
      cue_run?(context) -> {:refuse, :cue_run}
      scheduled_operator?(context) -> scheduled_decision(capability.name, context)
      chained_run?(capability, args, context) -> :chained
      not Access.attended_operator_turn?(context) -> {:refuse, :unattended}
      tainted?(capability, context) -> confirm_on(surface(context))
      true -> :dispatch
    end
  end

  @doc """
  Whether the turn in `context` is the owner's consent to change what a watcher
  reads or what a task may do (M60 S6). All must hold:

    * an attended owner turn (`Temporal.Access.attended_operator_turn?/1`) and
      no delegated worker of one;
    * not a scheduled run of any kind (`Harness.Authorization.scheduled?/1`),
      and never a context a cue woke (`trigger: "cue"`);
    * a private chat: `chat_type` is a direct-message label
      (`Tools.RequestDirectoryAccess.private_chat?/1`), so an absent label (a
      Slack channel mention carries none) counts as shared; or the owner's own
      paired device (the phone or the Mac app), whose channels carry no label
      because they hold no other kind of chat;
    * not a shared Buzz session (`Acp.Identity.multi_principal?/1`);
    * the turn read nothing someone else could have written: `:outside_sources`
      is an empty set. A context the loop never stamped is not consent.

  Asked by `manage_watcher` for every change but a `drop` example, and by
  `update_job` on a job a watcher wakes. It is `owner_private_turn?/1` and
  read-nothing.
  """
  @spec owner_consent_turn?(map()) :: boolean()
  def owner_consent_turn?(context) when is_map(context) do
    owner_private_turn?(context) and read_nothing?(context)
  end

  @doc """
  Whether `context` is the owner's own attended turn in a private chat, whatever
  it has read: every condition of `owner_consent_turn?/1` except the last.
  `manage_watcher` asks it for a `drop` example, which a tainted private turn
  may add, and `OpenLoops.Access` builds its own private turn on it.
  """
  @spec owner_private_turn?(map()) :: boolean()
  def owner_private_turn?(context) when is_map(context) do
    Access.attended_operator_turn?(context) and
      not Access.worker?(context) and
      not Authorization.scheduled?(context) and
      not cue_run?(context) and
      private_chat?(context) and
      not shared_channel?(context)
  end

  @doc """
  The execution check of a tool offered only on an attended owner turn
  (`manage_watcher`, `list_cues`). Advertisement is never the only barrier, so
  the tool's `execute/2` asks this too, as `recall_activity` re-checks its gate;
  its `advertise?/1` asks `Temporal.Access.attended_operator_turn?/1`, the same
  predicate. Any other turn (a scheduled or cue run, a worker, a guest) gets the
  refusal sentence, naming the tool so the trace shows which call was denied.
  """
  @spec check_attended(String.t(), map()) :: :ok | {:error, String.t()}
  def check_attended(tool, context) when is_binary(tool) and tool != "" and is_map(context) do
    if Access.attended_operator_turn?(context) do
      :ok
    else
      {:error,
       "#{tool} is available only when the owner asks in their own chat, the Fermix " <>
         "app or by voice."}
    end
  end

  @doc """
  Run a parked call the owner confirmed, once. Re-resolves the capability, which
  must still be a command of either kind on the same plugin and auth profile (a
  built-in host command has neither). Returns a short sentence for the owner
  either way.
  """
  @spec confirm(String.t(), GenServer.server()) :: {:ok, String.t()} | {:error, String.t()}
  def confirm(id, pending \\ Pending) when is_binary(id) do
    case Pending.take(id, pending) do
      {:ok, record} ->
        run_confirmed(record, pending)

      :error ->
        Logger.info("access_gate: confirm of intent #{id} found no waiting request")
        {:error, "that request expired or was already handled"}
    end
  end

  @doc """
  Which kind of call `admit/3` decides here, from the capability and the call's
  arguments: a plugin command flagged access-sensitive, a built-in effect
  outside the machine, a built-in host command, the built-in `browser` tool's
  `act` of kind `sign_in` (matched on the tool module, so no plugin tool of
  that name is one), or none.
  """
  @spec gate_kind(Capability.t(), map()) :: gate_kind()
  def gate_kind(%Capability{metadata: %{tool_module: Browser}}, %{"kind" => "sign_in"}),
    do: :sign_in

  def gate_kind(%Capability{metadata: %{access_sensitive?: true}}, args) when is_map(args),
    do: :access_sensitive

  def gate_kind(%Capability{metadata: %{external_effect?: true}}, args) when is_map(args),
    do: :external_effect

  def gate_kind(%Capability{metadata: %{host_command?: true}}, args) when is_map(args),
    do: :host_command

  def gate_kind(%Capability{}, args) when is_map(args), do: nil

  @doc """
  Ask the owner from inside a call and wait there for the answer (M84, the
  sign-in's approval). `prompt` is the whole question, its values already
  through `visible/1`; it is made `visible/1` again as one line, the approval
  line follows, and it goes out on the turn's surface as a parked call's prompt
  does: this chat (`approval_fn`, then `reply_fn`'s `{:approval_prompt, text,
  token}`) or the owner's own inbox (`owner_inbox_approval_fn`, the request
  marked `in_call: true`). A question of several lines is a list of them, each
  made `visible/1` on its own, so no value in one can start another.

  `opts`: `always: true` offers Always allow as a third answer
  (`always_in_call/2`, which answers `{:ok, :always}`): the approval line
  names `/always` too, this chat is sent the prompt as a spec whose
  `actions` carry the three answers' words (`always_actions/0`), and the
  inbox request is marked `always: true`. Without it the question offers
  none, and `always_in_call/2` leaves it waiting.

  The record (`Pending.park_in_call/3`, in the context's `:access_pending`
  store) names this process, which then waits at most `timeout_ms`, no longer
  than the confirmation window (`Pending.ttl_ms/0`; a longer bound raises), for
  `{:access_answer, id, :confirmed | :denied}` from a confirm or deny path. The
  deadline is `{:access_timeout, id}`, sent to this process by its own timer,
  and its firing is routed through `Timeouts.expired/3` as `:sign_in_approval`.

  A stopped turn never returns from here: `/stop` kills the turn's task, this
  call included, and the store's monitor drops the record, so a later answer
  finds nothing waiting. `{:error, {:not_delivered, reason}}` when the owner
  could not be asked (`:no_surface`, `:voice`, `:too_many_pending`, the owner
  inbox's own reason, or `{:send_failed, reason}` when this chat refused the
  prompt); the record is dropped first.
  """
  @spec ask_in_call(String.t() | [String.t(), ...], map(), pos_integer(), keyword()) ::
          in_call_result()
  def ask_in_call(prompt, context, timeout_ms, opts \\ [])
      when (is_binary(prompt) or is_list(prompt)) and is_map(context) and is_integer(timeout_ms) and
             timeout_ms > 0 and is_list(opts) do
    if timeout_ms > Pending.ttl_ms(),
      do: raise(ArgumentError, "ask_in_call waits at most #{Pending.ttl_ms()} ms")

    always = Keyword.get(opts, :always, false)
    unless is_boolean(always), do: raise(ArgumentError, "always must be a boolean")
    question = question_text(prompt)

    with {:ok, surface} <- in_call_surface(context),
         {:ok, id} <- park_in_call(context, always),
         :ok <- deliver_in_call(surface, id, question, context, always) do
      await_answer(id, context, timeout_ms)
    end
  end

  # The question as it goes out: one line, or one per element of a list, each
  # made `visible/1` alone. An empty question, or an empty line of one, raises.
  defp question_text(prompt) when is_binary(prompt) and prompt != "", do: visible(prompt)

  defp question_text([_ | _] = lines) do
    unless Enum.all?(lines, &(is_binary(&1) and &1 != "")),
      do: raise(ArgumentError, "every line of a question is a non-empty string")

    Enum.map_join(lines, "\n", &visible/1)
  end

  defp question_text(prompt),
    do: raise(ArgumentError, "a question is a non-empty string or list: #{inspect(prompt)}")

  @doc """
  The owner's yes to a call waiting in `ask_in_call/3`: its process is answered
  `:confirmed` and its record ends. `{:error, :not_in_call}` when `id` names no
  such live wait: a parked call, which `confirm/2` runs, or a wait that ended.
  """
  @spec confirm_in_call(String.t(), GenServer.server()) :: :ok | {:error, :not_in_call}
  def confirm_in_call(id, pending \\ Pending) when is_binary(id) do
    case Pending.answer_in_call(id, pending) do
      :ok ->
        Logger.info("access_gate: intent #{id} confirmed in its call")
        :ok

      {:error, :not_in_call} ->
        {:error, :not_in_call}
    end
  end

  @doc """
  The owner's Always allow to a call waiting in `ask_in_call/4` that offers
  it: its process is answered `:always` and its record ends.
  `{:error, :not_offered}` when the waiting call offers no Always allow (a
  sign-in's): nothing changes, and it keeps waiting for a yes or a no.
  `{:error, :not_in_call}` when `id` names no such live wait.
  """
  @spec always_in_call(String.t(), GenServer.server()) ::
          :ok | {:error, :not_offered | :not_in_call}
  def always_in_call(id, pending \\ Pending) when is_binary(id) do
    case Pending.always_in_call(id, pending) do
      :ok ->
        Logger.info("access_gate: intent #{id} always allowed in its call")
        :ok

      {:error, reason} when reason in [:not_offered, :not_in_call] ->
        {:error, reason}
    end
  end

  @doc "Whether `id` names a call waiting in `ask_in_call/4` that offers Always allow."
  @spec offers_always?(String.t(), GenServer.server()) :: boolean()
  def offers_always?(id, pending \\ Pending) when is_binary(id),
    do: Pending.offers_always?(id, pending)

  @doc """
  The words of the three answers a question that offers Always allow shows
  where a chat draws buttons: the two-button prompt's Approve and Deny, and
  Always allow.
  """
  @spec always_actions() :: %{confirm: String.t(), deny: String.t(), always_allow: String.t()}
  def always_actions, do: %{confirm: "Approve", deny: "Deny", always_allow: "Always allow"}

  @doc """
  The lines a question that offers Always allow shows where an app draws its
  answers as buttons (`FermixChannels.Companion.Output.approval/1`), in
  place of the spec's `text`, which ends with a chat's line on how to type
  an answer: `prompt`, the question, then one sentence on the third answer.
  The sentence names `/always` too, which an app that draws no third button
  still takes typed.
  """
  @spec always_card_lines(String.t()) :: [String.t()]
  def always_card_lines(prompt) when is_binary(prompt) and prompt != "",
    do: [prompt, @always_card_line]

  @doc """
  The owner's no, from any deny path, answered with the kind of request it
  reached: a call waiting in `ask_in_call/3` is answered `:denied` at once
  (`{:ok, :in_call}`; its turn tells the owner the outcome), and a parked call
  still waiting is dropped (`{:ok, :parked}`), so nothing of it can run and a
  call parked again asks afresh. `{:error, :not_found}` when nothing waits
  under `id`.
  """
  @spec deny(String.t(), GenServer.server()) ::
          {:ok, :in_call | :parked} | {:error, :not_found}
  def deny(id, pending \\ Pending) when is_binary(id) do
    case Pending.deny(id, pending) do
      {:ok, kind} ->
        Logger.info("access_gate: intent #{id} denied (#{kind})")
        {:ok, kind}

      {:error, :not_found} ->
        Logger.info("access_gate: deny of intent #{id} found no waiting request")
        {:error, :not_found}
    end
  end

  @doc """
  Settle a spoken answer to a parked voice call. Only a whole-utterance yes
  confirms; anything else drops the record so nothing runs.
  """
  @spec answer_spoken(String.t(), String.t(), GenServer.server()) ::
          {:confirmed, String.t()} | :declined
  def answer_spoken(id, text, pending \\ Pending) when is_binary(id) and is_binary(text) do
    if affirmative?(text) do
      {:confirmed, id}
    else
      Logger.info("access_gate: intent #{id} declined by voice")
      :ok = Pending.discard(id, pending)
      :declined
    end
  end

  @doc """
  Whether a call the turn (or voice call) in `context` parked still waits on the
  owner. While it does, that call may run nothing else: the Realtime session
  stamps `:access_waiting` from it and `admit/3` refuses every call.
  """
  @spec waiting?(map()) :: boolean()
  def waiting?(context) when is_map(context) do
    case Map.get(context, :session_id) do
      session_id when is_binary(session_id) ->
        Pending.pending_from(session_id, pending(context)) != :none

      _no_session ->
        false
    end
  end

  @doc """
  The owner's confirm line, shared by the in-chat prompt and the owner-inbox
  delivery: the one token-visibility rule, and a promise that matches what
  happens. For a parked call (`:parked`) the daemon runs the command and
  nothing resumes; for a call waiting in `ask_in_call/3` (`:in_call`) that call
  goes ahead only on a yes; for a parked effect outside the machine
  (`{:effect, promise}`) the line ends with what its own rendering promises,
  and says the longer window it waits for. `opts`: `always: true` names
  `/always` beside `/confirm`, for a call waiting in `ask_in_call/4` that
  offers it.
  """
  @spec approval_line(
          String.t(),
          map(),
          :parked | :in_call | {:effect, String.t()},
          keyword()
        ) :: String.t()
  def approval_line(token, context, kind \\ :parked, opts \\ [])
      when is_binary(token) and is_map(context) and is_list(opts) do
    always = Keyword.get(opts, :always, false)

    if always and kind != :in_call,
      do: raise(ArgumentError, "only a call waiting in ask_in_call/4 offers always")

    RequestDirectoryAccess.approval_line(token, context, after_confirm(kind), expires(kind),
      always: always
    )
  end

  defp after_confirm(:parked), do: @after_confirm
  defp after_confirm(:in_call), do: @after_confirm_in_call
  defp after_confirm({:effect, promise}) when is_binary(promise), do: promise

  defp expires({:effect, _promise}), do: effect_window()
  defp expires(kind) when kind in [:parked, :in_call], do: "60s"

  defp effect_window, do: "#{div(@effect_ttl_ms, 60_000)} minutes"

  @doc "How long the owner has to confirm an effect outside the machine, in milliseconds."
  @spec effect_ttl_ms() :: pos_integer()
  def effect_ttl_ms, do: @effect_ttl_ms

  @doc """
  Control, format and line-separator characters (a line break, a bidi
  override, a zero-width space) shown as escapes, so a value cannot forge a
  line of an owner's prompt or reorder what the owner reads. Every value a
  prompt quotes goes through it.
  """
  @spec visible(String.t()) :: String.t()
  def visible(text) when is_binary(text),
    do: String.replace(text, ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, &escaped/1)

  @doc """
  Whether a spoken utterance is, as a whole, a yes. Lower-cased, punctuation
  removed, then matched against a closed English set, so "yes, but first…" and
  an echoed "say yes to confirm" are not a yes. Fails closed.
  """
  @spec affirmative?(String.t()) :: boolean()
  def affirmative?(text) when is_binary(text) do
    normalized =
      text
      |> String.downcase()
      |> String.replace(~r/[\p{P}]+/u, " ")
      |> String.split()
      |> Enum.join(" ")

    MapSet.member?(@affirmatives, normalized)
  end

  @doc """
  For `schedule_job`, `update_job`, `resume_job` and `run_job_now`: a job naming
  a tool this gate decides in `context` (a flagged tool; a host command where
  the kernel does not hold it, from a tainted turn) may be set up, changed,
  resumed or run now only from a turn that would run that tool directly.

  So may a job of the owner's naming `browser`, whose runs sign in to websites
  unasked: only from a turn that could sign in itself, which is the owner's
  own attended turn, a voice turn included (it is refused a sign-in of its own
  only because the question is not asked aloud, and a job's sign-in asks no
  one), or a run of a job that itself names `browser`. What the turn read does
  not count, as it does not for a sign-in of the turn's own: a turn reads a
  job's last run before it changes the job, and a Computer History note is in
  the turn before its first word. Whose job it is decides, not who asks:
  `job_trust` is the trust the job runs at, an existing job's own
  (`check_job_access/2` hands it on) or, for a job being set up, the caller's
  (`Registry.run_trust/1`, the default). A guest's job never signs in, so it
  is set up, changed and started as before.

  A job can also reach host commands its list does not name: an empty list is
  the full operator surface (`Jobs.Runner` narrows `[]` to nil), and a job that
  can run now or resume a job (`run_job_now`, `resume_job`) can start, from its
  clean run, an existing job that names any tool. A job that can start a skill
  (`skill_run`, or a skill capability by name) or set up or change a job
  (`schedule_job`, `update_job`) hands on at most its own tools (the skill's
  worker meets the run's surface, and so does a job the run sets up or
  changes), and is counted the same way. Such a job counts as naming every host
  command, so a tainted turn where commands are not confined cannot launder one
  through it. A `subagents` worker takes the job's own list and widens nothing.
  Unknown names and every other tool pass.

  This is the answer for a caller that asks the owner nothing (a watcher's
  follow-up): `job_tools_verdict/3` with the one question it may find owed
  refused instead.
  """
  @spec check_job_tools([String.t()], map(), :operator | :guest | nil) ::
          :ok | {:error, String.t()}
  def check_job_tools(names, context, job_trust \\ nil)
      when is_list(names) and is_map(context) and job_trust in [:operator, :guest, nil] do
    case job_tools_verdict(names, context, job_trust: job_trust, ask: false) do
      {:ok, :none} -> :ok
      {:error, sentence} -> {:error, sentence}
    end
  end

  @job_changes [:set_up, :changed, :run_now, :resumed]

  @doc """
  `check_job_tools/3`'s decision for `schedule_job`, `update_job`,
  `run_job_now` and `resume_job`, which can put a question to the owner: the
  refusal, or the question the owner is owed before the call goes ahead, which
  the caller hands to `confirm_every_tool_job/4` once every other check of
  the call has passed.

  The one question is `:every_tool`, about a job that names no tools where its
  runs could reach a host command this turn could not run itself. It is owed
  on the owner's own turn alone (`every_tool_job_owners_to_allow?/1`): one
  where each such command would wait for their confirmation (`decide/3`
  answers `{:confirm, surface}`, or finds no surface to ask on), outside a
  shared Buzz channel, where other people post. Every other turn is refused
  in the change's own sentence, which tells a new job to name its tools; so
  is the owner's turn in a home set never to ask (`Jobs.EveryToolJobs`, for
  one where nobody can answer). `schedule_job` asks this of the list it
  chose: a new job bound to a skill that lists its tools may hold that list
  instead of none, and is then judged on it, as any named list is.

  Where such a command is held, a list that names a tool which widens it
  (`skill_run`, a skill by name, a job tool) is refused on every turn, the
  owner's included, naming those tools.

  `opts`: `:job_trust`, as `check_job_tools/3` takes it; `:change`
  (`:set_up`, the default, `:changed`, `:run_now` or `:resumed`), which picks
  the sentences; `ask: false` for a caller that cannot ask, which is refused
  where the question would be owed.
  """
  @spec job_tools_verdict([String.t()], map(), keyword()) ::
          {:ok, job_question()} | {:error, String.t()}
  def job_tools_verdict(names, context, opts \\ [])
      when is_list(names) and is_map(context) and is_list(opts) do
    job_trust = Keyword.get(opts, :job_trust)
    change = Keyword.get(opts, :change, :set_up)
    ask = Keyword.get(opts, :ask, true)

    unless job_trust in [:operator, :guest, nil] and change in @job_changes and is_boolean(ask),
      do: raise(ArgumentError, "bad options: #{inspect(opts)}")

    registry = registry(context)
    trust = job_trust || CapabilityRegistry.run_trust(context)

    case Enum.find(names, &blocked_job_tool?(registry, &1, context, trust)) do
      nil -> wider_surface_verdict(registry, names, context, {change, ask})
      name -> {:error, job_refusal(registry, name)}
    end
  end

  # A job reaches host commands its list does not name when it names no tools,
  # or names one that widens it, wherever this turn could not run one of them
  # itself (`held_for_job?/2`).
  defp wider_surface_verdict(registry, names, context, {change, ask}) do
    held = held_commands(registry, context)

    cond do
      held == [] -> {:ok, :none}
      names == [] -> every_tool_verdict(held, context, {change, ask})
      true -> widening_verdict(registry, names, change)
    end
  end

  defp widening_verdict(registry, names, change) do
    case Enum.filter(names, &widens?(registry, &1)) do
      [] -> {:ok, :none}
      widening -> {:error, widening_refusal(change, widening)}
    end
  end

  defp every_tool_verdict(held, context, {change, ask}) do
    if ask and owners_to_allow?(held, context) and EveryToolJobs.mode(context) == :ask,
      do: {:ok, :every_tool},
      else: {:error, every_tool_refusal(change)}
  end

  @doc """
  Whether, on the turn in `context`, a job that names no tools is the owner's
  to allow: its runs could reach a host command this turn could not run
  itself (one is held for jobs here), and the turn is the owner's own, where
  each such command would wait for their confirmation or finds no surface to
  ask them on, outside a shared Buzz channel. A delegated worker, a cue or
  scheduled run, an unattended turn and a guest's are refused such a command,
  so none of them is the owner's; a turn that read nothing, or a Mac where
  every command is confined, holds none.

  What the home's `every_tool_jobs` says does not count here:
  `job_tools_verdict/3` asks the owner on such a turn, or refuses where the
  setting says never to ask, and `schedule_job` may give a job bound to a
  skill that lists its tools that list instead.
  """
  @spec every_tool_job_owners_to_allow?(map()) :: boolean()
  def every_tool_job_owners_to_allow?(context) when is_map(context),
    do: owners_to_allow?(held_commands(registry(context), context), context)

  # The one definition, from the commands held for jobs on this turn
  # (`held_commands/2`), which the verdict computes once and hands in.
  defp owners_to_allow?([], _context), do: false
  defp owners_to_allow?(held, context), do: owner_turn?(held, context)

  @doc """
  Whether naming `name` on a job gives its runs on this computer something a
  job with no list never has, so only the owner's own words may put it on a
  job's list: the built-in `browser` (matched on its module, as the job rule
  matches it), whose runs sign in to websites with the owner's saved logins
  and ask no one; an access-sensitive command (`gate_kind/2`), which a run of
  a job naming it runs unasked; and a coding-harness tool (a built-in whose
  module's `category/0` is `:harness`, carried as `metadata.category`), which
  `Harness.Authorization` lets a scheduled run call only when its job row
  names it. Neither what the turn read nor the `confirm_sign_in_jobs` setting
  counts. A name no capability carries is not one. `schedule_job` never gives
  a job a skill's list that holds one.

  A host command is not one (owner decision). Where one is held on the turn
  that sets the job up, `job_tools_verdict/3` keeps a list naming it off; on
  a Mac, where the kernel holds a confined command, a job with no list runs it
  too. The known limit: a job whose row names a confined command (`shell`,
  `git_write`, a confined declared command) may run it after outside content
  on a Linux computer of the same home, where a job with no list is refused
  it.
  """
  @spec job_consent_tool?(String.t(), map()) :: boolean()
  def job_consent_tool?(name, context) when is_binary(name) and is_map(context) do
    case CapabilityRegistry.find(registry(context), name) do
      {:ok, %Capability{metadata: %{tool_module: Browser}}} -> true
      {:ok, %Capability{metadata: %{category: :harness}}} -> true
      {:ok, %Capability{} = capability} -> gate_kind(capability, %{}) == :access_sensitive
      :error -> false
    end
  end

  # The owner's own turn, read from the commands the job could reach: each
  # would wait for the owner's confirmation here, or finds no surface to ask
  # them on. A worker, a cue or scheduled run and an unattended turn are
  # refused one, so none of them is the owner's; nor is a turn in a shared
  # Buzz channel, where a request is no proof the owner asked.
  defp owner_turn?(held, context) do
    not shared_channel?(context) and
      Enum.all?(held, fn capability ->
        case decide(capability, context) do
          {:confirm, _surface} -> true
          {:refuse, :no_surface} -> true
          _refused -> false
        end
      end)
  end

  @doc """
  For `schedule_job`, `update_job`, `run_job_now` and `resume_job`, once the
  checks the tool makes before it writes have passed (a new or changed job's
  own validity included): the question `job_tools_verdict/3` found owed.
  `:none` asks nothing.

  `:every_tool` asks the owner in the call (`ask_in_call/4`, with no Always
  allow) whether the job may use every tool: the question, then what the job
  is, one line each. Every value is the model's, so each is redacted, made
  `visible/1` and set as a code span, where a chat that draws Markdown draws
  nothing: no link whose address hides behind its text.

  The whole question is one chat message (`job_question_limit/0`), so the
  answer sits under all of it. Past that the call is refused, with one
  exception: a task the call does not change (`task_kept: true`: a run now, a
  resume, an edit of something else) is named as unchanged and too long to
  show. A yes lets the call go ahead. A no, no answer in the window, or a turn
  that cannot be asked (a voice call) leaves the job as it was, and the
  sentence says so; a new job that could not be asked about is told to name
  its tools.

  `job` holds the job as it would be after the call: its `:name`, and its
  `:schedule`, `:skill_name` and `:task` where it has them; `:other_changes`,
  whatever else an edit sets, as its caller words it. `opts`: `:change`, as
  `job_tools_verdict/3` takes it.
  """
  @spec confirm_every_tool_job(job_question(), map(), map(), keyword()) ::
          :ok | {:error, String.t()}
  def confirm_every_tool_job(question, job, context, opts \\ [])

  def confirm_every_tool_job(:none, job, context, opts)
      when is_map(job) and is_map(context) and is_list(opts),
      do: :ok

  def confirm_every_tool_job(:every_tool, %{name: name} = job, context, opts)
      when is_binary(name) and is_map(context) and is_list(opts) do
    change = Keyword.get(opts, :change, :set_up)
    unless change in @job_changes, do: raise(ArgumentError, "bad options: #{inspect(opts)}")

    case every_tool_lines(change, job, context) do
      {:ok, lines} ->
        lines
        |> ask_in_call(context, Timeouts.sign_in_approval())
        |> every_tool_answer(change)

      :too_long ->
        Logger.info("access_gate: a job with every tool is too long to ask the owner about")
        {:error, every_tool_too_long_text(change)}
    end
  end

  @doc "The most bytes a question about a job is, which every chat sends as one message."
  @spec job_question_limit() :: pos_integer()
  def job_question_limit, do: @max_job_question_bytes

  # The question's lines, within one message: whole, or with a task the call
  # leaves as it is named as too long to show.
  defp every_tool_lines(change, job, context) do
    question = every_tool_question(change, short_name(job.name, context), read_first(context))
    whole = [question | detail_lines(job, :whole, context)]
    kept = [question | detail_lines(job, :task_kept, context)]

    cond do
      one_message?(whole) -> {:ok, whole}
      Map.get(job, :task_kept, false) and one_message?(kept) -> {:ok, kept}
      true -> :too_long
    end
  end

  defp one_message?(lines), do: byte_size(question_text(lines)) <= @max_job_question_bytes

  # What the job is, one named line each. The name has a line only when the
  # question cut it short.
  defp detail_lines(job, how, context) do
    [
      {"Name", long_name(job.name)},
      {"Schedule", Map.get(job, :schedule)},
      {"Skill", Map.get(job, :skill_name)},
      {"Task", Map.get(job, :task)},
      {"Other changes", Map.get(job, :other_changes)}
    ]
    |> Enum.filter(fn {_label, value} -> is_binary(value) and value != "" end)
    |> Enum.map(&detail_line(&1, how, context))
  end

  defp detail_line({"Task", task}, :task_kept, _context),
    do: "Task: unchanged, and too long to show here (#{String.length(task)} characters)"

  defp detail_line({label, value}, _how, context), do: label <> ": " <> literal(value, context)

  defp long_name(name),
    do: if(String.length(visible(name)) > @max_job_name_chars, do: name, else: nil)

  defp short_name(name, context),
    do: name |> shown(context) |> bounded(@max_job_name_chars) |> code_span()

  # A model's value as the owner reads it: redacted, made `visible/1`, and a
  # code span, which no chat draws Markdown inside.
  defp literal(value, context), do: value |> shown(context) |> code_span()

  # A backtick of the text's own would end the span, so it is an apostrophe.
  defp code_span(text), do: "`" <> String.replace(text, "`", "'") <> "`"

  defp every_tool_question(:set_up, name, read),
    do: "Let the new job #{name} use every tool? It names none, and #{read}."

  defp every_tool_question(:changed, name, read),
    do: "Change the job #{name}? #{no_tools_reason(read)}"

  defp every_tool_question(:run_now, name, read),
    do: "Run the job #{name} now? #{no_tools_reason(read)}"

  defp every_tool_question(:resumed, name, read),
    do: "Resume the job #{name}? #{no_tools_reason(read)}"

  defp no_tools_reason(read), do: "It names no tools, so it uses every tool, and #{read}."

  # What the turn read, as the question says it: its outside sources' labels,
  # or that Fermix could not tell (a context the loop never stamped).
  defp read_first(context) do
    case context |> source_set() |> Enum.map(fn {_kind, label} -> label end) |> Enum.sort() do
      [] -> "Fermix could not tell what this request read first"
      labels -> "this request read #{labels |> Enum.take(@max_source_labels) |> words()} first"
    end
  end

  # Names as a sentence lists them: "a", "a and b", "a, b and c".
  defp words([one]), do: one
  defp words(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  defp every_tool_answer({:ok, :confirmed}, _change), do: :ok
  defp every_tool_answer({:error, :denied}, change), do: {:error, job_denied_text(change)}

  defp every_tool_answer({:error, :unanswered}, change),
    do: {:error, job_unanswered_text(change)}

  defp every_tool_answer({:error, {:not_delivered, reason}}, change) do
    Logger.info(
      "access_gate: the question about a job with every tool was not delivered: " <>
        inspect(reason)
    )

    {:error, every_tool_not_asked_text(change)}
  end

  # The tools through which a job's run can set up or retarget a job.
  @job_managers ~w(schedule_job update_job run_job_now resume_job)

  defp widens?(_registry, name) when name in @job_managers or name == "skill_run", do: true

  defp widens?(registry, name),
    do: match?({:ok, %Capability{kind: :skill}}, CapabilityRegistry.find(registry, name))

  defp host_commands(registry) do
    registry
    |> CapabilityRegistry.list()
    |> Enum.filter(&(gate_kind(&1, %{}) == :host_command))
  end

  # The host commands this turn could not run itself (`held_for_job?/2`).
  defp held_commands(registry, context),
    do: registry |> host_commands() |> Enum.filter(&held_for_job?(&1, context))

  @doc """
  For `schedule_job`, and `update_job` when it changes what the job is told to
  do (its task, or the skill its runs follow), once every other check of the
  call has passed, the job's own validity included: the owner's question about a job of
  theirs that names `browser`, whose runs sign in to websites with the logins
  they saved, asking no one. A page the owner's own turn read could have asked
  for such a job, so after outside content the owner is asked once, in the
  call (`ask_in_call/4`, offering Always allow). A yes sets the job up or
  changes it; Always allow does too, and turns the question off for every job
  from then on (`Jobs.SignInConfirm.stop_asking/1`, or the context's
  `:stop_sign_in_confirm_fn` when a caller hands one in); a write that fails
  is logged, and the job still goes ahead. A no, no answer in the window, or a
  turn that cannot be asked (a voice call) leaves the job as it was, and the
  sentence says so.

  Asked only when all hold: the job runs at operator trust (`:job_trust`, as
  `check_job_tools/3` takes it) and `names` holds the built-in `browser` (a
  job with no list never signs in); the turn is not a scheduled run's; the
  turn read outside content (a context the loop never stamped counts as
  having read); and the setting says ask (`Jobs.SignInConfirm.asks?/1`).
  Running or resuming a job never asks. `:change` (`:set_up`, the default, or
  `:changed`) picks the sentences.
  """
  @spec confirm_sign_in_job(String.t(), [String.t()], map(), keyword()) ::
          :ok | {:error, String.t()}
  def confirm_sign_in_job(job_name, names, context, opts \\ [])
      when is_binary(job_name) and is_list(names) and is_map(context) and is_list(opts) do
    change = Keyword.get(opts, :change, :set_up)
    job_trust = Keyword.get(opts, :job_trust)

    unless change in [:set_up, :changed] and job_trust in [:operator, :guest, nil],
      do: raise(ArgumentError, "bad options: #{inspect(opts)}")

    if sign_in_job_question?(names, context, job_trust) do
      change
      |> sign_in_job_question(shown_job_name(job_name))
      |> ask_in_call(context, Timeouts.sign_in_approval(), always: true)
      |> sign_in_job_answer(change, context)
    else
      :ok
    end
  end

  # A new job is called new, and a change is called a change, so a job the
  # owner already allowed is never changed behind the question they know.
  defp sign_in_job_question(:set_up, name),
    do: ~s(Let the new job "#{name}" sign in to websites with your saved logins on its own?)

  defp sign_in_job_question(:changed, name) do
    ~s(Change what the job "#{name}" does? It signs in to websites with your saved ) <>
      "logins on its own."
  end

  # The name is the model's words inside the owner's question: escaped, cut
  # short, and with no double quote of its own, so it stays one quoted span and
  # cannot carry a sentence.
  defp shown_job_name(name),
    do: name |> visible() |> String.replace("\"", "'") |> bounded(@max_job_name_chars)

  defp sign_in_job_question?(names, context, job_trust) do
    (job_trust || CapabilityRegistry.run_trust(context)) == :operator and
      Enum.any?(names, &builtin_browser?(registry(context), &1)) and
      not Authorization.scheduled?(context) and not read_nothing?(context) and
      SignInConfirm.asks?(context)
  end

  # The match the job rule makes (`blocked_job_tool?/4`): the built-in's
  # module, so no plugin tool of that name is one.
  defp builtin_browser?(registry, name) when is_binary(name),
    do:
      match?(
        {:ok, %Capability{metadata: %{tool_module: Browser}}},
        CapabilityRegistry.find(registry, name)
      )

  defp builtin_browser?(_registry, _name), do: false

  defp sign_in_job_answer({:ok, :confirmed}, _change, _context), do: :ok

  defp sign_in_job_answer({:ok, :always}, _change, context) do
    stop = Map.get(context, :stop_sign_in_confirm_fn, &SignInConfirm.stop_asking/0)

    case stop.() do
      :ok ->
        Logger.info("access_gate: the owner turned off the question about jobs that sign in")

      {:error, reason} ->
        Logger.warning(
          "access_gate: the owner's Always allow for jobs that sign in was not saved: " <>
            inspect(reason)
        )
    end

    :ok
  end

  defp sign_in_job_answer({:error, :denied}, change, _context),
    do: {:error, job_denied_text(change)}

  defp sign_in_job_answer({:error, :unanswered}, change, _context),
    do: {:error, job_unanswered_text(change)}

  defp sign_in_job_answer({:error, {:not_delivered, reason}}, change, _context) do
    Logger.info(
      "access_gate: the question about a job that signs in was not delivered: " <>
        inspect(reason)
    )

    {:error, job_not_delivered_text(change)}
  end

  @doc """
  What a voice model is told when a confirmed run crashed before it reported:
  whether the command reached the device is unknown, so it must not be resent
  blindly. Shared by both voice engines.
  """
  @spec outcome_unknown_text() :: String.t()
  def outcome_unknown_text do
    "The owner said yes, but whether the command reached the device is unknown. " <>
      "Check its state before sending it again."
  end

  @doc "The typed proof that a held or refused call never reached its executor."
  @spec pre_execution_marker(:confirm | :deny) :: map()
  def pre_execution_marker(decision) when decision in [:confirm, :deny] do
    %{source: "access_gate", decision: Atom.to_string(decision), phase: "pre_execution"}
  end

  @doc """
  The exec-event metadata of a call held for the owner (`:confirm`) or refused
  (`:deny`), whose executor never ran: the gate's `label`, the typed marker,
  and a bounded `error_code` (the label) with a fixed `error_summary`, so the
  exported span is errored, never a call that succeeded. No user content.
  Shared with `Cues.MandateGate`.
  """
  @spec held_metadata(String.t(), :confirm | :deny) :: map()
  def held_metadata(label, decision)
      when is_binary(label) and label != "" and decision in [:confirm, :deny] do
    %{
      access_gate: label,
      policy_enforcement: pre_execution_marker(decision),
      error_code: label,
      error_summary: held_summary(decision)
    }
  end

  defp held_summary(:confirm), do: "held by the access gate for the owner's confirmation"
  defp held_summary(:deny), do: "refused by the access gate"

  @doc "The fingerprint a confirmation is bound to: the tool and its exact arguments."
  @spec digest(String.t(), map()) :: String.t()
  def digest(tool, args) when is_binary(tool) and is_map(args) do
    {tool, args}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # --- decision ------------------------------------------------------------

  # The one predicate for whether a call meets `decide/3`: a flagged command
  # and a sign-in always; a host command only where the kernel does not hold
  # it, and only in a tainted turn; an effect outside the machine only for a
  # call its module names, in a tainted turn. Metadata first, so every other
  # call returns without reading the context.
  defp gated?(capability, args, context) do
    case gate_kind(capability, args) do
      :access_sensitive -> true
      :sign_in -> true
      :host_command -> host_command_gated?(capability, context)
      :external_effect -> effect_call?(capability, args) and tainted?(capability, context)
      nil -> false
    end
  end

  # The owner confirms an effect outside the machine in their own chat, so only
  # their attended turn can ask them, and never by voice: a voice call cannot
  # show them what they would confirm. A turn that read nothing is the owner's
  # own request, and goes on to the tool.
  defp effect_decision(capability, context) do
    cond do
      Access.worker?(context) -> {:refuse, :worker}
      cue_run?(context) -> {:refuse, :cue_run}
      Authorization.scheduled?(context) -> {:refuse, :scheduled}
      not Access.attended_operator_turn?(context) -> {:refuse, :unattended}
      not tainted?(capability, context) -> :dispatch
      voice_turn?(context) -> {:refuse, :voice_surface}
      true -> confirm_on(surface(context))
    end
  end

  # The module of a capability of this kind, which must say what it does,
  # which of its calls make it and what the owner reads: a kind declared
  # without them is a defect, and raises.
  defp effect_module!(%Capability{name: name} = capability) do
    module = Map.get(capability.metadata, :tool_module)

    if is_atom(module) and ExternalEffect.implemented_by?(module),
      do: module,
      else:
        raise(ArgumentError, "#{name} is an external effect whose module is no ExternalEffect")
  end

  defp effect_call?(capability, args), do: effect_module!(capability).effect_call?(args)

  # A sign-in runs or is refused and never parks: an admitted one asks the
  # owner from its own call, or no one when its job's row is their consent
  # (`job_sign_in?/1`). Who is refused is `sign_in_refusal/1`'s answer.
  defp sign_in_decision(context) do
    case sign_in_refusal(context) do
      nil ->
        :dispatch

      :voice ->
        {:refuse, :sign_in_not_on_voice}

      cause ->
        Logger.info("access_gate: browser sign_in refused (#{cause})")
        {:refuse, :sign_in_not_allowed}
    end
  end

  # In order: no owner is in a worker's or a cue run's loop, a scheduled run
  # signs in on its job's row alone, only the owner's attended turn may sign in
  # otherwise, and other people post in a shared Buzz channel. A voice turn is a
  # live call's (`voice_call_id`) or one its origin marks as voice.
  defp sign_in_refusal(context) do
    cond do
      Access.worker?(context) -> :worker
      cue_run?(context) -> :cue_run
      Authorization.scheduled?(context) -> scheduled_sign_in_refusal(context)
      not Access.attended_operator_turn?(context) -> :unattended
      shared_channel?(context) -> :shared_channel
      voice_turn?(context) -> :voice
      true -> nil
    end
  end

  # Rule 3 for a sign-in: an operator scheduled run whose job row names
  # `browser` signs in, the owner's consent given when they set the job up. A
  # guest's job never does, and its row is not read.
  defp scheduled_sign_in_refusal(context) do
    if scheduled_operator?(context) and scheduled_decision(Browser.name(), context) == :dispatch,
      do: nil,
      else: :scheduled
  end

  @doc """
  Whether the sign-in in `context` is a scheduled run's that `admit/3` let
  through on its job's row: the owner's consent given when they set the job
  up, so the call asks no one (`Browser.SignIn`). Read from the stamp
  `admit/3` puts on the context of a decided call it dispatches, so a call
  that did not come through the gate is never one.
  """
  @spec job_sign_in?(map()) :: boolean()
  def job_sign_in?(context) when is_map(context),
    do: Map.get(context, :access_gate) == @scheduled_label and Authorization.scheduled?(context)

  @doc """
  Whether `context` is a voice turn: a live call's own (`voice_call_id`), or
  one its origin marks as voice. The one definition, which a tool that answers
  a voice turn differently reads too.
  """
  @spec voice_turn?(map()) :: boolean()
  def voice_turn?(context) when is_map(context),
    do:
      is_binary(Map.get(context, :voice_call_id)) or
        Map.get(context, :computer_use_origin) == :voice

  # A host command is gated when the turn read outside content and Fermix cannot
  # sandbox this call: anywhere but macOS (Landlock leaves a Linux command the
  # account's service manager, so it is not enough), or the call runs unconfined
  # even there (the `codex`/`claude_code` presets, the coding runs). Its taint is
  # only what the turn read, never the shared Buzz channel on its own (owner
  # decision): a Buzz session answers by running the `buzz` CLI through `shell`.
  defp host_command_gated?(capability, context) do
    read_outside?(capability, context) and
      (not confined_call?(capability) or not OsSandbox.seatbelt?(os_opts(context)))
  end

  # What a chained run may carry: its task and folder, its harness (only the
  # finished run's: `chain_parent_allows?/2`), and settings that widen nothing it
  # can reach or how. Every other argument (extra directories, a
  # sandbox or permission posture, a file of instructions, images, a schema
  # file, a session to resume, tool lists, extra instructions) would be chosen
  # from the finished run's report and was never shown to the owner.
  @chain_argument_keys ~w(prompt cwd harness model effort max_turns timeout_minutes progress)

  # Owner decision ("same folder only"): a finished coding run's follow-up turn
  # (`harness_continuation_depth` above zero) may start the next run of the
  # chain without asking, when that run's report is all the turn has read, its
  # arguments are only `@chain_argument_keys`, and the finished run's ledger row
  # (by the notice's `:harness_run_id`) allows it (`chain_parent_allows?/2`).
  # The ledger records no posture for a run, so a posture-bearing argument is
  # never known to match it and is never chained. Anything else meets the rules
  # after it in `decide/3`, which refuse it: a follow-up turn is not the owner's
  # own. The chain stays bounded by `Harness.Continuation`'s depth cap
  # (`max_depth/0`, `continuable?/1`): a run started here carries the turn's
  # depth on its row, and at the cap its outcome is delivered as text, with no
  # follow-up turn. Cheap checks first, so a turn that read anything else never
  # reads the ledger.
  defp chained_run?(%Capability{metadata: %{coding_run?: true}}, args, context) do
    follow_up_turn?(context) and
      Map.get(context, :outside_sources) ==
        MapSet.new([UntrustedContent.harness_continuation_source()]) and
      Enum.all?(Map.keys(args), &(&1 in @chain_argument_keys)) and
      chain_parent_allows?(args, context)
  end

  defp chained_run?(%Capability{}, _args, _context), do: false

  # The finished run, read from its row: the new run starts the same coding
  # harness (`HarnessSupport.harness/2` answers no other on a follow-up turn) in
  # the same starting folder, and no run yet names it as the run it continued
  # (`Ledger.children/2`, which the admit records from the launching turn), so
  # one finished run continues as one run, never a tree, whichever
  # turn asks: a resumed follow-up, or one after a restart. The Manager checks
  # the same again inside the admit (`sole_continuation`). A lookup that fails
  # chains nothing.
  defp chain_parent_allows?(args, context) do
    repo = Map.get(context, :memory_repo) || Repo

    with run_id when is_binary(run_id) <- Map.get(context, :harness_run_id),
         {:ok, _the_finished_runs} <- HarnessSupport.harness(args, context),
         {:ok, %{cwd: cwd}} <- Ledger.get(run_id, server: repo),
         true <- same_folder?(Map.get(args, "cwd"), cwd),
         {:ok, []} <- Ledger.children(run_id, server: repo) do
      true
    else
      _unknown_other_or_already_continued -> false
    end
  end

  defp follow_up_turn?(context) do
    depth = Map.get(context, :harness_continuation_depth)
    is_integer(depth) and depth > 0
  end

  # Both resolved through their links; a relative folder never matches, since
  # the run would resolve it against a base this check does not know.
  defp same_folder?(folder, run_folder) when is_binary(folder) and is_binary(run_folder) do
    with :absolute <- Path.type(folder),
         {{:ok, same}, {:ok, same}} <-
           {PathPolicy.resolve_links(folder), PathPolicy.resolve_links(run_folder)} do
      true
    else
      _relative_different_or_unresolvable -> false
    end
  end

  defp same_folder?(_folder, _run_folder), do: false

  defp confined_call?(%Capability{metadata: metadata}),
    do: Map.get(metadata, :host_command_confined?, true)

  # The platform seam `OsSandbox` reads; tests inject `os: {:unix, :linux}` or
  # `{:unix, :darwin}` here so the host the suite runs on never decides. A call
  # that runs on one of the home's computers (`Computers.Choice`) is decided by
  # that computer's system (M97 §6.4): Seatbelt holds a command on a Mac, and
  # one whose system the home does not know is not taken to be held.
  defp os_opts(%{computer: %Computer{platform: platform}}),
    do: [os: Map.get(@computer_os, platform, :unknown)]

  defp os_opts(context), do: Map.get(context, :os_sandbox, [])

  # Every job run carries its `trigger`; only a cue run's is "cue".
  defp cue_run?(context), do: Map.get(context, :trigger) == "cue"

  # The phone and the Mac app are paired to the owner and hold one conversation
  # each, so their channels set no `chat_type`; for consent they are private.
  @owner_device_channels ["mobile", "companion"]

  defp private_chat?(context) do
    RequestDirectoryAccess.private_chat?(Map.get(context, :chat_type)) or
      Map.get(context, :channel) in @owner_device_channels
  end

  defp scheduled_operator?(context),
    do: Map.get(context, :source_trust) == :operator and Authorization.scheduled?(context)

  defp scheduled_decision(name, context) do
    case Authorization.authorize(name, context) do
      :ok ->
        :dispatch

      {:error, reason} ->
        Logger.info("access_gate: scheduled #{name} refused: #{inspect(reason)}")
        {:refuse, :not_allowlisted}
    end
  end

  defp tainted?(capability, context),
    do: shared_channel?(context) or read_outside?(capability, context)

  # Other people can post in a Buzz channel, so a request there is not proof the
  # owner asked, whatever the turn read (owner decision, MOB-1).
  defp shared_channel?(context), do: Identity.multi_principal?(Map.get(context, :session_env))

  # A context the loop never stamped is read as tainted: absence is not proof
  # that the turn read nothing.
  defp read_outside?(capability, context) do
    case Map.fetch(context, :outside_sources) do
      {:ok, %MapSet{} = sources} -> outside_labels(capability, sources) != []
      _absent_or_malformed -> true
    end
  end

  # Consent needs an empty set the loop stamped; absent or malformed is not one.
  defp read_nothing?(context) do
    case Map.fetch(context, :outside_sources) do
      {:ok, %MapSet{} = sources} -> MapSet.size(sources) == 0
      _absent_or_malformed -> false
    end
  end

  defp outside_labels(capability, sources) do
    sources
    |> MapSet.delete(own_plugin_reads(capability))
    |> Enum.map(fn {_kind, label} -> label end)
    |> Enum.sort()
  end

  # The one read a call leaves out of its own taint: a plugin's command may act
  # on what that plugin read from its own service, the owner's account there
  # (owner decision). A built-in's own relayed output is someone else's words
  # (`phone_call`'s status is what a called party said), so it counts like any
  # other read, and a later start of that built-in waits for the owner.
  defp own_plugin_reads(capability) do
    case UntrustedContent.outside_source(capability) do
      {:plugin, _plugin} = own -> own
      _relayed_or_none -> nil
    end
  end

  defp source_set(context) do
    case Map.get(context, :outside_sources) do
      %MapSet{} = sources -> sources
      _absent_or_malformed -> MapSet.new()
    end
  end

  # The facts are disjoint configurations, checked in one order: a voice call
  # first (the voice channel is also an owner surface without slash commands).
  defp surface(context) do
    cond do
      is_binary(Map.get(context, :voice_call_id)) -> :voice
      RequestDirectoryAccess.attended_operator?(context) -> :this_chat
      is_function(Map.get(context, :owner_inbox_approval_fn), 1) -> :owner_inbox
      true -> :none
    end
  end

  defp confirm_on(:none), do: {:refuse, :no_surface}
  defp confirm_on(surface), do: {:confirm, surface}

  # The store a context parks in: the application's, unless a caller hands one
  # in (`:access_pending`), as a test does to stay off the shared store.
  defp pending(context), do: Map.get(context, :access_pending) || Pending

  # --- effects (`call` is the one flagged call: capability, args, context) --

  defp apply_decision(:dispatch, %{context: context}),
    do: {:dispatch, Map.put(context, :access_gate, dispatch_label(context))}

  defp apply_decision(:chained, %{context: context}),
    do: {:dispatch, Map.put(context, :access_gate, "chained")}

  defp apply_decision({:confirm, surface}, call), do: park_or_refuse(call, surface)
  defp apply_decision({:refuse, reason}, call), do: refuse(call, reason)

  defp dispatch_label(context),
    do: if(Authorization.scheduled?(context), do: @scheduled_label, else: "direct")

  defp admit_confirmed(%{capability: capability, args: args, context: context} = call, digest) do
    if digest == digest(capability.name, args) do
      {:dispatch, Map.put(context, :access_gate, "confirmed")}
    else
      Logger.warning("access_gate: #{capability.name} confirmation did not match its call")
      hold(call, mismatch_text(capability.name), "refused_confirm_mismatch")
    end
  end

  # A host command is parked only where the owner reads it whole. Never on a
  # voice call, where the model that read the hostile content would phrase the
  # question; never when it is too long to show. Both are refused instead, and a
  # plugin command keeps the surface `decide/2` chose, a spoken yes included.
  defp park_or_refuse(%{capability: capability} = call, surface) do
    case gate_kind(capability, %{}) do
      :host_command -> park_command(call, surface)
      :external_effect -> park_effect(call, surface)
      _flagged -> park(call, surface)
    end
  end

  # What the owner confirms is what the effect's module renders, shown whole
  # or not asked at all: a rendering past `@max_effect_chars` is refused with
  # the module's own sentence, as is a call with nothing to confirm.
  defp park_effect(%{capability: capability, args: args, context: context} = call, surface) do
    case effect_module!(capability).confirmation(args, context) do
      {:ok, %{promise: promise} = confirmation} when is_binary(promise) ->
        call = call |> Map.put(:confirmation, confirmation) |> with_sources()

        if String.length(owner_prompt(call)) > @max_effect_chars,
          do: hold(call, effect_too_long_text(capability.name), "refused_confirmation_too_long"),
          else: park(call, surface)

      {:error, sentence} when is_binary(sentence) ->
        hold(call, sentence, "refused_unconfirmable")
    end
  end

  defp park_command(call, :voice), do: refuse(call, :voice_surface)

  defp park_command(call, surface) do
    case with_harness(call) do
      {:ok, call} ->
        park_shown(call, surface)

      {:error, reason} ->
        hold(call, HarnessSupport.sentence(reason), "refused_unconfirmable")
    end
  end

  # The owner confirms a run of one harness, so the one a coding run would start is
  # named in the call they are asked about, and the confirmed call starts that one,
  # whatever the default is by then.
  defp with_harness(%{capability: %Capability{metadata: %{coding_run?: true}}} = call) do
    with {:ok, harness} <- HarnessSupport.harness(call.args, call.context),
         do: {:ok, %{call | args: Map.put(call.args, "harness", harness)}}
  end

  defp with_harness(call), do: {:ok, call}

  defp park_shown(%{capability: capability} = call, surface) do
    cond do
      unshown_file?(call) ->
        hold(call, unshown_file_text(capability.name), "refused_unshown_file")

      String.length(shown_command(call)) > @max_command_chars ->
        hold(call, command_too_long_text(capability.name), "refused_command_too_long")

      true ->
        park(call, surface)
    end
  end

  defp park(call, surface) do
    call = with_sources(call)

    call
    |> pending_attrs(surface)
    |> Pending.park(pending(call.context))
    |> parked(call, surface)
  end

  # Why the owner is asked, resolved once: the sources the turn read (minus the
  # target plugin's own) and, for a plugin command, whether the channel is
  # shared. A host command is never held for the channel alone, so its reason
  # never names it. Both the park and the refuse paths read it.
  defp with_sources(%{capability: capability, context: context} = call) do
    Map.merge(call, %{
      sources: outside_labels(capability, source_set(context)),
      shared_channel?:
        gate_kind(capability, %{}) in [:access_sensitive, :external_effect] and
          shared_channel?(context)
    })
  end

  defp pending_attrs(%{capability: capability, args: args, context: context} = call, surface) do
    %{
      tool: capability.name,
      args: args,
      digest: digest(capability.name, args),
      plugin: Map.get(capability.metadata, :plugin),
      auth_profile: Map.get(capability.metadata, :auth_profile),
      command_ref: command_ref(capability),
      binding: binding(surface, context),
      sources: call.sources,
      snapshot:
        context |> Map.take(snapshot_keys(capability)) |> Map.put(:source_trust, :operator),
      ttl_ms: window_ms(call)
    }
  end

  defp window_ms(%{confirmation: _rendered}), do: @effect_ttl_ms
  defp window_ms(_call), do: Pending.ttl_ms()

  defp snapshot_keys(%Capability{metadata: %{coding_run?: true}}),
    do: @snapshot_keys ++ @harness_snapshot_keys

  # An effect outside the machine runs with what its module names besides
  # (`ExternalEffect.context_keys/0`): its stores and seams.
  defp snapshot_keys(%Capability{metadata: %{external_effect?: true}} = capability),
    do: @snapshot_keys ++ effect_module!(capability).context_keys()

  defp snapshot_keys(%Capability{}), do: @snapshot_keys

  defp binding(:voice, context), do: {:voice_call, Map.fetch!(context, :voice_call_id)}
  defp binding(_surface, context), do: {:conversation, Map.get(context, :conversation_key)}

  defp parked({:ok, id, fresh}, call, surface) when fresh in [:new, :existing] do
    Logger.info(
      "access_gate: #{call.capability.name} parked as intent #{id} (#{surface}, #{fresh})"
    )

    deliver(surface, Map.put(call, :id, id), fresh)
  end

  defp parked({:ok, id, :running}, call, surface),
    do: hold(call, existing_text(), "held_#{surface}", id)

  defp parked({:ok, id, {:done, outcome}}, call, _surface),
    do: hold(call, done_text(call.capability.name, outcome), "already_confirmed", id)

  defp parked({:error, :too_many_pending}, call, _surface) do
    Logger.warning("access_gate: #{call.capability.name} refused, too many confirmations waiting")
    hold(call, full_text(call.capability.name), "refused_full")
  end

  # The channel confirmations store answers whether a prompt is live: `:new`
  # means the owner has no live token for this call (first ask, or the last one
  # was denied or expired), so the prompt goes out; `:existing` sends nothing.
  defp deliver(:this_chat, call, _fresh) do
    case call.context.approval_fn.(approval_request(call)) do
      {:ok, token, :new} ->
        call.context.reply_fn.(approval_prompt(call, token))
        hold_parked(call, chat_text(call), "held_this_chat")

      {:ok, _token, :existing} ->
        hold_parked(call, existing_text(), "held_this_chat")
    end
  end

  defp deliver(:owner_inbox, call, _fresh) do
    case call.context.owner_inbox_approval_fn.(inbox_request(call)) do
      {:ok, _token, :new} ->
        hold_parked(call, inbox_text(call), "held_owner_inbox")

      {:ok, _token, :existing} ->
        hold_parked(call, existing_text(), "held_owner_inbox")

      {:error, reason} ->
        Logger.warning(
          "access_gate: intent #{call.id} owner inbox unreachable: #{inspect(reason)}"
        )

        :ok = Pending.discard(call.id, pending(call.context))
        refuse(call, :no_surface)
    end
  end

  defp deliver(:voice, call, :new),
    do: hold_parked(call, voice_text(call.capability.name), "held_voice")

  defp deliver(:voice, call, :existing), do: hold_parked(call, existing_text(), "held_voice")

  # The token a parked call's prompt carries, and the prompt: an effect's lives
  # for its own window, which a channel that draws a card shows (`ttl_s`).
  defp approval_request(%{confirmation: _rendered} = call),
    do: %{access_sensitive: call.id, ttl_ms: @effect_ttl_ms}

  defp approval_request(call), do: %{access_sensitive: call.id}

  defp approval_prompt(%{confirmation: _rendered} = call, token) do
    {:approval_prompt,
     %{
       kind: :sandbox,
       text: chat_prompt(call, token),
       token: token,
       ttl_s: div(@effect_ttl_ms, 1_000)
     }}
  end

  defp approval_prompt(call, token), do: {:approval_prompt, chat_prompt(call, token), token}

  # What the owner's inbox is asked: the prompt, and for an effect the promise
  # its own rendering ends with and its window, so the inbox's confirm line
  # comes from the same rendering as this chat's.
  defp inbox_request(%{confirmation: %{promise: promise}} = call) do
    %{
      access_sensitive: call.id,
      prompt: owner_prompt(call),
      after_confirm: promise,
      ttl_ms: @effect_ttl_ms
    }
  end

  defp inbox_request(call), do: %{access_sensitive: call.id, prompt: owner_prompt(call)}

  defp refuse(%{capability: capability, args: args} = call, reason) do
    call = with_sources(call)
    Logger.info("access_gate: #{capability.name} refused (#{reason})")
    hold(call, refusal_text(gate_kind(capability, args), reason, call), "refused_#{reason}")
  end

  # One model tool call, one exec event: the executor never ran, so the gate
  # emits the call's event itself, with the typed pre-execution marker.
  defp hold(call, text, label, intent_id \\ nil) do
    metadata =
      label
      |> held_metadata(marker_decision(label))
      |> maybe_put(:access_intent, intent_id)

    ToolTelemetry.exec(call.capability.name, call.context, false, 0,
      metadata: metadata,
      input: call.args
    )

    {:held, Tool.error(text)}
  end

  # The call now waits on the owner under its parked record (a new one, or one
  # this or another turn of the chat parked earlier): the result says so, so the
  # caller runs nothing else of this turn.
  defp hold_parked(call, text, label) do
    {:held, result} = hold(call, text, label, call.id)
    {:held, Map.put(result, :access_waiting, true)}
  end

  defp marker_decision("held_" <> _surface), do: :confirm
  defp marker_decision(_refused_or_done), do: :deny

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # --- asking from inside a call (M84) -------------------------------------

  # The surfaces a parked call's prompt goes out on, minus a voice call's: a
  # spoken yes cannot answer a call that waits in a turn's process.
  defp in_call_surface(context) do
    case surface(context) do
      surface when surface in [:this_chat, :owner_inbox] -> {:ok, surface}
      :voice -> {:error, {:not_delivered, :voice}}
      :none -> {:error, {:not_delivered, :no_surface}}
    end
  end

  defp park_in_call(context, always) do
    case Pending.park_in_call(
           %{session_id: Map.get(context, :session_id), always: always},
           self(),
           pending(context)
         ) do
      {:ok, id} ->
        {:ok, id}

      {:error, :too_many_pending} ->
        Logger.warning("access_gate: in-call ask refused, too many confirmations waiting")
        {:error, {:not_delivered, :too_many_pending}}
    end
  end

  # A fresh id has no live token, so the channel store answers `:new`; anything
  # else, or an inbox that cannot be reached, ends the ask before it waits.
  defp deliver_in_call(:this_chat, id, prompt, context, always) do
    case context.approval_fn.(%{access_sensitive: id}) do
      {:ok, token, :new} ->
        text = prompt <> "\n\n" <> approval_line(token, context, :in_call, always: always)
        sent(context.reply_fn.(in_call_prompt(prompt, text, token, always)), id, context)

      {:ok, _token, :existing} ->
        not_delivered(id, context, :existing_token)
    end
  end

  defp deliver_in_call(:owner_inbox, id, prompt, context, always) do
    case context.owner_inbox_approval_fn.(in_call_request(id, prompt, always)) do
      {:ok, _token, :new} -> :ok
      {:ok, _token, :existing} -> not_delivered(id, context, :existing_token)
      {:error, reason} -> not_delivered(id, context, reason)
    end
  end

  # A send the chat refused never reached the owner, so nothing waits on it.
  defp sent({:error, reason}, id, context), do: not_delivered(id, context, {:send_failed, reason})
  defp sent(_delivered, _id, _context), do: :ok

  defp in_call_request(id, prompt, false),
    do: %{access_sensitive: id, prompt: prompt, in_call: true}

  defp in_call_request(id, prompt, true),
    do: %{access_sensitive: id, prompt: prompt, in_call: true, always: true}

  # A question that offers Always allow goes as a spec whose `actions` a chat
  # with buttons draws, and whose `lines` an app shows beside its own
  # buttons; every other as the two-button prompt.
  defp in_call_prompt(_prompt, text, token, false), do: {:approval_prompt, text, token}

  defp in_call_prompt(prompt, text, token, true) do
    {:approval_prompt,
     %{
       kind: :sandbox,
       text: text,
       token: token,
       actions: always_actions(),
       lines: always_card_lines(prompt)
     }}
  end

  defp not_delivered(id, context, reason) do
    Logger.warning("access_gate: intent #{id} not delivered: #{inspect(reason)}")
    _closed_or_gone = Pending.close_in_call(id, pending(context))
    {:error, {:not_delivered, reason}}
  end

  # The answer comes from a confirm or deny path through the store; the
  # deadline from this process's own timer. Both are matched on the id, and the
  # timer is cancelled and its message flushed on every way out.
  defp await_answer(id, context, timeout_ms) do
    timer = Process.send_after(self(), {:access_timeout, id}, timeout_ms)
    Logger.info("access_gate: intent #{id} waits in its call for the owner")

    receive do
      {:access_answer, ^id, answer} ->
        cancel_deadline(timer, id)
        answered(id, answer)

      {:access_timeout, ^id} ->
        deadline_passed(id, context, timeout_ms)
    end
  end

  defp cancel_deadline(timer, id) do
    _left = Process.cancel_timer(timer)

    receive do
      {:access_timeout, ^id} -> :ok
    after
      0 -> :ok
    end
  end

  # The store sends an answer before it replies to any later call, so a wait
  # whose record already ended finds that answer here; a record the window
  # dropped has none, and the wait is unanswered.
  defp deadline_passed(id, context, timeout_ms) do
    case Pending.close_in_call(id, pending(context)) do
      :ok -> unanswered(id, context, timeout_ms)
      {:error, :not_found} -> answer_or_unanswered(id, context, timeout_ms)
    end
  end

  defp answer_or_unanswered(id, context, timeout_ms) do
    receive do
      {:access_answer, ^id, answer} -> answered(id, answer)
    after
      0 -> unanswered(id, context, timeout_ms)
    end
  end

  defp answered(id, :confirmed) do
    Logger.info("access_gate: intent #{id} approved by the owner")
    {:ok, :confirmed}
  end

  defp answered(id, :denied) do
    Logger.info("access_gate: intent #{id} denied by the owner")
    {:error, :denied}
  end

  defp answered(id, :always) do
    Logger.info("access_gate: intent #{id} always allowed by the owner")
    {:ok, :always}
  end

  defp unanswered(id, context, timeout_ms) do
    Logger.info("access_gate: intent #{id} unanswered")
    correlation = Map.take(context, [:session_id, :parent_session])

    {:error, {:timeout, :sign_in_approval, _ms}} =
      Timeouts.expired(:sign_in_approval, timeout_ms, correlation)

    {:error, :unanswered}
  end

  # --- confirmation --------------------------------------------------------

  defp run_confirmed(record, pending) do
    {status, text} =
      case current_capability(record) do
        {:ok, capability} -> dispatch_confirmed(capability, record)
        {:error, :plugin_changed} -> {:error, changed_text(record.tool)}
      end

    :ok = Pending.finish(record, text, pending)
    Logger.info("access_gate: intent #{record.id} confirmed and run: #{status}")
    {status, text}
  end

  defp current_capability(record) do
    registry = Map.get(record.snapshot, :capability_registry) || CapabilityRegistry

    case CapabilityRegistry.find(registry, record.tool) do
      {:ok, %Capability{} = capability} ->
        same_command(capability, record)

      :error ->
        Logger.warning("access_gate: intent #{record.id} lost #{record.tool} before confirm")
        {:error, :plugin_changed}
    end
  end

  defp same_command(%Capability{} = capability, record) do
    if command_unchanged?(capability, record) do
      {:ok, capability}
    else
      Logger.warning("access_gate: intent #{record.id} #{record.tool} changed before confirm")
      {:error, :plugin_changed}
    end
  end

  # The command the owner confirmed must be the one that runs. A plugin command
  # is pinned by its plugin and auth profile; a host command by what it runs
  # (the built-in module, or a declared command's executable and args), so a
  # command re-declared between park and confirm never runs under the old yes.
  defp command_unchanged?(%Capability{metadata: metadata} = capability, record) do
    case gate_kind(capability, %{}) do
      :access_sensitive ->
        Map.get(metadata, :plugin) == record.plugin and
          Map.get(metadata, :auth_profile) == record.auth_profile

      kind when kind in [:host_command, :external_effect] ->
        command_ref(capability) == record.command_ref

      _neither_command ->
        false
    end
  end

  # What pins a host command across the confirmation: the built-in's module, or
  # a declared command's executable and fixed args.
  defp command_ref(%Capability{executor: {CommandTool, :execute, [spec]}}),
    do: {:command, Map.get(spec, :command), Map.get(spec, :args, [])}

  defp command_ref(%Capability{metadata: %{tool_module: module}}), do: {:module, module}
  defp command_ref(%Capability{}), do: nil

  defp dispatch_confirmed(capability, record) do
    context =
      Map.merge(record.snapshot, %{access_confirmed: record.digest, access_intent: record.id})

    capability
    |> Capability.execute(record.args, context)
    |> confirmed_outcome(capability, record)
  end

  # What the owner reads in their chat once a confirmed call ran, redacted and
  # made `visible/1` as the prompt was, since a command's output or error can
  # carry anything its target wrote. An effect outside the machine answers in
  # its module's own words (`confirmed/1`), never its raw result: the effect
  # under way, or, refused after the confirmation, the refusal's own sentence.
  defp confirmed_outcome(
         {:ok, %{success: success} = result},
         %Capability{metadata: %{external_effect?: true}} = capability,
         record
       )
       when is_boolean(success) do
    {status, line} = effect_module!(capability).confirmed(result)
    {status, shown_outcome(line, record)}
  end

  defp confirmed_outcome({:ok, %{success: true, output: output}}, capability, record),
    do: {:ok, ran_text(capability, record, output)}

  defp confirmed_outcome({:ok, %{success: false, error: error}}, _capability, record),
    do: {:error, "#{record.tool} failed: #{shown_outcome(error, record)}"}

  defp confirmed_outcome({:error, reason}, _capability, record),
    do: {:error, "#{record.tool} failed: #{shown_outcome(inspect(reason), record)}"}

  defp shown_outcome(text, record) do
    text
    |> ToolTelemetry.redact(Map.get(record.snapshot, :redact_values, []))
    |> visible()
    |> bounded(@max_outcome_chars)
  end

  defp blocked_job_tool?(registry, name, context, job_trust) when is_binary(name) do
    case CapabilityRegistry.find(registry, name) do
      {:ok, %Capability{metadata: %{tool_module: Browser}}} ->
        job_trust == :operator and not sign_in_job_turn?(context)

      {:ok, %Capability{} = capability} ->
        held_for_job?(capability, context)

      :error ->
        false
    end
  end

  defp blocked_job_tool?(_registry, _name, _context, _job_trust), do: false

  # Whether this turn may set up, change or start a job of the owner's that
  # names `browser`, which signs in unasked: one that could sign in itself
  # (`sign_in_refusal/1`). A voice turn is one: the question it cannot ask
  # aloud is one a job never asks.
  defp sign_in_job_turn?(context), do: sign_in_refusal(context) in [nil, :voice]

  # Whether this turn could not run `capability` itself, so a job naming it may
  # not be set up from here either. No call's arguments: a job's run is never
  # the next run of a coding-run chain. An effect outside the machine is no
  # part of a job's reach: every scheduled run is refused it (`decide/3`).
  defp held_for_job?(capability, context),
    do:
      gate_kind(capability, %{}) != :external_effect and gated?(capability, %{}, context) and
        decide(capability, context) != :dispatch

  # --- owner-facing text (Fermix-authored; never quotes the model or a sender)

  # A plugin command shows its description and JSON arguments; a host command
  # shows everything that will run, verbatim (`shown_command/1`); an effect
  # outside the machine opens with its module's own question, then shows the
  # rows it rendered (`effect_lines/2`).
  defp owner_prompt(%{confirmation: confirmation} = call) do
    [shown(confirmation.head, call.context)]
    |> Kernel.++(effect_lines(confirmation.lines, call.context))
    |> Kernel.++(["Asked because #{reason_phrase(call)}."])
    |> Enum.join("\n")
  end

  defp owner_prompt(%{capability: %{metadata: %{host_command?: true}} = capability} = call) do
    [
      "Confirm #{capability.name}? " <> prompt_head(capability, call.context),
      shown_command(call),
      "Asked because #{reason_phrase(call)}."
    ]
    |> Enum.join("\n")
  end

  defp owner_prompt(%{capability: capability} = call) do
    """
    Confirm #{capability.name}? #{capability.description}
    Arguments: #{args_text(call)}
    Asked because #{reason_phrase(call)}.\
    """
  end

  defp prompt_head(%Capability{}, %{computer: %Computer{name: name}}),
    do: "It runs a command on #{name}, which Fermix cannot sandbox there."

  defp prompt_head(%Capability{metadata: %{coding_run?: true}}, _context),
    do: "It starts a coding harness on this computer, outside Fermix's sandbox, with your access."

  defp prompt_head(%Capability{}, _context),
    do: "It runs a command on this computer, which Fermix cannot sandbox here."

  defp command_label(%Capability{metadata: %{coding_run?: true}}), do: "Task"
  defp command_label(%Capability{}), do: "Command"

  defp chat_prompt(call, token),
    do: owner_prompt(call) <> "\n\n" <> approval_line(token, call.context, approval_kind(call))

  defp approval_kind(%{confirmation: %{promise: promise}}), do: {:effect, promise}
  defp approval_kind(_call), do: :parked

  # An effect's lines as the owner reads them, the one place an empty part is
  # left out: a label and its value on one line, a list of one on its label's
  # line, a longer list numbered on the lines under it, and no line at all for
  # an empty list. Every label and value is redacted and made `visible/1`, so
  # no value can break a line, start one, or reorder what the owner reads.
  defp effect_lines(lines, context), do: Enum.flat_map(lines, &effect_line(&1, context))

  defp effect_line({_label, []}, _context), do: []

  defp effect_line({label, [value]}, context) when is_binary(value),
    do: [shown(label, context) <> ": " <> shown(value, context)]

  defp effect_line({label, values}, context) when is_list(values) do
    numbered =
      values
      |> Enum.with_index(1)
      |> Enum.map(fn {value, n} -> "  #{n}. " <> shown(value, context) end)

    [shown(label, context) <> ":" | numbered]
  end

  defp effect_line({label, value}, context) when is_binary(value),
    do: [shown(label, context) <> ": " <> shown(value, context)]

  defp shown(text, context) when is_binary(text), do: text |> redacted(context) |> visible()

  defp args_text(%{args: args, context: context}) do
    args
    |> Jason.encode!()
    |> ToolTelemetry.redact(Map.get(context, :redact_values, []))
    |> visible()
    |> bounded(@max_args_chars)
  end

  # What the owner is shown of a host command, one named line each: the
  # command (a coding run's task), every other argument a coding run hands its
  # vendor CLI, and the folder when that is known. Each value is redacted (a
  # session secret the command echoes is never posted to the chat, as a plugin
  # command's JSON arguments are not) and made `visible/1`, so no value can
  # start a line of its own. Unbounded here; `park_or_refuse/2` refuses past
  # `@max_command_chars`, measured on this whole text.
  defp shown_command(%{capability: capability, args: args, context: context}) do
    [{command_label(capability), command_text(capability, args)}]
    |> Kernel.++(computer_line(context))
    |> Kernel.++(argument_lines(capability, args))
    |> Kernel.++(folder_line(command_folder(capability, args, context)))
    |> Enum.map_join("\n", fn {label, value} ->
      label <> ": " <> (value |> redacted(context) |> visible())
    end)
  end

  defp escaped("\n"), do: "\\n"
  defp escaped("\r"), do: "\\r"
  defp escaped("\t"), do: "\\t"
  defp escaped(<<code::utf8>>), do: "\\u{" <> Integer.to_string(code, 16) <> "}"

  # The exact command a host-command call runs, verbatim: the shell string, the
  # git argv, a declared command's executable and args, or the task a coding
  # agent is given.
  defp command_text(%Capability{name: "shell"}, %{"command" => command}) when is_binary(command),
    do: command

  defp command_text(%Capability{name: "git_write"}, args),
    do: join_words(["git", Map.get(args, "command") | extra_list(Map.get(args, "args"))])

  defp command_text(%Capability{executor: {CommandTool, :execute, [spec]}}, args) do
    join_words(
      [Map.get(spec, :command) | Map.get(spec, :args, [])] ++
        extra_list(Map.get(args, "args")) ++ [Map.get(args, "prompt")]
    )
  end

  defp command_text(%Capability{metadata: %{coding_run?: true}}, args),
    do: argument_value(Map.get(args, "prompt"))

  defp command_text(%Capability{}, args), do: Jason.encode!(args)

  # Where a host command runs, when the call or the turn says: `shell`'s
  # `working_dir`, else the turn's folder; `git_write`'s `repo`; a coding run's
  # `cwd`.
  # On a computer the turn's folder is the server's, so only the call's own.
  defp command_folder(%Capability{name: "shell"}, args, %{computer: %Computer{}}),
    do: Map.get(args, "working_dir")

  defp command_folder(%Capability{name: "shell"}, args, context),
    do: Map.get(args, "working_dir") || Map.get(context, :cwd)

  defp command_folder(%Capability{name: "git_write"}, args, _context), do: Map.get(args, "repo")

  defp command_folder(%Capability{metadata: %{coding_run?: true}}, args, _context),
    do: Map.get(args, "cwd")

  defp command_folder(%Capability{}, _args, _context), do: nil

  # The computer a command runs on (M97 §6.4), named on a line of its own.
  defp computer_line(%{computer: %Computer{name: name}}), do: [{"Computer", name}]
  defp computer_line(_context), do: []

  defp folder_line(folder) when is_binary(folder), do: [{"Folder", folder}]
  defp folder_line(_none), do: []

  # A coding run hands every argument but its task and folder to the vendor CLI
  # (or to the run's own limits), so each is shown on a named line, in this
  # order; one not named here follows as JSON, so nothing that will run is
  # hidden from the owner.
  @coding_run_argument_lines [
    {"harness", "Harness"},
    {"append_system_prompt", "Extra instructions"},
    {"append_system_prompt_file", "Extra instructions file"},
    {"add_dirs", "Extra directories"},
    {"permission_mode", "Permission mode"},
    {"sandbox", "Sandbox"},
    {"allowed_tools", "Allowed tools"},
    {"disallowed_tools", "Disallowed tools"},
    {"profile", "Profile"},
    {"model", "Model"},
    {"effort", "Effort"},
    {"images", "Images"},
    {"output_schema", "Output schema"},
    {"json_schema", "JSON schema"},
    {"resume", "Resumes session"},
    {"continue", "Continues the last session"},
    {"max_turns", "Max turns"},
    {"bare", "Bare mode"},
    {"ephemeral", "Ephemeral"},
    {"timeout_minutes", "Time limit (minutes)"},
    {"progress", "Progress updates"}
  ]
  @coding_run_shown_keys ["prompt", "cwd" | Enum.map(@coding_run_argument_lines, &elem(&1, 0))]

  defp argument_lines(%Capability{metadata: %{coding_run?: true}}, args) do
    named =
      for {key, label} <- @coding_run_argument_lines,
          Map.has_key?(args, key),
          do: {label, shown_argument(key, Map.fetch!(args, key))}

    named ++ other_arguments(Map.drop(args, @coding_run_shown_keys))
  end

  defp argument_lines(%Capability{}, _args), do: []

  defp other_arguments(rest) when map_size(rest) == 0, do: []
  defp other_arguments(rest), do: [{"Other arguments", Jason.encode!(rest)}]

  defp shown_argument("harness", name), do: Harnesses.label(name)
  defp shown_argument(_key, value), do: argument_value(value)

  # A file of extra instructions is passed to the vendor CLI by path, so the
  # owner cannot review its contents in a confirmation: such a held run is
  # refused rather than parked.
  defp unshown_file?(%{capability: %Capability{metadata: %{coding_run?: true}}, args: args}),
    do: Map.has_key?(args, "append_system_prompt_file")

  defp unshown_file?(_call), do: false

  defp argument_value(value) when is_binary(value), do: value

  defp argument_value(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1), do: Enum.join(values, ", "), else: Jason.encode!(values)
  end

  defp argument_value(value), do: Jason.encode!(value)

  defp redacted(text, context),
    do: ToolTelemetry.redact(text, Map.get(context, :redact_values, []))

  defp extra_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp extra_list(_absent), do: []

  defp join_words(parts), do: parts |> Enum.filter(&is_binary/1) |> Enum.join(" ")

  # Why the owner is asked: the shared channel, what the turn read, or both.
  defp reason_phrase(%{shared_channel?: true, sources: []}), do: shared_channel_reason()

  defp reason_phrase(%{shared_channel?: true, sources: sources}),
    do: shared_channel_reason() <> ", and " <> read_reason(sources)

  defp reason_phrase(%{sources: []}), do: "Fermix could not tell what this request read first"
  defp reason_phrase(%{sources: sources}), do: "this request came " <> read_reason(sources)

  defp shared_channel_reason,
    do: "this request came from a shared Buzz channel, where other people can send messages"

  defp read_reason(sources) do
    shown = sources |> Enum.take(@max_source_labels) |> Enum.join(", ")
    "after reading content someone else could have written (#{shown})"
  end

  defp bounded(text, max) when is_binary(text) do
    if String.length(text) <= max, do: text, else: String.slice(text, 0, max) <> "…"
  end

  # What the owner reads once a confirmed call ran. A coding run returns its
  # launch acknowledgment, so they read which run started, where, and where its
  # outcome lands; every other call, its bounded output.
  defp ran_text(%Capability{metadata: %{coding_run?: true}}, record, output) do
    case Jason.decode(output) do
      {:ok, %{"run_id" => run_id}} when is_binary(run_id) ->
        coding_run_started(record, run_id)

      {:ok, %{"status" => "awaiting_acknowledgment"}} ->
        "#{record.tool} did not start: you were asked to acknowledge a change to " <>
          "coding-harness config first."

      _not_a_launch ->
        output_text(record, output)
    end
  end

  defp ran_text(%Capability{}, record, output), do: output_text(record, output)

  defp output_text(record, output), do: "#{record.tool} ran: #{shown_outcome(output, record)}"

  defp coding_run_started(record, run_id) do
    folder = record.args |> Map.get("cwd") |> argument_value()

    "#{Harnesses.label(record.args["harness"])} started coding run " <>
      shown_outcome(run_id, record) <>
      " in " <>
      shown_outcome(folder, record) <>
      ". It reports back into the chat that asked for it when it finishes."
  end

  # --- model-facing text (fixed, never carries the token) -------------------

  # Why the command needs the owner's consent at all, before why now.
  defp what(%{capability: capability}) do
    case gate_kind(capability, %{}) do
      :access_sensitive -> "is an access-sensitive command"
      :host_command -> "runs a command Fermix cannot sandbox here"
    end
  end

  # An effect outside the machine waits for the owner in its own words: what it
  # does (its module's `effect/0` and `effect_name/0`) and its own window. The
  # confirmation already shows the owner all of it, so the turn says only that
  # it waits, in one short sentence, and repeats none of it.
  defp chat_text(%{confirmation: _rendered, capability: %{name: tool} = capability} = call) do
    "Not done yet: #{tool} #{effect_of(capability)}, and #{reason_phrase(call)}, so the owner " <>
      "must confirm it. A confirmation that shows them everything it would do is now in this " <>
      "chat and expires in #{effect_window()}. Tell the owner in one short sentence that " <>
      "#{effect_name(capability)} waits for their confirmation, without repeating anything " <>
      "the confirmation shows, then stop. Do not call #{tool} again: it goes ahead the moment " <>
      "they confirm."
  end

  defp chat_text(%{capability: %{name: tool}} = call) do
    "Not sent. #{tool} #{what(call)} and #{reason_phrase(call)}, so the " <>
      "owner must confirm it. A confirmation is now in this chat and expires in 60 seconds. " <>
      "Tell the owner and stop. Do not call #{tool} again: it runs the moment they confirm."
  end

  defp inbox_text(%{confirmation: _rendered, capability: %{name: tool} = capability} = call) do
    "Not done yet: #{tool} #{effect_of(capability)}, and #{reason_phrase(call)}, so the " <>
      "confirmation, which shows the owner everything it would do, went to the owner's own " <>
      "chat and expires in #{effect_window()}. Tell the owner in one short sentence that " <>
      "#{effect_name(capability)} waits for their confirmation there, without repeating " <>
      "anything the confirmation shows, then stop. Do not call #{tool} again: it goes ahead " <>
      "the moment they confirm."
  end

  defp inbox_text(%{capability: %{name: tool}} = call) do
    "Not sent. #{tool} #{what(call)} and #{reason_phrase(call)}, so the " <>
      "confirmation went to the owner's own chat. Say it is waiting on the owner's " <>
      "confirmation there, then stop. Do not call #{tool} again: it runs the moment they confirm."
  end

  defp voice_text(tool) do
    "Not sent yet. The owner must say yes. Ask them in one short sentence whether to run " <>
      "#{tool} with these arguments, then wait. Do not call it again: Fermix runs it when " <>
      "it hears their yes and tells you what happened."
  end

  defp waiting_text({:ok, effect_name}) do
    "Not run: #{effect_name} the owner has not confirmed yet is waiting on their answer, and " <>
      "nothing else runs until they give it. Tell the owner it is waiting, then stop."
  end

  defp waiting_text(:none) do
    "Not run: a command that needs the owner's confirmation is already waiting on their " <>
      "answer, and nothing else runs until they give it. Tell the owner it is waiting, then stop."
  end

  defp existing_text do
    "Not sent. A confirmation for this exact request is already waiting on the owner. " <>
      "Do not call it again."
  end

  defp done_text(tool, outcome) do
    "Already done after the owner confirmed: #{outcome}. Do not send #{tool} again."
  end

  defp full_text(tool) do
    "#{tool} was not sent: too many confirmations are waiting; try again shortly."
  end

  defp unshown_file_text(tool) do
    "#{tool} was not run: it names a file of extra instructions " <>
      "(append_system_prompt_file) whose contents the owner cannot review in a " <>
      "confirmation. Put the instructions in the task, or ask the owner to run it themselves."
  end

  defp command_too_long_text(tool) do
    "#{tool} was not run: the command is too long for the owner to confirm safely. " <>
      "Ask the owner to run a shorter command, or run it themselves."
  end

  # Composed here for every effect: a confirmation is shown whole or not at all.
  defp effect_too_long_text(tool) do
    "#{tool} was not run: what it would do is too long to show the owner whole in one " <>
      "confirmation. Call it again with shorter arguments."
  end

  defp mismatch_text(tool) do
    "#{tool} was not sent: this call does not match the request the owner confirmed."
  end

  defp changed_text(tool) do
    "#{tool} did not run: the command changed since the owner was asked (it was removed, or " <>
      "its plugin was turned off, no longer marks it, or signs in under a different " <>
      "profile). Ask again."
  end

  defp refusal_text(:access_sensitive, reason, call),
    do: refusal_text(reason, call.capability.name)

  # An effect outside the machine, refused where the owner cannot be asked: it
  # says what the call does, why the owner must confirm it, and why this turn
  # cannot ask them, never a word about commands or sandboxes.
  defp refusal_text(:external_effect, reason, %{capability: %{name: tool} = capability} = call) do
    "#{tool} was not run: it #{effect_of(capability)}, and #{reason_phrase(call)}, so the " <>
      "owner must confirm it in their own chat. " <> effect_rule(reason)
  end

  defp refusal_text(:sign_in, :sign_in_not_allowed, _call) do
    "Not signed in: Fermix signs in to a website only when the owner asks in their own " <>
      "chat or the Fermix app, or in a scheduled job of theirs whose allowed tools name " <>
      "browser, never from a delegated worker, a cue or a shared channel. Ask the owner to " <>
      "request the sign-in from their own chat or the Fermix app. (sign_in_not_allowed)"
  end

  defp refusal_text(:sign_in, :sign_in_not_on_voice, _call) do
    "Not signed in: a sign-in is not approved on a voice call. Tell the owner to ask for it " <>
      "in their own chat or the Fermix app, where they approve it. (sign_in_not_on_voice)"
  end

  # The host-command refusal names the same reason the park prompt would
  # (`reason_phrase/1`), so it never claims "came after content" when the only
  # taint is a shared channel or an unstamped context.
  defp refusal_text(:host_command, reason, %{capability: %{name: tool}} = call) do
    "#{tool} was not run: Fermix cannot sandbox commands here, and #{reason_phrase(call)}. " <>
      host_rule(reason, tool) <> chain_note(call)
  end

  # A follow-up turn's coding run is refused when it left the chain's folder or
  # read something else (`chained_run?/3`); say what would have run it.
  defp chain_note(%{capability: %{metadata: %{coding_run?: true}}, context: context} = call) do
    if follow_up_turn?(context) do
      " A coding run's follow-up turn starts the next run without asking only in that " <>
        "run's own starting folder, with the same coding harness, once per run, before it " <>
        "reads anything else, and carrying only its task, folder, model, effort and limits." <>
        harness_note(call)
    else
      ""
    end
  end

  defp chain_note(_call), do: ""

  # A call that named another harness than the finished run's is told which it was.
  defp harness_note(%{args: args, context: context}) do
    case HarnessSupport.harness(args, context) do
      {:ok, _the_finished_runs} -> ""
      {:error, reason} -> " " <> HarnessSupport.sentence(reason)
    end
  end

  defp effect_rule(:worker),
    do: "A delegated worker cannot ask them. Report that the owner must ask for it directly."

  defp effect_rule(:cue_run) do
    "A task woken by a cue cannot ask them. Report what you found; the owner can ask for it " <>
      "in their own chat."
  end

  defp effect_rule(:scheduled) do
    "A scheduled run cannot ask them. Report what you found; the owner can ask for it in their " <>
      "own chat."
  end

  defp effect_rule(:unattended) do
    "Only a request the owner makes in their own chat or the Fermix app can ask them, and " <>
      "this turn is not one. Tell the owner to ask for it there."
  end

  defp effect_rule(:voice_surface) do
    "A voice call cannot show them what they would confirm. Tell the owner to ask for it in " <>
      "their own chat or the Fermix app."
  end

  defp effect_rule(:no_surface) do
    "Fermix has no private chat to ask them on. Tell the owner to ask for it in their own " <>
      "chat or the Fermix app."
  end

  defp effect_of(capability), do: effect_module!(capability).effect()
  defp effect_name(capability), do: effect_module!(capability).effect_name()

  defp host_rule(:worker, _tool) do
    "A delegated worker never runs one after such content. Report that the owner must ask " <>
      "for it directly."
  end

  defp host_rule(:cue_run, _tool) do
    "A task woken by a cue never runs one. Report what you found; the owner can run it " <>
      "from their own chat."
  end

  defp host_rule(:unattended, _tool) do
    "After such content it runs only when the owner asks directly in their chat, the Fermix " <>
      "app or by voice, or from a scheduled job that names it."
  end

  defp host_rule(:not_allowlisted, tool) do
    "This scheduled job does not name it. The owner can recreate the job from their own " <>
      "chat and name #{tool} in its allowed tools."
  end

  defp host_rule(:no_surface, _tool) do
    "It needs the owner's confirmation and Fermix has no private chat to ask them on. Ask " <>
      "from the Fermix app or your own chat."
  end

  defp host_rule(:voice_surface, _tool) do
    "A voice call cannot show the owner the exact command, so it is not asked aloud. Tell " <>
      "the owner to ask for it from their own chat or the Fermix app."
  end

  defp refusal_text(:worker, tool) do
    "#{tool} was not sent: it never runs from a delegated worker. Report that the owner " <>
      "must ask for it directly."
  end

  defp refusal_text(:cue_run, tool) do
    "#{tool} was not sent: a task woken by a cue never runs an access-sensitive command. " <>
      "Report what you found; the owner can run it from their own chat."
  end

  defp refusal_text(:unattended, tool) do
    "#{tool} was not sent: it runs only when the owner asks directly in their chat, the " <>
      "Fermix app or by voice, or from a scheduled job that names it."
  end

  defp refusal_text(:not_allowlisted, tool) do
    "#{tool} was not sent: this scheduled job does not name it. The owner can recreate the " <>
      "job from their own chat and name #{tool} in its allowed tools."
  end

  defp refusal_text(:no_surface, tool) do
    "#{tool} was not sent: it needs the owner's confirmation and Fermix has no private chat " <>
      "to ask them on. Ask from the Fermix app, your own chat, or by voice."
  end

  defp job_refusal(registry, name) do
    case CapabilityRegistry.find(registry, name) do
      {:ok, %Capability{metadata: %{tool_module: Browser}}} -> sign_in_job_refusal()
      _command -> job_refusal(name)
    end
  end

  defp sign_in_job_refusal do
    "A scheduled job that names browser signs in to websites with the logins you saved, so " <>
      "it can be set up, changed or run now only when you ask directly, from your own " <>
      "chat, app or voice. Ask again directly. A job that does not use the browser can be " <>
      "given allowed tools that leave it out."
  end

  # The owner's answers to a question about a job, whichever question it was.
  defp job_denied_text(change) do
    "The owner said no, so the job was not #{undone(change)}. Do not ask again; tell the " <>
      "owner it was not done."
  end

  defp job_unanswered_text(change) do
    "The owner did not answer within #{div(Timeouts.sign_in_approval(), 1_000)} seconds, so " <>
      "the job was not #{undone(change)}. Tell the owner, and ask again once they are back."
  end

  defp job_not_delivered_text(change) do
    "Fermix could not ask the owner about this job here, so it was not #{undone(change)}. " <>
      "Ask the owner to make the request from their own chat or the Fermix app."
  end

  defp undone(:set_up), do: "set up"
  defp undone(:changed), do: "changed"
  defp undone(:run_now), do: "run"
  defp undone(:resumed), do: "resumed"

  defp job_refusal(tool) do
    "A scheduled job that may run #{tool} can be set up, changed or run now only when you " <>
      "ask directly, from your own chat, app or voice, in a request that has read nothing " <>
      "from outside. Ask again directly."
  end

  # A job with every tool, on a turn that is not the owner's own or cannot ask
  # them. A new job can be set up with its tools named instead, which the
  # sentence says; a job that exists holds the list it was set up with.
  defp every_tool_refusal(:set_up) do
    "Not set up: this request read content from outside, and a job with no allowed_tools " <>
      "gets every tool, including commands Fermix cannot sandbox here. Call schedule_job " <>
      "again with allowed_tools naming the tools the job's task needs; skill_name can stay. " <>
      "If you cannot tell which tools it needs, ask the owner."
  end

  defp every_tool_refusal(change) do
    "Not #{undone(change)}: this request read content from outside, and this job names no " <>
      "tools, so its runs get every tool, including commands Fermix cannot sandbox here. " <>
      "Only the owner can allow that, from their own chat or the Fermix app. Tell the owner."
  end

  # The owner's own turn, which could not be asked (a voice call, no chat to
  # ask on, too many questions waiting).
  defp every_tool_not_asked_text(:set_up), do: every_tool_refusal(:set_up)
  defp every_tool_not_asked_text(change), do: job_not_delivered_text(change)

  defp every_tool_too_long_text(:set_up) do
    "Not set up: this request read content from outside, so the owner must allow a job " <>
      "with no allowed_tools, and this one is too long to show them whole in one message. " <>
      "Call schedule_job again with allowed_tools naming the tools the job's task needs, " <>
      "or with a shorter task."
  end

  defp every_tool_too_long_text(change) do
    "Not #{undone(change)}: this request read content from outside, so the owner must " <>
      "allow a job that names no tools, and what this call would leave is too long to " <>
      "show them whole in one message. Tell the owner it was not #{undone(change)}."
  end

  # A list naming a tool that widens it (`widens?/2`), in a turn that could not
  # run every host command itself.
  defp widening_refusal(:set_up, names) do
    "Not set up: this request read content from outside, and #{words(names)} in " <>
      "allowed_tools #{verb(names, "lets", "let")} the job start a skill or set up, change " <>
      "or start other jobs, which reaches commands Fermix cannot sandbox here. Call " <>
      "schedule_job again without #{verb(names, "it", "them")}."
  end

  defp widening_refusal(change, names) do
    "Not #{undone(change)}: this request read content from outside, and #{words(names)} in " <>
      "this job's allowed_tools #{verb(names, "lets", "let")} it start a skill or set up, " <>
      "change or start other jobs, which reaches commands Fermix cannot sandbox here. The " <>
      "owner can ask again in a request that has read nothing from outside."
  end

  defp verb([_one], singular, _plural), do: singular
  defp verb(_several, _singular, plural), do: plural
end
