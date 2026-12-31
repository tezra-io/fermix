defmodule FermixCore.Coding.Harness.Claude do
  @moduledoc "Claude Code, Anthropic's coding harness (`FermixCore.Coding.Harness`)."

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Harness.Identity

  @impl true
  def name, do: "claude"

  @impl true
  def label, do: "Claude Code"

  @impl true
  def short_label, do: "Claude"

  @impl true
  def login_command, do: "claude"

  # Claude Code keeps its OAuth token in `<config dir>/.credentials.json` and its
  # global state (project trust flags, user MCP servers) in `~/.claude.json`, or
  # in `<config dir>/.claude.json` once `CLAUDE_CONFIG_DIR` relocates the store.
  # Only those files: the rest of `~/.claude` is skills, commands and settings an
  # owner asks the agent to edit.
  @impl true
  def sign_in_stores(home) when is_binary(home) do
    dirs = [Path.join(home, ".claude") | List.wrap(Identity.vendor_config_dir(name()))]

    files =
      for dir <- dirs, file <- [".credentials.json", ".claude.json"], do: Path.join(dir, file)

    [Path.join(home, ".claude.json") | files]
  end
end
