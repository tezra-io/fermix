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
    refute AppWords.draws?(%{opts: []}, :fast)
  end

  test "a computer is sent the app's words that its offer has, and no other" do
    scope = %{opts: AppWords.options(Map.new(@names, &{&1, 1}))}
    for name <- @names, do: assert(AppWords.repeated(scope, offer([name])) == %{name => 1})
    assert AppWords.repeated(scope, %{id: "coding"}) == %{}
    later = Map.new(AppWords.all(), &{&1, 2})
    assert AppWords.repeated(scope, later) == %{}
  end

  defp offer(names), do: for(word <- AppWords.all(), "#{word}" in names, into: %{}, do: {word, 1})
end
