defmodule FermixCore.Coding.AppWordsTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.AppWords

  @names AppWords.names()

  test "each word said as 1 is what its app draws, and any other says nothing" do
    for name <- @names do
      scope = %{opts: AppWords.options(%{name => 1, "later_v" => 1})}
      assert AppWords.repeated(scope, offer(@names)) == %{name => 1}

      for odd <- [nil, 0, 2, "1", true] do
        scope = %{opts: AppWords.options(%{name => odd})}
        assert AppWords.repeated(scope, offer(@names)) == %{}
      end
    end

    assert AppWords.draws?(%{opts: AppWords.options(%{"fast_v" => 1})}, :fast)
    refute AppWords.draws?(%{opts: AppWords.options(%{"fast_v" => 1})}, :usage)
    assert AppWords.draws?(%{opts: AppWords.options(%{"compact_v" => 1})}, :compact)
    assert AppWords.draws?(%{opts: AppWords.options(%{"commands_v" => 1})}, :commands)
    assert AppWords.draws?(%{opts: AppWords.options(%{"reason_v" => 1})}, :reason)
    assert AppWords.draws?(%{opts: AppWords.options(%{"stop_step_v" => 1})}, :stop_step)
    assert AppWords.draws?(%{opts: AppWords.options(%{"folders_v" => 1})}, :folders)
    assert AppWords.draws?(%{opts: AppWords.options(%{"rewind_v" => 1})}, :rewind)
    assert AppWords.draws?(%{opts: AppWords.options(%{"goal_v" => 1})}, :goal)
    assert AppWords.draws?(%{opts: AppWords.options(%{"runs_v" => 1})}, :runs)
    refute AppWords.draws?(%{opts: []}, :fast)
  end

  test "a computer is sent the app's words that its offer has, and no other" do
    scope = %{opts: AppWords.options(Map.new(@names, &{&1, 1}))}
    for name <- @names, do: assert(AppWords.repeated(scope, offer([name])) == %{name => 1})
    assert AppWords.repeated(scope, %{id: "coding"}) == %{}
    later = Map.new(AppWords.all(), &{&1, 2})
    assert AppWords.repeated(scope, later) == %{}
  end

  # A request with a word that a computer does not know is refused there, whatever it asks.
  test "a word holds for a linked computer only where its offer has it, and here always" do
    here = %{opts: AppWords.options(%{"commands_v" => 1})}
    there = &Map.put(here, :peer, %{offers: [%{id: "files", state: :on} | &1]})
    code = offer(@names) |> Map.merge(%{id: "coding", state: :on})
    assert AppWords.takes?(here, :commands)
    assert AppWords.takes?(there.([code]), :commands)
    older = Map.delete(code, :commands_v)

    for said <- [[], [older], [%{code | commands_v: 2}]],
        do: refute(AppWords.takes?(there.(said), :commands))

    silent = %{opts: []}

    for scope <- [silent, Map.merge(there.([code]), silent)],
        do: refute(AppWords.takes?(scope, :commands))
  end

  defp offer(names), do: for(word <- AppWords.all(), "#{word}" in names, into: %{}, do: {word, 1})
end
