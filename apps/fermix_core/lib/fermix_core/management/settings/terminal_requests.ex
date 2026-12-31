defmodule FermixCore.Management.Settings.TerminalRequests do
  @moduledoc """
  The row of `harness_machine` that turns the requests of a Claude Code session in
  a terminal on and off (M61, D8 and D10), beside the coding approval that
  `Settings.CodingMachine` publishes.

  `Coding.Executor.ClaudeTerminalSwitch` owns the setting and is the only writer of
  it: the row says what that process holds, and a save asks it for the turn. A draw
  never waits for Claude Code. It lets the switch look again once in a while, and
  the next draw says what that look found.

  The footer says what the switch does, or, where it went off by itself or does not
  work, why: a sentence for each reason the switch can tell, what to do about it,
  and Claude Code's own words where it gave some.

  The switch changes the Claude Code of one computer and is set on that computer
  (D10): a linked computer's app is shown the row read-only, and instead of what to
  do there is told where to change it.

  `fermix settings` prints the first 200 characters of a footer. So Claude Code's
  words, as long as they are, come last, and what is before them fits.
  """

  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Management.Settings.Row

  @key :claude_terminal_requests
  @label "Show Claude Code's terminal requests in Fermix"
  # What a save waits for the turn, which may take minutes: inside the ten seconds
  # an app waits for its answer. Past it the turn goes on, and the answer says so.
  @save_ms 7_000

  @more "The terminal still asks as before, and the first answer counts. " <>
          "Turning this off removes the plugin. Codex in a terminal is not covered."
  @turning_on "Fermix is turning this on. It can take a few minutes."
  @turning_off "Fermix is turning this off. It can take a few minutes."
  @busy "Fermix is still working on the last change here. Try again in a moment."
  @unanswered "Fermix could not check this just now. Try again in a moment."
  @alone "Change one of these two settings at a time."
  @not_working "This is on but does not work."
  @not_on "This could not be turned on."
  @not_off "This could not be turned off."
  @its_words "Claude Code said:"
  @log "Fermix's log says why."

  # The machine the row is about, from where it is read: "this Mac" or "that Mac".
  @typep place :: {machine :: String.t(), here :: String.t()}

  # What there is to say of how it stands, what is done about it on that machine, and
  # Claude Code's own words.
  @typep saying :: {String.t(), advice :: String.t() | nil, words :: String.t() | nil}

  @doc "The setting it is, by which a save names it."
  @spec key() :: atom()
  def key, do: @key

  @doc """
  The row, on the machine named (`"Mac"`, `"computer"` or `"server"`). `:actor` is
  who asks (`{:desktop, device_id}` for a linked computer), and `:look?` whether this
  is a draw, which lets the switch look. `:terminal_requests` stands in for what the
  switch says, for a test.
  """
  @spec row(String.t(), keyword()) :: Row.t()
  def row(machine, opts) when is_binary(machine) and is_list(opts) do
    linked? = match?({:desktop, _device}, opts[:actor])
    place = place(machine, linked?)
    shown = Keyword.get_lazy(opts, :terminal_requests, fn -> ask(opts[:look?] == true) end)

    Row.new(Atom.to_string(@key), :toggle, @label,
      footer: footer(said(shown, place), linked?, place),
      info: about(place) <> " " <> @more,
      value: match?(%{on?: true}, shown),
      read_only: linked?,
      restart: Row.restart?([:harness, @key])
    )
  end

  defp ask(true), do: ClaudeTerminalSwitch.glance()
  defp ask(false), do: ClaudeTerminalSwitch.shown()

  defp place(machine, true), do: {machine, "that " <> machine}
  defp place(machine, false), do: {machine, "this " <> machine}

  defp footer(nil, true, place), do: where(place)
  defp footer(nil, false, place), do: about(place)
  defp footer({text, _advice, words}, true, place), do: joined({text, where(place), words})
  defp footer(saying, false, _place), do: joined(saying)

  defp joined({text, advice, words}) do
    [text, advice, words && @its_words <> " " <> words]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @doc """
  Turns it on or off. Answers what there is to say of it once the switch is done, or
  that it goes on, where it takes longer than an app waits. `:save_ms` is another
  limit, for the setup page, which has none of an app's. `:terminal_requests_switch`
  stands in for `ClaudeTerminalSwitch.turn_within/2`, for a test.
  """
  @spec save(boolean(), String.t(), keyword()) ::
          {:ok, {:said, [String.t()]}}
          | {:error,
             {:invalid_value, String.t()}
             | {:external_change, [String.t()]}
             | {:config_unreadable, String.t()}}
  def save(on?, machine, opts) when is_boolean(on?) and is_binary(machine) and is_list(opts) do
    place = place(machine, false)
    turn = if on?, do: :turn_on, else: :turn_off
    switch = Keyword.get(opts, :terminal_requests_switch, &ClaudeTerminalSwitch.turn_within/2)

    case switch.(turn, Keyword.get(opts, :save_ms, @save_ms)) do
      %{} = shown ->
        {:ok, {:said, shown |> said(place) |> List.wrap() |> Enum.map(&joined/1)}}

      {:error, {:not_saved, {:external_change, _} = changed}} ->
        {:error, changed}

      {:error, {:not_saved, {:config_unreadable, _} = unread}} ->
        {:error, unread}

      {:error, {:not_read, _} = unread} ->
        {:error, {:config_unreadable, joined(why(unread, place))}}

      {:error, reason} ->
        {:error, {:invalid_value, joined(why(reason, place))}}
    end
  end

  @doc "What a save that names this and the approval beside it is refused with."
  @spec alone_sentence() :: String.t()
  def alone_sentence, do: @alone

  @doc "Every sentence the row and a save of it say on one machine, for the copy rules."
  @spec sentences(String.t()) :: [String.t()]
  def sentences(machine) when is_binary(machine) do
    fixed = [@label, @more, @alone, @not_working, @not_on, @not_off, @its_words]

    both =
      for linked? <- [true, false],
          place = place(machine, linked?),
          {text, advice, nil} <- [{about(place), nil, nil} | sayings(place)],
          sentence <- [text, advice],
          sentence != nil,
          do: sentence

    Enum.uniq(fixed ++ both)
  end

  @doc "Where the row is changed, as an app on another computer is told."
  @spec where_sentence(String.t()) :: String.t()
  def where_sentence(machine) when is_binary(machine), do: where(place(machine, true))

  # Backticked, as what is typed there.
  defp where({"Mac", there}), do: "Change this on #{there}, in its Fermix app or setup page."

  defp where({"server", there}),
    do: "Change this on #{there}, on its setup page or with `fermix settings`."

  defp where({_computer, there}),
    do: "Change this on #{there}, in its Fermix app, setup page or `fermix settings`."

  defp about({_machine, here}) do
    "When Claude Code asks for approval in a terminal on #{here}, your Fermix apps show " <>
      "the request too, and you can answer it there. Fermix installs a plugin in " <>
      "Claude Code for this."
  end

  # --- how it stands ----------------------------------------------------------------

  @spec said(ClaudeTerminalSwitch.shown() | {:error, term()}, place()) :: saying() | nil
  defp said({:error, _unanswered}, place), do: why(:no_answer, place)
  defp said(%{state: {:busy, :turning_on}}, _place), do: {@turning_on, nil, nil}
  defp said(%{state: {:busy, :turning_off}}, _place), do: {@turning_off, nil, nil}

  # Whether it is on is what the file would say.
  defp said(%{state: {:not_working, {:not_read, _} = reason}}, place), do: why(reason, place)

  defp said(%{state: {:not_working, reason}, on?: true}, place),
    do: led(@not_working, why(reason, place))

  defp said(%{state: {:not_working, reason}}, place), do: why(reason, place)
  defp said(%{failed: {:turn_on, reason}}, place), do: led(@not_on, why(reason, place))
  defp said(%{failed: {:turn_off, reason}}, place), do: led(@not_off, why(reason, place))
  defp said(%{state: {:off, note}}, place), do: noted(note, place)
  defp said(%{state: {:waiting, :cli_unavailable}}, place), do: waits(place)
  defp said(%{}, _place), do: nil

  defp led(first, {text, advice, words}), do: {first <> " " <> text, advice, words}

  defp waits(place) do
    {text, nil, nil} = why(:cli_unavailable, place)
    {text, "This works once Fermix finds it.", nil}
  end

  @spec noted(ClaudeTerminalSwitch.note(), place()) :: saying()
  defp noted({:gone, :disabled}, _place) do
    {"This went off because the plugin was turned off in Claude Code.",
     "Turn this on to use it again.", nil}
  end

  defp noted({:gone, :absent}, _place) do
    {"This went off because the plugin was removed from Claude Code.",
     "Turn this on to install it again.", nil}
  end

  defp noted({:gone, :elsewhere}, {_machine, here}) do
    {"This went off because another Fermix home on #{here} took the plugin over.",
     "Turn this on to take it back.", nil}
  end

  defp noted({:taken, :elsewhere}, {_machine, here}) do
    {"This is off because another Fermix home on #{here} has the plugin.",
     "Turn this on to take it over.", nil}
  end

  defp noted({:given_up, reason}, place), do: led(@not_on, why(reason, place))
  defp noted({:left, {:command_failed, %{words: words}}}, _place), do: left(words)
  defp noted({:left, _why}, _place), do: left(nil)

  defp left(words) do
    {"This is off, but the plugin is still in Claude Code, where it does nothing.",
     "Turning this on and off again tries to remove it.", words}
  end

  # --- why --------------------------------------------------------------------------

  @spec why(ClaudeTerminalSwitch.reason() | :busy | :not_running | :no_answer, place()) ::
          saying()
  defp why(:busy, _place), do: {@busy, nil, nil}

  defp why(unasked, _place) when unasked in [:not_running, :no_answer],
    do: {@unanswered, nil, nil}

  defp why(:cli_unavailable, {_machine, here}),
    do: {"Claude Code is not installed on #{here}, or Fermix cannot find it.", nil, nil}

  defp why({:command_failed, %{words: words}}, place), do: {command(place), nil, words}
  defp why({:timed_out, _command}, place), do: {command(place), nil, nil}
  defp why({:unreadable_answer, _command}, place), do: {command(place), nil, nil}

  defp why({:plugin, %{words: words}}, {_machine, here}),
    do: {"The plugin does not work in Claude Code on #{here}.", nil, words}

  defp why({:curl_unavailable, _path}, {machine, here}) do
    {"The program curl is missing on #{here}, and the plugin needs it.",
     on_linux(machine, "Install the package curl, then turn this on."), nil}
  end

  defp why({:curl_failed, _path, _reason}, {_machine, here}),
    do: {"The program curl does not run on #{here}, and the plugin needs it.", nil, nil}

  defp why({:curl_without_unix_sockets, _path}, {machine, here}) do
    {"The program curl on #{here} cannot call a socket file, which the plugin needs.",
     on_linux(machine, "Install your system's own package curl, then turn this on."), nil}
  end

  defp why({:path_too_long, _bytes, _limit}, {_machine, here}) do
    {"The path of Fermix's home folder on #{here} is too long for a socket file.", nil, nil}
  end

  defp why({:door, {:path_too_long, _, _} = reason}, place), do: why(reason, place)

  defp why({:door, _reason}, {_machine, here}),
    do: {"Fermix cannot open the socket file that the plugin calls on #{here}.", @log, nil}

  defp why({:unquotable_path, _path}, {_machine, here}) do
    {"The path of Fermix's home folder on #{here} has a character the plugin cannot use.", nil,
     nil}
  end

  defp why({:file, _path, _reason}, {_machine, here}),
    do: {"Fermix could not write the plugin's files on #{here}.", @log, nil}

  defp why({:not_read, _reason}, {_machine, here}) do
    {"Fermix cannot read or understand machine.toml, its settings file for #{here}.", nil, nil}
  end

  defp why({:not_saved, {:external_change, _sections}}, _place),
    do: {"The settings file changed outside Fermix.", "Reload the settings first.", nil}

  defp why({:not_saved, {:config_unreadable, _} = why}, place), do: why({:not_read, why}, place)

  defp why({:not_saved, _reason}, {_machine, here}),
    do: {"Fermix could not save its settings file on #{here}.", @log, nil}

  defp why(:timed_out, _place), do: {"It took too long, so Fermix stopped it.", nil, nil}
  defp why({:stopped, _reason}, _place), do: {"It stopped before it was done.", @log, nil}
  # What starting Claude Code or its worker can fail with has no list.
  defp why(_reason, {_machine, here}), do: {"Something went wrong on #{here}.", @log, nil}

  defp command({_machine, here}),
    do: "Claude Code's plugin command does not work on #{here}."

  defp on_linux("Mac", _advice), do: nil
  defp on_linux(_linux, advice), do: advice

  # --- for the copy rules -----------------------------------------------------------

  # Every saying there is, without words of Claude Code's.
  defp sayings(place) do
    turning = for turn <- [:turning_on, :turning_off], do: said(%{state: {:busy, turn}}, place)
    gone = for how <- [:disabled, :absent, :elsewhere], do: noted({:gone, how}, place)
    off = gone ++ [noted({:taken, :elsewhere}, place), left(nil)]
    turning ++ off ++ [waits(place)] ++ Enum.map(reasons(), &why(&1, place))
  end

  defp reasons do
    curl = "curl"

    [
      :busy,
      :no_answer,
      :cli_unavailable,
      {:timed_out, "list"},
      {:plugin, %{words: nil}},
      {:curl_unavailable, curl},
      {:curl_failed, curl, :eacces},
      {:curl_without_unix_sockets, curl},
      {:path_too_long, 120, 103},
      {:door, :eacces},
      {:unquotable_path, curl},
      {:file, curl, :eacces},
      {:not_read, :eacces},
      {:not_saved, {:external_change, []}},
      {:not_saved, :eacces},
      :timed_out,
      {:stopped, :killed},
      :other
    ]
  end
end
