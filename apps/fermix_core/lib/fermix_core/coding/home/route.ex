defmodule FermixCore.Coding.Home.Route do
  @moduledoc """
  The home binds the exact computer announced over its authenticated link.
  A transport invocation is replaceable. The caller, executor, grant and
  request ID are fixed. A missing link never selects a different computer.
  """
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.AppHarnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Computers
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Computers.Outcome
  alias FermixCore.Computers.Registry
  alias FermixCore.Memory.Repo

  @enforce_keys [:actor]
  defstruct [:actor]

  @doc """
  Tell every Code connection that what it can run on may have changed: a
  computer that came or went, its name, its grant or its projects.
  """
  @spec changed(keyword()) :: :ok
  def changed(opts \\ []) when is_list(opts),
    do: Activity.signal(opts, :code_targets, :coding_targets)

  @spec targets(map()) :: {map(), list(), list()}
  def targets(%{local_id: local} = scope) do
    case computers(scope) do
      {:ok, all} ->
        chosen = Enum.group_by(all, &id/1)

        {routes, targets, other} =
          Enum.reduce(all, {%{}, [], []}, fn computer, acc ->
            offer(scope, computer, local, chosen[id(computer)], acc)
          end)

        reached = [local | Map.keys(routes)]
        {routes, targets, Enum.map(other, &unclaimed(&1, reached))}

      {:error, _} ->
        {%{}, [], [%{reason: :computers_unavailable}]}
    end
  end

  @doc """
  Whether the app of `scope` runs on the computer of `device`: the connection
  of a computer's own app has that computer's identity. A phone never does.
  """
  @spec this_computer?(map(), String.t()) :: boolean()
  def this_computer?(%{client: :desktop, device: device}, device), do: true

  def this_computer?(%{client: client}, device) when is_atom(client) and is_binary(device),
    do: false

  @doc "A target as this app is shown it: marked where it is the computer the app runs on."
  @spec shown(map(), map(), String.t()) :: map()
  def shown(target, scope, device) when is_map(target) do
    if this_computer?(scope, device), do: Map.put(target, :this_computer, true), else: target
  end

  defp computers(scope), do: Keyword.get(scope.opts, :computers, &reachable/0).()

  # The link lists a session until its peer is gone, which is after the
  # registry let it go and said so.
  defp reachable do
    live = Registry.live()

    with {:ok, all} <- Computers.fetch(live: live) do
      {:ok, Enum.map(all, &%{&1 | connected: &1.connected and is_map_key(live, &1.device_id)})}
    end
  end

  defp id(computer) do
    case advertised(computer) do
      {:ok, t} -> t.executor_id
      _ -> nil
    end
  end

  defp advertised(%{standing: :settings_only}), do: {:error, :update_required}

  # An authenticated session starts with no offers. A refused payload
  # also clears them. Never reuse the previous session's permission.
  defp advertised(%{connected: true, offers: []}), do: {:error, :executor_unavailable}

  defp advertised(computer) do
    case Enum.find(computer.offers, &(&1.id == "coding")) do
      %{state: :on, detail: info} = offer -> parse(info, Map.get(offer, :agents, []))
      %{state: :off} -> {:error, :link_denied}
      %{state: :unavailable} -> {:error, :executor_unavailable}
      nil -> {:error, :unsupported}
    end
  end

  defp parse(detail, agents) do
    case Link.parse(detail, agents) do
      {:ok, _} = ok -> ok
      :invalid -> {:error, :unsupported}
    end
  end

  defp offer(scope, c, local, matching, {routes, targets, other}) do
    with {:ok, t} <- advertised(c),
         true <- t.executor_id != local and length(matching) == 1,
         target = bind(scope, c, t),
         {:ok, accepted} <- Repo.coding({:device, target}, server: scope.repo),
         {:ok, rev} <- Repo.coding({:projects, {:rev, target}}, server: scope.repo) do
      facts = %{online: c.connected, name: c.name, continued: accepted, projects_rev: rev}
      view = t |> Map.merge(facts) |> AppHarnesses.target(target) |> shown(scope, c.device_id)
      # The last part changes with the link itself, so a computer that went
      # and came back between two looks still reads as changed (`held/1`).
      route = {c.device_id, t.binding_revision, if(c.connected, do: Map.get(c, :since))}
      {Map.put(routes, t.executor_id, route), [view | targets], other}
    else
      error ->
        reason =
          case error do
            {:error, kind} when is_atom(kind) -> kind
            _ -> :ambiguous_binding
          end

        {routes, targets, [unreached(c, reason) | other]}
    end
  end

  # An app holds a computer by its executor, which its last offer of Code said.
  defp unreached(%{executor_id: id} = c, reason) when is_binary(id),
    do: %{name: c.name, online: c.connected, reason: reason, executor_id: id}

  defp unreached(c, reason), do: %{name: c.name, online: c.connected, reason: reason}

  # An executor `targets` names is reached. An entry that says the same one is
  # an older pairing of that computer or a false claim, and is told by its name.
  defp unclaimed(%{executor_id: id} = entry, reached),
    do: if(id in reached, do: Map.delete(entry, :executor_id), else: entry)

  defp unclaimed(entry, _reached), do: entry

  @doc """
  What an app that may use the computer of `route` holds: that computer as it is bound
  now, whichever link it is on.
  """
  @spec held({String.t(), pos_integer(), term()}) :: {String.t(), pos_integer()}
  def held({device, binding, _since}), do: {device, binding}

  @spec select(map(), String.t(), :executor | :home) :: {:ok, map()} | {:error, term()}
  def select(scope, id, authority \\ :executor)
  def select(%{local_id: id} = scope, id, _), do: {:ok, scope}

  def select(%{routes: routes} = scope, id, authority)
      when is_binary(id) and authority in [:executor, :home] do
    with {:ok, {device, rev, _since}} <- Map.fetch(routes, id),
         {:ok, peers} <- computers(scope),
         {:ok, peer} <- resolve(peers, id, device, authority),
         {:ok, %{binding_revision: ^rev, executor_id: ^id} = t} <- advertised(peer) do
      {:ok, bind(scope, peer, t)}
    else
      :error -> {:error, unrouted(scope, id)}
      {:ok, _} -> {:error, :stale_binding}
      {:error, reason} -> {:error, reason}
    end
  end

  # An app can ask a computer it holds while that one has no route, between a
  # reconnect and its first offer for one: it is told why, as `unavailable` does.
  defp unrouted(scope, id) do
    with {:ok, all} <- computers(scope),
         [] <- Enum.filter(all, &(&1.executor_id == id)) do
      unnamed(scope, all)
    else
      {:error, _reason} -> :executor_unavailable
      named -> away(named)
    end
  end

  # Another computer's only when each one's executor is known. The home learns a
  # linked one's from its first offer of Code, and its own from its own store.
  defp unnamed(%{local_id: local}, all) do
    if is_nil(local) or Enum.any?(all, &is_nil(&1.executor_id)),
      do: :executor_unavailable,
      else: :wrong_executor
  end

  # Offered since this connection last looked, or by two computers, it has no
  # one reason to give, and that passes.
  defp away(named) do
    case named |> Enum.map(&advertised/1) |> Enum.uniq() do
      [{:error, reason}] -> reason
      _ -> :executor_unavailable
    end
  end

  defp resolve(peers, id, device, authority) do
    case Enum.filter(peers, &(&1.device_id == device or id(&1) == id)) do
      [%{device_id: ^device, connected: false}] when authority == :executor ->
        {:error, :executor_offline}

      [%{device_id: ^device} = peer] ->
        {:ok, peer}

      [] ->
        {:error, :executor_offline}

      _ ->
        {:error, :stale_binding}
    end
  end

  defp bind(scope, peer, t) do
    grant =
      Protocol.digest(%{owner: scope.actor, peer: peer.device_id, revision: t.binding_revision})

    Map.merge(scope, %{
      peer: peer,
      generation: grant,
      executor_id: t.executor_id,
      binding_revision: t.binding_revision
    })
  end

  @doc """
  Run `req` on the scope's computer. Its answer has the wire shape on
  either route: a linked computer's arrives as decoded JSON, and this
  computer's own takes that shape here, so a reader on the home reads one
  shape whichever computer answered.
  """
  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(%{peer: peer} = s, req) when is_map(req) do
    args = %{
      "home" => s.home,
      "actor" => s.actor,
      "stream" => s.stream,
      "device" => s.device,
      "peer_id" => peer.device_id,
      "client" => Atom.to_string(s.client),
      "project_grant" => s[:project_grant],
      "request" => req
    }

    offers = Map.get(peer, :offers, [])
    args = args |> Map.merge(knows(offers)) |> Map.merge(words(s, offers))
    op = Coding.operation(req["type"])

    opts =
      s.opts
      |> Keyword.get(:call_opts, [])
      |> Keyword.merge(epoch: s.epoch, deadline_ms: Coding.deadline_ms(op, args))

    call = Keyword.get(s.opts, :invoke, &Computers.call/6)
    outcome = call.(peer, Coding, op, args, %__MODULE__{actor: s.actor}, opts)
    result(outcome, peer.device_id, op)
  end

  def call(scope, req) when is_map(scope) and is_map(req) do
    with {:ok, view} <- Coding.local(scope, req), do: {:ok, Protocol.wire(view)}
  end

  # A computer that offers a harness beside the first two is told which ones this home
  # knows (`Executor.Link`). Any other is not: an older one refuses a request with a word
  # it does not know.
  defp knows(offers) do
    if Enum.any?(offers, &match?(%{id: "coding", agents: [_ | _]}, &1)),
      do: %{"knows" => Enum.map(Harnesses.all(), & &1.name())},
      else: %{}
  end

  # Nor is one told of a word that the app said, unless it says it takes that.
  defp words(s, offers) do
    case Enum.find(offers, &match?(%{id: "coding"}, &1)) do
      nil -> %{}
      offer -> AppWords.repeated(s, offer)
    end
  end

  defp result({:error, %Outcome{computer: other}}, device, _)
       when not is_nil(other) and other != device,
       do: {:error, :executor_unavailable}

  defp result({:error, %Outcome{status: :timed_out}}, _, op) do
    if Coding.effect?(op), do: {:error, :outcome_unknown}, else: {:error, :executor_timeout}
  end

  defp result({:error, %Outcome{refusal: :busy}}, _, _), do: {:error, :executor_busy}
  defp result({:error, %Outcome{refusal: :off}}, _, _), do: {:error, :link_denied}
  defp result({:error, %Outcome{status: :unknown}}, _, _), do: {:error, :outcome_unknown}
  defp result({:error, %Outcome{refusal: :stale_epoch}}, _, _), do: {:error, :stale_epoch}

  defp result({:ok, %Outcome{computer: device, result: %{"result" => view}}}, device, _)
       when is_map(view), do: {:ok, view}

  defp result(
         {:ok,
          %Outcome{computer: device, result: %{"error" => "stale_revision", "revision" => rev}}},
         device,
         _
       )
       when is_integer(rev), do: {:error, {:stale_revision, rev}}

  # About one of the folders a session works in beside its own, which the apps are told of.
  defp result(
         {:ok, %Outcome{computer: device, result: %{"error" => code, "folder_id" => folder}}},
         device,
         _
       )
       when is_binary(code) and byte_size(code) <= 64 and is_binary(folder) and
              byte_size(folder) <= 128,
       do: {:error, {:extra_folder, {:linked, code}, folder}}

  defp result({:ok, %Outcome{computer: device, result: %{"error" => code} = refused}}, device, _)
       when is_binary(code) and byte_size(code) <= 64,
       do: {:error, Protocol.linked(code, refused["message"])}

  defp result(_, _, _), do: {:error, :executor_unavailable}
end
