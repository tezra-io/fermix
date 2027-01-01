defmodule FermixCore.Coding.Executor.AccountCheck do
  @moduledoc """
  The one owner of what the CLIs last answered about themselves: each one's
  sign-in, and each program's version.

  Asking for a sign-in takes a while: Codex asks OpenAI over the network, and
  Claude Code starts its program. The last ready answer is kept, in memory, by
  home, owner, vendor and profile, for as long as the program it came from and
  the profile's files are unchanged (`Host.mark/2`). A failure never is, and an
  answer that says the CLI is not signed in or not usable drops the kept one.

  Only a sign-in file proves that the kept answer still holds, and only Codex's
  does: Claude Code keeps its sign-in in the macOS keychain, and Codex may keep
  its own there, where a change shows in no file. So what runs or saves
  something (`current/3`) takes the kept answer only where the file proves it,
  and else has the CLI asked first. A view (`shown/4`) takes it either way, and
  where nothing proves it the CLI is asked behind it. When the kept answer no
  longer stands once that check has ended, every folder given it is told
  (`coding_options`), and what its CLI said meanwhile, for whichever account,
  is dropped (`AgentFacts.forget/2`, `UsageCheck.forget/2`). Nothing is checked
  with nobody asking.

  The process never waits for a CLI: a check behind a view is a task, one at a
  time for each sign-in however many views ask. Answers count in the order
  their checks began, so one from before a newer answer, or from before a turn
  found the CLI signed out (`forget/2`), changes nothing. A check that failed
  or crashed proves nothing, and the kept answer stands.

  A version stands for as long as the program is unchanged, so a check that
  has to ask for the account asks only for that. An explicit check (`ask/3`)
  asks for both: a launcher that starts a newer program is itself unchanged.

  `opts` takes `:account_check` (this process), `:check` (`Host.check/2`)
  and `:profile_mark` (`Host.mark/2` of the program asked).
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses

  # States of a check that could not finish: they prove nothing about the
  # sign-in, so the kept answer stands.
  @unfinished ~w(unverified worker_unavailable)a
  # Nothing of the CLI can be kept: there is no program to know again.
  @none %{program: nil, profile: nil, proven?: false}

  @typedoc "The home, the owner and the vendor, as the Index names a source."
  @type key :: {String.t(), String.t(), String.t()}

  @typedoc """
  The scope and the folder a view shows, and what records what its check found:
  only a check that is recorded counts.
  """
  @type view :: %{
          scope: map(),
          folder_id: String.t(),
          record: (map() -> :ok | {:error, term()})
        }

  defguardp is_key(key)
            when is_tuple(key) and tuple_size(key) == 3

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  The account the CLI of `key` is signed in to: the kept answer while its
  sign-in file proves it, else a new check's (`:asked`). One that a newer answer
  overtook meanwhile is no more evidence of the sign-in now than a kept one, and
  is `:kept` too.
  """
  @spec current(key(), keyword(), keyword()) :: {:kept, map()} | {:asked, map()}
  def current(key, vendor_opts, opts) when is_key(key) and is_list(vendor_opts) do
    marks = marks(key, vendor_opts, opts)

    case proven(key, marks, opts) do
      {:ok, found} -> {:kept, found}
      {:ask, known} -> check(key, marks, known ++ vendor_opts, opts)
    end
  end

  @doc """
  The account the CLI of `key` is signed in to, for a view: the kept answer at
  once, checked behind it unless its sign-in file proves it. With none kept
  the view waits for that check, and one that crashed or could not be recorded
  is an error.
  """
  @spec shown(key(), keyword(), keyword(), view()) :: map() | {:error, term()}
  def shown(key, vendor_opts, opts, %{scope: scope, folder_id: folder, record: record})
      when is_key(key) and is_list(vendor_opts) and is_binary(folder) and is_function(record, 1) do
    marks = marks(key, vendor_opts, opts)

    check = fn known -> recorded(key, marks, known ++ vendor_opts, opts, record) end

    if marks == @none,
      do: check.([]),
      else:
        GenServer.call(server(opts), {:shown, key, marks, check, told(scope, folder)}, :infinity)
  end

  defp recorded(key, marks, vendor_opts, opts, record) do
    with %{} = found <- asked(key, vendor_opts, opts),
         :ok <- if(counts?(key, marks, opts), do: record.(found), else: :ok),
         do: found
  end

  # One a newer answer overtook, or a turn that found the CLI signed out, says
  # nothing of the sign-in now: recorded, it would move the sign-in alert.
  defp counts?(_key, @none, _opts), do: true
  defp counts?(key, marks, opts), do: GenServer.call(server(opts), {:counts, key, marks})

  @doc """
  Whether `account` is still the one the CLI of `key` was last found on, which
  what the CLI just said of itself is kept under. True where nothing was found.
  """
  @spec holds?(key(), String.t() | nil, keyword()) :: boolean()
  def holds?(key, account, opts) when is_key(key) and is_list(opts) do
    GenServer.call(server(opts), {:holds, known!(key), account})
  end

  # Whom a view's answer went to, as the frame that takes it back names it.
  defp told(%{home: home, owner: owner, executor_id: id, opts: opts}, folder) do
    kept = Keyword.take(opts, [:registry, :agent_facts, :usage_check])
    scope = %{home: home, owner: owner, opts: kept}
    {scope, id, folder}
  end

  @doc """
  Asks the CLI of `key`, whatever is kept. The marks are taken before the
  check, so a sign-in or a program that changes meanwhile never reads as
  this answer's.
  """
  @spec ask(key(), keyword(), keyword()) :: map()
  def ask(key, vendor_opts, opts) when is_key(key) and is_list(vendor_opts) do
    {_newest?, found} = check(key, marks(key, vendor_opts, opts), vendor_opts, opts)
    found
  end

  defp check(key, marks, vendor_opts, opts) do
    found = asked(key, vendor_opts, opts)
    {if(counted?(key, marks, found, opts), do: :asked, else: :kept), found}
  end

  defp counted?(_key, @none, _found, _opts), do: true

  defp counted?(key, marks, found, opts),
    do: GenServer.call(server(opts), {:checked, key, marks, found})

  defp asked({_home, _owner, vendor}, vendor_opts, opts),
    do: Keyword.get(opts, :check, &Host.check/2).(vendor, vendor_opts)

  @doc """
  Drops the kept answer of `key`, and with it what was left of its plan: a turn
  found the CLI not signed in. It counts from now, not from when it is taken in,
  so a check that begins after it is the newer of the two.
  """
  @spec forget(key(), keyword()) :: :ok
  def forget(key, opts) when is_key(key) and is_list(opts) do
    :ok = UsageCheck.forget(key, opts)
    GenServer.cast(server(opts), {:forget, known!(key), now()})
  end

  defp server(opts), do: Keyword.get(opts, :account_check, __MODULE__)

  # What reads no profile still takes a key of a known harness only.
  defp known!({_home, _owner, vendor} = key) do
    true = Harnesses.member?(vendor)
    key
  end

  defp proven(_key, @none, _opts), do: {:ask, []}
  defp proven(key, marks, opts), do: GenServer.call(server(opts), {:proven, key, marks})

  # What shows a change of the program and of its profile, whether a sign-in
  # file is among it, and when the check that goes by them began.
  defp marks({_home, _owner, vendor}, vendor_opts, opts) do
    source = Watcher.source(%{vendor: vendor}, vendor_opts)

    case Keyword.get(opts, :profile_mark, &Host.mark(&1, vendor_opts)).(source) do
      {program, sign_in, _profile} = mark when is_tuple(program) ->
        alone? = is_nil(Harnesses.fetch!(vendor).profile().sign_in_also)
        proven? = alone? and is_tuple(sign_in)
        %{program: program, profile: {source.dir, mark}, proven?: proven?, began: now()}

      _no_program ->
        @none
    end
  end

  # An order, not a time: each is later than every one taken before it.
  defp now, do: System.unique_integer([:monotonic])

  # `last` holds, of each key, the newest answer that proved anything, `found`
  # being nil where it was not signed in or was forgotten.
  @impl true
  def init(opts) do
    tasks = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)
    {:ok, %{last: %{}, versions: %{}, checks: %{}, task_supervisor: tasks}}
  end

  @impl true
  def handle_call({:proven, key, marks}, _from, state) do
    case kept(state, key, marks) do
      %{} = found when marks.proven? -> {:reply, {:ok, found}, state}
      _unproven -> {:reply, {:ask, known(state, key, marks)}, state}
    end
  end

  def handle_call({:counts, key, marks}, _from, state),
    do: {:reply, counts?(state.last[key], marks), state}

  def handle_call({:holds, key, account}, _from, state),
    do: {:reply, is_nil(state.last[key]) or stands?(state.last[key], account), state}

  def handle_call({:checked, key, marks, found}, _from, state),
    do: {:reply, counts?(state.last[key], marks), taken(state, key, marks, found)}

  def handle_call({:shown, key, marks, check, told}, from, state) do
    case kept(state, key, marks) do
      nil ->
        {ref, state} = checking(state, key, marks, check)
        {:noreply, update_in(state.checks[ref].waiting, &[from | &1])}

      found when marks.proven? ->
        {:reply, found, state}

      found ->
        {ref, state} = checking(state, key, marks, check)
        given = {found[:account_id], told}
        {:reply, found, update_in(state.checks[ref].given, &MapSet.put(&1, given))}
    end
  end

  @impl true
  def handle_cast({:forget, key, began}, state) do
    if counts?(state.last[key], %{began: began}),
      do: {:noreply, put_in(state.last[key], %{began: began, profile: nil, found: nil})},
      else: {:noreply, state}
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.checks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(state, ref, result, unproven(result))}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, state) when is_map_key(state.checks, ref),
    do: {:noreply, ended(state, ref, {:error, :operation_failed}, word(reason))}

  def handle_info(_other, state), do: {:noreply, state}

  # A crash's own report names what it was; its terms may hold the CLI's output.
  defp word(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp word(_crash), do: "it crashed"

  defp kept(%{last: last}, key, %{profile: profile}) do
    case last do
      %{^key => %{profile: ^profile, found: found}} -> found
      _ -> nil
    end
  end

  defp known(%{versions: versions}, key, %{program: program}) do
    case versions do
      %{^key => {^program, version}} -> [version: version]
      _ -> []
    end
  end

  # One check for each sign-in: a view joins the one under way, unless that
  # one began too early for its answer to count.
  defp checking(state, key, marks, check) do
    joined? = fn {_ref, under_way} ->
      under_way.key == key and under_way.marks.profile == marks.profile and
        counts?(state.last[key], under_way.marks)
    end

    case Enum.find(state.checks, joined?) do
      {ref, _under_way} -> {ref, state}
      nil -> started(state, key, marks, check)
    end
  end

  defp started(state, key, marks, check) do
    known = known(state, key, marks)
    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> check.(known) end)
    under_way = %{key: key, marks: marks, waiting: [], given: MapSet.new()}
    {task.ref, put_in(state.checks[task.ref], under_way)}
  end

  defp ended(state, ref, result, why) do
    {check, checks} = Map.pop(state.checks, ref)
    :ok = logged(check, why)
    Enum.each(check.waiting, &GenServer.reply(&1, result))
    state = taken(%{state | checks: checks}, check.key, check.marks, result)
    :ok = tell(check, state.last[check.key])
    state
  end

  defp logged(_check, nil), do: :ok

  defp logged(%{key: {_home, _owner, vendor}}, why),
    do: Logger.warning("Coding harness sign-in check for #{vendor} proved nothing: #{why}")

  # Every folder given an answer that no longer stands is read again. What the
  # CLI said of itself meanwhile may be another account's.
  defp tell(%{key: {_home, _owner, vendor} = key, given: given}, last) do
    taken_back = for {account, told} <- given, not stands?(last, account), uniq: true, do: told

    Enum.each(taken_back, fn {scope, executor_id, folder} ->
      :ok = AgentFacts.forget(key, scope.opts)
      :ok = UsageCheck.forget(key, scope.opts)
      :ok = Activity.announce(scope, {:coding_options, executor_id, vendor, folder})
    end)
  end

  defp stands?(%{found: %{} = found}, account), do: found[:account_id] == account
  defp stands?(_none_kept, _account), do: false

  defp taken(state, key, marks, found) do
    versions = versioned(state.versions, key, marks.program, found)
    %{state | last: newest(state.last, key, marks, found), versions: versions}
  end

  defp versioned(versions, key, program, %{version: version}) when is_binary(version),
    do: Map.put(versions, key, {program, version})

  defp versioned(versions, _key, _program, _unanswered), do: versions

  defp newest(last, key, %{began: began, profile: profile} = marks, found) do
    if is_nil(unproven(found)) and counts?(last[key], marks),
      do: Map.put(last, key, %{began: began, profile: profile, found: ready(found)}),
      else: last
  end

  defp counts?(nil, _marks), do: true
  defp counts?(%{began: last}, %{began: began}), do: began > last

  defp ready(%{ready: true} = found), do: found
  defp ready(_not_signed_in), do: nil

  # Why a check proves nothing of the sign-in, nil for one that does.
  defp unproven({:error, reason}), do: inspect(reason)
  defp unproven(%{state: state}) when state in @unfinished, do: Atom.to_string(state)
  defp unproven(_found), do: nil
end
