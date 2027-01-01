defmodule FermixCore.Agents.RuntimeContext do
  @moduledoc """
  Cached runtime context owned by `FermixCore.Agents.MainAgent`.

  Holds the file-backed prompt base (bootstrap + USER.md/MEMORY.md), the
  prompt accounting, the available-skills snapshot, and enumerated text
  profiles (filtered capabilities + generated runtime section). The cache
  is built lazily on the first inbound message inside the MainAgent
  GenServer and reused across messages for the server runtime epoch.
  Source changes are picked up by restarting Fermix or by an explicit skill
  reload, which invalidates this cache before the next message.

  ## Ownership model

  Mutation happens only inside the MainAgent GenServer. Spawned message
  tasks receive an **immutable snapshot** of the context through
  `task_runtime_state/1` and read from it; they never write back.

  See `docs/MAIN_AGENT_RUNTIME_CONTEXT_CACHE.md`.
  """

  alias FermixCore.Agents.AgentDefinition
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Deferral
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Plugins.PromptCatalog
  alias FermixCore.Prompt.Accounting
  alias FermixCore.Prompt.PromptComposer
  alias FermixCore.Prompt.RuntimeSections

  @type message :: %{role: String.t(), content: String.t()}

  @type profile :: %{
          trust: :operator | :guest,
          capabilities: [Capability.t()],
          dispatchable: [Capability.t()],
          runtime_message: message(),
          runtime_accounting: Accounting.entry()
        }

  @type t :: %__MODULE__{
          agent_id: String.t(),
          built_at_ms: integer(),
          base_messages: [message()],
          stable_messages: [message()],
          volatile_messages: [message()],
          volatile_names: [atom()],
          base_accounting: [Accounting.entry()],
          available_skills: [AgentDefinition.t()],
          operator_profile: profile(),
          guest_profile: profile(),
          harness_free_profiles: %{(:operator | :guest) => profile()}
        }

  defstruct [
    :agent_id,
    :built_at_ms,
    :base_messages,
    :stable_messages,
    :volatile_messages,
    :base_accounting,
    :available_skills,
    :operator_profile,
    :guest_profile,
    :harness_free_profiles,
    volatile_names: []
  ]

  @doc """
  Build a fresh runtime context for `agent_id`. Operator and guest
  profiles are built eagerly. Returns `{:error, reason}` if the prompt
  base cannot be composed (typically a malformed prompt file).

  Options:

    * `:agent_id` — required, binary
    * `:available_skills` — list of `AgentDefinition.t()`
    * `:capability_registry` — server name/pid (default
      `FermixCore.Capabilities.Registry`)
  """
  @spec build(keyword()) :: {:ok, t()} | {:error, term()}
  def build(opts) when is_list(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    available_skills = Keyword.get(opts, :available_skills, [])
    capability_registry = Keyword.get(opts, :capability_registry, CapabilityRegistry)

    with {:ok, base} <- PromptComposer.compose_base_with_metadata(opts) do
      split = PromptComposer.export_split(base.parts)
      operator_profile = build_profile(:operator, available_skills, capability_registry)
      guest_profile = build_profile(:guest, available_skills, capability_registry)

      {:ok,
       %__MODULE__{
         agent_id: agent_id,
         built_at_ms: System.system_time(:millisecond),
         base_messages: split.stable ++ split.volatile,
         stable_messages: split.stable,
         volatile_messages: split.volatile,
         volatile_names: for(%{tier: :volatile, name: name} <- base.parts, do: name),
         base_accounting: base.accounting,
         available_skills: available_skills,
         operator_profile: operator_profile,
         guest_profile: guest_profile,
         harness_free_profiles: %{
           operator: harness_free(operator_profile, available_skills, capability_registry),
           guest: harness_free(guest_profile, available_skills, capability_registry)
         }
       }}
    end
  end

  # The profile a turn runs on when a coding run launched there could not report
  # its outcome back (MILESTONE_29_ACP_AGENT_SURFACE §17.6): on a client-owned
  # channel that is an ACP session with no posting-capable identity, so every
  # harness tool self-hides. The M28 lesson is that the PROSE must move with the
  # wire — steering repository work to a coding run while no harness tool is
  # advertised sends the model at a tool it cannot call — so this variant
  # excludes the whole `:harness` category from the ONE list the profile is built
  # from, dropping the catalog section and the advertised schemas together.
  #
  # Nothing to exclude ⇒ the base profile IS the variant, so a host without the
  # harness pays neither the second build nor a second copy of the prompt.
  defp harness_free(profile, available_skills, capability_registry) do
    if Enum.any?(profile.dispatchable, &(&1.metadata[:category] == :harness)) do
      build_profile(profile.trust, available_skills, capability_registry,
        excluded_categories: [:harness]
      )
    else
      profile
    end
  end

  @doc """
  Build a single profile (capabilities + runtime section) for a trust
  level. Used by `build/1` for the enumerated profiles.

  Caller is expected to pass any additional filter knobs already
  resolved (allowed_tools, excluded_categories) for callers that need
  them; the default profile only constrains by trust.
  """
  @spec build_profile(:operator | :guest, [AgentDefinition.t()], GenServer.server(), keyword()) ::
          profile()
  def build_profile(trust, available_skills, capability_registry, opts \\ [])
      when trust in [:operator, :guest] and is_list(available_skills) and is_list(opts) do
    filter =
      [trust: trust]
      |> maybe_put(:allowed_tools, Keyword.get(opts, :allowed_tools))
      |> maybe_put(:excluded_categories, Keyword.get(opts, :excluded_categories))

    capabilities = CapabilityRegistry.list_for(capability_registry, filter)

    # M10 §3.2 partition: the wire advertises only the non-deferred schemas;
    # the dispatchable surface keeps everything (advertised ∪ deferred), both
    # derived from the same trust-filtered list. The prompt prose (capability
    # catalog + plugin index) is built from the FULL list — names stay visible,
    # only schemas defer.
    %{advertised: advertised} = Deferral.partition(capabilities)

    runtime_content =
      RuntimeSections.build(available_skills,
        capabilities: capabilities,
        trust: trust,
        plugins: PromptCatalog.entries(capabilities, Enum.map(available_skills, & &1.name))
      )

    %{
      trust: trust,
      capabilities: advertised,
      dispatchable: capabilities,
      runtime_message: %{role: "system", content: runtime_content},
      runtime_accounting: Accounting.entry(:runtime, nil, runtime_content)
    }
  end

  @doc """
  The profile of a turn that may only write its reply (M94 D23: the turn that
  reports a finished phone call). It carries no capability, offered or
  dispatchable, whatever the registry holds, and its runtime section says so
  (`RuntimeSections.reply_only/0`), prose and wire together: a tool its model
  names anyway is answered as not found, and nothing runs.
  """
  @spec reply_only_profile(:operator | :guest) :: profile()
  def reply_only_profile(trust) when trust in [:operator, :guest] do
    content = RuntimeSections.reply_only()

    %{
      trust: trust,
      capabilities: [],
      dispatchable: [],
      runtime_message: %{role: "system", content: content},
      runtime_accounting: Accounting.entry(:runtime, nil, content)
    }
  end

  @doc """
  Return the cached profile for `trust`.

  `harness_tools?: false` selects the harness-free variant (see `harness_free/3`)
  — the same trust surface with the `:harness` category excluded from prompt and
  wire alike. The caller decides with `Tools.HarnessSupport.harness_deliverable?/1`,
  which every harness tool's `advertise?/1` also asks. Defaults to the base
  profile, so every framework-delivered channel is unchanged.
  """
  @spec profile_for(t(), :operator | :guest, GenServer.server(), keyword()) :: profile()
  def profile_for(%__MODULE__{} = ctx, trust, _registry, opts)
      when trust in [:operator, :guest] and is_list(opts) do
    if Keyword.get(opts, :harness_tools?, true),
      do: base_profile(ctx, trust),
      else: Map.fetch!(ctx.harness_free_profiles, trust)
  end

  defp base_profile(%__MODULE__{operator_profile: operator}, :operator), do: operator
  defp base_profile(%__MODULE__{guest_profile: guest}, :guest), do: guest

  @doc """
  Assemble the full message list for a turn, stable tier first
  (cache stratification — M10 P1):
  `stable ++ profile.runtime_message ++ extra_system ++ volatile ++ history ++
  [user_message]`.

  `extra_system` is the turn-local system seam: messages that belong to THIS
  turn's origin rather than to the cached profile, spliced directly after the
  runtime contract so they read as part of the agent's standing instructions.
  A Live voice delegation puts its backend addendum here
  (MILESTONE_41_OPENAI_LIVE_VOICE.md §6.3) — it must never mutate the shared
  prompt a text conversation replays, so it is never cached into a profile.
  An owner's turn puts its `## Computers` section here too (M102 N10): a
  computer joins or goes away with nothing to rebuild a cached profile.
  Empty (the default) leaves every existing caller byte-identical.

  The volatile tier is the owner's memory (USER.md and MEMORY.md). A turn on
  the guest profile never carries it: the person being answered is not the
  person the memory describes.
  """
  @spec messages_for(t(), profile(), [map()], message(), [message()]) :: [message()]
  def messages_for(
        %__MODULE__{} = ctx,
        %{runtime_message: runtime_message} = profile,
        history,
        user_message,
        extra_system \\ []
      )
      when is_list(history) and is_map(user_message) and is_list(extra_system) do
    ctx.stable_messages ++
      [runtime_message] ++
      extra_system ++ memory_messages(ctx, profile) ++ history ++ [user_message]
  end

  defp memory_messages(_ctx, %{trust: :guest}), do: []
  defp memory_messages(%__MODULE__{volatile_messages: volatile}, _profile), do: volatile

  @doc """
  Compose the accounting list reported by `[:fermix, :agent, :prompt_context]`
  telemetry: base accounting + the runtime section accounting for the
  profile used on this turn. A guest turn is not sent the memory parts
  (`messages_for/5`), so it does not account for them.
  """
  @spec accounting_for(t(), profile()) :: [Accounting.entry()]
  def accounting_for(%__MODULE__{} = ctx, %{trust: :guest, runtime_accounting: runtime}) do
    Enum.reject(ctx.base_accounting, &(&1.name in ctx.volatile_names)) ++ [runtime]
  end

  def accounting_for(%__MODULE__{base_accounting: base}, %{runtime_accounting: runtime}) do
    base ++ [runtime]
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
