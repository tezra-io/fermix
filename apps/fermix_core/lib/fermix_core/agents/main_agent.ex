defmodule FermixCore.Agents.MainAgent do
  @moduledoc """
  Persistent Main Agent runtime holder.

  Owns the per-agent runtime-context cache (system prompt + capability surface),
  its invalidation, and conversation auto-compaction failure backoff. Channel
  messages no longer arrive here directly — the gateway (`FermixChannels.Gateway.Queue`)
  owns FIFO scheduling and calls `checkout_turn_state/2` to obtain a built
  turn-state snapshot, then runs the turn via `FermixCore.Agents.TurnRunner`.

  Keeping the cache here (rather than in the gateway) preserves the one-way
  dependency: core builds runtime context from skills, capabilities, and memory;
  the gateway never reconstructs core state. Invalidation is driven by core
  lifecycle events — skill reload (`reload_skills/1`) and memory-review writes
  (`invalidate_runtime_context/2`, called by the reviewer).

  Every turn crosses `checkout_turn_state/2`, whichever channel or background
  run asks, so it is where a device-role engine (`FermixCore.Home.Role`) refuses
  one by name, `{:device_role, sentence}`, before any runtime context is built.

  Started by Application supervisor with :permanent restart.
  """

  use GenServer, restart: :permanent

  require Logger

  alias FermixCore.Agents.AgentSupervisor
  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Agents.RuntimeContext
  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Agents.VoiceCall
  alias FermixCore.ComputerHistory
  alias FermixCore.ComputerHistory.Gate.Snapshot
  alias FermixCore.Home.Role
  alias FermixCore.Memory.Config
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Reviewer
  alias FermixCore.Memory.Store
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Providers.RouteResolver
  alias FermixCore.Providers.Selection
  alias FermixCore.Realtime.SessionSupervisor
  alias FermixCore.Realtime.VoiceBridge
  alias FermixCore.Reply
  alias FermixCore.Telemetry
  alias FermixCore.Tools.HarnessSupport

  @max_auto_compaction_failures 512

  # GenServer.call timeout for checkout: a runtime-context cache miss builds the
  # context inline (skills + capabilities + memory). Bounded generously so a
  # cold first turn never times out, while still failing rather than hanging.
  @checkout_timeout_ms 30_000

  @type thread_scope :: :root | String.t() | integer()

  @type channel_message :: %{
          :content => String.t(),
          :sender => String.t(),
          :channel => String.t(),
          :chat_id => String.t(),
          :reply_fn => Reply.reply_fn(),
          optional(:typing_fn) => (-> any()),
          optional(:typing_interval_ms) => pos_integer(),
          optional(:typing_timeout_ms) => pos_integer(),
          optional(:thread_ts) => String.t() | integer() | nil,
          optional(:thread_scope) => thread_scope() | nil
        }

  @type status :: %{
          name: String.t(),
          health: :online,
          pid: pid(),
          available_skills: [String.t()],
          provider: atom() | nil,
          primary_provider: atom() | nil,
          fallback_providers: [atom()],
          model: String.t() | nil,
          memory: %{
            review_interval_hours: non_neg_integer(),
            agent_id: String.t(),
            owner_id: String.t()
          }
        }

  # --- Client API ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Ensure the runtime context is built (caching on miss) and return a turn-state
  snapshot for `FermixCore.Agents.TurnRunner.run/2` plus the cache status.
  """
  @spec checkout_turn_state(GenServer.server(), channel_message()) ::
          {:ok, map(), :hit | :miss} | {:error, term()}
  def checkout_turn_state(server \\ __MODULE__, msg) do
    GenServer.call(server, {:checkout_turn_state, msg}, @checkout_timeout_ms)
  end

  @spec status(GenServer.server()) :: status()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  end

  @spec reload_skills(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def reload_skills(server \\ __MODULE__) do
    GenServer.call(server, :reload_skills)
  end

  @spec invalidate_runtime_context(GenServer.server(), atom()) :: :ok
  def invalidate_runtime_context(server \\ __MODULE__, reason \\ :external)
      when is_atom(reason) do
    GenServer.call(server, {:invalidate_runtime_context, reason})
  end

  @doc """
  Record the provider-reported `context_tokens` a conversation's most recent
  turn left, replacing any earlier value, so the next turn's preflight
  auto-compaction gate reads the real measure (consistent with the
  post-delivery gate). A 0 is no measurement. Best-effort cast, written by
  `TurnRunner`, which decides the value: at a turn's commit, off the reply
  path, or when the provider refuses the turn for context length — mirrors
  `clear_auto_compaction_failure`.
  """
  @spec record_context_tokens(GenServer.server(), ConversationKey.t(), non_neg_integer()) :: :ok
  def record_context_tokens(server, conversation_key, tokens)
      when is_integer(tokens) and tokens >= 0 do
    GenServer.cast(server, {:record_context_tokens, conversation_key, tokens})
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    Logger.info("Main Agent started")

    skill_registry = Keyword.get(opts, :skill_registry, SkillRegistry)

    adapter_overrides = resolved_adapter_overrides(opts)

    state = %{
      # The role this boot recorded, read once; a test hands in another.
      engine_role: Keyword.get_lazy(opts, :engine_role, &Role.recorded/0),
      provider: Keyword.get(opts, :provider, FermixCore.Providers.OpenAI),
      capability_registry:
        Keyword.get(opts, :capability_registry, FermixCore.Capabilities.Registry),
      adapter_overrides: adapter_overrides,
      ordered_routes: resolved_ordered_routes(opts, adapter_overrides),
      # Whether Computer History can surface in this home (M97 §8.3), asked at
      # each turn, since a computer may offer it or stop: injectable so the
      # pinning seam is provable on every CI leg.
      computer_history_surfaces:
        Keyword.get(opts, :computer_history_surfaces, &ComputerHistory.surfaces?/0),
      adapter: Keyword.get(opts, :adapter),
      adapter_opts: Keyword.get(opts, :adapter_opts, []),
      agent_supervisor: Keyword.get(opts, :agent_supervisor, AgentSupervisor),
      skill_registry: skill_registry,
      available_skills: load_available_skills(skill_registry),
      conversation_store: Keyword.get(opts, :conversation_store, ConversationStore),
      task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      journal_base_dir: Keyword.get(opts, :journal_base_dir),
      memory_store: Keyword.get(opts, :memory_store, Store),
      memory_repo: Keyword.get(opts, :memory_repo, Config.repo_server(opts)),
      memory_reviewer: Keyword.get(opts, :memory_reviewer, Reviewer),
      # The bridge a typed turn asks whether a call in the chat is up (M56
      # §4.4). `nil` resolves the one Channels registers, at each checkout:
      # Channels boots after this process.
      voice_bridge: Keyword.get(opts, :voice_bridge),
      memory_agent_id: Config.agent_id(opts),
      memory_owner_id: Config.owner_id(opts),
      review_interval_hours: Config.review_interval_hours(opts),
      review_max_messages: Config.review_max_messages(opts),
      review_input_token_budget: Config.review_input_token_budget(opts),
      review_failure_backoff_ms: Config.review_failure_backoff_ms(opts),
      runtime_context: nil,
      compaction_failures: %{},
      context_tokens: %{}
    }

    {:ok, state}
  end

  # Bakes the configured provider/default_model/reasoning_effort into the
  # agent's adapter_overrides at boot so RouteResolver picks them up at
  # request time. Explicit opts win:
  #   * If the caller sets `:provider` in opts, opts win whole — the config
  #     block belongs to a different provider and its model/reasoning_effort
  #     would leak across providers (e.g. `:openai_codex`'s effort applied
  #     to an `:anthropic` route).
  #   * Otherwise, config provides provider+model+reasoning_effort and
  #     explicit opts override per-key.
  # The snapshot is taken once at init; live config edits require a daemon
  # restart (BootReport.restart_required? already enforces this for the
  # wizard).
  defp resolved_adapter_overrides(opts) do
    explicit = Keyword.get(opts, :adapter_overrides, [])

    if Keyword.has_key?(explicit, :provider) do
      explicit
    else
      Keyword.merge(adapter_overrides_from_config(), explicit)
    end
  end

  # Derives the chosen provider through PrimaryConfig (primary flag, else
  # legacy agent.provider) — never reads agent.provider directly, so the
  # baked overrides can't diverge from the flag after a primary switch.
  defp adapter_overrides_from_config do
    providers = Application.get_env(:fermix_core, :providers, [])
    agent_config = Application.get_env(:fermix_core, :agent, [])

    case PrimaryConfig.chosen_in(providers, agent_config) do
      {:ok, nil} ->
        []

      {:ok, provider} ->
        chosen_provider_overrides(provider, providers)

      {:error, :multiple_primary} ->
        Logger.error(
          "MainAgent: more than one provider has primary = true in config.toml; " <>
            "mark exactly one provider primary"
        )

        []
    end
  end

  defp chosen_provider_overrides(provider, providers) do
    if provider in ModelCatalog.providers() do
      provider_config = Keyword.get(providers, provider, [])

      [provider: provider]
      |> maybe_put_override(:model, Keyword.get(provider_config, :default_model))
      |> maybe_put_override(:reasoning_effort, Keyword.get(provider_config, :reasoning_effort))
    else
      Logger.warning(
        "MainAgent ignoring unknown provider #{inspect(provider)} in :fermix_core, :agent, :provider"
      )

      []
    end
  end

  defp maybe_put_override(overrides, _key, nil), do: overrides
  defp maybe_put_override(overrides, key, value), do: Keyword.put(overrides, key, value)

  # Boot snapshot of the ordered provider route chain (§5): primary first,
  # configured fallbacks behind it. EXPLICIT caller overrides (opts) stay
  # strict — a one-route list, no fallbacks — because an override's
  # model/effort must never leak onto other providers' routes. The
  # config-derived overrides (primary flag) take the Selection chain.
  # Returns nil when the snapshot cannot be built — TurnRunner then resolves
  # per turn so the clear config error raises loudly on the turn path
  # instead of crash-looping the daemon at boot.
  defp resolved_ordered_routes(opts, adapter_overrides) do
    cond do
      Keyword.get(opts, :adapter) -> nil
      adapter_capable?(Keyword.get(opts, :provider)) -> nil
      Keyword.get(opts, :adapter_overrides, []) != [] -> strict_route(adapter_overrides)
      true -> selection_routes()
    end
  end

  defp strict_route(adapter_overrides) do
    [RouteResolver.resolve!(adapter_overrides)]
  rescue
    error ->
      Logger.error("MainAgent could not resolve provider route: #{Exception.message(error)}")
      nil
  end

  defp selection_routes do
    case Selection.ordered_routes() do
      {:ok, routes} ->
        routes

      {:error, reason} ->
        Logger.error("MainAgent could not build provider routes: #{inspect(reason)}")
        nil
    end
  end

  defp adapter_capable?(nil), do: false

  defp adapter_capable?(mod) when is_atom(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :chat, 3)
  end

  @impl true
  def handle_call({:checkout_turn_state, msg}, _from, state) do
    with :ok <- Role.admit(state.engine_role),
         {:ok, state, cache_status} <- ensure_runtime_context(state) do
      {:reply, {:ok, turn_state(state, msg), cache_status}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:status, _from, state) do
    {:reply, status_from_state(state), state}
  end

  def handle_call(:reload_skills, _from, state) do
    case SkillRegistry.reload(state.skill_registry) do
      {:ok, summary} ->
        active_voice_session_count()
        |> log_stale_voice_sessions()

        next_state = %{
          state
          | available_skills: Map.get(summary, :skills, []),
            runtime_context: nil
        }

        {:reply, {:ok, summary}, next_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:invalidate_runtime_context, _reason}, _from, state) do
    {:reply, :ok, %{state | runtime_context: nil}}
  end

  def handle_call({:record_auto_compaction_failure, conversation_key, failed_at_ms}, _from, state) do
    {:reply, :ok,
     update_in(state.compaction_failures, fn failures ->
       failures
       |> Map.put(conversation_key, failed_at_ms)
       |> prune_auto_compaction_failures()
     end)}
  end

  @impl true
  def handle_cast({:clear_auto_compaction_failure, conversation_key}, state) do
    {:noreply, update_in(state.compaction_failures, &Map.delete(&1, conversation_key))}
  end

  # A 0 is no measurement, which an absent key already reads as: the map keeps
  # only real measurements.
  def handle_cast({:record_context_tokens, conversation_key, 0}, state) do
    {:noreply, update_in(state.context_tokens, &Map.delete(&1, conversation_key))}
  end

  def handle_cast({:record_context_tokens, conversation_key, tokens}, state)
      when is_integer(tokens) and tokens > 0 do
    {:noreply,
     update_in(state.context_tokens, fn tracked ->
       tracked
       |> Map.put(conversation_key, tokens)
       |> prune_context_tokens()
     end)}
  end

  # --- Internals ---

  # Snapshot of everything `TurnRunner.run/2` needs to execute a turn. Built
  # under the GenServer (so the runtime context is the freshly-cached one) and
  # handed to the gateway, which runs the turn in a supervised task.
  defp turn_state(state, msg) do
    # The gate is built BEFORE the rest of the snapshot because it decides the
    # chain the turn runs on (§9.4 pinning): a history-bearing owner turn keeps
    # only the hops granted for history, and every downstream reader (the loop's
    # routes, the taint masks, a subagent's inherited chain) takes that one value
    # from here.
    gate = TurnRunner.computer_history_gate(msg, state.ordered_routes, gate_opts(state))
    # `:none` on every non-voice turn. A Live delegation runs against the store
    # its call names (the durable one when it joins the chat, M56 §4.1, or a
    # private call's own, ephemeral unless the call persists) and skips memory
    # review, both frozen HERE with the rest of the snapshot so a mid-call
    # change cannot split the turn's history from its review decision (M41 §5.2).
    voice_call = VoiceCall.from_message(msg)

    %{
      provider: state.provider,
      capability_registry: state.capability_registry,
      adapter_overrides: state.adapter_overrides,
      ordered_routes: turn_routes(gate, state.ordered_routes),
      adapter: state.adapter,
      adapter_opts: state.adapter_opts,
      skill_registry: state.skill_registry,
      agent_supervisor: state.agent_supervisor,
      available_skills: state.available_skills,
      conversation_store: conversation_store(state, voice_call),
      memory_review?: memory_review?(voice_call),
      task_supervisor: state.task_supervisor,
      journal_base_dir: state.journal_base_dir,
      memory_store: state.memory_store,
      memory_repo: state.memory_repo,
      memory_reviewer: state.memory_reviewer,
      memory_agent_id: state.memory_agent_id,
      memory_owner_id: state.memory_owner_id,
      review_interval_hours: state.review_interval_hours,
      review_max_messages: state.review_max_messages,
      review_input_token_budget: state.review_input_token_budget,
      review_failure_backoff_ms: state.review_failure_backoff_ms,
      runtime_context: state.runtime_context,
      main_agent_server: self(),
      compaction_failures: state.compaction_failures,
      last_context_tokens: Map.get(state.context_tokens, ConversationKey.from(msg), 0),
      # The Computer History gate, frozen with the rest of the turn snapshot
      # (MILESTONE_32 "snapshotted once per turn"): the section injection, the
      # recall tool gates, and the commit-time taint stamp all read this one
      # decision, so a mid-turn config flip cannot split them.
      computer_history_gate: gate,
      # The Live call in the chat as this turn is told of it (M56 §4.4), frozen
      # HERE, so a message that waited in the queue is judged when it runs and
      # the line, the silent ending and its telemetry read one answer.
      live_call: live_call(state, msg, voice_call)
    }
  end

  # Only an owner's turn of the chat is told, and a hand-off never is: it is
  # the call's own turn, and runs in the chat's conversation by its key
  # override. Nor is a report Fermix starts there (a finished run's notice,
  # above zero in its chain): nobody typed it, so it is no material for the
  # call, and it must never end with no reply, which only a turn told of the
  # call is offered. Channels answers from the call registry and the companion
  # clients attached, for the channel the turn came on (the Mac's and the
  # phone's turns share the chat, M56 D9); with no bridge registered no call
  # can be up.
  defp live_call(state, msg, :none) do
    with :operator <- Map.get(msg, :source_trust),
         0 <- HarnessSupport.continuation_depth(Map.get(msg, :metadata) || %{}),
         {:ok, bridge} <- voice_bridge(state),
         {:ok, call} <- bridge.chat_call(ConversationKey.from(msg), Map.fetch!(msg, :channel)) do
      call
    else
      _not_told -> nil
    end
  end

  defp live_call(_state, _msg, {:ok, _voice_call}), do: nil

  defp voice_bridge(%{voice_bridge: nil}), do: VoiceBridge.resolve()
  defp voice_bridge(%{voice_bridge: bridge}) when is_atom(bridge), do: {:ok, bridge}

  defp conversation_store(_state, {:ok, %{conversation_store: store}}), do: store
  defp conversation_store(state, :none), do: state.conversation_store

  defp memory_review?({:ok, _voice_call}), do: false
  defp memory_review?(:none), do: true

  defp gate_opts(state), do: [surfaces?: state.computer_history_surfaces.()]

  # The turn's effective chain: the Gate's pinned list, or the boot snapshot when
  # the Gate pinned nothing (history off, a non-owner turn, or the boot
  # config-error path where there is no chain to pin).
  defp turn_routes(%Snapshot{} = gate, boot_routes) do
    log_pinned_chain(gate)
    gate.routes || boot_routes
  end

  # One line per pinned turn: the operator's failover really is narrower while
  # history is on, and a chain that silently lost a hop is undiagnosable.
  defp log_pinned_chain(%Snapshot{dropped_hops: []}), do: :ok

  defp log_pinned_chain(%Snapshot{routes: routes, dropped_hops: dropped}) do
    Logger.info(
      "computer_history: owner turn pinned to #{provider_names(routes)}; " <>
        "failover to #{Enum.map_join(dropped, ", ", &to_string/1)} disabled while history is on"
    )
  end

  # Only ever called on a PINNED chain, which the Gate builds only when every hop
  # names an atom provider — so both route shapes below are exhaustive here.
  defp provider_names(routes) do
    Enum.map_join(routes, ", ", fn route -> to_string(route_provider(route)) end)
  end

  defp route_provider({route_key, _opts}), do: Map.get(route_key, :provider)
  defp route_provider(route_key) when is_map(route_key), do: Map.get(route_key, :provider)

  defp ensure_runtime_context(state) do
    case state.runtime_context do
      %RuntimeContext{} = ctx ->
        {:ok, %{state | runtime_context: ctx}, :hit}

      nil ->
        case build_runtime_context(state) do
          {:ok, ctx} ->
            {:ok, %{state | runtime_context: ctx}, :miss}

          {:error, reason} ->
            Logger.error("runtime context build failed: #{inspect(reason)}")
            {:error, reason}
        end
    end
  end

  defp build_runtime_context(state) do
    {result, duration_us} =
      Telemetry.timed_us(fn ->
        RuntimeContext.build(
          agent_id: state.memory_agent_id,
          available_skills: state.available_skills,
          capability_registry: state.capability_registry
        )
      end)

    case result do
      {:ok, ctx} ->
        emit_runtime_context_build(state, ctx, duration_us, :ok, nil)
        {:ok, ctx}

      {:error, reason} ->
        emit_runtime_context_build(state, nil, duration_us, :error, reason)
        {:error, reason}
    end
  end

  defp emit_runtime_context_build(state, ctx, duration_us, status, reason) do
    metadata = %{
      agent: state.memory_agent_id,
      status: status
    }

    metadata = if reason, do: Map.put(metadata, :reason, reason), else: metadata

    measurements = %{
      duration_us: duration_us,
      base_message_bytes: runtime_context_base_bytes(ctx)
    }

    :telemetry.execute([:fermix, :runtime_context, :build], measurements, metadata)
  end

  defp runtime_context_base_bytes(%RuntimeContext{base_messages: messages}),
    do: messages_bytes(messages)

  defp runtime_context_base_bytes(_other), do: 0

  defp messages_bytes(messages) do
    Enum.reduce(messages, 0, fn message, total ->
      total +
        byte_size(to_string(Map.get(message, :content) || Map.get(message, "content") || ""))
    end)
  end

  defp prune_auto_compaction_failures(failures)
       when map_size(failures) <= @max_auto_compaction_failures do
    failures
  end

  defp prune_auto_compaction_failures(failures) do
    failures
    |> Enum.sort_by(fn {_conversation_key, failed_at} -> failed_at end, :desc)
    |> Enum.take(@max_auto_compaction_failures)
    |> Map.new()
  end

  # Bounds the carried context_tokens map the same way as compaction_failures
  # (reusing @max_auto_compaction_failures) so it can't grow unbounded. Keeps
  # the conversations whose latest turn measured heaviest — the ones most
  # likely to need preflight compaction next turn.
  defp prune_context_tokens(tracked)
       when map_size(tracked) <= @max_auto_compaction_failures do
    tracked
  end

  defp prune_context_tokens(tracked) do
    tracked
    |> Enum.sort_by(fn {_conversation_key, tokens} -> tokens end, :desc)
    |> Enum.take(@max_auto_compaction_failures)
    |> Map.new()
  end

  defp load_available_skills(skill_registry) do
    case safe_skill_registry_call(fn -> SkillRegistry.list_detailed(skill_registry) end) do
      {:ok, skills} -> skills
      {:error, _reason} -> []
    end
  end

  defp active_voice_session_count do
    SessionSupervisor.active_sessions()
  catch
    :exit, reason ->
      Logger.debug(
        "Realtime session supervisor unavailable during skill reload: #{inspect(reason)}"
      )

      0
  end

  defp log_stale_voice_sessions(0), do: :ok

  defp log_stale_voice_sessions(count) when is_integer(count) and count > 0 do
    Logger.info(
      "skills reloaded; #{count} active realtime voice session(s) keep their existing skill snapshot until restarted"
    )
  end

  defp status_from_state(state) do
    primary = status_primary(state)

    %{
      name: "main",
      health: :online,
      pid: self(),
      available_skills: skill_names(state.available_skills),
      # Legacy `provider` maps to the primary for API compatibility (§8).
      provider: primary,
      primary_provider: primary,
      fallback_providers: status_fallbacks(state, primary),
      model: status_model(state, primary),
      memory: %{
        review_interval_hours: state.review_interval_hours,
        agent_id: state.memory_agent_id,
        owner_id: state.memory_owner_id
      }
    }
  end

  # The CONFIGURED primary, not the route-chain leader: when the primary is
  # unconfigured, Selection drops it from the chain and a fallback leads —
  # status must still name the configured primary (and list the serving
  # fallback as a fallback), matching what readiness reports (§8).
  defp status_primary(state) do
    Keyword.get(state.adapter_overrides, :provider) ||
      lead_route_provider(state.ordered_routes) ||
      provider_name(state.provider)
  end

  defp lead_route_provider([{lead_key, _opts} | _rest]), do: lead_key.provider
  defp lead_route_provider(_routes), do: nil

  defp status_fallbacks(%{ordered_routes: [_ | _] = routes}, primary) do
    routes
    |> Enum.map(fn {route_key, _opts} -> route_key.provider end)
    |> Enum.reject(&(&1 == primary))
  end

  defp status_fallbacks(_state, _primary), do: []

  # The primary's model — from its route when it is in the chain, else from
  # the baked overrides (its configured default_model).
  defp status_model(%{ordered_routes: [_ | _] = routes} = state, primary) do
    Enum.find_value(routes, Keyword.get(state.adapter_overrides, :model), fn {route_key, _opts} ->
      if route_key.provider == primary, do: route_key.model
    end)
  end

  defp status_model(state, _primary), do: Keyword.get(state.adapter_overrides, :model)

  defp skill_names(skills) when is_list(skills) do
    skills
    |> Enum.map(&Map.get(&1, :name))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  defp provider_name(FermixCore.Providers.OpenAI), do: :openai
  defp provider_name(FermixCore.Providers.OpenAI.Responses), do: :openai
  defp provider_name(FermixCore.Providers.OpenAI.ChatCompletions), do: :openai
  defp provider_name(FermixCore.Providers.OpenAI.ChatGPTPlan), do: :openai_codex
  defp provider_name(FermixCore.Providers.Anthropic.Messages), do: :anthropic
  defp provider_name(FermixCore.Providers.XAI.Responses), do: :xai

  defp provider_name(provider) when is_atom(provider) do
    case Atom.to_string(provider) do
      "Elixir." <> _module_name -> nil
      _provider_atom -> provider
    end
  end

  defp provider_name(_provider), do: nil

  defp safe_skill_registry_call(fun) do
    {:ok, fun.()}
  catch
    :exit, reason -> {:error, reason}
  end
end
