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
  does not know: `SettingsRegistry.values/1`), and the engine runs on what it
  knows. The boot read names what it left, once, at warning (`notice/3`,
  `ConfigStore.say_retired_settings/0`).

  **Saving.** What a newer Fermix wrote stays in the file: a save renders the
  file from what this build knows, and `carried/4` puts back, verbatim, each
  key and table of the file it replaces that this build does not know, where
  the render has none. A rollback followed by an upgrade back loses nothing.

  **Raising it.** By one, in the change that adds or removes a key or table
  of the registry, or a value one of its guards accepts;
  `settings_generation_test.exs` fails until it is raised and its copy of the
  registry is written again.
  """

  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Setup.SettingsRegistry

  # 1: the first floor-aware release. 2: Code (M61) adds `code_briefs` to
  # `[fermix_core.harness]` and `coding` to `[fermix_core.computer]`.
  @generation 2
  @stamp_table ["fermix_core", "settings"]
  @stamp_section Enum.join(@stamp_table, ".")
  @stamp_key "generation"

  @type entry ::
          {:key, [String.t()], String.t()}
          | {:table, [String.t()]}
          | {:value, [String.t()], String.t(), term()}
  @typedoc """
  The values one key's guard accepts: as written, or `:folded`, trimmed and
  lowercased first.
  """
  @type domain :: {:exact | :folded, [String.t()]}
  @type values :: %{[String.t()] => %{String.t() => domain()}}

  @doc "This build's settings generation."
  @spec generation() :: pos_integer()
  def generation, do: @generation

  @doc "The table the stamp is written in, with its one key (`Setup.SettingsRegistry`)."
  @spec stamp_table() :: {String.t(), [String.t(), ...]}
  def stamp_table, do: {@stamp_section, [@stamp_key]}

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
  newer file.
  """
  @spec known(map(), String.t()) :: {map(), [entry()]}
  def known(document, file) when is_map(document) and is_binary(file) do
    if stamp(document) > @generation,
      do:
        known(
          document,
          @generation,
          SettingsRegistry.tables(file),
          SettingsRegistry.values(file)
        ),
      else: {document, []}
  end

  @doc """
  `known/2` for a build of `generation` that knows `registry` and `values`,
  one file's: the keys and tables it does not know, then the values its
  guards refuse.
  """
  @spec known(map(), pos_integer(), SettingsRegistry.t(), values()) :: {map(), [entry()]}
  def known(document, generation, registry, values \\ %{})
      when is_map(document) and is_integer(generation) and is_map(registry) and is_map(values) do
    if stamp(document) > generation do
      entries = unknown(document, registry)
      document = Enum.reduce(entries, document, &without/2)
      refused = refused(document, values)
      {Enum.reduce(refused, document, &without/2), entries ++ refused}
    else
      {document, []}
    end
  end

  @doc "Every value of a decoded settings file that its guard in `values` refuses."
  @spec refused(map(), values()) :: [entry()]
  def refused(document, values) when is_map(document) and is_map(values) do
    for {path, domains} <- Enum.sort(values),
        {key, domain} <- Enum.sort(domains),
        {:ok, value} <- [fetch_value(document, path, key)],
        not accepts?(domain, value),
        do: {:value, path, key, value}
  end

  defp fetch_value(table, [], key) when is_map(table), do: Map.fetch(table, key)

  defp fetch_value(table, [name | rest], key) when is_map(table),
    do: fetch_value(Map.get(table, name), rest, key)

  defp fetch_value(_not_a_table, _path, _key), do: :error

  defp accepts?({:exact, accepted}, value), do: value in accepted

  defp accepts?({:folded, accepted}, value) when is_binary(value),
    do: String.downcase(String.trim(value)) in accepted

  defp accepts?({:folded, _accepted}, _value), do: false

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
  defp without({:value, path, key, _value}, document), do: delete_at(document, path, key)

  defp without({:table, path}, document) do
    {parent, [name]} = Enum.split(path, -1)
    delete_at(document, parent, name)
  end

  # `update_in/3` takes no empty path, and a root key or table has one.
  defp delete_at(document, [], name), do: Map.delete(document, name)
  defp delete_at(document, path, name), do: update_in(document, path, &Map.delete(&1, name))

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
  defp named({:value, path, key, value}), do: named({:key, path, key}) <> " = #{inspect(value)}"

  @doc """
  `rendered`, a settings file this build just rendered, `file` by name, with
  what a newer Fermix wrote into `previous`, the file it replaces (`old`,
  decoded), put back: each key and table this build does not know in that
  file, verbatim, where `rendered` has none, so nothing this build renders is
  ever turned back. Stamped, as its first table, with the larger of this
  build's generation and the one `old` carried. The registry is collected
  only for a newer file.
  """
  @spec carried(String.t(), String.t(), map(), String.t()) :: String.t()
  def carried(rendered, previous, old, file)
      when is_binary(rendered) and is_binary(previous) and is_map(old) and is_binary(file) do
    if stamp(old) > @generation,
      do:
        carried(
          rendered,
          previous,
          old,
          @generation,
          SettingsRegistry.tables(file),
          SettingsRegistry.values(file)
        ),
      else: stamp_first(rendered, stamp_for(old, @generation))
  end

  @doc """
  `carried/4` for a build of `generation` that knows `registry` and
  `values`, one file's: a value its guards refuse is put back as a key it
  does not know is.
  """
  @spec carried(String.t(), String.t(), map(), pos_integer(), SettingsRegistry.t(), values()) ::
          String.t()
  def carried(rendered, previous, old, generation, registry, values \\ %{})
      when is_binary(rendered) and is_binary(previous) and is_map(old) and
             is_integer(generation) and is_map(registry) and is_map(values) do
    entries =
      if stamp(old) > generation, do: unknown(old, registry) ++ refused(old, values), else: []

    entries
    |> Enum.reduce(rendered, &put_back(&1, &2, previous))
    |> stamp_first(stamp_for(old, generation))
  end

  @doc """
  `text`, a settings file a writer changed in place, stamped with the larger
  of this build's generation and the one `old`, the file as it was read,
  carried: a key the writer adds is then never read as a typo by an older
  build, and a newer file keeps its own stamp. In place, as the writer's own
  change (`ConfigText.put/4`), every other line kept.
  """
  @spec stamped(String.t(), map(), pos_integer()) :: String.t()
  def stamped(text, old, generation \\ @generation)
      when is_binary(text) and is_map(old) and is_integer(generation),
      do: ConfigText.put(text, @stamp_section, @stamp_key, stamp_for(old, generation))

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

  defp put_back({:key, [], key}, text, previous) do
    case {ConfigText.value(text, "", key), ConfigText.value(previous, "", key)} do
      {:absent, {:ok, raw}} -> "#{key} = #{raw}\n" <> text
      _kept -> text
    end
  end

  defp put_back({:key, path, key}, text, previous) do
    table = Enum.join(path, ".")

    case {ConfigText.value(text, table, key), ConfigText.value(previous, table, key)} do
      {:absent, {:ok, raw}} -> ConfigText.put(text, table, key, raw)
      _kept -> text
    end
  end

  defp put_back({:value, path, key, _value}, text, previous),
    do: put_back({:key, path, key}, text, previous)

  defp put_back({:table, path}, text, previous) do
    table = Enum.join(path, ".")

    case ConfigText.tables(text, table) do
      [] -> appended(text, ConfigText.tables(previous, table))
      _rendered -> text
    end
  end

  defp appended(text, blocks),
    do: Enum.join([String.trim_trailing(text) | Enum.map(blocks, &String.trim/1)], "\n\n") <> "\n"
end
