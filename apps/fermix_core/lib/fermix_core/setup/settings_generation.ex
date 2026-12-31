defmodule FermixCore.Setup.SettingsGeneration do
  @moduledoc """
  The settings generation: one whole number this build knows its settings
  by, so a home a newer Fermix saved still starts on an older one and loses
  nothing when it goes back.

  **The stamp.** Every save writes `generation` in `[fermix_core.settings]`
  of each file it renders (`config.toml`, `machine.toml`): the larger of this
  build's and the one the file it replaces carried. A table under
  `fermix_core` because an engine before this one reads only the
  `fermix_core` tables it names and refuses to rewrite a file with an unknown
  top-level table. A file with no stamp is generation 0.

  **Loading.** A file stamped at or below this build's generation is this
  build's own: a key it does not know is a typo, and the section's validator
  refuses it as it always did. A file stamped above it was saved by a newer
  Fermix: every key and table `Setup.SettingsRegistry` does not hold for that
  file is taken out before any validator sees it, and so is every value a
  guard that stops the boot would refuse (a provider, a backend, a mode it
  does not know: `SettingsRegistry.guards/1`), with every key its guard
  withholds beside it, and the engine runs on what it knows, its section
  switched off where the guard says running without the value would widen
  it. The boot read names what it left, once, at warning (`notice/3`,
  `ConfigStore.say_retired_settings/0`).

  **Saving.** What a newer Fermix wrote stays in the file: a save renders the
  file from what this build knows, and `carried/5` puts back, verbatim, each
  key and table of the file it replaces that this build does not know, where
  the render has none, and the keys each guard withheld, with the switches
  it turned off, wherever the render writes them as it would for the file
  unchanged (a default it rendered for a withheld value included), so a
  value someone chose on this build is never turned back. That render runs a
  section off as the read did, so turning it back on is a choice. A value
  set here equal to that render's default reads as unchanged: it is what
  this build already ran on, and the newer Fermix keeps its own. A rollback
  followed by an upgrade back loses nothing.

  **The record.** A key a newer Fermix adds may narrow what its section
  does, so running without it would widen it. Each such key declares what an
  engine that does not know it must do (`ConfigStore.settings_requires/0`):
  turn its section's switch off, or refuse to boot naming it; every other
  key runs without. Every write records, as `requires` beside the stamp,
  each declared key the file holds, one inline table each naming its table
  by path, a string a segment, so no table name is read two ways:
  `{path = ["fermix_core", "voice"], key = "lantern", action = "refuse"}`, or
  `action = "off"` with `switch = "enabled"` beside it. A file this build did
  not stamp keeps the entries of the keys it does not know, each as written.
  A build reading a newer file applies each entry for a key it does not
  know, names it once and puts both back on save: off where it knows the
  switch, a refusal where it does not or where the action is one it cannot
  read. A refusal recorded for a key it cannot find in the file (a table
  name its decoder reads another way, such as a quoted one with a dot)
  stops the boot too, as the newer Fermix saw the key. A field it does not
  know is ignored, so a later generation can add one; an entry without a `path` of strings, a `key` or an `action`, or an
  `off` without its `switch`, cannot be read, and stops the boot naming the
  record. A switch chosen on this build drops its entry, so the section runs
  as chosen.

  **Raising it.** By one, in the change that adds or removes a key or table
  of the registry, a value one of its guards accepts or a key it withholds,
  or a key's declared action;
  `settings_generation_test.exs` fails until it is raised and its copy of the
  registry is written again. A number a release shipped is frozen
  (`released.json` beside the copy, `scripts/release/settings_released.py`):
  a change after it takes the next one.
  """

  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.SettingsRegistry

  # 1: the settings before Code, which no release stamped. 2: Code (M61) adds `code_briefs` to
  # `[fermix_core.harness]` and `coding` to `[fermix_core.computer]`. 3:
  # `keep_all` in `[fermix_core.trace_retention]` and
  # `window_planner` in `[fermix_core.computer_use]`. 4: `dictation_backend` in
  # `[fermix_core.transcription]`, which needs no requirement: no release that
  # can dictate is without it. 5: `claude_terminal_requests` in
  # `[fermix_core.harness]`, which needs none either: an engine without it opens
  # no door, and a script that finds none leaves the terminal to ask. 6:
  # `window_planner` leaves `[fermix_core.computer_use]` with window control,
  # which needs no requirement: an older engine that knows it simply finds it
  # absent. 7: `speech_language` comes to `[fermix_core.transcription]`, guarded
  # by the languages it accepts, and `local_offered` leaves it; neither needs a
  # requirement: an engine without the language hears English. 8: `default_vendor` in
  # `[fermix_core.harness]` takes `antigravity`, which needs no requirement either: an
  # engine that does not know the harness runs with no default.
  @generation 8
  @stamp_table ["fermix_core", "settings"]
  @stamp_section Enum.join(@stamp_table, ".")
  @stamp_key "generation"
  @record_key "requires"
  # A record entry's own fields, written first and in this order.
  @record_fields ~w(path key action switch)

  @typedoc """
  What a newer file holds that this build runs without: a key or a table it
  does not know, or the values one guard withholds (the keys it withholds,
  with the value of each the file holds, and the switches its table runs
  with meanwhile), or a key the file records off (`:off`, with the switch its
  table runs off by); or what it cannot run without, which stops the boot
  (`:refuse`, the keys and the value of each the file holds).
  """
  @type entry ::
          {:key, [String.t()], String.t()}
          | {:table, [String.t()]}
          | {:off, [String.t()], String.t(), String.t()}
          | {:values, [String.t()], [String.t(), ...], [{String.t(), term()}, ...],
             [{String.t(), term()}]}
          | {:refuse, [String.t()], [String.t(), ...], [{String.t(), term()}, ...]}
  @typedoc """
  The values one key's guard accepts: as written, `:folded`, trimmed and
  lowercased first, `:any` (a key whose guard checks only its form), a list
  each of whose items the domain accepts (`:each`), or the domain another
  key of the same table picks with its value (`{:by, key, default, domains}`,
  `default` when that key is absent; one it does not name accepts nothing).
  """
  @type domain ::
          {:exact | :folded, [term()]}
          | :any
          | {:each, domain()}
          | {:by, String.t(), term(), %{term() => domain()}}
  @typedoc """
  A guard on one table: what a value it refuses withholds, and the domain of
  each key it checks. Keys checked against each other are one guard,
  withheld together, so none is checked against a default it was not
  written for; `:table` withholds the whole table (a source that cannot run
  without the value), and `"*"` in the table's path stands for any name.
  A guard whose keys' defaults would widen what the table shares, what it
  runs unasked or who receives its data names, third, the table's switches,
  each at the value that turns it off: while it withholds, the table runs
  with them, so its section does not run. One whose table has no switch and
  no state where nothing is chosen says `:refuse`: a value outside it stops
  the boot by name.
  """
  @type guard ::
          {[String.t(), ...] | :table, %{String.t() => domain()}}
          | {[String.t(), ...], %{String.t() => domain()}, %{String.t() => term()} | :refuse}
  @type guards :: %{[String.t()] => [guard()]}
  @typedoc """
  What an engine that does not know a key must do when a file holds it with
  one of the values named (`:any`, whatever it holds): refuse to boot naming
  it, or turn its table's switch off (`{:off, switch}`, the switch set false).
  """
  @type requirement :: {:refuse | {:off, String.t()}, :any | [term(), ...]}
  @type requires :: %{[String.t()] => %{String.t() => requirement()}}

  @doc "This build's settings generation."
  @spec generation() :: pos_integer()
  def generation, do: @generation

  @doc "The table the stamp is written in, with its keys, the stamp and the record."
  @spec stamp_table() :: {String.t(), [String.t(), ...]}
  def stamp_table, do: {@stamp_section, [@stamp_key, @record_key]}

  @doc """
  The generation a decoded settings file is stamped with: 0 when it has none.
  A stamp that is not a whole number raises `ArgumentError` naming it.
  """
  @spec stamp(map()) :: non_neg_integer()
  def stamp(document) when is_map(document) do
    case get_in(document, @stamp_table ++ [@stamp_key]) do
      nil ->
        0

      n when is_integer(n) and n >= 0 ->
        n

      other ->
        raise ArgumentError,
              "[fermix_core.settings] generation is not a whole number: #{inspect(other)}"
    end
  end

  @doc """
  A decoded settings file, `file` by name (`config.toml`, `machine.toml`), as
  this build reads it, with the entries it took out: none for a file at or
  below this build's generation, every one `Setup.SettingsRegistry` does not
  hold for that file in a newer one. The registry is collected only for a
  newer file. A newer file holding what this build cannot run without
  (`:refuse`) raises `ArgumentError` naming each such setting.
  """
  @spec known(map(), String.t()) :: {map(), [entry()]}
  def known(document, file) when is_map(document) and is_binary(file) do
    if stamp(document) > @generation do
      document
      |> known(@generation, SettingsRegistry.tables(file), SettingsRegistry.guards(file))
      |> refuse!(file, stamp(document))
    else
      {document, []}
    end
  end

  defp refuse!({_known, left} = read, file, stamp) do
    case for({:refuse, _path, _keys, _pairs} = entry <- left, do: entry) do
      [] -> read
      refused -> raise ArgumentError, refusal(file, stamp, refused)
    end
  end

  defp refusal(file, stamp, refused) do
    "#{file} was saved by a newer Fermix (settings generation #{stamp}; this one knows " <>
      "#{@generation}), and this one cannot run without " <>
      Enum.map_join(refused, ", ", &named/1) <>
      ". Go back to the newer Fermix; this one will not boot on the file as it is."
  end

  @doc """
  `known/2` for a build of `generation` that knows `registry` and `guards`,
  one file's: the keys and tables it does not know, then the values its
  guards withhold.
  """
  @spec known(map(), pos_integer(), SettingsRegistry.t(), guards()) :: {map(), [entry()]}
  def known(document, generation, registry, guards \\ %{})
      when is_map(document) and is_integer(generation) and is_map(registry) and is_map(guards) do
    if stamp(document) > generation do
      entries = withheld(document, registry, guards)
      {Enum.reduce(entries, document, &without/2), entries}
    else
      {document, []}
    end
  end

  # The keys and tables `registry` does not hold, each as the file's record
  # says, then the values `guards` withhold from what is left; a table
  # withheld whole is named alone, not beside a key of its own this build
  # does not know. Then each refusal the record holds for a key this build
  # cannot find.
  defp withheld(document, registry, guards) do
    record = record(document)

    unknown =
      Enum.flat_map(unknown(document, registry), &required(&1, record, document, registry))

    refused = refused(Enum.reduce(unknown, document, &without/2), guards)
    tables = for {:table, path} <- refused, do: path

    Enum.reject(unknown, fn entry -> Enum.any?(tables, &inside?(entry_path(entry), &1)) end) ++
      refused ++ unseen(record, document)
  end

  # A refusal recorded for a key no table of the file holds as this build
  # reads it (a table name it reads another way, or the key edited out since
  # the newer Fermix wrote the record): that Fermix saw the key, so this one
  # does not run without it. An entry recorded off changes nothing here, as
  # a table this build cannot see does not run.
  defp unseen(record, document) do
    for {path, key, :refuse, _fields} <- record,
        not Enum.any?(tables_at(document, path, []), &held?(&1, key)),
        do: {:refuse, path, [key], []}
  end

  defp held?({_path, table}, key), do: match?({:ok, _value}, value_of(table, key))

  defp entry_path({:key, path, key}), do: path ++ [key]
  defp entry_path({:table, path}), do: path
  defp entry_path({:off, path, key, _switch}), do: path ++ [key]
  defp entry_path({:refuse, path, _keys, _pairs}), do: path

  # A key this build does not know, as the file's record says: off where
  # this build knows the switch, else refused; a table it does not know is
  # run without, beside a refusal for each key in it the record does not
  # say off.
  defp required({:key, path, key} = entry, record, document, registry) do
    case Enum.find(record, &match?({^path, ^key, _action, _raw}, &1)) do
      nil -> [entry]
      {_path, _key, action, _raw} -> applied(action, path, key, document, registry)
    end
  end

  defp required({:table, table} = entry, record, document, _registry) do
    refused =
      for {path, key, action, _raw} <- record,
          not match?({:off, _switch}, action),
          inside?(path, table),
          entry <- applied(:refuse, path, key, document, %{}),
          do: entry

    [entry | refused]
  end

  defp applied({:off, switch}, path, key, document, registry) do
    if key?(registry, path, switch),
      do: [{:off, path, key, switch}],
      else: applied(:refuse, path, key, document, registry)
  end

  defp applied(:refuse, path, key, document, _registry) do
    for {_path, table} <- tables_at(document, path, []),
        {:ok, value} <- [value_of(table, key)],
        do: {:refuse, path, [key], [{key, value}]}
  end

  # A file's record, each entry as its table's path, its key, its action
  # and its fields as written; an action this build cannot read is a
  # refusal, and a field it does not know is kept but not read.
  defp record(document) do
    case get_in(document, @stamp_table ++ [@record_key]) do
      nil -> []
      entries when is_list(entries) -> Enum.map(entries, &record_entry/1)
      other -> raise ArgumentError, unreadable_record(other)
    end
  end

  defp record_entry(%{"path" => [_ | _] = path, "key" => key, "action" => action} = fields)
       when is_binary(key) and key != "" and is_binary(action) do
    if Enum.all?(path, &(is_binary(&1) and &1 != "")),
      do: {path, key, action(action, fields), fields},
      else: raise(ArgumentError, unreadable_record(fields))
  end

  defp record_entry(other), do: raise(ArgumentError, unreadable_record(other))

  defp action("off", %{"switch" => switch}) when is_binary(switch) and switch != "",
    do: {:off, switch}

  defp action("off", fields), do: raise(ArgumentError, unreadable_record(fields))
  defp action(_refuse_or_newer, _fields), do: :refuse

  defp unreadable_record(value) do
    "[#{@stamp_section}] #{@record_key} holds #{inspect(value)}, which this build cannot " <>
      "read. Go back to the newer Fermix that wrote it; this one will not boot on the file " <>
      "as it is."
  end

  defp inside?(path, table), do: Enum.take(path, length(table)) == table

  @doc """
  Every value of a decoded settings file that a guard in `guards` refuses,
  as what that guard withholds: each key it names that the table holds, or,
  for a guard that withholds its table, the table.
  """
  @spec refused(map(), guards()) :: [entry()]
  def refused(document, guards) when is_map(document) and is_map(guards) do
    for {pattern, table_guards} <- Enum.sort(guards),
        {path, table} <- tables_at(document, pattern, []),
        entry <- withheld_from(path, table, table_guards),
        uniq: true,
        do: entry
  end

  # Each table `pattern` names in the document, `"*"` any name, with its path.
  defp tables_at(%{} = table, [], path), do: [{Enum.reverse(path), table}]

  defp tables_at(%{} = table, ["*" | rest], path),
    do: Enum.flat_map(Enum.sort(table), fn {name, sub} -> tables_at(sub, rest, [name | path]) end)

  defp tables_at(%{} = table, [name | rest], path),
    do: tables_at(Map.get(table, name), rest, [name | path])

  defp tables_at(_not_a_table, _pattern, _path), do: []

  defp withheld_from(path, table, guards) do
    refusing =
      for guard <- guards,
          {_withholds, domains, _off} = parts = with_off(guard),
          refuses?(table, domains),
          do: parts

    if Enum.any?(refusing, &match?({:table, _domains, _off}, &1)),
      do: [{:table, path}],
      else: for({keys, _domains, off} <- refusing, do: withheld_values(path, table, keys, off))
  end

  defp withheld_values(path, table, keys, :refuse),
    do: {:refuse, path, Enum.sort(keys), held(table, keys)}

  defp withheld_values(path, table, keys, off),
    do: {:values, path, Enum.sort(keys), held(table, keys), Enum.sort(off)}

  defp with_off({withholds, domains}), do: {withholds, domains, %{}}
  defp with_off({_withholds, _domains, _off} = guard), do: guard

  defp refuses?(table, domains) do
    Enum.any?(domains, fn {key, domain} ->
      case value_of(table, key) do
        {:ok, value} -> not accepts?(domain, value, table)
        :error -> false
      end
    end)
  end

  defp held(table, keys),
    do: for(key <- Enum.sort(keys), {:ok, value} <- [value_of(table, key)], do: {key, value})

  # A key's value; a table beneath it is not one.
  defp value_of(table, key) do
    case Map.fetch(table, key) do
      {:ok, %{}} -> :error
      found -> found
    end
  end

  defp accepts?({:exact, accepted}, value, _table), do: value in accepted

  defp accepts?({:folded, accepted}, value, _table) when is_binary(value),
    do: String.downcase(String.trim(value)) in accepted

  defp accepts?({:folded, _accepted}, _value, _table), do: false
  defp accepts?(:any, _value, _table), do: true

  defp accepts?({:each, domain}, values, table) when is_list(values),
    do: Enum.all?(values, &accepts?(domain, &1, table))

  defp accepts?({:each, _domain}, _value, _table), do: false

  defp accepts?({:by, key, default, domains}, value, table) do
    case Map.fetch(domains, Map.get(table, key, default)) do
      {:ok, domain} -> accepts?(domain, value, table)
      :error -> false
    end
  end

  @doc "Every key and table of a decoded settings file that `registry` does not hold."
  @spec unknown(map(), SettingsRegistry.t()) :: [entry()]
  def unknown(document, registry) when is_map(document) and is_map(registry),
    do: walk(document, [], registry)

  defp walk(table, path, registry) do
    Enum.flat_map(Enum.sort(table), fn
      {name, %{} = sub} -> sub_table(sub, path ++ [name], registry)
      {key, _value} -> if key?(registry, path, key), do: [], else: [{:key, path, key}]
    end)
  end

  defp sub_table(table, path, registry) do
    case kind(registry, path) do
      :any -> []
      :unknown -> [{:table, path}]
      :known -> walk(table, path, registry)
    end
  end

  # `:any` under a table its own reader owns, `:known` for a table the
  # registry holds or one on the way to it, `:unknown` for any other.
  defp kind(registry, path) do
    cond do
      Enum.any?(registry, fn {pattern, keys} -> keys == :any and prefix?(pattern, path) end) ->
        :any

      Enum.any?(registry, fn {pattern, _keys} -> prefix?(path, pattern) end) ->
        :known

      true ->
        :unknown
    end
  end

  defp key?(registry, path, key) do
    Enum.any?(registry, fn {pattern, keys} ->
      length(pattern) == length(path) and prefix?(pattern, path) and key in keys
    end)
  end

  # Whether `short` matches the start of `long`, `"*"` in either matching
  # any one name.
  defp prefix?(short, long) when length(short) <= length(long) do
    short
    |> Enum.zip(long)
    |> Enum.all?(fn {a, b} -> a == b or a == "*" or b == "*" end)
  end

  defp prefix?(_short, _long), do: false

  defp without({:key, path, key}, document), do: delete_at(document, path, key)

  defp without({:refuse, path, keys, pairs}, document),
    do: without({:values, path, keys, pairs, []}, document)

  defp without({:off, path, key, switch}, document),
    do: document |> delete_at(path, key) |> put_at(path, switch, false)

  defp without({:values, path, _keys, pairs, off}, document) do
    cleared = Enum.reduce(pairs, document, fn {key, _value}, acc -> delete_at(acc, path, key) end)
    Enum.reduce(off, cleared, fn {key, value}, acc -> put_at(acc, path, key, value) end)
  end

  defp without({:table, path}, document) do
    {parent, [name]} = Enum.split(path, -1)
    delete_at(document, parent, name)
  end

  defp delete_at(document, [], name), do: Map.delete(document, name)

  defp delete_at(document, [table | rest], name) do
    case document do
      %{^table => %{} = sub} -> Map.put(document, table, delete_at(sub, rest, name))
      _gone -> document
    end
  end

  defp put_at(document, [], key, value), do: Map.put(document, key, value)

  defp put_at(document, [table | rest], key, value) do
    case document do
      %{^table => %{} = sub} -> Map.put(document, table, put_at(sub, rest, key, value))
      _gone -> document
    end
  end

  @doc """
  The sentence the boot read logs for `file`, stamped `stamp`, from which
  `entries` were left out; nil for none.
  """
  @spec notice(String.t(), non_neg_integer(), [entry()]) :: String.t() | nil
  def notice(_file, _stamp, []), do: nil

  def notice(file, stamp, entries) when is_binary(file) and is_integer(stamp) do
    "#{file} was saved by a newer Fermix (settings generation #{stamp}; this one knows " <>
      "#{@generation}). It runs without these settings and keeps them in the file: " <>
      Enum.map_join(entries, ", ", &named/1) <> "."
  end

  defp named({:key, [], key}), do: key
  defp named({:key, path, key}), do: "[#{Enum.join(path, ".")}] #{key}"
  defp named({:table, path}), do: "[#{Enum.join(path, ".")}]"

  defp named({:refuse, path, [key], []}),
    do:
      "#{table_name(path)} #{key} (recorded by the newer Fermix, and not found in the file " <>
        "as this one reads it)"

  defp named({:refuse, path, keys, pairs}), do: named({:values, path, keys, pairs, []})

  defp named({:off, path, key, _switch}),
    do: "[#{Enum.join(path, ".")}] #{key} (the section is off until a Fermix that knows it)"

  defp named({:values, path, _keys, pairs, off}),
    do:
      "[#{Enum.join(path, ".")}] " <>
        Enum.map_join(pairs, ", ", fn {key, value} -> "#{key} = #{inspect(value)}" end) <>
        if(off == [], do: "", else: " (the section is off until a Fermix that knows them)")

  @doc """
  `rendered`, a settings file this build just rendered, `file` by name, with
  what a newer Fermix wrote into `previous`, the file it replaces (`old`,
  decoded), put back, verbatim: each key and table this build does not know
  in that file where `rendered` has none, and the keys each guard withheld,
  with the switches it turned off, where `rendered` writes them all as
  `baseline`, called only then, does (what this build renders for
  `previous` as it reads it), so nothing someone chose on this build is
  ever turned back. Stamped, as its first table, with
  the larger of this build's generation and the one `old` carried, and its
  record written (the moduledoc's "The record"). The guards are collected
  only for a newer file.
  """
  @spec carried(String.t(), String.t(), map(), (-> String.t()), String.t()) :: String.t()
  def carried(rendered, previous, old, baseline, file)
      when is_binary(rendered) and is_binary(previous) and is_map(old) and
             is_function(baseline, 0) and is_binary(file) do
    guards = if stamp(old) > @generation, do: SettingsRegistry.guards(file), else: %{}

    carried(
      rendered,
      previous,
      old,
      baseline,
      @generation,
      SettingsRegistry.tables(file),
      guards,
      SettingsRegistry.requires(file)
    )
  end

  @doc """
  `carried/5` for a build of `generation` that knows `registry`, `guards`
  and `requires`, one file's.
  """
  @spec carried(
          String.t(),
          String.t(),
          map(),
          (-> String.t()),
          pos_integer(),
          SettingsRegistry.t(),
          guards(),
          requires()
        ) :: String.t()
  def carried(
        rendered,
        previous,
        old,
        baseline,
        generation,
        registry,
        guards \\ %{},
        requires \\ %{}
      )
      when is_binary(rendered) and is_binary(previous) and is_map(old) and
             is_function(baseline, 0) and is_integer(generation) and is_map(registry) and
             is_map(guards) and is_map(requires) do
    entries = if stamp(old) > generation, do: withheld(old, registry, guards), else: []
    renders = {rendered, baseline(entries, baseline)}

    entries
    |> Enum.sort_by(&put_order/1)
    |> Enum.reduce(rendered, &put_back(&1, &2, previous, renders))
    |> stamp_first(stamp_for(old, generation))
    |> recorded(old, {generation, registry, requires}, chosen_off(entries, renders))
  end

  # The keys recorded off whose switch the save's render chose.
  defp chosen_off(entries, renders),
    do: for({:off, path, key, switch} <- entries, chosen?(renders, path, switch), do: {path, key})

  # What the render is for the file unchanged, read only for a withheld value.
  defp baseline(entries, baseline) do
    if Enum.any?(entries, &(elem(&1, 0) in [:values, :refuse, :off])), do: baseline.()
  end

  # Whether the save's render writes `key` of `path`'s table otherwise than
  # the render for the file unchanged does: someone chose it on this build.
  defp chosen?({rendered, base}, path, key) do
    table = Enum.join(path, ".")
    ConfigText.value(rendered, table, key) != ConfigText.value(base, table, key)
  end

  # `text` with its record: each key `requires` declares that the text holds
  # with a value the declaration names, and each entry `old`, a newer file,
  # recorded for a key this build does not know that the text still holds,
  # but those whose switch was chosen here (`chosen`).
  defp recorded(text, old, {generation, registry, requires}, chosen) do
    document = ConfigStore.decode(text)
    kept = if stamp(old) > generation, do: kept_record(old, document, registry, chosen), else: []

    case Enum.sort_by(
           Enum.uniq(declared(document, requires) ++ kept),
           &{&1["path"], &1["key"], &1}
         ) do
      [] -> text |> ConfigText.drop(@stamp_section, @record_key) |> elem(0)
      record -> ConfigText.put(text, @stamp_section, @record_key, record_raw(record))
    end
  end

  defp declared(document, requires) do
    for {pattern, keys} <- Enum.sort(requires),
        {path, table} <- tables_at(document, pattern, []),
        {key, {action, values}} <- Enum.sort(keys),
        {:ok, value} <- [value_of(table, key)],
        values == :any or value in values,
        do: record_fields(path, key, action)
  end

  defp kept_record(old, document, registry, chosen) do
    unknown = unknown(document, registry)

    for {path, key, _action, fields} <- record(old),
        {path, key} not in chosen,
        Enum.any?(unknown, &unknown_key?(&1, path, key)),
        {_path, table} <- tables_at(document, path, []),
        match?({:ok, _value}, value_of(table, key)),
        do: fields
  end

  defp unknown_key?({:key, path, key}, path, key), do: true
  defp unknown_key?({:table, table}, path, _key), do: inside?(path, table)
  defp unknown_key?(_entry, _path, _key), do: false

  defp record_fields(path, key, :refuse),
    do: %{"path" => path, "key" => key, "action" => "refuse"}

  defp record_fields(path, key, {:off, switch}),
    do: %{"path" => path, "key" => key, "action" => "off", "switch" => switch}

  # The record as one TOML array of inline tables on one line, each entry's
  # own fields first, then any a newer Fermix added, by name.
  defp record_raw(record), do: "[" <> Enum.map_join(record, ", ", &inline_table/1) <> "]"

  defp inline_table(fields) do
    {own, added} = Enum.split_with(fields, fn {name, _value} -> name in @record_fields end)

    own =
      Enum.sort_by(own, fn {name, _value} -> Enum.find_index(@record_fields, &(&1 == name)) end)

    "{" <>
      Enum.map_join(own ++ Enum.sort(added), ", ", fn {name, value} ->
        "#{field_name(name)} = #{toml(value)}"
      end) <> "}"
  end

  # A table's TOML name, each segment a dot or a space would misread quoted.
  defp table_name(path), do: "[" <> Enum.map_join(path, ".", &field_name/1) <> "]"

  defp field_name(name) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, name), do: name, else: Jason.encode!(name)
  end

  defp toml(value) when is_binary(value), do: Jason.encode!(value)
  defp toml(value) when is_boolean(value) or is_integer(value), do: to_string(value)
  defp toml(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp toml(value) when is_list(value), do: "[" <> Enum.map_join(value, ", ", &toml/1) <> "]"
  defp toml(value) when is_map(value), do: inline_table(value)

  # A table first, whole, so a key put back into it later finds it there.
  defp put_order({:table, _path}), do: 0
  defp put_order({:key, _path, _key}), do: 1
  defp put_order(_values), do: 2

  @doc """
  `text`, a settings file `file` by name that a writer changed in place,
  stamped with the larger of this build's generation and the one `old`, the
  file as it was read, carried: a key the writer adds is then never read as
  a typo by an older build, and a newer file keeps its own stamp. In place,
  as the writer's own change (`ConfigText.put/4`), every other line kept,
  and its record written as `carried/5` writes it.
  """
  @spec stamped(String.t(), map(), String.t()) :: String.t()
  def stamped(text, old, file) when is_binary(text) and is_map(old) and is_binary(file),
    do:
      stamped(
        text,
        old,
        @generation,
        SettingsRegistry.tables(file),
        SettingsRegistry.requires(file)
      )

  @doc "`stamped/3` for a build of `generation` that knows `registry` and `requires`."
  @spec stamped(String.t(), map(), pos_integer(), SettingsRegistry.t(), requires()) ::
          String.t()
  def stamped(text, old, generation, registry, requires)
      when is_binary(text) and is_map(old) and is_integer(generation) and is_map(registry) and
             is_map(requires) do
    text
    |> ConfigText.put(@stamp_section, @stamp_key, stamp_for(old, generation))
    |> recorded(old, {generation, registry, requires}, [])
  end

  defp stamp_for(old, generation), do: Integer.to_string(max(generation, stamp(old)))

  # A rendered file gets the stamp as its first table, after its header
  # comments and any root key, where a reader of the file sees it first; one
  # a newer key put back already opened takes it in place.
  defp stamp_first(text, stamp) do
    lines = String.split(text, "\n")
    first = Enum.find_index(lines, &String.starts_with?(String.trim_leading(&1), "["))

    if first == nil or ConfigText.tables(text, @stamp_section) != [],
      do: ConfigText.put(text, @stamp_section, @stamp_key, stamp),
      else: lines |> List.insert_at(first, stamp_block(stamp)) |> Enum.join("\n")
  end

  defp stamp_block(stamp), do: "[#{@stamp_section}]\n#{@stamp_key} = #{stamp}\n"

  defp put_back({:key, [], key}, text, previous, _renders) do
    case {ConfigText.value(text, "", key), ConfigText.value(previous, "", key)} do
      {:absent, {:ok, raw}} -> "#{key} = #{raw}\n" <> text
      _kept -> text
    end
  end

  defp put_back({:key, path, key}, text, previous, _renders) do
    table = Enum.join(path, ".")

    case {ConfigText.value(text, table, key), ConfigText.value(previous, table, key)} do
      {:absent, {:ok, raw}} -> ConfigText.put(text, table, key, raw)
      _kept -> text
    end
  end

  # A guard's keys and the switches it turned off, all together, as
  # `previous` holds them (one it does not is left out), unless the save's
  # render writes one of them otherwise than `base` does: someone chose it on
  # this build. The render as the save made it, not `text`, where a guard
  # before this one may have put back a switch they share.
  defp put_back({:values, path, keys, _pairs, off}, text, previous, renders) do
    table = Enum.join(path, ".")
    keys = keys ++ for {key, _value} <- off, do: key

    if Enum.any?(keys, &chosen?(renders, path, &1)),
      do: text,
      else: Enum.reduce(keys, text, &restored(&2, table, &1, previous))
  end

  # A key recorded off always, as this build does not know it, and its
  # switch as `previous` holds it unless the save's render chose it.
  defp put_back({:off, path, key, switch}, text, previous, renders) do
    text = put_back({:key, path, key}, text, previous, renders)

    if chosen?(renders, path, switch),
      do: text,
      else: restored(text, Enum.join(path, "."), switch, previous)
  end

  defp put_back({:refuse, path, keys, pairs}, text, previous, renders),
    do: put_back({:values, path, keys, pairs, []}, text, previous, renders)

  defp put_back({:table, path}, text, previous, _renders) do
    table = Enum.join(path, ".")

    case ConfigText.tables(text, table) do
      [] -> appended(text, ConfigText.tables(previous, table))
      _rendered -> text
    end
  end

  defp restored(text, table, key, previous) do
    case ConfigText.value(previous, table, key) do
      {:ok, raw} -> ConfigText.put(text, table, key, raw)
      :absent -> text |> ConfigText.drop(table, key) |> elem(0)
    end
  end

  defp appended(text, blocks),
    do: Enum.join([String.trim_trailing(text) | Enum.map(blocks, &String.trim/1)], "\n\n") <> "\n"
end
