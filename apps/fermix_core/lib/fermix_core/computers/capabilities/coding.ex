defmodule FermixCore.Computers.Capabilities.Coding do
  @moduledoc """
  Transport for the interactive Code scope. The invocation returns a bounded
  result or a receipt. Its lifetime never owns an executing provider.
  """
  @behaviour FermixCore.Computers.Capability
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Rename
  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Protocol

  @fields ~w(home actor stream client device peer_id project_grant request)
  @most_known 32
  # The requests that may ask the coding CLI for its account and settings, or of a session.
  @asking Protocol.subset!(
            ~w(coding_continue coding_check coding_refresh coding_options coding_commands
               coding_rewind coding_goal coding_permission coding_turn)
          )
  # What a page of the inbox calls its sessions is asked while an app waits
  # for that page, so a computer that is slow to say goes without.
  @names_ms 2_000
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
  def label, do: "coding harnesses"
  @impl true
  def ops, do: Map.keys(@labels)
  @impl true
  def op_label(op) when is_map_key(@labels, op), do: Map.fetch!(@labels, op)
  @impl true
  def effect?(op) when is_map_key(@labels, op), do: op not in ~w(read status watch)
  @impl true
  def long_lived?(op) when is_map_key(@labels, op), do: false
  @impl true
  def bounds(op) when is_map_key(@labels, op),
    do: %{result_bytes: Protocol.line_bytes(), part_bytes: 0}

  @impl true
  def target(_op, _args), do: "Code"
  @impl true
  def recorded?(op, _args), do: effect?(op)

  # A linked computer stops a request at its deadline. A rename runs the
  # coding CLI there, so its deadline covers that run (`Executor.Rename`), and
  # one that may ask the CLI for its account covers that (`Executor.Options`).
  # The names of an inbox page have a short one; every other request keeps the
  # one a request gets unless named (`Computers.Invocation`).
  @impl true
  def deadline_ms("change", %{"request" => %{"type" => "coding_update", "title" => _}}),
    do: Rename.deadline_ms()

  def deadline_ms(_op, %{"request" => %{"type" => type}}) when type in @asking,
    do: Options.deadline_ms()

  def deadline_ms("watch", %{"request" => %{"names" => _}}), do: @names_ms
  def deadline_ms(op, _args) when is_map_key(@labels, op), do: 30_000

  @spec operation(String.t()) :: String.t()
  def operation("coding_turn"), do: "start"
  def operation("coding_status"), do: "status"
  def operation("coding_cancel"), do: "cancel"
  def operation("coding_answer"), do: "answer"
  def operation("coding_watch"), do: "watch"

  def operation("coding_" <> _ = type), do: if(Protocol.read?(type), do: "read", else: "change")

  @impl true
  def validate(op, %{"request" => %{"type" => type} = req} = args) when is_binary(type) do
    {words, sent} = args |> Map.delete("knows") |> Map.split(AppWords.names())

    if map_size(sent) == length(@fields) and valid?(sent) and knows?(args["knows"]) and
         Enum.all?(words, &(elem(&1, 1) in [nil, 1])) and valid_operation?(op, req) and
         operation(type) == op,
       do: :ok,
       else: invalid()
  end

  def validate(_op, _args), do: invalid()

  defp valid_operation?("watch", req), do: Sync.valid?(req)
  defp valid_operation?(_, req), do: Protocol.validate(req) == :ok

  defp dispatch(s, %{"type" => "coding_watch"} = req), do: Sync.watch(s, req)
  defp dispatch(s, req), do: Executor.call(s, req)

  defp valid?(args) do
    args["client"] in ~w(phone desktop) and
      Enum.all?(~w(home actor stream device peer_id), fn k ->
        is_binary(args[k]) and byte_size(args[k]) in 1..128
      end)
  end

  # The harnesses its home knows, which one that knows the first two alone leaves out.
  defp knows?(nil), do: true

  defp knows?(names),
    do:
      is_list(names) and length(names) in 1..@most_known and
        Enum.all?(names, &(is_binary(&1) and byte_size(&1) in 1..32))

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

      # What its home says of it turns on the harness, so it goes along (`Protocol.linked/2`).
      {:error, {word, said}} when word in [:held_elsewhere, :hold_unknown] ->
        {:ok, %{"error" => Atom.to_string(word), "message" => said}, nil}

      {:error, {:extra_folder, _reason, folder} = refusal} ->
        {:ok, %{"error" => Protocol.error(nil, refusal).code, "folder_id" => folder}, nil}

      {:error, reason} ->
        {:ok, %{"error" => Protocol.error(nil, reason).code}, nil}

      _ ->
        {:refused, :off, "Code access could not be verified."}
    end
  end

  def run(_, _, _, _), do: {:refused, :off, "This computer does not allow that Code request."}
end
