defmodule FermixCore.Coding.HarnessesTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixTestSupport.PaperHarness

  describe "names/1" do
    test "is what Fermix ships, in the order the harnesses are offered" do
      assert Harnesses.names() == ["codex", "claude"]
    end

    test "is what the caller says this computer offers" do
      assert Harnesses.names(harnesses: [Harness.Claude, PaperHarness]) == ["claude", "paper"]
      assert Harnesses.names(harnesses: []) == []
    end
  end

  describe "a name's harness" do
    test "is the module that answers for it" do
      assert Harnesses.fetch("codex") == {:ok, Harness.Codex}
      assert Harnesses.fetch("claude") == {:ok, Harness.Claude}
      assert Harnesses.fetch!("paper") == PaperHarness
    end

    test "is not there for a name on no list" do
      for unknown <- ["cursor", "Codex", "", nil, :codex, 7] do
        assert Harnesses.fetch(unknown) == :error
        refute Harnesses.member?(unknown)
        assert_raise ArgumentError, ~r/no coding harness/, fn -> Harnesses.fetch!(unknown) end
      end
    end

    test "is told by its shown name" do
      assert Enum.map(["codex", "claude", "paper"], &Harnesses.label/1) ==
               ["Codex", "Claude Code", "Paper Harness"]

      assert_raise ArgumentError, fn -> Harnesses.label("cursor") end
    end
  end

  describe "every known harness" do
    test "answers each question under a name of its own" do
      known = Harnesses.all()
      assert [Harness.Codex, Harness.Claude, PaperHarness] == known
      names = Enum.map(known, & &1.name())
      assert names == Enum.uniq(names)

      for harness <- known do
        assert Enum.all?([harness.name(), harness.label(), harness.short_label()], &said?/1)
        assert said?(harness.login_command())
        assert [_ | _] = stores = harness.sign_in_stores("/home/someone")
        assert Enum.all?(stores, &(Path.type(&1) == :absolute))
      end
    end
  end

  defp said?(value), do: is_binary(value) and value != ""
end
