defmodule FermixCore.ComputerUse.WindowPickerTest do
  @moduledoc """
  The helper's half of window control in a call (M119 sections 04 and 06):
  the list of windows the owner may pick from, read fresh from a helper of its
  own with read-only requests only, and the bind of the one picked on the
  scope's own session, its app checked on what the helper bound.

  Every reply is the window-control double's (`FermixTestSupport.
  WindowControlDouble`); nothing reaches a real helper. async: false, because
  the computer-use tree (its registry, `OperatorStop`) is one per VM.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.ComputerUse.WindowPicker
  alias FermixTestSupport.WindowControlDouble, as: Double

  @scope "b0c4e1d2-7a8f-4c3b-9e6d-5f4a3b2c1d0e"
  @call_id "voice_live:41"
  @fixture %{helper_id: 4242, app: "WindowControlFixture", title: "Window Control Fixture"}

  # A surface policy that admits every app, so a test can tell the policy's
  # filter from the list's own rule that Fermix's windows are never listed.
  defmodule AdmitEveryApp do
    def admits_any?, do: true
    def for_target(%{"app" => app}) when is_binary(app), do: {:ok, %{app: app}}
    def for_target(_target), do: :none
  end

  # A helper that cannot start.
  defmodule NoHelper do
    def start(_opts), do: {:error, :enoent}
    def stop(_handle), do: :ok
  end

  setup do
    world = start_supervised!(Double.child_spec(self()))
    owner = start_supervised!(%{id: :owner, start: {Agent, :start_link, [fn -> nil end]}})
    start_supervised!(CuSupervisor)
    %{world: world, owner: owner, config: Config.normalize(enabled: true)}
  end

  defp row(id, app, title), do: %{"id" => id, "app" => app, "title" => title, "focused" => false}

  defp bind(ctx, opts \\ []) do
    [
      config: ctx.config,
      scope: @scope,
      owner: ctx.owner,
      window_id: Double.window_id(),
      turn: "#{@call_id}:window_control:1",
      call_id: @call_id,
      driver: Double.driver(ctx.world)
    ]
    |> Keyword.merge(opts)
    |> WindowPicker.bind()
  end

  describe "the list" do
    test "holds the windows of the apps this build admits, front to back, read-only", ctx do
      Double.update(ctx.world, fn world ->
        rows = [
          row(13, "Invented Notes", "Groceries"),
          row(14, "WindowControlFixture", nil),
          row("15", "WindowControlFixture", "an id that is not the helper's")
        ]

        %{world | windows: rows}
      end)

      assert {:ok, windows} = WindowPicker.list(driver: Double.driver(ctx.world))
      assert windows == [@fixture, %{helper_id: 14, app: "WindowControlFixture", title: ""}]
      assert Double.actions(ctx.world) == ["probe", "windows"]
    end

    test "never holds Fermix's own windows, whatever the policy admits", ctx do
      Double.update(ctx.world, fn world ->
        rows = [
          row(11, "Fermix", "Pet"),
          row(12, "Fermix Computer Use", "Badge"),
          row(13, "Invented Notes", "Groceries")
        ]

        %{world | windows: rows}
      end)

      assert {:ok, windows} =
               WindowPicker.list(driver: Double.driver(ctx.world), policy: AdmitEveryApp)

      assert Enum.map(windows, & &1.helper_id) == [4242, 13]
      refute Enum.any?(windows, &WindowPicker.own?/1)
    end

    test "holds at most the helper's own cap, the front-most first", ctx do
      rows = for id <- 1..50, do: row(id, "WindowControlFixture", "Order #{4400 + id}")
      Double.update(ctx.world, &%{&1 | windows: rows})

      assert {:ok, windows} = WindowPicker.list(driver: Double.driver(ctx.world))
      assert length(windows) == WindowPicker.max_windows()
      assert WindowPicker.max_windows() == 40
      assert hd(windows) == @fixture
    end

    test "an empty list is a list", ctx do
      Double.update(ctx.world, &%{&1 | app: "Invented Notes"})

      assert {:ok, []} = WindowPicker.list(driver: Double.driver(ctx.world))
    end

    test "says Screen Recording is missing, and asks for no windows", ctx do
      Double.update(ctx.world, &%{&1 | screen_capture: false})

      assert {:error, :screen_recording_missing} =
               WindowPicker.list(driver: Double.driver(ctx.world))

      assert Double.actions(ctx.world) == ["probe"]
    end

    test "a helper that does not answer, or does not start, is unavailable", ctx do
      Double.script(ctx.world, fn
        %{"action" => "windows"}, _count -> {:reply, {:error, :timeout}}
        _request, _count -> :default
      end)

      log =
        capture_log(fn ->
          assert {:error, :helper_unavailable} =
                   WindowPicker.list(driver: Double.driver(ctx.world))

          assert {:error, :helper_unavailable} = WindowPicker.list(driver: {NoHelper, []})
        end)

      assert log =~ "did not list its windows: timeout"
      assert log =~ "did not start to list windows: enoent"
    end
  end

  describe "the bind" do
    test "binds the window by the helper's id on the scope's own session", ctx do
      assert {:ok, %{session: session, target: target}} = bind(ctx)
      assert target == %{app: "WindowControlFixture", title: "Window Control Fixture"}
      assert {:ok, ^session} = SessionManager.scope_session(@scope)
      assert Double.actions(ctx.world) == ["probe", "hello", "windows", "select_target"]

      assert :ok = WindowPicker.release(@scope)
      assert :error = SessionManager.scope_session(@scope)
      assert :ok = WindowPicker.release(@scope)
    end

    test "a window no longer listed is gone, and no session is left", ctx do
      assert {:error, :window_gone} = bind(ctx, window_id: 99)
      assert :error = SessionManager.scope_session(@scope)
    end

    test "a listed window the helper cannot select is gone", ctx do
      Double.update(ctx.world, &%{&1 | windows: [row(77, "WindowControlFixture", "Order 4418")]})

      assert {:error, :window_gone} = bind(ctx, window_id: 77)
      assert :error = SessionManager.scope_session(@scope)
    end

    test "a bound window whose app this build does not admit is let go", ctx do
      Double.update(ctx.world, &%{&1 | app: "Invented Notes"})

      assert {:error, :app_not_approved} = bind(ctx)
      assert :error = SessionManager.scope_session(@scope)
    end

    test "Computer Use off binds nothing", ctx do
      assert {:error, :computer_use_off} = bind(ctx, config: Config.normalize(enabled: false))
      assert Double.actions(ctx.world) == []
    end
  end
end
