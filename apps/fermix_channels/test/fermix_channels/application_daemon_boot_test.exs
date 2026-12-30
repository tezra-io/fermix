defmodule FermixChannels.ApplicationDaemonBootTest do
  # BOOT-3 (`tla/specs/engine_boot`): the channels application starts after
  # core's tree, so a source run (`iex -S mix`, `mix run`, `mix phx.server`)
  # reaches it, beside the home's daemon or not. Its transports, its links to
  # another computer, the enrollment window and its boot sweep are the
  # daemon's work, so a boot that is not the daemon's starts none of them and
  # holds none for setup, as core's tree ends at `MainAgent`; the daemon's own
  # boot, `mix fermix.dev` included, starts every one.
  #
  # Each case reads the real plan (`Application.boot_plan/4`) for the boot it
  # names, and one reads the tree this suite's own boot started.
  #
  # async: false: the transports are read from channel settings in
  # application environment, which these cases set, and one case sets the
  # daemon socket's switch.
  use ExUnit.Case, async: false

  alias FermixChannels.Application, as: ChannelsApplication
  alias FermixCore.Application, as: CoreApplication

  @ready %{status: :ready, failures: []}
  @setup_required %{status: :setup_required, failures: [%{component: "channel"}]}

  @transports [
    FermixChannels.Channels.Telegram.Poller,
    FermixChannels.Channels.Discord.Gateway,
    FermixChannels.Channels.Slack.SocketMode,
    FermixChannels.Channels.Acp.Supervisor
  ]

  # Each the daemon's in the role that starts it.
  @primary_daemon_only [
    FermixChannels.Home.Enrollment,
    FermixChannels.Accessories.Supervisor,
    FermixChannels.Companion.CodeDispatcher,
    FermixChannels.Voice.CallRowSweep,
    FermixChannels.Companion.ApprovalBackfill
  ]
  @device_daemon_only [
    FermixChannels.Desktop.DeviceSupervisor,
    FermixChannels.Channels.IMessage.Bridge
  ]
  @candidate_daemon_only [FermixChannels.Home.CandidateSupervisor]

  @daemon_only @transports ++
                 @primary_daemon_only ++ @device_daemon_only ++ @candidate_daemon_only

  # Started by every boot, and serving its socket in the daemon's alone.
  @sockets [FermixChannels.Companion.Supervisor, FermixChannels.BrowserHost.Supervisor]

  setup do
    keys = [:telegram, :discord, :slack, :acp]
    saved = for key <- keys, do: {key, Application.fetch_env(:fermix_channels, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:fermix_channels, key, value)
          :error -> Application.delete_env(:fermix_channels, key)
        end
      end
    end)

    Application.put_env(:fermix_channels, :telegram, enabled: true, owner_user_id: "111")
    Application.put_env(:fermix_channels, :discord, enabled: true, owner_user_id: "222")

    Application.put_env(:fermix_channels, :slack,
      enabled: true,
      mode: :socket,
      owner_user_id: "333"
    )

    Application.put_env(:fermix_channels, :acp, enabled: true)
    :ok
  end

  defp plan(readiness, role, daemon?),
    do: ChannelsApplication.boot_plan(readiness, "boot-epoch", role, daemon?)

  defp modules(children), do: Enum.map(children, &module/1)

  defp module(%{start: {module, _function, _args}}), do: module
  defp module({module, _arg}), do: module
  defp module(module) when is_atom(module), do: module

  defp serves?(children, module) do
    {^module, opts} = Enum.find(children, &match?({^module, _opts}, &1))
    Keyword.fetch!(opts, :serve?)
  end

  describe "a boot that is not the daemon's" do
    test "starts no transport, no link, no enrollment window and no boot sweep" do
      for role <- [:primary, :device, :candidate] do
        started = modules(plan(@ready, role, false).children)

        for module <- @daemon_only do
          refute module in started,
                 "a #{role} boot that is not the daemon's starts #{inspect(module)}"
        end
      end
    end

    test "serves no socket" do
      children = plan(@ready, :primary, false).children

      for module <- @sockets do
        refute serves?(children, module),
               "a boot that is not the daemon's serves #{inspect(module)}"
      end
    end

    # A held transport asks for the restart that would start it, and no
    # restart of a boot that is not the daemon's starts one.
    test "holds no transport for setup, so it never waits for a restart" do
      for role <- [:primary, :device, :candidate] do
        assert plan(@setup_required, role, false).held == []
      end
    end

    test "starts what the daemon's starts less the daemon's own work, in the same order" do
      for role <- [:primary, :device, :candidate] do
        daemon = modules(plan(@ready, role, true).children)
        other = modules(plan(@ready, role, false).children)

        assert other == Enum.reject(daemon, &(&1 in @daemon_only))
      end
    end
  end

  describe "the daemon's boot" do
    test "starts every enabled transport, the enrollment window and the boot sweep" do
      children = plan(@ready, :primary, true).children

      for module <- @transports ++ @primary_daemon_only do
        assert module in modules(children), "the daemon's boot lost #{inspect(module)}"
      end

      for module <- @sockets do
        assert serves?(children, module), "the daemon's boot does not serve #{inspect(module)}"
      end
    end

    test "starts the links of a device and of a candidate" do
      for module <- @device_daemon_only do
        assert module in modules(plan(@ready, :device, true).children)
      end

      assert modules(plan(@ready, :candidate, true).children) == @candidate_daemon_only
    end

    test "holds for setup what a finished setup would start" do
      held = plan(@setup_required, :primary, true).held

      for module <- @transports do
        assert module in held, "the daemon's boot does not hold #{inspect(module)} for setup"
      end
    end

    # What `fermix run`, the app's engine and `mix fermix.dev` turn on before
    # any application starts, in any build but a test's, makes the boot the
    # daemon's: the one answer the channels application and core's tree ask.
    test "is the boot of any build but a test's whose daemon socket is on" do
      saved = Application.fetch_env(:fermix_core, :daemon_socket_enabled)

      on_exit(fn ->
        case saved do
          {:ok, value} -> Application.put_env(:fermix_core, :daemon_socket_enabled, value)
          :error -> Application.delete_env(:fermix_core, :daemon_socket_enabled)
        end
      end)

      Application.put_env(:fermix_core, :daemon_socket_enabled, true)
      assert CoreApplication.daemon_boot?(:dev)
      assert CoreApplication.daemon_boot?(:prod)
      refute CoreApplication.daemon_boot?(:test)

      Application.put_env(:fermix_core, :daemon_socket_enabled, false)
      refute CoreApplication.daemon_boot?(:dev)
      refute CoreApplication.daemon_boot?(:prod)
    end
  end

  # The tree this suite's boot really started, which is no daemon's.
  test "this suite's own channels tree runs none of the daemon's children" do
    started =
      for {id, _pid, _type, _modules} <- Supervisor.which_children(FermixChannels.Supervisor),
          do: id

    refute CoreApplication.daemon_boot?()

    for module <- @daemon_only do
      refute module in started, "this suite's tree runs the daemon's #{inspect(module)}"
    end

    assert FermixChannels.Gateway.QueueSupervisor in started
    assert ChannelsApplication.held_at_boot() == []
  end
end
