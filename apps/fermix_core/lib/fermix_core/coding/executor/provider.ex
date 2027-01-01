defmodule FermixCore.Coding.Executor.Provider do
  @moduledoc """
  Native capability discovery and executable construction. User-selected
  handles have already been resolved against the current account and
  project. There is no generic command operation on either app contract.
  """
  require Logger

  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Vendors

  @doc """
  What the CLI of `task` says of itself in the task's folder: its models, the
  permissions and settings in effect there and the policy over them
  (`c:FermixCore.Coding.Harness.facts/3`). It starts the CLI and says nothing
  of any session: the native resume decides whether one can be opened. A
  harness that says nothing of itself is not started, and has no models and
  no settings to choose from. One that answers from what its program offered
  before (`offered`, which `task` has where it is kept) is not started either.
  """
  @spec inspect_agent(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def inspect_agent(%{agent: agent, cli_version: version} = task, opts)
      when is_binary(version) and is_list(opts) do
    started = System.monotonic_time(:millisecond)

    with {:ok, exe} <- Vendors.binary(agent, opts),
         {:ok, info} <- facts(task, exe, opts) do
      models = mark_default(info.models, info.default_model)
      {:ok, Map.merge(info, %{models: models, version: version, binary: exe})}
    else
      {:error, {step, reason}} when is_binary(step) -> failed(agent, step, reason, started)
      {:error, reason} -> {:error, reason}
    end
  end

  def inspect_agent(_, _), do: {:error, :unverified_cli}

  defp facts(%{agent: agent} = task, exe, opts) do
    if Harnesses.can?(agent, :facts),
      do: Harnesses.fetch!(agent).facts(exe, task, opts),
      else: {:ok, %{models: [], default_model: nil, config: %{}}}
  end

  # One line per failed probe, at the step that failed, as an agent check
  # logs (`Host`): reasons are Fermix's own terms, never the CLI's output. A
  # fault of the CLI's reads as the CLI's; the worker's keeps its own word.
  defp failed(agent, step, reason, started) do
    word = if Host.cli_fault?(reason), do: :unverified_cli, else: reason
    ms = System.monotonic_time(:millisecond) - started
    name = if is_atom(word), do: Atom.to_string(word), else: inspect(word)

    Logger.warning(
      "Coding harness facts for #{agent} failed at #{step}: #{inspect(reason)} " <>
        "after #{ms} ms, so it reads #{name}"
    )

    {:error, word}
  end

  @doc """
  The installed release, for display. Fermix sets no version limit: the CLI is
  the user's own install and updates on its own. A failed probe keeps its own
  reason; a line without a release is `:unverified_cli`.
  """
  @spec release(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def release(agent, exe, opts)
      when is_binary(exe) and is_list(opts) do
    with {:ok, line} <- Vendors.probe_version(agent, exe, opts),
         true <- String.valid?(line),
         [version] <- Regex.run(~r/\b\d{1,5}\.\d{1,5}\.\d{1,5}\b/, line) do
      {:ok, version}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unverified_cli}
    end
  end

  @doc """
  A CLI's model rows with at most one marked `default`, the one an app starts
  a new session on: the row that runs `name`, the model the CLI's own settings
  run when a launch names none. That is the row that goes by that id, else the
  first one that resolves to it, as a Claude Code alias does. Where no row runs
  it, none is marked, and a launch that names no model still runs it. Where the
  settings name no model, it is the row the CLI marks itself, as Codex does and
  Claude Code does not.
  """
  @spec mark_default([map()], String.t() | nil) :: [map()]
  def mark_default(rows, nil) when is_list(rows),
    do: marked(rows, Enum.find_index(rows, & &1.default))

  def mark_default(rows, name) when is_list(rows) and is_binary(name) do
    own = Enum.find_index(rows, &(&1.model == name))
    marked(rows, own || Enum.find_index(rows, &(&1[:resolved] == name)))
  end

  defp marked(rows, at),
    do: for({row, index} <- Enum.with_index(rows), do: %{row | default: index == at})

  @doc """
  The launch of a turn of `task`, as its harness plans it (`t:FermixCore.Coding.Harness.plan/0`):
  in a new session, in the one it has, or in a copy of the one it is a fork of. Its `driver`
  says whose driver speaks with the program: the harness's name, which `Live` turns into the
  module the worker is told. Its `steer` says whether the turn takes more words, false where
  the harness says nothing of it. What the owner chose and the session's folder go with every
  launch, for its driver and for `Live`, so no harness has to pass them on.
  """
  @spec plan(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(%{agent: agent} = task, host, selected, opts)
      when is_map(host) and is_map(selected) and is_list(opts) do
    with {:ok, plan} <- planned(Harnesses.fetch!(agent), task, host, selected, opts) do
      :ok = stated(agent, plan[:launch])
      shared = %{driver: agent, cwd: task.cwd}
      {:ok, %{steer: false} |> Map.merge(selected) |> Map.merge(plan) |> Map.merge(shared)}
    end
  end

  defp planned(harness, %{native_id: nil, fork_of: source} = task, host, selected, opts)
       when is_binary(source),
       do: harness.fork(task, host, selected, opts)

  defp planned(harness, task, host, selected, opts),
    do: harness.plan(task, host, selected, opts)

  # A launch that leaves out what holds for it, or that waits for a message nothing can
  # bring it, is a fault of its harness's. It ends here and not as a turn that hangs or
  # ends on the wrong word, or as a Stop with no end.
  defp stated(agent, launch) do
    case launch do
      %{runs: :on, message: message, no_result: end_of, stop_ms: ms}
      when message in [:sent, :argument] and end_of in [:failed, :unknown] and
             is_integer(ms) and ms > 0 ->
        :ok

      %{runs: :once, message: :argument, no_result: end_of, stop_ms: 0}
      when end_of in [:failed, :unknown] ->
        :ok

      _another ->
        raise ArgumentError, "#{agent} planned a launch that cannot be: #{inspect(launch)}"
    end
  end
end
