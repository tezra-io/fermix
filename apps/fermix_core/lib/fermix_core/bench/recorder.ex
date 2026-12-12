defmodule FermixCore.Bench.Recorder do
  @moduledoc """
  Telemetry recorder for benchmark scenarios.

  The handler writes only integer durations into a private ETS table. It does
  no disk or network work on the measured path. The `:telemetry` application
  must be running: a booted engine runs it, and a benchmark's Mix task starts
  it for the run (`FermixChannels.Bench.Boot`).

  A recorder is one measured window. It records from `start/1` to `stop/1`,
  and only events emitted by the process that started it or by a process that
  process started, directly or under a supervisor it started (`started_by?/1`):
  the rest of the VM, a booted engine's own agents and stores among them, emits
  the same events and is never counted.

  Each sample keeps the resolution its source gave it: an event that carries
  `duration_us` is read to the microsecond, one that carries only
  `duration_ms` to the millisecond, so its samples are multiples of 1,000 and
  `summaries/1` says so in `resolution_us`.

  A stage a turn records more than once pools different operations, and its
  median falls on whichever one holds the middle sample. `splits:` records
  such a stage as one stage per operation instead (`start/1`).
  """

  alias FermixCore.Bench.Stats

  @type event_spec :: {[atom()], String.t()}
  @type counter :: :process | {:by, atom()}
  @type split :: {:by, atom()} | {:nth, pos_integer(), counter()}
  @type t :: %__MODULE__{
          table: :ets.tid(),
          labels: :ets.tid(),
          counters: :ets.tid(),
          handler_id: String.t(),
          events: [event_spec()]
        }

  defstruct [:table, :labels, :counters, :handler_id, events: []]

  @doc """
  Starts recording `events:`, each `{event_name, stage}`. `labels:` maps a
  stage to one metadata key whose distinct values the recorder keeps
  (`labels/1`), so a report can say what it observed rather than what it was
  told: the provider adapter that answered, for one.

  `splits:` maps a stage to the rules that name each of its samples, applied
  in order, each appending one part to the stage's name:

    * `{:by, key}`: the value of metadata `key`, so `channel_message` is
      recorded as `channel_message.inbound` and `channel_message.outbound`;
    * `{:nth, per_turn, counter}`: which of the turn's `per_turn` samples it
      is, from 1, counted per `counter` since `start/1`. `:process` counts per
      emitting process: a turn's agent loop runs in the turn's own task, so a
      tool turn's first provider call is `provider_call.1` and its second
      `provider_call.2`. `{:by, key}` counts per value of metadata `key`: the
      chat a row is written to, whose turns run one at a time, each writing
      its user row before its reply's (`memory_message.1`, `memory_message.2`).
      A process that runs turn after turn, as a channel benchmark's own does,
      starts over every `per_turn` samples.

  A metadata key an event lacks names its part `missing`: a stage outside the
  scenario's shape, which the report's validation names.
  """
  @spec start(keyword()) :: {:ok, t()} | {:error, term()}
  def start(opts) when is_list(opts) do
    events = Keyword.fetch!(opts, :events)
    label_keys = Keyword.get(opts, :labels, %{})
    splits = Keyword.get(opts, :splits, %{})
    true = is_list(events) and is_map(label_keys) and is_map(splits)

    table = :ets.new(__MODULE__, [:duplicate_bag, :public, write_concurrency: true])
    labels = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])
    counters = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])
    handler_id = "fermix-bench-recorder-#{System.unique_integer([:positive])}"

    config = %{
      table: table,
      labels: labels,
      counters: counters,
      scope: scope(self()),
      stage_by_event: Map.new(events),
      label_keys: label_keys,
      splits: splits
    }

    event_names = Map.keys(config.stage_by_event)

    case :telemetry.attach_many(handler_id, event_names, &__MODULE__.handle_event/4, config) do
      :ok ->
        {:ok,
         %__MODULE__{
           table: table,
           labels: labels,
           counters: counters,
           handler_id: handler_id,
           events: events
         }}

      {:error, reason} ->
        Enum.each([table, labels, counters], &:ets.delete/1)
        {:error, reason}
    end
  end

  @spec stop(t()) :: :ok
  def stop(%__MODULE__{handler_id: handler_id} = recorder) do
    :telemetry.detach(handler_id)
    Enum.each([recorder.table, recorder.labels, recorder.counters], &:ets.delete/1)
    :ok
  end

  @doc """
  Records one sample the caller measured itself, to the microsecond, under
  `stage`: a clock a scenario reads on its own turn rather than from an event.
  """
  @spec record(t(), String.t(), non_neg_integer()) :: :ok
  def record(%__MODULE__{table: table}, stage, duration_us)
      when is_binary(stage) and is_integer(duration_us) and duration_us >= 0 do
    true = :ets.insert(table, {stage, duration_us, 1})
    :ok
  end

  @spec samples(t()) :: %{String.t() => [non_neg_integer()]}
  def samples(%__MODULE__{table: table}) do
    table
    |> :ets.tab2list()
    |> Enum.group_by(fn {stage, _us, _resolution} -> stage end, fn {_stage, us, _res} -> us end)
  end

  @doc """
  Each stage's percentile summary (`FermixCore.Bench.Stats`) with
  `resolution_us`: the coarsest resolution any of its samples was read at.
  """
  @spec summaries(t()) :: %{String.t() => map()}
  def summaries(%__MODULE__{table: table}) do
    table
    |> :ets.tab2list()
    |> Enum.group_by(fn {stage, _us, _resolution} -> stage end)
    |> Map.new(fn {stage, rows} -> {stage, summarize(rows)} end)
  end

  @doc "The distinct values seen for each stage's label key, sorted."
  @spec labels(t()) :: %{String.t() => [term()]}
  def labels(%__MODULE__{labels: labels}) do
    labels
    |> :ets.tab2list()
    |> Enum.map(fn {{stage, value}, true} -> {stage, value} end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {stage, values} -> {stage, Enum.sort(values)} end)
  end

  @doc """
  What `started_by?/1` reads a process's ancestry against: `pid`, and the
  name it is registered under, if any. A process `proc_lib` starts names its
  parent in `$ancestors` by that name when it has one, and by pid otherwise.
  """
  @spec scope(pid()) :: [pid() | atom()]
  def scope(pid) when is_pid(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) and name != [] -> [pid, name]
      _unregistered -> [pid]
    end
  end

  @doc """
  Whether the calling process is the one `scope` names or a process it
  started: one whose `$ancestors` names it, as every `proc_lib` process it
  starts does, and every child of a supervisor it started.
  """
  @spec started_by?([pid() | atom()]) :: boolean()
  def started_by?(scope) when is_list(scope) do
    self() in scope or Enum.any?(Process.get(:"$ancestors", []), &(&1 in scope))
  end

  @doc false
  def handle_event(event, measurements, metadata, config) do
    with true <- started_by?(config.scope),
         {:ok, stage} <- Map.fetch(config.stage_by_event, event),
         {:ok, duration_us, resolution_us} <- duration_us(measurements) do
      :ets.insert(
        config.table,
        {split_stage(config, stage, metadata), duration_us, resolution_us}
      )

      record_label(config, stage, metadata)
    end

    :ok
  end

  defp split_stage(config, stage, metadata) do
    config.splits
    |> Map.get(stage, [])
    |> Enum.reduce(stage, &split_name(&1, &2, metadata, config.counters))
  end

  defp split_name({:by, key}, name, metadata, _counters),
    do: "#{name}.#{Map.get(metadata, key, :missing)}"

  defp split_name({:nth, per_turn, counter}, name, metadata, counters) do
    key = {name, counter_value(counter, metadata)}
    count = :ets.update_counter(counters, key, 1, {key, 0})
    "#{name}.#{rem(count - 1, per_turn) + 1}"
  end

  defp counter_value(:process, _metadata), do: self()
  defp counter_value({:by, key}, metadata), do: Map.get(metadata, key, :missing)

  defp record_label(config, stage, metadata) do
    with {:ok, key} <- Map.fetch(config.label_keys, stage),
         {:ok, value} <- Map.fetch(metadata, key) do
      :ets.insert(config.labels, {{stage, value}, true})
    end
  end

  defp summarize(rows) do
    rows
    |> Enum.map(fn {_stage, us, _resolution} -> us end)
    |> Stats.summarize()
    |> Map.put(:resolution_us, rows |> Enum.map(fn {_stage, _us, res} -> res end) |> Enum.max())
  end

  defp duration_us(%{duration_us: duration}) when is_integer(duration) and duration >= 0 do
    {:ok, duration, 1}
  end

  defp duration_us(%{duration_ms: duration}) when is_integer(duration) and duration >= 0 do
    {:ok, duration * 1_000, 1_000}
  end

  defp duration_us(_measurements), do: :error
end
