defmodule Mix.Tasks.Opik.Replay do
  @shortdoc "Replay Fermix JSONL traces into Opik or Arize Phoenix"
  @moduledoc """
  Replays historical Fermix traces from disk into a trace destination: Opik by
  default, or Arize Phoenix.

  Reads the JSONL trace files Fermix writes, reassembles them into closed traces
  (reusing the same logic as the live exporter), and posts them. Useful for
  evaluating past runs or backfilling a destination after an e2e session.

      mix opik.replay --dir ~/.fermix-dev/traces --project fermix
      mix opik.replay --dir ~/.fermix/traces --base-url http://localhost:5173/api
      mix opik.replay --dir ~/.fermix-dev/traces --destination arize_phoenix

  Options:
    --destination  opik (default) or arize_phoenix
    --dir          Trace directory (default: $FERMIX_TRACE_DIR or ~/.fermix/traces)
    --project      Project name. Opik: $FERMIX_OPIK_PROJECT or the exporter's
                   project name. Arize Phoenix: $FERMIX_ARIZE_PHOENIX_PROJECT
                   or the exporter's project name
    --base-url     REST base. Opik: $FERMIX_OPIK_BASE_URL or
                   http://localhost:5173/api. Arize Phoenix:
                   $FERMIX_ARIZE_PHOENIX_BASE_URL or http://localhost:6006
    --dry-run      Reassemble and report counts without posting anything

  Unset flags resolve as the live exporter resolves them
  (`FermixOpik.destination!/2`).
  """
  use Mix.Task

  alias FermixOpik.Aggregation
  alias FermixOpik.TraceFile

  @switches [
    dir: :string,
    project: :string,
    base_url: :string,
    dry_run: :boolean,
    destination: :string
  ]

  @impl true
  def run(argv) do
    {opts, _rest, _invalid} = OptionParser.parse(argv, switches: @switches)
    %{label: label, client: client, config: config, project: project} = destination!(opts)
    {:ok, _apps} = Application.ensure_all_started(:req)

    dir = opts[:dir] || System.get_env("FERMIX_TRACE_DIR") || Path.expand("~/.fermix/traces")

    unless File.dir?(dir), do: Mix.raise("trace directory not found: #{dir}")

    traces = assemble(dir, project)
    Mix.shell().info("Reassembled #{length(traces)} trace(s) from #{dir}")

    if opts[:dry_run], do: report(traces), else: ship(traces, label, client, config)
  end

  # The exporter's own resolver; a flag it refuses is a task error, not a crash.
  defp destination!(opts) do
    FermixOpik.destination!(opts[:destination] || "opik",
      base_url: opts[:base_url],
      project: opts[:project]
    )
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  defp assemble(dir, project) do
    events = TraceFile.read_events(dir)

    # Replay never sweeps (it drains at the end), so the TTL only needs to be
    # large enough never to matter.
    agg = Aggregation.new(project: project, ttl_ms: 86_400_000)

    {agg, closed} =
      Enum.reduce(events, {agg, []}, fn {event, meas, meta, at}, {acc_agg, acc} ->
        at_ctx = %{at: at, mono: DateTime.to_unix(at, :microsecond)}
        {acc_agg, new} = Aggregation.apply_event(acc_agg, event, meas, meta, at_ctx)
        {acc_agg, acc ++ new}
      end)

    {_agg, drained} = Aggregation.drain(agg)
    closed ++ drained
  end

  defp report(traces) do
    span_total = Enum.reduce(traces, 0, fn %{spans: spans}, sum -> sum + length(spans) end)
    Mix.shell().info("Dry run: #{length(traces)} traces, #{span_total} spans (not posted)")
  end

  defp ship(traces, label, client, config) do
    {ok, failed} =
      Enum.reduce(traces, {0, 0}, fn closed, {ok, failed} ->
        case client.send_trace(config, closed) do
          :ok -> {ok + 1, failed}
          {:error, _reason} -> {ok, failed + 1}
        end
      end)

    Mix.shell().info("Posted #{ok} trace(s) to #{label} (#{failed} failed)")
    if failed > 0, do: exit({:shutdown, 1})
  end
end
