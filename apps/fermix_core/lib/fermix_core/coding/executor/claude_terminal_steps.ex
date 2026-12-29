defmodule FermixCore.Coding.Executor.ClaudeTerminalSteps do
  @moduledoc """
  The work of `ClaudeTerminalSwitch`: `turn_on/1`, `turn_off/1` and `look/1`, each
  from its first step to its last, with what undoes it. One at a time runs, in a
  task of the switch's, which ends one that takes too long.

  `opts` are `ClaudeTerminalPlugin`'s, with `:restart_state`, the name of the
  `Setup.RestartState` asked whether the settings may be written, and
  `:by_default?`, whether a computer where nobody turned it on or off gets it by
  itself (`look/1`).
  """
  require Logger

  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalRequest
  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState

  @table "fermix_core.harness"
  @key "claude_terminal_requests"

  @typedoc """
  How it stands now, what who asked is told, and the door that listens. What is
  refused has changed nothing. Who asked for a look is told how it stands, and what
  a look says in its place is whether it turned it on by itself (`:by_default`).
  """
  @type ended ::
          {ClaudeTerminalSwitch.standing(), answer :: term(), door :: pid() | nil}
          | {:refused, ClaudeTerminalSwitch.reason()}

  @typedoc "What became of the plugin in Claude Code."
  @type taken :: :removed | {:left, :elsewhere | ClaudeTerminalSwitch.reason()}

  @doc """
  Whether on is stored, or `:unset` where neither on nor off is and it comes by
  itself (`:by_default?`); without that, nothing stored is off. `machine.toml` says
  it, and is asked each time: application environment holds no copy, which a save of
  the settings could leave behind. A file that does not decode says as little as one
  that cannot be opened.
  """
  @spec stored(keyword()) :: {:ok, boolean() | :unset} | {:error, {:not_read, term()}}
  def stored(opts) when is_list(opts) do
    case table(Keyword.fetch!(opts, :fermix_home)) do
      {:ok, %{@key => on?}} when is_boolean(on?) -> {:ok, on?}
      {:ok, _table} -> {:ok, if(opts[:by_default?], do: :unset, else: false)}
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
      {:ok, _off_or_unset} -> first(opts)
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
      {:written, {:error, reason}} -> undo(reason, take_back(opts), opts)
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
  Shuts the door, stores off and takes the plugin out of Claude Code, unless it is
  another home's, which goes by the same name. Claude Code comes last, since it may
  take until the deadline, and a look then goes by what is stored. What could not
  be taken out is said, and it is off all the same.
  """
  @spec turn_off(keyword()) :: ended()
  def turn_off(opts) when is_list(opts) do
    case permit(opts) do
      :ok -> plugin_last(opts)
      {:error, reason} -> {:refused, reason}
    end
  end

  defp plugin_last(opts) do
    closed = close(opts)
    stored = store_off(opts)
    taken = take_out(opts)

    case off(closed, stored, note_left(taken)) do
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

  Where nothing is stored (`:unset`) this is what turns it on by itself, once the
  home is no new one and Claude Code is on this computer, and until then it is
  `{:waiting, _}`. It is stored as a turn's is, so it comes once: what the owner
  turns off, here or in Claude Code, stays off. A plugin of another home's is left
  to it. What does not work once it is installed is taken out again, and given up
  (`{:off, {:given_up, _}}`): the switch tries it no more by itself.
  """
  @spec look(keyword()) :: ended()
  def look(opts) when is_list(opts) do
    {before, {standing, door}} =
      case stored(opts) do
        {:ok, true} -> {true, look_on(opts)}
        {:ok, false} -> {false, look_off(opts)}
        {:ok, :unset} -> {:unset, look_unset(opts)}
        {:error, reason} -> {nil, {{:not_working, reason}, List.first(doors())}}
      end

    {standing, if({before, standing} == {:unset, :on}, do: :by_default, else: standing), door}
  end

  defp look_unset(opts) do
    case ConfigStore.new_home?(Keyword.fetch!(opts, :fermix_home)) do
      {:ok, false} -> by_default(ClaudeTerminalPlugin.status(opts), opts)
      {:ok, true} -> {{:waiting, :new_home}, nil}
      {:error, reason} -> {{:not_working, {:stopped, reason}}, List.first(doors())}
    end
  end

  defp by_default({:error, :cli_unavailable}, _opts), do: {{:waiting, :cli_unavailable}, nil}
  defp by_default({:error, reason}, _opts), do: {{:not_working, reason}, List.first(doors())}
  defp by_default({:ok, %{standing: :elsewhere}}, _opts), do: {{:off, {:taken, :elsewhere}}, nil}

  # The owner had it before, by a machine file that is gone, and turned it off.
  defp by_default({:ok, %{standing: :disabled}}, opts), do: {shut(opts, {:gone, :disabled}), nil}

  defp by_default({:ok, _absent_or_ours}, opts) do
    case permit(opts) do
      :ok -> by_itself(opts)
      {:error, reason} -> {{:not_working, reason}, List.first(doors())}
    end
  end

  # Leave is asked for again before the write: installing it takes a while.
  defp by_itself(opts) do
    with {:on, :ok, door} <- again(opts), :ok <- permit(opts), :ok <- keep_on(opts) do
      {:on, door}
    else
      {{:not_working, reason}, _answer, _door} -> given_up(reason, opts)
      {:error, reason} -> given_up(reason, opts)
    end
  end

  # A write that was not answered in time may have been made.
  defp keep_on(opts) do
    with {:error, reason} <- write(true, opts),
         do: if(stored(opts) == {:ok, true}, do: :ok, else: {:error, reason})
  end

  # Nobody asked for it, so nothing of it stays where it does not work.
  defp given_up(reason, opts) do
    Logger.warning(
      "The requests of a Claude Code session in a terminal are on by default and " <>
        "could not be turned on: #{inspect(reason)}"
    )

    _logged = opts |> take_out() |> note_left() |> say_left(opts)

    with {:error, reason} <- close(opts),
         do: Logger.warning("The door for terminal requests was not shut: #{inspect(reason)}")

    {{:off, {:given_up, reason}}, nil}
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
  defp store_off(opts) do
    case stored(opts) do
      {:ok, false} -> :ok
      {:ok, _on_or_unset} -> with :ok <- permit(opts), do: write(false, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  # The on that `first/1` wrote, or did not get to. Leave is not asked for: what
  # tells this engine's writes from others may not know of that one.
  defp take_back(opts) do
    case stored(opts) do
      {:ok, true} -> write(false, opts)
      {:ok, _off_or_unset} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The approval is the owner's own beside it. A machine file has it wherever it
  # has the table (`Harness.Config`), so where there is none it is written as this
  # engine has it now.
  defp write(on?, opts) do
    home = Keyword.fetch!(opts, :fermix_home)
    pair = {@key, to_string(on?)}
    approved = {"approved", to_string(HarnessConfig.approved?())}

    settings(fn -> ConfigStore.put_machine_table(home, @table, [pair], [approved]) end)
  end

  # The process that knows what this engine wrote may not answer in time.
  defp settings(asked) do
    with {:error, reason} <- asked.(), do: {:error, {:not_saved, reason}}
  catch
    :exit, reason -> {:error, {:not_saved, reason}}
  end
end
