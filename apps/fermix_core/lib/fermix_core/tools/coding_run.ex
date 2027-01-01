defmodule FermixCore.Tools.CodingRun do
  @moduledoc """
  Delegate repo coding work to a local run of a coding harness: any that
  `FermixCore.Harness.Vendors` lists, one tool for them all.

  The tool authorizes the caller (attended operator or an allowlisted scheduled
  job), finds which harness runs (`Vendors.resolve/3`), sandbox-checks `cwd`,
  resolves where the terminal message must go, and admits the run through
  `Harness.Manager`. Runs are background-only (design §23.1): there is no inline
  path and no wait window, so the tool returns the run id immediately and the
  outcome comes back on its own — into this conversation for a chat origin, as
  durable delivery for a scheduled one.

  What a harness takes beside the tool's own arguments, its adapter declares
  (`c:FermixCore.Harness.Adapter.arguments/0`). The description and the schema, read when
  the tool is seeded, are of the harnesses installed then (`Vendors.offered/1`): each
  argument that not all of them take names those that do. One handed to a harness that does
  not take it is refused by name.

  Posture is the operator's, not the model's. Omitting a harness's posture argument
  emits no flag at all, so the run inherits what that CLI resolves for itself: the
  operator's own config and, in a repo the operator trusts, that repo's. That is the
  default and the reason runs are autonomous without the model asking for anything.
  Because a run's own child can write those repo files, `Harness.VendorConfig` watches
  them across every run. The model may still trade friction *within* the sandbox, but
  the values that delete the sandbox are refused at the tool boundary; see
  `HarnessSupport.@boundary_removing`.

  All GenServer reach is context-injectable (`:harness_manager`, and the lookups
  `HarnessSupport.vendor_opts/1` names) so tool tests stub the manager. The one refusal
  the owner can clear from chat, an unresolved vendor-config change (GAP3-1), becomes a
  `/confirm` prompt instead of an error.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  require Logger

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Delivery.FrozenOrigin
  alias FermixCore.Harness.Authorization
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.Consent
  alias FermixCore.Harness.Manager
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Vendors
  alias FermixCore.Sandbox
  alias FermixCore.Tools.HarnessSupport, as: Support
  alias FermixCore.Tools.RequestDirectoryAccess

  # The arguments every harness takes, which its adapter reads under these keys. The rest of
  # an adapter's are its own (fixed string → atom tables: no `String.to_atom` on model input).
  @shared_params [:model, :effort, :resume]
  @reserved ~w(prompt cwd harness timeout_minutes progress)
  @progress_table %{"quiet" => :quiet, "milestones" => :milestones}
  @end_turn " — end your turn now. Do not poll get_coding_run and do not wait for it."

  @impl true
  @spec name() :: String.t()
  def name, do: "coding_run"

  @impl true
  @spec description() :: String.t()
  def description do
    "Run a coding task inside a repository with a coding harness (#{labels(Vendors.offered(), " or ")}). " <>
      "Runs in the background; the outcome comes back on its own when it finishes."
  end

  @impl true
  @spec parameters() :: map()
  def parameters, do: parameters([])

  @doc "`parameters/0` for the harnesses that `opts` offer (`Vendors.offered/1`)."
  @spec parameters(keyword()) :: map()
  def parameters(opts) when is_list(opts) do
    offered = Vendors.offered(opts)

    %{
      type: "object",
      required: ["prompt", "cwd"],
      properties: Map.merge(declared(offered), own(Enum.map(offered, & &1.vendor())))
    }
  end

  defp own(names) do
    %{
      prompt: %{type: "string", description: "The coding task to carry out."},
      cwd: %{type: "string", description: "Absolute path of the repository/working directory."},
      harness: %{
        type: "string",
        enum: names,
        description: "The coding harness that runs it: #{Vendors.said(names)}.#{left_out(names)}"
      },
      model: %{type: "string", description: "Optional model override."},
      effort: %{type: "string", description: "Optional reasoning effort."},
      resume: %{
        type: "string",
        description: "Resume a prior session id, with the `harness` that ran it."
      },
      timeout_minutes: %{
        type: "integer",
        description: "Run wall-clock timeout in minutes (cap 240)."
      },
      progress: %{
        type: "string",
        enum: ["quiet", "milestones"],
        description: "Whether to send throttled progress notices."
      }
    }
  end

  # With one harness there is nothing to choose, so nothing is said of choosing.
  defp left_out([_only]), do: ""

  defp left_out(_several) do
    " Name one when the user asks for it. Left out, a run that goes on from a finished one " <>
      "keeps its harness, and a new one uses the owner's default, or the only one installed."
  end

  # Every adapter's own arguments. One that several take has one entry (they declare the
  # same), and one that not all take says which do.
  defp declared(adapters) do
    taken =
      for adapter <- adapters, {key, entry} <- adapter.arguments(), do: {key, adapter, entry}

    taken
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {key, takers} -> {key, entry(takers, adapters)} end)
  end

  defp entry([{_key, _adapter, entry} | _] = takers, adapters)
       when length(takers) == length(adapters),
       do: entry

  defp entry([{_key, _adapter, entry} | _] = takers, _adapters) do
    who = takers |> Enum.map(fn {_key, adapter, _entry} -> adapter end) |> labels(", ")
    %{entry | description: "#{who} only. #{entry.description}"}
  end

  defp labels(adapters, joined_by),
    do: Enum.map_join(adapters, joined_by, &Harnesses.label(&1.vendor()))

  @impl true
  def examples do
    [
      %{
        args: %{"prompt" => "Fix the failing auth test", "cwd" => "/Users/me/repos/app"},
        note: "background run in a repo"
      }
    ]
  end

  @impl true
  def failure_modes do
    [
      %{tag: "not_authorized", description: "not an attended operator or allowlisted job"},
      %{
        tag: "consent_required",
        description: "the owner has not yet approved coding-harness launches on this machine"
      },
      %{
        tag: "harness_unnamed",
        description: "several harnesses are installed and none is the owner's default"
      },
      %{tag: "cwd_denied", description: "the working directory is outside the sandbox roots"},
      %{tag: "cli_unavailable", description: "the harness's CLI is not installed or not on PATH"},
      %{
        tag: "vendor_config_changed",
        description:
          "an earlier run changed coding-harness config in this repo; it waits for the " <>
            "owner's one-time acknowledgment, or for the change to be reverted or committed"
      },
      %{tag: "max_active", description: "the concurrent-run limit is reached"}
    ]
  end

  @impl true
  def requires_setup, do: nil

  @impl true
  def category, do: :harness

  @doc """
  Advertise only when the harness is enabled, the owner has approved coding harnesses
  on this machine, a run launched on this turn could report its outcome back
  (`HarnessSupport.harness_deliverable?/1`), and the authorization gate would pass.
  `approved` joins the gate per design §23.4 — an unusable harness advertises nothing and
  Fermix does the coding itself.
  """
  @spec advertise?(map()) :: boolean()
  def advertise?(context) when is_map(context) do
    Config.enabled?() and Config.approved?() and
      Support.harness_deliverable?(context) and
      Authorization.authorize(name(), context) == :ok
  end

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context),
    do: Support.run(name(), args, context, fn -> run(args, context) end)

  defp run(args, context) do
    with :ok <- Authorization.authorize(name(), context),
         {:ok, prompt} <- Support.required_string(args, "prompt"),
         {:ok, raw_cwd} <- Support.required_string(args, "cwd"),
         {:ok, harness} <- resolve_harness(args, raw_cwd, context),
         :ok <- ensure_consent(harness, raw_cwd, context),
         {:ok, cwd} <- resolve_cwd(harness, raw_cwd, context),
         {:ok, params} <- harness_params(harness, args, context),
         {:ok, opts} <- parse_opts(args),
         {:ok, session_id} <- fetch_session_id(context),
         {:ok, snapshot} <- FrozenOrigin.resolve(context),
         asked = Map.merge(opts, %{prompt: prompt, cwd: cwd, params: params}),
         {:ok, run_id} <- start_run(harness, asked, {session_id, snapshot}, context) do
      Support.success_json(launched_map(run_id, harness, Map.get(snapshot, :origin_kind)))
    else
      {:error, {:vendor_config_changed, change}} -> request_acknowledgment(change, context)
      {:error, reason} -> Support.error(reason)
    end
  end

  # --- The harness --------------------------------------------------------

  # With none installed, the owner of a SCHEDULED origin hears of it as of any other block
  # (spec D8), under the harness they chose to run where a task names none.
  defp resolve_harness(args, raw_cwd, context) do
    with {:error, :cli_unavailable} = none <- Support.harness(args, context) do
      default = Vendors.run_default(Support.vendor_opts(context))
      if default, do: maybe_block_scheduled(default, raw_cwd, :cli_unavailable, context)
      none
    end
  end

  # What the harness is given: the arguments every one takes and its own, and no other's.
  defp harness_params(harness, args, context) do
    own = adapter!(harness, context).arguments()
    key_table = Map.new(@shared_params ++ Keyword.keys(own), &{Atom.to_string(&1), &1})

    with {:error, {:unknown_param, key}} <- Support.vendor_params(args, key_table, @reserved),
         do: {:error, {:unknown_param, key, Harnesses.label(harness)}}
  end

  defp adapter!(harness, context) do
    {:ok, adapter} = Vendors.adapter(harness, Support.vendor_opts(context))
    adapter
  end

  # --- Vendor-config acknowledgment (GAP3-1) -------------------------------

  # An earlier run changed config a coding CLI runs on its own at launch, so the
  # Manager refused this launch until the owner acknowledges it. Where the turn
  # has the sandbox `/confirm` flow, that is one prompt through the same injected
  # `approval_fn` `request_directory_access` uses: confirming records the
  # acknowledgment and re-ingests this request, which then launches. A turn with
  # none (a scheduled job, a client-owned surface such as ACP) gets the refusal,
  # which names the files and how to clear them.
  defp request_acknowledgment(change, context) do
    if RequestDirectoryAccess.attended_operator?(context) do
      ask_owner(change, context)
    else
      Support.error({:vendor_config_changed, change})
    end
  end

  defp ask_owner(change, context) do
    request = %{
      acknowledge_vendor_config: change.run_id,
      provenance: UntrustedContent.resume_provenance(context)
    }

    case context.approval_fn.(request) do
      {:ok, _token, :existing} ->
        Support.success_json(awaiting_map())

      {:ok, token, :new} ->
        context.reply_fn.({:approval_prompt, owner_prompt(change, token, context), token})
        Support.success_json(awaiting_map())
    end
  end

  defp owner_prompt(change, token, context) do
    VendorConfig.acknowledgment_prompt(change) <>
      "\n\n" <> RequestDirectoryAccess.approval_line(token, context)
  end

  defp awaiting_map do
    %{
      status: "awaiting_acknowledgment",
      detail:
        "Nothing launched: a previous coding run changed coding-harness config that runs on " <>
          "its own when a coding harness starts, and the owner has been asked to acknowledge " <>
          "it. This request resumes on its own once they confirm — end your turn now and " <>
          "do not retry this tool."
    }
  end

  # --- First-use consent --------------------------------------------------

  # The consent gate (design §23.3), checked after authorization and before any
  # ledger/manager work: a config read, never a prompt. `:consent_required`
  # additionally ledgers `blocked/:consent_required` + delivers for a SCHEDULED
  # origin — the same D8 split the cwd denial uses.
  defp ensure_consent(harness, raw_cwd, context) do
    case Consent.ensure_approved() do
      :ok ->
        :ok

      {:error, :consent_required} = error ->
        maybe_block_scheduled(harness, raw_cwd, :consent_required, context)
        error
    end
  end

  # --- Working directory --------------------------------------------------

  # A cwd denial returns the tool error to the caller; for a SCHEDULED origin the
  # denial is ALSO ledgered `blocked/:workspace_denied` and delivered (spec D8 /
  # design §12.1 — the owner must hear a cron repo was not granted). Attended chat
  # gets the refusal inline in the tool result and no row is written.
  defp resolve_cwd(harness, raw_cwd, context) do
    case Sandbox.working_dir(raw_cwd, :harness_cwd, context) do
      {:ok, cwd} -> {:ok, cwd}
      {:error, reason} -> ledger_scheduled_denial(harness, raw_cwd, reason, context)
    end
  end

  defp ledger_scheduled_denial(harness, raw_cwd, reason, context) do
    # Best-effort owner notification (mirrors delivery/memory write-back): the
    # tool always returns the denial; the ledgered block rides alongside only when
    # the origin is scheduled and its target resolves.
    maybe_block_scheduled(harness, raw_cwd, :workspace_denied, context)
    {:error, reason}
  end

  defp maybe_block_scheduled(harness, raw_cwd, reason, context) do
    with {:ok, snapshot} <- FrozenOrigin.resolve(context),
         "scheduled" <- Map.get(snapshot, :origin_kind),
         {:ok, session_id} <- fetch_session_id(context) do
      block = %{
        vendor: harness,
        cwd: raw_cwd,
        snapshot: snapshot,
        origin_session_id: session_id,
        reason: reason
      }

      Manager.block_scheduled(block, manager(context))
    end
  end

  # --- Options ------------------------------------------------------------

  defp parse_opts(args) do
    with {:ok, timeout} <- timeout_minutes(args),
         {:ok, progress} <- Support.optional_enum(args, "progress", @progress_table, :quiet) do
      {:ok, %{timeout_minutes: timeout, progress: progress}}
    end
  end

  defp timeout_minutes(args) do
    Support.optional_capped_int(args, "timeout_minutes", Config.default_timeout_minutes(), 1, 240)
  end

  defp fetch_session_id(context) do
    case Map.get(context, :session_id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _missing -> {:error, :missing_session}
    end
  end

  # --- Admission ----------------------------------------------------------

  defp start_run(harness, asked, {session_id, snapshot}, context) do
    request = %{
      vendor: harness,
      adapter: adapter!(harness, context),
      prompt: asked.prompt,
      cwd: asked.cwd,
      ctx: plan_ctx(asked.cwd, context),
      params: asked.params,
      snapshot: snapshot,
      origin_session_id: session_id,
      timeout_minutes: asked.timeout_minutes,
      progress: asked.progress,
      # A run launched from a continuation turn inherits depth+1 on its row, so
      # the chain stays bounded (design §23.2). The turn's depth rides the context.
      continuation_depth: Support.continuation_depth(context),
      continued_from_run_id: Support.continued_from_run_id(context),
      # The access gate dispatched this as the chain's next run: the Manager
      # admits it only as its finished run's first child.
      sole_continuation: Map.get(context, :access_gate) == "chained",
      elsewhere: open_elsewhere(harness, asked.params, context)
    }

    Manager.start_run(request, manager(context))
  end

  # The sessions other apps have open now, for a run that goes on in one: such an app never
  # shows what the run sends there, and goes on from its own conversation, so the Manager
  # refuses that run. The harness is asked here, off the Manager, and at each such run: Code's
  # own word can be a moment old. One that cannot be read, or not said of, stops no run. A
  # harness that is not asked this (`c:FermixCore.Coding.Harness.holds/1`) refuses such a run
  # by itself.
  defp open_elsewhere(harness, params, context) do
    goes_on? = is_binary(params[:resume]) or params[:continue] == true
    if goes_on? and Harnesses.can?(harness, :holds), do: held(harness, context), else: %{}
  end

  defp held(harness, context) do
    module = Harnesses.fetch!(harness)
    ask = Map.get(context, :harness_holds, &module.holds/1)

    case ask.(context |> Map.take([:find_executable]) |> Map.to_list()) do
      {:ok, %{held: held}} ->
        Map.reject(held, fn {_session, how} -> how == :unsaid end)

      {:error, reason} ->
        Logger.warning(
          "#{name()} goes on in a #{Harnesses.label(harness)} session no one could look up: " <>
            inspect(reason)
        )

        %{}
    end
  end

  defp plan_ctx(cwd, context) do
    %{cwd: cwd}
    |> maybe_put(:sandbox_config, Map.get(context, :sandbox_config))
    |> maybe_put(:find_executable, Map.get(context, :find_executable))
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp manager(context), do: Map.get(context, :harness_manager, Manager)

  # --- Result shaping -----------------------------------------------------

  # Background-only (design §23.1): the launch acknowledgement is the whole
  # result. It says the outcome comes back on its own so the model ends the turn
  # — polling `get_coding_run` is what killed a real turn before this changed.
  # Where it comes back is the origin's own answer (§23.2's two configurations): a
  # chat origin re-enters this conversation, a scheduled one is delivered to the
  # job's frozen target — never promise a continuation an origin does not get. It names the
  # harness, which a call that left it to the default has no other way to know.
  defp launched_map(run_id, harness, origin_kind) do
    %{
      run_id: run_id,
      status: "launched",
      harness: harness,
      detail: launched_detail(origin_kind)
    }
  end

  defp launched_detail("scheduled") do
    "The coding run is executing in the background. Its outcome is delivered to " <>
      "this job's configured target when it finishes#{@end_turn}"
  end

  defp launched_detail(_chat) do
    "The coding run is executing in the background. It reports back into this " <>
      "conversation on its own when it finishes#{@end_turn}"
  end
end
