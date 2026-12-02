defmodule FermixCore.Trips.Placing do
  @moduledoc """
  The places a `trip_edit` call gives (M89 §04), around the place lookup: the
  part of the call `Trips.Registry` runs before its transaction opens and
  after it, and the one rule the store runs inside it. Pure; the lookup
  itself is `Trips.Lookup`.

  **Before.** A model's `place` is words or a link (`Trips.Shape`), and the
  lookup needs the day each stop lands in and where the call searches
  (`Lookup.anchors()`): the trip's placed stops by day, each day's `near` and
  the trip's (D10). `requests/3` learns them by running the call over the
  trip as it was read (`Trips.Ops.apply/3`, which is pure), each place given
  replaced by a mark naming its op: the day of a stop an `after` puts in a
  day, a stop the call adds to a day it makes, a stop an earlier op moved,
  and a `near` the call gives a trip or a day are all where the call puts
  them. A call `Ops` refuses there is refused
  before any lookup is spent (the store would refuse it the same way: it sees
  the same rows, and every trip where this saw one). A place a later op of the
  call replaces, or on a stop the call removes, is not looked up.

  **Between.** `placed_call/2` puts each lookup's outcome in its op: a placed
  record as the stop keeps it (`Trips.Place.from_search/1`). Anything else
  places nothing: an add's stop is saved without a place (C28), and an edit's
  stop keeps the place it had, since only a place given empty takes one away;
  the edit's other fields still land.

  **In the transaction.** The lookups take as long as 45 s, and the trip may
  change under them. What a stop holds for its place is its place and the
  words it waits to be placed by (`Trips.Waiting`), together.
  `places_read/2` is what a model's call read before its lookups: what each
  stop an edit of the call gives place words or a link, or clears, held, by
  row id. A call that clears a place and looks nothing up reads it too, a
  moment before it commits. `leave_changed/4` is the store's one rule for it, run over the
  rows and waits its transaction loaded: the call writes a stop's place, in
  whatever form (a looked-up record, words saved to wait, a clear, or words
  that placed nothing ending the stop's wait), only while the stop still holds
  what the call read. Whoever changed it since stands (a device, the trip
  placer or another turn, never told apart), and so does a stop the call
  never read: the op keeps the place the stop has, saves no wait and ends
  none, its other fields still land, and the op is named in what the store
  answers (`places_left`). A stop the call itself makes has nothing to
  compare and takes its place. A device's edit and the placer's write carry
  no read, and the store runs no such rule for them.

  **After.** `placements/3` names, for the answer, each stop the call gave a
  place to as the store now holds it, by the op that gave it: the `k`th add of
  the call made the `k`th new stop by number (`Ops` numbers rows in the order
  it makes them, and only an add makes a stop), and an edit names its stop by
  number, `kept` when the stop kept its place. A stop given a place twice is
  named once, with the later. A stop the store left is `{:none,
  :place_changed}`, whatever its lookup came to, a clear's included.
  """

  alias FermixCore.Trips.Lookup
  alias FermixCore.Trips.Ops
  alias FermixCore.Trips.Place

  # A mark no place's name can hold: `Trips.Place` takes control characters
  # out of every word it keeps. Its point is never read as a place: no
  # request anchors on a marked stop.
  @mark <<0>>
  @mark_point %{"latitude" => 0, "longitude" => 0}

  @typedoc "What a lookup came to, by the op (counted from 1) that gave the place."
  @type outcomes :: [{pos_integer(), Lookup.outcome() | {:none, :unstorable}}]

  @typedoc """
  What a stop holds for its place: its place (nil for none) and the words it
  waits to be placed by with when it began waiting (nil when it waits for
  none).
  """
  @type held :: %{place: Place.t() | nil, wait: {String.t(), DateTime.t()} | nil}

  @typedoc "What each stop held for its place as a call read its trip, by row id."
  @type places_read :: %{optional(String.t()) => held()}

  @doc "Whether any op of `call` gives a place by words or by a link."
  @spec needed?(map()) :: boolean()
  def needed?(%{ops: ops}) when is_list(ops), do: Enum.any?(ops, &given?/1)

  @doc "Whether any edit of `call` clears its stop's place (a `place` given empty)."
  @spec clears?(map()) :: boolean()
  def clears?(%{ops: ops}) when is_list(ops), do: Enum.any?(ops, &clear?/1)

  defp clear?(op), do: match?(%{op: :edit, place: nil}, op)

  defp given?(%{place: {kind, value}}) when kind in [:words, :link] and is_binary(value), do: true
  defp given?(_op), do: false

  @doc "Whether any op of `call` gives a place by words, which is a lookup of the place search."
  @spec words?(map()) :: boolean()
  def words?(%{ops: ops}) when is_list(ops),
    do: Enum.any?(ops, &match?(%{place: {:words, _}}, &1))

  @doc """
  The lookups `call` needs over `loaded` (`%{trips:, rows:}`, as `Ops.apply/3`
  takes it) under `edit`: one request a place given, with the day its stop
  lands in, the anchors they search around (`Lookup.anchors()`), whose nears
  are also the ones in force as the call leaves the trip, and whether the
  call changes the trip at all (a call that changes nothing asks no town).
  """
  @spec requests(map(), map(), map()) ::
          {:ok, [Lookup.request()], Lookup.anchors(), boolean()} | {:error, term()}
  def requests(loaded, %{ops: ops} = call, edit) when is_map(loaded) and is_map(edit) do
    marked = %{call | ops: ops |> Enum.with_index(1) |> Enum.map(&marked/1)}

    with {:ok, %{trip: trip, rows: rows, changed?: changed?}} <- Ops.apply(loaded, marked, edit) do
      days = Ops.days(rows)
      requests = Enum.sort_by(Enum.flat_map(days, &day_requests(&1, ops)), & &1.ref)
      anchors = %{placed: placed(days), day_near: day_near(days), trip_near: trip.near}
      {:ok, requests, anchors, changed?}
    end
  end

  defp marked({%{place: {kind, _value}} = op, index}) when kind in [:words, :link],
    do: %{op | place: %{"name" => @mark <> Integer.to_string(index), "location" => @mark_point}}

  defp marked({op, _index}), do: op

  defp day_requests(%{stops: stops, position: k}, ops) do
    for %{place: %{"name" => @mark <> index}} <- stops do
      index = String.to_integer(index)
      %{place: {_kind, value}} = Enum.at(ops, index - 1)
      %{ref: index, place: value, day: k}
    end
  end

  defp placed(days) do
    for %{stops: stops, position: k} <- days,
        points = for(stop <- stops, not marked?(stop.place), do: Place.point(stop.place)),
        points != [],
        into: %{},
        do: {k, points}
  end

  defp day_near(days) do
    for %{row: %{near: near}, position: k} <- days, is_binary(near), into: %{}, do: {k, near}
  end

  defp marked?(nil), do: true
  defp marked?(%{"name" => @mark <> _index}), do: true
  defp marked?(_place), do: false

  @doc """
  `call` with each place given resolved by `outcomes` (`Lookup.resolve/3`'s,
  by op): a placed record as a stop keeps it, else no place on an add and the
  place it had on an edit; and the outcomes as they now stand, a record too
  large to keep being `{:none, :unstorable}`.
  """
  @spec placed_call(map(), [{pos_integer(), Lookup.outcome()}]) :: {map(), outcomes()}
  def placed_call(%{ops: ops} = call, outcomes) when is_list(outcomes) do
    by_op = Map.new(outcomes)

    {placed, kept} =
      ops
      |> Enum.with_index(1)
      |> Enum.map(fn {op, index} -> resolved(op, index, Map.get(by_op, index)) end)
      |> Enum.unzip()

    {%{call | ops: placed}, Enum.reject(kept, &is_nil/1)}
  end

  defp resolved(%{place: {kind, _value}} = op, index, outcome) when kind in [:words, :link] do
    case outcome do
      nil -> {%{op | place: unplaced(op)}, nil}
      {:placed, record} -> stored(op, index, Place.from_search(record))
      other -> {%{op | place: unplaced(op)}, {index, other}}
    end
  end

  defp resolved(op, _index, _outcome), do: {op, nil}

  defp stored(op, index, {:ok, place}), do: {%{op | place: place}, {index, {:placed, place}}}

  defp stored(op, index, {:error, {:invalid_place, _field}}),
    do: {%{op | place: unplaced(op)}, {index, {:none, :unstorable}}}

  # A place the lookup did not place: an add's stop has none, an edit's stop
  # keeps the one it had.
  defp unplaced(%{op: :add}), do: nil
  defp unplaced(%{op: :edit}), do: :keep

  @doc """
  What each stop held for its place as a model's `call` read its trip
  (`loaded`: the live `rows` and the trip's `waits` by row id, read before the
  lookups), by row id, for the stops its edits give place words or a link, or
  clear: what `leave_changed/4` compares in the store's transaction.
  """
  @spec places_read(map(), %{rows: [map()], waits: map()}) :: places_read()
  def places_read(%{ops: ops}, %{rows: rows, waits: waits})
      when is_list(ops) and is_list(rows) and is_map(waits) do
    stops = stops_by_name(rows)

    for %{op: :edit, n: n} = op <- ops,
        given?(op) or clear?(op),
        {:ok, stop} <- [Map.fetch(stops, n)],
        into: %{},
        do: {stop.id, held(stop, waits)}
  end

  @doc """
  A model's `call`, as its lookups left it (`placed_call/2`), over the live
  `rows` and the `waits` the store's transaction loaded: each edit that gave
  place words or a link (`given`, `Trips.Waiting.given/1`'s positions),
  whatever they came to, or that clears its stop's place, keeps the place the
  stop has when the stop no longer holds what the call read (`read`,
  `places_read/2`'s); and the positions of the ops left so, from 1, which
  save no wait and end none (`Trips.Waiting`). An op whose stop the
  transaction did not load is left as it is: the call makes that stop, or the
  store refuses the op. A device's edit is never given here: its clear is a
  clear by the owner's own hand.
  """
  @spec leave_changed(map(), %{rows: [map()], waits: map()}, [pos_integer()], places_read()) ::
          {map(), [pos_integer()]}
  def leave_changed(%{ops: ops} = call, %{rows: rows, waits: waits}, given, read)
      when is_list(ops) and is_list(rows) and is_map(waits) and is_list(given) and is_map(read) do
    stops = stops_by_name(rows)

    {standing, left} =
      ops
      |> Enum.with_index(1)
      |> Enum.map(fn {op, index} ->
        standing(op, index, writes?(op, index, given) and changed?(op, {stops, waits}, read))
      end)
      |> Enum.unzip()

    {%{call | ops: standing}, Enum.reject(left, &is_nil/1)}
  end

  defp standing(op, index, true), do: {%{op | place: :keep}, index}
  defp standing(op, _index, false), do: {op, nil}

  # An edit that gave its stop place words or a link, whatever they came to,
  # or that clears its place.
  defp writes?(%{op: :edit} = op, index, given), do: index in given or clear?(op)
  defp writes?(_op, _index, _given), do: false

  # A stop the store holds that holds other than the call read, or that the
  # call never read.
  defp changed?(%{n: name}, {stops, waits}, read) do
    case Map.fetch(stops, name) do
      {:ok, stop} -> Map.fetch(read, stop.id) != {:ok, held(stop, waits)}
      :error -> false
    end
  end

  defp held(stop, waits), do: %{place: stop.place, wait: wait_mark(Map.get(waits, stop.id))}

  # A wait is its words since the moment they began waiting, as the placer's
  # own write checks it (`Memory.Repo.TripsSql`).
  defp wait_mark(nil), do: nil
  defp wait_mark(%{words: words, since: since}), do: {words, since}

  # Each stop by every name an op gives a row: its number and its id.
  defp stops_by_name(rows) do
    for %{kind: :stop} = row <- rows, name <- [row.n, {:id, row.id}], into: %{}, do: {name, row}
  end

  @doc """
  Each stop `call` gave a place to, as `applied` (the store's answer) holds
  it, with what its place came to and its op's position (`ref`, the lookup's
  request ref): `Trips.Render.answer/3`'s placements, in the call's order. An
  op the store left because its stop no longer held what the call read
  (`applied`'s `places_left`) came to `{:none, :place_changed}`, a clear's
  included, which no lookup answered.
  """
  @spec placements(map(), map(), outcomes()) :: [
          %{row: map(), outcome: term(), kept: boolean(), ref: pos_integer()}
        ]
  def placements(%{ops: ops}, %{rows: rows} = applied, outcomes) when is_list(outcomes) do
    made = made_by_add(ops, rows ++ Map.get(applied, :removed_rows, []))
    live = Map.new(rows, &{&1.id, &1})
    left = Map.new(Map.get(applied, :places_left, []), &{&1, {:none, :place_changed}})
    landed = outcomes |> Map.new() |> Map.merge(left) |> Enum.sort_by(&elem(&1, 0))

    # A stop removed later in the call, or by another edit since, has no line.
    placed =
      for {index, outcome} <- landed,
          op <- [Enum.at(ops, index - 1)],
          %{id: id} <- [stop_of(op, index, made, rows)],
          Map.has_key?(live, id),
          do: placement(Map.fetch!(live, id), op, outcome, index)

    placed |> Enum.reverse() |> Enum.uniq_by(& &1.row.id) |> Enum.reverse()
  end

  defp placement(row, op, outcome, index),
    do: %{row: row, outcome: outcome, kept: kept?(op, outcome), ref: index}

  # A stop whose place someone else changed keeps theirs, not the one it had.
  defp kept?(%{op: :edit}, {:placed, _place}), do: false
  defp kept?(%{op: :edit}, {:none, :place_changed}), do: false
  defp kept?(%{op: :edit}, _outcome), do: true
  defp kept?(%{op: :add}, _outcome), do: false

  defp made_by_add(ops, rows) do
    adds = for {%{op: :add}, index} <- Enum.with_index(ops, 1), do: index

    new_stops =
      rows |> Enum.filter(&(&1.kind == :stop and &1.dirty == :new)) |> Enum.sort_by(& &1.n)

    adds |> Enum.zip(new_stops) |> Map.new()
  end

  defp stop_of(%{op: :add}, index, made, _rows), do: Map.get(made, index)
  defp stop_of(%{op: :edit, n: n}, _index, _made, rows), do: Enum.find(rows, &(&1.n == n))
end
