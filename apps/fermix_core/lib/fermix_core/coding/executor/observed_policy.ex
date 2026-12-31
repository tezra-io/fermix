defmodule FermixCore.Coding.Executor.ObservedPolicy do
  @moduledoc """
  The permissions another app runs a session with, as the session's own file
  says: those Codex wrote as its newest turn began, or the mode Claude Code
  wrote with its newest prompt. They are shown, and a session Fermix has yet to
  run has them for its first choice where Code offers them (`Options`). Where
  the file says two things, or more than one of Codex's short names can tell,
  the answer is that it is not known, or "custom": never less than the session
  can do.

  The file is read from its end, 64 MiB at most: a longer turn hides what was
  written as it began, and then nothing is said of it, never what an earlier
  turn ran with.
  """
  require Logger

  alias FermixCoding.Claude
  alias FermixCore.Coding.Executor.LineReader
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses

  @bytes 67_108_864
  # A record of Codex's names its type before what it holds.
  @type_bytes 256

  @typedoc "The values `coding_options` reports as `effective`, in the agent's own words."
  @type values :: %{String.t() => String.t() | boolean() | nil}

  @doc """
  What `read/2` says, and nil for a file it cannot read, which is logged at
  `level`: an app that follows a session asks again and again.
  """
  @spec known(map(), map(), :warning | :debug) :: values() | nil
  def known(source, %{task_id: task} = session, level) when level in [:warning, :debug] do
    case read(source, session) do
      {:ok, values} ->
        values

      {:error, why} ->
        Logger.log(
          level,
          "Code cannot read what another app runs session #{task} with: #{inspect(why)}"
        )

        nil
    end
  end

  @doc """
  What a session of `source` runs with, by its own file. Nil where the file does
  not say, or the session has none known.
  """
  @spec read(map(), map()) :: {:ok, values() | nil} | {:error, term()}
  def read(_source, %{source_path: nil}), do: {:ok, nil}

  def read(%{vendor: vendor, dir: _} = source, %{native_id: id, source_path: path})
      when is_binary(id) and is_binary(path) do
    _harness = Harnesses.fetch!(vendor)

    # Either agent names a session's file after it.
    with true <- String.ends_with?(path, id <> ".jsonl"),
         {:ok, file} <- Watcher.check(source, path),
         {:ok, %{type: :regular, size: size}} <- File.lstat(file),
         {:ok, fd} <- :file.open(file, [:read, :raw, :binary]) do
      try do
        fd |> LineReader.back(size, @bytes, nil, &look(vendor, id, &1, &2)) |> found()
      after
        :ok = :file.close(fd)
      end
    else
      {:error, reason} -> {:error, reason}
      _no_session_file -> {:error, :history_unavailable}
    end
  end

  defp found({:halt, values}), do: {:ok, values}
  defp found({:error, reason}), do: {:error, reason}
  defp found(_nothing_met), do: {:ok, nil}

  defp look(_vendor, _id, {:long, _stop}, met), do: {:cont, met}

  # What a turn runs with stands behind its start, so the first start met on the
  # way back is the newest turn's, and says whose the permissions met before it
  # are.
  defp look("codex", _id, {_start, _stop, line}, met) do
    head = binary_part(line, 0, min(byte_size(line), @type_bytes))

    if has?(head, ~s("turn_context")) or has?(head, ~s("task_started")),
      do: line |> Jason.decode() |> codex(met),
      else: {:cont, met}
  end

  defp look("claude", id, {_start, _stop, line}, met) do
    if has?(line, ~s("permissionMode")),
      do: line |> Jason.decode() |> claude(id, met),
      else: {:cont, met}
  end

  defp has?(bytes, text), do: :binary.match(bytes, text) != :nomatch

  defp codex({:ok, %{"type" => "turn_context", "payload" => %{"turn_id" => turn} = said}}, nil),
    do: {:cont, {turn, codex_values(said)}}

  defp codex(
         {:ok, %{"type" => "event_msg", "payload" => %{"type" => "task_started"} = began}},
         met
       ) do
    case {began, met} do
      {%{"turn_id" => turn}, {turn, values}} -> {:halt, values}
      _another_turn -> {:halt, nil}
    end
  end

  defp codex(_other, met), do: {:cont, met}

  defp codex_values(%{"sandbox_policy" => %{"type" => kind} = sandbox} = said)
       when is_binary(kind) and kind != "" do
    %{
      "sandbox" => if(made?(said) or wider?(said, sandbox), do: "custom", else: word(kind)),
      "approval" => word(said["approval_policy"]),
      "reviewer" => word(said["approvals_reviewer"]),
      "network" => network(said, sandbox["network_access"])
    }
  end

  # A policy of a shape Fermix does not know says nothing.
  defp codex_values(_said), do: nil

  # `sandbox_policy` is Codex's short name for the access. Beside it stands the
  # profile in effect: Codex's own begin with a colon, any other is one the
  # owner made, whose short name need not tell all of it.
  defp made?(%{"active_permission_profile" => %{"id" => ":" <> _own}}), do: false
  defp made?(%{"active_permission_profile" => %{"id" => id}}), do: is_binary(id)
  defp made?(_said), do: false

  # Whether Codex can write where the short name does not say: read only names no
  # place, and a workspace the session's folder and the temporary ones. Full
  # access is every place, and any other name is Codex's own word.
  defp wider?(said, %{"type" => "read-only"}),
    do: Enum.any?(written(said["permission_profile"]), &(&1 != nil))

  defp wider?(said, %{"type" => "workspace-write"} = sandbox) do
    roots = List.wrap(sandbox["writable_roots"])
    Enum.any?(written(said["permission_profile"]) ++ roots, &(not usual?(&1, said["cwd"])))
  end

  defp wider?(_said, _sandbox), do: false

  # Where a profile lets Codex write. One that is no list of places can be any.
  defp written(nil), do: []

  defp written(%{
         "type" => "managed",
         "file_system" => %{"type" => "restricted", "entries" => entries}
       })
       when is_list(entries),
       do: Enum.map(entries, &writes/1)

  defp written(_unlisted), do: [:elsewhere]

  defp usual?(place, _folder) when place in [nil, :slash_tmp, :tmpdir], do: true

  defp usual?(place, folder) when is_binary(place) and is_binary(folder),
    do: Path.expand(place) == place and List.starts_with?(Path.split(place), Path.split(folder))

  defp usual?(_place, _folder), do: false

  # Where an entry lets Codex write, nil for one that does not.
  defp writes(%{"access" => access}) when access in ["read", "deny"], do: nil
  defp writes(%{"path" => %{"type" => "path", "path" => path}}), do: path
  defp writes(%{"path" => %{"value" => %{"kind" => "slash_tmp"}}}), do: :slash_tmp
  defp writes(%{"path" => %{"value" => %{"kind" => "tmpdir"}}}), do: :tmpdir
  defp writes(_elsewhere), do: :elsewhere

  # The word on the network counts where nothing beside it says more or another
  # thing: a list of domains, or the profile in effect.
  defp network(%{"network" => list}, _access) when list != nil, do: nil

  defp network(%{"permission_profile" => %{"network" => profile}}, access) do
    case {profile, access} do
      {"restricted", false} -> false
      {"enabled", true} -> true
      _they_differ -> nil
    end
  end

  defp network(_said, access), do: if(is_boolean(access), do: access)

  # A prompt says it, unless the last mode written behind it is another: one the
  # owner changed there since, or that of a process of Fermix's which ended late.
  # Neither row says which, so then it is not known.
  defp claude({:ok, %{"sessionId" => id, "permissionMode" => mode} = row}, id, met) do
    case {row, met} do
      {%{"type" => "permission-mode"}, nil} -> {:cont, {:behind, claude_mode(mode)}}
      {%{"isSidechain" => true}, _met} -> {:cont, met}
      {%{"type" => "user"}, _met} -> {:halt, claude_values(claude_mode(mode), met)}
      _other -> {:cont, met}
    end
  end

  defp claude(_other, _id, met), do: {:cont, met}

  defp claude_mode(mode), do: if(is_binary(mode), do: Claude.mode(mode) || word(mode))

  defp claude_values(nil, _met), do: nil
  defp claude_values(mode, met) when met in [nil, {:behind, mode}], do: %{"mode" => mode}
  defp claude_values(_mode, _another), do: nil

  # The agent's own word, and one of ours for what is no word: Codex takes a
  # policy of the owner's own making, a rule for each kind of request.
  defp word(unsaid) when unsaid in [nil, ""], do: nil
  defp word(text) when is_binary(text) and byte_size(text) <= 48, do: text
  defp word(_made), do: "custom"
end
