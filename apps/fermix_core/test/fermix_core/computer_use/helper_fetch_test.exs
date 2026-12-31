defmodule FermixCore.ComputerUse.HelperFetchTest do
  @moduledoc """
  A missing screen helper is fetched while the engine already answers, and the
  two that would not ask for it themselves are told once it is here.
  """

  # async: false: the socket case names its own home in the environment and
  # turns the daemon's socket on in the application's, and one case asserts a
  # log line.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fermix.CLI.Daemon
  alias Fermix.CLI.Daemon.Client
  alias FermixCore.Application, as: CoreApplication
  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerUse.HelperActions
  alias FermixCore.ComputerUse.HelperFetch
  alias FermixCore.Net.Egress
  alias FermixTestSupport.SafeRm

  # How long a client waits for the daemon's reply, as in the daemon's own suite.
  @reply_ms 10_000

  # Each stands in for `SidecarInstaller`, so no case touches the network.
  defmodule Missing do
    def installed?, do: false
    def install, do: {:ok, "/invented/compux"}
  end

  defmodule Present do
    def installed?, do: true
    def install, do: raise("a helper that is here is not fetched")
  end

  defmodule Unreachable do
    def installed?, do: false
    def install, do: {:error, :network_unreachable}
  end

  # A slow line: the fetch says it began and ends when the test says so.
  defmodule Slow do
    def installed?, do: false

    def install do
      test = Application.fetch_env!(:fermix_core, :helper_fetch_test_pid)
      send(test, {:fetching, self()})

      receive do
        :arrived -> {:ok, "/invented/compux"}
      end
    end
  end

  defp reading(actions), do: %{actions: actions, input_methods: ~w(foreground_hid)}

  defp fetch_opts(installer, more) do
    test = self()

    Keyword.merge(
      [
        wanted?: true,
        installer: installer,
        read: fn -> {:ok, reading(~w(screenshot windows))} end,
        offers_changed: fn ->
          send(test, :offers_changed)
          :ok
        end
      ],
      more
    )
  end

  defp assert_received_if(true), do: assert_received(:offers_changed)
  defp assert_received_if(false), do: refute_received(:offers_changed)

  defp put_core_env(key, value) do
    before = Application.fetch_env(:fermix_core, key)
    Application.put_env(:fermix_core, key, value)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:fermix_core, key, value)
        :error -> Application.delete_env(:fermix_core, key)
      end
    end)
  end

  describe "who is told" do
    setup do
      %{actions: start_supervised!({HelperActions, read_at_boot?: false})}
    end

    test "a helper that came is read, and what it offers is told before the offers", %{
      actions: actions
    } do
      test = self()

      offers_changed = fn ->
        send(test, {:offered, HelperActions.offered(actions)})
        :ok
      end

      opts = fetch_opts(Missing, actions: actions, offers_changed: offers_changed)

      assert HelperFetch.run(opts) == :ok
      assert_received {:offered, ~w(screenshot windows)}
    end

    test "nobody is told when none is wanted, one is here, or none came", %{actions: actions} do
      before = HelperActions.reading(actions)

      for {installer, wanted?} <- [{Missing, false}, {Present, true}, {Unreachable, true}] do
        opts = fetch_opts(installer, actions: actions, wanted?: wanted?)
        capture_log(fn -> assert HelperFetch.run(opts) == :ok end)

        refute_received :offers_changed
        assert HelperActions.reading(actions) == before
      end
    end

    test "a linked computer fetches it by the switch that lets its server use the screen", %{
      actions: actions
    } do
      put_core_env(:computer_use, enabled: false)
      put_core_env(:computer_history, enabled: false)

      for {on, told?} <- [{[], false}, {[:computer_use], true}] do
        put_core_env(:computer, Switches.only(on))
        opts = Missing |> fetch_opts(actions: actions, role: :device) |> Keyword.delete(:wanted?)

        assert HelperFetch.run(opts) == :ok
        assert_received_if(told?)
      end
    end

    test "a helper that came and says nothing is logged, and the offers are still told", %{
      actions: actions
    } do
      before = HelperActions.reading(actions)
      read = fn -> {:error, {:sidecar_exited, 1}} end

      log =
        capture_log(fn ->
          assert HelperFetch.run(fetch_opts(Missing, actions: actions, read: read)) == :ok
        end)

      assert log =~ "did not say which actions it offers"
      assert log =~ "sidecar_exited"
      assert_received :offers_changed
      assert HelperActions.reading(actions) == before
    end
  end

  # `fermix upgrade` gives the new version ten seconds to answer `hello` on the
  # control socket before it goes back to the old one. The helper used to be
  # fetched before that socket opened, so on a slow line every upgrade of a home
  # with computer use on went back.
  describe "the control socket" do
    setup do
      home =
        Path.join(System.tmp_dir!(), "fermix-helper-fetch-#{System.unique_integer([:positive])}")

      File.mkdir_p!(home)
      previous = System.get_env("FERMIX_HOME")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        if previous,
          do: System.put_env("FERMIX_HOME", previous),
          else: System.delete_env("FERMIX_HOME")

        SafeRm.rm_rf(home)
      end)

      put_core_env(:daemon_socket_enabled, true)
      put_core_env(:helper_fetch_test_pid, self())
      %{socket_path: Path.join(home, "fermix.sock")}
    end

    for role <- [:primary, :device] do
      test "a #{role} answers while the helper is still being fetched", %{
        socket_path: socket_path
      } do
        started = in_tree_order(unquote(role), [Daemon, HelperFetch])
        assert started == [Daemon, HelperFetch]

        opts = %{
          Daemon => [
            name: :"helper_fetch_daemon_#{System.unique_integer([:positive])}",
            socket_path: socket_path,
            task_supervisor: start_supervised!(Task.Supervisor),
            management_opts: management_opts()
          ],
          HelperFetch =>
            fetch_opts(Slow, actions: start_supervised!({HelperActions, read_at_boot?: false}))
        }

        children = Enum.map(started, &{&1, Map.fetch!(opts, &1)})

        start_supervised!(%{
          id: :engine,
          start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
          type: :supervisor
        })

        assert_receive {:fetching, fetch}

        assert {:ok, %{"engine" => %{"engine_id" => "fermix-engine-test"}}} =
                 Client.request_v1("hello", %{}, socket_path: socket_path, timeout: @reply_ms)

        refute_received :offers_changed
        send(fetch, :arrived)
        assert_receive :offers_changed
      end
    end
  end

  # These children of the tree the home's daemon starts, in its own order.
  defp in_tree_order(role, modules) do
    []
    |> Egress.new()
    |> CoreApplication.supervision_children(role, true)
    |> Enum.map(&module/1)
    |> Enum.filter(&(&1 in modules))
  end

  defp module(%{start: {module, _function, _args}}), do: module
  defp module({module, _arg}), do: module
  defp module(module) when is_atom(module), do: module

  defp management_opts do
    identity = %{
      "engine_id" => "fermix-engine-test",
      "product_version" => "1.2.3",
      "build_id" => nil,
      "source_commit" => nil,
      "distribution_identity" => "standalone",
      "artifact_target" => nil,
      "architecture" => "arm64",
      "pid" => "4321"
    }

    [identity_provider: fn -> {:ok, identity} end, endpoint_opts: [port: 4041]]
  end
end
