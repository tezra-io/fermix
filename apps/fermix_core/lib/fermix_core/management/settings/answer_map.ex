defmodule FermixCore.Management.Settings.AnswerMap do
  @moduledoc """
  The one place a descriptor row key becomes a write (M34 native setup §7.7).

  `settings.get` and `settings.apply` speak two vocabularies: rows are a
  projection of the configuration snapshot, and writes go through a finite
  answer vocabulary. Without one owner for the translation a pane can render a
  control whose save always answers `invalid_params`, which is the failure the
  round-trip gate exists to catch.

  The translation is driven by the **published row**, never by a second table:
  the row carries its kind and its read-only mark, so a row that cannot be
  written is refused here rather than silently dropped, and a row added to a
  section is writable the moment it is published.
  """

  alias FermixCore.Management.Settings.Row
  alias FermixCore.Providers.Descriptor

  @providers_prefix "providers."
  # The widest list the published parameter ceiling leaves room for, and the
  # same bound the schema declares on a list value.
  @max_list_items 200
  @meetings_prefix "meetings_"
  @browser_prefix "browser_"

  # The one writer that takes positional arguments rather than an answer list,
  # so its three keys are named here rather than resolved from the row key.
  @sandbox_answers %{
    "sandbox_mode" => :sandbox_mode,
    "sandbox_profile" => :sandbox_profile,
    "sandbox_env_allow" => :sandbox_env_allow
  }

  # The two rows that are prose. An announcement and a communication style are
  # sentences, and a pasted multi-line one is kept as written: the settings file
  # escapes it. Every other text value names something (an ID, a name, an
  # address, a model, a time zone, an app, a variable) and is taken as its one
  # trimmed line, so the line break a paste carries at the end still saves, and
  # a control character left inside is refused here, under the control that
  # sent it, rather than landing and failing somewhere later (MGMT-1).
  @prose_keys ~w(meetings_announce_message communication_style)

  @cues_prefix "cues_"
  @snapshots_prefix "snapshots_"
  @computer_prefix "computer_"
  @phone_calls_prefix "phone_calls_"

  @type writer ::
          :wizard
          | :sandbox
          | :meetings
          | :browser
          | :cues
          | :snapshots
          | :computer
          | :phone_calls
          | :coding_machine
  @type answer :: {atom(), term()}

  @doc """
  Which writer owns a section.

  One writer per section, never a mix: a write that split across two tails
  would land half of an operator's change under one external-change gate and
  half under the other.
  """
  @spec writer(String.t()) :: writer()
  def writer("sandbox"), do: :sandbox
  def writer("meetings"), do: :meetings
  def writer("browser"), do: :browser
  def writer("cues"), do: :cues
  def writer("snapshots"), do: :snapshots
  def writer("computer"), do: :computer
  def writer("phone_calls"), do: :phone_calls
  def writer("harness_machine"), do: :coding_machine
  def writer(section) when is_binary(section), do: :wizard

  @doc """
  Answers this section always carries, whatever the operator changed.

  A provider section names which provider is being edited, because the model
  and effort keys are shared across providers and target whichever one the
  answer set names.
  """
  @spec context(String.t()) :: [answer()]
  def context(@providers_prefix <> id), do: [edit_provider: String.to_existing_atom(id)]
  def context(section) when is_binary(section), do: []

  @doc """
  Translates one published row and its new value into an answer.

  Refuses a secret row (secrets cross the socket in exactly one method), a
  read-only row, a value whose type does not match the row's kind, and a
  control character inside a text value that is not prose.
  """
  @spec answer(String.t(), Row.t(), term()) :: {:ok, answer()} | {:error, String.t()}
  def answer(section, row, value) when is_binary(section) and is_map(row) do
    with :ok <- writable(row),
         {:ok, coerced} <- coerce(row, value) do
      {:ok, {answer_key(section, row["key"]), coerced}}
    end
  end

  defp writable(%{"kind" => "secret"}),
    do: {:error, "This is a secret. Store it with secret.set instead."}

  defp writable(%{"read_only" => true}),
    do: {:error, "This setting is shown here and changed elsewhere."}

  defp writable(_row), do: :ok

  # `null` has no meaning for any key this slice publishes: every clearable row
  # already has a blank spelling of its own (an empty string, or the blank
  # option a choice row publishes). Accepting null by translating it into that
  # blank would be a second spelling for one act.
  defp coerce(_row, nil), do: {:error, "This setting cannot be cleared."}

  defp coerce(%{"kind" => "toggle"}, value) when is_boolean(value), do: {:ok, value}
  defp coerce(%{"kind" => "number"}, value) when is_number(value), do: {:ok, value}

  defp coerce(%{"kind" => "text"} = row, value) when is_binary(value), do: text_value(row, value)

  # A choice row's `options` are its value space unless it declares them
  # suggestions. Accepting any string for every choice row is what let an
  # off-list word reach `String.to_existing_atom/1` in the sandbox writer and
  # come back as "errors were found at the given arguments: * 1st argument: not
  # an already existing atom", published verbatim as the refusal under the
  # control the operator had just used — and an off-list word that happened to
  # be an existing atom reached a guard instead and surfaced as
  # `internal_error`.
  defp coerce(%{"kind" => "choice", "suggestions" => true} = row, value) when is_binary(value),
    do: text_value(row, value)

  # A disabled option is published so a pane can say why it cannot be chosen,
  # and refused here in that same sentence: a client that draws every option as
  # choosable still cannot write one the daemon has ruled out.
  defp coerce(%{"kind" => "choice"} = row, value) when is_binary(value) do
    case Enum.find(Map.get(row, "options", []), &(&1["value"] == value)) do
      %{"disabled" => true, "hint" => hint} -> {:error, hint}
      %{} -> {:ok, value}
      nil -> {:error, "This setting takes one of its published values."}
    end
  end

  # Bounded, and refused above the bound rather than truncated: a request that
  # carried more than this would approach the published parameter ceiling and
  # land as a bare "parameters are invalid" with nothing naming the field.
  defp coerce(%{"kind" => "list"}, value) when is_list(value) and length(value) > @max_list_items,
    do: {:error, "This setting takes at most #{@max_list_items} values."}

  defp coerce(%{"kind" => "list"} = row, value) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      list_values(row, value)
    else
      {:error, "This setting takes a list of text values."}
    end
  end

  defp coerce(%{"kind" => kind}, _value), do: {:error, "This setting takes #{expected(kind)}."}

  defp text_value(%{"key" => key}, value) when key in @prose_keys, do: {:ok, value}

  defp text_value(_row, value) do
    line = String.trim(value)

    if String.match?(line, ~r/[\x00-\x1F\x7F]/),
      do: {:error, "This setting takes a single line of text."},
      else: {:ok, line}
  end

  defp list_values(row, values) do
    lines = Enum.map(values, &text_value(row, &1))

    case Enum.find(lines, &match?({:error, _sentence}, &1)) do
      nil -> {:ok, Enum.map(lines, fn {:ok, line} -> line end)}
      refusal -> refusal
    end
  end

  defp expected("toggle"), do: "true or false"
  defp expected("number"), do: "a number"
  defp expected("choice"), do: "one of its published values"
  defp expected("text"), do: "text"
  defp expected("list"), do: "a list of text values"

  # A provider's auth mode is per provider on the write side and one row on the
  # read side, because a section already names its provider. Every other row key
  # is its own answer key, which is what makes the round trip a fact.
  defp answer_key(@providers_prefix <> id, "auth_mode") do
    descriptor = Descriptor.fetch!(String.to_existing_atom(id))
    :"#{descriptor.id}_auth_mode"
  end

  defp answer_key("meetings", @meetings_prefix <> key), do: String.to_existing_atom(key)
  defp answer_key("browser", @browser_prefix <> key), do: String.to_existing_atom(key)
  defp answer_key("cues", @cues_prefix <> key), do: String.to_existing_atom(key)
  defp answer_key("snapshots", @snapshots_prefix <> key), do: String.to_existing_atom(key)
  defp answer_key("computer", @computer_prefix <> key), do: String.to_existing_atom(key)

  defp answer_key("phone_calls", @phone_calls_prefix <> key),
    do: String.to_existing_atom(key)

  defp answer_key("sandbox", key), do: Map.fetch!(@sandbox_answers, key)
  defp answer_key(_section, key), do: String.to_existing_atom(key)
end
