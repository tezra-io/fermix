defmodule FermixCore.Coding.Executor.CodexEvidence do
  @moduledoc """
  How a turn of a Codex session ended, by its rollout
  (`FermixCore.Coding.Executor.NativeEvidence`).
  """
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Sandbox.PathPolicy

  @marker_bytes 8_192
  @head 262_144

  @doc "What the rollout says of `turn`, or of the newest one it holds where that is nil."
  @spec read(map(), String.t() | nil, keyword()) ::
          {:ok, NativeEvidence.result()} | {:error, term()}
  def read(task, turn, opts) when is_map(task) and is_list(opts) do
    NativeEvidence.from_file(task, opts, fn fd, size ->
      with {:ok, header} <- header(fd, size), do: {:ok, &verify(task, turn, header, &1)}
    end)
  end

  # A rollout's first record says whose it is.
  defp header(fd, size) do
    with {:ok, head} <- :file.pread(fd, 0, min(size, @head)),
         do: head |> :binary.split("\n") |> hd() |> Jason.decode()
  end

  defp verify(
         %{native_id: id, cwd: cwd},
         wanted,
         %{"type" => "session_meta", "payload" => %{"id" => id, "cwd" => recorded}},
         rows
       ) do
    events = for %{"type" => "event_msg", "payload" => data} <- rows, is_map(data), do: data

    starts =
      for %{"type" => "task_started", "turn_id" => turn} <- events, is_binary(turn), do: turn

    id = wanted || List.last(starts)

    with true <- same?(cwd, recorded) and NativeEvidence.turn_id?(id) and id in starts do
      result =
        events
        |> Enum.drop_while(&(&1["type"] != "task_started" or &1["turn_id"] != id))
        |> Enum.find_value(:running, &outcome(&1, id))

      {:ok, %{native_turn: id, outcome: result}}
    else
      _ -> {:error, :unverified_turn}
    end
  end

  defp verify(_task, _wanted, _header, _rows), do: {:error, :unverified_turn}

  defp outcome(%{"type" => type, "turn_id" => id, "completed_at" => at} = event, id)
       when is_number(at) and at > 0 do
    case type do
      "task_complete" -> if is_nil(event["error"]), do: "completed", else: "failed"
      "turn_aborted" -> "interrupted"
      _ -> nil
    end
  end

  defp outcome(_, _), do: nil

  defp same?(cwd, recorded) when is_binary(cwd) and is_binary(recorded) do
    with {:ok, path} <- PathPolicy.resolve_links(cwd),
         {:ok, ^path} <- PathPolicy.resolve_links(recorded) do
      true
    else
      _ -> false
    end
  end

  defp same?(_, _), do: false

  @doc """
  Correlate a verified rollout when the lightweight thread listing omits
  turns. A tail marker identifies a turn only. It never proves an outcome.
  """
  @spec marker(String.t(), File.Stat.t()) :: String.t() | nil
  def marker(path, %File.Stat{size: size} = stat) when is_binary(path) and size > 0 do
    offset = max(0, size - @marker_bytes)
    read = fn fd -> :file.pread(fd, offset, size - offset) end

    with {:ok, {:ok, bytes}} <- File.open(path, [:raw, :binary, :read], read),
         true <- byte_size(bytes) == size - offset and :binary.last(bytes) == 10,
         {:ok, ^stat} <- File.lstat(path, time: :posix) |> NativeEvidence.stable(stat) do
      bytes
      |> :binary.split("\n", [:global])
      |> Enum.drop(if(offset == 0, do: 0, else: 1))
      |> Enum.reverse()
      |> Enum.take(64)
      |> Enum.find_value(&turn/1)
    else
      _ -> nil
    end
  end

  def marker(_, _), do: nil

  defp turn(bytes) do
    with true <- :binary.match(bytes, ~s("turn_id")) != :nomatch,
         {:ok, %{"type" => "event_msg", "payload" => %{"type" => type, "turn_id" => id}}} <-
           Jason.decode(bytes, strings: :copy),
         true <-
           type in ~w(task_started task_complete turn_aborted item_completed) and
             NativeEvidence.turn_id?(id) do
      id
    else
      _ -> nil
    end
  end
end
