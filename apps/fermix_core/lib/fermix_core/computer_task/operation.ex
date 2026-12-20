defmodule FermixCore.ComputerTask.Operation do
  @moduledoc """
  The two operations window control performs (M119 decision 2), each with
  everything that belongs to it in one row: the roles it may act on, its two
  states, the short fixed table of words that name each state, the state a
  listed control reads in, and the protocol 12 verb that sets it.

  - `:toggle` turns a `checkbox` on or off. Switches, radio groups and account
    permissions are outside the first release.
  - `:disclosure` opens or closes a `disclosure` or a `row`.

  Both states of each can be read back and undone, which is why these two are
  the whole of the first release.

  A state word is one lowercase word, and it means what the operation of the
  control it binds to says: "show" turns a checkbox on and opens a row. "Turn"
  and "switch" name no state on their own; they are joining words of the
  matcher (`ComputerTask.Matcher`), so "turn on Grid" and "turn Grid on" are
  both a joining word and the state word "on". How a state word finds its
  control is the matcher's rule, not this table's.
  """

  @type kind :: :toggle | :disclosure
  @type state :: :on | :off | :expanded | :collapsed

  @operations %{
    toggle: %{
      roles: ["checkbox"],
      states: [:on, :off],
      words: %{on: ~w(on enable tick show), off: ~w(off disable untick uncheck hide)}
    },
    disclosure: %{
      roles: ["disclosure", "row"],
      states: [:expanded, :collapsed],
      words: %{expanded: ~w(expand open show), collapsed: ~w(collapse close hide)}
    }
  }

  @kinds [:toggle, :disclosure]
  @states [:on, :off, :expanded, :collapsed]

  @doc "Every operation, in the order the design's table lists them."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The normalised roles (compux `PROTOCOL.md` §6.1) the operation may act on."
  @spec roles(kind()) :: [String.t()]
  def roles(kind) when kind in @kinds, do: @operations[kind].roles

  @doc "The operation's two states, the one a control is set to first."
  @spec states(kind()) :: [state()]
  def states(kind) when kind in @kinds, do: @operations[kind].states

  @doc "Every word that names one of the operation's states."
  @spec state_words(kind()) :: [String.t()]
  def state_words(kind) when kind in @kinds,
    do: Enum.flat_map(states(kind), &@operations[kind].words[&1])

  @doc "Every word that names a state of any operation, each once."
  @spec state_words() :: [String.t()]
  def state_words, do: @kinds |> Enum.flat_map(&state_words/1) |> Enum.uniq()

  @doc """
  Every word that names the second state of an operation, the one that turns
  a control off or closes it. A reviewed label may not start with one: "show
  Hide extensions" would hide them (`ComputerTask.SurfacePolicy.validate/1`).
  """
  @spec off_words() :: [String.t()]
  def off_words,
    do: @kinds |> Enum.flat_map(&@operations[&1].words[List.last(states(&1))]) |> Enum.uniq()

  @doc """
  A state as the session's controls name one (`ComputerUse.Controls`: "on",
  "off", "expanded", "collapsed"), and `decode_state/1` its inverse.
  """
  @spec encode_state(state()) :: String.t()
  def encode_state(state) when state in @states, do: Atom.to_string(state)

  @doc "The state a session's word names, or `:error` for any other word."
  @spec decode_state(String.t()) :: {:ok, state()} | :error
  def decode_state(word) when is_binary(word) do
    case Enum.find(@states, &(Atom.to_string(&1) == word)) do
      nil -> :error
      state -> {:ok, state}
    end
  end

  @doc "The state `word` names for this operation, or `:error` when it names none of its."
  @spec state_for(kind(), String.t()) :: {:ok, state()} | :error
  def state_for(kind, word) when kind in @kinds and is_binary(word) do
    case Enum.find(states(kind), &(word in @operations[kind].words[&1])) do
      nil -> :error
      state -> {:ok, state}
    end
  end

  @doc """
  The state a control reads in, from the fields an `elements` listing or an
  `element_after` gives it (`PROTOCOL.md` §2.2, §3.1): `checked` for a
  checkbox, `expanded` for a row or disclosure. `:unknown` when the helper did
  not read it.
  """
  @spec observed(kind(), map()) :: state() | :unknown
  def observed(:toggle, element) when is_map(element),
    do: read(element["checked"], :on, :off)

  def observed(:disclosure, element) when is_map(element),
    do: read(element["expanded"], :expanded, :collapsed)

  @doc """
  The protocol 12 verb, with its argument, that sets `state` (`PROTOCOL.md`
  §4.3, §4.4). Each reads the state first and sends nothing when it already
  holds.
  """
  @spec verb(kind(), state()) :: {String.t(), map()}
  def verb(:toggle, :on), do: {"toggle", %{"on" => true}}
  def verb(:toggle, :off), do: {"toggle", %{"on" => false}}
  def verb(:disclosure, :expanded), do: {"expand", %{}}
  def verb(:disclosure, :collapsed), do: {"collapse", %{}}

  defp read(true, yes, _no), do: yes
  defp read(false, _yes, no), do: no
  defp read(_absent, _yes, _no), do: :unknown
end
