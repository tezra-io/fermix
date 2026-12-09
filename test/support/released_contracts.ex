defmodule FermixTestSupport.ReleasedContracts do
  @moduledoc """
  The wire contracts each supported release's apps were built against, and the
  comparison that holds this engine to them, so an app that has not updated
  keeps working: the management protocol's *Rollout / rollback order* and the
  mobile protocol's *Where it stands*, executed.

  `test/released_contracts/<tag>/` is a byte copy, written once by
  `scripts/release/snapshot_released_contracts.py` from the tag itself, of
  each protocol's schema and golden fixtures as that release published them
  under `priv/`, which is the layout it keeps; its `SOURCE.json` records the
  tag, the commit and each file's SHA-256. One directory stands for each
  release whose apps this engine still serves in full. A release that leaves
  that window has its directory deleted in the change that stops serving it,
  the one way a break of a released app ships.

  The tests hold two directions. What a released app sends, this engine must
  take: its golden frames go through the live decoders. What this engine
  sends, a released app must still read: `shape_breaks/3` finds every field a
  release's goldens showed for a kind of message (a method's result, an event
  type) that this engine's goldens no longer carry, and every type there the
  release never showed, null included unless the release's own schema says
  the field may be null: its apps were built to that schema, so they read a
  null its goldens never happened to show. The schema says so only in a
  field's `type` or `enum`, reached through `$ref` and a bare `oneOf` or
  `anyOf`; a field it does not reach that way (one under `allOf` or `if`) is
  held to the goldens alone. This engine's goldens are held to what it sends
  by each protocol's own contract test, so the comparison reaches the engine
  through them.

  Not compared, by design: values, and so enum members; a field a release only
  ever showed as null, which says nothing about the type its app reads; the
  elements of a list it only showed empty. A new field, a new kind and an
  integer where a number was are not breaks: a released app ignores what it
  does not know, and reads an integer as a number.
  """

  @root Path.expand("../released_contracts", __DIR__)
  @null_only MapSet.new(["null"])
  @max_schema_depth 32

  @typedoc "A message kind (a method, an event type) and one golden body of it."
  @type sample :: {String.t(), term()}

  @typedoc """
  A release's own schema for one protocol (`document`) and, for each kind, the
  JSON pointer (`#/$defs/...`) to the definition of its body there. A kind
  with no pointer is held to the goldens alone.
  """
  @type schema :: %{document: map(), roots: %{String.t() => String.t()}}

  @doc "Every release with a snapshot, oldest first."
  @spec releases() :: [String.t()]
  def releases do
    @root
    |> Path.join("v*")
    |> Path.wildcard()
    |> Enum.filter(&File.dir?/1)
    |> Enum.map(&Path.basename/1)
    |> Enum.sort_by(&Version.parse!(String.trim_leading(&1, "v")), Version)
  end

  @doc "A release's snapshot, laid out as the release's `priv/` was."
  @spec dir(String.t()) :: String.t()
  def dir(release) when is_binary(release), do: Path.join(@root, release)

  @doc "One JSON file under `root` (a snapshot, or this engine's `priv/`)."
  @spec json(String.t(), String.t()) :: term()
  def json(root, file) when is_binary(root) and is_binary(file),
    do: root |> Path.join(file) |> File.read!() |> Jason.decode!()

  @doc "The lines of one JSONL file under `root`, undecoded."
  @spec lines(String.t(), String.t()) :: [String.t()]
  def lines(root, file) when is_binary(root) and is_binary(file),
    do: root |> Path.join(file) |> File.read!() |> String.split("\n", trim: true)

  @doc "The records of one JSONL file under `root`."
  @spec jsonl(String.t(), String.t()) :: [term()]
  def jsonl(root, file), do: root |> lines(file) |> Enum.map(&Jason.decode!/1)

  @doc """
  Where a release's snapshot is not the release's own bytes: a file whose
  digest is not the one `SOURCE.json` records, a file it does not list, and
  one it lists that is missing. Empty when the snapshot is intact.
  """
  @spec provenance_errors(String.t()) :: [String.t()]
  def provenance_errors(release) when is_binary(release) do
    root = dir(release)
    recorded = Map.new(json(root, "SOURCE.json")["files"], &{&1["path"], &1["sha256"]})

    present =
      root
      |> Path.join("**/*")
      |> Path.wildcard()
      |> Enum.reject(&File.dir?/1)
      |> MapSet.new(&Path.relative_to(&1, root))
      |> MapSet.delete("SOURCE.json")

    unlisted =
      for path <- Enum.sort(present),
          not Map.has_key?(recorded, path),
          do: "#{path} is not in SOURCE.json"

    damaged =
      recorded
      |> Enum.sort()
      |> Enum.map(fn {path, sha256} -> digest_error(root, path, sha256, present) end)
      |> Enum.reject(&is_nil/1)

    unlisted ++ damaged
  end

  defp digest_error(root, path, sha256, present) do
    cond do
      not MapSet.member?(present, path) -> "#{path} is missing"
      digest(Path.join(root, path)) != sha256 -> "#{path} is not the release's bytes"
      true -> nil
    end
  end

  defp digest(path), do: :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower)

  @doc """
  A release's schema for a protocol whose server events its `serverEvent`
  tells apart by `discriminator` (the `if`/`then` branches of its `allOf`),
  each event type rooted at the definition its branch names.
  """
  @spec event_schema(String.t(), String.t(), String.t()) :: schema()
  def event_schema(root, protocol, discriminator)
      when is_binary(root) and is_binary(protocol) and is_binary(discriminator) do
    document = json(root, "#{protocol}/protocol.schema.json")

    roots =
      for %{
            "if" => %{"properties" => %{^discriminator => %{"const" => kind}}},
            "then" => %{"$ref" => pointer}
          } <- document["$defs"]["serverEvent"]["allOf"],
          into: %{},
          do: {kind, pointer}

    %{document: document, roots: roots}
  end

  @doc """
  Every way this engine's goldens (`current`) no longer read as a release's
  (`released`) did, one sentence each, sorted; empty when a released app reads
  everything this engine sends. `schema` is the release's own. See the
  moduledoc for what is compared.
  """
  @spec shape_breaks([sample()], [sample()], schema()) :: [String.t()]
  def shape_breaks(released, current, %{document: document, roots: roots} = schema)
      when is_list(released) and is_list(current) and is_map(document) and is_map(roots) do
    current = shapes(current)

    released
    |> shapes()
    |> Enum.sort()
    |> Enum.flat_map(fn {kind, paths} ->
      kind_breaks(kind, paths, Map.get(current, kind), schema)
    end)
  end

  defp kind_breaks(kind, _paths, nil, _schema), do: ["#{kind}: no longer sent"]

  defp kind_breaks(kind, paths, current, %{document: document} = schema) do
    root = root(schema, kind)

    paths
    |> Enum.reject(fn {_steps, types} -> types == @null_only end)
    |> Enum.sort_by(fn {steps, _types} -> path(steps) end)
    |> Enum.flat_map(fn {steps, types} ->
      readable = readable(types, nullable?(document, root, steps))

      case path_break(Map.get(current, steps), types, readable) do
        nil -> []
        reason -> ["#{kind} #{path(steps)}: #{reason}"]
      end
    end)
  end

  defp path_break(nil, _types, _readable), do: "gone"

  defp path_break(current, types, readable) do
    case current |> MapSet.difference(readable) |> Enum.sort() do
      [] ->
        nil

      new ->
        "now #{Enum.join(new, ", ")}, where the release showed #{Enum.join(Enum.sort(types), ", ")}"
    end
  end

  # What a released app reads at a path: the types it was shown, an integer
  # where it was shown a number, and null where its schema says it may be.
  defp readable(types, nullable?) do
    types = if "number" in types, do: MapSet.put(types, "integer"), else: types
    if nullable?, do: MapSet.put(types, "null"), else: types
  end

  # Each kind's every path (a list of steps: `{:key, key}` into an object,
  # `:item` into a list's elements), with the set of JSON types its samples
  # showed there.
  defp shapes(samples) do
    Enum.reduce(samples, %{}, fn {kind, body}, acc ->
      Map.put(acc, kind, flatten(body, [], Map.get(acc, kind, %{})))
    end)
  end

  defp flatten(value, steps, acc) do
    acc = Map.update(acc, steps, MapSet.new([type(value)]), &MapSet.put(&1, type(value)))
    children(value, steps, acc)
  end

  defp children(map, steps, acc) when is_map(map),
    do:
      Enum.reduce(map, acc, fn {key, value}, acc ->
        flatten(value, steps ++ [{:key, key}], acc)
      end)

  defp children(list, steps, acc) when is_list(list),
    do: Enum.reduce(list, acc, &flatten(&1, steps ++ [:item], &2))

  defp children(_scalar, _steps, acc), do: acc

  defp path(steps), do: "$" <> Enum.map_join(steps, &step/1)

  defp step({:key, key}), do: "." <> key
  defp step(:item), do: "[]"

  defp type(nil), do: "null"
  defp type(value) when is_boolean(value), do: "boolean"
  defp type(value) when is_integer(value), do: "integer"
  defp type(value) when is_float(value), do: "number"
  defp type(value) when is_binary(value), do: "string"
  defp type(value) when is_list(value), do: "list"
  defp type(value) when is_map(value), do: "object"

  # The release schema's definition of a kind's body; nil for a kind it does
  # not root, and a KeyError for a pointer that names nothing.
  defp root(%{document: document, roots: roots}, kind) do
    case Map.fetch(roots, kind) do
      {:ok, pointer} -> resolve!(document, pointer)
      :error -> nil
    end
  end

  # Whether the release's schema says the field at `steps` may be null: the
  # walk from the kind's root reaches it, and every node it reaches says so.
  defp nullable?(_document, nil, _steps), do: false

  defp nullable?(document, root, steps) do
    nodes =
      Enum.reduce(steps, [root], fn step, nodes ->
        Enum.flat_map(nodes, &step_into(document, &1, step))
      end)

    nodes != [] and Enum.all?(nodes, &admits_null?(document, &1))
  end

  defp step_into(document, node, step),
    do: document |> alternatives(node, 0) |> Enum.flat_map(&field(&1, step))

  defp field(%{"items" => %{} = items}, :item), do: [items]

  defp field(%{"properties" => %{} = properties}, {:key, key})
       when is_map_key(properties, key),
       do: [Map.fetch!(properties, key)]

  defp field(%{"additionalProperties" => %{} = schema}, {:key, _key}), do: [schema]
  defp field(_node, _step), do: []

  defp admits_null?(document, node),
    do: document |> alternatives(node, 0) |> Enum.any?(&states_null?/1)

  # An alternative admits null only by saying so, in its `type`, its `enum`
  # or both; one that says neither is not read as nullable.
  defp states_null?(schema) do
    stated = Map.take(schema, ["type", "enum"])
    stated != %{} and Enum.all?(stated, &names_null?/1)
  end

  defp names_null?({"type", types}) when is_list(types), do: "null" in types
  defp names_null?({"type", type}), do: type == "null"
  defp names_null?({"enum", values}), do: nil in values

  # The schemas a node allows: a `$ref` followed, a bare `oneOf` or `anyOf`
  # spread into its alternatives, and any other node as itself, so a node that
  # constrains anything beside its alternatives is read only for what it states.
  defp alternatives(_document, _node, depth) when depth > @max_schema_depth,
    do:
      raise(
        ArgumentError,
        "the schema nests $ref, oneOf and anyOf deeper than #{@max_schema_depth}"
      )

  defp alternatives(document, %{"$ref" => pointer}, depth),
    do: alternatives(document, resolve!(document, pointer), depth + 1)

  defp alternatives(document, node, depth) do
    case Map.drop(node, ["description", "title"]) do
      %{"oneOf" => options} = bare when map_size(bare) == 1 -> spread(document, options, depth)
      %{"anyOf" => options} = bare when map_size(bare) == 1 -> spread(document, options, depth)
      _constrained -> [node]
    end
  end

  defp spread(document, options, depth),
    do: Enum.flat_map(options, &alternatives(document, &1, depth + 1))

  defp resolve!(document, "#/" <> pointer),
    do: pointer |> String.split("/") |> Enum.reduce(document, &Map.fetch!(&2, &1))
end
