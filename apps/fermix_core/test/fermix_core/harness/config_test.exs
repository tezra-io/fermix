defmodule FermixCore.Harness.ConfigTest do
  # Pure module: no processes, no I/O, no global state — readers take an explicit
  # config so nothing touches Application env.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Config, as: HarnessConfig

  describe "normalize/1" do
    test "nil and empty input normalize to an empty keyword" do
      assert HarnessConfig.normalize(nil) == []
      assert HarnessConfig.normalize(%{}) == []
      assert HarnessConfig.normalize([]) == []
    end

    test "keeps a full valid config from a string-keyed map" do
      normalized =
        HarnessConfig.normalize(%{
          "enabled" => false,
          "default_vendor" => "codex",
          "max_active" => 4,
          "default_timeout_minutes" => 45,
          "inactivity_minutes" => 5,
          "prompt_argv_max_kb" => 100,
          "max_event_bytes" => 2_097_152,
          "max_framing_errors" => 10,
          "max_run_artifact_mb" => 128,
          "artifact_quota_gb" => 10,
          "min_free_gb" => 3,
          "artifact_retention_days" => 14,
          "delivery_max_attempts" => 30,
          "delivery_max_age_hours" => 48,
          "codex_home" => "/home/op/.codex",
          "claude_config_dir" => "/home/op/.claude"
        })

      assert Keyword.get(normalized, :enabled) == false
      assert Keyword.get(normalized, :default_vendor) == "codex"
      assert Keyword.get(normalized, :max_active) == 4
      assert Keyword.get(normalized, :default_timeout_minutes) == 45
      assert Keyword.get(normalized, :inactivity_minutes) == 5
      assert Keyword.get(normalized, :prompt_argv_max_kb) == 100
      assert Keyword.get(normalized, :max_event_bytes) == 2_097_152
      assert Keyword.get(normalized, :max_framing_errors) == 10
      assert Keyword.get(normalized, :max_run_artifact_mb) == 128
      assert Keyword.get(normalized, :artifact_quota_gb) == 10
      assert Keyword.get(normalized, :min_free_gb) == 3
      assert Keyword.get(normalized, :artifact_retention_days) == 14
      assert Keyword.get(normalized, :delivery_max_attempts) == 30
      assert Keyword.get(normalized, :delivery_max_age_hours) == 48
      assert Keyword.get(normalized, :codex_home) == "/home/op/.codex"
      assert Keyword.get(normalized, :claude_config_dir) == "/home/op/.claude"
    end

    test "keeps a keyword config with atom keys" do
      normalized = HarnessConfig.normalize(enabled: true, max_active: 2)
      assert Enum.sort(normalized) == [enabled: true, max_active: 2]
    end

    test "drops absent keys entirely" do
      normalized = HarnessConfig.normalize(%{"enabled" => true})
      assert normalized == [enabled: true]
      refute Keyword.has_key?(normalized, :default_vendor)
      refute Keyword.has_key?(normalized, :max_active)
    end

    test "approved round-trips a boolean and defaults false when unset" do
      assert HarnessConfig.normalize(approved: true)[:approved] == true
      assert HarnessConfig.normalize(%{"approved" => false})[:approved] == false
      # Absent → dropped, so the reader default (false) applies.
      refute Keyword.has_key?(HarnessConfig.normalize(enabled: true), :approved)
      assert HarnessConfig.approved?(HarnessConfig.normalize(enabled: true)) == false
    end

    test "claude_terminal_requests round-trips a boolean and is dropped when unset" do
      assert HarnessConfig.normalize(claude_terminal_requests: true)[:claude_terminal_requests] ==
               true

      off = HarnessConfig.normalize(%{"claude_terminal_requests" => false})
      assert off == [claude_terminal_requests: false]
      refute Keyword.has_key?(HarnessConfig.normalize(enabled: true), :claude_terminal_requests)
    end

    # The switch of one computer: it is in the machine file, and only once chosen.
    test "claude_terminal_requests is this computer's, and written once it is set" do
      block = HarnessConfig.normalize(enabled: true, claude_terminal_requests: true)
      machine = [approved: false, claude_terminal_requests: true]
      assert HarnessConfig.machine_keyword(block) == machine
      assert HarnessConfig.home_keyword(block) == [enabled: true]
      assert HarnessConfig.machine_file!(%{"claude_terminal_requests" => true}) == :ok
      table = %{"approved" => false, "claude_terminal_requests" => true}
      assert Enum.sort(HarnessConfig.normalize(table)) == machine
    end

    # The switch the summaries a model wrote had: a machine file may still
    # hold it, whatever its value.
    test "the retired switch of the summaries is read past and named" do
      assert HarnessConfig.machine_keyword([]) == [approved: false]

      for kept <- [false, true, "yes"] do
        table = %{"code_briefs" => kept, "approved" => true}
        assert HarnessConfig.machine_file!(table) == :ok
        assert HarnessConfig.normalize(table) == [approved: true]
        assert [sentence] = HarnessConfig.retired_notices("machine.toml", table)
        assert sentence =~ "code_briefs is retired"
      end

      assert HarnessConfig.retired_notices("machine.toml", %{"approved" => true}) == []
      assert HarnessConfig.retired_notices("machine.toml", nil) == []
    end

    # The settings of the Codex Cloud tool: `config.toml` may still hold them,
    # whatever their values, and the machine file never did.
    test "the retired Codex Cloud keys are read past and named" do
      for key <- ~w(cloud_enabled cloud_poll_seconds cloud_poll_max_minutes),
          kept <- [false, true, 60, "yes"] do
        table = %{key => kept, "enabled" => true}
        assert HarnessConfig.normalize(table) == [enabled: true]
        assert [sentence] = HarnessConfig.retired_notices("config.toml", table)
        assert sentence =~ "#{key} is retired"
        assert HarnessConfig.retired_notices("machine.toml", table) == []

        assert_raise ArgumentError, ~r/unknown key\(s\): #{key}/, fn ->
          HarnessConfig.machine_file!(%{key => kept})
        end
      end

      assert HarnessConfig.retired_notices("config.toml", %{"code_briefs" => true}) == []
      assert HarnessConfig.retired_notices("config.toml", nil) == []
    end

    test "default_vendor accepts codex/claude as string or atom" do
      assert HarnessConfig.normalize(default_vendor: "codex")[:default_vendor] == "codex"
      assert HarnessConfig.normalize(default_vendor: "claude")[:default_vendor] == "claude"
      assert HarnessConfig.normalize(default_vendor: :codex)[:default_vendor] == "codex"
      assert HarnessConfig.normalize(default_vendor: :claude)[:default_vendor] == "claude"
    end

    test "blank codex_home/claude_config_dir collapse to nil and are dropped" do
      normalized = HarnessConfig.normalize(%{"codex_home" => "   ", "claude_config_dir" => ""})
      refute Keyword.has_key?(normalized, :codex_home)
      refute Keyword.has_key?(normalized, :claude_config_dir)
    end

    test "max_framing_errors and min_free_gb accept zero (non-negative)" do
      normalized = HarnessConfig.normalize(max_framing_errors: 0, min_free_gb: 0)
      assert Keyword.get(normalized, :max_framing_errors) == 0
      assert Keyword.get(normalized, :min_free_gb) == 0
    end
  end

  describe "normalize/1 fail-loud validation" do
    test "rejects a non-boolean enabled and names the key + value" do
      assert_raise ArgumentError, ~r/harness\.enabled "true"/, fn ->
        HarnessConfig.normalize(enabled: "true")
      end
    end

    test "rejects a non-boolean approved and names the key + value" do
      assert_raise ArgumentError, ~r/harness\.approved "yes"/, fn ->
        HarnessConfig.normalize(approved: "yes")
      end
    end

    test "rejects a non-boolean claude_terminal_requests and names the key + value" do
      assert_raise ArgumentError, ~r/harness\.claude_terminal_requests "on"/, fn ->
        HarnessConfig.normalize(claude_terminal_requests: "on")
      end
    end

    test "rejects an unknown default_vendor" do
      assert_raise ArgumentError, ~r/harness\.default_vendor "gemini"/, fn ->
        HarnessConfig.normalize(default_vendor: "gemini")
      end
    end

    test "rejects a non-positive positive-int key" do
      assert_raise ArgumentError, ~r/harness\.max_active 0.*positive integer/s, fn ->
        HarnessConfig.normalize(max_active: 0)
      end

      assert_raise ArgumentError,
                   ~r/harness\.default_timeout_minutes -1.*positive integer/s,
                   fn ->
                     HarnessConfig.normalize(default_timeout_minutes: -1)
                   end
    end

    test "rejects a non-integer numeric value" do
      assert_raise ArgumentError, ~r/harness\.max_event_bytes/, fn ->
        HarnessConfig.normalize(max_event_bytes: "1048576")
      end

      assert_raise ArgumentError, ~r/harness\.artifact_quota_gb/, fn ->
        HarnessConfig.normalize(artifact_quota_gb: 5.5)
      end
    end

    test "rejects a negative non-negative-int key" do
      assert_raise ArgumentError, ~r/harness\.max_framing_errors -1.*non-negative integer/s, fn ->
        HarnessConfig.normalize(max_framing_errors: -1)
      end

      assert_raise ArgumentError, ~r/harness\.min_free_gb -2.*non-negative integer/s, fn ->
        HarnessConfig.normalize(min_free_gb: -2)
      end
    end

    test "rejects a non-string path" do
      assert_raise ArgumentError, ~r/harness\.codex_home 42.*string path/s, fn ->
        HarnessConfig.normalize(codex_home: 42)
      end
    end
  end

  # A machine file and `config.toml` are written in this order, so it is part of what they are.
  describe "the settings that are a harness's own" do
    test "come from the harnesses, after this computer's approval" do
      own = [codex_home: :folder, claude_config_dir: :folder, claude_terminal_requests: :switch]
      assert Harnesses.settings() == own
      assert HarnessConfig.machine_keys() == [:approved | Keyword.keys(own)]
      assert Enum.take(HarnessConfig.config_keys(), -3) == Keyword.keys(own)
      assert HarnessConfig.switch_keys() == [:claude_terminal_requests]
    end

    test "are read by what each holds, and named where a file has another" do
      read = &HarnessConfig.normalize/1
      assert read.(%{"codex_home" => " /pots "}) == [codex_home: "/pots"]
      assert read.(%{"claude_terminal_requests" => false}) == [claude_terminal_requests: false]

      refused = fn key, value, expected ->
        message = "invalid harness.#{key} #{inspect(value)}; expected #{expected}"
        assert_raise ArgumentError, message, fn -> read.(%{key => value}) end
      end

      refused.("claude_terminal_requests", "on", "boolean true or false")
      refused.("claude_config_dir", 7, "a string path")
      refused.("default_vendor", "cursor", ~s("codex" or "claude" or "antigravity"))

      message =
        "machine.toml [fermix_core.harness] has unknown key(s): lantern, wick. It takes this " <>
          "computer's approved, codex_home, claude_config_dir and claude_terminal_requests; " <>
          "the rest are in config.toml."

      table = %{"wick" => 1, "lantern" => 2, "codex_home" => "/pots"}
      assert_raise ArgumentError, message, fn -> HarnessConfig.machine_file!(table) end
    end
  end

  describe "config_keys/0" do
    test "lists every design §13 key exactly once" do
      keys = HarnessConfig.config_keys()

      assert Enum.sort(keys) ==
               Enum.sort([
                 :enabled,
                 :approved,
                 :default_vendor,
                 :max_active,
                 :default_timeout_minutes,
                 :inactivity_minutes,
                 :prompt_argv_max_kb,
                 :max_event_bytes,
                 :max_framing_errors,
                 :max_run_artifact_mb,
                 :artifact_quota_gb,
                 :min_free_gb,
                 :artifact_retention_days,
                 :delivery_max_attempts,
                 :delivery_max_age_hours,
                 :codex_home,
                 :claude_config_dir,
                 :claude_terminal_requests
               ])

      assert length(keys) == length(Enum.uniq(keys))
    end
  end

  describe "readers apply the design §13 defaults when unset" do
    test "every reader returns its documented default for an empty config" do
      assert HarnessConfig.enabled?([]) == true
      assert HarnessConfig.approved?([]) == false
      assert HarnessConfig.default_vendor([]) == nil
      assert HarnessConfig.max_active([]) == 2
      assert HarnessConfig.default_timeout_minutes([]) == 30
      assert HarnessConfig.inactivity_minutes([]) == 10
      assert HarnessConfig.prompt_argv_max_kb([]) == 200
      assert HarnessConfig.max_event_bytes([]) == 1_048_576
      assert HarnessConfig.max_framing_errors([]) == 20
      assert HarnessConfig.max_run_artifact_mb([]) == 64
      assert HarnessConfig.artifact_quota_gb([]) == 5
      assert HarnessConfig.min_free_gb([]) == 2
      assert HarnessConfig.artifact_retention_days([]) == 30
      assert HarnessConfig.delivery_max_attempts([]) == 20
      assert HarnessConfig.delivery_max_age_hours([]) == 24
      assert HarnessConfig.own(:codex_home, []) == nil
      assert HarnessConfig.own(:claude_config_dir, []) == nil
    end

    test "each reader returns the configured value when present" do
      config = HarnessConfig.normalize(enabled: false, max_active: 7, default_vendor: "claude")

      assert HarnessConfig.enabled?(config) == false
      assert HarnessConfig.max_active(config) == 7
      assert HarnessConfig.default_vendor(config) == "claude"
      # Unset keys still fall back to their defaults.
      assert HarnessConfig.delivery_max_age_hours(config) == 24
    end
  end
end
