defmodule FermixCore.Coding.LinkOfferTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Link

  @rest ".ex_" <> String.duplicate("a", 32) <> ".17.02"

  # What packs a Code request and its answer goes by this alone: a computer
  # of another Code version is never asked for `coding`.
  test "a computer that offers another Code version offers none" do
    assert {:ok, %{binding_revision: 17}} = Link.parse("2" <> @rest)
    for version <- ~w(1 3 12), do: assert(Link.parse(version <> @rest) == :invalid)
  end
end
