defmodule FermixCore.Coding.Executor.AccountCheck do
  @moduledoc """
  The one owner of what Codex last answered about its sign-in. Codex asks
  OpenAI over the network for that answer, which can take many seconds, so
  an options read or a Send takes the last ready answer for as long as the
  sign-in file and the program it came from are unchanged (`Host.mark/1`).
  Only a ready answer is kept, in memory, by home, owner, vendor and
  profile; a failure never is, and one that says the CLI is not signed in
  or not usable drops the kept answer. Codex may keep its sign-in in the
  system keyring instead of a file: no mark shows a change there, so
  nothing is kept then. Claude Code answers from this computer and is
  always asked.

  `opts` takes `:account_check` (this process), `:check` (`Host.check/2`)
  and `:profile_mark` (`Host.mark/1`).
  """
  use GenServer

  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Watcher

  # States of a check that could not finish: they prove nothing about the
  # sign-in, so the kept answer stands.
  @unfinished ~w(unverified worker_unavailable)a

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
    case kept(key, mark(key, vendor_opts, opts), opts) do
      {:ok, found} -> {:kept, found}
      :none -> {:asked, ask(key, vendor_opts, opts)}
    end
  end

  @doc """
  Asks the CLI of `key`, whatever is kept. The mark is taken before the
  check, so a sign-in that changes meanwhile never reads as this answer's.
  """
  @spec ask(key(), keyword(), keyword()) :: map()
  def ask({_home, _owner, vendor} = key, vendor_opts, opts)
      when is_key(key) and is_list(vendor_opts) do
    check = Keyword.get(opts, :check, &Host.check/2)
    mark = mark(key, vendor_opts, opts)
    found = check.(vendor, vendor_opts)
    if mark, do: :ok = GenServer.call(server(opts), {:checked, key, mark, found})
    found
  end

  @doc "Drops the kept answer of `key`: a turn found the CLI not signed in."
  @spec forget(key(), keyword()) :: :ok
  def forget(key, opts) when is_key(key) and is_list(opts),
    do: GenServer.cast(server(opts), {:forget, key})

  defp server(opts), do: Keyword.get(opts, :account_check, __MODULE__)

  defp kept(_key, nil, _opts), do: :none
  defp kept(key, mark, opts), do: GenServer.call(server(opts), {:kept, key, mark})

  # The profile and its mark, nil where no file holds the sign-in.
  defp mark({_home, _owner, "claude"}, _vendor_opts, _opts), do: nil

  defp mark({_home, _owner, "codex"}, vendor_opts, opts) do
    source = Watcher.source(%{vendor: "codex"}, vendor_opts)

    case Keyword.get(opts, :profile_mark, &Host.mark/1).(source) do
      {_program, sign_in, _profile} = mark when is_tuple(sign_in) -> {source.dir, mark}
      _no_sign_in_file -> nil
    end
  end

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_call({:kept, key, mark}, _from, kept) do
    case kept do
      %{^key => {^mark, found}} -> {:reply, {:ok, found}, kept}
      _ -> {:reply, :none, kept}
    end
  end

  def handle_call({:checked, key, mark, found}, _from, kept),
    do: {:reply, :ok, taken(kept, key, mark, found)}

  @impl true
  def handle_cast({:forget, key}, kept), do: {:noreply, Map.delete(kept, key)}

  defp taken(kept, key, mark, %{ready: true} = found), do: Map.put(kept, key, {mark, found})
  defp taken(kept, _key, _mark, %{state: state}) when state in @unfinished, do: kept
  defp taken(kept, key, _mark, _not_signed_in), do: Map.delete(kept, key)
end
