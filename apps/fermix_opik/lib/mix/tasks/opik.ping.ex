defmodule Mix.Tasks.Opik.Ping do
  @shortdoc "Post one synthetic trace to verify trace export connectivity"
  @moduledoc """
  Sends a single synthetic trace (one `llm` span) to a trace destination and
  reports the result: Opik by default, or Arize Phoenix.

  Use it to confirm the base URL / auth are right before enabling the live
  exporter — handy because a local Opik's port varies by how it was started.

      mix opik.ping
      mix opik.ping --base-url http://localhost:5173/api --project fermix
      mix opik.ping --destination arize_phoenix
      mix opik.ping --destination arize_phoenix --base-url http://localhost:6006 --project fermix

  Options mirror `mix opik.replay` (`--destination`, `--base-url`, `--project`).
  `--destination` is `opik` (the default) or `arize_phoenix`. Unset flags
  resolve as the live exporter resolves them (`FermixOpik.destination!/2`): for
  Opik `$FERMIX_OPIK_BASE_URL` or `http://localhost:5173/api`, and
  `$FERMIX_OPIK_PROJECT` or the exporter's project name; for Arize Phoenix
  `$FERMIX_ARIZE_PHOENIX_BASE_URL` or `http://localhost:6006`, and
  `$FERMIX_ARIZE_PHOENIX_PROJECT` or the exporter's project name.
  """
  use Mix.Task

  alias FermixOpik.Mapper

  @switches [base_url: :string, project: :string, destination: :string]

  @impl true
  def run(argv) do
    {opts, _rest, _invalid} = OptionParser.parse(argv, switches: @switches)
    %{label: label, client: client, config: config, project: project} = destination!(opts)
    {:ok, _apps} = Application.ensure_all_started(:req)

    Mix.shell().info("Pinging #{label} at #{config.base_url} (project #{project})…")

    case client.send_trace(config, synthetic(project)) do
      :ok ->
        Mix.shell().info("OK — wrote trace \"fermix-opik-ping\". Check the #{project} project.")

      {:error, reason} ->
        Mix.raise(
          "#{label} ping failed: #{inspect(reason)} — check it's running and the base URL."
        )
    end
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

  defp synthetic(project) do
    now = DateTime.utc_now()
    trace_id = Mapper.new_id(now)

    span =
      Mapper.llm_span(
        %{provider: :openai, model: "gpt-4o", status: :ok, tokens: %{prompt: 8, completion: 4}},
        %{duration_ms: 250},
        trace_id: trace_id,
        parent_span_id: nil,
        project_name: project,
        ended: now
      )

    trace =
      Mapper.drop_nil(%{
        id: trace_id,
        project_name: project,
        name: "fermix-opik-ping",
        start_time: Mapper.iso(Mapper.start_of(now, 250)),
        end_time: Mapper.iso(now),
        input: %{text: "ping"},
        output: %{text: "pong"},
        tags: ["ping"]
      })

    %{trace: trace, spans: [span]}
  end
end
