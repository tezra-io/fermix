defmodule FermixCore.Transcription.Deadlines do
  @moduledoc """
  The two deadlines of a native stream's line. Each is counted from the last
  thing that moved, because a slow line is not a stuck one:

    * the stall: audio is held behind a full window. After
      `FermixCore.Timeouts.transcription_ws_send_stall/0` with nothing moving
      the session is sent `:send_stall`;
    * the drain: the stream was told to finish and its last words are awaited.
      After `FermixCore.Timeouts.transcription_ws_close_drain/0` with nothing
      moving the session is sent `:drain_timeout`, and
      `FermixCore.Timeouts.transcription_ws_drain_total/0` after the finish,
      whatever moves, `:drain_total`.

  What moves is audio the socket has acknowledged, a guess or settled words from
  the vendor, an empty guess among them, a new connection that stands, and
  SpaceXAI's word that it is ready. Someone who talks for half a minute over a
  line that carries a little less than speech is owed more than ten seconds of
  words when they stop, and every one of them is on its way.

  Every function but `limit/1` is called by the session itself, which gets the
  messages.
  """

  alias FermixCore.Timeouts

  @type t :: %__MODULE__{
          drain: nil | reference(),
          drain_ends_at: nil | integer(),
          stall: nil | reference()
        }

  defstruct drain: nil, drain_ends_at: nil, stall: nil

  @doc "The limit a message of these stands for, as `FermixCore.Timeouts.expired/3` takes it."
  @spec limit(:drain_timeout | :drain_total | :send_stall) :: {atom(), pos_integer()}
  def limit(:drain_timeout),
    do: {:transcription_ws_close_drain, Timeouts.transcription_ws_close_drain()}

  def limit(:drain_total),
    do: {:transcription_ws_drain_total, Timeouts.transcription_ws_drain_total()}

  def limit(:send_stall),
    do: {:transcription_ws_send_stall, Timeouts.transcription_ws_send_stall()}

  @doc "The stream was told to finish: the drain's deadline runs."
  @spec finishing(t()) :: t()
  def finishing(%__MODULE__{drain: nil} = deadlines) do
    ends_at = now() + Timeouts.transcription_ws_drain_total()
    %{deadlines | drain: drain(ends_at), drain_ends_at: ends_at}
  end

  @doc "Audio has to wait for the window. One deadline per stall: a running one goes on."
  @spec stalled(t()) :: t()
  def stalled(%__MODULE__{stall: nil} = deadlines), do: %{deadlines | stall: stall()}
  def stalled(%__MODULE__{} = deadlines), do: deadlines

  @doc "Nothing waits for the window any more, or the socket it was the window of is gone."
  @spec flowing(t()) :: t()
  def flowing(%__MODULE__{} = deadlines) do
    stop(deadlines.stall, [:send_stall])
    %{deadlines | stall: nil}
  end

  @doc "Something moved: what runs of the two starts over."
  @spec moved(t()) :: t()
  def moved(%__MODULE__{} = deadlines), do: deadlines |> restart_stall() |> restart_drain()

  defp restart_stall(%{stall: nil} = deadlines), do: deadlines
  defp restart_stall(deadlines), do: deadlines |> flowing() |> stalled()

  defp restart_drain(%{drain: nil} = deadlines), do: deadlines

  defp restart_drain(deadlines) do
    stop(deadlines.drain, [:drain_timeout, :drain_total])
    %{deadlines | drain: drain(deadlines.drain_ends_at)}
  end

  defp stall, do: Process.send_after(self(), :send_stall, Timeouts.transcription_ws_send_stall())

  # Whichever of the two limits comes first.
  defp drain(ends_at) do
    left = max(ends_at - now(), 0)
    still = Timeouts.transcription_ws_close_drain()

    if left < still,
      do: Process.send_after(self(), :drain_total, left),
      else: Process.send_after(self(), :drain_timeout, still)
  end

  # One that fired while what moved was on its way has its message in the
  # mailbox already, and it is over all the same.
  defp stop(nil, _messages), do: :ok

  defp stop(timer, messages) do
    if Process.cancel_timer(timer) == false, do: Enum.each(messages, &forget/1)
    :ok
  end

  defp forget(message) do
    receive do
      ^message -> :ok
    after
      0 -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
