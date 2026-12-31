defmodule FermixTestSupport.PencilHarness do
  @moduledoc """
  A second coding harness that no computer has, beside
  `FermixTestSupport.PaperHarness`. Paper lists no sessions of its own. This one is
  asked for them, keeps no file of one that is watched or read, has words of its own
  for where one came from, and lists each by a time that is only a hint.

  It is a module of its own, and not an option of Paper's, because whether a harness
  lists sessions is whether it has the callback, and because a store asks for a
  harness by its name alone. The sessions it lists are the ones its caller's options
  hold (`:pencil_sessions`), so nothing is kept between two tests, and so is the turn that
  runs in one (`:pencil_turn`) and who has them open (`:pencil_holds`, a function, which
  tells the test that it was asked). It gives no history: that is what a harness does whose
  records Fermix cannot read.
  """

  @behaviour FermixCore.Coding.Harness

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
  def account(_program, _opts), do: {:ok, :signed_out}

  @impl true
  def source do
    %{
      time_trusted: false,
      free_trusted: false,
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
    keep.pages.(fn nil -> {:ok, sessions, nil} end, nil)
  end

  @impl true
  def holds(opts), do: Keyword.fetch!(opts, :pencil_holds).()

  @impl true
  def watches, do: []

  @impl true
  def driver, do: FermixTestSupport.PaperDriver

  @impl true
  def page(_session, _from, _limit, _opts), do: {:error, :history_unavailable}

  @impl true
  def anchor(_session, _opts), do: {:error, :history_unavailable}

  @impl true
  def since(_session, _position, _opts), do: {:error, :history_unavailable}

  @impl true
  def record(_session, _place, _opts), do: {:error, :stale_page}

  @impl true
  def evidence(_session, _turn, opts) do
    case opts[:pencil_turn] do
      nil -> {:error, :unverified_turn}
      turn -> {:ok, %{native_turn: turn, outcome: :running}}
    end
  end
end
