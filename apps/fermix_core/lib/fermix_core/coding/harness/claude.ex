defmodule FermixCore.Coding.Harness.Claude do
  @moduledoc "Claude Code, Anthropic's coding harness (`FermixCore.Coding.Harness`)."

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Coding.Executor.ClaudeAccount
  alias FermixCore.Coding.Executor.ClaudeEvidence
  alias FermixCore.Coding.Executor.ClaudeHistory
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.ClaudePermissions
  alias FermixCore.Coding.Executor.ClaudeRewind
  alias FermixCore.Coding.Executor.ClaudeSource
  alias FermixCore.Coding.Executor.ClaudeTerminalSupervisor
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.ClaudeUsage
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.Identity
  alias FermixCore.Harness.Vendors

  @folder ".claude"
  @sign_in_file ".credentials.json"
  # Where an administrator's files are on macOS and on Linux, from the system's root.
  @managed ["Library/Application Support/ClaudeCode", "etc/claude-code"]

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
    dirs = [Path.join(home, @folder) | List.wrap(Identity.vendor_config_dir(name()))]

    files =
      for dir <- dirs, file <- [@sign_in_file, ".claude.json"], do: Path.join(dir, file)

    [Path.join(home, ".claude.json") | files]
  end

  # Its settings can change the sign-in it uses, and a Mac keeps that in the Keychain,
  # which Fermix never reads. So no file here proves whose account it is: Claude Code
  # is asked on every check and before a new turn. It rewrites `.claude.json` in
  # ordinary use, which is neither a setting nor a sign of another account.
  @impl true
  def profile do
    %{
      program: "claude",
      folder: @folder,
      folder_env: "CLAUDE_CONFIG_DIR",
      folder_option: :claude_config_dir,
      folder_set: Config.own(:claude_config_dir),
      sessions: "projects",
      live: "sessions",
      sign_in_file: @sign_in_file,
      sign_in_also: "settings.json",
      settings:
        [{:folder, "settings.json"}, {:folder, "remote-settings.json"}] ++
          Enum.flat_map(@managed, &managed/1) ++
          [{:preferences, "com.anthropic.claudecode.plist"}]
    }
  end

  @impl true
  def settings, do: [claude_config_dir: :folder, claude_terminal_requests: :switch]

  defp managed(at) do
    [
      {:system, Path.join(at, "managed-settings.json")},
      {:system_folder, Path.join(at, "managed-settings.d")}
    ]
  end

  # The folder alone is a sign-in that is not verified: a Mac's is in the Keychain.
  @impl true
  def sign_in_state(folder) when is_binary(folder) do
    cond do
      File.regular?(Path.join(folder, @sign_in_file)) -> :authenticated
      File.dir?(folder) -> :unverified
      true -> :absent
    end
  end

  @impl true
  def account(program, opts) when is_binary(program) and is_list(opts),
    do: ClaudeAccount.ask(program, opts)

  @impl true
  def usage(program, opts) when is_binary(program) and is_list(opts),
    do: ClaudeUsage.ask(program, opts)

  @impl true
  def usage_note(note) when is_map(note), do: ClaudeUsage.note(note)

  @impl true
  def terminal_login, do: ["auth", "login"]

  @impl true
  def update_command, do: ["update"]

  # A session's time is that of the last record a turn wrote (`ClaudeTranscript`). `claude -p`
  # and the SDK are a program's. Who has one open is its list of live processes', which a
  # scan reads too, so a session that list does not name is free.
  @impl true
  def source do
    %{
      time_trusted: true,
      free_trusted: true,
      free_known: true,
      starts_program: false,
      origins: %{"cli" => :terminal, "ide" => :editor, "automation" => :program},
      followed: ["cli", "ide"]
    }
  end

  @impl true
  def scan(source, keep, opts), do: ClaudeSource.scan(source, keep, opts)

  @impl true
  def folders(dir) when is_binary(dir), do: [dir]

  @impl true
  def files(dir, file), do: ClaudeSource.files(dir, file)

  @impl true
  def refresh(source, files, opts), do: ClaudeSource.refresh(source, files, opts)

  # Its own list of the sessions its live processes have, which starts its program.
  @impl true
  def holds(opts) when is_list(opts) do
    with {:ok, program} <- Vendors.binary(name(), opts),
         {:ok, entries} <- ClaudeHost.agents(program, opts),
         do: {:ok, ClaudeHost.holds(entries)}
  end

  @impl true
  def live_session(said) when is_binary(said) do
    case Jason.decode(said) do
      {:ok, %{"sessionId" => id}} -> id
      _tells_none -> nil
    end
  end

  @impl true
  def watches, do: []

  @impl true
  def driver, do: FermixCoding.Claude

  @impl true
  def plan(session, host, selected, opts), do: ClaudeHost.plan(session, host, selected, opts)

  # A flag beside the source's ID makes the copy.
  @impl true
  def fork(session, host, selected, opts), do: ClaudeHost.plan(session, host, selected, opts)

  @impl true
  def resumable(session, opts) do
    with {:ok, path} <- ClaudeTranscript.resolve(session, opts),
         do: {:ok, Map.put(session, :source_path, path)}
  end

  @impl true
  def claim(program, session, pid, opts), do: ClaudeHost.claim(program, session, pid, opts)

  @impl true
  def tools, do: :driver

  @impl true
  def readable(paths), do: ClaudeHost.readable(paths)

  @impl true
  def facts(program, folder, opts), do: ClaudeHost.probe(folder, program, opts)

  @impl true
  def permission_fields, do: ClaudePermissions.fields()

  @impl true
  def permission_choices(facts), do: ClaudePermissions.choices(facts)

  @impl true
  def permission_label(set), do: ClaudePermissions.label(set)

  @impl true
  def permits?(facts, set, model), do: ClaudePermissions.permits?(facts, set, model)

  @impl true
  def unattended(facts, model), do: ClaudePermissions.unattended(facts, model)

  @impl true
  def ran_with(source, session), do: ClaudePermissions.ran_with(source, session)

  @impl true
  def rename(session, program, title, opts), do: ClaudeHost.rename(session, program, title, opts)

  @impl true
  def rename_opens?, do: true

  @impl true
  def image_limits, do: FermixCoding.Claude.image_limits()

  @impl true
  def compact, do: %{words: true}

  @impl true
  def rewind, do: %{files: true}

  @impl true
  def rewind_point(session, item, opts), do: ClaudeRewind.point(session, item, opts)

  @impl true
  def rewind_files(session, program, message, opts),
    do: ClaudeHost.rewind_files(session, program, message, opts)

  # It is given the list each time it starts and keeps none of it with the session.
  @impl true
  def extra_folders, do: %{remove: true}

  # A message that starts with a command's name runs it.
  @impl true
  def command(_entry, text) when is_binary(text), do: %{}

  # Its copy keeps the session's model unasked.
  @impl true
  def aside(session, opts), do: {:ok, &ClaudeHost.aside(session, &1, &2, opts)}

  @impl true
  def terminal_children, do: [ClaudeTerminalSupervisor]

  @impl true
  def works_in_folder?, do: true

  # Its project and local settings hold hooks and permission rules, and the local ones are
  # those of the main checkout in every linked worktree (seen with 2.1.358).
  @impl true
  def startup_files do
    [
      {:file, ".claude/settings.json"},
      {:checkout, ".claude/settings.local.json"},
      {:file, ".mcp.json"}
    ]
  end

  # Its other places, this session and the user's own settings, are no project file.
  @impl true
  def rule_files do
    %{
      "localSettings" => ".claude/settings.local.json",
      "projectSettings" => ".claude/settings.json"
    }
  end

  # A title needs only how a message opens.
  @impl true
  def title_from, do: 1_000

  @impl true
  def page(session, from, limit, opts), do: ClaudeHistory.page(session, from, limit, opts)

  @impl true
  def anchor(session, opts), do: ClaudeHistory.anchor(session, opts)

  @impl true
  def since(session, position, opts), do: ClaudeHistory.since(session, position, opts)

  @impl true
  def record(session, place, opts), do: ClaudeHistory.record(session, place, opts)

  @impl true
  def evidence(session, turn, opts), do: ClaudeEvidence.read(session, turn, opts)
end
