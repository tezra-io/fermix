defmodule FermixCore.Coding.ReviewPolicyTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.ReviewPolicy
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-review-profile")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    codex = Path.join(home, ".codex")
    File.mkdir!(codex)

    %{
      home: home,
      profile: codex,
      opts: [home: home, codex_home: codex, claude_config_dir: Path.join(home, ".claude")]
    }
  end

  test "review sessions never mount the user's checkout or permit extra tools", ctx do
    assert {:ok, c} = ReviewPolicy.settings("claude", ctx.opts)
    assert Enum.chunk_every(c.flags, 2, 1, :discard) |> Enum.member?(["--tools", ""])
    assert "--no-session-persistence" in c.flags
    assert "--strict-mcp-config" in c.flags
    assert "--disable-slash-commands" in c.flags
    refute "--bare" in c.flags
    assert %{"mode" => "plan"} = c.permissions
    assert {:ok, x} = ReviewPolicy.settings("codex", ctx.opts)
    assert %{"sandbox" => "read-only", "reviewer" => "user"} = x.permissions
    for flag <- ~w(hooks plugins shell_tool view_image browser_use), do: assert(flag in x.flags)
  end

  test "explicitly suppress each named MCP server and reject uncontrolled instructions", ctx do
    path = Path.join(ctx.profile, "config.toml")

    File.write!(
      path,
      "[mcp_servers.one]\ncommand = 'tool'\n[mcp_servers.second]\ncommand='other'\n"
    )

    assert {:ok, x} = ReviewPolicy.settings("codex", ctx.opts)
    assert "mcp_servers.one.enabled=false" in x.flags
    assert "mcp_servers.second.enabled=false" in x.flags
    File.write!(path, "[mcp_servers.'unsafe.name']\ncommand='tool'")
    assert {:error, :review_unavailable} = ReviewPolicy.settings("codex", ctx.opts)
    File.write!(path, "")
    File.write!(Path.join(ctx.profile, "AGENTS.md"), "Private home-level instruction")
    assert {:error, :review_unavailable} = ReviewPolicy.settings("codex", ctx.opts)
  end

  # Claude Code takes one `--settings`: the review's own carries the switch.
  test "a review launches with Ultracode off wherever Claude Code offers it", ctx do
    assert {:ok, policy} = ReviewPolicy.settings("claude", ctx.opts)
    assert ReviewPolicy.launch_flags(policy, nil) == policy.flags

    for reported <- [true, false] do
      flags = ReviewPolicy.launch_flags(policy, reported)
      assert Enum.count(flags, &(&1 == "--settings")) == 1
      [before, [settings | later]] = split(flags)
      assert Jason.decode!(settings) == %{"disableAllHooks" => true, "ultracode" => false}
      assert [^before, [_ | ^later]] = split(policy.flags)
    end

    assert {:ok, codex} = ReviewPolicy.settings("codex", ctx.opts)
    assert ReviewPolicy.launch_flags(codex, nil) == codex.flags
  end

  defp split(flags) do
    {before, ["--settings" | later]} = Enum.split_while(flags, &(&1 != "--settings"))
    [before, later]
  end
end
