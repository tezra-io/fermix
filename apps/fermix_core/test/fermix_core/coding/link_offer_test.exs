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

  # `paper` is on the test build's list, and `sketch` on no list.
  test "a harness beside the two is read from the offer's agents, where this home knows it" do
    agents = [
      %{vendor: "sketch", state: "login_found"},
      %{vendor: "paper", state: "a_later_word"},
      %{vendor: "codex", state: "missing"}
    ]

    assert {:ok, %{agents: told}} = Link.parse("2" <> @rest, agents)

    assert told == [
             %{vendor: "codex", state: :missing, ready: false},
             %{vendor: "claude", state: :login_found, ready: false},
             %{vendor: "paper", state: :unverified, ready: false}
           ]

    assert {:ok, %{agents: [_, _]}} = Link.parse("2" <> @rest)
    assert Link.parse("3" <> @rest, agents) == :invalid
  end
end
