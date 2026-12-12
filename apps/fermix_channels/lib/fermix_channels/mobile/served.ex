defmodule FermixChannels.Mobile.Served do
  @moduledoc """
  Whom the device transport serves, and the one process that brings it there.

  `Mobile.Supervisor` carries two kinds of device (M75 §3): the owner's
  phones, and the home's computers, which reach the home by no other
  carrier. The phone channel's two switches are a phone's alone:

  | Who | Served while |
  | --- | --- |
  | phones | `[fermix_channels.mobile] enabled` is on (`phones?/1`) |
  | phones on the rail | that, and `[fermix_channels.mobile] iroh` (`remote_phones?/1`) |
  | the home's computers | the home has one to serve (`computers?/1`) |

  A home has a computer to serve while its trust store holds one
  (`kind: :desktop`), while it holds a server as a candidate
  (`FermixCore.Home.Candidates`), or while its enrollment window can still
  admit one (`FermixChannels.Home.Enrollment.admitting?/1`). A store or a
  candidates file that cannot be read cannot say there is none, so it reads
  as one: the subtree's own admission then refuses the store by name.

  What runs follows from those three answers and from nothing else:

  - the subtree, while anyone is served (`anyone?/1`);
  - the phone's own carriers, the listener and its announcement, while
    phones are;
  - the rail, while it serves a phone from anywhere or a computer
    (`rail?/1`).

  So neither phone switch ends a computer's session, a home with no phone
  moves to a server and takes computers, and a rail kept up for a computer
  admits no phone the switches keep out (`Mobile.Session`, which the rail
  hands `remote_phones?/1`).

  Every start reads its answer here (`starts?/1`, a child's `:switch`), the
  subtree's and each carrier's, so a restart its supervisor makes lands
  where an alignment would.

  ## The process

  The answers change while the daemon runs: a settings write moves a switch,
  the enrollment window opens and ends, a computer is removed. Each of those
  asks this process to align (`align/1`, or `changed/1` where the caller
  must not wait), and it runs `Mobile.Supervisor.align/1` for one of them
  at a time, each reading the answers afresh. So two changes at once never
  leave the transport at the older one's answer. It holds nothing: a
  restart loses nothing.

  Primary only (`FermixCore.Home.Role`), as the subtree it aligns is. Test
  seam: `:align`, a 0-arity stand-in for the subtree's own.
  """

  use GenServer

  require Logger

  alias FermixChannels.Home.Enrollment
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor
  alias FermixCore.Home.Candidates
  alias FermixCore.Setup.ConfigStore

  # Stopping the rail waits for its helper (10 s) and its streams; starting
  # the subtree reads the trust store and the identity. Past this the
  # subtree's supervisor is not answering at all.
  @align_timeout_ms 60_000

  @typedoc "The switches a registered subtree's starts read, each 0-arity."
  @type switches :: %{
          anyone: (-> boolean()),
          phones: (-> boolean()),
          remote_phones: (-> boolean()),
          rail: (-> boolean())
        }

  # -- whom ------------------------------------------------------------------

  @doc "Whether phones are served: the phone channel's switch."
  @spec phones?(keyword()) :: boolean()
  def phones?(config \\ config()) when is_list(config),
    do: Keyword.get(config, :enabled, false) == true

  @doc """
  Whether phones are served on the rail: the phone channel's switch and its
  reach from anywhere, which is on unless set off.
  """
  @spec remote_phones?(keyword()) :: boolean()
  def remote_phones?(config \\ config()) when is_list(config),
    do: phones?(config) and Keyword.get(config, :iroh, true) == true

  @doc "Whether the home at `root` has a computer to serve."
  @spec computers?(Path.t()) :: boolean()
  def computers?(root) when is_binary(root) and root != "",
    do: paired_computer?(root) or candidate?(root) or Enrollment.admitting?(root)

  @doc "Whether the subtree runs: someone is served."
  @spec anyone?(Path.t(), keyword()) :: boolean()
  def anyone?(root, config \\ config()) when is_binary(root) and is_list(config),
    do: phones?(config) or computers?(root)

  @doc "Whether the rail runs: it serves a phone from anywhere, or a computer."
  @spec rail?(Path.t(), keyword()) :: boolean()
  def rail?(root, config \\ config()) when is_binary(root) and is_list(config),
    do: remote_phones?(config) or computers?(root)

  @doc """
  The switches the channels application gives the subtree it registers
  (`Mobile.Supervisor.boot_child/1`): the running config's and this engine's
  home, read at every start.
  """
  @spec switches() :: switches()
  def switches do
    %{
      anyone: fn -> anyone?(ConfigStore.fermix_home()) end,
      phones: &phones?/0,
      remote_phones: &remote_phones?/0,
      rail: fn -> rail?(ConfigStore.fermix_home()) end
    }
  end

  @doc """
  Whether a child given `opts` starts: its `:switch` says so, read now. A
  child given none always starts, as a test starts one.
  """
  @spec starts?(keyword()) :: boolean()
  def starts?(opts) when is_list(opts) do
    case Keyword.get(opts, :switch) do
      nil -> true
      switch when is_function(switch, 0) -> switch.() == true
      other -> raise ArgumentError, ":switch must be a zero-arity function, got #{inspect(other)}"
    end
  end

  defp config, do: Application.get_env(:fermix_channels, :mobile, [])

  defp paired_computer?(root) do
    case DeviceStore.list(root: root) do
      {:ok, devices} -> Enum.any?(devices, &(&1.kind == :desktop))
      {:error, _reason} -> true
    end
  end

  defp candidate?(root) do
    case Candidates.list(root, DateTime.utc_now()) do
      {:ok, held} ->
        held != []

      {:error, reason} ->
        Logger.warning(
          "the device transport stays up for a candidate it cannot rule out: " <>
            Candidates.error_sentence(reason)
        )

        true
    end
  end

  # -- the process -----------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Brings the transport to whom the home serves now and answers what that left
  running (`Mobile.Supervisor.align/1`); `{:error, :not_ready}` where no
  subtree is registered.
  """
  @spec align(GenServer.server()) ::
          {:ok, MobileSupervisor.alignment()} | {:error, :not_ready | term()}
  def align(server \\ __MODULE__), do: GenServer.call(server, :align, @align_timeout_ms)

  @doc """
  `align/1` for a caller that must not wait on the transport: the enrollment
  window, whose own sessions the transport may be ending. What it could not
  do is said in the log.
  """
  @spec changed(GenServer.server()) :: :ok
  def changed(server \\ __MODULE__), do: GenServer.cast(server, :align)

  @impl true
  def init(opts),
    do: {:ok, %{align: Keyword.get(opts, :align, &MobileSupervisor.align/0)}}

  @impl true
  def handle_call(:align, _from, state), do: {:reply, state.align.(), state}

  @impl true
  def handle_cast(:align, state) do
    case state.align.() do
      {:ok, _alignment} ->
        :ok

      # No subtree is registered (setup is not finished, or the boot is not
      # the daemon's: a source run, a test tree): there is nothing to bring
      # anywhere, and its next start reads the answers itself.
      {:error, :not_ready} ->
        :ok

      {:error, reason} ->
        Logger.error("the device transport could not be aligned: #{inspect(reason)}")
    end

    {:noreply, state}
  end
end
