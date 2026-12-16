defmodule Fermix.MixProject do
  use Mix.Project

  alias FermixCore.Release.AppEngineManifest
  alias FermixCore.Release.IrohHelper
  alias FermixCore.Release.SipHelper

  def project do
    [
      apps_path: "apps",
      version: "0.22.1",
      start_permanent: Mix.env() == :prod,
      # The dev daemon recompiles edited sources inside its running VM
      # (`code_reloader`). With consolidated protocols on that VM's path, a
      # recompiled struct that derives a protocol warns that its
      # implementation has no effect, the reload fails under
      # `warnings_as_errors`, and Mix replays the recorded warning on every
      # later compile, so the daemon no longer starts (docs/lessons.md,
      # Replayed compile warnings). Dev therefore dispatches protocols
      # unconsolidated; test and release builds consolidate as before.
      consolidate_protocols: Mix.env() != :dev,
      deps: deps(),
      aliases: aliases(),
      releases: releases(),
      dialyzer: [plt_add_apps: [:ex_unit, :mix]],
      listeners: [Phoenix.CodeReloader]
    ]
  end

  defp deps do
    [
      {:burrito, "~> 1.5"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:stream_data, "~> 1.0", only: [:dev, :test]}
    ]
  end

  def cli do
    [preferred_envs: [quality: :test]]
  end

  defp aliases do
    [
      setup: ["deps.get", "cmd git config core.hooksPath .githooks"],
      quality: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "dialyzer",
        "test"
      ]
    ]
  end

  defp releases do
    applications = release_applications()

    [
      fermix: [
        applications: applications,
        include_executables_for: [:unix],
        steps: [&__MODULE__.coding_boot/1, :assemble, &Burrito.wrap/1],
        burrito: [
          # Built into the wrapper, relative to the umbrella root a release
          # builds from: a working directory the account cannot open is
          # refused in one sentence before the VM starts (rel/burrito_plugin.zig).
          plugin: "rel/burrito_plugin.zig",
          targets: [
            # DISCLAIM_TARGET reaches fermix_nif's Makefile through Burrito's
            # NIF recompile step so the macOS-only disclaim exec shim is
            # cross-compiled per target (an executable — it cannot use the
            # recompile step's CC, which bakes in `-shared`).
            macos_aarch64: [
              os: :darwin,
              cpu: :aarch64,
              nif_env: [{"DISCLAIM_TARGET", "aarch64-macos"}]
            ],
            macos_x86_64: [
              os: :darwin,
              cpu: :x86_64,
              nif_env: [{"DISCLAIM_TARGET", "x86_64-macos"}]
            ],
            # LANDLOCK_TARGET does the same for the Linux-only Landlock exec
            # shim that runs the agent's commands (OS_SANDBOX_ENFORCEMENT
            # stage B): a static musl executable per target.
            linux_aarch64: [
              os: :linux,
              cpu: :aarch64,
              nif_env: [{"LANDLOCK_TARGET", "aarch64-linux-musl"}]
            ],
            linux_x86_64: [
              os: :linux,
              cpu: :x86_64,
              nif_env: [{"LANDLOCK_TARGET", "x86_64-linux-musl"}]
            ]
          ],
          # Each target packs beam-machine's newest native runtime under the
          # build machine's newer Erlang code (FermixCore.Release.NativeRuntime)
          # and puts that runtime's native libraries where the release loads
          # them. Each then places its pinned fermix-iroh helper (M62 stage 5)
          # and its pinned fermix-sip phone helper (M108) in its own work_dir,
          # after the NIF recompile and before packing.
          extra_steps: [
            fetch: [pre: [FermixCore.Release.NativeRuntime]],
            patch: [
              post: [
                FermixCore.Release.NativeLibraries,
                FermixCore.Release.IrohHelper,
                FermixCore.Release.SipHelper
              ]
            ]
          ]
        ]
      ],
      fermix_app_engine: [
        applications: applications,
        include_executables_for: [:unix],
        steps: [
          &__MODULE__.validate_app_engine/1,
          &__MODULE__.build_app_engine_assets/1,
          &__MODULE__.coding_boot/1,
          :assemble,
          &__MODULE__.place_app_engine_helpers/1,
          &__MODULE__.write_app_engine_manifest/1
        ]
      ],
      # The Linux distribution package's engine (M38 §1.3, §2.2). Its own
      # release name gives the packaged payload its own extraction namespace
      # (`fermix_linux_package_erts-…`) and its own override variable
      # (`FERMIX_LINUX_PACKAGE_INSTALL_DIR`, which the vendor unit sets), so a
      # standalone install and a packaged one at the same version never touch
      # each other's extracted tree. The musl steps move the musl loader off
      # `/tmp` and onto the root-owned address the package materialises; the
      # pinned fermix-iroh and fermix-sip helpers are placed before the
      # interpreter rewrite, so the payload it scans is the one that ships.
      fermix_linux_package: [
        applications: applications,
        include_executables_for: [:unix],
        steps: [
          &__MODULE__.validate_linux_package/1,
          &__MODULE__.coding_boot/1,
          :assemble,
          &Burrito.wrap/1
        ],
        burrito: [
          plugin: "rel/burrito_plugin.zig",
          targets: [
            linux_aarch64: [
              os: :linux,
              cpu: :aarch64,
              nif_env: [{"LANDLOCK_TARGET", "aarch64-linux-musl"}]
            ],
            linux_x86_64: [
              os: :linux,
              cpu: :x86_64,
              nif_env: [{"LANDLOCK_TARGET", "x86_64-linux-musl"}]
            ]
          ],
          extra_steps: [
            fetch: [
              pre: [FermixCore.Release.NativeRuntime],
              post: [FermixCore.Release.PackagedMuslRuntime]
            ],
            patch: [
              post: [
                FermixCore.Release.NativeLibraries,
                FermixCore.Release.IrohHelper,
                FermixCore.Release.SipHelper,
                FermixCore.Release.PackagedInterpreter
              ]
            ]
          ]
        ]
      ]
    ]
  end

  @doc false
  @spec validate_linux_package(Mix.Release.t()) :: Mix.Release.t()
  def validate_linux_package(release) do
    case FermixCore.BuildInfo.validate_linux_package(FermixCore.BuildInfo.identity()) do
      :ok ->
        release

      {:error, {:invalid_build_info, field}} ->
        Mix.raise(
          "cannot assemble fermix_linux_package: invalid immutable build field #{field}; " <>
            "recompile with FERMIX_BUILD_DISTRIBUTION=linux_package and the required " <>
            "FERMIX_BUILD_* inputs"
        )
    end
  end

  @doc false
  @spec validate_app_engine(Mix.Release.t()) :: Mix.Release.t()
  def validate_app_engine(release) do
    case FermixCore.BuildInfo.validate_current_app_engine() do
      :ok ->
        release

      {:error, {:invalid_build_info, field}} ->
        Mix.raise(
          "cannot assemble fermix_app_engine: invalid immutable build field #{field}; " <>
            "recompile in a clean build path with the required FERMIX_BUILD_* inputs"
        )
    end
  end

  # The engine serves the setup UI's stylesheet and bundle from fermix_web's
  # priv/static; a release assembled without `assets.deploy` 404s both and the
  # app's embedded setup pane renders as raw unstyled HTML. Building here (not
  # in each caller's build script) means every `mix release fermix_app_engine`
  # ships working assets, including the first one from a clean worktree.
  @doc false
  @spec build_app_engine_assets(Mix.Release.t()) :: Mix.Release.t()
  def build_app_engine_assets(release) do
    Enum.each(["assets.setup", "assets.deploy"], &run_web_assets_task/1)
    release
  end

  defp run_web_assets_task(task) do
    opts = [
      cd: Path.join(__DIR__, "apps/fermix_web"),
      env: [{"MIX_ENV", "prod"}],
      into: IO.stream()
    ]

    case System.cmd("mix", [task], opts) do
      {_streamed, 0} ->
        :ok

      {_streamed, status} ->
        Mix.raise("cannot assemble fermix_app_engine: `mix #{task}` exited #{status}")
    end
  end

  # After `:assemble` and before the manifest, so the inventory lists both
  # pinned helpers and checks their architecture: fermix-iroh (M62 stage 5)
  # and the fermix-sip phone helper (M108).
  @doc false
  @spec place_app_engine_helpers(Mix.Release.t()) :: Mix.Release.t()
  def place_app_engine_helpers(release) do
    release
    |> IrohHelper.place_in_release()
    |> SipHelper.place_in_release()
  end

  @doc false
  @spec write_app_engine_manifest(Mix.Release.t()) :: Mix.Release.t()
  def write_app_engine_manifest(release) do
    case AppEngineManifest.write(release.path) do
      {:ok, _manifest} ->
        release

      {:error, reason} ->
        Mix.raise("cannot write fermix_app_engine manifest: #{inspect(reason)}")
    end
  end

  @doc false
  @spec coding_boot(Mix.Release.t()) :: Mix.Release.t()
  def coding_boot(%Mix.Release{} = release) do
    # Shared ERTS, independent boot script. No runtime.exs or personal OTP tree.
    apps = [
      :kernel,
      :stdlib,
      :compiler,
      :elixir,
      :logger,
      :crypto,
      :jason,
      :fermix_nif,
      :fermix_coding
    ]

    modes = Enum.map(apps, &{&1, :permanent})
    %{release | boot_scripts: Map.put(release.boot_scripts, :coding, modes)}
  end

  defp release_applications do
    [
      fermix_core: :permanent,
      fermix_coding: :load,
      fermix_channels: :permanent,
      fermix_web: :permanent,
      fermix_nif: :temporary,
      mdns_lite: :load
    ]
  end
end
