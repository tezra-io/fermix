defmodule FermixCore.Trace.RetentionConfigTest do
  # Pure module: no processes, no I/O, no global state. Readers take an explicit
  # config so nothing touches Application env.
  use ExUnit.Case, async: true

  alias FermixCore.Trace.RetentionConfig

  describe "normalize/1" do
    test "nil and empty input normalize to an empty keyword" do
      assert RetentionConfig.normalize(nil) == []
      assert RetentionConfig.normalize(%{}) == []
      assert RetentionConfig.normalize([]) == []
    end

    test "accepts keep_all as string or atom key" do
      assert RetentionConfig.normalize(%{"keep_all" => true}) == [keep_all: true]
      assert RetentionConfig.normalize(%{keep_all: false}) == [keep_all: false]
      assert RetentionConfig.normalize(keep_all: true) == [keep_all: true]
    end

    test "rejects a non-boolean keep_all and names the key and value" do
      assert_raise ArgumentError, ~r/trace_retention\.keep_all "true"/, fn ->
        RetentionConfig.normalize(keep_all: "true")
      end

      assert_raise ArgumentError, ~r/trace_retention\.keep_all 1/, fn ->
        RetentionConfig.normalize(%{"keep_all" => 1})
      end
    end
  end

  describe "config_keys/0" do
    test "the allowlist is exactly the section's key surface" do
      assert RetentionConfig.config_keys() == [:keep_all]
    end
  end

  describe "keep_all?/1" do
    test "is false when the key is absent" do
      assert RetentionConfig.keep_all?([]) == false
    end

    test "reads an explicit value" do
      assert RetentionConfig.keep_all?(keep_all: true) == true
      assert RetentionConfig.keep_all?(keep_all: false) == false
    end
  end
end
