defmodule Fermix.CLI.Doctor.ChecksTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Fermix.CLI.Doctor.Checks
  alias FermixCore.Acp.Identity
  alias FermixCore.Acp.IdentityStore
  alias FermixCore.Auth.Store
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Net.Egress
  alias FermixCore.Setup.ConfigStore

  # Published NIP-19 vector (derived in nostr/key_test.exs). The nsec is here so
  # the doctor assertions can prove key material never reaches an operator row.
  @identity_nsec "nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5"
  @identity_hex "7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e"
  @identity_npub "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"

  # The origin `Fermix.CLI.Upgrade.Manifest` pins artifact URLs to — the exact
  # base `scripts/release/build_releases_json.sh` emits. An off-origin fixture is
  # refused at parse time, which downgrades every integrity verdict below to a
  # "could not fetch manifest" warn: the checks would go green on a manifest
  # nobody parsed instead of on the sha comparison they exist to make.
  @release_base "https://github.com/tezra-io/fermix/releases/download/v1.0.0"

  defmodule AppBuildInfo do
    def app_engine?, do: true
    def linux_package?, do: false
  end

  defmodule PackagedBuildInfo do
    def app_engine?, do: false
    def linux_package?, do: true

    def public_identity do
      %{
        "engine_id" => "fermix-core",
        "product_version" => "1.2.3",
        "build_id" => "release-9",
        "source_commit" => String.duplicate("a", 40),
        "distribution_identity" => "linux_package",
        "artifact_target" => "linux_x86_64",
        "architecture" => "x86_64"
      }
    end
  end

  defmodule StandaloneBuildInfo do
    def app_engine?, do: false
    def linux_package?, do: false

    def public_identity do
      %{
        "engine_id" => "fermix-core",
        "product_version" => "0.5.7",
        "build_id" => nil,
        "source_commit" => nil,
        "distribution_identity" => "standalone",
        "artifact_target" => nil,
        "architecture" => "arm64"
      }
    end
  end

  # `Checks.service_unit/1` calls `service.status/1`; these two stand in for
  # `Fermix.CLI.Service` so every packaged state is reachable without a host
  # service manager.
  defmodule AnsweringService do
    def status(_opts), do: {:ok, Process.get(:fake_service_status)}
  end

  defmodule RefusingService do
    def status(_opts), do: {:error, :user_manager_unreachable}
  end

  defmodule HealthyChannel do
    def health_check(_opts), do: {:ok, %{detail: "healthy ok", latency_ms: 1}}
  end

  defmodule BrokenChannel do
    def health_check(_opts), do: {:error, {:auth_failed, "bad credential"}}
  end

  describe "workspace_layout/0" do
    test "ok when FERMIX_HOME directories exist" do
      result = Checks.workspace_layout()
      assert result.name == "workspace"
      assert result.status in [:ok, :warn]
      assert is_binary(result.detail)
    end
  end

  # M91 E3: the StackChan link. Off is fine; on, it needs a Mac primary and
  # the packaged serial helper, which doctor finds without opening any port.
  describe "accessories/1" do
    setup do
      dir = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-accessories")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      helper = Path.join(dir, "fermix_serial")
      %{helper: helper}
    end

    defp accessories(overrides) do
      Checks.accessories(
        Keyword.merge([enabled?: true, os_type: {:unix, :darwin}, role: :primary], overrides)
      )
    end

    test "off, it is a quiet row", %{helper: helper} do
      assert %{name: "accessories", status: :ok, detail: "StackChan is off"} =
               accessories(enabled?: false, helper_path: helper)
    end

    test "on with the helper packaged and executable, it is ready", %{helper: helper} do
      File.write!(helper, "#!/bin/sh\n")
      File.chmod!(helper, 0o755)

      assert %{status: :ok, detail: detail} = accessories(helper_path: helper)
      assert detail =~ "USB serial helper"
    end

    test "on with the helper missing, or not executable, it fails naming the path",
         %{helper: helper} do
      assert %{status: :fail, detail: missing} = accessories(helper_path: helper)
      assert missing =~ helper

      File.write!(helper, "not a program")
      File.chmod!(helper, 0o644)
      assert %{status: :fail, detail: not_executable} = accessories(helper_path: helper)
      assert not_executable =~ "not executable"
    end

    test "on, but on a computer that is not a Mac that is its own home, it warns",
         %{helper: helper} do
      for overrides <- [[os_type: {:unix, :linux}], [role: :device], [role: :candidate]] do
        assert %{status: :warn, detail: detail} =
                 accessories([helper_path: helper] ++ overrides)

        assert detail =~ "works only on a Mac that is its own home"
      end
    end

    test "a CLI verb with no engine of its own judges no role", %{helper: helper} do
      File.write!(helper, "#!/bin/sh\n")
      File.chmod!(helper, 0o755)
      assert %{status: :ok} = accessories(helper_path: helper, role: nil)
    end
  end

  describe "browser_disclaim/1" do
    test "not required off macOS" do
      result = Checks.browser_disclaim({:unix, :linux})
      assert result.name == "browser"
      assert result.status == :ok
      assert result.detail =~ "not required"
    end

    if match?({:unix, :darwin}, :os.type()) do
      test "reports the built shim on macOS" do
        result = Checks.browser_disclaim()
        assert result.name == "browser"
        # :warn only when the host has no Chrome/Chromium; never :fail with a
        # correctly built shim.
        assert result.status in [:ok, :warn]
        assert result.detail =~ "disclaim shim ready"
      end

      # An operator-authored `[fermix_core.browser]` section can be refused by
      # `Browser.Config.current/0`, and doctor is the command that explains such
      # an install: it must report the row, never die with a MatchError and print
      # nothing (AGENTS.md, the `df`/tree-less-CLI pitfall).
      test "an invalid browser config is a row, not a crashed doctor run" do
        previous = Application.get_env(:fermix_core, :browser)
        on_exit(fn -> restore_env(:fermix_core, :browser, previous) end)

        Application.put_env(:fermix_core, :browser,
          snapshot_default_depth: 12,
          snapshot_max_depth: 4
        )

        result = Checks.browser_disclaim()

        assert result.name == "browser"
        assert result.status == :warn
        assert result.detail =~ "snapshot_default_depth"
      end

      # The same path for a LIST-valued key. `allowed_hosts` was validated
      # nowhere until the canonical-host rule landed, so this is the first key
      # whose refusal is not an integer-range message — doctor must render it
      # with the offending entry, since that entry is the whole fix.
      test "an uncanonical allowed_hosts entry is a row naming the entry" do
        previous = Application.get_env(:fermix_core, :browser)
        on_exit(fn -> restore_env(:fermix_core, :browser, previous) end)

        Application.put_env(:fermix_core, :browser, allowed_hosts: ["münchen.de"])

        result = Checks.browser_disclaim()

        assert result.name == "browser"
        assert result.status == :warn
        assert result.detail =~ "allowed_hosts"
        assert result.detail =~ "münchen.de"
      end
    end

    # `fermix doctor` is the command that explains a broken install, so a shim
    # that RAN AND REFUSED and a shim that could not be run at all must not
    # collapse into one "check failed" line — they have different fixes, and
    # folding distinct failure kinds together is what sends an operator chasing
    # a phantom. Both run on any OS: the shim path is injected.
    @tag :tmp_dir
    test "a refusing shim reports its exit status and its own words", %{tmp_dir: tmp_dir} do
      shim = Path.join(tmp_dir, "disclaim")
      File.write!(shim, "#!/bin/sh\necho 'disclaim api unavailable' >&2\nexit 3\n")
      File.chmod!(shim, 0o755)

      result = Checks.browser_disclaim({:unix, :darwin}, shim)

      assert result.name == "browser"
      assert result.status == :fail
      assert result.detail =~ "exited 3"
      assert result.detail =~ "disclaim api unavailable"
    end

    @tag :tmp_dir
    test "a shim that cannot be run says so, not that it refused", %{tmp_dir: tmp_dir} do
      shim = Path.join(tmp_dir, "disclaim")
      File.write!(shim, "#!/bin/sh\nexit 0\n")
      File.chmod!(shim, 0o644)

      result = Checks.browser_disclaim({:unix, :darwin}, shim)

      assert result.status == :fail
      assert result.detail =~ "could not run"
      refute result.detail =~ "exited"
    end
  end

  # The row a broken sandbox is explained by (OS_SANDBOX_ENFORCEMENT stage B):
  # each answer the probe can give is injected, so every row runs on any OS.
  describe "os_sandbox/2" do
    test "macOS: Seatbelt applies, or every command fails and the row says why" do
      assert %{name: "os sandbox", status: :ok, detail: detail} =
               Checks.os_sandbox({:unix, :darwin}, seatbelt: :ok)

      assert detail =~ "held by the kernel (Seatbelt)"

      refused = {:error, "exit 71: sandbox_apply: Operation not permitted"}
      result = Checks.os_sandbox({:unix, :darwin}, seatbelt: refused)
      assert result.status == :fail
      assert result.detail =~ "sandbox-exec cannot apply a profile here"
      assert result.detail =~ "sandbox_apply: Operation not permitted"
    end

    test "Linux: the Landlock ABI from the floor up, and the refusal below it" do
      for abi <- [3, 6] do
        assert %{status: :ok, detail: detail} =
                 Checks.os_sandbox({:unix, :linux}, landlock: {:ok, abi})

        assert detail == "commands are held by the kernel (Landlock ABI #{abi})"
      end

      below = {:unavailable, "fermix_landlock: Landlock ABI 2 is below 3 (Linux before 6.2)"}

      assert %{status: :fail, detail: detail} =
               Checks.os_sandbox({:unix, :linux}, landlock: {:error, below})

      assert detail =~
               "This computer can't sandbox commands (Landlock is unavailable), so Fermix won't run them"

      assert detail =~ "Landlock ABI 2 is below 3 (Linux before 6.2)"
      assert detail =~ "Fermix needs Linux 6.2 or later with Landlock enabled"

      missing = {:shim_missing, "/opt/fermix/priv/fermix_landlock"}

      assert %{status: :fail, detail: detail} =
               Checks.os_sandbox({:unix, :linux}, landlock: {:error, missing})

      assert detail =~ "Landlock shim is missing at /opt/fermix/priv/fermix_landlock"
    end

    test "not applicable on any other system" do
      assert %{status: :not_applicable} = Checks.os_sandbox({:unix, :freebsd})
    end

    # Fails rather than skips on a Mac that cannot apply a profile (an already
    # sandboxed session): the row is the authoritative check there.
    if match?({:unix, :darwin}, :os.type()) do
      test "this Mac's kernel holds commands" do
        assert %{status: :ok} = Checks.os_sandbox()
      end
    end
  end

  describe "computer_use_permissions/1" do
    test "disabled is a quiet ok" do
      result = Checks.computer_use_permissions({:ok, %{state: :disabled}})
      assert result.name == "computer use"
      assert result.status == :ok
      assert result.detail =~ "disabled"
    end

    # The not-installed row branches on the sidecar target, and the default
    # target is the real host's: compux refuses linux-aarch64 and macos-x86_64,
    # both first-class engine targets and both CI legs. A test of the install
    # offer therefore establishes a supported target instead of reading the
    # machine it happens to run on.
    test "enabled but no sidecar warns to install" do
      result =
        Checks.computer_use_permissions(
          {:ok, %{state: :not_installed}},
          sidecar_target: {:ok, "macos-aarch64"}
        )

      assert result.status == :warn
      assert result.detail =~ "install"
    end

    test "both grants present is ok" do
      probe = probed(screen_capture: true, input_control: true)
      result = Checks.computer_use_permissions({:ok, probe})
      assert result.status == :ok
      assert result.detail =~ "granted"
    end

    test "a probed result surfaces the running compux sidecar version" do
      version = to_string(Application.spec(:compux, :vsn))
      assert version != ""
      probe = probed(screen_capture: true, input_control: true)
      result = Checks.computer_use_permissions({:ok, probe})
      assert result.detail =~ "sidecar compux v#{version}"
    end

    test "the not-installed warning names the version that would install" do
      version = to_string(Application.spec(:compux, :vsn))

      result =
        Checks.computer_use_permissions(
          {:ok, %{state: :not_installed}},
          sidecar_target: {:ok, "macos-aarch64"}
        )

      assert result.detail =~ "installs compux v#{version}"
    end

    test "macOS screen-ok input-denied names the Accessibility pane (the silent-drop case)" do
      probe = probed(screen_capture: true, input_control: false)
      result = Checks.computer_use_permissions({:ok, probe})
      assert result.status == :warn
      assert result.detail =~ "Accessibility"
      assert result.detail =~ "silently dropped"
    end

    test "macOS capture denied names Screen Recording" do
      probe = probed(screen_capture: false, input_control: false)
      result = Checks.computer_use_permissions({:ok, probe})
      assert result.status == :warn
      assert result.detail =~ "Screen Recording"
    end

    # The helper reaches a Wayland screen through GNOME's desktop portal under its
    # own app id, and refuses the route where that cannot be had. The row says what
    # is refused, why, and what remains true, never that the portal is unbuilt, and
    # never instructs an impossible action.
    test "wayland capture names the portal it needs and what still works" do
      probe = probed(platform: "linux", display_server: "wayland", screen_capture: false)
      result = Checks.computer_use_permissions({:ok, probe})

      assert result.status == :warn
      assert result.detail =~ "are not available on this Wayland session"
      assert result.detail =~ "GNOME's desktop portal"
      assert result.detail =~ "xdg-desktop-portal 1.18 or later"
      assert result.detail =~ "Controls still work"
      refute result.detail =~ "does not implement"
      refute result.detail =~ "Wayland is unsupported"
    end

    # One route serves both halves, so this state has no cause of its own to name:
    # the row says only what is missing, and claims nothing about libei.
    test "wayland input alone missing names no unbuilt mechanism" do
      probe =
        probed(
          platform: "linux",
          display_server: "wayland",
          screen_capture: true,
          input_control: false
        )

      result = Checks.computer_use_permissions({:ok, probe})

      assert result.status == :warn
      assert result.detail =~ "input control is not available (linux/wayland)"
      refute result.detail =~ "libei"
      refute result.detail =~ "does not implement"
    end

    # On GNOME Wayland the portal asks the person on the first pixel action, so a
    # route that serves both halves is available, not granted.
    test "wayland with the portal route says the person is asked, not that it is granted" do
      probe =
        probed(
          platform: "linux",
          display_server: "wayland",
          screen_capture: true,
          input_control: true
        )

      result = Checks.computer_use_permissions({:ok, probe})

      assert result.status == :ok
      assert result.detail =~ "desktop portal, which asks the person on first use"
      refute result.detail =~ "granted"
    end

    # The Mac's sentences name the panes that fix them, and nothing on Linux
    # moves them by a word.
    test "macOS sentences are unchanged, word for word" do
      suffix = " · sidecar compux v#{Application.spec(:compux, :vsn)}"

      both =
        Checks.computer_use_permissions({:ok, probed(screen_capture: true, input_control: true)})

      assert both.detail == "screen capture and input control granted (quartz)" <> suffix

      input = Checks.computer_use_permissions({:ok, probed(screen_capture: true)})

      assert input.detail ==
               "screen capture OK but input control is NOT granted — clicks and keystrokes are " <>
                 "silently dropped. Grant Accessibility: System Settings → Privacy & Security → " <>
                 "Accessibility." <> suffix

      capture = Checks.computer_use_permissions({:ok, probed(input_control: true)})

      assert capture.detail ==
               "screen capture is NOT granted — captures return wallpaper only. Grant Screen " <>
                 "Recording: System Settings → Privacy & Security → Screen Recording." <> suffix
    end

    # An install button whose only outcome is `{:error, {:unsupported_target,
    # ...}}` is a lie told with a control: `linux_aarch64` is a first-class
    # engine target and the sidecar publishes no arm64 Linux build.
    test "arm64 Linux states the architecture refusal instead of offering an install" do
      result =
        Checks.computer_use_permissions(
          {:ok, %{state: :not_installed}},
          sidecar_target: {:error, {:unsupported_target, "linux", "aarch64"}}
        )

      assert result.status == :warn
      assert result.detail =~ "computer use is unavailable on this architecture"
      assert result.detail =~ "no arm64 Linux build"
      assert result.detail =~ "Fermix itself is fully supported here"
      refute result.detail =~ "install it from setup"
    end

    # compux refuses Intel macOS too, and `macos_x86_64` is a first-class engine
    # target, so the refusal names the platform it refused. A fixed arm64 Linux
    # sentence told every Intel Mac it was a Linux machine.
    test "Intel macOS states its own architecture refusal, not arm64 Linux's" do
      result =
        Checks.computer_use_permissions(
          {:ok, %{state: :not_installed}},
          sidecar_target: {:error, {:unsupported_target, "macos", "x86_64"}}
        )

      assert result.status == :warn
      assert result.detail =~ "computer use is unavailable on this architecture"
      assert result.detail =~ "no Intel macOS build"
      assert result.detail =~ "Fermix itself is fully supported here"
      refute result.detail =~ "Linux"
      refute result.detail =~ "install it from setup"
    end

    test "a probe that refuses Intel macOS names Intel macOS" do
      result =
        Checks.computer_use_permissions({:error, {:unsupported_target, "macos", "x86_64"}})

      assert result.status == :warn
      assert result.detail =~ "no Intel macOS build"
      refute result.detail =~ "Linux"
    end

    # compux refuses exactly two pairs today, arm64 Linux and Intel macOS.
    # Doctor is the command that explains a broken install, so a pair it has no
    # name for still renders a row naming the refused target instead of
    # crashing the whole run.
    test "a refused pair with no plain name is named by its target" do
      result =
        Checks.computer_use_permissions(
          {:ok, %{state: :not_installed}},
          sidecar_target: {:error, {:unsupported_target, "linux", "riscv64"}}
        )

      assert result.status == :warn
      assert result.detail =~ "publishes no linux-riscv64 build"
    end

    test "a probe that refuses the target answers the same way" do
      result =
        Checks.computer_use_permissions({:error, {:unsupported_target, "linux", "aarch64"}})

      assert result.status == :warn
      assert result.detail =~ "computer use is unavailable on this architecture"
    end

    test "a supported target still offers the install" do
      result =
        Checks.computer_use_permissions(
          {:ok, %{state: :not_installed}},
          sidecar_target: {:ok, "linux-x86_64"}
        )

      assert result.status == :warn
      assert result.detail =~ "install it from setup"
    end

    test "probe error fails the check" do
      result = Checks.computer_use_permissions({:error, :sidecar_unavailable})
      assert result.status == :fail
      assert result.detail =~ "could not probe"
    end

    defp probed(overrides) do
      %{
        state: :probed,
        platform: "macos",
        display_server: "quartz",
        screen_capture: false,
        input_control: false
      }
      |> Map.merge(Map.new(overrides))
    end
  end

  describe "computer_use/1, the Linux rows" do
    @reset "gdbus call --session --dest org.freedesktop.impl.portal.PermissionStore " <>
             "--object-path /org/freedesktop/impl/portal/PermissionStore --method " <>
             "org.freedesktop.impl.portal.PermissionStore.DeletePermission screenshot " <>
             "screenshot io.tezra.fermix.ComputerUse"

    # The owner's 22.04 desktop as the helper reports it: X11, a portal too old for
    # its Registry, both Qt and Chromium notes.
    defp linux(overrides \\ []) do
      %{
        state: :probed,
        platform: "linux",
        display_server: "x11",
        screen_capture: true,
        input_control: true,
        display_adopted: false,
        x11_pixels: %{xtest: true, keymap: true},
        portal: %{
          running: true,
          version: "1.14.4-1ubuntu2~22.04.2",
          registry: false,
          screenshot_permission: "unset"
        },
        accessibility_bus: %{state: "answering", applications: 7, cause: nil, detail: nil},
        accessibility_packages: %{
          source: "dpkg",
          at_spi2_core: "2.44.0-3",
          atk_bridge: "2.38.0-3"
        },
        toolkit_notes: [
          %{toolkit: "qt", note: "a Qt application publishes no tree: start it with QT_X=1"},
          %{toolkit: "chromium", note: "start it with --force-renderer-accessibility"}
        ],
        pixel_route: pixel_route("x11")
      }
      |> Map.merge(Map.new(overrides))
    end

    defp pixel_route(route, named \\ %{}),
      do: Map.merge(%{route: route, cause: nil, desktop: nil, interface: nil}, named)

    # The closed causes of no pixel route, with the desktop or interface each
    # names, and a cause the helper did not name or this build does not know.
    defp no_routes do
      none = &pixel_route("none", &1)

      Enum.map(
        ~w(no_display no_session_bus portal_not_running portal_unanswered portal_no_registry),
        &none.(%{cause: &1})
      ) ++
        [
          none.(%{cause: "unsupported_desktop", desktop: "kde"}),
          none.(%{cause: "unsupported_desktop", desktop: "other"}),
          none.(%{cause: "portal_missing", interface: "Screenshot"}),
          none.(%{cause: "portal_missing", interface: "RemoteDesktop"}),
          none.(%{cause: "portal_missing", interface: "ScreenCast"}),
          none.(%{cause: "portal_missing"}),
          none.(%{})
        ]
    end

    defp rows(probe), do: tl(Checks.computer_use({:ok, probe}))

    defp row(probe, name) do
      case Enum.find(rows(probe), &(&1.name == name)) do
        nil -> flunk("no #{name} row in #{inspect(Enum.map(rows(probe), & &1.name))}")
        row -> row
      end
    end

    defp portal(overrides), do: Map.merge(linux().portal, Map.new(overrides))
    defp bus(overrides), do: Map.merge(linux().accessibility_bus, Map.new(overrides))
    defp bridge(version), do: %{linux().accessibility_packages | atk_bridge: version}

    test "the computer use row leads, and every state of it is still the row it was" do
      for result <- [{:ok, %{state: :disabled}}, {:ok, linux()}, {:error, :sidecar_unavailable}] do
        assert hd(Checks.computer_use(result)) == Checks.computer_use_permissions(result)
      end
    end

    # macOS rows must not change: the Mac helper reports none of these facts.
    test "macOS and every state that probed nothing add no row" do
      mac = %{
        state: :probed,
        platform: "macos",
        display_server: "quartz",
        screen_capture: true,
        input_control: true
      }

      for result <- [
            {:ok, mac},
            {:ok, %{state: :disabled}},
            {:ok, %{state: :not_installed}},
            {:error, :sidecar_unavailable}
          ] do
        assert [_computer_use] =
                 Checks.computer_use(result, sidecar_target: {:ok, "macos-aarch64"})
      end
    end

    # The management answer reads the rows from `linux_computer_use_rows/1`, so
    # doctor and the Linux app's pane print one producer's rows.
    test "the rows after the computer use row are linux_computer_use_rows/1's own" do
      for probe <- [linux(), linux(display_server: "wayland", toolkit_notes: [])] do
        assert rows(probe) == Checks.linux_computer_use_rows({:ok, probe})
      end

      mac = %{state: :probed, platform: "macos", screen_capture: true, input_control: true}

      for result <- [{:ok, mac}, {:ok, %{state: :disabled}}, {:error, :sidecar_unavailable}] do
        assert Checks.linux_computer_use_rows(result) == []
      end
    end

    # On X11 nothing is granted: the route is the session's own X server.
    test "the computer use row on X11 with both halves names the X server, not a grant" do
      result = Checks.computer_use_permissions({:ok, linux()})
      assert result.status == :ok

      assert result.detail =~
               "screen capture and input control go through this session's X server (x11)"

      refute result.detail =~ "granted"
    end

    # A stored no refuses screenshots, and on Wayland a point comes only from a
    # screenshot, so no pointer verb has anything to aim at until it is reset; keys
    # and the verbs on a control still act. The row names the row that carries the
    # reset rather than the portal's version.
    test "the computer use row with a stored Screenshot no on Wayland names the kept no" do
      probe =
        linux(
          display_server: "wayland",
          screen_capture: false,
          input_control: true,
          pixel_route: pixel_route("portal"),
          portal: portal(registry: true, screenshot_permission: "no")
        )

      result = Checks.computer_use_permissions({:ok, probe})
      assert result.status == :warn

      assert result.detail =~
               "screen capture is not available (linux/wayland): the desktop keeps a \"no\" for " <>
                 "Fermix's screenshots, so nothing can be aimed by point until it is reset, and the " <>
                 "portal screenshot row has the command that resets it. Keys and typing still " <>
                 "work, and controls wherever the accessibility bus answers."

      refute result.detail =~ "click"
      refute result.detail =~ "1.18"

      # Were input refused too, the row would claim neither keys nor typing.
      refused = Checks.computer_use_permissions({:ok, %{probe | input_control: false}})

      assert refused.detail =~
               "screen capture and input control are not available (linux/wayland): the desktop " <>
                 "keeps a \"no\" for Fermix's screenshots, so nothing can be aimed by point until " <>
                 "it is reset, and the portal screenshot row has the command that resets it."

      refute refused.detail =~ "Keys"
    end

    # A Wayland probe whose screen capture is false for no cause this build reads
    # (an older helper's, or a portal route with no stored no) says only the halves
    # that are missing: input still served is never called unavailable.
    test "the computer use row on Wayland names only the halves that are missing" do
      for portal <- [portal(registry: true, screenshot_permission: "unset"), nil] do
        served =
          linux(
            display_server: "wayland",
            screen_capture: false,
            input_control: true,
            pixel_route: pixel_route("portal"),
            portal: portal
          )

        result = Checks.computer_use_permissions({:ok, served})
        assert result.status == :warn, inspect(portal)

        assert result.detail =~ "screen capture is not available on this Wayland session.",
               inspect(portal)

        refute result.detail =~ "input control", inspect(portal)
      end

      older = linux(display_server: "wayland", screen_capture: false, input_control: false)
      older = %{older | pixel_route: nil}

      assert Checks.computer_use_permissions({:ok, older}).detail =~
               "screen capture and input control are not available on this Wayland session."
    end

    # With no pixel route the cause is the pixel route row's to say, whichever it
    # is; the computer use row never guesses it from the portal's version.
    test "the computer use row with no pixel route points at the pixel route row" do
      for route <- no_routes() do
        probe =
          linux(
            display_server: "wayland",
            screen_capture: false,
            input_control: false,
            pixel_route: route
          )

        result = Checks.computer_use_permissions({:ok, probe})
        assert result.status == :warn, inspect(route)

        assert result.detail =~
                 "screen capture and input control are not available (linux/wayland): this " <>
                   "session has no pixel route, and the pixel route row says why. Controls still " <>
                   "work wherever the accessibility bus answers.",
               inspect(route)

        refute result.detail =~ "1.18", inspect(route)
        refute result.detail =~ "desktop portal row", inspect(route)
      end

      none =
        linux(
          display_server: "none",
          screen_capture: false,
          input_control: false,
          pixel_route: pixel_route("none", %{cause: "no_display"})
        )

      assert Checks.computer_use_permissions({:ok, none}).detail =~
               "are not available (linux/none): this session has no pixel route"
    end

    # XTEST and the keyboard map are the X11 route's input needs, and the x11
    # pixels row says which this session has.
    test "the computer use row on X11 without input points at the x11 pixels row" do
      for pixels <- [%{xtest: false, keymap: true}, %{xtest: true, keymap: false}] do
        probe = linux(input_control: false, x11_pixels: pixels)
        result = Checks.computer_use_permissions({:ok, probe})
        assert result.status == :warn

        assert result.detail =~
                 "input control is not available (linux/x11): the X11 pixel route needs XTEST and " <>
                   "the keyboard map, and the x11 pixels row says what this session has."
      end

      lost = linux(screen_capture: false, input_control: false, x11_pixels: nil)
      result = Checks.computer_use_permissions({:ok, lost})
      assert result.status == :warn

      assert result.detail =~
               "screen capture and input control are not available (linux/x11): the x11 pixels " <>
                 "row says why."
    end

    test "the display server, and whether it was adopted from the user manager" do
      own = row(linux(), "display server")
      assert own.status == :ok
      assert own.detail =~ "x11"
      refute own.detail =~ "adopted"

      adopted = row(linux(display_adopted: true), "display server")
      assert adopted.status == :ok
      assert adopted.detail =~ "adopted from the user manager"

      unknown = row(linux(display_server: "wayland", display_adopted: nil), "display server")
      assert unknown.detail =~ "wayland"
      assert unknown.detail =~ "whether it was adopted from the user manager is unknown"

      none = row(linux(display_server: "none"), "display server")
      assert none.status == :warn
      assert none.detail =~ "no display answers"
    end

    test "the accessibility bus: answering with N applications" do
      assert %{status: :ok, detail: detail} = row(linux(), "accessibility bus")
      assert detail =~ "answering, with 7 applications"

      one = row(linux(accessibility_bus: bus(applications: 1)), "accessibility bus")
      assert one.detail =~ "with 1 application"
      refute one.detail =~ "applications"
    end

    test "the accessibility bus: answering but empty" do
      empty = linux(accessibility_bus: bus(state: "empty", applications: 0))
      assert %{status: :warn, detail: detail} = row(empty, "accessibility bus")
      assert detail =~ "answering, but no application is on it"
    end

    # The bus said it answers; only the count is missing or none. Neither is an
    # unknown bus.
    test "the accessibility bus: answering with no application, or with a count not given" do
      none = linux(accessibility_bus: bus(applications: 0))
      assert %{status: :warn, detail: detail} = row(none, "accessibility bus")
      assert detail =~ "answering, but no application is on it"

      uncounted = linux(accessibility_bus: bus(applications: nil))
      assert %{status: :ok, detail: detail} = row(uncounted, "accessibility bus")
      assert detail =~ "answering"
      assert detail =~ "did not say how many applications are on it"
      refute detail =~ "unknown:"
    end

    test "the accessibility bus: unavailable with the reason the probe gives" do
      down =
        linux(
          accessibility_bus:
            bus(
              state: "unavailable",
              applications: nil,
              cause: "not_installed",
              detail: "org.a11y.Bus is not provided"
            )
        )

      assert %{status: :warn, detail: detail} = row(down, "accessibility bus")
      assert detail == "unavailable (`not_installed`): org.a11y.Bus is not provided"

      # The cause is compux's closed word, backticked as the literal it is.
      caused = bus(state: "unavailable", applications: nil, cause: "no_session_bus")

      assert row(linux(accessibility_bus: caused), "accessibility bus").detail ==
               "unavailable (`no_session_bus`)"

      silent = linux(accessibility_bus: bus(state: "unavailable", applications: nil))
      assert row(silent, "accessibility bus").detail =~ "the helper gave no reason"

      odd = linux(accessibility_bus: bus(state: "unknown", applications: nil))
      assert %{status: :warn, detail: unknown} = row(odd, "accessibility bus")
      assert unknown =~ "unknown"

      absent = linux(accessibility_bus: nil)
      assert row(absent, "accessibility bus").detail =~ "unknown"
    end

    # Information, never a warning: compux never asks the call that aborts on it.
    # The sentence names the person's own version and what is wrong with it, and
    # no version of ours, which would be stale once the next one ships.
    test "an ATK bridge older than 2.52 is information" do
      old = row(linux(), "atk bridge")
      assert old.status == :ok

      assert old.detail ==
               "2.38.0-3, old enough that a GTK 3 application asked for its action list " <>
                 "aborts on that call, and computer use never asks it"

      epoch = row(linux(accessibility_packages: bridge("1:2.50.1-1")), "atk bridge")
      assert epoch.detail =~ "1:2.50.1-1, old enough that"

      current = row(linux(accessibility_packages: bridge("2.52.0-1build1")), "atk bridge")
      assert current.status == :ok
      assert current.detail == "2.52.0-1build1"

      later = row(linux(accessibility_packages: bridge("2.56.2-1")), "atk bridge")
      assert later.detail == "2.56.2-1"

      odd = row(linux(accessibility_packages: bridge("snapshot")), "atk bridge")

      assert odd.detail ==
               "snapshot, which does not say whether it is old enough to abort a GTK 3 " <>
                 "application asked for its action list"

      none = row(linux(accessibility_packages: bridge(nil)), "atk bridge")
      assert none.detail =~ "not installed"

      unread =
        linux(accessibility_packages: %{source: nil, at_spi2_core: nil, atk_bridge: nil})

      assert row(unread, "atk bridge").detail =~ "unknown"
      assert row(linux(accessibility_packages: nil), "atk bridge").detail =~ "unknown"
    end

    test "toolkit notes are shown as the probe gives them, one row each" do
      qt = row(linux(), "toolkit qt")
      assert qt.status == :ok
      assert qt.detail == "a Qt application publishes no tree: start it with QT_X=1"

      chromium = row(linux(), "toolkit chromium")
      assert chromium.detail == "start it with --force-renderer-accessibility"

      quiet = rows(linux(toolkit_notes: []))
      refute Enum.any?(quiet, &String.starts_with?(&1.name, "toolkit"))
      refute Enum.any?(rows(linux(toolkit_notes: nil)), &String.starts_with?(&1.name, "toolkit"))
    end

    # Whether the desktop will ask is the portal screenshot row's to say: with a
    # stored no it never asks, so no row beside that one may promise a prompt.
    test "with a stored no on the portal route, no row says the desktop asks" do
      refused =
        linux(
          display_server: "wayland",
          screen_capture: false,
          pixel_route: pixel_route("portal"),
          portal: portal(registry: true, screenshot_permission: "no")
        )

      details = Enum.map(Checks.computer_use({:ok, refused}), & &1.detail)

      assert Enum.any?(details, &String.starts_with?(&1, "a stored no refuses every screenshot"))
      refute Enum.any?(details, &(&1 =~ ~r/\basks (the person )?on (the )?first\b/))
    end

    # The route the helper took leads the pixel rows: what it is, then what each
    # route's own facts say.
    test "the pixel route: X11 and GNOME's desktop portal" do
      x11 = row(linux(), "pixel route")

      assert x11 == %{
               name: "pixel route",
               status: :ok,
               detail: "X11, through this session's X server"
             }

      portal =
        row(linux(display_server: "wayland", pixel_route: pixel_route("portal")), "pixel route")

      assert portal.status == :ok
      assert portal.detail == "GNOME's desktop portal"

      names = Enum.map(rows(linux()), & &1.name)
      at = Enum.find_index(names, &(&1 == "pixel route"))

      assert Enum.slice(names, at, 4) == [
               "pixel route",
               "x11 pixels",
               "desktop portal",
               "portal screenshot"
             ]
    end

    # No route is a warning, as an unavailable route is everywhere in these rows,
    # never a failure: one sentence per cause, and each ends with what still works.
    test "no pixel route warns with the cause in one sentence that ends with control" do
      tail = "; Fermix works by controls alone, wherever the accessibility bus answers"

      expected = [
        "none: no display answers this session, neither Wayland nor X11",
        "none: this Wayland session has no session bus to reach the desktop portal on",
        "none: the desktop portal is not running on this session and did not start",
        "none: the desktop portal answered with an error that does not say whether it runs",
        "none: the desktop portal has no host registry, which only a newer portal has, so " <>
          "Fermix cannot ask it for pixels under its own app id",
        "none: on Wayland only GNOME's desktop portal gives Fermix pixels, and this desktop is KDE",
        "none: on Wayland only GNOME's desktop portal gives Fermix pixels, and this desktop is " <>
          "not GNOME",
        "none: the desktop portal on this session has no `Screenshot` interface",
        "none: the desktop portal on this session has no `RemoteDesktop` interface",
        "none: the desktop portal on this session has no `ScreenCast` interface",
        "none: the desktop portal on this session lacks an interface the pixel route needs",
        "none: the helper gave no reason this build knows"
      ]

      details =
        for route <- no_routes() do
          probe =
            linux(
              display_server: "wayland",
              screen_capture: false,
              input_control: false,
              pixel_route: route
            )

          assert %{status: :warn, detail: detail} = row(probe, "pixel route")
          detail
        end

      assert details == Enum.map(expected, &(&1 <> tail))

      # A desktop this build does not name reads as one that is not GNOME.
      unnamed = pixel_route("none", %{cause: "unsupported_desktop"})

      assert row(linux(pixel_route: unnamed), "pixel route").detail =~
               "this desktop is not GNOME;"
    end

    test "a pixel route this build does not know is unknown, not a route" do
      unknown = row(linux(pixel_route: pixel_route("unknown")), "pixel route")
      assert unknown.status == :warn
      assert unknown.detail == "unknown: the helper named a pixel route this build does not know"
    end

    # A helper from before the pixel route names none: the doctor says nothing
    # it was not told, and every other row is as it was.
    test "no pixel route row when the helper names none" do
      older = linux(pixel_route: nil)
      refute Enum.any?(rows(older), &(&1.name == "pixel route"))

      assert rows(older) == Enum.reject(rows(linux()), &(&1.name == "pixel route"))
    end

    test "the X11 pixel route: XTEST and the keymap present" do
      assert %{status: :ok, detail: detail} = row(linux(), "x11 pixels")
      assert detail =~ "XTEST present, keyboard map present"

      no_xtest = row(linux(x11_pixels: %{xtest: false, keymap: true}), "x11 pixels")
      assert no_xtest.status == :warn
      assert no_xtest.detail =~ "XTEST missing"

      unread = row(linux(x11_pixels: %{xtest: nil, keymap: true}), "x11 pixels")
      assert unread.status == :warn
      assert unread.detail =~ "XTEST unknown"

      # On Wayland the pixel route is the portal, so X11's needs are information.
      beside = linux(display_server: "wayland", x11_pixels: %{xtest: false, keymap: true})
      assert row(beside, "x11 pixels").status == :ok

      none = row(linux(display_server: "wayland", x11_pixels: nil), "x11 pixels")
      assert none.detail =~ "no X endpoint answers"

      lost = row(linux(x11_pixels: nil), "x11 pixels")
      assert lost.status == :warn
      assert lost.detail =~ "no X endpoint answers"
      refute lost.detail =~ "both"
      assert lost.detail =~ "the X11 pixel route needs one"
    end

    test "the portal's version and whether the host registry is there" do
      old = row(linux(), "desktop portal")

      assert old.detail ==
               "xdg-desktop-portal 1.14.4-1ubuntu2~22.04.2; running; no host registry, which " <>
                 "only a newer portal has, so pixels on Wayland are refused"

      # On X11 the pixel route never asks the portal.
      assert old.status == :ok

      wayland = row(linux(display_server: "wayland"), "desktop portal")
      assert wayland.status == :warn

      registered =
        row(linux(display_server: "wayland", portal: portal(registry: true)), "desktop portal")

      assert registered.status == :ok
      assert registered.detail =~ "; has the host registry"

      unasked = row(linux(portal: portal(running: nil, registry: nil)), "desktop portal")
      assert unasked.detail =~ "whether it has the host registry is unknown until it answers"

      unversioned = row(linux(portal: portal(version: nil)), "desktop portal")
      assert unversioned.detail =~ "version unknown"

      absent = row(linux(portal: nil), "desktop portal")
      assert absent.detail =~ "not read: no session bus answered"
      assert absent.status == :ok
    end

    # On Wayland the portal is the pixel route, so any portal that cannot serve
    # it refuses pixels there: none read, one not running or not saying whether
    # it runs, and one without the Registry.
    test "on Wayland a portal that cannot serve pixels warns, as on X11 it does not" do
      for portal <- [
            nil,
            portal(running: false, registry: nil),
            portal(running: nil, registry: nil),
            portal(registry: false)
          ] do
        wayland = row(linux(display_server: "wayland", portal: portal), "desktop portal")
        assert wayland.status == :warn, inspect(portal)

        x11 = row(linux(portal: portal), "desktop portal")
        assert x11.status == :ok, inspect(portal)
      end

      serving = linux(display_server: "wayland", portal: portal(registry: true))
      assert row(serving, "desktop portal").status == :ok
    end

    # `running: false` is the bus saying nobody runs it; `nil` is an error that
    # said neither, which is unknown and never "not running".
    test "a portal that is not running and one whose state is unknown are told apart" do
      stopped = row(linux(portal: portal(running: false, registry: nil)), "desktop portal")
      assert stopped.detail =~ "not running"
      refute stopped.detail =~ "unknown whether"

      unknown = row(linux(portal: portal(running: nil, registry: nil)), "desktop portal")
      assert unknown.detail =~ "unknown whether it runs"
      refute unknown.detail =~ "not running"
    end

    # The reset is a literal the person types, so it is backticked: the Linux app
    # shows it as inline code, and the paths in it are never read as prose.
    test "a stored Screenshot no prints the reset exactly, in backticks" do
      refused = linux(display_server: "wayland", portal: portal(screenshot_permission: "no"))
      assert %{status: :warn, detail: detail} = row(refused, "portal screenshot")

      assert detail ==
               "a stored no refuses every screenshot on Wayland until it is reset: `#{@reset}`"
    end

    # The X11 pixel route never asks the portal, so there the stored no refuses
    # nothing yet: information, with the same reset.
    test "a stored Screenshot no is information on X11" do
      refused = linux(portal: portal(screenshot_permission: "no"))
      assert %{status: :ok, detail: detail} = row(refused, "portal screenshot")
      assert detail =~ "stored no"
      assert String.ends_with?(detail, "`#{@reset}`")
    end

    test "every other stored Screenshot answer is information, with no reset" do
      for {answer, words} <- [
            {"yes", "allowed"},
            {"unset", "no answer stored"},
            {"not_running", "the permission store is not running"},
            {nil, "unknown"}
          ] do
        result = row(linux(portal: portal(screenshot_permission: answer)), "portal screenshot")
        assert result.status == :ok, inspect(answer)
        assert result.detail =~ words, inspect(answer)
        refute result.detail =~ "DeletePermission", inspect(answer)
      end

      assert row(linux(portal: nil), "portal screenshot").detail =~ "no session bus answered"
    end
  end

  describe "computer_use_background/1" do
    alias FermixCore.ComputerUse.Capabilities

    test "computer use off says there is nothing to bind" do
      result = Checks.computer_use_background({:ok, %{state: :disabled}})

      assert result.name == "window binding"
      assert result.status == :ok
      assert result.detail =~ "computer use is off"
    end

    test "the flag off is reported as off and experimental, not as a fault" do
      result = Checks.computer_use_background({:ok, %{state: :off}})

      assert result.status == :ok
      assert result.detail =~ "off (experimental"
    end

    test "the flag on with no helper installed is a warning that names the install" do
      result = Checks.computer_use_background({:ok, %{state: :not_installed}})

      assert result.status == :warn
      assert result.detail =~ "isn't installed"
    end

    test "a capable helper reports the indicator and the methods it really has" do
      result =
        Checks.computer_use_background(
          read(%{
            "targets" => true,
            "indicator" => "present",
            "capture_methods" => ["display", "window"],
            "input_methods" => ["foreground_hid", "ax"]
          })
        )

      assert result.status == :ok
      assert result.detail =~ "on-screen indicator is present"
      assert result.detail =~ "capture display+window"
      assert result.detail =~ "input foreground_hid+ax"
    end

    test "a helper that cannot bind a window says so rather than staying silent" do
      result = Checks.computer_use_background(read(%{"indicator" => "present"}))

      assert result.status == :warn
      assert result.detail =~ "cannot bind a window"
    end

    test "a helper with no on-screen indicator says which half is missing" do
      result =
        Checks.computer_use_background(read(%{"targets" => true, "indicator" => "missing"}))

      assert result.status == :warn
      assert result.detail =~ "no on-screen indicator"
    end

    test "a helper that does not mention an indicator is not read as having one" do
      result = Checks.computer_use_background(read(%{"targets" => true}))

      assert result.status == :warn
      assert result.detail =~ "does not report an on-screen indicator"
    end

    test "a helper that could not be read fails loudly" do
      result = Checks.computer_use_background({:error, :sidecar_unavailable})

      assert result.status == :fail
      assert result.detail =~ "could not read what the helper supports"
    end

    # A Linux helper binds a window under X11 with its badge beside it, and binds
    # none on Wayland. The row has to be true there for every indicator it can
    # report, and never send a Wayland user to update a helper that cannot help.
    test "on Linux the row is true for an indicator present, missing or unknown" do
      linux = [sidecar_target: {:ok, "linux-x86_64"}]

      present =
        Checks.computer_use_background(
          read(%{
            "targets" => true,
            "indicator" => "present",
            "capture_methods" => ["display", "window"],
            "input_methods" => ["foreground_hid", "ax"]
          }),
          linux
        )

      assert present.status == :ok
      assert present.detail =~ "can bind a window and its on-screen indicator is present"

      missing =
        Checks.computer_use_background(
          read(%{"targets" => true, "indicator" => "missing"}),
          linux
        )

      assert missing.status == :warn
      assert missing.detail =~ "no on-screen indicator installed beside it"
      refute missing.detail =~ "bundle"

      unknown = Checks.computer_use_background(read(%{"targets" => true}), linux)
      assert unknown.status == :warn
      assert unknown.detail =~ "does not report an on-screen indicator"
      refute unknown.detail =~ "bundle"
    end

    test "on Linux a helper that binds nothing names X11, not an update" do
      result =
        Checks.computer_use_background(
          read(%{"indicator" => "present", "capture_methods" => ["display"]}),
          sidecar_target: {:ok, "linux-x86_64"}
        )

      assert result.status == :warn
      assert result.detail =~ "only under X11, never on Wayland"
      assert result.detail =~ "display server"
      refute result.detail =~ "publishes no target support"

      mac =
        Checks.computer_use_background(
          read(%{"indicator" => "present"}),
          sidecar_target: {:ok, "macos-aarch64"}
        )

      assert mac.detail =~ "Update the helper from setup"
      refute mac.detail =~ "X11"
    end

    # The Linux words came with the X11 binding; a macOS helper still reads what it
    # read before them, word for word.
    test "on macOS a missing indicator or no binding reads as it always did" do
      mac = [sidecar_target: {:ok, "macos-aarch64"}]

      missing =
        Checks.computer_use_background(
          read(%{"targets" => true, "indicator" => "missing"}),
          mac
        )

      assert String.starts_with?(
               missing.detail,
               "on, but this computer-use helper's bundle has no on-screen indicator, and " <>
                 "Fermix will not work inside a window without one visible. Reinstall the " <>
                 "helper from setup."
             )

      none = Checks.computer_use_background(read(%{"indicator" => "present"}), mac)

      assert String.starts_with?(
               none.detail,
               "on, but this computer-use helper cannot bind a window — it publishes no " <>
                 "target support, so every select_target is refused. Update the helper from " <>
                 "setup."
             )
    end

    defp read(capabilities) do
      {:ok,
       %{
         state: :read,
         capabilities: Capabilities.from_identity(%{"capabilities" => capabilities})
       }}
    end
  end

  describe "bootstrap_template_drift/1" do
    alias FermixCore.Memory.Repo, as: MemoryRepo
    alias FermixCore.Prompt.Defaults
    alias FermixCore.Resource.Registry, as: ResourceRegistry

    @drift_types [:fermix_md, :soul_md, :realtime_md, :live_md]

    setup do
      unique = System.unique_integer([:positive])
      root = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-drift-#{unique}")
      bootstrap_dir = Path.join(root, "bootstrap")
      agent_dir = Path.join(bootstrap_dir, "main")
      repo_name = :"drift_repo_#{unique}"

      File.mkdir_p!(agent_dir)

      start_supervised!(
        {MemoryRepo, name: repo_name, enabled: true, database_path: Path.join(root, "memory.db")}
      )

      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)

      %{
        agent_dir: agent_dir,
        opts: [repo: repo_name, bootstrap_dir: bootstrap_dir, agent_id: "main"],
        repo: repo_name
      }
    end

    defp drift_file(:fermix_md), do: "FERMIX.md"
    defp drift_file(:soul_md), do: "SOUL.md"
    defp drift_file(:realtime_md), do: "REALTIME.md"
    defp drift_file(:live_md), do: "LIVE.md"

    defp drift_default(:fermix_md), do: Defaults.fermix_md()
    defp drift_default(:soul_md), do: Defaults.soul_md()
    defp drift_default(:realtime_md), do: Defaults.realtime_md()
    defp drift_default(:live_md), do: Defaults.live_md()

    # The classifier reads the file AND the revision history, so a fixture that
    # only commits a revision describes a home that cannot exist.
    defp install(ctx, type, content) do
      path = Path.join(ctx.agent_dir, drift_file(type))
      File.write!(path, content)
      path
    end

    defp seed(ctx, type, content) do
      path = install(ctx, type, content)

      {:ok, _revision} =
        ResourceRegistry.commit("main", type, "global", content,
          mutation_source: :seed,
          resource_path: path,
          repo: ctx.opts[:repo]
        )

      :ok
    end

    defp seed_current(ctx) do
      Enum.each(@drift_types, &seed(ctx, &1, drift_default(&1)))
    end

    test "ok when every installed file matches the current shipped templates", ctx do
      seed_current(ctx)

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.name == "bootstrap templates"
      assert result.status == :ok
      assert result.detail =~ "match the shipped templates"
    end

    test "warns that an untouched default will be adopted on the next daemon start", ctx do
      seed_current(ctx)
      seed(ctx, :fermix_md, "an older fermix template render")

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :warn
      assert result.detail =~ "FERMIX.md"
      assert result.detail =~ "untouched defaults"
      assert result.detail =~ "adopt them on the next daemon start"
      refute result.detail =~ "SOUL.md"
    end

    test "warns that a customized file's shipped template moved", ctx do
      seed_current(ctx)
      seed(ctx, :live_md, "an older live template render")
      install(ctx, :live_md, "my own live instructions")

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :warn
      assert result.detail =~ "LIVE.md"
      assert result.detail =~ "local edits"
      assert result.detail =~ "diff them against the current template"
      refute result.detail =~ "/soul reset"
    end

    test "offers /soul reset only when SOUL.md is the customized file", ctx do
      seed_current(ctx)
      seed(ctx, :soul_md, "an older soul template render")
      install(ctx, :soul_md, "my own persona")

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :warn
      assert result.detail =~ "SOUL.md"
      assert result.detail =~ "/soul reset"
    end

    test "names both a pending adoption and a customized file in one warning", ctx do
      seed_current(ctx)
      seed(ctx, :fermix_md, "an older fermix template render")
      seed(ctx, :live_md, "an older live template render")
      install(ctx, :live_md, "my own live instructions")

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :warn
      assert result.detail =~ "untouched defaults: FERMIX.md"
      assert result.detail =~ "local edits: LIVE.md"
    end

    test "a customized file whose shipped template never moved is not drift", ctx do
      seed_current(ctx)
      install(ctx, :soul_md, "my own persona")

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :ok
      assert result.detail =~ "match the shipped templates"
    end

    test "reports unknown for installs with no seed record", ctx do
      @drift_types
      |> Enum.reject(&(&1 == :fermix_md))
      |> Enum.each(&seed(ctx, &1, drift_default(&1)))

      install(ctx, :fermix_md, "content of unknown origin")

      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :ok
      assert result.detail =~ "no seed record"
      assert result.detail =~ "FERMIX.md"
    end

    test "ok when no bootstrap file is installed yet", ctx do
      result = Checks.bootstrap_template_drift(ctx.opts)
      assert result.status == :ok
      assert result.detail =~ "no bootstrap files installed yet"
    end

    test "ok and skipped when the resource registry is switched off", ctx do
      seed_current(ctx)
      disabled = :"drift_disabled_#{System.unique_integer([:positive])}"

      start_supervised!(
        Supervisor.child_spec({MemoryRepo, name: disabled, enabled: false}, id: disabled)
      )

      result = Checks.bootstrap_template_drift(Keyword.put(ctx.opts, :repo, disabled))
      assert result.status == :ok
      assert result.detail =~ "skipped (memory repo unavailable)"
    end
  end

  describe "network_proxy/1" do
    setup do
      keys = [:network, :egress, :realtime, :meetings]
      core = Map.new(keys, fn key -> {key, Application.get_env(:fermix_core, key)} end)
      discord = Application.get_env(:fermix_channels, :discord)

      Application.put_env(:fermix_core, :realtime, enabled: false)
      Application.put_env(:fermix_core, :meetings, enabled: false)
      Application.put_env(:fermix_channels, :discord, enabled: false)
      # A CLI verb has no pools, so the active egress is the section as loaded.
      Application.delete_env(:fermix_core, :egress)

      on_exit(fn ->
        Enum.each(core, fn
          {key, nil} -> Application.delete_env(:fermix_core, key)
          {key, value} -> Application.put_env(:fermix_core, key, value)
        end)

        case discord do
          nil -> Application.delete_env(:fermix_channels, :discord)
          value -> Application.put_env(:fermix_channels, :discord, value)
        end
      end)

      :ok
    end

    test "is not applicable with no proxy configured and none in the environment" do
      Application.put_env(:fermix_core, :network, [])

      result = Checks.network_proxy(env: %{"PATH" => "/usr/bin"})

      assert result.name == "network"
      assert result.status == :not_applicable
    end

    # The reporting case: a shell that exports HTTPS_PROXY, a daemon that never
    # reads it, and nothing to say why the provider cannot be reached.
    test "warns when the environment names a proxy Fermix does not read" do
      Application.put_env(:fermix_core, :network, [])

      for name <- ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "ALL_PROXY"] do
        result = Checks.network_proxy(env: %{name => "http://user:hunter2@proxy.test:3128"})

        assert result.status == :warn
        assert result.detail =~ name
        assert result.detail =~ "[fermix_core.network]"
        refute result.detail =~ "hunter2"
        refute result.detail =~ "proxy.test"
      end
    end

    test "names the proxy and what stays direct" do
      Application.put_env(:fermix_core, :network,
        proxy: "http://proxy.corp.test:3128",
        proxy_bypass: ["ollama.internal"]
      )

      result = Checks.network_proxy(env: %{})

      assert result.status == :ok
      assert result.detail =~ "http://proxy.corp.test:3128"
      assert result.detail =~ "ollama.internal"
    end

    test "warns about an enabled feature that cannot use the proxy" do
      Application.put_env(:fermix_core, :network, proxy: "http://proxy.corp.test:3128")
      Application.put_env(:fermix_channels, :discord, enabled: true)

      result = Checks.network_proxy(env: %{})

      assert result.status == :warn
      assert result.detail =~ "Discord"
      assert result.detail =~ "proxy_bypass"
      refute result.detail =~ "voice"
    end

    test "a host listed in proxy_bypass clears the warning for its feature" do
      Application.put_env(:fermix_core, :network,
        proxy: "http://proxy.corp.test:3128",
        proxy_bypass: ["gateway.discord.gg"]
      )

      Application.put_env(:fermix_channels, :discord, enabled: true)

      result = Checks.network_proxy(env: %{})

      assert result.status == :ok
      refute result.detail =~ "will not connect"
    end

    # The other direction of a pending restart: the settings no longer name a
    # proxy, and this process still sends traffic through the one it booted on.
    test "says a removed proxy is still in force until a restart" do
      Application.put_env(:fermix_core, :egress, Egress.new(proxy: "http://proxy.corp.test:3128"))
      Application.put_env(:fermix_core, :network, [])

      result = Checks.network_proxy(env: %{})

      assert result.status == :warn
      assert result.detail =~ "restart"
      assert result.detail =~ "In force: proxy http://proxy.corp.test:3128"
      assert result.detail =~ "Saved: no proxy"
    end

    test "says a saved proxy is waiting for a restart" do
      Application.put_env(:fermix_core, :egress, Egress.new([]))
      Application.put_env(:fermix_core, :network, proxy: "http://proxy.corp.test:3128")

      result = Checks.network_proxy(env: %{})

      assert result.status == :warn
      assert result.detail =~ "restart"
    end

    # `fermix doctor` is its own process: it cannot know what a running daemon
    # started on, so its row must not read as "in force".
    test "says the setting is read at start" do
      Application.put_env(:fermix_core, :network, proxy: "http://proxy.corp.test:3128")

      assert Checks.network_proxy(env: %{}).detail =~ "read when Fermix starts"
    end

    # Grok dials SpaceXAI, so the host a bypass has to name follows the engine.
    test "the voice warning follows the host the engine dials" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "xai_realtime")

      Application.put_env(:fermix_core, :network,
        proxy: "http://proxy.corp.test:3128",
        proxy_bypass: ["api.openai.com"]
      )

      assert Checks.network_proxy(env: %{}).detail =~ "voice"

      Application.put_env(:fermix_core, :network,
        proxy: "http://proxy.corp.test:3128",
        proxy_bypass: ["api.x.ai"]
      )

      refute Checks.network_proxy(env: %{}).detail =~ "voice"
    end

    test "says a bypass list with no proxy has no effect" do
      Application.put_env(:fermix_core, :network, proxy_bypass: ["ollama.internal"])

      result = Checks.network_proxy(env: %{})

      assert result.status == :not_applicable
      assert result.detail =~ "no effect"
    end
  end

  describe "routing_overrides/0" do
    setup do
      original = Application.get_env(:fermix_core, :routing, [])
      on_exit(fn -> Application.put_env(:fermix_core, :routing, original) end)
    end

    test "ok when nothing is configured (inherit)" do
      Application.put_env(:fermix_core, :routing, [])
      result = Checks.routing_overrides()
      assert result.status == :ok
      assert result.detail =~ "subagent: inherits main"
      assert result.detail =~ "cron: inherits main"
      assert result.detail =~ "meeting: inherits main"
    end

    test "fails on a meeting_model unknown to every provider (M21 Phase 3)" do
      Application.put_env(:fermix_core, :routing, meeting_model: "claude-opus-4-7")
      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "meeting_model"
      assert result.detail =~ "not a known model for any provider"
    end

    # M60: an unset filter default inherits the main model like the other
    # routing keys; a typo'd filter model fails like the rest.
    test "the filter default is checked, and an unset one inherits the main model" do
      Application.put_env(:fermix_core, :routing, [])
      result = Checks.routing_overrides()
      assert result.detail =~ "filter: inherits main"

      Application.put_env(:fermix_core, :routing, filter_model: "claude-opus-4-7")
      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "filter_model"

      Application.put_env(:fermix_core, :routing,
        filter_provider: "anthropic",
        filter_model: "claude-haiku-4-5"
      )

      result = Checks.routing_overrides()
      assert result.status == :ok
      assert result.detail =~ "filter: provider=anthropic, model=claude-haiku-4-5"
    end

    test "summarizes a valid meeting override (M21 Phase 3)" do
      Application.put_env(:fermix_core, :routing,
        meeting_provider: "anthropic",
        meeting_model: "claude-haiku-4-5"
      )

      result = Checks.routing_overrides()
      assert result.status == :ok
      assert result.detail =~ "meeting: provider=anthropic, model=claude-haiku-4-5"
    end

    test "ok and summarizes valid subagent/cron overrides" do
      Application.put_env(:fermix_core, :routing,
        subagent_model: "gpt-5.4-mini",
        cron_provider: "anthropic",
        cron_reasoning_effort: "low"
      )

      result = Checks.routing_overrides()
      assert result.status == :ok
      assert result.detail =~ "model=gpt-5.4-mini"
      assert result.detail =~ "provider=anthropic"
      assert result.detail =~ "effort=low"
    end

    # OpenAI Codex lists the signed-in account's models live, so there is no
    # catalog to hold a pinned slug against: any slug passes here and the live
    # route answers for it.
    test "ok for a model pinned to OpenAI Codex, which ships no catalog" do
      Application.put_env(:fermix_core, :routing,
        subagent_provider: "openai_codex",
        subagent_model: "gpt-plan-one"
      )

      result = Checks.routing_overrides()
      assert result.status == :ok
      assert result.detail =~ "provider=openai_codex, model=gpt-plan-one"
    end

    test "fails on a typo'd cron provider" do
      Application.put_env(:fermix_core, :routing, cron_provider: "anthropi")
      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "cron_provider"
    end

    test "fails on an invalid subagent effort" do
      Application.put_env(:fermix_core, :routing, subagent_reasoning_effort: "turbo")
      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "subagent_reasoning_effort"
    end

    test "fails on a subagent_model unknown to every provider (typo/removed)" do
      Application.put_env(:fermix_core, :routing, subagent_model: "claude-opus-4-7")
      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "subagent_model"
      assert result.detail =~ "not a known model for any provider"
    end

    # The pickers offer a vendor's own list, and a newer version of a shipped
    # model runs on that model's facts (`ModelCatalog.entry_for/2`), so the
    # row passes what Fermix has facts for, the same with or without a daemon.
    test "ok for a newer version of a shipped model, with or without a provider" do
      Application.put_env(:fermix_core, :routing,
        subagent_provider: "openai",
        subagent_model: "gpt-6-sol",
        meeting_model: "claude-sonnet-5",
        filter_provider: "xai",
        filter_model: "grok-4.8"
      )

      result = Checks.routing_overrides()
      assert result.status == :ok
      assert result.detail =~ "subagent: provider=openai, model=gpt-6-sol"
      assert result.detail =~ "meeting: model=claude-sonnet-5"
    end

    test "fails on a model the provider has no facts for, even beside a shipped family" do
      Application.put_env(:fermix_core, :routing,
        subagent_provider: "openai",
        subagent_model: "gpt-6.2-sol-healthcare"
      )

      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "subagent_model"
      assert result.detail =~ "is not a model offered by provider :openai"

      Application.put_env(:fermix_core, :routing, cron_model: "gpt-5.2")
      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "not a known model for any provider"
    end

    test "fails when an explicit provider does not offer the pinned model" do
      Application.put_env(:fermix_core, :routing,
        cron_provider: "openai",
        cron_model: "claude-haiku-4-5"
      )

      result = Checks.routing_overrides()
      assert result.status == :fail
      assert result.detail =~ "cron_model"
      # The pinned model is named, and the mismatch with the openai provider is
      # reported (now raised by the RoutingOverrides pairing guard and surfaced
      # through the check's ArgumentError rescue).
      assert result.detail =~ "claude-haiku-4-5"
      assert result.detail =~ "openai"
    end
  end

  describe "web_search/1" do
    setup do
      original = Application.get_env(:fermix_core, :tools, [])
      on_exit(fn -> Application.put_env(:fermix_core, :tools, original) end)
      :ok
    end

    test "offline reports the active backend and credential state" do
      Application.put_env(:fermix_core, :tools, web_search: [])

      result = Checks.web_search(false)

      assert result.name == "web search"
      assert result.status == :ok
      assert result.detail =~ "duckduckgo"
    end

    test "warns when a keyed backend has no credential configured" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :tavily])

      result = Checks.web_search(false)

      assert result.status == :warn
      assert result.detail =~ "tavily"
    end
  end

  # Builds by what they carry (M72 §14.1): the Mac app's engine has the Apple
  # Maps helper; a Linux package has none.
  @mac_app %{profile: :app_engine, os: :darwin}
  @linux %{profile: :linux_package_cli, os: :linux}
  @brew_mac %{profile: :standalone_cli, os: :darwin}

  describe "place_search/0 (M31 §14.3)" do
    setup do
      original = Application.get_env(:fermix_core, :tools, [])
      on_exit(fn -> Application.put_env(:fermix_core, :tools, original) end)
      :ok
    end

    test "reports Brave, why it is the backend, the key, the web backend, and the tool" do
      Application.put_env(:fermix_core, :tools,
        web_search: [backend: :duckduckgo, brave_api_key: "brave-secret"]
      )

      result = Checks.place_search(host: @linux, computers_opts: [records: %{}])

      assert result.name == "place search"
      assert result.status == :ok
      assert result.detail =~ "Brave (the default in this build)"
      assert result.detail =~ "advertised"
      assert result.detail =~ "duckduckgo"
      assert result.detail =~ "metered"
      refute result.detail =~ "brave-secret"
    end

    test "reports a missing key as hidden and optional, not a warning" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :duckduckgo])

      result = Checks.place_search(host: @linux, computers_opts: [records: %{}])

      assert result.status == :ok
      assert result.detail =~ "hidden"
      assert result.detail =~ "brave_api_key"
    end

    test "Brave chosen with no key warns, since the choice cannot run" do
      Application.put_env(:fermix_core, :tools,
        web_search: [backend: :duckduckgo],
        place_search: [backend: "brave"]
      )

      result = Checks.place_search(host: @mac_app)

      assert result.status == :warn
      assert result.detail =~ "Brave (set in [fermix_core.tools.place_search])"
      assert result.detail =~ "brave_api_key"
    end

    test "reports Apple Maps in the Mac app as ready with no key, the build's default" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :duckduckgo])

      result = Checks.place_search(host: @mac_app, apple_maps: [helper_path: "/bin/sh"])

      assert result.status == :ok
      assert result.detail =~ "Apple Maps (the default in this build), ready with no key"
      assert result.detail =~ "advertised"
    end

    test "warns when Apple Maps cannot run, and says how to search Brave instead" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :duckduckgo])

      missing =
        Checks.place_search(host: @mac_app, apple_maps: [helper_path: "/nonexistent/fermix-maps"])

      assert missing.status == :warn
      assert missing.detail =~ "the Apple Maps helper (fermix-maps) is missing"
      assert missing.detail =~ "reinstall"

      Application.put_env(:fermix_core, :tools,
        web_search: [backend: :duckduckgo],
        place_search: [backend: "apple_maps"]
      )

      linux = Checks.place_search(host: @linux, apple_maps: [helper_path: "/bin/sh"])

      assert linux.status == :warn
      assert linux.detail =~ "Apple Maps (set in [fermix_core.tools.place_search]) is not ready"
      assert linux.detail =~ "carries no Apple Maps helper; the Fermix Mac app does"
      assert linux.detail =~ ~s(backend = "brave")
    end

    test "Homebrew on a Mac with no key is ok, Brave the build's default and the tool hidden" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :duckduckgo])

      result =
        Checks.place_search(
          host: @brew_mac,
          apple_maps: [helper_path: "/bin/sh"],
          computers_opts: [records: %{}]
        )

      assert result.status == :ok
      assert result.detail =~ "Brave (the default in this build): no Brave key"
      assert result.detail =~ "hidden"
    end

    test "the default check reports no probe outcome" do
      Application.put_env(:fermix_core, :tools, web_search: [brave_api_key: "brave-secret"])

      result = Checks.place_search(host: @linux, computers_opts: [records: %{}])

      refute result.detail =~ "probe"
    end

    # M89 D13: a server's home whose Mac offers Apple Maps searches there.
    test "reports Apple Maps on a Mac of the home, why, and a choice no Mac offers" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :duckduckgo])

      result = Checks.place_search(host: @linux, computers_opts: mac_offers_places())

      assert result.status == :ok

      assert result.detail ==
               "Apple Maps on your Mac (a linked Mac offers it, and this build carries no Apple " <>
                 "Maps helper), with no key; place_search advertised. While no such Mac is " <>
                 "online there is no place search; set [fermix_core.tools.place_search] " <>
                 ~s(backend = "brave" to search Brave instead.)

      Application.put_env(:fermix_core, :tools,
        web_search: [backend: :duckduckgo],
        place_search: [backend: "computer"]
      )

      none = Checks.place_search(host: @linux, computers_opts: [records: %{}, version: "1.2.3"])

      assert none.status == :warn
      assert none.detail =~ "(set in [fermix_core.tools.place_search]) is not ready"
      assert none.detail =~ "no computer of this home offers Apple Maps"
    end
  end

  # A primary whose link lists one Mac, away, whose latest offers list
  # Apple Maps on.
  defp mac_offers_places do
    id = "6f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
    offers = [%{id: "places", state: :on, sentence: nil, detail: nil}]

    row = %{
      device_id: id,
      name: "studio Mac",
      platform: "macos",
      last_seen: ~U[2031-06-02 09:00:00Z],
      backups: true,
      connected: false,
      since: nil
    }

    [
      role: :primary,
      rows: fn -> {:ok, [row]} end,
      live: %{},
      records: %{id => %{engine_version: "1.2.3", offers: offers}},
      version: "1.2.3"
    ]
  end

  describe "place_probe/1 (M31 §14.3)" do
    setup do
      original = Application.get_env(:fermix_core, :tools, [])
      on_exit(fn -> Application.put_env(:fermix_core, :tools, original) end)
      :ok
    end

    test "reports one metered live probe as ok" do
      Application.put_env(:fermix_core, :tools, web_search: [brave_api_key: "brave-secret"])

      result = Checks.place_probe(place_probe_opts(place_ok_plug(self())))

      assert result.name == "place probe"
      assert result.status == :ok
      assert result.detail =~ "metered"
      assert_received {:place_probe_request, query}
      assert query["count"] == "1"
    end

    test "warns with the named failure kind and never switches provider" do
      Application.put_env(:fermix_core, :tools, web_search: [brave_api_key: "brave-secret"])

      result = Checks.place_probe(place_probe_opts(place_status_plug(401)))

      assert result.status == :warn
      assert result.detail =~ "auth_failed"
      assert result.detail =~ "metered"
    end

    test "skips the probe with no Brave key and makes no call" do
      Application.put_env(:fermix_core, :tools, web_search: [backend: :duckduckgo])

      result = Checks.place_probe(place_probe_opts(place_ok_plug(self())))

      assert result.status == :ok
      assert result.detail =~ "skipped"
      refute_received {:place_probe_request, _query}
    end

    test "never asks a Mac of the home, nor Brave in its place" do
      Application.put_env(:fermix_core, :tools, web_search: [brave_api_key: "brave-secret"])

      opts =
        Keyword.put(place_probe_opts(place_ok_plug(self())), :computers_opts, mac_offers_places())

      result = Checks.place_probe(opts)

      assert result.status == :ok
      assert result.detail =~ "skipped — place search runs on your Mac"
      refute_received {:place_probe_request, _query}
    end
  end

  describe "image_generation/0 (M15)" do
    setup do
      original = Application.get_env(:fermix_core, :tools, [])
      on_exit(fn -> Application.put_env(:fermix_core, :tools, original) end)
      :ok
    end

    test "reports an unconfigured generate_image as :ok (optional capability)" do
      Application.put_env(:fermix_core, :tools, [])

      result = Checks.image_generation()

      assert result.name == "image generation"
      assert result.status == :ok
      assert result.detail =~ "not configured"
    end

    test "reports a configured backend with a present credential as :ok" do
      Application.put_env(:fermix_core, :tools,
        generate_image: [backend: "google", google_api_key: "gm-secret"]
      )

      result = Checks.image_generation()

      assert result.status == :ok
      assert result.detail =~ "google_image"
    end

    test "warns when the selected backend has no credential configured" do
      Application.put_env(:fermix_core, :tools, generate_image: [backend: "google"])

      result = Checks.image_generation()

      assert result.status == :warn
      assert result.detail =~ "google_image"
    end

    test "warns when the configured backend is unknown" do
      Application.put_env(:fermix_core, :tools, generate_image: [backend: "midjourney"])

      result = Checks.image_generation()

      assert result.status == :warn
      assert result.detail =~ "Unknown"
    end
  end

  describe "realtime/0" do
    setup do
      realtime = Application.get_env(:fermix_core, :realtime, [])
      providers = Application.get_env(:fermix_core, :providers, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :realtime, realtime)
        Application.put_env(:fermix_core, :providers, providers)
      end)

      Application.put_env(:fermix_core, :providers, [])
      :ok
    end

    # Offline, the row can only say the key is saved; whether OpenAI accepts it
    # is the network row's answer, and this one says where to find it.
    test "reports :ok when enabled with an OpenAI key saved" do
      Application.put_env(:fermix_core, :realtime, enabled: true)
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test"])

      result = Checks.realtime()

      assert result.name == "realtime voice"
      assert result.status == :ok
      assert result.detail =~ "key saved"
      assert result.detail =~ "network checks test it"
      assert result.detail =~ "engine openai_realtime"
      assert result.detail =~ "model gpt-realtime-2"
    end

    # Both engines authenticate with the same OpenAI Platform key, so the line
    # that says the key is present has to say which wire it is present for:
    # without it a Live install and a Realtime install read identically.
    test "names the Live engine and its model when Live is selected" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test"])

      result = Checks.realtime()

      assert result.status == :ok
      assert result.detail =~ "engine openai_live"
      assert result.detail =~ "model gpt-live-1"
    end

    test "warns when enabled but the OpenAI key is missing" do
      Application.put_env(:fermix_core, :realtime, enabled: true)
      Application.put_env(:fermix_core, :providers, [])

      result = Checks.realtime()

      assert result.status == :warn
      assert result.detail =~ "sk-"
      assert result.detail =~ "Codex"
    end

    # Grok reads the SpaceXAI provider's key, so the row names that vendor and
    # Grok's own engine and model.
    test "names SpaceXAI's key, Grok's engine and its model when Grok is selected" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "xai_realtime")
      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-test"])

      result = Checks.realtime()

      assert result.status == :ok

      assert result.detail ==
               "enabled; SpaceXAI voice key saved (engine xai_realtime, model grok-voice-3.0); " <>
                 "the network checks test it"
    end

    # A SpaceXAI sign-in carries chat, not voice; an OpenAI key carries neither.
    # Production is set up in the app, so the fix names the pane, not a command.
    test "warns when Grok is on with only a SpaceXAI sign-in and an OpenAI key" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "xai_realtime")

      Application.put_env(:fermix_core, :providers,
        xai: [auth_mode: :oauth],
        openai: [api_key: "sk-test"]
      )

      result = Checks.realtime()

      assert result.status == :warn
      assert result.detail =~ "no SpaceXAI API key"
      assert result.detail =~ "sign-in does not authorize it"
      assert result.detail =~ "Voice settings"
      refute result.detail =~ "fermix setup"
    end

    test "reports :ok and disabled when realtime is off" do
      Application.put_env(:fermix_core, :realtime, enabled: false)

      result = Checks.realtime()

      assert result.status == :ok
      assert result.detail =~ "disabled"
    end
  end

  describe "realtime_key/1" do
    setup do
      realtime = Application.get_env(:fermix_core, :realtime, [])
      providers = Application.get_env(:fermix_core, :providers, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :realtime, realtime)
        Application.put_env(:fermix_core, :providers, providers)
      end)

      Application.put_env(:fermix_core, :realtime, enabled: true)
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test"])
      :ok
    end

    test "is not applicable while voice is off, and asks OpenAI nothing" do
      Application.put_env(:fermix_core, :realtime, enabled: false)
      adapter = fn _req -> flunk("a disabled voice reached the network") end

      assert Checks.realtime_key(req_options: [adapter: adapter]) == nil
    end

    test "passes when OpenAI accepts the key" do
      result = Checks.realtime_key(req_options: [plug: answer(200, ~s({"data":[]}))])

      assert result.name == "realtime voice key"
      assert result.status == :ok
      assert result.detail =~ "OpenAI accepted the API key"
    end

    # The same sentence a refused call shows, so Doctor and the call agree.
    test "fails with the call's own sentence when OpenAI refuses the key" do
      error = %{"message" => "Incorrect API key provided: sk-te**", "code" => "invalid_api_key"}
      body = Jason.encode!(%{"error" => error})

      result = Checks.realtime_key(req_options: [plug: answer(401, body)])

      assert result.status == :fail
      assert result.detail == "OpenAI did not accept the API key (invalid_api_key)."
    end

    # A restricted key can be refused the model list and still hold a voice call,
    # so only a refusal of the key itself is a failure.
    test "warns when a valid key is refused this request" do
      body = ~s({"error":{"message":"insufficient permissions","code":null}})

      result = Checks.realtime_key(req_options: [plug: answer(403, body)])

      assert result.status == :warn
      assert result.detail =~ "HTTP 403"
      assert result.detail =~ "restricted"
    end

    test "names the code of a refusal that is not a bad key" do
      body = ~s({"error":{"code":"insufficient_quota"}})

      result = Checks.realtime_key(req_options: [plug: answer(403, body)])

      assert result.status == :warn
      assert result.detail =~ "insufficient_quota"
    end

    test "warns when OpenAI answers with a server error" do
      result = Checks.realtime_key(req_options: [plug: answer(503, "{}")])

      assert result.status == :warn
      assert result.detail =~ "HTTP 503"
    end

    test "warns when OpenAI cannot be reached" do
      adapter = fn req -> {req, %Req.TransportError{reason: :nxdomain}} end

      result = Checks.realtime_key(req_options: [adapter: adapter])

      assert result.status == :warn
      assert result.detail =~ "could not reach OpenAI"
    end

    test "warns when voice is on and no key is saved" do
      Application.put_env(:fermix_core, :providers, [])
      adapter = fn _req -> flunk("a probe with no key reached the network") end

      result = Checks.realtime_key(req_options: [adapter: adapter])

      assert result.status == :warn
      assert result.detail =~ "no OpenAI API key"
    end

    # Grok's key is asked of SpaceXAI. SpaceXAI refuses a bad key with 400 or
    # 401, which fails; a 403 can be a team without credits, which warns.
    test "asks SpaceXAI about Grok's key and passes when it is accepted" do
      grok_with_key()

      result = Checks.realtime_key(req_options: [plug: answer(200, ~s({"data":[]}))])

      assert result.status == :ok
      assert result.detail =~ "SpaceXAI accepted the API key"
    end

    test "fails when SpaceXAI refuses Grok's key" do
      grok_with_key()
      body = ~s({"code":"Client specified an invalid argument","error":"Incorrect API key"})

      for status <- [400, 401] do
        result = Checks.realtime_key(req_options: [plug: answer(status, body)])

        assert result.status == :fail
        assert result.detail == "SpaceXAI did not accept the API key (HTTP #{status})."
      end
    end

    test "warns when SpaceXAI refuses this check for another reason" do
      grok_with_key()

      result = Checks.realtime_key(req_options: [plug: answer(403, ~s({"code":"x y"}))])

      assert result.status == :warn
      assert result.detail =~ "SpaceXAI refused this check (HTTP 403)"
    end

    test "warns when SpaceXAI is down or unreachable, or no key is saved" do
      grok_with_key()

      assert Checks.realtime_key(req_options: [plug: answer(503, "{}")]).detail ==
               "SpaceXAI answered HTTP 503; try again later"

      adapter = fn req -> {req, %Req.TransportError{reason: :nxdomain}} end

      assert Checks.realtime_key(req_options: [adapter: adapter]).detail =~
               "could not reach SpaceXAI"

      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test"])
      offline = fn _req -> flunk("a probe with no key reached the network") end
      result = Checks.realtime_key(req_options: [adapter: offline])

      assert result.status == :warn
      assert result.detail == "no SpaceXAI API key is saved, so a voice call cannot start"
    end

    defp grok_with_key do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "xai_realtime")
      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-test"])
    end

    defp answer(status, body) do
      fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, body)
      end
    end
  end

  describe "transcription/0 (M21)" do
    setup do
      transcription = Application.get_env(:fermix_core, :transcription, [])
      providers = Application.get_env(:fermix_core, :providers, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :transcription, transcription)
        Application.put_env(:fermix_core, :providers, providers)
      end)

      Application.put_env(:fermix_core, :providers, [])
      :ok
    end

    test "reports a configured backend with a present credential as :ok" do
      Application.put_env(:fermix_core, :transcription,
        backend: "deepgram",
        deepgram_api_key: "dg-secret"
      )

      result = Checks.transcription()

      assert result.name == "transcription"
      assert result.status == :ok
      assert result.detail =~ "deepgram"
    end

    test "warns when the selected backend has no credential configured" do
      Application.put_env(:fermix_core, :transcription, backend: "deepgram")

      result = Checks.transcription()

      assert result.status == :warn
      assert result.detail =~ "deepgram"
      assert result.detail =~ "not configured"
    end

    test "warns when the configured backend is unknown" do
      Application.put_env(:fermix_core, :transcription, backend: "vosk")

      result = Checks.transcription()

      assert result.status == :warn
      assert result.detail =~ "Unknown"
    end
  end

  describe "transcription/0 on-device backend (M21 Phase 2b)" do
    setup do
      transcription = Application.get_env(:fermix_core, :transcription, [])
      plugins = Application.get_env(:fermix_core, :plugins, [])
      fermix_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("checks-local-stt")

      System.put_env("FERMIX_HOME", home)
      Application.put_env(:fermix_core, :plugins, [])
      Application.put_env(:fermix_core, :transcription, backend: "local")

      on_exit(fn ->
        Application.put_env(:fermix_core, :transcription, transcription)
        Application.put_env(:fermix_core, :plugins, plugins)
        restore_fermix_home(fermix_home)
        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    # The row must not say "set a key": the on-device backend has none, and an
    # operator sent looking for one never finds it.
    test "names the missing sidecar and carries the installer's own fix line" do
      result = Checks.transcription(releases: FermixTestSupport.SttPins.for_this_host())

      assert result.status == :warn
      assert result.detail =~ "backend local needs its sidecar"
      refute result.detail =~ "set a key"
    end

    # Nothing to install fixes a machine with no build, so the row must not send
    # the operator to an install, and never to the sidecar-author loop.
    test "a machine with no build says so instead of naming an install" do
      result = Checks.transcription(releases: %{})

      assert result.status == :warn
      assert result.detail =~ "isn't available on this machine"
      assert result.detail =~ "Choose another transcription backend"
      refute result.detail =~ "needs its sidecar"
      refute result.detail =~ "dev_local"
    end

    test "names the missing language pack once the sidecar is present", ctx do
      install_fake_stt_sidecar(ctx.home)

      result = Checks.transcription()

      assert result.status == :warn
      assert result.detail =~ "backend local needs its language pack"
    end
  end

  describe "meetings/0 (M21 Phase 3)" do
    setup do
      meetings = Application.get_env(:fermix_core, :meetings, [])
      plugins = Application.get_env(:fermix_core, :plugins, [])
      fermix_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("checks-meetings")

      System.put_env("FERMIX_HOME", home)
      Application.put_env(:fermix_core, :plugins, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :meetings, meetings)
        Application.put_env(:fermix_core, :plugins, plugins)
        restore_fermix_home(fermix_home)
        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "reports the subsystem as disabled" do
      Application.put_env(:fermix_core, :meetings, enabled: false)

      result = Checks.meetings()

      assert result.name == "meetings"
      assert result.status == :ok
      assert result.detail =~ "disabled"
    end

    test "warns when it is enabled with no usable lane" do
      Application.put_env(:fermix_core, :meetings, enabled: true)

      result = Checks.meetings()

      assert result.status == :warn
      assert result.detail =~ "no lane is usable"
      # A release is pinned now (host-independently — `pinned_tag/0` is a build
      # constant), so the remedy names the setup card rather than a dev_local build.
      assert result.detail =~ "fermix setup"
    end

    test "reports the usable lanes and the profile custody note", ctx do
      Application.put_env(:fermix_core, :meetings,
        enabled: true,
        zoom_account_id: "acct",
        zoom_client_id: "client",
        zoom_client_secret: "secret",
        zoom_ws_subscription_id: "sub"
      )

      install_fake_meetbot_sidecar(ctx.home)
      :ok = FermixCore.Meetings.SidecarInstaller.mark_browser_installed()

      result = Checks.meetings()

      assert result.status == :ok
      assert result.detail =~ "meet sidecar installed"
      assert result.detail =~ "zoom rtms configured"
      # The custody note for a bot that never signed in. Assert the stable core
      # plus the CURRENT surface (the card's Configure modal on the Plugins
      # page) — the old "profile: absent" rendering and the Meetings tab it
      # pointed at are both gone (7ec3a33), and this assertion rotted with them.
      assert result.detail =~ "bot not signed in"
      assert result.detail =~ "Meeting Notetaker → Configure"
    end

    # `browser_note` was computed and discarded, so the operator's only warning
    # surface said the Meet lane was fine while a join would die when the
    # sidecar could not launch Chromium.
    test "warns when the Meet sidecar has no browser even though Zoom works", ctx do
      Application.put_env(:fermix_core, :meetings,
        enabled: true,
        zoom_account_id: "acct",
        zoom_client_id: "client",
        zoom_client_secret: "secret",
        zoom_ws_subscription_id: "sub"
      )

      install_fake_meetbot_sidecar(ctx.home)

      result = Checks.meetings()

      assert result.status == :warn
      assert result.detail =~ "browser not installed"
      assert result.detail =~ "zoom rtms configured"
    end

    test "warns with the browser remedy when the Meet lane is the only lane", ctx do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_fake_meetbot_sidecar(ctx.home)

      result = Checks.meetings()

      assert result.status == :warn
      assert result.detail =~ "browser not installed"
    end
  end

  defp install_fake_stt_sidecar(home) do
    {:ok, target} = FermixCore.Transcription.Local.SidecarInstaller.target()
    write_dev_local_binary!(home, "stt_sidecar", target, "fermix-stt")
  end

  defp install_fake_meetbot_sidecar(home) do
    {:ok, target} = FermixCore.Meetings.SidecarInstaller.target()
    write_dev_local_binary!(home, "meetbot_sidecar", target, "fermix-meetbot")
  end

  # Presence, not content: the doctor rows never run a sidecar, so an empty
  # executable file is a faithful stand-in for an installed one.
  defp write_dev_local_binary!(home, plugin, target, command) do
    dev_local = Path.join(home, "dev-local")
    binary = Path.join([dev_local, plugin, "bin", target, command])

    File.mkdir_p!(Path.dirname(binary))
    File.write!(binary, "")
    File.chmod!(binary, 0o755)
    Application.put_env(:fermix_core, :plugins, dev_local: dev_local)
  end

  defp restore_fermix_home(nil), do: System.delete_env("FERMIX_HOME")
  defp restore_fermix_home(value), do: System.put_env("FERMIX_HOME", value)

  describe "channel_health/1" do
    setup do
      original_registry = Application.get_env(:fermix_channels, :channel_registry)
      healthy = Application.get_env(:fermix_channels, :doctor_healthy_channel)
      broken = Application.get_env(:fermix_channels, :doctor_broken_channel)

      on_exit(fn ->
        restore_env(:fermix_channels, :channel_registry, original_registry)
        restore_env(:fermix_channels, :doctor_healthy_channel, healthy)
        restore_env(:fermix_channels, :doctor_broken_channel, broken)
      end)

      :ok
    end

    test "fails when an enabled channel health probe fails" do
      Application.put_env(:fermix_channels, :channel_registry, [
        %{
          name: "healthy",
          config_key: :doctor_healthy_channel,
          adapter: HealthyChannel,
          remote?: true,
          transport: :webhook,
          child: nil
        },
        %{
          name: "broken",
          config_key: :doctor_broken_channel,
          adapter: BrokenChannel,
          remote?: true,
          transport: :webhook,
          child: nil
        }
      ])

      Application.put_env(:fermix_channels, :doctor_healthy_channel, enabled: true)
      Application.put_env(:fermix_channels, :doctor_broken_channel, enabled: true)

      result = Checks.channel_health()

      assert result.name == "channel health"
      assert result.status == :fail
      assert result.detail =~ "healthy=ok"
      assert result.detail =~ "broken=error"
      assert result.detail =~ "auth failed: bad credential"
    end
  end

  describe "service_unit/1" do
    test "warns when no unit is installed (test environment has none)" do
      result = Checks.service_unit()
      assert result.name == "service unit"
      assert result.status in [:ok, :warn]
    end

    test "an installed, current unit is ok" do
      result = Checks.service_unit(installed?: &(&1 == :user), drifted?: fn _scope -> false end)

      assert result.status == :ok
      assert result.detail =~ "user-scope unit installed"
    end

    # "Installed" alone read green on a unit written by an older version — the
    # exact state that leaves a daemon running an outdated PATH, which is how
    # coding-agent CLIs go undetected. Nothing else reports it: `upgrade` never
    # rewrites the unit and refuses outright on a Homebrew install, so this check
    # is the only thing that can send the operator to `fermix setup`.
    test "a stale unit warns and names the verb that rewrites it" do
      result = Checks.service_unit(installed?: &(&1 == :user), drifted?: fn _scope -> true end)

      assert result.status == :warn
      assert result.detail =~ "stale"
      assert result.detail =~ "fermix setup"
    end

    test "drift is reported for a system-scope unit too" do
      result = Checks.service_unit(installed?: &(&1 == :system), drifted?: fn _scope -> true end)

      assert result.status == :warn
      assert result.detail =~ "system-scope"
    end
  end

  describe "daemon_socket/1" do
    test "warns when nothing is listening" do
      result = Checks.daemon_socket()
      assert result.name == "daemon socket"
      assert result.status in [:ok, :warn, :fail]
    end

    test "ok when the daemon version matches this binary" do
      vsn = to_string(Application.spec(:fermix_core, :vsn))
      client = fn -> {:ok, hello(vsn)} end

      result = Checks.daemon_socket(client: client)

      assert result.status == :ok
      assert result.detail =~ "running, version #{vsn}"
    end

    # The skew verdict moved to its own row (M38 §11.3): this row answers "is
    # something answering", and one fact per row is what keeps the two from
    # disagreeing.
    test "reports liveness and leaves the engine comparison to its own row" do
      client = fn -> {:ok, hello("0.0.1")} end

      result = Checks.daemon_socket(client: client)

      assert result.status == :ok
      assert result.detail =~ "running, version 0.0.1"
      refute result.detail =~ "`fermix restart`"
    end

    # A daemon that answers something other than management v1 is a failure with
    # a next step, not an inspected term the reader has to decode.
    test "fails with the daemon's own words when the reply is not management v1" do
      client = fn -> {:error, :invalid_management_response} end

      result = Checks.daemon_socket(client: client)

      assert result.status == :fail
      assert result.detail =~ "management protocol v1"
      assert result.detail =~ "`fermix restart`"
    end

    defp hello(version) do
      %{
        "protocol" => %{"current_version" => 1, "minimum_version" => 1, "maximum_version" => 1},
        "engine" => %{"product_version" => version, "pid" => "1"}
      }
    end
  end

  describe "opik_readiness/1" do
    test "ok and off when the daemon reports disabled, naming both switches" do
      client = fn "observability" ->
        {:ok,
         %{
           "status" => "ok",
           "observability" => %{"status" => "disabled", "enabled" => false, "destinations" => []}
         }}
      end

      result = Checks.opik_readiness(client: client)

      assert result.name == "trace export"
      assert result.status == :ok
      assert result.detail =~ "off"
      assert result.detail =~ "FERMIX_OPIK_ENABLED"
      assert result.detail =~ "FERMIX_ARIZE_PHOENIX_ENABLED"
    end

    test "ok with each destination's endpoint and project when enabled and ready" do
      client = fn "observability" ->
        {:ok,
         %{
           "status" => "ok",
           "observability" => %{
             "status" => "enabled_ready",
             "enabled" => true,
             "loaded" => true,
             "attached" => true,
             "destinations" => [
               %{
                 "name" => "opik",
                 "base_url" => "http://localhost:5173/api",
                 "project" => "fermix"
               },
               %{
                 "name" => "arize_phoenix",
                 "base_url" => "http://localhost:6006",
                 "project" => "fermix-dev"
               }
             ]
           }
         }}
      end

      result = Checks.opik_readiness(client: client)

      assert result.name == "trace export"
      assert result.status == :ok
      assert result.detail =~ "opik http://localhost:5173/api (project fermix)"
      assert result.detail =~ "arize_phoenix http://localhost:6006 (project fermix-dev)"
    end

    test "fails when enabled but the exporter is missing from the build" do
      client = fn "observability" ->
        {:ok, %{"status" => "ok", "observability" => %{"status" => "enabled_missing_app"}}}
      end

      result = Checks.opik_readiness(client: client)

      assert result.name == "trace export"
      assert result.status == :fail
      assert result.detail =~ "not loaded"
    end

    test "warns when enabled and loaded but the reporter is not attached" do
      client = fn "observability" ->
        {:ok, %{"status" => "ok", "observability" => %{"status" => "enabled_not_attached"}}}
      end

      result = Checks.opik_readiness(client: client)

      assert result.status == :warn
      assert result.detail =~ "not attached"
    end

    test "warns on a ready report that names no destination" do
      client = fn "observability" ->
        {:ok,
         %{
           "status" => "ok",
           "observability" => %{"status" => "enabled_ready", "destinations" => []}
         }}
      end

      result = Checks.opik_readiness(client: client)

      assert result.status == :warn
      assert result.detail =~ "unexpected observability report"
    end

    test "warns when the daemon is not running" do
      client = fn "observability" -> {:error, :not_running} end

      result = Checks.opik_readiness(client: client)

      assert result.name == "trace export"
      assert result.status == :warn
      assert result.detail =~ "not running"
    end
  end

  describe "acp/1" do
    setup do
      acp = Application.get_env(:fermix_channels, :acp)
      fermix_home = System.get_env("FERMIX_HOME")

      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-checks-acp-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_home)
      System.put_env("FERMIX_HOME", tmp_home)

      on_exit(fn ->
        case acp do
          nil -> Application.delete_env(:fermix_channels, :acp)
          value -> Application.put_env(:fermix_channels, :acp, value)
        end

        case fermix_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      end)

      %{home: tmp_home}
    end

    test "disabled is a quiet ok and never asks the daemon" do
      Application.put_env(:fermix_channels, :acp, enabled: false)
      client = fn _method -> flunk("the daemon must not be queried when acp is disabled") end

      result = Checks.acp(client: client)

      assert result.name == "acp surface"
      assert result.status == :ok
      assert result.detail =~ "disabled"
    end

    test "reports the listening socket when the daemon says the listener is up", %{home: home} do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      socket = Path.join(home, "acp.sock")
      File.write!(socket, "")

      result = Checks.acp(client: health_client(%{"process_alive" => true}))

      assert result.status == :ok
      assert result.detail =~ socket
    end

    test "warns when the listener is up but the socket file is missing" do
      Application.put_env(:fermix_channels, :acp, enabled: true)

      result = Checks.acp(client: health_client(%{"process_alive" => true}))

      assert result.status == :warn
      assert result.detail =~ "missing"
    end

    test "fails when the daemon runs but the listener is absent" do
      Application.put_env(:fermix_channels, :acp, enabled: true)

      result = Checks.acp(client: health_client(%{"process_alive" => false}))

      assert result.status == :fail
      assert result.detail =~ "listener"
    end

    # The device role starts no ACP listener by design (`Home.Role`), so its
    # absence there is the role at work: nobody is sent to the daemon's logs
    # (EC2 test finding 1).
    test "passes in the device role, which starts no listener, and says so" do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      channel = %{"name" => "acp", "enabled" => true, "process_alive" => false}

      client = fn "health" ->
        {:ok, %{"status" => "ok", "health" => %{"role" => "device", "channels" => [channel]}}}
      end

      result = Checks.acp(client: client)

      assert result == %{
               name: "acp surface",
               status: :ok,
               detail: "this engine runs in the device role, which starts no ACP listener"
             }
    end

    test "a record the store refuses still fails the row in the device role", %{home: home} do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      path = connect_identity(home)
      File.chmod!(path, 0o644)

      client = fn "health" ->
        {:ok, %{"status" => "ok", "health" => %{"role" => "device", "channels" => []}}}
      end

      result = Checks.acp(client: client)

      assert result.status == :fail
      assert result.detail =~ "device role"
      assert result.detail =~ "chmod 600"
    end

    test "warns with the socket path when the daemon is not running" do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      client = fn "health" -> {:error, :not_running} end

      result = Checks.acp(client: client)

      assert result.status == :warn
      assert result.detail =~ "daemon not running"
      assert result.detail =~ "acp.sock"
    end

    test "warns when the health reply carries no acp channel" do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      client = fn "health" -> {:ok, %{"status" => "ok", "health" => %{"channels" => []}}} end

      result = Checks.acp(client: client)

      assert result.status == :warn
      assert result.detail =~ "unexpected reply"
    end

    # M29 §17.3 "Visibility": the identity list is data on disk, so it renders
    # from the same row whatever the surface is doing.
    test "lists a connected identity beside the live surface, npub only", %{home: home} do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      File.write!(Path.join(home, "acp.sock"), "")
      connect_identity(home)

      result = Checks.acp(client: health_client(%{"process_alive" => true}))

      assert result.status == :ok
      assert result.detail =~ "1 connected"
      assert result.detail =~ "buzz"
      assert result.detail =~ @identity_npub
      refute result.detail =~ @identity_nsec
      refute result.detail =~ @identity_hex
    end

    test "renders the identity list with the surface DISABLED, and says so", %{home: home} do
      Application.put_env(:fermix_channels, :acp, enabled: false)
      connect_identity(home)
      client = fn _method -> flunk("the daemon must not be queried when acp is disabled") end

      result = Checks.acp(client: client)

      assert result.detail =~ "disabled"
      assert result.detail =~ @identity_npub
      # The one place the consent-by-configuration story could leak: an operator
      # who turns the surface off must be told the record is still there.
      assert result.detail =~ "deletes nothing"
      assert result.detail =~ "fermix acp forget"
      refute result.detail =~ @identity_nsec
    end

    test "lists identities with the daemon DOWN — they are disk state, not liveness", %{
      home: home
    } do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      connect_identity(home)

      result = Checks.acp(client: fn "health" -> {:error, :not_running} end)

      assert result.status == :warn
      assert result.detail =~ "daemon not running"
      assert result.detail =~ @identity_npub
      refute result.detail =~ @identity_nsec
    end

    test "a store with no records leaves the row exactly as it was" do
      Application.put_env(:fermix_channels, :acp, enabled: false)

      result = Checks.acp(client: fn _method -> flunk("no daemon call") end)

      assert result.detail == "disabled"
    end

    test "a record the store refuses fails the row with its own fix line", %{home: home} do
      Application.put_env(:fermix_channels, :acp, enabled: true)
      File.write!(Path.join(home, "acp.sock"), "")
      path = connect_identity(home)
      File.chmod!(path, 0o644)

      result = Checks.acp(client: health_client(%{"process_alive" => true}))

      assert result.status == :fail
      assert result.detail =~ path
      assert result.detail =~ "chmod 600"
      refute result.detail =~ @identity_nsec
    end

    defp health_client(acp_channel) do
      channel = Map.merge(%{"name" => "acp", "enabled" => true}, acp_channel)

      fn "health" ->
        {:ok, %{"status" => "ok", "health" => %{"channels" => [channel]}}}
      end
    end

    # Persist one identity exactly as a client hello does, and hand back its
    # record path.
    defp connect_identity(home) do
      dir = Path.join(home, "acp_identities")

      identity =
        Identity.new(%{
          "BUZZ_PRIVATE_KEY" => @identity_nsec,
          "BUZZ_RELAY_URL" => "wss://relay.example.test",
          "PATH" => "/opt/buzz/bin:/usr/bin"
        })

      {:ok, :created} = IdentityStore.upsert(identity, dir)
      Path.join(dir, "#{@identity_hex}.json")
    end
  end

  describe "recent_log_activity/0" do
    test "returns a result map regardless of log presence" do
      result = Checks.recent_log_activity()
      assert result.name == "log activity"
      assert result.status in [:ok, :warn, :fail]
    end
  end

  describe "binary_integrity/1" do
    test "is not applicable to an app-managed engine, before any probe" do
      result =
        Checks.binary_integrity(
          build_info: AppBuildInfo,
          binary_path: "/Applications/Fermix.app/Contents/Resources/Engine/bin/fermix",
          req_options: [plug: &__MODULE__.raising_manifest_plug/1]
        )

      assert result.name == "binary integrity"
      assert result.status == :not_applicable
      assert result.detail =~ "Fermix.app"
    end

    test "warns when fermix is not on PATH and no path is supplied" do
      result =
        Checks.binary_integrity(
          binary_path: "/definitely/does/not/exist/fermix",
          target: {:linux, :x86_64}
        )

      assert result.name == "binary integrity"
      assert result.status == :fail
      assert result.detail =~ "missing"
    end

    test "fails on sha mismatch against the manifest" do
      blob = "not the real binary content"
      actual = :sha256 |> :crypto.hash(blob) |> Base.encode16(case: :lower)
      tmp = make_tmp_binary(blob)

      result =
        Checks.binary_integrity(
          binary_path: tmp,
          target: {:linux, :x86_64},
          req_options: [plug: &__MODULE__.bad_sha_manifest_plug/1]
        )

      assert result.status == :fail
      # The manifest version and BOTH digests are proof the mismatch branch ran:
      # a manifest that never parsed reports a warn carrying none of them, so
      # this cannot pass by failing to read the manifest at all.
      assert result.detail =~ "sha mismatch vs manifest 1.0.0"
      assert result.detail =~ String.slice(actual, 0, 12)
      assert result.detail =~ "000000000000"
      FermixTestSupport.SafeRm.rm(tmp)
    end

    test "ok on sha match" do
      blob = "exact-binary-content"
      sha = :sha256 |> :crypto.hash(blob) |> Base.encode16(case: :lower)
      tmp = make_tmp_binary(blob)

      Process.put({__MODULE__, :sha}, sha)

      result =
        Checks.binary_integrity(
          binary_path: tmp,
          target: {:linux, :x86_64},
          req_options: [plug: &__MODULE__.matching_sha_manifest_plug/1]
        )

      assert result.status == :ok
      assert result.detail =~ "matches releases.json (v1.0.0)"
      FermixTestSupport.SafeRm.rm(tmp)
    end
  end

  describe "upgrade_available?/1" do
    test "warns when a newer version exists" do
      result =
        Checks.upgrade_available?(req_options: [plug: &__MODULE__.future_manifest_plug/1])

      assert result.name == "upgrade"
      assert result.status == :warn
      assert result.detail =~ "available"
    end

    test "is not applicable to an app-managed engine, before any probe" do
      result =
        Checks.upgrade_available?(
          build_info: AppBuildInfo,
          req_options: [plug: &__MODULE__.raising_manifest_plug/1]
        )

      assert result.name == "upgrade"
      assert result.status == :not_applicable
      assert result.detail =~ "Fermix.app"
    end
  end

  describe "streaming_config/1" do
    test "ok when no channel opted in" do
      result = Checks.streaming_config([])

      assert result.name == "channel streaming"
      assert result.status == :ok
      assert result.detail =~ "off"
    end

    test "ok when an opted-in channel can edit drafts" do
      report = [
        %{channel: :telegram, name: "telegram", streaming: "draft", capability: :draft_edit},
        %{channel: :signal, name: "signal", streaming: "off", capability: :none}
      ]

      result = Checks.streaming_config(report)

      assert result.status == :ok
      assert result.detail =~ "streaming on: telegram=draft"
    end

    test "a capability-derived default reports as the mode it resolved to" do
      # No channel opted in explicitly; these are the defaults the gateway and
      # the report agree on (draft where the channel can edit, block otherwise).
      report = [
        %{
          channel: :telegram,
          name: "telegram",
          streaming: "draft",
          derived: "draft",
          explicit?: false,
          capability: :draft_edit
        },
        %{
          channel: :whatsapp,
          name: "whatsapp",
          streaming: "block",
          derived: "block",
          explicit?: false,
          capability: :none
        }
      ]

      result = Checks.streaming_config(report)

      assert result.status == :ok
      assert result.detail =~ "telegram=draft"
      assert result.detail =~ "whatsapp=block"
      refute result.detail =~ "explicit"
    end

    test "an explicit value shadowing a different derived default carries the hint" do
      # The upgrade-path case: a hand-written streaming = "block" from before
      # the capability-derived default keeps winning silently — doctor is
      # where the shadowing becomes visible.
      report = [
        %{
          channel: :telegram,
          name: "telegram",
          streaming: "block",
          derived: "draft",
          explicit?: true,
          capability: :draft_edit
        }
      ]

      result = Checks.streaming_config(report)

      assert result.status == :ok
      assert result.detail =~ "telegram=block (explicit; unset derives draft)"
    end

    test "an explicit value equal to the derived default carries no hint" do
      report = [
        %{
          channel: :whatsapp,
          name: "whatsapp",
          streaming: "block",
          derived: "block",
          explicit?: true,
          capability: :none
        }
      ]

      result = Checks.streaming_config(report)

      assert result.status == :ok
      assert result.detail =~ "whatsapp=block"
      refute result.detail =~ "explicit"
    end

    test "block mode is ok on any channel — no edit capability required" do
      report = [
        %{channel: :whatsapp, name: "whatsapp", streaming: "block", capability: :none}
      ]

      result = Checks.streaming_config(report)

      assert result.status == :ok
      assert result.detail =~ "whatsapp=block"
    end

    test "warns loudly when streaming is configured on a channel without the capability" do
      report = [
        %{channel: :whatsapp, name: "whatsapp", streaming: "draft", capability: :none}
      ]

      result = Checks.streaming_config(report)

      assert result.status == :warn
      assert result.detail =~ "cannot edit drafts"
      assert result.detail =~ "whatsapp"
    end
  end

  describe "compaction_config/0" do
    setup do
      original_providers = Application.get_env(:fermix_core, :providers, [])
      original_agent = Application.get_env(:fermix_core, :agent, [])
      original_compaction = Application.get_env(:fermix_core, :compaction, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :providers, original_providers)
        Application.put_env(:fermix_core, :agent, original_agent)
        Application.put_env(:fermix_core, :compaction, original_compaction)
      end)

      :ok
    end

    test "reports the active route and threshold trigger point" do
      Application.put_env(:fermix_core, :providers,
        anthropic: [default_model: "claude-haiku-4-5"]
      )

      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :anthropic)
      Application.put_env(:fermix_core, :compaction, enabled: true, threshold: 0.8)

      result = Checks.compaction_config()

      assert result.name == "compaction"
      assert result.status == :ok
      assert result.detail =~ "enabled"
      assert result.detail =~ "anthropic/claude-haiku-4-5"
      assert result.detail =~ "context window 200000"
      assert result.detail =~ "compact at 160000"
    end
  end

  describe "command_owner_config/0" do
    setup do
      original_channels =
        for channel <- [:telegram, :whatsapp, :discord, :slack, :signal, :mobile], into: %{} do
          {channel, Application.get_env(:fermix_channels, channel, [])}
        end

      on_exit(fn ->
        Enum.each(original_channels, fn {channel, config} ->
          Application.put_env(:fermix_channels, channel, config)
        end)
      end)

      :ok
    end

    test "warns when an enabled channel has no owner user id" do
      Application.put_env(:fermix_channels, :telegram, enabled: true)
      Application.put_env(:fermix_channels, :signal, enabled: true, owner_user_id: "+15550001111")

      result = Checks.command_owner_config()

      assert result.name == "command owners"
      assert result.status == :warn
      assert result.detail =~ "telegram"
      assert result.detail =~ "signal=owner set"
    end

    # An owner who allow-listed only their own id and set no owner_user_id is a
    # guest to the gateway: no file access, no attachments. Doctor must say so
    # instead of reporting the sole allow-listed id as a set owner.
    test "warns that a sole allow-listed id without an owner chats at guest trust" do
      for channel <- [:telegram, :discord, :slack, :signal, :mobile] do
        Application.put_env(:fermix_channels, channel, enabled: false)
      end

      Application.put_env(:fermix_channels, :whatsapp,
        enabled: true,
        allowed_sender_ids: ["+15550001111"]
      )

      result = Checks.command_owner_config()

      assert result.status == :warn
      assert result.detail =~ "owner_user_id not set for enabled channels: whatsapp;"
      assert result.detail =~ "guest trust (no file access or attachments)"
      assert result.detail =~ "whatsapp=owner missing (sole allowed id runs as guest)"
    end

    test "treats paired-device mobile ingress as its own command authority" do
      for channel <- [:telegram, :whatsapp, :discord, :slack, :signal] do
        Application.put_env(:fermix_channels, channel, enabled: false)
      end

      Application.put_env(:fermix_channels, :mobile, enabled: true)

      result = Checks.command_owner_config()

      assert result.status == :ok
      assert result.detail =~ "mobile=paired-device authority"
      refute result.detail =~ "owner_user_id not set for enabled channels: mobile"
    end
  end

  describe "sandbox_config/0" do
    test "reports current sandbox posture" do
      result = Checks.sandbox_config()

      assert result.name == "sandbox"
      assert result.status == :ok
      assert result.detail =~ "mode"
    end
  end

  describe "sandbox_trace_suggestions/0" do
    setup do
      previous_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-sandbox-traces")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        case previous_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "suggests parent directory for denied file writes", %{home: home} do
      target = Path.join([home, "Workspace", "app", "lib", "file.ex"])
      write_sandbox_event(home, capability: "file_write", resource: target)

      result = Checks.sandbox_trace_suggestions()

      assert result.name == "sandbox traces"
      assert result.status == :warn
      assert result.detail =~ "fermix grant path #{Path.dirname(target)}"
    end

    test "suggests shell cwd itself for denied shell commands", %{home: home} do
      cwd = Path.join([home, "Workspace", "app"])
      write_sandbox_event(home, capability: "shell", resource: cwd)

      result = Checks.sandbox_trace_suggestions()

      assert result.status == :warn
      assert result.detail =~ "fermix grant path #{cwd}"
      refute result.detail =~ "fermix grant path #{Path.dirname(cwd)};"
    end

    test "passes when no sandbox trace roadblocks exist" do
      result = Checks.sandbox_trace_suggestions()

      assert result.name == "sandbox traces"
      assert result.status == :ok
    end
  end

  describe "auth_file_permissions/0" do
    setup do
      previous_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-auth")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        case previous_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "passes when auth.json is absent" do
      result = Checks.auth_file_permissions()

      assert result.name == "auth perms"
      assert result.status == :ok
      assert result.detail =~ "no auth.json"
    end

    test "fails when auth.json is wider than 0600", %{home: home} do
      path = Path.join(home, "auth.json")
      File.write!(path, "{}")
      File.chmod!(path, 0o644)

      result = Checks.auth_file_permissions()

      assert result.name == "auth perms"
      assert result.status == :fail
      assert result.detail =~ "0o600"
      assert result.detail =~ "chmod 600"
    end
  end

  describe "secret_store/1" do
    setup do
      previous_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-secret-store")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        case previous_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    defp verdict(store, state, sentence), do: %{store: store, state: state, sentence: sentence}

    defmodule AskedWriter do
      def probe(opts) do
        send(self(), {:asked, opts})
        %{store: :keyring, state: :available, sentence: "the keyring answers"}
      end
    end

    # The packaged command starts no supervision tree, so a question to the
    # keyring that asked for a supervised command would end the whole report.
    test "asks the keyring without the supervisor the command does not have" do
      assert %{status: :ok} = Checks.secret_store(store: :keyring, impl: AskedWriter)
      assert_received {:asked, opts}
      assert opts[:supervised] == false and opts[:store] == :keyring
    end

    test "an unlocked keyring passes and says where the secrets are", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "@keyring"
      """)

      result =
        Checks.secret_store(
          store: :keyring,
          verdict: verdict(:keyring, :available, "the keyring answers")
        )

      assert result.name == "secret store"
      assert result.status == :ok
      assert result.detail =~ "new secrets go to the OS keyring"
      assert result.detail =~ "1 in the keyring, 0 in files"
    end

    test "a locked keyring with secrets waiting in it fails, with the count", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "@keyring"

      [fermix_channels.telegram]
      bot_token = "@keyring"
      """)

      result =
        Checks.secret_store(
          store: :keyring,
          verdict: verdict(:keyring, :locked, "the login keyring is locked")
        )

      assert result.status == :fail
      assert result.detail =~ "the login keyring is locked"
      assert result.detail =~ "2 secret(s) stay unreadable"
    end

    test "a locked keyring holding nothing only warns", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "[fermix_core.agent]\nname = \"fermix\"\n")

      result =
        Checks.secret_store(
          store: :keyring,
          verdict: verdict(:keyring, :locked, "the login keyring is locked")
        )

      assert result.status == :warn
    end

    test "an unchecked keyring warns and carries the evidence", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "[fermix_core.agent]\nname = \"fermix\"\n")

      unknown =
        Map.put(
          verdict(:keyring, :unknown, "the keyring's state could not be checked (Locked)"),
          :evidence,
          "exit 1: boom"
        )

      result = Checks.secret_store(store: :keyring, verdict: unknown)

      assert result.status == :warn
      assert result.detail =~ "(exit 1: boom)"
    end

    test "the file store names its directory and counts what each store holds", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core]
      secret_store = "file"

      [fermix_core.providers.openai]
      api_key = "@keyring"

      [fermix_channels.telegram]
      bot_token = "@file"
      """)

      result =
        Checks.secret_store(store: :file, verdict: verdict(:file, :available, "files answer"))

      assert result.status == :ok
      assert result.detail =~ "new secrets go to files under #{Path.join(home, "secrets")}"
      assert result.detail =~ "1 in the keyring, 1 in files"
    end
  end

  describe "plaintext_secrets/0" do
    setup do
      previous_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-secrets")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        case previous_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "warns when setup secrets are still plaintext", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "sk-plain"
      """)

      result = Checks.plaintext_secrets()

      assert result.name == "setup secrets"
      assert result.status == :warn
      assert result.detail =~ "OPENAI_API_KEY"
      assert result.detail =~ Path.join(home, "config.toml")
      assert result.detail =~ "fermix setup --migrate-secrets"
    end

    test "passes when no plaintext setup secrets are present", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "@keyring"
      """)

      result = Checks.plaintext_secrets()

      assert result.name == "setup secrets"
      assert result.status == :ok
    end

    # The one command that should explain a refused boot must not die with a
    # raw stacktrace on the same config that refused it (the tree-less-doctor
    # pitfall class).
    #
    # Scope, stated honestly: this exercises runtime_config_snapshot/0 in
    # isolation. In the shipped binary the release config provider
    # (config/runtime.exs) evaluates the SAME load_runtime_config at boot and
    # raises there, before Fermix.CLI dispatches — so an operator whose
    # config.toml is refused sees the provider's boot error, not this row.
    # Making that row reachable means letting the config provider tolerate a
    # refused config for tree-less CLI verbs, which is a boot-behaviour design
    # decision, not a check-level fix. Until that is decided these assertions
    # pin the function, not the operator's experience.
    test "a config.toml the loader refuses renders a failed check, not a crash", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.browser]
      allow_private_network = true
      """)

      result = Checks.plaintext_secrets()

      assert result.name == "setup secrets"
      assert result.status == :fail
      assert result.detail =~ "config.toml"
      assert result.detail =~ "allow_private_network"
    end

    # Not every refusal on that path is an ArgumentError: the legacy
    # provider-layout refusal is a bare `raise`, i.e. a RuntimeError. A rescue
    # that names only one of them still dies on the other.
    test "a legacy provider layout is a failed check too, not a crash", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.providers.openai]
      provider = "openai"
      """)

      result = Checks.plaintext_secrets()

      assert result.name == "setup secrets"
      assert result.status == :fail
      assert result.detail =~ "config.toml"
      assert result.detail =~ "[fermix_core.agent]"
    end
  end

  describe "auth_probe/1" do
    setup do
      original_providers = Application.get_env(:fermix_core, :providers, [])
      original_agent = Application.get_env(:fermix_core, :agent, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :providers, original_providers)
        Application.put_env(:fermix_core, :agent, original_agent)
      end)

      :ok
    end

    test "ok on probe pass" do
      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-test", default_model: "gpt-5.5"]
      )

      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)

      plug = fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end
      result = Checks.auth_probe(req_options: [plug: plug])

      assert result.name == "auth probe"
      assert result.status == :ok
      assert result.detail =~ "openai/gpt-5.5"
    end

    test "fail on auth_scope_mismatch" do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-bad"])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, "{}") end
      result = Checks.auth_probe(req_options: [plug: plug])

      assert result.status == :fail
      assert result.detail =~ "api.openai.com"
    end

    test "warn on misconfigured provider" do
      Application.put_env(:fermix_core, :providers, openai: [])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)

      result = Checks.auth_probe()
      assert result.status == :warn
      assert result.detail =~ "api_key"
    end

    test "warn on transient 5xx" do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test"])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)

      plug = fn conn -> Plug.Conn.send_resp(conn, 503, "service unavailable") end
      result = Checks.auth_probe(req_options: [plug: plug])

      assert result.status == :warn
      assert result.detail =~ "503"
    end

    defp cloudflare_520(conn) do
      page = File.read!(Path.expand("../../../fixtures/providers/cloudflare_520.html", __DIR__))

      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(520, page)
    end

    # One probe cannot tell a blip from an outage, so a 5xx stays a warning;
    # `provider_health` judges the history. The detail is the sentence every
    # failed call carries, never the page Cloudflare answered with.
    test "a 520 with Cloudflare's page warns with the sentence" do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-test"])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai)

      result = Checks.auth_probe(req_options: [plug: &cloudflare_520/1])

      assert result.status == :warn

      assert result.detail ==
               "OpenAI answered HTTP 520 from Cloudflare in front of the provider, " <>
                 "with an HTML error page instead of an API answer"

      refute result.detail =~ "transient"
    end

    # The owner's case (2026-10-14): the OpenAI Codex probe is a real turn
    # through the adapter, and Cloudflare answered it with the same page.
    test "an OpenAI Codex 520 warns with the same sentence" do
      Application.put_env(:fermix_core, :providers, openai_codex: [default_model: "gpt-6.1-sol"])
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openai_codex)

      {result, _log} =
        with_log(fn ->
          Checks.auth_probe(
            chatgpt_route_status: fn _opts -> :ok end,
            access_token: "plan-token",
            req_options: [plug: &cloudflare_520/1]
          )
        end)

      assert result.status == :warn

      assert result.detail ==
               "OpenAI Codex answered HTTP 520 from Cloudflare in front of the provider, " <>
                 "with an HTML error page instead of an API answer"
    end
  end

  # The local Doctor's view of the primary provider: the calls the trace already
  # recorded, read from a temporary trace directory.
  describe "provider_health/1" do
    setup do
      dir = FermixTestSupport.SafeRm.make_tmp_dir!("checks-provider-health")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      %{dir: dir, now: ~U[2026-10-14 03:00:00Z]}
    end

    # A row is written as JSON; a string is written as the raw line it is.
    defp health(dir, now, rows) do
      day = Path.join(dir, "2026-10-14")
      File.mkdir_p!(day)
      File.write!(Path.join(day, "llm_call.jsonl"), Enum.map(rows, &[jsonl(&1), "\n"]))
      Checks.provider_health(trace_dir: dir, now: now, provider: :openai_codex)
    end

    defp jsonl(raw) when is_binary(raw), do: raw
    defp jsonl(row), do: Jason.encode!(row)

    defp call(now, minutes_ago, status, fields \\ %{}) do
      ts = now |> DateTime.add(-minutes_ago * 60) |> DateTime.to_iso8601()

      Map.merge(
        %{"provider" => "openai_codex", "status" => status, "ts" => ts},
        fields
      )
    end

    test "passes when the latest call succeeded", %{dir: dir, now: now} do
      result = health(dir, now, [call(now, 3, "ok")])

      assert result.name == "provider health"
      assert result.status == :ok
      assert result.detail =~ "3 minutes ago"
    end

    test "warns when the latest call failed after one that worked", %{dir: dir, now: now} do
      failed = call(now, 2, "error", %{"error_status" => 520, "error" => "bad gateway"})
      result = health(dir, now, [call(now, 9, "ok"), failed])

      assert result.status == :warn
      assert result.detail =~ "HTTP 520: bad gateway"
    end

    test "fails when every call failed", %{dir: dir, now: now} do
      failed = call(now, 2, "error", %{"error_status" => 520, "error" => "bad gateway"})
      result = health(dir, now, [call(now, 9, "error"), failed])

      assert result.status == :fail
      assert result.detail =~ "all 2 calls"
    end

    test "names the unreadable lines it skipped", %{dir: dir, now: now} do
      result = health(dir, now, [call(now, 9, "ok"), "{\"cut", call(now, 3, "ok")])

      assert result.status == :ok
      assert result.detail =~ "3 minutes ago"
      assert result.detail =~ "1 unreadable line"
    end

    test "warns, naming the file, when the call record cannot be read", %{dir: dir, now: now} do
      not_a_dir = Path.join(dir, "file")
      File.write!(not_a_dir, "")

      result = Checks.provider_health(trace_dir: not_a_dir, now: now, provider: :openai_codex)

      assert result.status == :warn
      assert result.detail =~ Path.join([not_a_dir, "2026-10-14", "llm_call.jsonl"])
      assert result.detail =~ "not a directory"
    end
  end

  # Under `macos_app` the release feed is not this engine's update source, so a
  # reachable feed would be a wrong answer, not merely a slow one.
  def raising_manifest_plug(_conn), do: raise("release manifest fetch must not run")

  def bad_sha_manifest_plug(conn) do
    body = manifest_with_sha("0000000000000000000000000000000000000000000000000000000000000000")

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end

  def matching_sha_manifest_plug(conn) do
    sha = Process.get({__MODULE__, :sha})
    body = manifest_with_sha(sha)

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end

  def future_manifest_plug(conn) do
    body = %{
      "schema_version" => 1,
      "latest" => "99.0.0",
      "releases" => [
        %{
          "version" => "99.0.0",
          "published_at" => "2099-01-01T00:00:00Z",
          "artifacts" => []
        }
      ]
    }

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end

  defp manifest_with_sha(sha) do
    %{
      "schema_version" => 1,
      "latest" => "1.0.0",
      "releases" => [
        %{
          "version" => "1.0.0",
          "published_at" => "2026-01-01T00:00:00Z",
          "artifacts" => [
            %{
              "target" => "linux-x86_64",
              "url" => "#{@release_base}/fermix_linux_x86_64",
              "sha256" => sha,
              "sig_url" => "#{@release_base}/fermix_linux_x86_64.sig",
              "cert_url" => "#{@release_base}/fermix_linux_x86_64.pem"
            }
          ]
        }
      ]
    }
  end

  defp make_tmp_binary(content) do
    path =
      Path.join(
        System.tmp_dir!(),
        "fermix-doctor-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.write!(path, content)
    path
  end

  defp write_sandbox_event(home, fields) do
    dir = Path.join([home, "traces", Date.utc_today() |> Date.to_iso8601()])
    File.mkdir_p!(dir)

    row =
      %{
        type: "sandbox_event",
        decision: "deny",
        reason_tag: "outside_root",
        resource: Keyword.fetch!(fields, :resource),
        capability: Keyword.fetch!(fields, :capability)
      }
      |> Jason.encode!()

    File.write!(Path.join(dir, "sandbox_event.jsonl"), row <> "\n", [:append])
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  describe "auth_token_expiry/0" do
    setup do
      previous_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-auth-expiry")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        case previous_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      :ok
    end

    test "ok when there is no auth file" do
      assert %{name: "auth tokens", status: :ok} = Checks.auth_token_expiry()
    end

    test "ok when no token is stale" do
      :ok = Store.write(:openai_codex, token_entry(3600))

      assert %{status: :ok} = Checks.auth_token_expiry()
    end

    test "warns and names only the stale profiles" do
      :ok = Store.write(Store.profile(:openai_codex), token_entry(-7200))
      :ok = Store.write("gmail:primary", token_entry(3600))

      assert %{status: :warn, detail: detail} = Checks.auth_token_expiry()
      assert detail =~ Store.profile(:openai_codex)
      refute detail =~ "gmail:primary"
    end

    # The old Codex-client grant still sits under the bare `openai_codex` key in
    # an upgraded auth.json, but nothing reads it any more, so it is no stale
    # token of Fermix's.
    test "ignores the old Codex-client entry nothing reads any more" do
      :ok = Store.write("openai_codex", token_entry(-7200))

      assert %{status: :ok} = Checks.auth_token_expiry()
    end
  end

  defp token_entry(expires_in_seconds) do
    %{
      auth_mode: "oauth2",
      provider: "google",
      tokens: %{access_token: "at", refresh_token: "rt"},
      expires_at: DateTime.add(DateTime.utc_now(), expires_in_seconds, :second),
      last_refresh: nil,
      status: "ready"
    }
  end

  # NOTE: every test here injects `quota:`, so none exercises the real
  # `Artifacts.admission_check/1`. That is deliberate (hermetic), but it is also
  # why the tree-less abort that killed the whole `doctor` verb was invisible
  # here — and it cannot be fixed at this level: `mix test` boots the supervision
  # tree, so a supervised probe always succeeds in this process no matter what
  # the call site passes. The mechanism is pinned one level down, in
  # `Harness.ArtifactsTest`, where a dead supervisor name reproduces the CLI's
  # world for real.
  describe "computer_history/1" do
    test "a system with no recorder says so" do
      result = Checks.computer_history(recorder?: false)
      assert result.name == "computer history"
      assert result.status == :ok

      assert result.detail ==
               "no recorder on this computer: a Mac or a Linux computer records, and an " <>
                 "Always On server records none"
    end

    # M97 stage 4, D3: compux never switches an application's accessibility on, so
    # on Linux the row says which applications that leaves out, and where they
    # are named.
    test "on Linux an enabled recorder says which applications record only with accessibility on" do
      result =
        Checks.computer_history(
          recorder?: true,
          system: :linux,
          config: [enabled: true, apps: ["Firefox", "Code"], summarizer: :local],
          routes: {:ok, [loopback_route()]}
        )

      assert result.detail =~ "2 app(s) allowlisted"

      assert result.detail =~
               "On Linux an application records only while it publishes its controls on the " <>
                 "accessibility bus: Chromium, Electron and Qt applications do so only while " <>
                 "accessibility is on in your session; /history status names the allowlisted " <>
                 "applications that recorded nothing."

      refute Checks.computer_history(
               recorder?: true,
               system: :macos,
               config: [enabled: true, apps: ["com.apple.Safari"], summarizer: :local],
               routes: {:ok, [loopback_route()]}
             ).detail =~ "On Linux"
    end

    test "macOS + disabled config reports off" do
      result = Checks.computer_history(recorder?: true, config: [enabled: false])
      assert result.status == :ok
      assert result.detail =~ "off"
    end

    test "macOS + enabled local summarizer reports on-device + the app allowlist size" do
      # The chain is injected because the row now reports the chain posture too:
      # without it this case would read whatever provider config ran before it.
      result =
        Checks.computer_history(
          recorder?: true,
          config: [enabled: true, apps: ["com.apple.Safari"], summarizer: :local],
          routes: {:ok, [loopback_route()]}
        )

      assert result.status == :ok
      assert result.detail =~ "on"
      assert result.detail =~ "on-device"
      assert result.detail =~ "1 app(s) allowlisted"
      # M32.1 §2.1: there is no per-site filter to count any more.
      refute result.detail =~ "site"
    end

    test "macOS + Tier-3 summarizer flags the remote egress" do
      result =
        Checks.computer_history(
          recorder?: true,
          config: [enabled: true, summarizer: :anthropic],
          routes: {:ok, [route(:anthropic)]}
        )

      assert result.detail =~ "anthropic (remote"
    end

    # §9.4: "enabled but unsurfaceable" was designed and never surfaced anywhere.
    # This row is one of the three places that now says it.
    test "an enabled rail names the pinned chain and the failover it turns off" do
      result =
        Checks.computer_history(
          recorder?: true,
          config: [enabled: true, summarizer: :local, remote_summaries: [:openai]],
          routes: {:ok, [route(:openai), route(:anthropic)]}
        )

      assert result.status == :ok
      assert result.detail =~ "history turns run on openai"
      assert result.detail =~ "failover to anthropic is off while history is on"
    end

    test "an ungranted primary is a WARN naming the grant that would surface it" do
      result =
        Checks.computer_history(
          recorder?: true,
          config: [enabled: true, summarizer: :local],
          routes: {:ok, [route(:anthropic)]}
        )

      assert result.status == :warn
      assert result.detail =~ "history cannot surface"
      assert result.detail =~ ~s(remote_summaries = ["anthropic"])
    end

    test "a chain that could not be built is reported, never raised" do
      result =
        Checks.computer_history(
          recorder?: true,
          config: [enabled: true, summarizer: :local],
          routes: {:error, :multiple_primary}
        )

      assert result.status == :ok
      assert result.detail =~ "provider chain could not be built"
    end

    defp route(provider),
      do: {%{provider: provider, base_url: "https://api.#{provider}.example/v1"}, []}

    defp loopback_route, do: {%{provider: :ollama, base_url: "http://localhost:11434/v1"}, []}
  end

  describe "skill_curation/1" do
    test "skips when curation is disabled" do
      assert Checks.skill_curation(skill_curation_enabled: false) == nil
    end

    test "warns when memory persistence is off" do
      result =
        Checks.skill_curation(
          skill_curation_enabled: true,
          memory_enabled: false,
          delivery_target: :no_delivery_target
        )

      assert result.name == "skill curation"
      assert result.status == :warn
      assert result.detail =~ "memory persistence is off"
    end

    test "warns with the fix when no owner-private delivery target resolves" do
      result =
        Checks.skill_curation(
          skill_curation_enabled: true,
          memory_enabled: true,
          delivery_target: :no_delivery_target
        )

      assert result.status == :warn
      assert result.detail =~ "/skills proposals"
      assert result.detail =~ "owner_user_id"
    end

    test "reports the resolved target when delivery works" do
      result =
        Checks.skill_curation(
          skill_curation_enabled: true,
          memory_enabled: true,
          delivery_target: {:ok, %{platform: "telegram", destination: "owner-1"}}
        )

      assert result.status == :ok
      assert result.detail =~ "telegram:owner-1"
    end

    # M106 §8: the Fermix app's inbox is named as a place, never its word.
    test "names the Fermix app as a place when proposals deliver there" do
      result =
        Checks.skill_curation(
          skill_curation_enabled: true,
          memory_enabled: true,
          delivery_target: {:ok, %{platform: "companion", destination: "main"}}
        )

      assert result.status == :ok
      assert result.detail == "proposals deliver to the Fermix app"
    end
  end

  describe "harness/1" do
    test "skips (nil) when disabled and no vendor CLI is present" do
      assert Checks.harness(
               harness_enabled: false,
               detections: both_absent(),
               counts: %{active: 0, pending: 0, dead_letter: 0},
               quota: :ok
             ) == nil
    end

    test "disabled but a CLI present is a quiet ok naming how to enable" do
      result =
        Checks.harness(
          harness_enabled: false,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          counts: :skipped,
          quota: :ok
        )

      assert result.name == "coding harness"
      assert result.status == :ok
      assert result.detail =~ "disabled in config"
      assert result.detail =~ "enable [fermix_core.harness]"
    end

    test "enabled with an authenticated vendor and a synced registry is ok" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", true, "claude 2.0.0", :authenticated)
          },
          registry: registry,
          counts: %{active: 1, pending: 0, dead_letter: 0},
          quota: :ok
        )

      assert result.status == :ok
      assert result.detail =~ "codex codex 1.0.0 (sign-in found)"
      assert result.detail =~ "1 active, 0 pending delivery, 0 dead-letter"
      assert result.detail =~ "artifacts within quota"
    end

    test "reports first-use consent state as an info-grade detail, never changing status" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      base = [
        harness_enabled: true,
        detections: %{
          "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
          "claude" => detection("claude", false, nil, :absent)
        },
        registry: registry,
        counts: %{active: 0, pending: 0, dead_letter: 0},
        quota: :ok
      ]

      not_yet = Checks.harness(Keyword.put(base, :harness_approved, false))
      assert not_yet.detail =~ "consent: not yet approved"
      assert not_yet.status == :ok

      approved = Checks.harness(Keyword.put(base, :harness_approved, true))
      assert approved.detail =~ "consent: approved"
      assert approved.status == :ok
    end

    test "enabled with no vendor CLI at all warns (the feature can't run, but doesn't hard-fail)" do
      result =
        Checks.harness(
          harness_enabled: true,
          detections: both_absent(),
          registry: empty_registry(),
          counts: :skipped,
          quota: :ok
        )

      assert result.status == :warn
      assert result.detail =~ "codex not installed"
      assert result.detail =~ "claude not installed"
    end

    test "installed but unauthenticated vendor warns" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :absent),
            "claude" => detection("claude", false, nil, :absent)
          },
          registry: registry,
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota: :ok
        )

      assert result.status == :warn
      assert result.detail =~ "codex codex 1.0.0 (not signed in)"
    end

    test "dead-letter deliveries warn with the count surfaced" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          registry: registry,
          counts: %{active: 0, pending: 1, dead_letter: 2},
          quota: :ok
        )

      assert result.status == :warn
      assert result.detail =~ "2 dead-letter"
    end

    test "a boot-registry vs current-PATH disagreement warns to restart" do
      # codex is on PATH now but was NOT registered at boot (empty registry) —
      # a restart would sync the advertised tools.
      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          registry: empty_registry(),
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota: :ok
        )

      assert result.status == :warn
      assert result.detail =~ "restart to sync the coding tools"
    end

    # One tool starts any of them, so a second CLI needs no restart.
    test "a CLI installed beside one that was there at boot asks for no restart" do
      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", true, "claude 2.0.0", :authenticated)
          },
          registry: registry_with([FermixCore.Tools.CodingRun]),
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota: :ok
        )

      assert result.status == :ok
      refute result.detail =~ "restart"
    end

    test "a breached artifact quota fails (admission is hard-blocked)" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          registry: registry,
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota:
            {:error,
             {:artifact_quota,
              %{
                kind: :quota_exceeded,
                used_bytes: 6 * 1_073_741_824,
                quota_bytes: 5 * 1_073_741_824
              }}}
        )

      assert result.status == :fail
      assert result.detail =~ "artifact quota exceeded"
    end

    test "low free space warns without hard-failing" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          registry: registry,
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota:
            {:error,
             {:artifact_quota,
              %{
                kind: :below_min_free,
                free_bytes: 1_073_741_824,
                min_free_bytes: 2 * 1_073_741_824
              }}}
        )

      assert result.status == :warn
      assert result.detail =~ "low free space"
    end

    # M98 D10: a found sign-in file is not proof the vendor accepts it, so the
    # row says what was found, and an agent whose run failed to sign in warns.
    test "an agent whose last run failed to sign in reads signed out and warns" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", true, "claude 2.0.0", :unverified)
          },
          sign_in_marks: {:ok, %{"codex" => %{run_id: "hr_0a1b2c3d4e5f"}}},
          registry: registry,
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota: :ok
        )

      assert result.status == :warn
      assert result.detail =~ "codex codex 1.0.0 (signed out (a run failed to sign in))"
      assert result.detail =~ "claude claude 2.0.0 (sign-in not verified)"
    end

    test "marks that cannot be read are said, and warn" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          sign_in_marks: {:error, :enotdir},
          registry: registry,
          counts: %{active: 0, pending: 0, dead_letter: 0},
          quota: :ok
        )

      assert result.status == :warn
      assert result.detail =~ "codex codex 1.0.0 (sign-in found)"
      assert result.detail =~ "sign-in marks unreadable (:enotdir)"
    end

    test "unavailable run counts skip honestly instead of crashing" do
      registry = registry_with([FermixCore.Tools.CodingRun])

      result =
        Checks.harness(
          harness_enabled: true,
          detections: %{
            "codex" => detection("codex", true, "codex 1.0.0", :authenticated),
            "claude" => detection("claude", false, nil, :absent)
          },
          registry: registry,
          counts: :skipped,
          quota: :ok
        )

      assert result.status == :ok
      assert result.detail =~ "run counts skipped"
    end
  end

  defp both_absent do
    %{
      "codex" => detection("codex", false, nil, :absent),
      "claude" => detection("claude", false, nil, :absent)
    }
  end

  defp detection(vendor, available?, version, auth) do
    %{
      vendor: vendor,
      binary: if(available?, do: "/usr/bin/#{vendor}"),
      available?: available?,
      version: version,
      auth: auth
    }
  end

  defp registry_with(tool_modules) do
    name = :"harness_doctor_reg_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: name})

    Enum.each(tool_modules, fn module ->
      :ok = CapabilityRegistry.register(name, Builtin.from_tool_module(module))
    end)

    name
  end

  defp empty_registry do
    name = :"harness_doctor_reg_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: name})
    name
  end

  defp place_probe_opts(id) do
    [
      host: @linux,
      computers_opts: [records: %{}],
      req_options: [plug: {Req.Test, id}],
      net_resolver: fn "api.search.brave.com" -> {:ok, [{93, 184, 216, 34}]} end
    ]
  end

  defp place_ok_plug(test_pid) do
    id = :"checks_place_probe_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn ->
      send(test_pid, {:place_probe_request, URI.decode_query(conn.query_string)})

      place_probe_json(conn, 200, %{
        "results" => [%{"title" => "Eiffel Tower", "url" => "https://toureiffel.example/visit"}]
      })
    end)

    id
  end

  defp place_status_plug(status) do
    id = :"checks_place_status_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn -> place_probe_json(conn, status, %{"error" => "nope"}) end)

    id
  end

  defp place_probe_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  describe "home_permissions/0" do
    setup do
      previous = System.get_env("FERMIX_HOME")

      tmp_home =
        Path.join(System.tmp_dir!(), "fermix-checks-home-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_home)
      System.put_env("FERMIX_HOME", tmp_home)

      on_exit(fn ->
        case previous do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(tmp_home)
      end)

      %{home: tmp_home}
    end

    test "ok when the home is 0700", %{home: home} do
      File.chmod!(home, 0o700)

      result = Checks.home_permissions()

      assert result.name == "home perms"
      assert result.status == :ok
      assert result.detail =~ "0700"
    end

    test "fails with the octal mode and a literal fix when world-readable", %{home: home} do
      File.chmod!(home, 0o755)

      result = Checks.home_permissions()

      assert result.status == :fail
      assert result.detail =~ "755"
      assert result.detail =~ "chmod 700 #{home}"
    end

    # The self-heal is the whole point: an install created before the mode was
    # enforced must be repaired by an ordinary boot, not by the operator.
    test "ensure_workspace/0 repairs a world-readable home", %{home: home} do
      File.chmod!(home, 0o755)

      assert :ok = ConfigStore.ensure_workspace()

      assert Checks.home_permissions().status == :ok
    end
  end

  describe "cosign/1" do
    test "ok when cosign resolves" do
      result = Checks.cosign(cosign_path: "/opt/homebrew/bin/cosign")

      assert result.name == "cosign"
      assert result.status == :ok
      assert result.detail =~ "/opt/homebrew/bin/cosign"
    end

    # M38 §11.3: the row reports the executable this host actually resolved. On a
    # packaged install that can be the distribution's own cosign or the bundled
    # one, and which answered is the fact the operator needs.
    test "names the resolved bundled executable on a packaged host" do
      result =
        Checks.cosign(cosign_path: "/usr/lib/fermix/cosign", build_info: PackagedBuildInfo)

      assert result.status == :ok
      assert result.detail =~ "/usr/lib/fermix/cosign"
    end

    # Both features fail closed without it, and the `curl | sh` install path
    # never supplies it — so the message has to name both, or the operator
    # learns about it from an unrelated-looking refusal much later.
    test "warns naming both features that refuse without it" do
      result = Checks.cosign(cosign_path: nil)

      assert result.status == :warn
      assert result.detail =~ "fermix upgrade"
      assert result.detail =~ "fermix plugins install"
    end

    test "the macOS remedy stays Homebrew's" do
      result = Checks.cosign(cosign_path: nil, build_info: StandaloneBuildInfo, linux?: false)

      assert result.detail =~ "brew install cosign"
      refute result.detail =~ "apt"
    end

    # A packaged host has no Homebrew, and telling its operator to run `brew` is
    # the same class of defect as telling a Wayland user to switch to X11.
    test "a packaged host is told its own families and the bundled fallback" do
      result = Checks.cosign(cosign_path: nil, build_info: PackagedBuildInfo)

      assert result.detail =~ "sudo apt install cosign"
      assert result.detail =~ "sudo dnf install cosign"
      assert result.detail =~ "sudo zypper install cosign"
      assert result.detail =~ "/usr/lib/fermix/cosign"
      refute result.detail =~ "brew"
    end

    test "a standalone Linux host is pointed at the upstream project" do
      result = Checks.cosign(cosign_path: nil, build_info: StandaloneBuildInfo, linux?: true)

      assert result.detail =~ "github.com/sigstore/cosign"
      refute result.detail =~ "brew"
    end
  end

  # M38 §9.2/§11.3. The verdict is `VersionSkew.compare/2`'s, so this row can
  # never disagree with `fermix status` or `fermix service status --json`.
  describe "engine_alignment/1" do
    test "the installed engine answering is a pass" do
      result =
        Checks.engine_alignment(
          build_info: PackagedBuildInfo,
          client: fn -> {:ok, engine_hello(PackagedBuildInfo.public_identity())} end
        )

      assert result.name == "engine alignment"
      assert result.status == :ok
      assert result.detail =~ "1.2.3"
    end

    test "a different build id warns and names the restart" do
      running = %{PackagedBuildInfo.public_identity() | "build_id" => "release-8"}

      result =
        Checks.engine_alignment(
          build_info: PackagedBuildInfo,
          client: fn -> {:ok, engine_hello(running)} end
        )

      assert result.status == :warn
      assert result.detail =~ "Run `fermix restart` to load the installed engine."
    end

    # §9.2: an identity Fermix cannot establish is not evidence of skew, and
    # warning on it would send an operator to restart a current daemon.
    test "an absent build id stays a note rather than a warning" do
      running = %{PackagedBuildInfo.public_identity() | "build_id" => nil}

      result =
        Checks.engine_alignment(
          build_info: PackagedBuildInfo,
          client: fn -> {:ok, engine_hello(running)} end
        )

      assert result.status == :not_applicable
      assert result.detail =~ "no build id"
      refute result.detail =~ "fermix restart"
    end

    test "a daemon of another distribution is a failure, not a restart" do
      running = %{PackagedBuildInfo.public_identity() | "distribution_identity" => "standalone"}

      result =
        Checks.engine_alignment(
          build_info: PackagedBuildInfo,
          client: fn -> {:ok, engine_hello(running)} end
        )

      assert result.status == :fail
      assert result.detail =~ "different Fermix build"
      refute result.detail =~ "fermix restart"
    end

    test "nothing answering is not a comparison" do
      result =
        Checks.engine_alignment(
          build_info: PackagedBuildInfo,
          client: fn -> {:error, :not_running} end
        )

      assert result.status == :not_applicable
      assert result.detail =~ "no daemon is answering"
    end

    # The brew-upgrade state on a standalone install: no build id on either
    # side, so the product version is the generation and the row must still fire.
    test "a standalone install compares product versions" do
      running = %{StandaloneBuildInfo.public_identity() | "product_version" => "0.5.6"}

      result =
        Checks.engine_alignment(
          build_info: StandaloneBuildInfo,
          client: fn -> {:ok, engine_hello(running)} end
        )

      assert result.status == :warn
      assert result.detail =~ "fermix restart"
    end

    defp engine_hello(engine) do
      %{
        "protocol" => %{"current_version" => 1, "minimum_version" => 1, "maximum_version" => 1},
        "engine" => Map.put(engine, "pid", "1")
      }
    end
  end

  # M38 §9.3, §11.3: one answer to package ownership, shared with `fermix
  # upgrade`, so the row and the refusal can never name different managers.
  describe "package_origin/1" do
    test "a packaged engine is named with no ownership tool on the host" do
      result =
        Checks.package_origin(
          build_info: PackagedBuildInfo,
          binary_path: "/usr/bin/fermix",
          find_executable: fn _tool -> nil end
        )

      assert result.name == "package origin"
      assert result.status == :ok
      assert result.detail =~ "this machine's package manager"
      assert result.detail =~ "sudo apt update"
      refute result.detail =~ "linux_package"
    end

    test "an engine from the Linux app's package names the app's updates and no command" do
      result =
        Checks.package_origin(
          build_info: PackagedBuildInfo,
          binary_path: "/usr/bin/fermix",
          find_executable: fn tool -> if tool == "dpkg", do: "/usr/bin/dpkg" end,
          cmd: fn "/usr/bin/dpkg", ["-S", "/usr/bin/fermix"] ->
            {"fermix-desktop: /usr/bin/fermix", 0}
          end
        )

      assert result.status == :ok

      assert result.detail ==
               "the Fermix app's package owns this binary; update it in Settings > Updates in the Fermix app"
    end

    test "a host package database that owns the binary is reported with its command" do
      result =
        Checks.package_origin(
          build_info: StandaloneBuildInfo,
          binary_path: "/usr/bin/fermix",
          find_executable: fn
            "dpkg" -> "/usr/bin/dpkg"
            _other -> nil
          end,
          cmd: fn "/usr/bin/dpkg", ["-S", "/usr/bin/fermix"] -> {"fermix: /usr/bin/fermix", 0} end
        )

      assert result.status == :ok
      assert result.detail =~ "dpkg"
      assert result.detail =~ "sudo apt update"
    end

    test "a binary nothing owns says the updater handles it" do
      result =
        Checks.package_origin(
          build_info: StandaloneBuildInfo,
          binary_path: "/opt/fermix/bin/fermix",
          find_executable: fn _tool -> nil end
        )

      assert result.status == :ok
      assert result.detail =~ "/opt/fermix/bin/fermix"
      assert result.detail =~ "fermix upgrade"
    end

    test "a fermix that is not on PATH is a warning, not an invented owner" do
      result =
        Checks.package_origin(
          build_info: StandaloneBuildInfo,
          resolve_self: fn -> nil end,
          find_executable: fn _tool -> nil end
        )

      assert result.status == :warn
      assert result.detail =~ "not on PATH"
    end
  end

  # M38 §4.3, §11.3. Every state goes through the shared inspector, so the row
  # and `fermix service install` can never report different linger.
  describe "linger/1" do
    test "not applicable off Linux" do
      assert Checks.linger(linux?: false, build_info: StandaloneBuildInfo) == nil
    end

    test "a packaged install is always in scope, unit probe or not" do
      result =
        Checks.linger(
          linux?: true,
          build_info: PackagedBuildInfo,
          find_executable: fn _name -> "/usr/bin/loginctl" end,
          username: fn _opts -> "ada" end,
          cmd: fn "loginctl", _args -> {"yes\n", 0} end
        )

      assert result.name == "linger"
      assert result.status == :ok
      assert result.detail =~ "survives logout"
    end

    test "disabled fails with the one command that fixes it" do
      result =
        Checks.linger(
          linux?: true,
          build_info: PackagedBuildInfo,
          find_executable: fn _name -> "/usr/bin/loginctl" end,
          username: fn _opts -> "ada" end,
          cmd: fn "loginctl", _args -> {"no\n", 0} end
        )

      assert result.status == :fail
      assert result.detail =~ "sudo loginctl enable-linger ada"
    end

    # An absent login manager is a different outcome with NO command: there is
    # nothing for the operator to run until systemd's login manager exists.
    test "an absent loginctl warns and names no command" do
      result =
        Checks.linger(
          linux?: true,
          build_info: PackagedBuildInfo,
          find_executable: fn _name -> nil end
        )

      assert result.status == :warn
      assert result.detail =~ "Install systemd's login manager on this host."
      refute result.detail =~ "enable-linger"
    end

    test "an account Fermix cannot determine is its own warning" do
      result =
        Checks.linger(
          linux?: true,
          build_info: PackagedBuildInfo,
          find_executable: fn _name -> "/usr/bin/loginctl" end,
          username: fn _opts -> nil end
        )

      assert result.status == :warn
      assert result.detail =~ "which account"
    end

    test "a loginctl that will not answer quotes it rather than assuming off" do
      result =
        Checks.linger(
          linux?: true,
          build_info: PackagedBuildInfo,
          find_executable: fn _name -> "/usr/bin/loginctl" end,
          username: fn _opts -> "ada" end,
          cmd: fn "loginctl", _args -> {"Failed to look up user", 1} end
        )

      assert result.status == :warn
      assert result.detail =~ "Failed to look up user"
    end
  end

  # M38 §4.5, §11.3. A packaged install owns no unit of its own, so the question
  # is whether the package's unit is effective and a home is bound to it.
  describe "service_unit/1 on a packaged install" do
    test "the vendor unit with a bound home passes" do
      result = packaged_unit_row(packaged_status())

      assert result.status == :ok
      assert result.detail =~ "/home/ada/.fermix"
    end

    test "a legacy generated unit warns with the adoption verb" do
      status =
        put_in(packaged_status(), ["unit"], %{
          "effective_path" => "/home/ada/.config/systemd/user/fermix.service",
          "vendor" => false,
          "legacy_generated" => true,
          "foreign" => false,
          "need_daemon_reload" => false
        })

      result = packaged_unit_row(status)

      assert result.status == :warn
      assert result.detail =~ "Run `fermix service install` to adopt this service."
      assert result.detail =~ "/home/ada/.config/systemd/user/fermix.service"
    end

    # A file Fermix did not write is named and left alone, never rewritten as
    # drift: the standalone row's whole job is the opposite and must not leak.
    test "a foreign unit fails naming its path" do
      status =
        put_in(packaged_status(), ["unit"], %{
          "effective_path" => "/etc/systemd/user/fermix.service",
          "vendor" => false,
          "legacy_generated" => false,
          "foreign" => true,
          "need_daemon_reload" => false
        })

      result = packaged_unit_row(status)

      assert result.status == :fail
      assert result.detail =~ "/etc/systemd/user/fermix.service"
      refute result.detail =~ "stale"
    end

    test "an unbound home warns rather than reporting a working service" do
      status =
        put_in(packaged_status(), ["binding"], %{
          "state" => "unbound",
          "home" => nil,
          "reason" => nil
        })

      result = packaged_unit_row(status)

      assert result.status == :warn
      assert result.detail =~ "no home is bound"
    end

    test "a malformed binding fails with the reason the reader can act on" do
      status =
        put_in(packaged_status(), ["binding"], %{
          "state" => "invalid",
          "home" => nil,
          "reason" => "the recorded home is not an absolute path"
        })

      result = packaged_unit_row(status)

      assert result.status == :fail
      assert result.detail =~ "not an absolute path"
    end

    test "a pending reload warns" do
      status = put_in(packaged_status(), ["unit", "need_daemon_reload"], true)
      result = packaged_unit_row(status)

      assert result.status == :warn
      assert result.detail =~ "reload"
    end

    # An unreachable user manager is not a broken unit: it is a session with no
    # service manager, and it keeps the sentence the CLI already publishes.
    test "an unreachable user manager warns with the published sentence" do
      result = Checks.service_unit(build_info: PackagedBuildInfo, service: RefusingService)

      assert result.status == :warn
      assert result.detail =~ "no user service manager"
    end

    defp packaged_unit_row(status) do
      Process.put(:fake_service_status, status)

      Checks.service_unit(build_info: PackagedBuildInfo, service: AnsweringService)
    end

    defp packaged_status do
      %{
        "binding" => %{"state" => "bound", "home" => "/home/ada/.fermix", "reason" => nil},
        "unit" => %{
          "effective_path" => "/usr/lib/systemd/user/fermix.service",
          "vendor" => true,
          "legacy_generated" => false,
          "foreign" => false,
          "need_daemon_reload" => false
        }
      }
    end
  end
end
