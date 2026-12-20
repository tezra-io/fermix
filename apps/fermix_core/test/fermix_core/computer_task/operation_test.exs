defmodule FermixCore.ComputerTask.OperationTest do
  @moduledoc """
  The two operations window control may perform (M119 decision 2): a checkbox
  turned on or off, and a row or disclosure opened or closed. Each keeps its
  roles, its two states and its short fixed table of state words together.
  """

  use ExUnit.Case, async: true

  alias FermixCore.ComputerTask.Operation

  test "each operation names its roles and its two states" do
    assert Operation.kinds() == [:toggle, :disclosure]
    assert Operation.roles(:toggle) == ["checkbox"]
    assert Operation.roles(:disclosure) == ["disclosure", "row"]
    assert Operation.states(:toggle) == [:on, :off]
    assert Operation.states(:disclosure) == [:expanded, :collapsed]
  end

  test "switches and radio groups are no operation's role" do
    roles = Enum.flat_map(Operation.kinds(), &Operation.roles/1)

    for role <- ~w(switch radio button textfield menuitem tab) do
      refute role in roles, role
    end
  end

  test "a state word means what its operation says, and nothing in the other" do
    assert Operation.state_for(:toggle, "on") == {:ok, :on}
    assert Operation.state_for(:toggle, "untick") == {:ok, :off}
    assert Operation.state_for(:disclosure, "open") == {:ok, :expanded}
    assert Operation.state_for(:disclosure, "collapse") == {:ok, :collapsed}

    assert Operation.state_for(:toggle, "open") == :error
    assert Operation.state_for(:disclosure, "on") == :error
    assert Operation.state_for(:toggle, "toggle") == :error
  end

  test "show and hide read by the control they bind to" do
    assert Operation.state_for(:toggle, "show") == {:ok, :on}
    assert Operation.state_for(:toggle, "hide") == {:ok, :off}
    assert Operation.state_for(:disclosure, "show") == {:ok, :expanded}
    assert Operation.state_for(:disclosure, "hide") == {:ok, :collapsed}
  end

  test "every state word is one lowercase word, listed once per operation" do
    for kind <- Operation.kinds() do
      words = Operation.state_words(kind)
      assert words == Enum.uniq(words), inspect(kind)
      for word <- words, do: assert(word =~ ~r/^[a-z]+$/, word)
    end

    assert Operation.state_words() ==
             Enum.uniq(Enum.flat_map(Operation.kinds(), &Operation.state_words/1))
  end

  test "the words that turn a control off or close it, for the policy's label check" do
    assert Enum.sort(Operation.off_words()) ==
             Enum.sort(~w(off disable untick uncheck hide collapse close))
  end

  test "a state as the session's controls name it, and back" do
    assert Enum.map([:on, :off, :expanded, :collapsed], &Operation.encode_state/1) ==
             ~w(on off expanded collapsed)

    for kind <- Operation.kinds(), state <- Operation.states(kind) do
      assert Operation.decode_state(Operation.encode_state(state)) == {:ok, state}
    end

    for word <- ["open", "selected", "focused", "On", ""] do
      assert Operation.decode_state(word) == :error, word
    end
  end

  test "the state a listed control reads, from the helper's own fields" do
    assert Operation.observed(:toggle, %{"checked" => true}) == :on
    assert Operation.observed(:toggle, %{"checked" => false}) == :off
    assert Operation.observed(:toggle, %{"expanded" => true}) == :unknown
    assert Operation.observed(:disclosure, %{"expanded" => true}) == :expanded
    assert Operation.observed(:disclosure, %{"expanded" => false}) == :collapsed
    assert Operation.observed(:disclosure, %{"checked" => true}) == :unknown
  end

  test "the protocol 12 verb that sets each state" do
    assert Operation.verb(:toggle, :on) == {"toggle", %{"on" => true}}
    assert Operation.verb(:toggle, :off) == {"toggle", %{"on" => false}}
    assert Operation.verb(:disclosure, :expanded) == {"expand", %{}}
    assert Operation.verb(:disclosure, :collapsed) == {"collapse", %{}}

    # A state of the other operation has no verb: the table never crosses.
    for kind <- Operation.kinds(),
        other <- Operation.kinds(),
        other != kind,
        state <- Operation.states(other) do
      assert_raise FunctionClauseError, fn -> Operation.verb(kind, state) end
    end
  end
end
