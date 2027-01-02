defmodule FermixCore.Coding.AppWords do
  @moduledoc """
  What an app says it draws of Code, beside what every app does: one word for each thing. An
  app that has not said the word of a thing is sent nothing of it, so an app from before it
  goes on as it was.

  Each word goes the same way. The app says it in its hello, as `1`, and the options of its
  scope keep it (`options/1`), where `draws?/2` finds it. A linked computer never meets the app:
  its offer names the words that its engine takes (`all/0`), and the home says those of the
  app's again with each request (`repeated/2`). One from before a word refuses a request that
  has it, so it is sent none.
  """

  # Each word, the option that keeps it, and what it says the app draws.
  @words [
    {:usage_v, :draws_usage, :usage},
    {:fast_v, :draws_fast, :fast},
    {:compact_v, :draws_compact, :compact},
    {:commands_v, :draws_commands, :commands},
    {:reason_v, :draws_reason, :reason},
    {:stop_step_v, :draws_stop_step, :stop_step},
    {:folders_v, :draws_folders, :folders},
    {:rewind_v, :draws_rewind, :rewind},
    {:goal_v, :draws_goal, :goal},
    {:runs_v, :draws_runs, :runs}
  ]

  @type scope :: %{required(:opts) => keyword(), optional(atom()) => term()}

  @doc "Every word this engine takes, as an offer has it."
  @spec all() :: [atom(), ...]
  def all, do: for({word, _option, _thing} <- @words, do: word)

  @doc "The same as the wire has them."
  @spec names() :: [String.t(), ...]
  def names, do: Enum.map(all(), &Atom.to_string/1)

  @doc "What a hello or a request says its app draws, as the options of a scope keep it."
  @spec options(map()) :: keyword(boolean())
  def options(said) when is_map(said),
    do: for({word, option, _thing} <- @words, do: {option, said[Atom.to_string(word)] == 1})

  @doc "Whether the app of `scope` said that it draws `thing`."
  @spec draws?(scope(), atom()) :: boolean()
  def draws?(%{opts: opts}, thing) when is_list(opts) and is_atom(thing) do
    {_word, option, ^thing} = List.keyfind!(@words, thing, 2)
    Keyword.get(opts, option, false)
  end

  @doc """
  Whether it did, and the computer of `scope` takes that word too. A linked one says so in its
  offer of Code, which its `peer` has. This computer takes them all.
  """
  @spec takes?(scope(), atom()) :: boolean()
  def takes?(%{peer: peer} = scope, thing) when is_atom(thing) do
    {word, _option, ^thing} = List.keyfind!(@words, thing, 2)
    offer = peer |> Map.get(:offers, []) |> Enum.find(%{}, &match?(%{id: "coding"}, &1))
    offer[word] == 1 and draws?(scope, thing)
  end

  def takes?(scope, thing), do: draws?(scope, thing)

  @doc "The words of the app of `scope` that a computer with this offer of Code takes."
  @spec repeated(scope(), map()) :: %{optional(String.t()) => 1}
  def repeated(%{opts: _} = scope, offer) when is_map(offer) do
    for {word, _option, thing} <- @words,
        offer[word] == 1,
        draws?(scope, thing),
        into: %{},
        do: {Atom.to_string(word), 1}
  end
end
