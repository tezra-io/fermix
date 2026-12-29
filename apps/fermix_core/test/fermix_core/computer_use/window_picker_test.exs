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

  # A row as the helper lists it (protocol 13), its process proving nothing.
  defp row(id, app, title),
    do: %{"id" => id, "app" => app, "title" => title, "focused" => false, "identity" => nil}

  defp list(ctx), do: WindowPicker.list(driver: Double.driver(ctx.world))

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
          row("15", "WindowControlFixture", "an id that is not the helper's"),
          # a row that says nothing of its identity is no word that none was proved
          Map.delete(row(16, "WindowControlFixture", "Order 4416"), "identity")
        ]

        %{world | windows: rows}
      end)

      assert {:ok, windows} = WindowPicker.list(driver: Double.driver(ctx.world))
      assert windows == [@fixture, %{helper_id: 14, app: "WindowControlFixture", title: ""}]
      assert Double.actions(ctx.world) == ["probe", "windows"]

      # The listing a semantic binding binds from (compux protocol 13): every
      # display's windows, read from the window server alone, nothing captured.
      assert [_probe, %{"action" => "windows", "mode" => "semantic"} = listing] =
               Double.requests(ctx.world)

      refute Map.has_key?(listing, "display")
      assert Double.captures(ctx.world) == 0
    end

    test "holds Finder's windows by the identity their process proved, never by the name", ctx do
      apple = %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}
      signed = %{"bundle_id" => "com.apple.finder", "team_id" => "A1B2C3D4E5", "apple" => false}

      Double.update(ctx.world, fn world ->
        rows = [
          Map.put(row(21, "Finder", "Quarterly plan.pdf Info"), "identity", apple),
          Map.put(row(22, "Finder", "Lookalike Info"), "identity", signed),
          Map.put(row(23, "Finder", "Unproven Info"), "identity", nil)
        ]

        %{world | windows: rows}
      end)

      assert {:ok, windows} = list(ctx)

      assert windows == [
               @fixture,
               %{helper_id: 21, app: "Finder", title: "Quarterly plan.pdf Info"}
             ]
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

    # A helper without Accessibility lists windows but reaches no window's
    # controls: the list still answers, and the log says why a pick from it
    # will be refused, naming no window.
    test "a helper without Accessibility is logged as the list reads, naming no window", ctx do
      granted = capture_log(fn -> assert {:ok, [_]} = list(ctx) end)
      refute granted =~ "no Accessibility"

      Double.update(ctx.world, &%{&1 | input_control: false})
      log = capture_log(fn -> assert {:ok, [@fixture]} = list(ctx) end)

      assert log =~ "the helper has no Accessibility"
      refute log =~ "Window Control Fixture"
      refute log =~ "WindowControlFixture"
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

    # What decides is the identity the bound window's process proved, as the
    # helper's `select_target` reply says it and the scope's session keeps it.
    test "a bound window is admitted by the identity its process proved, not its name", ctx do
      finder = %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}
      Double.update(ctx.world, &%{&1 | app: "Finder", identity: finder})

      assert {:ok, %{target: %{app: "Finder"}}} = bind(ctx)
      assert :ok = WindowPicker.release(@scope)

      lookalike = %{
        "bundle_id" => "local.invented.fixture",
        "team_id" => "Q7W3E5R9T1",
        "apple" => false
      }

      Double.update(ctx.world, &%{&1 | app: "WindowControlFixture", identity: lookalike})

      assert {:error, :app_not_approved} = bind(ctx)
      assert :error = SessionManager.scope_session(@scope)
    end

    # compux protocol 13: a semantic selection whose window's controls do not
    # answer binds nothing. The wire has no word for it but helper_unavailable;
    # the log says why from the helper's own probe, never the helper's words,
    # which name the window.
    test "a window whose controls do not answer is unavailable, its code logged untitled",
         ctx do
      Double.script(ctx.world, fn
        %{"action" => "select_target"} = request, _count ->
          {:reply, Double.refusal(ctx.world, "ax_binding_unavailable", request)}

        _request, _count ->
          :default
      end)

      log = capture_log(fn -> assert {:error, :helper_unavailable} = bind(ctx) end)

      assert :error = SessionManager.scope_session(@scope)
      assert log =~ "could not be bound: ax_binding_unavailable"
      refute log =~ "Window Control Fixture"
      refute log =~ "WindowControlFixture"
      # The cause is the list's to log: the bind starts no helper of its own.
      assert Double.actions(ctx.world) |> Enum.count(&(&1 == "probe")) == 1

      selections = Enum.filter(Double.requests(ctx.world), &(&1["action"] == "select_target"))
      assert Enum.all?(selections, &(&1["mode"] == "semantic"))
    end

    test "Computer Use off binds nothing", ctx do
      assert {:error, :computer_use_off} = bind(ctx, config: Config.normalize(enabled: false))
      assert Double.actions(ctx.world) == []
    end
  end
end
