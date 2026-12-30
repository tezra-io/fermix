defmodule FermixChannels.Companion.EarlyStream do
  @moduledoc """
  What is known of a provider's stream that was opened before the dictation it
  is for, and whether a dictation may still have it: pure, and kept in
  `Companion.Dictation`'s state, which opens the stream and lets it go.

  A dictation may have it (`fit?/3`) when it was opened with the settings that
  are in force now, is not older than `max_age_ms/0`, and gave a sign of life in
  the last 20 seconds. The stream asks its provider for one every 15 seconds and
  waits 5 for it, so only one whose computer slept, or whose line died a moment
  ago, has none that recent. One that is still being opened counts as alive from
  when that began, and from when it is open for that is a sign of life too.

  Every time is the operating system's clock (`System.os_time/1`), in
  milliseconds. The clock the runtime's timers go by stands still while a Mac
  sleeps, and by that one an hour with the lid closed is no time at all.
  """

  # A little under what OpenAI gives a session, an hour, less ten minutes of
  # dictation.
  @max_age_ms 45 * 60_000
  @alive_ms 20_000

  @enforce_keys [:provider, :settings, :opened_at, :alive_at]
  defstruct @enforce_keys

  @typedoc "The provider as a person reads it, and what the stream was opened with."
  @type t :: %__MODULE__{
          provider: String.t(),
          settings: {module(), binary()},
          opened_at: integer(),
          alive_at: integer()
        }

  @doc "One that is being opened at `now`."
  @spec new(String.t(), {module(), binary()}, integer()) :: t()
  def new(provider, settings, now) when is_binary(provider) and is_integer(now),
    do: %__MODULE__{provider: provider, settings: settings, opened_at: now, alive_at: now}

  @doc "It gave a sign of life at `now`."
  @spec alive(t(), integer()) :: t()
  def alive(%__MODULE__{} = stream, now) when is_integer(now), do: %{stream | alive_at: now}

  @doc "Whether a dictation that starts at `now` with `settings` may have it."
  @spec fit?(t(), {module(), binary()}, integer()) :: boolean()
  def fit?(%__MODULE__{} = stream, settings, now) when is_integer(now) do
    stream.settings == settings and (now - stream.opened_at) in 0..@max_age_ms and
      (now - stream.alive_at) in 0..@alive_ms
  end

  @doc "How long one is kept at most, however well it is."
  @spec max_age_ms() :: pos_integer()
  def max_age_ms, do: @max_age_ms
end
