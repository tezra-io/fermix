defmodule FermixTestSupport.PaperHarness do
  @moduledoc """
  A coding harness that no computer has. It stands for the next one: whatever
  Code does for it, it does from what this module answers, because nothing else
  in the tree knows its name. It lists no sessions of its own: the ones Code has of it
  are those Fermix started. `FermixTestSupport.PencilHarness` is one that lists its own.

  A session of it is a sheet: one file of records, a line each, in a folder of its own.
  A place in one is a line, which no other harness's place is, and its words for how a
  turn stands are `folding`, `folded`, `unfolded` and `torn`. It has no way to copy a sheet, and
  none to call the tools Fermix gives a session.

  `config/test.exs` puts it on the list of known harnesses
  (`FermixCore.Coding.Harnesses`), so every check and label meets it. A listing
  shows it only to a test that asks, with `harnesses: [..., #{inspect(__MODULE__)}]`.
  """

  @behaviour FermixCore.Coding.Harness

  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.HistoryRecord
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.Identity

  @ends %{
    "folding" => :running,
    "folded" => "completed",
    "unfolded" => "interrupted",
    "torn" => "failed"
  }

  @impl true
  def name, do: "paper"

  @impl true
  def label, do: "Paper Harness"

  @impl true
  def short_label, do: "Paper"

  @impl true
  def login_command, do: "paper login"

  @impl true
  def sign_in_stores(home), do: [Path.join(home, ".paper")]

  @impl true
  def profile do
    %{
      program: "paper",
      folder: ".paper",
      folder_env: "PAPER_HOME",
      folder_option: :paper_home,
      folder_set: nil,
      sessions: "sheets",
      live: nil,
      sign_in_file: "token",
      sign_in_also: nil,
      settings: [{:folder, "paper.toml"}, {:system, "etc/paper/paper.toml"}]
    }
  end

  @impl true
  def sign_in_state(folder) do
    if File.regular?(Path.join(folder, "token")), do: :authenticated, else: :absent
  end

  # `paper who` says whose account it is, and nothing where nobody is signed in.
  @impl true
  def account(program, opts) do
    with {:ok, spec} <- Native.setup(name(), program, ["who"], opts),
         {:ok, %{exit: 0, stdout: said}} <- Native.run(spec, opts) do
      {:ok, who(String.trim(said))}
    else
      {:error, reason} -> {:error, {"who", reason}}
      _ -> {:error, {"who", :unreadable_answer}}
    end
  end

  defp who(""), do: :signed_out

  defp who(email) do
    %{
      billing: :subscription,
      user: email,
      workspace: nil,
      name: nil,
      email: email,
      expires: nil
    }
  end

  # `paper left` says how much of the day's paper is used, in percent, and when there is more
  # once it is all used.
  @impl true
  def usage(program, opts) do
    with {:ok, spec} <- Native.setup(name(), program, ["left"], opts),
         {:ok, %{exit: 0, stdout: said}} <- Native.run(spec, opts),
         {:ok, limit} <- day(Integer.parse(said)) do
      {:ok, [limit]}
    else
      {:error, reason} -> {:error, {"left", reason}}
      _ -> {:error, {"left", :unreadable_answer}}
    end
  end

  defp day({used, "\n"}), do: {:ok, day(used, nil, Usage.mark(used))}

  defp day({100, " until " <> more}) do
    with {at, "\n"} <- Integer.parse(more), do: {:ok, day(100, at, :used_up)}
  end

  defp day(_unreadable), do: :error

  defp day(used, at, mark),
    do: %{minutes: 1_440, model: nil, used: used, opens_at: at, mark: mark}

  # Not the word the shipped harnesses use, so what runs is seen to be what it names.
  @impl true
  def update_command, do: ["self-update"]

  # `paper fold` runs one turn, with its message on the command line, and ends. The sheet
  # may go on being folded elsewhere, so one that ends without saying how it stands is unknown.
  @impl true
  def plan(session, host, _selected, opts) do
    onto = if session.native_id, do: ["--onto", session.native_id], else: []

    with {:ok, cli} <- Native.plan(name(), host.binary, ["fold"] ++ onto ++ ["--"], opts) do
      facts = %{runs: :once, message: :argument, no_result: :unknown, stop_ms: 0}
      {:ok, Native.spec(cli, %{launch: facts, sheet: session.native_id})}
    end
  end

  # It asks nobody anything, and no part of what it may do can be chosen.
  @impl true
  def unattended(_facts, _model), do: [%{}]

  # It folds on a sheet of its own, whatever folder its session is of.
  @impl true
  def works_in_folder?, do: false

  # It reads no file of a project's when it starts.
  @impl true
  def startup_files, do: []

  # Nobody but Fermix opens a sheet, so there is no one to ask and nothing to watch.
  @impl true
  def watches, do: []

  @impl true
  def driver, do: FermixTestSupport.PaperDriver

  @doc "The file of the session `id`, in the folder of sheets that `opts` name."
  @spec sheet(String.t(), keyword()) :: Path.t()
  def sheet(id, opts) when is_binary(id) and is_list(opts) do
    dir = opts[:dir] || Path.join(Identity.profile_dir(name(), opts), "sheets")
    Path.join(dir, id <> ".sheet")
  end

  @impl true
  def page(session, from, limit, opts) do
    with {:ok, rows, _size} <- rows(session, opts),
         {:ok, line, left} <- place(from, length(rows)) do
      back = rows |> Enum.take(line) |> Enum.with_index(1) |> Enum.reverse()
      filled(back, session, {HistoryPage.new(), left}, limit)
    end
  end

  defp place(nil, lines), do: {:ok, lines, nil}
  defp place(%{"line" => line, "left" => left}, lines) when line <= lines, do: {:ok, line, left}
  defp place(_another, _lines), do: {:error, :stale_page}

  defp filled([], _session, {page, _left}, _limit), do: {:ok, page, nil}

  defp filled([{row, line} | back], session, {page, left}, limit) do
    items = shown(session, row, line)
    items = if left, do: Enum.take(items, left), else: items

    case HistoryPage.take(page, items, nil, limit) do
      {0, page} -> filled(back, session, {page, nil}, limit)
      {left, page} -> {:ok, page, %{line: line, left: left}}
    end
  end

  defp shown(session, row, line) do
    session
    |> HistoryRecord.items(row, ["line", line])
    |> HistoryPage.in_turn(Segments.reference(session.task_id, row["turn"]))
  end

  @impl true
  def anchor(session, opts) do
    with {:ok, rows, size} <- rows(session, opts),
         do: {:ok, {size, length(rows)}, sheet(session.native_id, opts), nil}
  end

  @impl true
  def since(session, {_size, read}, opts) do
    with {:ok, rows, size} <- rows(session, opts) do
      new = rows |> Enum.with_index(1) |> Enum.drop(read)

      {:ok, Enum.flat_map(new, fn {row, line} -> shown(session, row, line) end),
       {size, length(rows)}}
    end
  end

  @impl true
  def record(session, ["line", line], opts) do
    with {:ok, rows, _size} <- rows(session, opts),
         do: if(row = Enum.at(rows, line - 1), do: {:ok, row}, else: {:error, :stale_page})
  end

  def record(_session, _place, _opts), do: {:error, :stale_page}

  @impl true
  def evidence(session, turn, opts) do
    with {:ok, rows, _size} <- rows(session, opts), do: told(Enum.reverse(rows), turn)
  end

  # The last word on that turn, or on the newest.
  defp told(rows, turn) do
    ends = for %{"type" => word, "turn" => ran} <- rows, end_of = @ends[word], do: {ran, end_of}

    case Enum.find(ends, fn {ran, _} -> turn in [nil, ran] end) do
      {ran, outcome} -> {:ok, %{native_turn: ran, outcome: outcome}}
      nil -> {:error, :unverified_turn}
    end
  end

  defp rows(%{native_id: id}, opts) when is_binary(id) do
    case File.read(sheet(id, opts)) do
      {:ok, text} ->
        rows = text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
        {:ok, rows, byte_size(text)}

      {:error, :enoent} ->
        {:error, :unwritten}
    end
  end

  defp rows(_session, _opts), do: {:error, :unwritten}
end
