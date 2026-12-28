defmodule FermixCore.Coding.Executor.ClaudeTerminalSteps do
  @moduledoc """
  The work of `ClaudeTerminalSwitch`: `turn_on/1`, `turn_off/1` and `look/1`, each
  from its first step to its last, with what undoes it. One at a time runs, in a
  task of the switch's, which ends one that takes too long.

  `opts` are `ClaudeTerminalPlugin`'s, with `:restart_state`, the name of the
  `Setup.RestartState` asked whether the settings may be written.
  """
  require Logger

  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalRequest
  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState

  @table "fermix_core.harness"
  @key "claude_terminal_requests"

  @typedoc """
  How it stands now, what who asked is told, and the door that listens. What is
  refused has changed nothing.
  """
  @type ended ::
          {ClaudeTerminalSwitch.standing(), answer :: term(), door :: pid() | nil}
          | {:refused, ClaudeTerminalSwitch.reason()}

  @typedoc "What became of the plugin in Claude Code."
  @type taken :: :removed | {:left, :elsewhere | ClaudeTerminalSwitch.reason()}

  @doc """
  Whether on is stored. `machine.toml` says it, and is asked each time: application
  environment holds no copy, which a save of the settings could leave behind. A file
  that does not decode says as little as one that cannot be opened.
  """
  @spec stored(keyword()) :: {:ok, boolean()} | {:error, {:not_read, term()}}
  def stored(opts) when is_list(opts) do
    case table(Keyword.fetch!(opts, :fermix_home)) do
      {:ok, table} -> {:ok, match?(%{@key => true}, table)}
      {:error, reason} -> {:error, {:not_read, reason}}
    end
  end

  # What the file's decoder raises: a stamp that is no number or a newer file's
  # refusal, and a key where a table is, followed by that table or not.
  defp table(home) do
    ConfigStore.machine_table(home, @table)
  rescue
    error in [ArgumentError, BadMapError, FunctionClauseError] ->
      {:error, {:config, MachineFile.path(home), Exception.message(error)}}
  end

  @doc """
  The door listens, the plugin is installed and works, and only then is on
  stored. When one fails what was done is undone, but for a plugin that Claude
  Code does not take out, which is logged and noted, and for one taken over from
  another Fermix home, which is taken out and not given back. What was on already
  is not undone.
  """
  @spec turn_on(keyword()) :: ended()
  def turn_on(opts) when is_list(opts) do
    case stored(opts) do
      {:ok, true} -> again(opts)
      {:ok, false} -> first(opts)
      {:error, reason} -> {:refused, reason}
    end
  end

  defp first(opts) do
    with :ok <- permit(opts),
         {:ok, door} <- open(opts),
         {:opened, :ok} <- {:opened, install(opts)},
         {:opened, :ok} <- {:opened, permit(opts)},
         {:written, :ok} <- {:written, write(true, opts)},
         {:written, :ok} <- {:written, listening(door)} do
      {:on, :ok, door}
    else
      # An on that is stored by now is one the owner wrote, and stays.
      {:opened, {:error, reason}} -> undo(reason, :ok, opts)
      {:written, {:error, reason}} -> undo(reason, store_off(opts, &no_leave/1), opts)
      {{:error, reason}, _door} -> {:refused, reason}
      {:error, reason} -> {:refused, reason}
    end
  end

  defp undo(reason, stored, opts) do
    note = opts |> take_out() |> note_left() |> say_left(opts)
    {off(close(opts), stored, note), {:error, reason}, nil}
  end

  defp again(opts) do
    with {:ok, door} <- open(opts), {:ok, door} <- with_door(install(opts), door) do
      {:on, :ok, door}
    else
      {{:error, reason} = answer, door} -> {{:not_working, reason}, answer, door}
    end
  end

  @doc """
  Takes the plugin out of Claude Code, unless it is another home's, which goes by
  the same name, shuts the door and stores off. What could not be taken out is
  said, and it is off all the same.
  """
  @spec turn_off(keyword()) :: ended()
  def turn_off(opts) when is_list(opts) do
    case permit(opts) do
      :ok -> taken_off(take_out(opts), opts)
      {:error, reason} -> {:refused, reason}
    end
  end

  defp taken_off(taken, opts) do
    case shut(opts, note_left(taken)) do
      {:not_working, reason} = standing -> {standing, {:error, reason}, nil}
      off -> {off, {:ok, taken}, nil}
    end
  end

  @doc """
  Brings the door and the plugin in line with what is stored now.

  With on stored the door is opened, or asked to listen where there is one, and
  the plugin's files are written again, which brings the script and the hook of an
  older engine up to date. While it cannot listen nothing else is looked at. A plugin
  that is old, or that Claude Code cannot load, is installed once more. One that
  the owner turned off or took out there, or that another home took over, turns it
  off. When Claude Code cannot be asked the door stays open: a session that is
  open has the hook. It does too when `machine.toml` cannot be read.
  """
  @spec look(keyword()) :: ended()
  def look(opts) when is_list(opts) do
    {standing, door} =
      case stored(opts) do
        {:ok, true} -> look_on(opts)
        {:ok, false} -> look_off(opts)
        {:error, reason} -> {{:not_working, reason}, List.first(doors())}
      end

    {standing, standing, door}
  end

  defp look_on(opts) do
    with {:ok, door} <- open(opts), {:ok, door} <- plugin(opts, door) do
      {:on, door}
    else
      {:gone, how} ->
        Logger.warning(
          "The plugin by which Claude Code asks Fermix for approvals is #{gone(how)}, " <>
            "so a terminal's requests are off now"
        )

        {shut(opts, {:gone, how}), nil}

      {{:error, reason}, door} ->
        {{:not_working, reason}, door}
    end
  end

  defp look_off(opts) do
    note = opts |> take_out() |> note_left() |> say_left(opts)
    {shut(opts, note), nil}
  end

  defp plugin(opts, door) do
    with {:ok, _root} <- ClaudeTerminalPlugin.write(opts),
         {:ok, status} <- ClaudeTerminalPlugin.status(opts) do
      cond do
        status.standing in [:disabled, :absent, :elsewhere] -> {:gone, status.standing}
        current?(status, opts) -> with_door(:ok, door)
        true -> with_door(install(opts), door)
      end
    else
      {:error, _reason} = failed -> with_door(failed, door)
    end
  end

  defp gone(:disabled), do: "turned off in Claude Code"
  defp gone(:absent), do: "no longer in Claude Code"
  defp gone(:elsewhere), do: "another Fermix home's"

  # What came of the plugin, unless the door no longer listens by then.
  defp with_door(plugin, door) do
    case listening(door) do
      :ok -> {plugin, door}
      {:error, _reason} = failed -> {failed, door}
    end
  end

  # Each is done whatever came of the other.
  defp shut(opts, note), do: off(close(opts), store_off(opts), note)

  defp off(:ok, :ok, nil), do: :off
  defp off(:ok, :ok, note), do: {:off, note}
  defp off({:error, reason}, _stored, _note), do: {:not_working, reason}
  defp off(:ok, {:error, reason}, _note), do: {:not_working, reason}

  # --- the door ---------------------------------------------------------------------

  # The one there is, or a new one, and whether it listens. One that lives is left
  # alone though it does not: it tries again by itself.
  defp open(opts) do
    case doors() do
      [] -> new_door(opts)
      [door] -> {listening(door), door}
    end
  end

  defp new_door(opts) do
    source = {ClaudeTerminalRequest, Keyword.take(opts, [:home, :claude_config_dir])}
    door = {TerminalDoor, [source: source] ++ Keyword.take(opts, [:fermix_home])}
    # Not opened again by its supervisor: the switch says that it ended.
    spec = Supervisor.child_spec(door, restart: :temporary)

    case DynamicSupervisor.start_child(ClaudeTerminalSwitch.Doors, spec) do
      {:ok, door} -> {:ok, door}
      {:error, reason} -> {{:error, {:door, reason}}, nil}
    end
  end

  # None, or the one: its supervisor may not have heard yet that one ended.
  defp doors do
    for {_, door, _, _} <- DynamicSupervisor.which_children(ClaudeTerminalSwitch.Doors),
        is_pid(door) and Process.alive?(door),
        do: door
  end

  defp listening(door) do
    with {:error, reason} <- TerminalDoor.ensure_listening(door), do: {:error, {:door, reason}}
  catch
    :exit, {:timeout, _call} -> {:error, {:door, :no_answer}}
    :exit, {reason, _call} -> {:error, {:door, {:ended, reason}}}
  end

  # Shut once nothing answers there any more, and no file says that something may.
  defp close(opts) do
    :ok = Enum.each(doors(), &shut_door/1)

    with {:error, reason} <- opts |> Keyword.fetch!(:fermix_home) |> TerminalDoor.clear(),
         do: {:error, {:door, reason}}
  end

  defp shut_door(door) do
    case DynamicSupervisor.terminate_child(ClaudeTerminalSwitch.Doors, door) do
      :ok -> :ok
      # It ended meanwhile.
      {:error, :not_found} -> :ok
    end
  end

  # --- the plugin -------------------------------------------------------------------

  # Installs it, and looks at what Claude Code made of it.
  defp install(opts) do
    with {:ok, :installed} <- ClaudeTerminalPlugin.install(opts),
         {:ok, status} <- ClaudeTerminalPlugin.status(opts) do
      if current?(status, opts), do: :ok, else: {:error, {:plugin, status}}
    end
  end

  # Without a folder it is not known to be this home's.
  defp current?(%{standing: :enabled, folder: folder, version: version}, opts)
       when is_binary(folder),
       do: version == ClaudeTerminalPlugin.version(opts)

  defp current?(_status, _opts), do: false

  # One Claude Code never had, or no longer has, is as good as removed.
  defp take_out(opts) do
    with {:ok, %{standing: standing}} when standing != :elsewhere <-
           ClaudeTerminalPlugin.status(opts),
         {:ok, _removed_or_absent} <- ClaudeTerminalPlugin.remove(opts) do
      :removed
    else
      {:ok, %{standing: :elsewhere}} -> {:left, :elsewhere}
      {:error, reason} -> {:left, reason}
    end
  end

  # What is still to be taken out. Another home's is that home's to keep, and
  # where there is no Claude Code no command of its takes one out.
  defp note_left(taken)
       when taken in [:removed, {:left, :elsewhere}, {:left, :cli_unavailable}],
       do: nil

  defp note_left({:left, _reason} = left), do: left

  defp say_left(nil, _opts), do: nil

  defp say_left({:left, reason} = left, opts) do
    Logger.warning(
      "Claude Code may still have the plugin of terminal requests, which are off " <>
        "(`claude plugin marketplace remove #{ClaudeTerminalPlugin.name(opts)}` takes it out): " <>
        inspect(reason)
    )

    left
  end

  # --- what is stored ---------------------------------------------------------------

  # Like every write of the settings, not over an edit made outside Fermix.
  defp permit(opts) do
    settings(fn ->
      RestartState.writable(server: Keyword.get(opts, :restart_state, RestartState))
    end)
  end

  # What says off already is not written again.
  defp store_off(opts, leave \\ &permit/1) do
    with {:ok, true} <- stored(opts), :ok <- leave.(opts) do
      write(false, opts)
    else
      {:ok, false} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # For the on that `first/1` wrote, or did not get to: what tells this engine's
  # writes from others may not know of that one.
  defp no_leave(_opts), do: :ok

  # The approval is the owner's own beside it. A machine file has it wherever it
  # has the table (`Harness.Config`), so it is off where there is none.
  defp write(on?, opts) do
    home = Keyword.fetch!(opts, :fermix_home)
    pair = {@key, to_string(on?)}

    settings(fn ->
      ConfigStore.put_machine_table(home, @table, [pair], [{"approved", "false"}])
    end)
  end

  # The process that knows what this engine wrote may not answer in time.
  defp settings(asked) do
    with {:error, reason} <- asked.(), do: {:error, {:not_saved, reason}}
  catch
    :exit, reason -> {:error, {:not_saved, reason}}
  end
end
