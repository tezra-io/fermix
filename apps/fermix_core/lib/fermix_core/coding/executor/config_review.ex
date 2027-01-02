defmodule FermixCore.Coding.Executor.ConfigReview do
  @moduledoc """
  The executor's half of the startup-file check: compare what a lost turn
  left before the next launch in its folder, refuse that launch while the
  folder's startup files hold a change nobody reviewed, and show or accept
  such a change for one approved folder. Whoever else works in the folder is
  no reason against a launch or a review. A rule an owner confirmed is no
  change to anyone there: whoever reads the files first takes it into every
  open check. It reaches the records only through `Harness.MachineStore`; the
  records themselves, and what one says of the files there now, are
  `Coding.Store.ConfigReview`.

  A linked worktree obeys its main checkout's personal settings too
  (`Harness.VendorConfig`), so what is asked in either is asked of the checks of
  both, there for that one file. Fermix reads it and never writes it.

  What is compared are files on a disk others write to. A hook written between
  the last look before a launch and the CLI's own read of it is met only at the
  prompt, as one from outside Fermix is, and so is one written by the process of
  a run whose engine died, after the next start recorded that run's end. A rule
  saved in the instant between a read and its record can ask for one review too
  many, never for one too few.
  """
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ConfigReview, as: Checks
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  @typedoc "A session's harness, its checkout and the folder it started in, physical both."
  @type place :: %{
          :agent => String.t(),
          :root => String.t(),
          :cwd => String.t(),
          optional(atom()) => term()
        }

  @doc """
  Whether a turn, a run, a rename or a session's copy may start in `root` (`check/2`). What the
  look finds there first is news to the lists it is in (`moved/2`).
  """
  @spec before_launch(map(), String.t()) :: :ok | {:error, term()}
  def before_launch(s, root) when is_map(s) and is_binary(root) do
    with {:ok, found, dirs} <- check(s.store, root),
         :ok <- moved(s, dirs),
         do: if(found == :clear, do: :ok, else: {:error, :vendor_config_changed})
  end

  @doc """
  Whether the startup files under `root` hold a change the owner does not know
  of, with the directories whose rows moved as lost turns were compared for it.
  A turn or a run that is over may have left one, and one still at work, or lost
  with its process not yet proven gone, may have made one so far, which nobody
  compares before it ends. Whatever launches there, a Code turn or a chat's run,
  asks first.
  """
  @spec check(GenServer.server(), String.t()) ::
          {:ok, :clear | :changed, [String.t()]} | {:error, term()}
  def check(store, root) when is_binary(root) do
    with :ok <- settle(store, root),
         {:ok, dirs} <- compare(store, root),
         {:ok, checks} <- command(%{store: store}, {:checks, root}) do
      if Enum.all?(checks, &clear?/1),
        do: {:ok, :clear, dirs},
        else: {:ok, :changed, dirs}
    end
  end

  # Whether a check says nothing against a launch in the folder it was read for: of
  # the main checkout's own, that its personal settings are as the check saw them.
  defp clear?(%{"own" => true} = row), do: row["open"] and untouched?(row)

  defp clear?(%{"directory" => main} = row),
    do: Checks.changed(row, VendorConfig.personal(main)) == []

  # Read the way each check was: a run watches files a Code turn would refuse.
  defp untouched?(%{"source" => source, "directory" => directory, "baseline" => baseline} = row) do
    if source == "code" and VendorConfig.inside?(directory, row["root"]),
      do: files(row["root"], [directory]) == %{directory => baseline},
      else: VendorConfig.as_seen(VendorConfig.files(directory), baseline) == baseline
  end

  @doc """
  Whether the check of the running Code turn `turn` holds exactly `files`, as
  read in its folders, by now: what the owner accepted, or a rule confirmed there,
  while the turn went on with what it had read itself.
  """
  @spec holds(GenServer.server(), String.t(), VendorConfig.fingerprint()) ::
          {:ok, boolean()} | {:error, term()}
  def holds(store, turn, files) when is_binary(turn) and is_map(files) do
    with :ok <- each(Map.keys(files), &settle(store, &1)),
         do: command(%{store: store}, {:holds, turn, files})
  end

  @doc "What the checks of the running run `id` hold by now, empty where it has none."
  @spec held(GenServer.server(), String.t()) ::
          {:ok, VendorConfig.fingerprint()} | {:error, term()}
  def held(store, id) when is_binary(id) do
    s = %{store: store}

    with {:ok, watched} <- command(s, {:held, id}),
         :ok <- each(Map.keys(watched), &settle(store, &1)),
         do: command(s, {:held, id})
  end

  @doc """
  Keeps the rule `match`, which an owner told a session's harness to always
  allow in that session, at `place`, with every open check on the directory it is saved in:
  asked just before the answer that carries `update` goes out, by whoever relays
  it, a turn of Fermix's or a request from a terminal. Answers how many checks
  keep it, none for an update that saves nothing in the project.

  It is no reason to hold the answer back. What fails is logged here, and the
  rule then waits for a review once it is saved.
  """
  @spec keep_rule(GenServer.server(), place(), map(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def keep_rule(store, %{agent: agent, root: root, cwd: cwd}, update, match)
      when is_binary(agent) and is_binary(root) and is_binary(cwd) and is_map(update) and
             is_binary(match) do
    # A project's personal settings are kept once for a checkout and its linked
    # worktrees, wherever in it a session started, and the ones the project shares
    # where the session started.
    dirs = %{personal: Folders.main_checkout(root) || root, shared: cwd}

    # The rule allowed before this one is taken in first: the checks then hold the
    # file this one is saved on top of.
    with {:ok, dir, rule} <- VendorConfig.saved_rule(agent, update, match, dirs),
         :ok <- settle(store, dir),
         {:ok, kept} <- command(%{store: store}, {:confirm, dir, rule}) do
      {:ok, kept}
    else
      :none -> {:ok, 0}
      {:error, reason} -> unkept(agent, reason)
    end
  end

  defp unkept(agent, reason) do
    Logger.warning(
      "A rule allowed for #{Harnesses.label(agent)} cannot be kept with its folder's checks (#{inspect(reason)}); once saved it can wait for a settings review"
    )

    {:error, reason}
  end

  # Takes the rules owners confirmed (`VendorConfig.saved_rule/4`) that a harness
  # has saved under `root` by now into every open check there.
  defp settle(store, root) do
    s = %{store: store}

    with {:ok, checks} <- command(s, {:checks, root}) do
      checks
      |> Enum.filter(& &1["open"])
      |> Enum.group_by(& &1["directory"])
      |> each(fn {directory, open} -> settle_in(s, directory, open) end)
    end
  end

  defp settle_in(s, directory, open) do
    case open |> Enum.flat_map(& &1["confirmed"]) |> Enum.uniq() do
      [] -> :ok
      rules -> take_saved(s, directory, Enum.uniq_by(open, & &1["baseline"]), rules)
    end
  end

  # The checks that watch the directory whole, and those that watch one file of it.
  defp take_saved(s, directory, open, rules) do
    files = VendorConfig.files(directory)

    open
    |> Enum.group_by(&VendorConfig.as_seen(files, &1["baseline"]))
    |> each(fn {now, same} -> take_saved(s, directory, same, rules, now) end)
  end

  # Each check that saw what the directory holds now without one of the rules.
  defp take_saved(s, directory, open, rules, now) do
    found =
      for %{"baseline" => before} <- open,
          before != now,
          %{"file" => file, "before" => was, "holds" => holds} = rule <- rules,
          saved = %{file: file, before: was, holds: holds},
          VendorConfig.rule_saved?(directory, before, now, saved),
          do: {before, rule}

    case Enum.unzip(found) do
      {[], []} ->
        :ok

      {saw, saved} ->
        with {:ok, _checks} <- command(s, {:absorb, directory, saw, now, saved}), do: :ok
    end
  end

  defp each(all, work) do
    Enum.reduce_while(all, :ok, fn one, :ok ->
      case work.(one) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Has the apps read their lists again once the startup files in `dirs` began to wait for the
  owner, or wait no more, which the row of every session there says, whoever's it is. Asked as
  the write that moved those rows is kept, with no directory where it moved none.

  Told is each list with a session in one of `dirs`, and the list of who acted, where `s` names
  them: they may have no session there, and that list has the folder's own row. It is a hint, so
  a store that cannot say whose the others are is logged.
  """
  @spec moved(map(), [String.t()]) :: :ok
  def moved(_s, []), do: :ok

  def moved(%{executor_id: id, opts: opts} = s, dirs) when is_list(dirs) do
    for {home, owner} <- Enum.uniq(acting(s) ++ lists(s, dirs)),
        do: :ok = Activity.signal(opts, {:index, home, owner}, {:coding_index, id})

    :ok
  end

  # A chat's or a job's run is admitted and ends with no owner of a list named.
  defp acting(%{home: home, owner: owner}), do: [{home, owner}]
  defp acting(_ledger), do: []

  defp lists(s, dirs) do
    case command(s, {:lists, Enum.uniq(dirs)}) do
      {:ok, lists} ->
        lists

      {:error, reason} ->
        Logger.warning(
          "Code could not tell the apps that a settings review moved their rows: #{inspect(reason)}"
        )

        []
    end
  end

  # A turn that got lost (its engine or worker died under it) ended with
  # nobody there to compare its startup files. Whatever launches next in
  # `root` compares them first, once the lost process is gone: left alone they
  # ask the owner nothing, and a change waits for a review as after any turn.
  # Answers the directories whose rows moved by it.
  defp compare(store, root) do
    s = %{store: store}

    with {:ok, lost} <- command(s, {:lost, root}) do
      lost
      |> Enum.group_by(&List.last/1)
      |> Enum.reduce_while({:ok, []}, &compare_in(s, &1, &2))
    end
  end

  # Read as the folder the lost turn ran in holds them, as before it began: a
  # link that leads out of that folder is no more verified from one around it. The
  # main checkout beside it, and a further folder its session had, are read by
  # themselves, whatever became of that one, and each by what its check saw there.
  defp compare_in(s, {root, lost}, {:ok, moved}) do
    directories = for [_turn, directory, _root] <- lost, uniq: true, do: directory
    {inside, beside} = Enum.split_with(directories, &VendorConfig.inside?(&1, root))
    files = Map.merge(files(root, inside), Map.new(beside, &{&1, VendorConfig.files(&1)}))

    case command(s, {:compared, lost, files}) do
      {:ok, dirs} -> {:cont, {:ok, dirs ++ moved}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  # The files of `directories` in `root`, of none where one cannot be verified.
  defp files(root, directories) do
    case VendorConfig.project(root, directories) do
      {:ok, files} -> files
      {:error, _reason} -> %{}
    end
  end

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"folder_id" => id} = req) when is_map(s) and is_binary(id) do
    with {:ok, %{approved: true} = folder} <-
           MachineStore.operation({:catalog, {:folder, s, id}}, server: s.store),
         {:ok, %{folder_id: ^id} = dir} <- Folders.folder(folder.cwd, s, s.opts),
         :ok <- settle(s.store, dir.root),
         {:ok, rows} <- command(s, {:checks, dir.root}),
         {:ok, review} <- summarize(s, folder, dir.root, rows),
         true <- s.authorized?.() do
      decide(s, review, req)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :access_required}
    end
  end

  defp command(s, op), do: MachineStore.operation({:config_review, op}, server: s.store)

  defp summarize(s, folder, root, rows) do
    directories = rows |> Enum.map(& &1["directory"]) |> Enum.uniq()

    with {:ok, current} <- VendorConfig.project(root, directories) do
      review(s, folder, root, rows, current)
    end
  end

  defp review(s, folder, root, rows, current) do
    shown = Map.new(rows, &{&1, changes(&1, current, root)})
    changes = shown |> Map.values() |> Enum.concat() |> Enum.uniq() |> Enum.sort()

    waiting =
      for {row, changed} <- shown,
          changed != [] or (row["own"] and not row["open"]),
          do: row["directory"]

    principal = Map.take(s, [:actor, :owner, :home, :executor_id, :binding_revision])

    # What the owner is shown and takes, not who works there: a session that
    # ends or starts while they read changes nothing of it.
    input = %{
      principal: principal,
      folder: folder.folder_id,
      grant: folder.revision,
      changes: changes,
      current: Map.take(current, waiting)
    }

    view = %{
      folder_id: folder.folder_id,
      revision: folder.revision,
      pending: waiting != [],
      changes: changes,
      digest: Protocol.digest(input)
    }

    if byte_size(Jason.encode!(view)) <= 28_000,
      do: {:ok, %{root: root, rows: rows, current: current, view: view}},
      else: {:error, :config_too_large}
  end

  defp changes(%{"directory" => dir, "source" => source} = row, current, root) do
    for {name, before, now} <- Checks.changed(row, current[dir]) do
      %{name: VendorConfig.told(root, dir, name), change: difference(before, now), source: source}
    end
  end

  defp difference(nil, _), do: "created"
  defp difference(_, nil), do: "removed"
  defp difference(_, _), do: "modified"

  defp decide(s, %{view: %{pending: true, changes: []} = view} = review, %{
         "type" => "coding_configuration"
       }) do
    with {:ok, %{accepted: true}} <- accept(s, review), do: {:ok, %{view | pending: false}}
  end

  defp decide(_, review, %{"type" => "coding_configuration"}), do: {:ok, review.view}

  defp decide(s, %{view: v} = review, %{"type" => "coding_acknowledge"} = req) do
    cond do
      v.revision != req["expected_rev"] -> {:error, {:stale_revision, v.revision}}
      not v.pending or v.digest != req["digest"] -> {:error, :stale_config}
      true -> accept(s, review)
    end
  end

  # A folder that is free again is news to the rows of every session in it: where a change
  # waited, and the folder that a turn which left one ran in.
  defp accept(s, %{root: root, rows: rows} = review) do
    left =
      for %{"directory" => dir} = row <- rows,
          now = review.current[dir],
          row["own"] or Checks.changed(row, now) != [],
          do: {row, left(row, now)}

    free = for {row, nil} <- left, dir <- [row["directory"], row["root"]], do: dir

    with {:ok, accepted} <- command(s, {:accept, s, root, rows, left, review.view}),
         :ok <- moved(s, [root | free]),
         do: {:ok, accepted}
  end

  # What is left of a check once the owner takes the files as they are `now`: what
  # an open one goes on from, nil for a change that is resolved. Of the main
  # checkout's own, seen from a worktree, they take the one file they were shown,
  # and what else it found waits there on.
  defp left(%{"own" => true, "open" => open, "baseline" => baseline}, now),
    do: if(open, do: VendorConfig.as_seen(now, baseline))

  defp left(%{"source" => "one_shot", "open" => false, "baseline" => found}, _now) do
    rest = VendorConfig.with_personal(found, %{})
    if rest != %{}, do: rest
  end

  defp left(%{"directory" => dir, "open" => open, "baseline" => baseline}, now) do
    held = VendorConfig.with_personal(baseline, now)
    if open or held != VendorConfig.as_seen(VendorConfig.files(dir), held), do: held
  end
end
