defmodule FermixCore.Coding.Harness.Codex do
  @moduledoc "Codex, OpenAI's coding harness (`FermixCore.Coding.Harness`)."

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Coding.Executor.CodexAccount
  alias FermixCore.Coding.Executor.CodexEvidence
  alias FermixCore.Coding.Executor.CodexGoal
  alias FermixCore.Coding.Executor.CodexHistory
  alias FermixCore.Coding.Executor.CodexHost
  alias FermixCore.Coding.Executor.CodexLogin
  alias FermixCore.Coding.Executor.CodexPermissions
  alias FermixCore.Coding.Executor.CodexRewind
  alias FermixCore.Coding.Executor.CodexServer
  alias FermixCore.Coding.Executor.CodexSource
  alias FermixCore.Coding.Executor.CodexUsage
  alias FermixCore.Coding.Executor.CodexWatch
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.Identity

  @folder ".codex"
  @sign_in_file "auth.json"

  @impl true
  def name, do: "codex"

  @impl true
  def label, do: "Codex"

  @impl true
  def short_label, do: "Codex"

  @impl true
  def login_command, do: "codex login"

  # Codex keeps nothing in its folder that an owner asks a task to edit, so the
  # folder is protected whole, and so is the one `CODEX_HOME` names.
  @impl true
  def sign_in_stores(home) when is_binary(home),
    do: [Path.join(home, @folder) | List.wrap(Identity.vendor_config_dir(name()))]

  # `config.toml` is the owner's; the machine's are what its administrator set. The
  # model list Codex rewrites is not a setting.
  @impl true
  def profile do
    machine = for file <- ~w(config.toml managed_config.toml requirements.toml), do: machine(file)

    %{
      program: "codex",
      folder: @folder,
      folder_env: "CODEX_HOME",
      folder_option: :codex_home,
      folder_set: Config.own(:codex_home),
      sessions: nil,
      live: nil,
      sign_in_file: @sign_in_file,
      sign_in_also: nil,
      settings:
        [{:folder, "config.toml"}] ++ machine ++ [{:preferences, "com.openai.codex.plist"}]
    }
  end

  @impl true
  def settings, do: [codex_home: :folder]

  defp machine(file), do: {:system, Path.join("etc/codex", file)}

  # Its file holds the sign-in itself, in a form Codex writes: ChatGPT tokens or an
  # API key.
  @impl true
  def sign_in_state(folder) when is_binary(folder) do
    case CodexAccount.kept(Path.join(folder, @sign_in_file)) do
      :none -> :absent
      _chatgpt_or_api_key -> :authenticated
    end
  end

  @impl true
  def account(program, opts) when is_binary(program) and is_list(opts),
    do: CodexAccount.ask(program, opts)

  @impl true
  def usage(program, opts) when is_binary(program) and is_list(opts),
    do: CodexUsage.ask(program, opts)

  @impl true
  def usage_note(note) when is_map(note), do: CodexUsage.note(note)

  @impl true
  def update_command, do: ["update"]

  @impl true
  def login(show, opts) when is_function(show, 1) and is_list(opts),
    do: CodexLogin.run(show, opts)

  # A session of the app server's own (`appServer`) and one Codex does not know the
  # start of say nothing of who began it. `codex exec` is a program's. A helper is a
  # thread Codex ran for a session, such as its reviewer of approvals. It lists a thread
  # that another process has as free.
  @impl true
  def source do
    %{
      time_trusted: true,
      free_trusted: false,
      free_known: true,
      starts_program: true,
      origins: %{
        "cli" => :terminal,
        "vscode" => :editor,
        "exec" => :program,
        "subAgentReview" => :helper,
        "subAgentCompact" => :helper,
        "subAgentThreadSpawn" => :helper,
        "subAgentOther" => :helper
      },
      followed: ["cli", "vscode", "appServer", "exec"]
    }
  end

  @impl true
  def scan(source, keep, opts), do: CodexSource.scan(source, keep, opts)

  @impl true
  def folders(dir), do: CodexSource.folders(dir)

  @impl true
  def files(dir, file), do: CodexSource.files(dir, file)

  @impl true
  def refresh(source, files, opts), do: CodexSource.changes(source, files, opts)

  # It tells no other process which threads it has open, so its locks are looked at.
  @impl true
  def watches, do: [CodexWatch]

  @impl true
  def driver, do: FermixCoding.Codex

  # Its app server is told which session to open, or to copy, once it runs.
  @impl true
  def plan(session, host, _selected, opts) do
    server = ["app-server", "--listen", "stdio://"]

    with {:ok, cli} <- Native.plan(name(), host.binary, server, opts) do
      attrs = %{
        launch: %{runs: :on, message: :sent, no_result: :failed, stop_ms: 2_000},
        steer: true,
        note: CodexHost.note(opts),
        model_provider: session[:model_provider],
        # Whether its driver names a mode with each turn (`FermixCoding.Codex.Plan`).
        plan_mode: host[:plan_mode] == true
      }

      {:ok, Native.spec(cli, attrs)}
    end
  end

  @impl true
  def fork(session, host, selected, opts), do: plan(session, host, selected, opts)

  # It takes a tool server only as an address it calls itself.
  @impl true
  def tools, do: :address

  @impl true
  def facts(program, folder, opts), do: CodexHost.facts(program, folder, opts)

  @impl true
  def permission_fields, do: CodexPermissions.fields()

  @impl true
  def permission_choices(facts), do: CodexPermissions.choices(facts)

  @impl true
  def permission_label(set), do: CodexPermissions.label(set)

  @impl true
  def permits?(facts, set, model), do: CodexPermissions.permits?(facts, set, model)

  @impl true
  def unattended(facts, model), do: CodexPermissions.unattended(facts, model)

  @impl true
  def ran_with(source, session), do: CodexPermissions.ran_with(source, session)

  @impl true
  def rename(session, program, title, opts), do: CodexHost.rename(session, program, title, opts)

  # An app server of its own outside the folder names a thread it does not open.
  @impl true
  def rename_opens?, do: false

  @impl true
  def image_limits, do: FermixCoding.Codex.image_limits()

  @impl true
  def compact, do: %{words: false}

  # It leaves the files as they are.
  @impl true
  def rewind, do: %{files: false}

  @impl true
  def rewind_point(session, item, opts), do: CodexRewind.point(session, item, opts)

  # A turn in Plan mode plans, and Codex goes on with no goal from it.
  @impl true
  def goal, do: %{not_with: %{"mode" => "plan"}}

  @impl true
  def goal_now(session, program, opts), do: CodexGoal.now(session, program, opts)

  @impl true
  def change_goal(session, program, action, opts),
    do: CodexGoal.change(session, program, action, opts)

  @impl true
  def extra_folders, do: %{remove: true}

  @impl true
  def kept_folders(source, session), do: CodexPermissions.folders(source, session)

  @impl true
  def command(entry, text), do: CodexHost.skill(entry, text)

  # It starts a copy that names no model on the account's default, which can be a far dearer
  # one than the session's.
  @impl true
  def aside(%{model: nil}, _opts), do: {:error, :unknown_model}
  def aside(session, opts), do: {:ok, &CodexHost.aside(session, &1, &2, opts)}

  # Its terminals share one server, which tells each of its clients what a session asks.
  @impl true
  def terminal_children, do: [CodexServer]

  @impl true
  def works_in_folder?, do: true

  # Its project config has the sandbox mode and tool servers, and it reads skills from
  # `.agents`.
  @impl true
  def startup_files,
    do: [{:file, ".codex/config.toml"}, {:file, ".codex/hooks.json"}, {:tree, ".agents"}]

  @impl true
  def page(session, from, limit, opts), do: CodexHistory.page(session, from, limit, opts)

  @impl true
  def anchor(session, opts), do: CodexHistory.anchor(session, opts)

  @impl true
  def since(session, position, opts), do: CodexHistory.since(session, position, opts)

  @impl true
  def record(session, place, opts), do: CodexHistory.record(session, place, opts)

  @impl true
  def evidence(session, turn, opts), do: CodexEvidence.read(session, turn, opts)
end
