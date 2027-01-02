defmodule FermixCore.Coding.Executor.AgentFacts do
  @moduledoc """
  The one owner of what each coding CLI last said of itself in a folder: its
  models, the permissions and settings in effect there and the policy over
  them (`Provider.inspect_agent/2`). Asking starts the CLI, so an options read
  and a Send take the last answer for as long as everything it was read from is
  unchanged: the program and its version, the account it is signed in to, the
  owner's and the administrator's settings files, the project's settings, the
  folder and, for a harness that is offered anything so, what its program last
  offered as it opened a session (`key/3`). Those files count by what they say,
  since Claude Code writes the settings it fetched again at a sync, unchanged
  too. The key is taken before the CLI is asked, so what changes meanwhile never
  reads as this answer's.

  Some of what an answer rests on shows in no file, such as the models OpenAI
  or Anthropic offers the account. An answer older than ten minutes is still
  given, and asked for again behind it; when the CLI then says something else,
  the owner's connections hear `coding_options`. Nothing is read with nobody
  asking.

  The commands and skills it lists there (`Commands`) are part of the answer and
  show in no file either, and one that was installed is looked for sooner. So a
  read of that list (`listed/3`) is given what is kept too, and asks again behind
  it once that is a minute old, or as soon as a session of the CLI said that its
  own list changed (`relisted/3`). Nearly every process of Claude Code says so a
  few seconds after it started, with nothing new, so that word alone starts
  nothing and tells nobody. Only a list that was read and differs is told, by
  itself (`coding_commands`), since no choice rests on it.

  The process never waits for a CLI: each read is a task, one per key however
  many ask, and only an answer is kept, never a failure, nor one read while the
  CLI turned out to be signed in to another account. Answers live in memory
  alone, at most `@most` of them, the one asked for longest ago going first.
  A turn the CLI refused for what an answer said drops them (`forget/2`), and so
  does one whose program offers something else by now (`outdated/2`), which the
  owner's connections hear too.

  `opts` takes `:agent_facts` (this process), `:account_check`, `:inspect_agent`
  (`Provider.inspect_agent/2`) and `:profile_mark` (`Host.mark/2` of the program asked).
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Vendors

  @fresh_s 600
  # How old a list of commands may be when it is read. An app that is told of another one reads
  # it again, which must not ask the CLI once more.
  @listed_s 60
  @most 32

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  What the CLI of `t` says of itself in its folder: the kept answer, or a new
  one. `t` carries the account it is signed in to and the version found with it
  (`:account_id`, `:cli_version`), and the digest of its project's settings
  (`:fingerprint`). Where its program offered that account something as it opened
  a session, `t` has that too (`:offered`, `Coding.Executor.ProgramOffers`). The
  CLI is asked about the folder alone, so no session's own state is ever kept
  with the answer.
  """
  @spec current(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def current(s, t, vendor_opts) when is_map(s) and is_map(t) and is_list(vendor_opts),
    do: read(s, t, vendor_opts, :menus)

  @doc "The same for a view of the commands it lists, which are asked for again behind it."
  @spec listed(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def listed(s, t, vendor_opts) when is_map(s) and is_map(t) and is_list(vendor_opts),
    do: read(s, t, vendor_opts, :list)

  # `view` is what the answer is read for, which says when it is too old (`fresh?/3`).
  defp read(%{opts: opts} = s, %{agent: _} = t, vendor_opts, view) when is_list(opts) do
    key = key(s, t, vendor_opts)
    inspect_agent = Keyword.get(opts, :inspect_agent, &Provider.inspect_agent/2)
    task = t |> Map.take([:agent, :folder_id, :root, :cwd, :cli_version]) |> Map.merge(offered(t))

    # A view goes by an account that is checked behind it (`AccountCheck.shown/4`),
    # so whether the CLI answered for that one is known only after it answered.
    read = fn ->
      result = inspect_agent.(task, vendor_opts)
      {result, AccountCheck.holds?(key.whose, key.account, opts)}
    end

    GenServer.call(server(opts), {:current, key, read, opts[:registry], view}, :infinity)
  end

  @doc "Drops every answer of `{home, owner, agent}`: the CLI no longer runs what one of them offered."
  @spec forget({String.t(), String.t(), String.t()}, keyword()) :: :ok
  def forget({home, owner, agent} = whose, opts)
      when is_binary(home) and is_binary(owner) and is_binary(agent) and is_list(opts),
      do: GenServer.cast(server(opts), {:forget, whose})

  @doc """
  Drops them too, where the program of `{home, owner, agent}` offers something else than they
  were made of. The owner's connections hear `coding_options` for each folder one was given in.
  """
  @spec outdated({String.t(), String.t(), String.t()}, keyword()) :: :ok
  def outdated({home, owner, agent} = whose, opts)
      when is_binary(home) and is_binary(owner) and is_binary(agent) and is_list(opts),
      do: GenServer.cast(server(opts), {:outdated, whose, opts[:registry]})

  @doc """
  The list kept of `agent` in the folder may be an old one: a session there said that its
  commands changed, or a message named one that is gone. It is given until it is read again,
  which the next to ask for the list brings about. The menus stand.
  """
  @spec relisted(map(), String.t(), String.t()) :: :ok
  def relisted(%{home: home, owner: owner, executor_id: id, opts: opts}, agent, folder)
      when is_binary(agent) and is_binary(folder) and is_list(opts) do
    subject = %{whose: {home, owner, agent}, executor_id: id, folder_id: folder}
    GenServer.cast(server(opts), {:relisted, subject})
  end

  defp server(opts), do: Keyword.get(opts, :agent_facts, __MODULE__)

  # Everything the CLI reads for its answer that shows a change here. The
  # profile's mark holds the program, the sign-in file and, for Claude Code,
  # the owner's settings.
  defp key(s, t, vendor_opts) do
    source = Watcher.source(%{vendor: t.agent}, vendor_opts)
    mark = Keyword.get(s.opts, :profile_mark, &Host.mark(&1, vendor_opts))
    files = Vendors.settings_files(t.agent, vendor_opts)

    %{
      whose: {s.home, s.owner, t.agent},
      executor_id: s.executor_id,
      folder_id: t.folder_id,
      folder: {t.root, t.cwd},
      profile: {source.dir, mark.(source)},
      version: t.cli_version,
      account: t.account_id,
      project: t.fingerprint,
      settings: for(file <- files, do: {file, VendorConfig.entry(file)})
    }
    |> Map.merge(offered(t))
  end

  # Only the answer of a harness that is offered something rests on it. Any other is found by
  # the key it always had.
  defp offered(%{offered: offer}) when is_list(offer), do: %{offered: offer}
  defp offered(_t), do: %{}

  @impl true
  def init(opts) do
    {:ok,
     %{
       kept: %{},
       reads: %{},
       asked: 0,
       now: Keyword.get(opts, :now, fn -> System.os_time(:second) end),
       task_supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)
     }}
  end

  @impl true
  def handle_call({:current, key, read, registry, view}, from, state) do
    case state.kept do
      %{^key => answer} ->
        state = %{state | asked: state.asked + 1}
        state = put_in(state.kept[key].asked, state.asked)

        state =
          if fresh?(answer, state.now.(), view),
            do: state,
            else: reading(state, key, read, registry)

        {:reply, {:ok, answer.facts}, state}

      _ ->
        {:noreply, state |> reading(key, read, registry) |> waiting(key, from)}
    end
  end

  @impl true
  def handle_cast({:forget, whose}, state), do: {:noreply, forgotten(state, whose)}

  def handle_cast({:outdated, whose, registry}, state) do
    asked = Map.keys(state.kept) ++ for({_ref, %{key: %{} = key}} <- state.reads, do: key)
    given = for %{whose: ^whose} = key <- asked, do: key

    given
    |> Enum.uniq_by(&{&1.executor_id, &1.folder_id})
    |> Enum.each(&announce(&1, :coding_options, registry))

    {:noreply, forgotten(state, whose)}
  end

  # A read under way may have begun before the change, so its list is an old one too.
  def handle_cast({:relisted, subject}, state) do
    of? = fn key -> is_map(key) and Map.take(key, Map.keys(subject)) == subject end

    kept =
      Map.new(state.kept, fn {key, answer} ->
        {key, %{answer | relisted: answer.relisted or of?.(key)}}
      end)

    reads =
      Map.new(state.reads, fn {ref, read} ->
        {ref, %{read | relisted: read.relisted or of?.(read.key)}}
      end)

    {:noreply, %{state | kept: kept, reads: reads}}
  end

  defp forgotten(state, whose) do
    kept = Map.reject(state.kept, fn {key, _} -> key.whose == whose end)

    reads =
      Map.new(state.reads, fn
        {ref, %{key: %{whose: ^whose}} = read} -> {ref, %{read | key: nil}}
        other -> other
      end)

    %{state | kept: kept, reads: reads}
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.reads, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, state) when is_map_key(state.reads, ref) do
    Logger.warning("Coding harness facts were not read, their reader stopped: #{word(reason)}")
    {:noreply, finished(state, ref, {{:error, :operation_failed}, false})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # What is kept has the owner's own commands in it, and the account, which are for no report of
  # a crash, and neither is the message that brings them.
  @impl true
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &%{&1 | kept: map_size(&1.kept), reads: map_size(&1.reads)})
    |> Map.replace_lazy(:message, &kind/1)
  end

  defp kind(message) when is_tuple(message), do: elem(message, 0)
  defp kind(message), do: message

  # A crash's own report names what it was; its terms may hold the CLI's output.
  defp word(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp word(_crash), do: "it crashed"

  # A clock set back leaves an answer from the future, which is no fresher.
  defp fresh?(%{read_at: at}, now, :menus), do: (now - at) in 0..@fresh_s
  defp fresh?(%{relisted: true}, _now, :list), do: false
  defp fresh?(%{read_at: at}, now, :list), do: (now - at) in 0..@listed_s

  # One read per key: whoever asks while one is under way waits for that one.
  defp reading(state, key, read, registry) do
    if Enum.any?(state.reads, fn {_, under_way} -> under_way.key == key end) do
      state
    else
      task = Task.Supervisor.async_nolink(state.task_supervisor, read)
      put_in(state.reads[task.ref], %{key: key, registry: registry, waiting: [], relisted: false})
    end
  end

  defp waiting(state, key, from) do
    {ref, read} = Enum.find(state.reads, fn {_, read} -> read.key == key end)
    put_in(state.reads[ref], %{read | waiting: [from | read.waiting]})
  end

  defp finished(state, ref, {result, keep?}) do
    {read, reads} = Map.pop(state.reads, ref)
    Enum.each(read.waiting, &GenServer.reply(&1, result))
    state = %{state | reads: reads}
    if keep?, do: settled(state, read, result), else: state
  end

  # Forgotten while it was read, so it may be what the CLI just refused.
  defp settled(state, %{key: nil}, _result), do: state
  defp settled(state, _read, {:error, _reason}), do: state

  # A CLI that gave its commands before and now says nothing of them failed to, and the list
  # there was stands.
  defp settled(state, %{key: key} = read, {:ok, said}) do
    facts = state.kept |> get_in([key, :facts]) |> listed_before() |> Map.merge(said)
    :ok = tell(state.kept[key], facts, read)
    asked = state.asked + 1
    answer = %{facts: facts, read_at: state.now.(), relisted: read.relisted, asked: asked}
    %{state | asked: asked, kept: state.kept |> Map.put(key, answer) |> bounded()}
  end

  defp listed_before(nil), do: %{}
  defp listed_before(facts), do: Map.take(facts, [:commands])

  # No choice rests on the commands, so each is told of by itself.
  defp tell(nil, _facts, _read), do: :ok

  defp tell(%{facts: given}, facts, %{key: key, registry: registry}) do
    {listed, chosen} = Map.split(facts, [:commands])
    {had, offered} = Map.split(given, [:commands])
    if offered != chosen, do: announce(key, :coding_options, registry)
    if had != listed, do: announce(key, :coding_commands, registry)
    :ok
  end

  defp announce(key, subject, registry) do
    {home, owner, agent} = key.whose
    scope = %{home: home, owner: owner, opts: if(registry, do: [registry: registry], else: [])}
    Activity.announce(scope, {subject, key.executor_id, agent, key.folder_id})
  end

  defp bounded(kept) when map_size(kept) <= @most, do: kept

  defp bounded(kept) do
    {oldest, _} = Enum.min_by(kept, fn {_, answer} -> answer.asked end)
    Map.delete(kept, oldest)
  end
end
