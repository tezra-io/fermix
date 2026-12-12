defmodule FermixCore.Providers.ListedModels do
  @moduledoc """
  The vendor-listed providers' own model lists (`ModelListing.vendor_listed?/1`:
  OpenAI, Anthropic, SpaceXAI), as last read in this run, for the pickers.

  It reads each one shortly after it starts and a day after each cycle's reads
  have settled, every read in a task of its own (`ModelListing.vendor_models/2`)
  so the process never waits: one attempt a cycle, no retry, and a read that
  has not answered at the cycle's bound is stopped and counted as failed. A
  failed read keeps the last list read and records its sentence beside it;
  the failure is logged once as it starts and once as it ends. A provider not
  asked (no API key, or on a sign-in: `vendor_models/2` makes no request) is
  no failure: its sentence is recorded apart, nothing is logged, and a list
  held from earlier is dropped, since the provider is no longer on a key. Nothing it is
  handed, and nothing a read answers, raises here: it is in the core tree's
  `:rest_for_one` list.

  What it holds is published with `:persistent_term`, so a reader never calls
  the process, and a reader where it never started (a tree-less CLI, a daemon
  whose code was reloaded) gets the shipped list. `offered/1` is the list a
  picker shows: the read ids, each with the catalog's facts
  (`ModelCatalog.entry_for/2`), or the shipped list while none are held.
  `status/1` is what Doctor says of it.

  It reads nothing on an engine `Home.Role.admit/1` refuses (a device or a
  candidate), and nothing by itself under `mix test`: there only a process
  handed both a `:fetch` and a `:timer` arms a read. Seams in `start_link/1`:
  `:fetch` (`vendor_models/2`'s shape), `:timer` (`Process.send_after/3`'s),
  `:now`, `:role`, `:task_supervisor`, `:name`.
  """

  use GenServer

  require Logger

  alias FermixCore.Home.Role
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.ModelListing

  @compiled_env Mix.env()

  @boot_delay_ms 10_000
  @interval_ms 24 * 60 * 60 * 1000
  @read_bound_ms 60_000
  @receive_timeout_ms 10_000

  @not_read_yet "not read yet"
  @none_offered "the vendor listed no model Fermix has facts for"
  @stopped "the read stopped before it answered"
  @unreadable "the read answered something Fermix cannot read"
  @cut_off "the read did not answer within #{div(@read_bound_ms, 1000)} seconds"

  @type status ::
          {:listed, %{count: pos_integer(), read_at: DateTime.t(), failure: String.t() | nil}}
          | {:built_in, String.t()}
          | :not_running

  @doc "Starts the process under `opts` (the moduledoc's seams)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The models a picker offers for `provider`: the ids last read for it in this
  run, each with its catalog facts, or `ModelCatalog.models_for/1` while none
  are held (none read, an empty list read, no process running).
  """
  @spec offered(ModelCatalog.provider(), atom()) :: [ModelCatalog.entry()]
  def offered(provider, name \\ __MODULE__) when is_atom(provider) and is_atom(name) do
    held =
      provider
      |> held_ids(name)
      |> Enum.map(&ModelCatalog.entry_for(provider, &1))
      |> Enum.reject(&is_nil/1)

    if held == [], do: ModelCatalog.models_for(provider), else: held
  end

  @doc """
  What Doctor says of `provider`'s list: `{:listed, ...}` with how many models
  were read and when, and the sentence of a read that failed since; or
  `{:built_in, why}` while the shipped list is offered (not read yet, not
  asked, an empty list, a failed first read); or `:not_running` where no
  process runs.
  """
  @spec status(ModelCatalog.provider(), atom()) :: status()
  def status(provider, name \\ __MODULE__) when is_atom(provider) and is_atom(name) do
    if not ModelListing.vendor_listed?(provider),
      do: raise(ArgumentError, "#{inspect(provider)} keeps its shipped model list")

    case :persistent_term.get({__MODULE__, name}, nil) do
      nil -> :not_running
      %{refusal: sentence} when is_binary(sentence) -> {:built_in, sentence}
      %{lists: lists} -> list_status(Map.fetch!(lists, provider))
    end
  end

  defp held_ids(provider, name) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      %{refusal: nil, lists: %{^provider => %{ids: ids}}} when is_list(ids) -> ids
      _none -> []
    end
  end

  defp list_status(%{not_asked: sentence}) when is_binary(sentence), do: {:built_in, sentence}

  defp list_status(%{ids: [_ | _] = ids, read_at: read_at, failure: failure}),
    do: {:listed, %{count: length(ids), read_at: read_at, failure: failure}}

  defp list_status(%{ids: [], failure: failure}), do: {:built_in, failure || @none_offered}
  defp list_status(%{ids: nil, failure: failure}), do: {:built_in, failure || @not_read_yet}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    providers = Enum.filter(Descriptor.ids(), &ModelListing.vendor_listed?/1)

    state = %{
      name: Keyword.get(opts, :name, __MODULE__),
      fetch: Keyword.get(opts, :fetch, &ModelListing.vendor_models/2),
      timer: Keyword.get(opts, :timer, &Process.send_after/3),
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      refusal: refusal(Keyword.get_lazy(opts, :role, &Role.recorded/0)),
      lists: Map.new(providers, &{&1, empty_list()}),
      cycle: make_ref(),
      reads: %{}
    }

    publish(state)

    if state.refusal == nil and reads_by_itself?(opts),
      do: {:ok, arm(state, {:cycle, state.cycle}, @boot_delay_ms)},
      else: {:ok, state}
  end

  defp empty_list, do: %{ids: nil, read_at: nil, failure: nil, not_asked: nil, failed_reads: 0}

  defp refusal(role) do
    case Role.admit(role) do
      :ok -> nil
      {:error, {:device_role, sentence}} -> sentence
    end
  end

  # Under `mix test` only a test that hands both its own fetch and its own
  # timer drives reads: no real clock and no network.
  defp reads_by_itself?(opts),
    do:
      @compiled_env != :test or
        (Keyword.has_key?(opts, :fetch) and Keyword.has_key?(opts, :timer))

  @impl true
  def handle_info({:cycle, token}, %{cycle: token, reads: reads} = state) when reads == %{},
    do: {:noreply, start_cycle(state)}

  def handle_info({:cutoff, token}, %{cycle: token} = state), do: {:noreply, cut_off(state)}

  def handle_info({ref, result}, %{reads: reads} = state) when is_map_key(reads, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, settled(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{reads: reads} = state)
      when is_map_key(reads, ref) do
    Logger.error("model lists: a read stopped: #{exit_kind(reason)}")
    {:noreply, settled(state, ref, {:error, @stopped})}
  end

  def handle_info(message, state) do
    Logger.debug("model lists: ignored #{inspect(message)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    _erased? = :persistent_term.erase({__MODULE__, state.name})
    :ok
  end

  defp start_cycle(state) do
    reads =
      Map.new(Map.keys(state.lists), fn provider ->
        task = Task.Supervisor.async_nolink(state.task_supervisor, read(state.fetch, provider))
        {task.ref, {provider, task.pid}}
      end)

    arm(%{state | reads: reads}, {:cutoff, state.cycle}, @read_bound_ms)
  end

  defp read(fetch, provider),
    do: fn -> fetch.(provider, receive_timeout_ms: @receive_timeout_ms) end

  defp cut_off(state) do
    Enum.reduce(state.reads, state, fn {ref, {_provider, pid}}, acc ->
      Process.exit(pid, :kill)
      Process.demonitor(ref, [:flush])
      settled(acc, ref, {:error, @cut_off})
    end)
  end

  # The read's answer recorded and published; once the cycle's last read has
  # settled, the next cycle is armed a day on.
  defp settled(state, ref, result) do
    {{provider, _pid}, reads} = Map.pop!(state.reads, ref)
    lists = Map.update!(state.lists, provider, &record(provider, &1, result, state.now))
    state = %{state | reads: reads, lists: lists}
    publish(state)

    if reads == %{}, do: next_cycle(%{state | cycle: make_ref()}), else: state
  end

  defp next_cycle(state), do: arm(state, {:cycle, state.cycle}, @interval_ms)

  defp record(provider, list, {:ok, ids}, now) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1),
      do: read_again(provider, list, ids, now),
      else: failed(provider, list, @unreadable)
  end

  defp record(provider, list, {:error, sentence}, _now) when is_binary(sentence),
    do: failed(provider, list, sentence)

  # No request was made, so neither a failure nor a read: a streak of failed
  # reads before it stays counted, and ends at the next read that answers.
  defp record(_provider, list, {:not_asked, sentence}, _now) when is_binary(sentence),
    do: %{list | ids: nil, read_at: nil, failure: nil, not_asked: sentence}

  defp record(provider, list, other, _now) do
    Logger.error("model lists: the #{provider} read answered #{inspect(other)}")
    failed(provider, list, @unreadable)
  end

  defp read_again(provider, list, ids, now) do
    if list.failed_reads > 0,
      do:
        Logger.warning(
          "model lists: the #{provider} list was read again after #{list.failed_reads} " <>
            "failed reads"
        )

    %{list | ids: ids, read_at: now.(), failure: nil, not_asked: nil, failed_reads: 0}
  end

  defp failed(provider, list, sentence) do
    if list.failed_reads == 0,
      do:
        Logger.warning(
          "model lists: the #{provider} list was not read: #{sentence}; the pickers keep " <>
            kept(list)
        )

    %{list | failure: sentence, not_asked: nil, failed_reads: list.failed_reads + 1}
  end

  defp kept(%{ids: [_ | _], read_at: read_at}), do: "the list read at #{read_at}"
  defp kept(_list), do: "the built-in list"

  defp arm(state, message, delay) do
    _timer = state.timer.(self(), message, delay)
    state
  end

  defp publish(state) do
    lists =
      Map.new(state.lists, fn {provider, list} -> {provider, Map.delete(list, :failed_reads)} end)

    :persistent_term.put({__MODULE__, state.name}, %{refusal: state.refusal, lists: lists})
  end

  # Only the kind of an exit reaches the log: a read's stack holds the
  # arguments of the request it stopped in, and those carry the key.
  defp exit_kind({%{__exception__: true, __struct__: module}, _stacktrace}), do: inspect(module)
  defp exit_kind(reason) when is_atom(reason), do: inspect(reason)
  defp exit_kind(_reason), do: "an exit"
end
