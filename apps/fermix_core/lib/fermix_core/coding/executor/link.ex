defmodule FermixCore.Coding.Executor.Link do
  @moduledoc """
  The computer side of an M97 Code link. The offer fits the existing
  64-byte detail field. Its two digits are passive installation hints.
  Only a native check on this computer can make an account ready.
  """
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Protocol
  alias FermixCore.Computers.Switches
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Setup.ConfigStore

  @doc "Restore observations only for the same authenticated and locally permitted home."
  @spec eligible?(map(), GenServer.server()) :: boolean()
  def eligible?(%{home: home}, store) when is_binary(home) do
    with {:ok, [[identity, epoch, _rev, ^home]]} <-
           MachineStore.operation({:binding, :current}, server: store),
         true <- permitted?(Switches.current(), []),
         {:ok, %{epoch: ^epoch}, ^identity} <- peer(ConfigStore.fermix_home()) do
      true
    else
      _ -> false
    end
  end

  @spec detail(Path.t(), keyword(), keyword()) :: String.t() | nil
  def detail(home, switches, opts) when is_binary(home) and is_list(switches) and is_list(opts) do
    store = Keyword.get(opts, :store, MachineStore)

    with true <- permitted?(switches, opts),
         {:ok, link, peer} <- peer(home),
         {:ok, :open} <- MachineStore.operation(:activate_store, server: store),
         {:ok, id} <- MachineStore.operation(:executor_id, server: store),
         {:ok, rev} <-
           MachineStore.operation({:binding, {:offer, peer, link.epoch}}, server: store) do
      "#{Protocol.version()}.#{id}.#{rev}.#{flags(opts)}"
    else
      _ -> nil
    end
  end

  defp flags(opts) do
    passive = Keyword.get(opts, :passive, &Host.passive/2)

    for v <- ~w(codex claude), into: "" do
      case passive.(v, Keyword.get(opts, :vendor_opts, [])) do
        %{state: :missing} -> "0"
        %{state: :login_found} -> "2"
        _ -> "1"
      end
    end
  end

  @doc "What a computer of this Code version offers; any other version is `:invalid`."
  @spec parse(term()) :: {:ok, map()} | :invalid
  def parse(data) when is_binary(data) do
    case Regex.run(
           ~r/\A#{Protocol.version()}\.(ex_[a-f0-9]{32})\.([1-9][0-9]{0,14})\.([012])([012])\z/,
           data
         ) do
      [_, id, rev, a, b] ->
        {:ok,
         %{
           executor_id: id,
           binding_revision: String.to_integer(rev),
           agents: [hint("codex", a), hint("claude", b)]
         }}

      _ ->
        :invalid
    end
  end

  def parse(_), do: :invalid

  defp hint(vendor, code) do
    state = Map.fetch!(%{"0" => :missing, "1" => :unverified, "2" => :login_found}, code)
    %{vendor: vendor, state: state, ready: false}
  end

  @spec authorize(map(), map()) :: {:ok, map()} | {:error, term()}
  def authorize(
        %{"request" => req, "home" => home} = args,
        %{home: root, epoch: epoch, coding: opts} = ctx
      ) do
    from = %{
      home: home,
      epoch: epoch,
      executor_id: req["executor_id"],
      binding_revision: req["binding_revision"],
      actor: args["actor"],
      device: args["device"],
      client: if(args["client"] == "phone", do: :phone, else: :desktop)
    }

    link = %{root: root, opts: opts, switches: ctx.live_switches}
    asked = %{peer: {:asks, args["peer_id"]}, first: req["type"] == "coding_continue"}

    with {:ok, scope} <- bound(from, link, asked) do
      {:ok, Map.merge(scope, %{stream: args["stream"], project_grant: args["project_grant"]})}
    end
  end

  @doc """
  The scope of an access a home had over this computer's link, checked as each
  of its requests is, with no request to answer: for what that home's device
  left to be done here (`Executor.Grant`).
  """
  @spec resume(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def resume(%{home: home, epoch: _, executor_id: _, binding_revision: _} = from, opts)
      when is_binary(home) and is_list(opts) do
    link = %{
      root: Keyword.get_lazy(opts, :link_home, &ConfigStore.fermix_home/0),
      opts: opts,
      switches: Keyword.get(opts, :switches, &Switches.current/0)
    }

    with {:ok, scope} <- bound(from, link, %{peer: :none_asks, first: false}),
         do: {:ok, Map.merge(scope, %{stream: Protocol.id(), project_grant: nil})}
  end

  # The access `from` over the link as it stands now. A request must name the
  # computer it is for; without one the store's record of the link is all that
  # says the access was given over it.
  defp bound(from, %{root: root, opts: opts, switches: switches}, asked) do
    store = Keyword.get(opts, :store, MachineStore)
    %{home: home, epoch: epoch, binding_revision: rev} = from

    with true <- permitted?(switches.(), opts),
         {:ok, %{epoch: ^epoch, device_id: device}, peer} <- peer(root),
         true <- for?(asked.peer, device),
         {:ok, id} <- MachineStore.operation(:executor_id, server: store),
         true <- id == from.executor_id,
         grant = {:verify, peer, epoch, rev, home, asked.first},
         {:ok, :current} <- MachineStore.operation({:binding, grant}, server: store) do
      check = fn ->
        permitted?(switches.(), opts) and
          MachineStore.operation({:binding, {:verify, peer, epoch, rev, home, false}},
            server: store
          ) == {:ok, :current}
      end

      scope = Map.take(from, ~w(home actor device client binding_revision epoch)a)
      here = %{store: store, opts: opts, owner: "main", executor_id: id, authorized?: check}
      {:ok, Map.merge(scope, here)}
    else
      {:ok, _, _} -> {:error, :stale_epoch}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :link_denied}
    end
  end

  defp for?({:asks, id}, device), do: id == device
  defp for?(:none_asks, _device), do: true

  @spec permitted?(keyword(), keyword()) :: boolean()
  def permitted?(switches, opts) when is_list(switches) and is_list(opts) do
    Switches.on?(switches, :coding) and Protocol.available?(opts)
  end

  defp peer(home) do
    with {:ok, link} <- DesktopLink.read(home), false <- Map.get(link, :revoked, false) do
      {:ok, link, Protocol.digest(%{peer: link.device_id, primary: link.primary.gateway_pk})}
    else
      _ -> {:error, :link_denied}
    end
  end
end
