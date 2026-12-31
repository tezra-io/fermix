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

  describe "what a harness can do" do
    test "is what its module answers of the questions that only some can" do
      can = fn question -> Enum.filter(~w(codex claude paper), &Harnesses.can?(&1, question)) end
      assert can.(:login) == ["codex"]
      assert can.(:terminal_login) == ["claude"]
    end

    test "is asked of a known name, and only where a harness may answer no" do
      assert_raise ArgumentError, fn -> Harnesses.can?("cursor", :login) end
      assert_raise KeyError, fn -> Harnesses.can?("codex", :account) end
      assert_raise KeyError, fn -> Harnesses.can?("codex", :sing) end
    end
  end

  describe "every known harness" do
    # What a run reads to sign in is what no task may read.
    test "keeps its sign-in file in a place that is protected" do
      for harness <- Harnesses.all() do
        %{folder: folder, sign_in_file: name} = harness.profile()
        file = Path.join(["/home/someone", folder, name])
        stores = harness.sign_in_stores("/home/someone")
        assert Enum.any?(stores, &(file == &1 or String.starts_with?(file, &1 <> "/"))), file
      end
    end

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
