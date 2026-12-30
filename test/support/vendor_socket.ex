defmodule FermixTestSupport.VendorSocket do
  @moduledoc """
  A stand-in for `FermixCore.Transcription.WsSocket`, scripted by the test: a
  speech vendor that opens when the test says so, answers what it says, and is
  handed everything a stream session sends. It opens no socket and needs no key.

  `observe!/0` registers the test. A session that dials then waits for
  `accept/0` or `refuse/1`, so what happens before the vendor answers can be
  looked at. Audio is acknowledged as a draining socket does; `Wedged` never
  acknowledges any.
  """

  alias FermixTestSupport.NamedTest

  @observer :vendor_socket_test
  # The bound on an event that is on its way, never a pause.
  @arrival_ms 10_000

  @typedoc "One connection: the session that dialled, its socket, and where to."
  @type line :: %{session: pid(), socket: pid(), url: String.t(), headers: list()}

  defmodule Wedged do
    @moduledoc "The vendor that stopped draining: it takes audio and acknowledges none."
    alias FermixTestSupport.VendorSocket

    defdelegate start(opts), to: VendorSocket
    defdelegate send_text(socket, payload), to: VendorSocket
    defdelegate ping(socket), to: VendorSocket
    defdelegate close(socket), to: VendorSocket
    def send_binary(socket, payload), do: VendorSocket.heard(socket, {:audio, payload})

    def send_audio_text(socket, payload, _bytes),
      do: VendorSocket.heard(socket, {:audio_text, payload})
  end

  @spec observe!() :: true
  def observe!, do: NamedTest.register!(@observer)

  @doc "Waits for the next dial and opens it."
  @spec accept() :: line()
  def accept do
    {session, ref, url, headers} = dialled()
    send(session, {ref, :open})

    receive do
      {:vendor_open, ^ref, socket} ->
        %{session: session, socket: socket, url: url, headers: headers}
    after
      @arrival_ms -> raise "the session never took the connection"
    end
  end

  @doc "Waits for the next dial and refuses it with `reason`."
  @spec refuse(term()) :: pid()
  def refuse(reason) do
    {session, ref, _url, _headers} = dialled()
    send(session, {ref, {:refuse, reason}})
    session
  end

  @doc "Waits for the next dial and leaves it unanswered. The answer is `answer/2`'s."
  @spec dialled() :: {pid(), reference(), String.t(), list()}
  def dialled do
    receive do
      {:vendor_dial, session, ref, url, headers} -> {session, ref, url, headers}
    after
      @arrival_ms -> raise "no session dialled a vendor"
    end
  end

  @doc "The vendor says `event`."
  @spec says(line(), map() | String.t()) :: :ok
  def says(line, %{} = event), do: says(line, Jason.encode!(event))

  def says(%{session: session, socket: socket}, payload) when is_binary(payload) do
    send(session, {:transcription_ws, socket, {:frame, {:text, payload}}})
    :ok
  end

  @doc "The vendor answers a ping, which it was sent as `:ping` (`next_heard/1`)."
  @spec pongs(line()) :: :ok
  def pongs(%{session: session, socket: socket}) do
    send(session, {:transcription_ws, socket, :pong})
    :ok
  end

  @doc "The connection ends with `status`."
  @spec hangs_up(line(), term()) :: :ok
  def hangs_up(%{session: session, socket: socket}, status) do
    send(session, {:transcription_ws, socket, {:disconnect, status}})
    :ok
  end

  @doc "The next thing the vendor was sent on `line`."
  @spec next_heard(line()) :: {:audio | :audio_text | :text, binary()} | :ping | :closed
  def next_heard(%{socket: socket}) do
    receive do
      {:vendor_heard, ^socket, what} -> what
    after
      @arrival_ms -> raise "the vendor was sent nothing more"
    end
  end

  # What a session calls.

  @spec start(keyword()) :: {:ok, pid()} | {:error, term()}
  def start(opts) do
    parent = Keyword.fetch!(opts, :parent)
    ref = make_ref()
    dial = {:vendor_dial, self(), ref, Keyword.fetch!(opts, :url), Keyword.fetch!(opts, :headers)}
    send(@observer, dial)

    receive do
      {^ref, :open} -> {:ok, open(parent, ref)}
      {^ref, {:refuse, reason}} -> {:error, reason}
    after
      @arrival_ms -> {:error, :unanswered_by_the_test}
    end
  end

  @spec send_binary(pid(), binary()) :: :ok
  def send_binary(socket, payload) do
    send(self(), {:transcription_ws, socket, {:sent, byte_size(payload)}})
    heard(socket, {:audio, payload})
  end

  @spec send_audio_text(pid(), String.t(), pos_integer()) :: :ok
  def send_audio_text(socket, payload, bytes) do
    send(self(), {:transcription_ws, socket, {:sent, bytes}})
    heard(socket, {:audio_text, payload})
  end

  @spec send_text(pid(), String.t()) :: :ok
  def send_text(socket, payload), do: heard(socket, {:text, payload})

  @spec ping(pid()) :: :ok
  def ping(socket), do: heard(socket, :ping)

  @spec close(pid()) :: :ok
  def close(socket), do: heard(socket, :closed)

  @doc false
  @spec heard(pid(), term()) :: :ok
  def heard(socket, what), do: notify({:vendor_heard, socket, what})

  # It ends with the session that owns it, so a test leaves no process behind.
  defp open(parent, ref) do
    socket =
      spawn(fn ->
        monitor = Process.monitor(parent)

        receive do
          {:DOWN, ^monitor, :process, ^parent, _reason} -> :ok
        end
      end)

    notify({:vendor_open, ref, socket})
    socket
  end

  # A session outlives its test by a moment, and its last words then have no
  # one to go to.
  defp notify(message) do
    case Process.whereis(@observer) do
      nil -> :ok
      observer -> send(observer, message)
    end

    :ok
  end
end
