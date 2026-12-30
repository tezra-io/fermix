defmodule FermixChannels.Companion.EarlyStreamTest do
  @moduledoc "When a dictation may still have the stream that was opened for it, at each edge."
  use ExUnit.Case, async: true

  alias FermixChannels.Companion.EarlyStream

  @settings {SomeBackend, "a digest"}
  @minute 60_000

  defp stream(now \\ 0), do: EarlyStream.new("OpenAI", @settings, now)

  test "it may with the settings that are in force, and with no others" do
    assert EarlyStream.fit?(stream(), @settings, 0)
    refute EarlyStream.fit?(stream(), {SomeBackend, "another"}, 0)
    refute EarlyStream.fit?(stream(), {AnotherBackend, "a digest"}, 0)
  end

  test "it may for 20 seconds after the last sign of life" do
    assert EarlyStream.fit?(stream(), @settings, 20_000)
    refute EarlyStream.fit?(stream(), @settings, 20_001)

    alive = EarlyStream.alive(stream(), 20_000)
    assert EarlyStream.fit?(alive, @settings, 40_000)
    refute EarlyStream.fit?(alive, @settings, 40_001)
  end

  test "it may until it is 45 minutes old, however well it is" do
    assert EarlyStream.max_age_ms() == 45 * @minute
    alive = EarlyStream.alive(stream(), 45 * @minute)
    assert EarlyStream.fit?(alive, @settings, 45 * @minute)
    refute EarlyStream.fit?(alive, @settings, 45 * @minute + 1)
  end

  # The clock on the wall can be set back, and then it says nothing.
  test "it may not when the clock says it is not open yet" do
    refute EarlyStream.fit?(stream(10_000), @settings, 9_999)
  end
end
