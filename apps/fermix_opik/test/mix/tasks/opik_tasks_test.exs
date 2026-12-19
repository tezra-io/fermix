defmodule Mix.Tasks.OpikTasksTest do
  # async: false — the Mix shell and the process env are global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Opik.Ping
  alias Mix.Tasks.Opik.Replay

  @env_names ~w(
    FERMIX_OPIK_PROJECT
    FERMIX_OPIK_BASE_URL
    FERMIX_ARIZE_PHOENIX_BASE_URL
    FERMIX_ARIZE_PHOENIX_PROJECT
  )

  setup do
    shell = Mix.shell()
    saved = Map.new(@env_names, &{&1, System.get_env(&1)})

    Mix.shell(Mix.Shell.Process)
    Enum.each(@env_names, &System.delete_env/1)

    on_exit(fn ->
      Mix.shell(shell)
      Enum.each(saved, fn {name, value} -> restore(name, value) end)
    end)

    :ok
  end

  defp restore(name, nil), do: System.delete_env(name)
  defp restore(name, value), do: System.put_env(name, value)

  describe "mix opik.replay" do
    @tag :tmp_dir
    test "a dry run with no --destination reassembles for Opik as before", %{tmp_dir: dir} do
      Replay.run(["--dir", dir, "--dry-run"])

      assert_received {:mix_shell, :info, ["Reassembled 0 trace(s) from " <> _]}
      assert_received {:mix_shell, :info, ["Dry run: 0 traces, 0 spans (not posted)"]}
    end

    @tag :tmp_dir
    test "--destination arize_phoenix resolves Phoenix's project rule", %{tmp_dir: dir} do
      Replay.run(["--dir", dir, "--dry-run", "--destination", "arize_phoenix"])
      assert_received {:mix_shell, :info, ["Dry run: 0 traces, 0 spans (not posted)"]}

      assert_raise Mix.Error, ~r/Arize Phoenix project name/, fn ->
        Replay.run([
          "--dir",
          dir,
          "--dry-run",
          "--destination",
          "arize_phoenix",
          "--project",
          "a/b"
        ])
      end
    end

    @tag :tmp_dir
    test "Opik keeps its own project handling", %{tmp_dir: dir} do
      Replay.run(["--dir", dir, "--dry-run", "--project", "a/b"])
      assert_received {:mix_shell, :info, ["Dry run: 0 traces, 0 spans (not posted)"]}
    end

    @tag :tmp_dir
    test "an unknown destination is refused", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/unknown trace destination "langfuse"/, fn ->
        Replay.run(["--dir", dir, "--dry-run", "--destination", "langfuse"])
      end
    end
  end

  describe "mix opik.ping" do
    test "an unknown destination is refused before anything is sent" do
      assert_raise Mix.Error, ~r/unknown trace destination "langfuse"/, fn ->
        Ping.run(["--destination", "langfuse"])
      end

      refute_received {:mix_shell, :info, _}
    end

    test "--destination arize_phoenix holds the project to Phoenix's rule before sending" do
      assert_raise Mix.Error, ~r/Arize Phoenix project name/, fn ->
        Ping.run(["--destination", "arize_phoenix", "--project", "a#b"])
      end

      refute_received {:mix_shell, :info, _}
    end
  end
end
