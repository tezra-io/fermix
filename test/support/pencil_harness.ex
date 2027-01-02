defmodule FermixTestSupport.PencilHarness do
  @moduledoc """
  A second coding harness that no computer has, beside
  `FermixTestSupport.PaperHarness`. Paper lists no sessions of its own. This one is
  asked for them, keeps no file of one that is watched or read, has words of its own
  for where one came from, and lists each by a time that is only a hint.

  It is a module of its own, and not an option of Paper's, because whether a harness
  lists sessions is whether it has the callback, and because a store asks for a
  harness by its name alone. The sessions it lists are the ones its caller's options
  hold (`:pencil_sessions`, or a function that answers them), so nothing is kept between two
  tests, and so is the turn that runs in one (`:pencil_turn`, or a function that is given the
  session and says how its turn stands), who has them open (`:pencil_holds`, a function, which
  tells the test that it was asked) and whose account it is (`:pencil_account`). It gives no
  history: that is what a harness does whose records Fermix cannot read. Its program stays up
  and is spoken with, and it can copy a session, where Paper's runs one turn and ends, and
  Paper can copy none. It has menus too, of permissions no other harness has, and can
  be asked how a session stands, and Paper has none and cannot. Each of its sessions says
  which pencil tricks there are in the folder, and nobody can ask for them.
  """

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Coding.Executor.Native

  @impl true
  def name, do: "pencil"

  @impl true
  def label, do: "Pencil Harness"

  @impl true
  def short_label, do: "Pencil"

  @impl true
  def login_command, do: "pencil login"

  @impl true
  def sign_in_stores(home), do: [Path.join(home, ".pencil")]

  @impl true
  def profile do
    %{
      program: "pencil",
      folder: ".pencil",
      folder_env: "PENCIL_HOME",
      folder_option: :pencil_home,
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
  def account(_program, opts), do: {:ok, Keyword.get(opts, :pencil_account, :signed_out)}

  @impl true
  def source do
    %{
      time_trusted: false,
      free_trusted: false,
      free_known: true,
      starts_program: true,
      origins: %{
        "desk" => :terminal,
        "easel" => :editor,
        "robot" => :program,
        "margin" => :helper
      },
      followed: ["desk"]
    }
  end

  @impl true
  def scan(_source, keep, opts) do
    sessions = Keyword.fetch!(opts, :pencil_sessions)
    sessions = if is_function(sessions, 0), do: sessions.(), else: sessions
    keep.pages.(fn nil -> {:ok, sessions, nil} end, nil)
  end

  @impl true
  def holds(opts), do: Keyword.fetch!(opts, :pencil_holds).()

  @impl true
  def watches, do: []

  @impl true
  def driver, do: FermixTestSupport.PencilDriver

  # A caller's options can have the message of a launch on its command line instead
  # (`:pencil_message`), which `pencil sit` takes too, or say of the launch what cannot be.
  @impl true
  def plan(_session, host, _selected, opts) do
    message = Keyword.get(opts, :pencil_message, :sent)
    runs = Keyword.get(opts, :pencil_runs, :on)

    with {:ok, cli} <- Native.plan(name(), host.binary, ["sit"], opts) do
      stop = Keyword.get(opts, :pencil_stop_ms, 2_000)
      facts = %{runs: runs, message: message, no_result: :failed, stop_ms: stop}
      {:ok, Native.spec(cli, %{launch: facts, steer: true})}
    end
  end

  @impl true
  def works_in_folder?, do: true

  # It reads one file of a project's when it starts, which can make it run a program.
  @impl true
  def startup_files, do: [{:file, ".pencil/desk.json"}]

  # `pencil case` says which pencils there are and what its settings have it do.
  @impl true
  def facts(program, _folder, opts) do
    with {:ok, spec} <- Native.setup(name(), program, ["case"], opts),
         {:ok, %{exit: 0, stdout: said}} <- Native.run(spec, opts),
         {:ok, %{"pencils" => pencils, "side" => side}} <- Jason.decode(said) do
      models = for pencil <- pencils, do: pencil(pencil)
      {:ok, %{models: models, default_model: nil, config: %{"side" => side}, commands: []}}
    else
      {:error, reason} -> {:error, {"case", reason}}
      _ -> {:error, {"case", :unreadable_answer}}
    end
  end

  defp pencil(%{"grade" => grade, "name" => name, "pressures" => pressures} = pencil) do
    first = pencil["first"] == true
    %{model: grade, label: name, efforts: pressures, default: first, overflow: false}
  end

  # It draws on one side of the paper or on both, where a soft pencil would smudge.
  @impl true
  def permission_fields do
    words = %{"front" => "The front only", "both" => "Both sides"}
    [%{id: "side", label: "Side", words: words, set_by: :choice}]
  end

  @impl true
  def permission_choices(%{config: own}) do
    choices = for sets <- [%{}, %{"side" => "front"}, %{"side" => "both"}], do: %{sets: sets}
    %{own: own, choices: Enum.map(choices, &Map.put(&1, :brings, %{}))}
  end

  @impl true
  def permission_label(%{"side" => side}), do: "Draw on " <> side

  @impl true
  def permits?(_facts, set, model), do: set["side"] != "both" or model != "8B"

  @impl true
  def unattended(%{config: %{"side" => nil}} = facts, model),
    do: for(side <- ~w(both front), set = %{"side" => side}, permits?(facts, set, model), do: set)

  # Settings under which it asks before each line.
  def unattended(%{config: %{"side" => "ask"}}, _model), do: []
  def unattended(_its_settings_name_one, _model), do: [%{}]

  # A trick is run by its name after this sign, which is in the words already.
  @impl true
  def command(_entry, _text), do: %{}

  @impl true
  def commands_said(listed) do
    for %{"name" => name, "description" => about} <- listed,
        do: %{name: name, description: about, kind: "skill", sign: "%"}
  end

  # `pencil ask` answers on a sheet it throws away.
  @impl true
  def aside(_session, opts) do
    {:ok,
     fn program, question ->
       with {:ok, spec} <- Native.setup(name(), program, ["ask", question], opts),
            {:ok, %{exit: 0, stdout: said}} <- Native.run(spec, opts),
            do: {:ok, %{text: said, model: "2H", tokens: %{input: 1, cached: 0, output: 1}}}
     end}
  end

  # What it copies is in what it is opened with.
  @impl true
  def fork(session, host, selected, opts), do: plan(session, host, selected, opts)

  @impl true
  def page(_session, _from, _limit, _opts), do: {:error, :history_unavailable}

  @impl true
  def anchor(_session, _opts), do: {:error, :history_unavailable}

  @impl true
  def since(_session, _position, _opts), do: {:error, :history_unavailable}

  @impl true
  def record(_session, _place, _opts), do: {:error, :stale_page}

  @impl true
  def evidence(session, _turn, opts) do
    case opts[:pencil_turn] do
      nil -> {:error, :unverified_turn}
      said when is_function(said, 1) -> said.(session)
      turn -> {:ok, %{native_turn: turn, outcome: :running}}
    end
  end
end
