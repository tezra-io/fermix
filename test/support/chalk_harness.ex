defmodule FermixTestSupport.ChalkHarness do
  @moduledoc """
  A third coding harness that no computer has, beside `FermixTestSupport.PaperHarness` and
  `FermixTestSupport.PencilHarness`. Its sessions are in no file Fermix reads, and its
  program lists them and says one again (`FermixCore.Coding.Executor.ProgramSessions`,
  `FermixCore.Coding.Executor.ReplayHistory`). Neither its list nor a look at one of them says
  who has it open, so a session of it that Fermix did not start takes no message.

  Its driver is one Fermix ships, for programs that speak the Agent Client Protocol. What a
  program is started with comes from the caller's options (`:chalk_args`, a function that is
  given `:list`, `:replay` or `:turn`), so a test writes the part its program plays, and nothing is
  kept between two. What can be chosen for a turn is what its program said as it opened one
  (`FermixCore.Coding.Executor.ProgramOffers`). So does who has its sessions open (`:chalk_holds`, a function), and what is
  done with a new name of one (`:chalk_rename`, a function that is given it). It can copy
  a session, and its program says whether it does. A message to one takes no file. A folder
  that a session of it was given beside its own stays with it. Its program shortens a session at
  the command Antigravity's has for it, and says nothing of it either.
  """

  @behaviour FermixCore.Coding.Harness

  alias FermixCoding.Acp.Items
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.ProgramOffers
  alias FermixCore.Coding.Executor.ProgramSessions
  alias FermixCore.Coding.Executor.ReplayHistory

  @impl true
  def name, do: "chalk"

  @impl true
  def label, do: "Chalk Harness"

  @impl true
  def short_label, do: "Chalk"

  @impl true
  def login_command, do: "chalk login"

  @impl true
  def sign_in_stores(home), do: [Path.join(home, ".chalk")]

  @impl true
  def profile do
    %{
      program: "chalk",
      folder: ".chalk",
      folder_env: "CHALK_HOME",
      folder_option: :chalk_home,
      folder_set: nil,
      sessions: nil,
      live: nil,
      sign_in_file: "token",
      sign_in_also: nil,
      settings: []
    }
  end

  @impl true
  def sign_in_state(_folder), do: :absent

  @impl true
  def account(_program, opts), do: {:ok, Keyword.get(opts, :chalk_account, :signed_out)}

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
  def scan(source, keep, opts), do: ProgramSessions.scan(source, keep, args(opts, :list), opts)

  @impl true
  def holds(opts), do: Keyword.get(opts, :chalk_holds, &free/0).()
  defp free, do: {:ok, %{held: %{}, processes: []}}

  @impl true
  def watches, do: []

  @impl true
  def driver, do: FermixCoding.Acp

  @impl true
  def plan(_session, host, selected, opts) do
    with {:ok, cli} <- Native.plan(name(), host.binary, args(opts, :turn), opts) do
      facts = %{runs: :on, message: :sent, no_result: :failed, stop_ms: 7_000}
      told = %{launch: facts, reopen: "resume", denied: "goes_on"}
      {:ok, Native.spec(cli, Map.merge(told, ProgramOffers.chosen(selected, host)))}
    end
  end

  @impl true
  def facts(_program, folder, _opts), do: {:ok, ProgramOffers.facts(folder[:offered])}

  # What it copies is in what it is opened with.
  @impl true
  def fork(session, host, selected, opts), do: plan(session, host, selected, opts)

  @impl true
  def rename(_session, _program, title, opts), do: Keyword.fetch!(opts, :chalk_rename).(title)

  @impl true
  def rename_opens?, do: false

  @impl true
  def works_in_folder?, do: true

  @impl true
  def startup_files, do: []

  @impl true
  def extra_folders, do: %{remove: false}

  @impl true
  def compact, do: %{words: false}

  @impl true
  def page(session, from, limit, opts),
    do: ReplayHistory.page(session, from, limit, args(opts, :replay), read(opts))

  # No file grows as a session of it does.
  @impl true
  def anchor(_session, _opts), do: {:error, :history_unavailable}

  @impl true
  def since(_session, _position, _opts), do: {:error, :history_unavailable}

  @impl true
  def record(session, place, opts),
    do: ReplayHistory.record(session, place, args(opts, :replay), read(opts))

  defp read(opts), do: Keyword.put(opts, :unanswered, &Items.unanswered/1)

  @impl true
  def evidence(_session, _turn, _opts), do: {:error, :unverified_turn}

  # A launch with none, as one that only has to be looked at, ends at once.
  defp args(opts, asked), do: Keyword.get(opts, :chalk_args, fn _asked -> ["-c", ":"] end).(asked)
end
