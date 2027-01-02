defmodule FermixCore.Coding.Executor.UsageCheck do
  @moduledoc """
  The one owner of what each coding harness last said is left of the owner's plan
  (`c:FermixCore.Coding.Harness.usage/2`), with the time it said so. Every app that draws it
  (`Usage.told_to?/1`) reads it here, whichever answer brings it: a harness's entry, or its
  choices for a turn. On behalf of any other app nothing here runs.

  A harness is asked only when something shows the answer, and what is held is older than a
  minute. A view of its choices (`shown/4`) gets what is held at once, with the harness asked
  behind it. A refresh (`beside/4`) waits for the answer. The owner's own check (`again/4`) asks
  whatever is held. So does a turn that its harness refused at a limit, or may have, whichever app
  sent it, for the limit it is to name (`LimitsReached`). There is no timer, and nothing is asked
  with nobody asking.

  Only an account with a plan is asked about: one that is signed in and does not pay for what it
  uses (`billing: :api`). So the account check comes first. Where a refresh finds an old answer
  held, that answer is the proof of a plan: the harness is asked beside the check, and the
  refresh takes as long as the slower of the two.

  An answer belongs to the account it was asked for, and one of another account is never shown:
  it goes when another account is found, or none, and with what `AccountCheck` forgets
  (`forget/2`). A check that could not finish (`Host.unfinished?/1`) finds neither and changes
  nothing: it has no answer of the plan, and what is held stands.

  A harness that says a part of it unasked in a turn changes what is held by that (`noted/4`), and
  that is all such a note does: it is never shown as the whole, makes no answer newer, and nothing
  is asked for it or left unasked.

  The process never waits for a harness: a question is a task, one at a time for each harness
  however many ask, with a limit of its own. One that failed is held too, as unreadable, with
  nothing of the answer before it. When what is held draws something else than before
  (`Usage.same?/2`), that it went included, the owner's apps are told once (`coding_usage`), with
  the numbers. So none has to ask for them, and one question never brings a second. All of it
  lives in memory alone.

  The `opts` of a scope take `:usage_check` (this process), `:ask_usage` (`Host.usage/2`) and
  `:usage_ms`, a test's own limit for a question.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Usage

  @fresh_s 60
  # How long a harness may take to answer. The slowest was seen to take three seconds, and what
  # Codex asks of OpenAI can take more than ten. An account check that took its longest and this
  # one after it still end within what one harness's entry may take (`Executor`).
  @answer_ms 20_000

  @typedoc "The home, the owner and the harness, as `AccountCheck` names a sign-in."
  @type key :: {String.t(), String.t(), String.t()}

  @typedoc "The access an app asks with, whose home and owner are those of the key."
  @type scope :: %{
          required(:home) => String.t(),
          required(:owner) => String.t(),
          required(:executor_id) => String.t(),
          required(:opts) => keyword(),
          optional(atom()) => term()
        }

  defguardp is_key(key) when is_tuple(key) and tuple_size(key) == 3
  defguardp is_scope(scope) when is_map_key(scope, :executor_id) and is_list(scope.opts)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  What is held for the account `found`, for a view of the harness's choices. nil is an account not
  asked about yet, or one without a plan.
  """
  @spec shown(key(), map(), keyword(), scope()) :: Usage.t() | nil
  def shown(key, found, vendor_opts, scope)
      when is_key(key) and is_map(found) and is_list(vendor_opts) and is_scope(scope) do
    account = if asked?(key), do: account(found)

    if account do
      question = question(key, vendor_opts, scope)
      GenServer.call(server(scope.opts), {:shown, key, account, question})
    end
  end

  @doc """
  What `check` finds of the account, and what is left of its plan. Where what is held is more
  than a minute old the harness is asked while `check` runs. Where nothing is held, or it is of
  another account than `check` finds, the harness is asked after it.
  """
  @spec beside(key(), keyword(), scope(), (-> map())) :: {map(), Usage.t() | nil}
  def beside(key, vendor_opts, scope, check)
      when is_key(key) and is_list(vendor_opts) and is_scope(scope) and is_function(check, 0) do
    if asked?(key) do
      ahead = {:ahead, key, question(key, vendor_opts, scope)}
      :ok = GenServer.call(server(scope.opts), ahead)
    end

    claimed(key, check.(), vendor_opts, scope, :held)
  end

  @doc """
  The same for the owner's own check, and for a turn whose limits are looked for
  (`LimitsReached`): the harness is asked whatever is held, and always after `check`. An app sends
  that check again and again during a sign-in.
  """
  @spec again(key(), keyword(), scope(), (-> map())) :: {map(), Usage.t() | nil}
  def again(key, vendor_opts, scope, check)
      when is_key(key) and is_list(vendor_opts) and is_scope(scope) and is_function(check, 0),
      do: claimed(key, check.(), vendor_opts, scope, :new)

  # A check that could not finish has no claim. The question that a refresh began ahead of it is
  # left as one whose refresh is gone.
  defp claimed(key, found, vendor_opts, scope, enough) do
    if asked?(key) and not Host.unfinished?(found.state) do
      claim = {:claim, key, account(found), question(key, vendor_opts, scope), enough}
      {found, GenServer.call(server(scope.opts), claim, :infinity)}
    else
      {found, nil}
    end
  end

  @doc "The account that a plan is asked of, nil where none is signed in, or one that has no plan."
  @spec account(map()) :: String.t() | nil
  def account(%{ready: true, billing: :subscription, account_id: id}) when is_binary(id), do: id
  def account(none) when is_map(none), do: nil

  @doc "Drops what is held for `key`, and the question under way: its account is no longer known."
  @spec forget(key(), keyword()) :: :ok
  def forget(key, opts) when is_key(key) and is_list(opts),
    do: GenServer.cast(server(opts), {:forget, key})

  @doc """
  What a turn that runs as `account` was told of the plan unasked, as the harness said it
  (`c:FermixCore.Coding.Harness.usage_note/1`). Each limit it proves takes the place of the one
  held of the same length and the same model, and one that is not held is left out. Where nothing of
  that account is held, or it could not be read, the note is dropped. Whoever calls next from the
  same process finds it taken in.
  """
  @spec noted(key(), String.t() | nil, map(), keyword()) :: :ok
  def noted(key, nil, note, opts) when is_key(key) and is_map(note) and is_list(opts), do: :ok

  def noted({_home, _owner, vendor} = key, account, note, opts)
      when is_binary(account) and is_map(note) and is_list(opts) do
    said = if Harnesses.can?(vendor, :usage_note), do: proved(vendor, note), else: []
    if said == [], do: :ok, else: GenServer.cast(server(opts), {:noted, key, account, said})
  end

  defp proved(vendor, note),
    do: Enum.map(Harnesses.fetch!(vendor).usage_note(note), &Usage.limit/1)

  defp server(opts), do: Keyword.get(opts, :usage_check, __MODULE__)

  defp asked?({_home, _owner, vendor}), do: Harnesses.can?(vendor, :usage)

  # How its harness is asked, and where a change of what it says is told.
  defp question({home, owner, vendor}, vendor_opts, %{executor_id: id, opts: opts}) do
    ask = Keyword.get(opts, :ask_usage, &Host.usage/2)
    limit = Keyword.get(opts, :usage_ms, @answer_ms)
    to = {%{home: home, owner: owner, opts: Keyword.take(opts, [:registry])}, id}
    %{ask: fn -> within(fn -> ask.(vendor, vendor_opts) end, limit) end, to: to}
  end

  # The harness's program ends with the process that asked it (`WorkerManager`).
  defp within(ask, limit) do
    asked = Task.async(ask)

    case Task.yield(asked, limit) || Task.shutdown(asked, :brutal_kill) do
      {:ok, {:ok, answer}} -> {:ok, Usage.answer(answer)}
      {:ok, {:error, {step, reason}}} when is_binary(step) -> {:error, {step, reason}}
      nil -> {:error, {"answer", :timeout}}
    end
  end

  # `held` has the last answer of each key with the account it is of. `questions` has the one
  # under way, whose `account` is nil until a refresh has found it. Its `usage` is the answer,
  # with the time it came, and waits there for that. Both keep where a change is told (`to`).
  @impl true
  def init(opts) do
    {:ok,
     %{
       held: %{},
       questions: %{},
       now: Keyword.get(opts, :now, fn -> System.os_time(:second) end),
       task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)
     }}
  end

  @impl true
  def handle_call({:shown, key, account, question}, {asker, _tag}, state) do
    state = only(state, key, account)
    usage = state.held[key][:usage]

    if fresh?(state, key),
      do: {:reply, usage, state},
      else: {:reply, usage, asking(state, key, account, question, asker)}
  end

  def handle_call({:ahead, key, question}, {asker, _tag}, state) do
    if is_map_key(state.held, key) and not fresh?(state, key),
      do: {:reply, :ok, asking(state, key, nil, question, asker)},
      else: {:reply, :ok, state}
  end

  def handle_call({:claim, key, nil, _question, _enough}, _from, state),
    do: {:reply, nil, forgotten(state, key)}

  def handle_call({:claim, key, account, question, enough}, {asker, _tag} = from, state) do
    state = only(state, key, account)

    state =
      if enough?(state, key, enough),
        do: state,
        else: asking(state, key, account, question, asker)

    if is_map_key(state.questions, key),
      do: {:noreply, waiting(state, key, account, from)},
      else: {:reply, state.held[key].usage, state}
  end

  @impl true
  def handle_cast({:forget, key}, state), do: {:noreply, forgotten(state, key)}

  def handle_cast({:noted, key, account, said}, state) do
    case state.held[key] do
      %{account: ^account, usage: %{state: :read} = usage} = now ->
        limits = Enum.map(usage.limits, &moved(&1, said))
        {:noreply, held(state, key, %{now | usage: %{usage | limits: limits}})}

      _nothing_it_is_a_part_of ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({ref, answer}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, answered(state, ref, answer)}
  end

  # A crash's own report names what it was; its terms may hold what the harness said.
  def handle_info({:DOWN, ref, :process, _, _crash}, state),
    do: {:noreply, answered(state, ref, {:error, {"answer", :crashed}})}

  def handle_info(_other, state), do: {:noreply, state}

  # A refresh takes any answer of its account: one that was old as it began was asked for anew
  # (`:ahead`). The owner's own check takes only one that is still to come.
  defp enough?(state, key, :held),
    do: is_map_key(state.questions, key) or is_map_key(state.held, key)

  defp enough?(state, key, :new), do: under_way?(state.questions[key])

  # A clock set back leaves an answer from the future, which is no fresher.
  defp fresh?(state, key) do
    case state do
      %{questions: %{^key => question}} -> under_way?(question) or Process.alive?(question.asker)
      %{held: %{^key => %{usage: %{read_at: at}}}} -> (state.now.() - at) in 0..@fresh_s
      _nothing -> false
    end
  end

  # One that has its answer waits only for the refresh that asked it to find the account. Where
  # that refresh is gone, nobody knows whose answer it is.
  defp under_way?(question), do: is_map(question) and is_nil(question.usage)

  # Nothing of another account than this one is left. A question whose account is not known yet
  # is its refresh's to settle.
  defp only(state, key, account) do
    held = state.held[key][:account]
    asked = state.questions[key][:account]

    if Enum.all?([held, asked], &(&1 in [nil, account])),
      do: state,
      else: forgotten(state, key)
  end

  # A question that is dropped ends by itself, and its answer is nobody's.
  defp forgotten(state, key) do
    {question, questions} = Map.pop(state.questions, key)
    if question, do: Enum.each(question.waiting, &GenServer.reply(&1, nil))
    held(%{state | questions: questions}, key, nil)
  end

  defp asking(state, key, account, %{ask: ask, to: to}, asker) do
    task = Task.Supervisor.async_nolink(state.task_supervisor, ask)
    asked = %{ref: task.ref, account: account, asker: asker, waiting: [], usage: nil, to: to}
    put_in(state.questions[key], asked)
  end

  # Whose the answer is, is known now: it is taken in, or will be once it is there.
  defp waiting(state, key, account, from) do
    question = state.questions[key]
    settled(state, key, %{question | account: account, waiting: [from | question.waiting]})
  end

  # The time of an answer is when it came, however long its account is not known.
  defp answered(state, ref, answer) do
    case Enum.find(state.questions, fn {_key, question} -> question.ref == ref end) do
      {key, question} ->
        settled(state, key, %{question | usage: usage(key, answer, state.now.())})

      nil ->
        state
    end
  end

  defp settled(state, key, %{account: account, usage: usage} = question)
       when is_nil(account) or is_nil(usage),
       do: put_in(state.questions[key], question)

  defp settled(state, key, %{account: account, usage: usage} = question) do
    state = %{state | questions: Map.delete(state.questions, key)}
    state = held(state, key, %{account: account, usage: usage, to: question.to})
    Enum.each(question.waiting, &GenServer.reply(&1, usage))
    state
  end

  defp usage(_key, {:ok, answer}, now), do: Usage.read(answer, now)

  defp usage({_home, _owner, vendor}, {:error, {step, reason}}, now) do
    Logger.warning(
      "Coding harness usage for #{vendor} could not be read at #{step}: #{inspect(reason)}"
    )

    Usage.unreadable(now)
  end

  # The model stays as the whole answer had it, which may say more of it than a note. A note with
  # no time has not said that there is none.
  defp moved(limit, said) do
    case Enum.find(said, &(counts(&1) == counts(limit))) do
      nil -> limit
      new -> %{limit | used: new.used, mark: new.mark, opens_at: new.opens_at || limit.opens_at}
    end
  end

  # What one limit is known from another by: a harness has no ID for it that Fermix keeps.
  defp counts(%{minutes: minutes, model: model}), do: {minutes, model && model.label}

  # The one place what is held changes, whatever changed it: `now` is held in its place, or
  # nothing where that is nil. The owner's apps are told where they draw something else for it.
  defp held(state, key, now) do
    was = state.held[key]
    unless Usage.same?(was[:usage], now[:usage]), do: tell(key, (now || was).to, now[:usage])
    %{state | held: if(now, do: Map.put(state.held, key, now), else: Map.delete(state.held, key))}
  end

  defp tell({_home, _owner, vendor}, {scope, executor_id}, usage) do
    told = if usage, do: Usage.told(usage)
    :ok = Activity.announce(scope, {:coding_usage, executor_id, vendor, told})
  end
end
