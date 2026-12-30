defmodule FermixCore.ObservabilityTest do
  # async: false — the default switch probe reads the process env, which the
  # tests below set.
  use ExUnit.Case, async: false

  alias FermixCore.Observability

  @opik %{name: :opik, base_url: "http://localhost:5173/api", project: "fermix"}
  @arize_phoenix %{name: :arize_phoenix, base_url: "http://localhost:6006", project: "fermix"}

  # Stands in for a probe the report must not consult in that state.
  defp unasked(probe), do: fn -> flunk("the #{probe} probe was consulted") end

  # All probes are injected so every state is reachable under `mix test`, where
  # the exporter resolves no destination.
  describe "report/1" do
    test "disabled when loaded and the exporter resolves no destination, whatever the env says" do
      report =
        Observability.report(
          switch_set?: unasked(:switch_set?),
          loaded?: fn -> true end,
          attached?: fn -> true end,
          destinations: fn -> [] end
        )

      assert report.status == :disabled
      assert report.enabled == false
      assert report.destinations == []
    end

    test "enabled from the exporter's own resolution when loaded, so a config switch is not off" do
      # A destination switched on through app config (`:enabled`,
      # `:arize_phoenix_enabled`) sets no env var; the exporter still resolves it.
      report =
        Observability.report(
          switch_set?: unasked(:switch_set?),
          loaded?: fn -> true end,
          attached?: fn -> true end,
          destinations: fn -> [@arize_phoenix] end
        )

      assert report.status == :enabled_ready
      assert report.enabled == true
      assert report.destinations == [@arize_phoenix]
    end

    test "enabled_missing_app when a switch is set but FermixOpik is not loaded" do
      report =
        Observability.report(
          switch_set?: fn -> true end,
          loaded?: fn -> false end,
          attached?: unasked(:attached?),
          destinations: unasked(:destinations)
        )

      assert report.status == :enabled_missing_app
      assert report.enabled == true
      assert report.loaded == false
      assert report.destinations == []
    end

    test "disabled when FermixOpik is not loaded and no switch is set" do
      report =
        Observability.report(
          switch_set?: fn -> false end,
          loaded?: fn -> false end,
          destinations: unasked(:destinations)
        )

      assert report.status == :disabled
      assert report.enabled == false
    end

    test "enabled_not_attached when loaded but the reporter is not attached" do
      report =
        Observability.report(
          loaded?: fn -> true end,
          attached?: fn -> false end,
          destinations: fn -> [@opik] end
        )

      assert report.status == :enabled_not_attached
      assert report.loaded == true
      assert report.attached == false
      assert report.destinations == [@opik]
    end

    test "enabled_ready lists each destination with its address and project" do
      report =
        Observability.report(
          loaded?: fn -> true end,
          attached?: fn -> true end,
          destinations: fn -> [@opik, @arize_phoenix] end
        )

      assert report.status == :enabled_ready
      assert report.attached == true
      assert report.destinations == [@opik, @arize_phoenix]
    end

    test "attached is forced false when not loaded, regardless of the probe" do
      report =
        Observability.report(
          switch_set?: fn -> true end,
          loaded?: fn -> false end,
          attached?: fn -> true end
        )

      assert report.attached == false
      assert report.status == :enabled_missing_app
    end
  end

  describe "the default switch probe, read only when the exporter is not loaded" do
    setup do
      saved =
        Map.new(~w(FERMIX_OPIK_ENABLED FERMIX_ARIZE_PHOENIX_ENABLED), &{&1, System.get_env(&1)})

      Enum.each(Map.keys(saved), &System.delete_env/1)

      on_exit(fn ->
        Enum.each(saved, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)

      :ok
    end

    defp report_with_env, do: Observability.report(loaded?: fn -> false end)

    test "is off when neither destination's switch is set" do
      assert report_with_env().enabled == false
    end

    test "is on when either destination's switch is set" do
      System.put_env("FERMIX_ARIZE_PHOENIX_ENABLED", "1")
      assert report_with_env().enabled == true

      System.delete_env("FERMIX_ARIZE_PHOENIX_ENABLED")
      System.put_env("FERMIX_OPIK_ENABLED", "true")
      assert report_with_env().enabled == true
    end
  end
end
