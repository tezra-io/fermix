defmodule FermixCore.Coding.Executor.AccountCheck do
  @moduledoc """
  The one owner of what the CLIs last answered about themselves: Codex's
  sign-in, and each program's version.

  Codex asks OpenAI over the network for its sign-in, which can take many
  seconds, so an options read or a Send takes the last ready answer for as
  long as the sign-in file and the program it came from are unchanged
  (`Host.mark/2`). Only a ready answer is kept, in memory, by home, owner,
  vendor and profile; a failure never is, and one that says the CLI is not
  signed in or not usable drops the kept answer. Codex may keep its sign-in
  in the system keyring instead of a file: no mark shows a change there, so
  nothing is kept then. Claude Code answers from this computer and is
  always asked.

  A version stands for as long as the program is unchanged, so a check that
  has to ask for the account asks only for that. An explicit check (`ask/3`)
  asks for both: a launcher that starts a newer program is itself unchanged.

  `opts` takes `:account_check` (this process), `:check` (`Host.check/2`)
  and `:profile_mark` (`Host.mark/2` of the program asked).
  """
  use GenServer

  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Watcher

  # States of a check that could not finish: they prove nothing about the
  # sign-in, so the kept answer stands.
  @unfinished ~w(unverified worker_unavailable)a
  # Nothing of the CLI can be kept: there is no program to know again.
  @none %{program: nil, sign_in: nil}

  @typedoc "The home, the owner and the vendor, as the Index names a source."
  @type key :: {String.t(), String.t(), String.t()}

  defguardp is_key(key)
            when is_tuple(key) and tuple_size(key) == 3 and elem(key, 2) in ["codex", "claude"]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  The account the CLI of `key` is signed in to: the kept answer while its
  mark is unchanged, else a new check.
  """
  @spec current(key(), keyword(), keyword()) :: {:kept, map()} | {:asked, map()}
  def current(key, vendor_opts, opts) when is_key(key) and is_list(vendor_opts) do
    marks = marks(key, vendor_opts, opts)

    case kept(key, marks, opts) do
      {:ok, found} -> {:kept, found}
      {:ask, nil} -> {:asked, check(key, marks, vendor_opts, opts)}
      {:ask, known} -> {:asked, check(key, marks, [version: known] ++ vendor_opts, opts)}
    end
  end

  @doc """
  Asks the CLI of `key`, whatever is kept. The marks are taken before the
  check, so a sign-in or a program that changes meanwhile never reads as
  this answer's.
  """
  @spec ask(key(), keyword(), keyword()) :: map()
  def ask(key, vendor_opts, opts) when is_key(key) and is_list(vendor_opts),
    do: check(key, marks(key, vendor_opts, opts), vendor_opts, opts)

  defp check({_home, _owner, vendor} = key, marks, vendor_opts, opts) do
    found = Keyword.get(opts, :check, &Host.check/2).(vendor, vendor_opts)
    if marks != @none, do: :ok = GenServer.call(server(opts), {:checked, key, marks, found})
    found
  end

  @doc "Drops the kept answer of `key`: a turn found the CLI not signed in."
  @spec forget(key(), keyword()) :: :ok
  def forget(key, opts) when is_key(key) and is_list(opts),
    do: GenServer.cast(server(opts), {:forget, key})

  defp server(opts), do: Keyword.get(opts, :account_check, __MODULE__)

  defp kept(_key, @none, _opts), do: {:ask, nil}
  defp kept(key, marks, opts), do: GenServer.call(server(opts), {:kept, key, marks})

  # What shows a change of the program, and of the sign-in with its profile:
  # nil for a program that is not there and a sign-in no file holds.
  defp marks({_home, _owner, vendor}, vendor_opts, opts) do
    source = Watcher.source(%{vendor: vendor}, vendor_opts)

    case Keyword.get(opts, :profile_mark, &Host.mark(&1, vendor_opts)).(source) do
      {program, sign_in, _profile} = mark when is_tuple(program) ->
        in_file? = vendor == "codex" and is_tuple(sign_in)
        %{program: program, sign_in: if(in_file?, do: {source.dir, mark})}

      _no_program ->
        @none
    end
  end

  @impl true
  def init(_opts), do: {:ok, %{found: %{}, versions: %{}}}

  @impl true
  def handle_call({:kept, key, %{program: program, sign_in: mark}}, _from, state) do
    case state do
      %{found: %{^key => {^mark, found}}} -> {:reply, {:ok, found}, state}
      %{versions: %{^key => {^program, version}}} -> {:reply, {:ask, version}, state}
      _ -> {:reply, {:ask, nil}, state}
    end
  end

  def handle_call({:checked, key, marks, found}, _from, state) do
    versions = versioned(state.versions, key, marks.program, found)
    {:reply, :ok, %{found: taken(state.found, key, marks.sign_in, found), versions: versions}}
  end

  @impl true
  def handle_cast({:forget, key}, state),
    do: {:noreply, %{state | found: Map.delete(state.found, key)}}

  defp versioned(versions, key, program, %{version: version}) when is_binary(version),
    do: Map.put(versions, key, {program, version})

  defp versioned(versions, _key, _program, _unanswered), do: versions

  defp taken(kept, _key, nil, _found), do: kept
  defp taken(kept, key, mark, %{ready: true} = found), do: Map.put(kept, key, {mark, found})
  defp taken(kept, _key, _mark, %{state: state}) when state in @unfinished, do: kept
  defp taken(kept, key, _mark, _not_signed_in), do: Map.delete(kept, key)
end
