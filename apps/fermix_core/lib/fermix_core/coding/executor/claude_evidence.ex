defmodule FermixCore.Coding.Executor.ClaudeEvidence do
  @moduledoc """
  How a turn of a Claude Code session ended, by its transcript
  (`FermixCore.Coding.Executor.NativeEvidence`).
  """
  alias FermixCoding.Claude.Items
  alias FermixCore.Coding.Executor.ClaudeBranch
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.NativeEvidence

  @doc "What the transcript says of `turn`, or of the newest one it holds where that is nil."
  @spec read(map(), String.t() | nil, keyword()) ::
          {:ok, NativeEvidence.result()} | {:error, term()}
  def read(task, turn, opts) when is_map(task) and is_list(opts),
    do: NativeEvidence.from_file(task, opts, fn _fd, _size -> {:ok, &verify(task, turn, &1)} end)

  # The transcript's name and its records' session id say whose turn it is. A
  # prompt's own folder does not: it is where the last command's `cd` left
  # Claude Code. The newest turn is the conversation's (`ClaudeBranch`); one asked for by
  # name ended as it did, whether or not its owner took it back since.
  defp verify(%{native_id: id, source_path: path}, wanted, rows) do
    chain = Enum.filter(rows, &(&1["sessionId"] == id and &1["isSidechain"] != true))

    users =
      for %{"type" => "user", "uuid" => uuid} = entry <- chain,
          ClaudeTranscript.prompt?(entry),
          do: uuid

    turn = wanted || newest(chain)

    if NativeEvidence.turn_id?(turn) and turn in users and Path.basename(path, ".jsonl") == id,
      do: {:ok, %{native_turn: turn, outcome: outcome(chain, turn)}},
      else: {:error, :unverified_turn}
  end

  defp newest(chain),
    do: chain |> ClaudeBranch.live(:end) |> Enum.reverse() |> ClaudeTranscript.latest_turn()

  # The turn's own records are those that descend from its prompt with no
  # other prompt between. The newest word of the agent, answer to a tool's
  # call or stop among them says where the turn stands.
  defp outcome(chain, turn) do
    {_own, newest} =
      Enum.reduce(chain, {MapSet.new([turn]), nil}, fn row, {own, newest} ->
        if own?(row, own),
          do: {MapSet.put(own, row["uuid"]), message(row) || newest},
          else: {own, newest}
      end)

    ended(newest)
  end

  defp own?(%{"uuid" => id} = row, own) when is_binary(id),
    do: MapSet.member?(own, parent(row)) and not ClaudeTranscript.prompt?(row)

  defp own?(_row, _own), do: false

  # What Claude Code writes in the user's name beside those, a caveat before a
  # command or a compaction's summary, says nothing of it.
  defp message(%{"type" => "assistant"} = row), do: row

  defp message(%{"type" => "user", "message" => %{"content" => said}} = row) do
    if said |> List.wrap() |> Enum.any?(&(answer?(&1) or Items.interrupt?(&1))), do: row
  end

  defp message(_row), do: nil

  defp answer?(block), do: match?(%{"type" => "tool_result"}, block)

  # The agent ended its turn, Claude Code gave up on an error of the API's, or
  # someone stopped it. A tool's call or its result is a turn at work.
  defp ended(%{"type" => "assistant", "isApiErrorMessage" => true}), do: "failed"

  defp ended(%{"type" => "assistant", "message" => %{"stop_reason" => "end_turn"}}),
    do: "completed"

  defp ended(%{"type" => "user", "message" => %{"content" => said}}) do
    if said |> List.wrap() |> Enum.any?(&Items.interrupt?/1), do: "interrupted", else: :running
  end

  defp ended(_row), do: :running

  # A compaction starts the chain again; its boundary names the record the
  # chain continues from, so a turn that ran through one still reaches its
  # prompt.
  defp parent(%{
         "type" => "system",
         "subtype" => "compact_boundary",
         "parentUuid" => nil,
         "logicalParentUuid" => id
       }),
       do: id

  defp parent(%{"parentUuid" => id}), do: id
  defp parent(_), do: nil
end
