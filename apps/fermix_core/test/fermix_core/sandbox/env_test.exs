defmodule FermixCore.Sandbox.EnvTest do
  use ExUnit.Case, async: false

  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.Env
  alias FermixCore.Tools.Shell

  @context %{agent_name: "test_agent", conversation_key: :test}
  @names ["FERMIX_TEST_SECRET", "FERMIX_TEST_ABSENT"]

  setup do
    originals = Enum.map(@names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(originals, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  test "shell does not inherit undeclared env values" do
    System.put_env("FERMIX_TEST_SECRET", "hidden")
    root = FermixTestSupport.SafeRm.make_tmp_dir!("sandbox-env")
    context = context(root, [])

    assert {:ok, result} =
             Shell.execute(%{"command" => "printf \"$FERMIX_TEST_SECRET\""}, context)

    assert result.success == true
    assert result.output == ""

    FermixTestSupport.SafeRm.rm_rf!(root)
  end

  test "shell receives selected env values" do
    System.put_env("FERMIX_TEST_SECRET", "visible")
    root = FermixTestSupport.SafeRm.make_tmp_dir!("sandbox-env")
    config = [mode: :strict, workspace_root: root, env: [allow: ["FERMIX_TEST_SECRET"]]]

    assert {:ok, result} =
             Shell.execute(
               %{"command" => "printf \"$FERMIX_TEST_SECRET\""},
               context(root, config)
             )

    assert result.success == true
    assert result.output == "visible"

    FermixTestSupport.SafeRm.rm_rf!(root)
  end

  # One allowed name the daemon cannot read must not refuse every command: a
  # stale entry took the shell tool down for every session for 26 days while
  # each command asked for nothing but `date`. The name is reported by name,
  # with the same remedy sentence the CLI prints, and everything else passes.
  test "an allowed name that cannot be resolved is reported and the rest still pass" do
    System.put_env("FERMIX_TEST_SECRET", "visible")
    System.delete_env("FERMIX_TEST_ABSENT")

    config = Config.normalize(env: [allow: ["FERMIX_TEST_SECRET", "FERMIX_TEST_ABSENT"]])

    assert {:ok, built} = Env.build(config)
    assert {"FERMIX_TEST_SECRET", "visible"} in built.env
    refute List.keymember?(built.env, "FERMIX_TEST_ABSENT", 0)
    assert built.resolved == ["FERMIX_TEST_SECRET"]

    assert built.unresolved == [
             %{name: "FERMIX_TEST_ABSENT", reason: {:missing_env, "FERMIX_TEST_ABSENT"}}
           ]

    message = Env.format_error({:missing_env, "FERMIX_TEST_ABSENT"})
    assert message =~ "FERMIX_TEST_ABSENT has no value Fermix can read"
  end

  # M45 §4.10: the remedy names the doors every install has, the sandbox
  # settings and, on a server with no keyring, the service's env file, and the
  # readiness row speaks the same sentence.
  test "a missing value names the sandbox settings and the server env file" do
    message = Env.format_error({:missing_env, "FERMIX_TEST_ABSENT"})

    assert message =~ Env.missing_env_remedy()
    assert Env.missing_env_remedy() =~ "sandbox settings"
    assert Env.missing_env_remedy() =~ "`~/.config/fermix/env`"
    assert Env.missing_env_remedy() =~ "restart Fermix"
    refute message =~ "fermix sandbox env set"
  end

  test "every allowed name resolving reports nothing unresolved" do
    System.put_env("FERMIX_TEST_SECRET", "visible")

    assert {:ok, built} = Env.build(Config.normalize(env: [allow: ["FERMIX_TEST_SECRET"]]))
    assert built.resolved == ["FERMIX_TEST_SECRET"]
    assert built.unresolved == []
  end

  # A consumer that names a variable it needs (a harness adapter, a command
  # capability) is not the allow list: its request is a requirement, and a
  # requirement that cannot be met is an error, never a silent omission.
  test "a name a consumer requests explicitly must resolve" do
    System.delete_env("FERMIX_TEST_ABSENT")

    assert {:error, {:missing_env, "FERMIX_TEST_ABSENT"}} =
             Env.build(Config.normalize(env: [allow: []]), ["FERMIX_TEST_ABSENT"])
  end

  test "a requested name that is also allowed is still a requirement" do
    System.delete_env("FERMIX_TEST_ABSENT")

    assert {:error, {:missing_env, "FERMIX_TEST_ABSENT"}} =
             Env.build(Config.normalize(env: [allow: ["FERMIX_TEST_ABSENT"]]), [
               "FERMIX_TEST_ABSENT"
             ])
  end

  test "a requested name that is also allowed counts as resolved once, even when listed twice" do
    System.put_env("FERMIX_TEST_SECRET", "visible")

    config =
      Config.normalize(env: [allow: ["FERMIX_TEST_SECRET", "FERMIX_TEST_SECRET"]])

    assert {:ok, built} = Env.build(config, ["FERMIX_TEST_SECRET"])
    assert {"FERMIX_TEST_SECRET", "visible"} in built.env
    assert built.resolved == ["FERMIX_TEST_SECRET"]
    assert built.unresolved == []
  end

  # `mode = "all"` is the whole daemon environment only while nothing is named;
  # denying the one allowed name narrows to the default keys and never widens.
  describe "mode all" do
    test "nothing named passes the daemon environment minus the deny list" do
      System.put_env("FERMIX_TEST_SECRET", "visible")
      System.put_env("FERMIX_TEST_ABSENT", "denied-value")

      config = Config.normalize(env: [mode: :all, deny: ["FERMIX_TEST_ABSENT"]])

      assert {:ok, built} = Env.build(config)
      assert {"FERMIX_TEST_SECRET", "visible"} in built.env
      refute List.keymember?(built.env, "FERMIX_TEST_ABSENT", 0)
      assert List.keymember?(built.env, "HOME", 0)
      assert built.resolved == []
      assert built.unresolved == []
    end

    test "denying the only allowed name leaves the default keys, never everything" do
      System.put_env("FERMIX_TEST_SECRET", "visible")
      System.put_env("FERMIX_TEST_ABSENT", "unnamed-value")

      config =
        Config.normalize(
          env: [mode: :all, allow: ["FERMIX_TEST_SECRET"], deny: ["FERMIX_TEST_SECRET"]]
        )

      assert {:ok, built} = Env.build(config)
      refute List.keymember?(built.env, "FERMIX_TEST_SECRET", 0)
      refute List.keymember?(built.env, "FERMIX_TEST_ABSENT", 0)
      assert List.keymember?(built.env, "HOME", 0)
      assert built.resolved == []
      assert built.unresolved == []
    end

    test "an allowed name resolves by name and the rest of the environment stays out" do
      System.put_env("FERMIX_TEST_SECRET", "visible")
      System.put_env("FERMIX_TEST_ABSENT", "unnamed-value")

      config = Config.normalize(env: [mode: :all, allow: ["FERMIX_TEST_SECRET"]])

      assert {:ok, built} = Env.build(config)
      assert {"FERMIX_TEST_SECRET", "visible"} in built.env
      refute List.keymember?(built.env, "FERMIX_TEST_ABSENT", 0)
      assert built.resolved == ["FERMIX_TEST_SECRET"]
    end
  end

  test "command env source reads a structured helper command" do
    config =
      Config.normalize(
        env: [
          allow: ["FERMIX_TEST_SECRET"],
          sources: %{
            "FERMIX_TEST_SECRET" => [
              source: :command,
              command: "/bin/echo",
              args: ["from-helper"]
            ]
          }
        ]
      )

    assert {:ok, built} = Env.build(config)
    assert {"FERMIX_TEST_SECRET", "from-helper"} in built.env
    assert built.unresolved == []
  end

  test "build_command/3 threads supervised: false (tree-less fermix sandbox verb)" do
    config =
      Config.normalize(
        env: [
          allow: ["FERMIX_TEST_SECRET"],
          sources: %{
            "FERMIX_TEST_SECRET" => [
              source: :command,
              command: "/bin/echo",
              args: ["from-helper"]
            ]
          }
        ]
      )

    assert {:ok, env} = Env.build_command(config, ["FERMIX_TEST_SECRET"], supervised: false)
    assert {"FERMIX_TEST_SECRET", "from-helper"} in env
  end

  test "command env source rejects multi-line helper output" do
    config =
      Config.normalize(
        env: [
          allow: ["FERMIX_TEST_SECRET"],
          sources: %{
            "FERMIX_TEST_SECRET" => [
              source: :command,
              command: "/bin/sh",
              args: ["-c", "printf 'one\\ntwo\\n'"]
            ]
          }
        ]
      )

    assert {:ok, built} = Env.build(config)

    assert built.unresolved == [
             %{name: "FERMIX_TEST_SECRET", reason: :env_command_output_not_single_value}
           ]

    refute List.keymember?(built.env, "FERMIX_TEST_SECRET", 0)

    assert {:error, :env_command_output_not_single_value} =
             Env.build_command(config, ["FERMIX_TEST_SECRET"])
  end

  test "command env source rejects oversized helper output" do
    config =
      command_source_config(["-c", "head -c 9000 /dev/zero | tr '\\0' 'a'"], 5_000)

    assert {:ok, built} = Env.build(config)

    assert built.unresolved == [
             %{name: "FERMIX_TEST_SECRET", reason: :env_command_output_too_large}
           ]

    assert {:error, :env_command_output_too_large} =
             Env.build_command(config, ["FERMIX_TEST_SECRET"])
  end

  test "missing helper executable returns an error instead of crashing" do
    missing = "/no/such/helper-#{System.unique_integer([:positive])}"

    config =
      Config.normalize(
        env: [
          allow: ["FERMIX_TEST_SECRET"],
          sources: %{
            "FERMIX_TEST_SECRET" => [source: :command, command: missing, args: []]
          }
        ]
      )

    assert {:ok, built} = Env.build(config)

    assert built.unresolved == [
             %{name: "FERMIX_TEST_SECRET", reason: {:env_command_not_found, missing}}
           ]

    assert {:error, {:env_command_not_found, ^missing}} =
             Env.build_command(config, ["FERMIX_TEST_SECRET"])

    message = Env.format_error({:env_command_not_found, missing})
    assert message =~ missing
    assert message =~ "change the command the settings file sets for that variable"
    refute message =~ ~r/\bfermix\s+[a-z]/
  end

  test "helper timeout kills the OS child" do
    marker =
      Path.join(System.tmp_dir!(), "fermix_env_kill_#{System.unique_integer([:positive])}")

    on_exit(fn -> FermixTestSupport.SafeRm.rm(marker) end)

    config = command_source_config(["-c", "sleep 0.4; touch #{marker}"], 100)

    assert {:ok, built} = Env.build(config)

    assert [%{name: "FERMIX_TEST_SECRET", reason: {:env_command_timeout, _command, 100}}] =
             built.unresolved

    Process.sleep(800)
    refute File.exists?(marker), "helper child outlived the timeout — touch ran to completion"
  end

  # M45 §4.8: every allow-list lookup for one command shares one budget, so a
  # locked keychain with several names costs a command the budget once, not a
  # timeout per name. The command still runs; what did not resolve in time is
  # reported with its own reason.
  # `date` in a command must read the clock every time Fermix shows is stated on
  # (`FermixCore.Clock`), not the server's own zone: one clock across the engine.
  describe "the time zone" do
    setup do
      previous = Application.get_env(:fermix_core, :personalization)

      on_exit(fn ->
        case previous do
          nil -> Application.delete_env(:fermix_core, :personalization)
          value -> Application.put_env(:fermix_core, :personalization, value)
        end
      end)

      :ok
    end

    test "every built env sets TZ to the owner's zone" do
      Application.put_env(:fermix_core, :personalization, timezone: "America/New_York")

      assert {:ok, built} = Env.build(Config.normalize(env: [allow: []]))
      assert {"TZ", "America/New_York"} in built.env

      assert {:ok, all} = Env.build(Config.normalize(env: [mode: :all]))
      assert {"TZ", "America/New_York"} in all.env

      assert {:ok, command_env} = Env.build_command(Config.normalize(env: [allow: []]), [])
      assert {"TZ", "America/New_York"} in command_env
    end

    test "with no zone configured TZ is UTC, the zone the date note then states" do
      Application.put_env(:fermix_core, :personalization, [])

      assert {:ok, built} = Env.build(Config.normalize(env: [allow: []]))
      assert {"TZ", "Etc/UTC"} in built.env
    end

    test "TZ is the child's ordinary environment, never scrubbed as a credential" do
      assert Env.values_for([{"TZ", "America/New_York"}], ["TZ"]) == []
    end

    test "a shell command's date reads the owner's zone" do
      Application.put_env(:fermix_core, :personalization, timezone: "Asia/Kolkata")
      root = FermixTestSupport.SafeRm.make_tmp_dir!("sandbox-env-tz")

      assert {:ok, result} = Shell.execute(%{"command" => "date +%Z"}, context(root, []))
      assert String.trim(result.output) == "IST"

      FermixTestSupport.SafeRm.rm_rf!(root)
    end
  end

  describe "the allow-list lookup budget" do
    setup do
      dir = FermixTestSupport.SafeRm.make_tmp_dir!("sandbox-env-budget")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "is 5000ms per command" do
      assert Env.lookup_budget_ms() == 5_000
    end

    test "slow helpers exhaust it, late names are reported, and no helper outlives it", ctx do
      System.put_env("FERMIX_TEST_SECRET", "from-the-environment")
      started = Path.join(ctx.dir, "started")
      skipped = Path.join(ctx.dir, "skipped")

      config =
        Config.normalize(
          env: [
            allow: ["FERMIX_M45_FAST", "FERMIX_M45_SLOW", "FERMIX_M45_LATE", "FERMIX_TEST_SECRET"],
            sources: %{
              "FERMIX_M45_FAST" => sh_source("echo fast-value", 5_000),
              "FERMIX_M45_SLOW" => sh_source("echo $$ > #{started}; sleep 120", 60_000),
              "FERMIX_M45_LATE" => sh_source("touch #{skipped}; echo late", 5_000)
            }
          ]
        )

      assert {:ok, built} = Env.build(config, [], lookup_budget_ms: 3_000)
      assert {"FERMIX_M45_FAST", "fast-value"} in built.env
      # An environment read spawns nothing and costs no budget.
      assert {"FERMIX_TEST_SECRET", "from-the-environment"} in built.env
      assert built.resolved == ["FERMIX_M45_FAST", "FERMIX_TEST_SECRET"]

      assert built.unresolved == [
               %{name: "FERMIX_M45_SLOW", reason: {:env_lookup_budget_exhausted, 3_000}},
               %{name: "FERMIX_M45_LATE", reason: {:env_lookup_budget_exhausted, 3_000}}
             ]

      # The overrunning helper was under way, and its process group goes.
      helper = started |> File.read!() |> String.trim() |> String.to_integer()
      assert group_gone?(helper), "the overrunning helper outlived the budget"
      refute File.exists?(skipped), "a helper past the budget was still started"
    end

    test "a helper that times out inside the budget keeps its own timeout reason" do
      config = command_source_config(["-c", "sleep 2"], 100)

      assert {:ok, built} = Env.build(config, [], lookup_budget_ms: 1_000)

      assert [%{name: "FERMIX_TEST_SECRET", reason: {:env_command_timeout, _command, 100}}] =
               built.unresolved
    end

    # A consumer's requested name is a requirement: its own timeout bounds it,
    # and the allow list's budget never turns it into a silent omission.
    test "a requested name is not cut short by the budget" do
      config =
        Config.normalize(
          env: [
            allow: [],
            sources: %{"FERMIX_M45_REQUIRED" => sh_source("sleep 0.3; echo required", 5_000)}
          ]
        )

      assert {:ok, built} = Env.build(config, ["FERMIX_M45_REQUIRED"], lookup_budget_ms: 50)
      assert {"FERMIX_M45_REQUIRED", "required"} in built.env
    end

    test "the budget reason has its own sentence" do
      message = Env.format_error({:env_lookup_budget_exhausted, 5_000})

      assert message =~ "5000ms"
      refute message == Env.format_error({:env_command_timeout, "helper", 5_000})
    end
  end

  # Killed is not yet gone: the system takes a moment to clear a process away.
  defp group_gone?(group, looks \\ 1_000)
  defp group_gone?(_group, 0), do: false

  defp group_gone?(group, looks) do
    case FermixNif.check_pgid(group) do
      {:error, :esrch} ->
        true

      _there ->
        Process.sleep(10)
        group_gone?(group, looks - 1)
    end
  end

  defp sh_source(script, timeout_ms) do
    sh = System.find_executable("sh") || "/bin/sh"
    [source: :command, command: sh, args: ["-c", script], timeout_ms: timeout_ms]
  end

  defp command_source_config(args, timeout_ms) do
    sh = System.find_executable("sh") || "/bin/sh"

    Config.normalize(
      env: [
        allow: ["FERMIX_TEST_SECRET"],
        sources: %{
          "FERMIX_TEST_SECRET" => [
            source: :command,
            command: sh,
            args: args,
            timeout_ms: timeout_ms
          ]
        }
      ]
    )
  end

  test "command env build requires pass_env names to be allowed" do
    config = Config.normalize(env: [allow: []])

    assert {:error, {:env_not_allowed, "FERMIX_TEST_SECRET"}} =
             Env.build_command(config, ["FERMIX_TEST_SECRET"])

    message = Env.format_error({:env_not_allowed, "FERMIX_TEST_SECRET"})
    assert message =~ "FERMIX_TEST_SECRET is not allowed"
    assert message =~ "Add it to the allowed environment variables in the sandbox settings."
    refute message =~ ~r/\bfermix\s+[a-z]/
  end

  defp context(root, config) do
    config =
      config
      |> Keyword.put_new(:mode, :strict)
      |> Keyword.put_new(:workspace_root, root)

    Map.put(@context, :sandbox_config, Config.normalize(config))
  end
end
