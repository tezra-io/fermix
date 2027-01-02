defmodule FermixCore.Coding.Harness.Antigravity do
  @moduledoc """
  Antigravity, Google's coding harness (`FermixCore.Coding.Harness`). Its program speaks the
  Agent Client Protocol (`FermixCoding.Acp`) and is asked for its sessions and for what one
  of them says. Fermix reads none of the files it keeps them in.
  """

  @behaviour FermixCore.Coding.Harness

  alias FermixCoding.Acp.Items
  alias FermixCore.Coding.Executor.AntigravityAccount
  alias FermixCore.Coding.Executor.AntigravityUsage
  alias FermixCore.Coding.Executor.LockFiles
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.ProgramOffers
  alias FermixCore.Coding.Executor.ProgramSessions
  alias FermixCore.Coding.Executor.ReplayHistory
  alias FermixCore.Harness.Identity

  @folder ".gemini"
  # Its own part of that folder, which Google's other programs have parts of too.
  @part "antigravity-cli"
  @acp ["acp"]
  # The modes of its program, as it names them.
  @modes %{
    "default" => "Default",
    "accept-edits" => "Accept edits",
    "auto" => "Auto",
    "plan" => "Plan"
  }

  @impl true
  def name, do: "antigravity"

  @impl true
  def label, do: "Antigravity"

  @impl true
  def short_label, do: "Antigravity"

  @impl true
  def login_command, do: "agy login"

  # The whole folder: where in it a computer without a keychain has the sign-in is not known,
  # and the sessions and settings beside it are nothing that a task is asked to edit.
  @impl true
  def sign_in_stores(home) when is_binary(home), do: [Path.join(home, @folder)]

  # No variable moves its folder, and no file of it is known to be the sign-in: on a Mac that
  # is in the Keychain.
  @impl true
  def profile do
    %{
      program: "agy",
      folder: @folder,
      folder_env: nil,
      folder_option: :antigravity_home,
      folder_set: nil,
      sessions: nil,
      live: nil,
      sign_in_file: nil,
      sign_in_also: nil,
      settings: []
    }
  end

  @impl true
  def sign_in_state(folder) when is_binary(folder),
    do: if(File.dir?(Path.join(folder, @part)), do: :unverified, else: :absent)

  @impl true
  def account(program, opts) when is_binary(program) and is_list(opts),
    do: AntigravityAccount.ask(program, opts)

  @impl true
  def usage(program, opts) when is_binary(program) and is_list(opts),
    do: AntigravityUsage.ask(program, opts)

  @impl true
  def terminal_login, do: ["login"]

  @impl true
  def update_command, do: ["update"]

  # The time it lists moves as another reader opens a session, and stays as one is renamed. No
  # word of it says where a session came from, or that it is closed everywhere else.
  @impl true
  def source do
    %{
      time_trusted: false,
      free_trusted: false,
      free_known: false,
      starts_program: true,
      origins: %{},
      followed: []
    }
  end

  @impl true
  def scan(source, keep, opts), do: ProgramSessions.scan(source, keep, @acp, opts)

  # A terminal locks a file named after the session it has open, and lets go as it ends. So a
  # held lock is a session that a terminal has, at work or at its prompt. A free one says
  # nothing: with two terminals in one session the lock goes with the first, and no other app
  # that has it open takes one.
  @impl true
  def holds(opts) when is_list(opts) do
    folder = Path.join([Identity.profile_dir(name(), opts), @part, "presence"])

    with {:ok, held, unread} <- LockFiles.held(folder) do
      unsaid = Map.new(unread, fn {id, _why} -> {id, :unsaid} end)
      quiet = Map.new(held, fn {id, _since} -> {id, :quiet} end)
      {:ok, %{held: Map.merge(unsaid, quiet), processes: []}}
    end
  end

  @impl true
  def watches, do: []

  @impl true
  def driver, do: FermixCoding.Acp

  # Its program is told which session to open, or to copy, once it runs, and opens one again
  # without saying it again. Asked to end a turn, it first ends the command that runs in it.
  # A command or an edit that the owner denies ends the turn too, with no word after it. It is
  # told the model, the level and the mode in each, since it keeps none of them with a session.
  # The mode is in the permissions that were chosen, which every plan has.
  @impl true
  def plan(_session, host, selected, opts) do
    with {:ok, cli} <- Native.plan(name(), host.binary, @acp, opts) do
      launch = %{runs: :on, message: :sent, no_result: :failed, stop_ms: 10_000}
      told = %{reopen: "resume", denied: "ends_turn", launch: launch, resume_claim: true}
      {:ok, Native.spec(cli, Map.merge(told, ProgramOffers.chosen(selected, host)))}
    end
  end

  @impl true
  def fork(session, host, selected, opts), do: plan(session, host, selected, opts)

  # Its program says what can be chosen as it opens a session, so none is started to ask it. It
  # says its commands then too, and those are the folder's: there are none until a session in it
  # said them.
  @impl true
  def facts(_program, folder, _opts) when is_map(folder),
    do: {:ok, folder[:offered] |> ProgramOffers.facts() |> Map.put(:commands, [])}

  # Its program keeps each folder that a session was given, and no request it takes makes it let
  # go of one. Which folders a session has it says nowhere, so there are none to be read
  # (`kept_folders`).
  @impl true
  def extra_folders, do: %{remove: false}

  # It runs the one that a message starts with. It says a name and a line of each, and not which
  # of them are skills.
  @impl true
  def command(entry, text) when is_map(entry) and is_binary(text), do: %{}

  @impl true
  def commands_said(listed) when is_list(listed) do
    for %{"name" => name, "description" => text} <- listed,
        do: %{name: name, description: text, kind: "command", sign: "/"}
  end

  # Its mode is all of what a turn may do that its program lets a client choose.
  @impl true
  def permission_fields, do: [%{id: "mode", label: "Mode", words: @modes, set_by: :choice}]

  # A mode that a newer program has and nobody here knows is no choice: there is no word to show
  # for what it lets a turn do.
  @impl true
  def permission_choices(%{config: config, modes: modes}) do
    sets = [%{} | for(mode <- modes, is_map_key(@modes, mode), do: %{"mode" => mode})]
    %{own: Map.take(config, ["mode"]), choices: for(set <- sets, do: %{sets: set, brings: %{}})}
  end

  @impl true
  def permission_label(%{"mode" => mode}), do: Map.get(@modes, mode, mode)

  # Its program says of no model that it lacks a mode.
  @impl true
  def permits?(_facts, set, _model) when is_map(set), do: true

  # Its program opens every session in the mode that asks, whatever its owner set, so the one it
  # reports is no setting to keep. Where it does not have Auto, it refuses that in its own words.
  @impl true
  def unattended(_facts, _model), do: [%{"mode" => "auto"}]

  # It lets two processes write in one session, and what the session keeps of them is not what
  # either said. A terminal can have opened it since it was last looked at.
  @impl true
  def claim(_program, session, _pid, opts) when is_binary(session) do
    with {:ok, %{held: held}} <- holds(opts) do
      case held[session] do
        nil -> :ok
        :quiet -> {:error, :held_elsewhere}
        :unsaid -> {:error, :resume_unconfirmed}
      end
    end
  end

  # It took each kind of picture there is, and one of 18.8 MB. Nothing it says names a limit.
  @impl true
  def image_limits, do: %{}

  # Its program shortens a session at a command of its own, which takes no words, and says nothing
  # of it. The driver tells that it did by the program's count of its context, and the session's
  # history by the command that nothing answered (`page/4`).
  @impl true
  def compact, do: %{words: false}

  @impl true
  def works_in_folder?, do: true

  # Where a project keeps the rules, skills, plugins and hooks it has for Antigravity. The
  # program's own help names these four folders for it, the first as the usual one.
  @impl true
  def startup_files,
    do: [{:tree, ".agents"}, {:tree, ".agent"}, {:tree, "_agents"}, {:tree, "_agent"}]

  @impl true
  def page(session, from, limit, opts),
    do: ReplayHistory.page(session, from, limit, @acp, read(opts))

  # No file grows as a session of it does.
  @impl true
  def anchor(_session, _opts), do: {:error, :history_unavailable}

  @impl true
  def since(_session, _position, _opts), do: {:error, :history_unavailable}

  @impl true
  def record(session, place, opts), do: ReplayHistory.record(session, place, @acp, read(opts))

  defp read(opts), do: Keyword.put(opts, :unanswered, &Items.unanswered/1)

  # What it says of a session has no word on how a turn ended.
  @impl true
  def evidence(_session, _turn, _opts), do: {:error, :unverified_turn}
end
