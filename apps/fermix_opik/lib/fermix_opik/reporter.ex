defmodule FermixOpik.Reporter do
  @moduledoc """
  Attaches to Fermix's telemetry events and forwards them to the `Aggregator`.

  The handler runs in the emitting process, so it does the minimum possible:
  stamp a wall-clock time and `cast` to the aggregator. All reconstruction and
  I/O happen elsewhere.
  """

  alias FermixOpik.Aggregator

  @events [
    [:fermix, :provider, :call],
    [:fermix, :provider, :failover],
    [:fermix, :tool, :exec],
    [:fermix, :agent_loop, :context_compaction],
    [:fermix, :agent_loop, :context_recovery],
    [:fermix, :compaction, :auto],
    [:fermix, :compaction, :auto_skipped],
    [:fermix, :compaction, :forced],
    [:fermix, :memory, :write],
    [:fermix, :memory, :review],
    [:fermix, :agent, :start],
    [:fermix, :agent, :stop],
    [:fermix, :agent, :task_start],
    [:fermix, :agent, :task_complete],
    [:fermix, :agent, :message],
    [:fermix, :agent, :message_error],
    [:fermix, :skill, :invoke],
    [:fermix, :job, :run_start],
    [:fermix, :job, :run_complete],
    [:fermix, :job, :run_error],
    [:fermix, :job, :heal],
    [:fermix, :job, :heal_run_start],
    [:fermix, :job, :heal_run_complete],
    [:fermix, :job, :heal_run_error],
    [:fermix, :code, :notice],
    [:fermix, :code, :message],
    [:fermix, :code, :recap],
    [:fermix, :code, :terminal_switch],
    [:fermix, :code, :terminal_request],
    [:fermix, :harness, :run_start],
    [:fermix, :harness, :run_complete],
    [:fermix, :harness, :run_error],
    [:fermix, :harness, :progress],
    [:fermix, :soul_curation, :run_start],
    [:fermix, :soul_curation, :run_complete],
    [:fermix, :soul_curation, :run_error],
    [:fermix, :skill_curation, :run_start],
    [:fermix, :skill_curation, :run_complete],
    [:fermix, :skill_curation, :run_error],
    [:fermix, :skill_curation, :proposal_actioned],
    [:fermix, :channel, :stream],
    [:fermix, :plugin, :dist],
    [:fermix, :plugin, :auth],
    [:fermix, :mcp_client, :lifecycle],
    [:fermix, :reminder, :lifecycle],
    [:fermix, :open_loop, :checkin, :start],
    [:fermix, :open_loop, :checkin, :complete],
    [:fermix, :open_loop, :checkin, :error],
    [:fermix, :open_loop, :skipped],
    [:fermix, :open_loop, :settled],
    [:fermix, :open_loop, :fault],
    [:fermix, :open_loop, :reaction],
    [:fermix, :realtime, :call_start],
    [:fermix, :realtime, :session_created],
    [:fermix, :realtime, :session_updated],
    [:fermix, :realtime, :provider_error],
    [:fermix, :realtime, :reconnect],
    [:fermix, :realtime, :screen_feed_start],
    [:fermix, :realtime, :screen_feed_stop],
    [:fermix, :realtime, :call_stop],
    [:fermix, :voice_live, :call_start],
    [:fermix, :voice_live, :session_started],
    [:fermix, :voice_live, :delegation_start],
    [:fermix, :voice_live, :delegation_stop],
    [:fermix, :voice_live, :provider_error],
    [:fermix, :voice_live, :call_stop],
    [:fermix, :voice_live, :phone_detached],
    [:fermix, :voice_live, :phone_resumed],
    [:fermix, :accessory, :call_link],
    [:fermix, :voice_gist, :run_start],
    [:fermix, :voice_gist, :run_complete],
    [:fermix, :voice_gist, :run_error],
    [:fermix, :cue_filter, :run_start],
    [:fermix, :cue_filter, :run_complete],
    [:fermix, :cue_filter, :run_error],
    [:fermix, :cue, :lifecycle],
    [:fermix, :meeting, :run_start],
    [:fermix, :meeting, :run_complete],
    [:fermix, :meeting, :run_error],
    [:fermix, :meeting, :phase],
    [:fermix, :phone_call, :run_start],
    [:fermix, :phone_call, :run_complete],
    [:fermix, :phone_call, :run_error],
    [:fermix, :doctor, :session_start],
    [:fermix, :doctor, :session_complete],
    [:fermix, :doctor, :session_error],
    [:fermix, :management_job, :start],
    [:fermix, :management_job, :complete],
    [:fermix, :computer_use, :session_start],
    [:fermix, :computer_use, :session_complete],
    [:fermix, :computer_use, :session_error],
    [:fermix, :computer_use, :session_pause],
    [:fermix, :computer_use, :session_resume],
    [:fermix, :computer_invocation, :start],
    [:fermix, :computer_invocation, :complete],
    [:fermix, :computer_invocation, :error],
    [:fermix, :timeout, :expired],
    [:fermix, :attachment, :save],
    [:fermix, :checklist, :read],
    [:fermix, :checklist, :edit],
    [:fermix, :trip, :read],
    [:fermix, :trip, :edit],
    [:fermix, :trip_place, :run_start],
    [:fermix, :trip_place, :run_complete],
    [:fermix, :trip_place, :run_error]
  ]

  @handler_id "fermix-opik-reporter"

  @doc "The telemetry events this reporter consumes."
  @spec events() :: [[atom()]]
  def events, do: @events

  @spec attach(keyword()) :: :ok | {:error, :already_exists}
  def attach(opts \\ []) do
    aggregator = Keyword.get(opts, :aggregator, Aggregator)
    handler_id = Keyword.get(opts, :handler_id, @handler_id)

    :telemetry.attach_many(handler_id, @events, &__MODULE__.handle_event/4, %{
      aggregator: aggregator
    })
  end

  @spec detach(String.t()) :: :ok
  def detach(handler_id \\ @handler_id), do: :telemetry.detach(handler_id)

  @spec handle_event([atom()], map(), map(), map()) :: :ok
  def handle_event(
        [:fermix, :harness, :run_start] = event,
        measurements,
        %{rail: "code"} = meta,
        %{aggregator: aggregator}
      ) do
    Aggregator.record(
      aggregator,
      event,
      measurements,
      Map.put(meta, :code_owner, self()),
      DateTime.utc_now()
    )
  end

  def handle_event(event, measurements, metadata, %{aggregator: aggregator}) do
    Aggregator.record(aggregator, event, measurements, metadata, DateTime.utc_now())
  end
end
