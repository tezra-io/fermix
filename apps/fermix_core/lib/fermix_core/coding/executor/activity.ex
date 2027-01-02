defmodule FermixCore.Coding.Executor.Activity do
  @moduledoc "A bounded view of a running turn. Native history is authoritative after the turn."
  require Logger
  alias FermixCoding.Items
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Text

  @window 48
  # A view stops at the settled item that takes it past the budget, which still
  # comes whole. A text still being written, or one a reader holds the start of,
  # is always in it, and nothing fills a line past its room.
  @budget 28_000
  @room 1_000_000
  # Of a message the CLI still holds: each view repeats it, and its `user` item
  # brings it whole.
  @queued_bytes 4_096
  # The marks a streamed text keeps (`serve/4`). A reader has two: where it last
  # asked from, and where the answer took it.
  @marks 64
  @empty %{seq: 0, floor: 0, items: []}
  @kinds ~w(progress plan checklist tool command files tool_result subagent reply warning usage summary
             compaction user gap)
  @status ~w(usage progress)
  @calls ~w(command files tool subagent)
  # A status after which the journal is drained to a home on this computer:
  # a question, its answer, a stop, and every outcome a turn settles with.
  @drained [:needs_input, :resolved, :stopping | Map.values(Protocol.outcome_statuses())]
  @let_in @drained -- [:needs_input, :stopping]
  @turn_statuses Protocol.turn_status_atoms()
  @fields ~w(kind text item_id turn_ref phase status name files count total input output cached reasoning scope
              category summary server steps role started_at ended_at calls command reason truncated
              failure vendor_message attachments from change questions question_count goal)

  @spec append(map(), map()) :: map()
  def append(s, %{"kind" => kind} = event) when is_map(s) and kind in @kinds do
    item = event |> Map.take(@fields) |> Protocol.worded()
    desktop = record(Map.get(s, :desktop, @empty), item)
    phone = Enum.reduce(Items.phone(item), Map.get(s, :phone, @empty), &record(&2, &1))
    Map.merge(s, %{desktop: desktop, phone: phone})
  end

  def append(s, _) when is_map(s), do: s

  @doc """
  The message that started the turn. It stands before every other item and
  never leaves the view, however long the turn runs.
  """
  @spec opening(map(), map()) :: map()
  def opening(s, %{"kind" => "user"} = message) when is_map(s) do
    streams =
      for client <- [:phone, :desktop], into: %{} do
        stream = Map.get(s, client, @empty)
        seq = stream.seq + 1
        item = message |> Map.take(@fields) |> settled(nil, seq)
        {client, Map.merge(stream, %{seq: seq, opening: item})}
      end

    Map.merge(s, streams)
  end

  @doc """
  Add items a tail read from native history to one client's stream. Each
  is already shaped as that client's history page shows it, so only its
  keys become the stream's.
  """
  @spec trail(map(), [map()]) :: map()
  def trail(%{seq: _, floor: _, items: _} = stream, items) when is_list(items),
    do: Enum.reduce(items, stream, &record(&2, Map.new(&1, fn {k, v} -> {to_string(k), v} end)))

  # Items are kept newest first, in the order they first appeared: an
  # updated step keeps its place and takes a new `seq`, so a reload draws
  # it where it started. Usage and progress say how the turn stands now,
  # so each moves to the newest place.
  defp record(stream, item) do
    seq = stream.seq + 1

    items =
      case Enum.find_index(stream.items, &same?(&1, item)) || streamed(stream.items, item) do
        nil -> [settled(item, nil, seq) | stream.items]
        at -> placed(stream.items, at, item, seq)
      end
      |> answered(item, seq)

    {kept, dropped} = Enum.split(items, @window)
    floor = Enum.reduce(dropped, stream.floor, &max(&1["seq"], &2))
    %{stream | seq: seq, items: kept, floor: floor}
  end

  defp placed(items, at, %{"kind" => kind} = item, seq) when kind in @status do
    {old, rest} = List.pop_at(items, at)
    [settled(item, old, seq) | rest]
  end

  defp placed(items, at, item, seq), do: List.update_at(items, at, &settled(item, &1, seq))

  # A streamed text is within its bound as it grows. Any other item too large
  # to keep is a gap in its place, as history shows one.
  defp settled(item, old, seq) do
    merged = coalesce(item, old) |> Map.put("seq", seq)

    if merged["phase"] == "partial" or byte_size(Jason.encode!(merged)) <= Protocol.item_bytes(),
      do: marked(merged, old),
      else: gap(merged, seq)
  end

  defp gap(item, seq) do
    Map.merge(
      %{"kind" => "gap", "reason" => "item_too_large", "seq" => seq},
      Map.take(item, ["item_id", "turn_ref"])
    )
  end

  # How much of a streamed text its last readers hold (`serve/4`) stays true as
  # it grows, and of its final form while that goes on from it. A cut can take
  # back what a reader holds.
  defp marked(%{"text" => text} = item, %{"marks" => marks, "text" => before}) do
    if item["phase"] == "partial" or String.starts_with?(text, before),
      do: Map.put(item, "marks", for({_, _, size} = m <- marks, size <= byte_size(text), do: m)),
      else: item
  end

  defp marked(item, _old), do: item

  # A result names its call, which history gives as two items: the result
  # keeps its own place and the call's line takes its status, as a Codex
  # call's does in place.
  defp answered(items, %{"kind" => "tool_result", "item_id" => id, "status" => status}, seq)
       when is_binary(id) do
    Enum.map(items, fn item ->
      if item["kind"] in @calls and item["item_id"] == id,
        do: Map.merge(item, %{"status" => status, "seq" => seq}),
        else: item
    end)
  end

  defp answered(items, _, _), do: items

  # An item is the one before it of its kind and ID; a checklist is also
  # its turn's, since every turn's list has the same ID.
  defp same?(candidate, %{"kind" => kind} = row) do
    key = row["item_id"]

    candidate["kind"] == kind and
      (kind in @status or
         (is_binary(key) and candidate["item_id"] == key and turn?(candidate, row)))
  end

  defp turn?(candidate, %{"kind" => "checklist"} = row),
    do: candidate["turn_ref"] == row["turn_ref"]

  defp turn?(_, _), do: true

  # A reply Claude streams has no ID until it ends, so the next reply takes
  # its place, unless the owner has spoken since.
  defp streamed(items, %{"kind" => "reply"}) do
    items
    |> Enum.take_while(&(&1["kind"] != "user"))
    |> Enum.find_index(
      &(&1["kind"] == "reply" and is_nil(&1["item_id"]) and &1["phase"] == "partial")
    )
  end

  defp streamed(_, _), do: nil

  # A streamed text past its bound keeps what fits: once cut there, it keeps
  # that text and `truncated` until its final form replaces it.
  defp coalesce(%{"phase" => "delta", "text" => _} = item, %{"phase" => "partial"} = old)
       when is_map_key(old, "truncated"),
       do: Map.merge(item, %{"text" => old["text"], "phase" => "partial", "truncated" => true})

  defp coalesce(%{"phase" => "delta", "text" => text} = item, old) when is_binary(text) do
    {before, json} =
      if old && old["phase"] == "partial", do: {old["text"], old["json"]}, else: {"", 0}

    {shown, json, cut?} = Items.grown(before, json, text)
    item = Map.merge(item, %{"text" => shown, "json" => json, "phase" => "partial"})
    if cut?, do: Map.put(item, "truncated", true), else: item
  end

  # History gives a helper's start and its end as two items under one ID,
  # so the end a tail reads lays its fields over the start's. A live
  # update is whole, so laying it over changes nothing.
  defp coalesce(%{"kind" => "subagent"} = item, %{"kind" => "subagent"} = old),
    do: Map.merge(old, item)

  defp coalesce(item, _old), do: item

  @spec position(map(), :phone | :desktop) :: non_neg_integer()
  def position(s, client) when is_map(s) and client in [:phone, :desktop],
    do: Map.get(s, client, @empty).seq

  @doc """
  The view after `after_seq` for one reader, a connection of an app, and the
  state that remembers how much of each streamed text it now holds. That
  reader's next view goes on from there, however much came since.
  """
  @spec serve(map(), :phone | :desktop, String.t(), non_neg_integer()) :: {map(), map()}
  def serve(s, client, reader, after_seq) when is_binary(reader) do
    view = snapshot(s, client, after_seq)
    stream = Map.get(s, client, @empty)
    sent = for item <- view.items, do: item["seq"]
    items = Enum.map(stream.items, &served(&1, reader, after_seq, stream.seq, sent))
    {view, Map.put(s, client, %{stream | items: items})}
  end

  # The reader holds a text this view sent it, and one unchanged since a view
  # that did. It lacks one the view had no room for.
  defp served(%{"text" => text, "seq" => changed} = item, reader, from, seq, sent) do
    marks = Map.get(item, "marks", [])
    streamed? = item["phase"] == "partial" or marks != []
    held? = changed in sent or (changed <= from and List.keymember?(marks, from, 1))

    if streamed? and held? do
      kept = Enum.reject(marks, fn {of, at, _} -> of == reader and (at != from or at == seq) end)
      Map.put(item, "marks", Enum.take([{reader, seq, byte_size(text)} | kept], @marks))
    else
      item
    end
  end

  defp served(item, _reader, _from, _seq, _sent), do: item

  @spec snapshot(map(), atom(), non_neg_integer()) :: map()
  def snapshot(s, client, after_seq)
      when client in [:phone, :desktop] and is_integer(after_seq) and after_seq >= 0 do
    stream = Map.get(s, client, @empty)
    rows = for item <- stream.items, item["seq"] > after_seq, do: unread(item, after_seq)
    open = for {_, c} <- s.cards, not Map.get(c, :answered, false), do: c
    pending = open |> Enum.sort_by(& &1.asked) |> Enum.map(& &1.view) |> headers()
    first = for %{"seq" => seq} = item <- [stream[:opening]], seq > after_seq, do: item
    queued = queued(s)
    stoppable = stoppable(s)
    goal = goal(s)
    held = Enum.sum_by([pending, first, queued, stoppable, goal], &byte_size(Jason.encode!(&1)))
    visible = visible(rows, @room - held)

    view = %{
      turn_id: s.r.turn_id,
      seq: stream.seq,
      items: first ++ visible,
      pending: pending,
      resync: after_seq > stream.seq or after_seq < stream.floor or length(visible) < length(rows)
    }

    view |> beside(:queued, queued) |> beside(:stoppable, stoppable) |> Map.merge(goal)
  end

  defp beside(view, _key, []), do: view
  defp beside(view, key, shown), do: Map.put(view, key, shown)

  # What the session works toward by itself, nil for nothing, once its program said so.
  defp goal(%{goal: goal}) when goal != :unknown, do: %{goal: goal}
  defp goal(_unsaid), do: %{}

  # The steps that left something running which can be stopped by itself. A turn
  # that is being stopped takes all of it along.
  defp stoppable(%{stopping: false, stoppable: steps}), do: steps
  defp stoppable(_s), do: []

  # The owner's messages their CLI holds until its agent has done its step, the
  # oldest first. One whose sender still waits is not held yet (`Live`).
  defp queued(s) do
    for %{message: nil, from: nil, text: text} <- Map.get(s, :steers, []) do
      shown = Text.truncate_utf8(text, @queued_bytes)
      if shown == text, do: %{text: text}, else: %{text: shown, truncated: true}
    end
  end

  @doc "Cards as one view carries them: whole, or past its room for them each as its header."
  @spec headers([map()]) :: [map()]
  def headers(cards) when is_list(cards) do
    if byte_size(Jason.encode!(cards)) <= 10_000 do
      cards
    else
      for card <- cards do
        named = Map.take(card, [:decision_id, :turn_id, :task_id, :kind, :asked_in])
        Map.put(named, :must_open, true)
      end
    end
  end

  # What of a streamed text came after `after_seq`: its rest, and where that
  # starts in the text a reader served up to there holds, else the whole text.
  defp unread(item, after_seq) do
    {marks, item} = item |> Map.delete("json") |> Map.pop("marks", [])

    case List.keyfind(marks, after_seq, 1) do
      {_reader, _seq, size} when size > 0 ->
        rest = binary_part(item["text"], size, byte_size(item["text"]) - size)
        Map.merge(item, %{"text" => rest, "text_offset" => size})

      _ ->
        item
    end
  end

  # The rows a view has room for, in the order they were placed. One left out
  # is in history, unless its text is still being written: that one has only
  # this view, and a reader sent the rest of a text must have been sent its
  # start.
  defp visible(rows, room) do
    {written, settled} =
      rows |> Enum.with_index() |> Enum.split_with(fn {row, _at} -> written?(row) end)

    {written, bytes} = fit(written, room, room)
    {settled, _bytes} = fit(settled, @budget, room - bytes)
    for {row, _at} <- Enum.sort_by(written ++ settled, &elem(&1, 1), :desc), do: row
  end

  defp written?(row), do: row["phase"] == "partial" or is_map_key(row, "text_offset")

  defp fit(rows, budget, room) do
    Enum.reduce_while(rows, {[], 0}, fn {row, _at} = placed, {kept, bytes} = state ->
      total = bytes + byte_size(Jason.encode!(row))

      if bytes > budget or total > room,
        do: {:halt, state},
        else: {:cont, {[placed | kept], total}}
    end)
  end

  @spec progress(map(), map(), map()) :: :ok
  def progress(scope, r, positions) when is_map(scope) and is_map(r) and is_map(positions) do
    registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)

    Registry.dispatch(registry, {:index, scope.home, scope.owner}, fn entries ->
      Enum.each(entries, fn {pid, client} ->
        notify(pid, client, scope.executor_id, r.task_id, positions)
      end)
    end)

    :ok
  end

  defp notify(pid, :watch, executor, task, positions) do
    send(pid, {:coding_feed, executor, task, Map.take(positions, [:phone, :desktop])})
  end

  defp notify(pid, client, executor, task, positions) when is_map_key(positions, client) do
    send(pid, {:coding_progress, executor, task, positions[client]})
  end

  defp notify(_pid, _client, _executor, _task, _positions), do: :not_following

  @doc """
  Tell the one connection whose tail this is (`stream`) that its tail
  moved to `seq`, or that it ended. Every connection of the owner hears it,
  as a linked computer's watch does, which carries it home; only the
  connection with that stream acts on it.
  """
  @spec tail(map(), String.t(), String.t(), pos_integer() | :ended) :: :ok
  def tail(scope, task, stream, event)
      when is_binary(task) and is_binary(stream) and
             (event == :ended or (is_integer(event) and event > 0)) do
    event = {:coding_tail, scope.executor_id, task, stream, event}
    signal(scope.opts, {:index, scope.home, scope.owner}, event)
  end

  @doc "Something a view shows beside its items changed: a reader up to here asks again."
  @spec moved(map()) :: map()
  def moved(s) when is_map(s) do
    for client <- [:phone, :desktop], reduce: s do
      s -> Map.update(s, client, %{@empty | seq: 1}, &%{&1 | seq: &1.seq + 1})
    end
  end

  @spec publish(map(), map(), atom()) :: :ok
  def publish(scope, receipt, status)
      when is_map(scope) and is_map(receipt) and status in @turn_statuses do
    if scope[:repo] && status in @drained do
      flush(scope)
    end

    announce_status(scope, receipt, status)
  end

  @doc """
  Tell every connection of the owner that the turn of `receipt` is now
  `status`, and nothing else: a signal through `Coding.Registry`, never a
  store call, so a store's own writer can send it (`Harness.MachineStore`,
  for an owner it lost).
  """
  @spec announce_status(map(), map(), atom()) :: :ok
  def announce_status(scope, receipt, status)
      when is_map(scope) and is_map(receipt) and status in @turn_statuses do
    # A turn that waits for its owner no more, or is over, may let a message in.
    if status in @let_in, do: look(scope.opts)
    announce(scope, {:coding_activity, scope.executor_id, receipt.task_id, status})
  end

  @spec announce(map(), tuple()) :: :ok
  def announce(scope, event) when is_map(scope) and is_tuple(event) do
    signal(scope.opts, {:index, scope.home, scope.owner}, event)
  end

  @spec signal(keyword(), term(), term()) :: :ok
  def signal(opts, key, event) when is_list(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)

    if registry && Process.whereis(registry) do
      Registry.dispatch(registry, key, &notify_entries(&1, event))
    end

    :ok
  end

  @doc """
  Have the messages that wait for this computer's sessions looked at now
  (`Executor.Delivery`, which listens under `messages_key/0`): one was
  written, or a session changed so that it may take one or takes none any more.
  """
  @spec look(keyword()) :: :ok
  def look(opts) when is_list(opts), do: signal(opts, messages_key(), :look)

  @doc """
  What a turn's end did to messages between sessions, as the store returned it
  (`Store.Messages.settled/3`): a session that waited for this one's answer
  waits no more, which its row says.
  """
  @spec exchanged(map(), [map()]) :: :ok
  def exchanged(scope, []) when is_map(scope), do: :ok

  def exchanged(scope, points) when is_map(scope) and is_list(points) do
    Enum.each(points, &Telemetry.message/1)
    announce(scope, {:coding_index, scope.executor_id})
  end

  @spec messages_key() :: atom()
  def messages_key, do: :code_messages

  @doc "Whether any process listens under `key`."
  @spec heard?(keyword(), term()) :: boolean()
  def heard?(opts, key) when is_list(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)

    not is_nil(registry) and is_pid(Process.whereis(registry)) and
      Registry.lookup(registry, key) != []
  end

  defp notify_entries(entries, event), do: Enum.each(entries, fn {pid, _} -> send(pid, event) end)

  defp flush(scope) do
    case Sync.flush(scope, server: scope.repo) do
      {:ok, 0} -> :idle
      {:ok, _} -> Sync.committed(scope)
      {:error, reason} -> Logger.warning("Code notice delivery deferred: #{inspect(reason)}")
    end
  end
end
