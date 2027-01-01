defmodule FermixCore.Management.HarnessUpdate do
  @moduledoc """
  `coding_agents.update`: a harness's own update command, run on this computer
  because the owner pressed Update on that harness's row (M127).

  The harness says what the command is
  (`c:FermixCore.Coding.Harness.update_command/0`), and the request can say
  nothing of it. The program is the one a launch finds, started as a launch
  starts it and with its input closed. Fermix never runs one by itself: this
  is called for that request alone, which a process the daemon started may
  not send (`Fermix.CLI.Daemon`).

  It is one management job for each harness. A command that ends well is
  followed by the check of Check again (`Detect.check_code/3`), and the job's
  result is the row that check answers with, beside what the command said last
  (`update_message`): one that found nothing newer ends well too. A command
  that ends badly fails the job with what it said last, and nothing else is
  tried. A cancel, or the end of the job's time, stops the command and what it
  started before the job is over (`Native.run_until_told/2`).
  """

  require Logger

  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Vendors
  alias FermixCore.Management.Detect
  alias FermixCore.Management.Jobs

  @kind :harness_update
  @capability "coding_agents"
  @owner_only "Only the owner can update a coding CLI: use the Fermix app."
  # The job family's budget is the one deadline of an update. The worker's own
  # limit only bounds a command whose job is gone, so it comes later.
  @past_the_budget_ms 60_000
  # Far past what any of these commands prints, and still a bound.
  @output_bytes 2_097_152

  @doc "The capability a refusal of an update names."
  @spec capability() :: String.t()
  def capability, do: @capability

  @doc "What a process that is not the owner's is told (`Fermix.CLI.Daemon`)."
  @spec owner_only_sentence() :: String.t()
  def owner_only_sentence, do: @owner_only

  @doc """
  Starts the update of `vendor` on the computer `executor` names, or says why
  nothing was started. `opts[:coding]` is what a launch's program and its
  worker are found with, as `Detect.check_code/3` takes it.
  """
  @spec start(String.t(), String.t(), keyword()) ::
          {:ok, Jobs.view()}
          | {:error, {:busy, String.t()} | {:unavailable, String.t(), String.t()}}
  def start(vendor, executor, opts)
      when is_binary(vendor) and is_binary(executor) and is_list(opts) do
    with :ok <- Detect.named_here(executor, opts),
         {:ok, command} <- command(vendor),
         {:ok, program} <- program(vendor, opts) do
      run = fn _job_id, report ->
        report.({:phase, "updating"})
        vendor |> ran(program, command, opts) |> finish(vendor, executor, report, opts)
      end

      job = [name: vendor, target: vendor, run: run] ++ Keyword.get(opts, :jobs, [])
      started(Jobs.start(@kind, job))
    end
  end

  defp started({:ok, view}), do: {:ok, view}
  defp started({:error, :busy}), do: {:error, {:busy, Atom.to_string(@kind)}}

  defp command(vendor) do
    if Harnesses.can?(vendor, :update_command),
      do: {:ok, Harnesses.fetch!(vendor).update_command()},
      else: refused(no_command(vendor))
  end

  defp program(vendor, opts) do
    case Vendors.binary(vendor, coding(opts)) do
      {:ok, program} -> {:ok, program}
      {:error, :cli_unavailable} -> refused(Protocol.failure_message("cli_unavailable"))
    end
  end

  defp refused(sentence), do: {:error, {:unavailable, @capability, sentence}}

  defp coding(opts), do: Keyword.get(opts, :coding, [])

  defp ran(vendor, program, command, opts) do
    limit = Jobs.budget_ms(@kind) + @past_the_budget_ms
    found = Keyword.put(coding(opts), :timeout_ms, limit)

    with {:ok, spec} <- Native.setup(vendor, program, command, found),
         do: Native.run_until_told(%{spec | max_output_bytes: @output_bytes}, found)
  end

  defp finish({:ok, %{exit: 0} = ended}, vendor, executor, report, opts) do
    report.({:phase, "checking"})

    case Detect.check_code([vendor], executor, opts) do
      {:ok, %{"coding" => %{"agents" => [row]}}} -> {:ok, put_words(row, Native.written(ended))}
      {:error, {:unavailable, _capability, why}} -> failed(unchecked(vendor) <> " " <> why)
    end
  end

  defp finish({:ok, %{exit: code} = ended}, vendor, _executor, _report, _opts)
       when is_integer(code) do
    Logger.warning("Coding harness update of #{vendor} ended with exit #{code}")
    vendor |> not_updated() |> said(Native.written(ended)) |> failed()
  end

  defp finish({:ok, %{truncated?: true}}, vendor, _executor, _report, _opts),
    do: too_long(vendor)

  defp finish({:error, :output_limit}, vendor, _executor, _report, _opts), do: too_long(vendor)

  defp finish({:error, reason}, vendor, _executor, _report, _opts) do
    Logger.error("Coding harness update of #{vendor} did not run to its end: #{inspect(reason)}")
    failed(not_run(vendor))
  end

  # The code an install's job gives when its installer ends badly.
  defp failed(sentence), do: {:error, {:unavailable, sentence}}

  defp too_long(vendor) do
    Logger.warning("Coding harness update of #{vendor} wrote past its bound and was stopped")
    failed(flooded(vendor))
  end

  defp put_words(row, nil), do: row
  defp put_words(row, words), do: Map.put(row, "update_message", words)

  # As the row of a stopped MCP server says it (`McpServers.Row.said/2`), with
  # the cut of a turn's last words.
  defp said(lead, nil), do: lead
  defp said(lead, words), do: "#{lead} The last thing it said: #{words}"

  defp label(vendor), do: Harnesses.fetch!(vendor).label()
  defp not_updated(vendor), do: "#{label(vendor)} did not update."

  defp not_run(vendor),
    do:
      "#{not_updated(vendor)} Fermix could not run its update command to the end; Fermix's " <>
        "log says why."

  defp flooded(vendor),
    do:
      "#{not_updated(vendor)} Its update command wrote more than Fermix reads, so Fermix " <>
        "stopped it."

  defp unchecked(vendor),
    do: "#{label(vendor)}'s update command ran, but Fermix could not check the harness after it."

  defp no_command(vendor),
    do:
      "#{label(vendor)} has no update command that Fermix can run. Update it on that " <>
        "computer, then check again."

  @doc "Every sentence an update can say in Fermix's own words, for `Management.CopyTest`."
  @spec sentences() :: [String.t()]
  def sentences do
    says = [&not_updated/1, &not_run/1, &flooded/1, &unchecked/1, &no_command/1]
    [@owner_only | for(vendor <- Harnesses.names(), say <- says, do: say.(vendor))]
  end
end
