defmodule FermixChannels.Gateway.Commands.Compact do
  @moduledoc false

  @behaviour FermixChannels.Gateway.Command

  require Logger

  alias FermixChannels.Gateway.Commands.Authorization
  alias FermixCore.ComputerHistory.Taint
  alias FermixCore.Memory.Compactor
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Providers.Failover
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.Selection
  alias FermixCore.Telemetry

  @impl true
  def name, do: "compact"

  @impl true
  def aliases, do: []

  @impl true
  def description, do: "Compact this conversation history now."

  @impl true
  def authorize(message, metadata, context),
    do: Authorization.owner_only(message, metadata, context)

  # The command compacts in passes (`Compactor`): each a compaction of a
  # snapshot of its own, made on the checkpoint the pass before it committed,
  # while a committed pass says more remains, up to `Compactor.max_passes/0`.
  # The first leaves a conversation within its budget as it is ("Nothing to
  # compact"); each after it is forced, since the turns the pass before left
  # for it may be within the budget. Its one reply says what the passes did.
  @impl true
  def execute(_message, reply_fn, context) do
    run = %{
      conversation_key: Map.fetch!(context, :conversation_key),
      conversation_store: Map.fetch!(context, :conversation_store),
      context: context
    }

    snapshot = snapshot(run)
    before_tokens = Compactor.estimate_tokens(snapshot.messages)

    case routes_from_context(context) do
      {:ok, routes} ->
        run
        |> Map.put(:routes, routes)
        |> compaction_passes(snapshot, %{passes: 0, after_tokens: nil})
        |> reply(reply_fn, before_tokens)

      {:error, reason} ->
        Logger.error("forced compaction route selection failed: #{inspect(reason)}")
        reply_fn.({:text, "Compaction failed: #{inspect(reason)}."})
        {:error, reason}
    end
  end

  defp snapshot(run),
    do:
      ConversationStore.get_history_snapshot(run.conversation_key,
        server: run.conversation_store
      )

  # What the request did: the passes it committed, the size the last one
  # left, and how it ended.
  defp compaction_passes(run, snapshot, done) do
    case compaction_pass(run, snapshot, done.passes + 1) do
      {:committed, after_tokens, more?} ->
        next_pass(run, %{done | passes: done.passes + 1, after_tokens: after_tokens}, more?)

      ending ->
        Map.put(done, :ending, ending)
    end
  end

  # The next pass reads a snapshot of its own, whose prior is the checkpoint
  # the pass before committed. At the bound the request stops with what its
  # passes committed, and sends the owner back for another only when one
  # would act: with what is left still over the budget.
  defp next_pass(_run, done, false), do: Map.put(done, :ending, :done)

  defp next_pass(run, done, true) do
    cond do
      done.passes < Compactor.max_passes() -> compaction_passes(run, snapshot(run), done)
      done.after_tokens > forced_compact_budget(run.context, hd(run.routes)) -> ended(done, :more)
      true -> ended(done, :done)
    end
  end

  defp ended(done, ending), do: Map.put(done, :ending, ending)

  defp compaction_pass(run, %{messages: history, version: version, checkpoint: prior}, pass) do
    before_tokens = Compactor.estimate_tokens(history)

    # Strict Computer History taint (MILESTONE_32 §13.6): the forced command
    # masks exactly like auto-compaction — a history-tainted turn must not
    # ride an ungranted-remote hop of this chain. On a permitted chain the
    # history passes through untouched.
    masked_history = Taint.mask_for_chain(history, run.routes)

    run.routes
    |> compaction_routes(before_tokens)
    |> run_compaction(
      %{messages: masked_history, prior: prior, force?: pass > 1},
      run.context,
      run.conversation_key
    )
    |> handle_result(%{run: run, version: version, before_tokens: before_tokens, pass: pass})
  end

  # Same primary/fallback chain and shared executor as auto-compaction (§7),
  # on the snapshot's history and its latest checkpoint as the prior.
  defp run_compaction(
         routes,
         %{messages: history, prior: prior} = pass,
         context,
         conversation_key
       ) do
    attempt = fn {route_key, adapter_opts} ->
      # Route opts may carry a pre-bound :adapter (the AgentLoop.bind_route
      # seam); unwrap Compactor's tag so the shared executor classifies the
      # real provider reason.
      {route_adapter, adapter_opts} = Keyword.pop(adapter_opts, :adapter)

      result =
        Compactor.compact(history,
          enabled: true,
          force: pass.force?,
          token_budget: forced_compact_budget(context, {route_key, adapter_opts}),
          route: {route_key, adapter_opts},
          adapter: route_adapter,
          prior: prior,
          context: compaction_context(conversation_key, context)
        )

      case result do
        {:error, {:compaction_failed, reason}} -> {:error, reason}
        other -> other
      end
    end

    Telemetry.timed_us(fn ->
      Failover.run_chain(routes, attempt, telemetry: %{agent: "main", surface: :compact_command})
    end)
  end

  # The checkpoint commits with the replace, so a stale one leaves none. A
  # committed pass answers the size it left and whether more remains.
  defp handle_result({{:ok, %{compacted?: true} = compacted}, duration_us}, pass) do
    run = pass.run

    case ConversationStore.replace_history(run.conversation_key, compacted.messages,
           server: run.conversation_store,
           agent_id: Map.get(run.context, :memory_agent_id, "main"),
           owner_id: Map.get(run.context, :memory_owner_id, "default"),
           expected_version: pass.version,
           checkpoint: compacted.checkpoint
         ) do
      :ok ->
        after_tokens = Compactor.estimate_tokens(compacted.messages)
        emit_forced_compaction(pass, after_tokens, duration_us, compacted.more?)
        {:committed, after_tokens, compacted.more?}

      {:error, :stale_history} ->
        :stale
    end
  end

  defp handle_result({{:ok, %{compacted?: false}}, _duration_us}, _pass), do: :nothing

  defp handle_result({{:error, reason}, _duration_us}, _pass) do
    Logger.error("forced compaction failed: #{inspect(reason)}")
    {:failed, reason}
  end

  # Each committed pass is said, with which pass of the request it was, the
  # most one request makes, and whether more remains after it.
  defp emit_forced_compaction(pass, after_tokens, duration_us, more?) do
    :telemetry.execute(
      [:fermix, :compaction, :forced],
      %{before_tokens: pass.before_tokens, after_tokens: after_tokens, duration_us: duration_us},
      %{
        conversation_key: pass.run.conversation_key,
        pass: pass.pass,
        max_passes: Compactor.max_passes(),
        more?: more?
      }
    )
  end

  # The one reply: as it always was for a request whose first pass did not
  # commit, or that one pass finished; with the passes that ran and how the
  # request ended for one of several.
  defp reply(%{passes: 0, ending: :nothing}, reply_fn, before_tokens) do
    reply_fn.({:text, "Nothing to compact (#{format_tokens(before_tokens)} tokens)."})
    :ok
  end

  defp reply(%{passes: 0, ending: :stale}, reply_fn, _before_tokens) do
    reply_fn.({:text, "Conversation changed while compacting; run /compact again."})
    :ok
  end

  defp reply(%{passes: 0, ending: {:failed, reason}}, reply_fn, _before_tokens) do
    reply_fn.({:text, "Compaction failed: #{inspect(reason)}."})
    {:error, reason}
  end

  defp reply(done, reply_fn, before_tokens) do
    reply_fn.(
      {:text,
       "Compacted#{in_passes(done.passes)}: #{format_tokens(before_tokens)} -> " <>
         "#{format_tokens(done.after_tokens)} tokens.#{ending(done.ending)}"}
    )

    outcome(done.ending)
  end

  defp in_passes(1), do: ""
  defp in_passes(passes), do: " in #{passes} passes"

  defp ending(ending) when ending in [:done, :nothing], do: ""
  defp ending(:more), do: " More remains; run /compact again."
  defp ending(:stale), do: " The conversation changed while compacting; run /compact again."
  defp ending({:failed, reason}), do: " The next pass failed: #{inspect(reason)}."

  defp outcome({:failed, reason}), do: {:error, reason}
  defp outcome(_ending), do: :ok

  defp routes_from_context(%{route: {_route_key, _adapter_opts} = route}), do: {:ok, [route]}
  defp routes_from_context(_context), do: Selection.ordered_routes()

  # Skip-not-clamp (§7): the lead route always stays; a fallback whose
  # context window cannot fit the prompt is excluded, never clamped to.
  defp compaction_routes([lead | rest], prompt_tokens) do
    [
      lead
      | Enum.filter(rest, fn {route_key, _opts} ->
          ModelCatalog.context_window_for(route_key.provider, route_key.model) >= prompt_tokens
        end)
    ]
  end

  defp forced_compact_budget(context, {route_key, _adapter_opts}) do
    context_budget =
      Map.get(context, :context_window) ||
        ModelCatalog.context_budget_for(route_key.provider, route_key.model)

    trunc(context_budget * 0.5)
  end

  defp compaction_context(conversation_key, context) do
    %{
      conversation_key: conversation_key,
      memory_agent_id: Map.get(context, :memory_agent_id, "main"),
      memory_owner_id: Map.get(context, :memory_owner_id, "default")
    }
  end

  defp format_tokens(tokens) when is_integer(tokens) do
    tokens
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
