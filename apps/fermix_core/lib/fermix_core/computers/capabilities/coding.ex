defmodule FermixCore.Computers.Capabilities.Coding do
  @moduledoc """
  Transport for the interactive Code scope. The invocation returns a bounded
  result or a receipt. Its lifetime never owns an executing provider.
  """
  @behaviour FermixCore.Computers.Capability
  alias FermixCore.Coding.BriefLink
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Link
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Sync

  @fields ~w(home actor client device peer_id project_grant request)
  @labels %{
    "read" => "read Code sessions",
    "change" => "update a Code session",
    "start" => "start a coding turn",
    "status" => "check a coding turn",
    "answer" => "answer a coding request",
    "cancel" => "stop a coding turn",
    "watch" => "follow Code activity"
  }
  @impl true
  def id, do: :coding
  @impl true
  def offer, do: :coding
  @impl true
  def label, do: "coding agents"
  @impl true
  def ops, do: Map.keys(@labels)
  @impl true
  def op_label(op) when is_map_key(@labels, op), do: Map.fetch!(@labels, op)
  @impl true
  def effect?(op) when is_map_key(@labels, op), do: op not in ~w(read status watch)
  @impl true
  def long_lived?(op) when is_map_key(@labels, op), do: false
  @impl true
  def bounds(op) when is_map_key(@labels, op), do: %{result_bytes: 262_144, part_bytes: 0}
  @impl true
  def target(_op, _args), do: "Code"
  @impl true
  def recorded?(op, _args), do: effect?(op)

  @spec operation(String.t()) :: String.t()
  def operation("coding_turn"), do: "start"
  def operation("coding_status"), do: "status"
  def operation("coding_cancel"), do: "cancel"
  def operation("coding_answer"), do: "answer"
  def operation("coding_brief_sync"), do: "watch"
  def operation("coding_watch"), do: "watch"

  def operation(type)
      when type in ~w(coding_open coding_close coding_rule_preview coding_history coding_children coding_changes coding_list coding_live coding_folders),
      do: "read"

  def operation("coding_" <> _), do: "change"

  @impl true
  def validate(op, %{"request" => %{"type" => type} = req} = args) when is_binary(type) do
    if map_size(args) == length(@fields) and valid?(args) and valid_operation?(op, req) and
         operation(type) == op, do: :ok, else: invalid()
  end

  def validate(_op, _args), do: invalid()

  defp valid_operation?("watch", %{"type" => "coding_brief_sync"} = req),
    do: BriefLink.valid?(req)

  defp valid_operation?("watch", req), do: Sync.valid?(req)
  defp valid_operation?(_, req), do: Protocol.validate(req) == :ok

  defp dispatch(s, %{"type" => "coding_brief_sync"} = req), do: BriefLink.execute(s, req)
  defp dispatch(s, %{"type" => "coding_watch"} = req), do: Sync.watch(s, req)
  defp dispatch(s, req), do: Executor.call(s, req)

  defp valid?(args) do
    args["client"] in ~w(phone desktop) and
      Enum.all?(~w(home actor device peer_id), fn k ->
        is_binary(args[k]) and byte_size(args[k]) in 1..128
      end)
  end

  defp invalid, do: {:error, "This Code request is invalid."}

  @impl true
  def admit(_op, _args, %{origin: :code, turn: nil}), do: :ok
  def admit(_op, _args, _ctx), do: {:refused, :off, "Only a paired owner can use Code."}

  @spec local(map(), map()) :: {:ok, map()} | {:error, term()}
  def local(%{authorized?: check} = scope, request)
      when is_function(check, 0) and is_map(request) do
    if check.(), do: dispatch(scope, request), else: {:error, :not_authorized}
  end

  @impl true
  def run(op, args, nil, %{origin: :code, turn: nil} = ctx) do
    with :ok <- validate(op, args),
         {:ok, scope} <- Link.authorize(args, ctx),
         {:ok, result} <- local(scope, args["request"]),
         true <- scope.authorized?.() do
      {:ok, %{"result" => result}, nil}
    else
      {:error, {:stale_revision, rev}} ->
        {:ok, %{"error" => "stale_revision", "revision" => rev}, nil}

      {:error, {:workspace_locked, _}} ->
        {:ok, %{"error" => "workspace_locked"}, nil}

      {:error, reason} when is_atom(reason) ->
        {:ok, %{"error" => Atom.to_string(reason)}, nil}

      _ ->
        {:refused, :off, "Code access could not be verified."}
    end
  end

  def run(_, _, _, _), do: {:refused, :off, "This computer does not allow that Code request."}
end
