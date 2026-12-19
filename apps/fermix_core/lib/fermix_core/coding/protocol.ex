defmodule FermixCore.Coding.Protocol do
  @moduledoc """
  The first-party Code scope shared by phone, desktop and linked computers.
  The authenticated channel supplies identity and role. A request describes
  only what the owner asked to do on one advertised execution computer.

  The Code version is negotiated separately. Neither an old companion hello
  nor the mobile hello-less paths (join, enrollment, move) opt into Code.
  """

  alias FermixCore.Companion.Protocol, as: Companion
  alias FermixCore.Harness.Config

  @version 1
  @attaching ~w(start build continue fork)
  @id ~r/\A[A-Za-z0-9_-][A-Za-z0-9_.:-]{0,127}\z/
  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
  @external_resource @schema
  @contract @schema |> File.read!() |> Jason.decode!()
  @commands @contract
            |> Map.fetch!("oneOf")
            |> Map.new(fn %{"properties" => fields, "required" => required} ->
              key = {fields["type"]["const"], get_in(fields, ["intent", "const"])}
              {key, {required, Map.keys(fields) -- required}}
            end)

  # Most reads are identified by the absence of a mutation revision in
  # the contract. Probes, consumed login results and uploads also change state.
  @reads for {{type, _}, {fields, _}} <- @commands,
             "expected_rev" not in fields,
             type not in ~w(coding_check coding_refresh coding_login_status coding_dictation_chunk coding_release),
             into: MapSet.new(),
             do: type

  @spec read?(String.t()) :: boolean()
  def read?(type) when is_binary(type), do: type == "coding_rule_preview" or type in @reads

  @coverage_reasons get_in(@contract, ["$defs", "coverage_reason", "enum"])

  @doc "Whether `reason` is one of the words for why a source's list is incomplete."
  @spec coverage_reason?(term()) :: boolean()
  def coverage_reason?(reason), do: reason in @coverage_reasons

  @uncertain ~w(outcome_unknown executor_offline executor_unavailable worker_lost answer_unconfirmed stop_unconfirmed)
  @spec uncertain?(term()) :: boolean()
  def uncertain?({:store_unavailable, :timeout}), do: true
  def uncertain?({:linked, code}) when is_binary(code), do: code in @uncertain
  def uncertain?(reason) when is_atom(reason), do: Atom.to_string(reason) in @uncertain
  def uncertain?(_), do: false

  @doc "Code follows the execution host's master switch, independent of chat and job consent."
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) when is_list(opts),
    do: Keyword.get(opts, :enabled?, &Config.enabled?/0).()

  @doc "The event budget includes the Code envelope, JSON escapes and line terminator."
  @spec encode_event(map()) :: {:ok, binary()} | {:error, :frame_too_large | :invalid_output}
  def encode_event(frame) when is_map(frame) do
    case Jason.encode(Map.put(frame, :coding_v, @version)) do
      {:ok, json} when byte_size(json) < 32_768 -> {:ok, json <> "\n"}
      {:ok, _} -> {:error, :frame_too_large}
      {:error, _} -> {:error, :invalid_output}
    end
  end

  @messages %{
    "detached" => "This session has been closed on this device.",
    "too_many_followed" => "Close a session on this device before following another.",
    "continue_required" => "Choose Continue on this computer to see its Code sessions.",
    "not_authorized" => "Code access changed. Check this device and reconnect.",
    "access_required" => "Approve this project folder on the selected computer first.",
    "access_inherited" =>
      "Access to this folder comes from a folder that contains it. Remove access there.",
    "folder_unavailable" =>
      "This session's folder is gone from that computer or is one Code never opens, such as the home folder.",
    "account_checking" =>
      "Fermix is verifying the CLI account. Refresh after the check finishes.",
    "account_changed" =>
      "The CLI login changed. Verify the account on this computer before continuing.",
    "cli_unavailable" => "Install the coding CLI on the selected computer and check again.",
    "expired" => "Renew the CLI sign-in on the selected computer and check again.",
    "authentication_required" =>
      "Check the CLI account on the selected computer before resuming.",
    "forbidden" => "The provider denied access. Check account and workspace permissions.",
    "quota" =>
      "The provider’s usage or spending limit was reached. Check the plan before sending again.",
    "rate_limited" =>
      "The provider is rate limiting this request. Check usage before trying again.",
    "context_full" => "The provider’s context is full. Review the last result before continuing.",
    "sandbox_unavailable" =>
      "The provider reported a sandbox error. Check its setup on the execution computer.",
    "model_unavailable" => "The model is unavailable. Review the choices for this session.",
    "provider_busy" =>
      "The provider could not serve the request. Check the last result before retrying.",
    "owner_stop" => "You stopped this turn. Check for partial changes before continuing.",
    "access_revoked" => "Code access was withdrawn. Check permissions on the execution computer.",
    "access_changed" => "The project or its access changed before the prompt could be sent.",
    "stale_spec" =>
      "The approved specification changed. Review the current file before building.",
    "binding_mismatch" =>
      "The CLI opened a different session. Check the original session before resuming.",
    "too_many_decisions" =>
      "Too many requests are waiting for an answer. Check the native session.",
    "input_failed" =>
      "The coding agent could not receive the prompt. Check the session before retrying.",
    "invalid_finding" =>
      "The selected review findings changed. Reopen the review before sending.",
    "worker_lost" =>
      "Fermix lost contact with the coding worker. Check the native session before continuing.",
    "stop_unconfirmed" => "Fermix could not confirm the stop. Check the original computer.",
    "incomplete_result" => "The CLI closed without a final result. Check for partial changes.",
    "launch_failed" => "The coding agent could not start. Check the CLI and project access.",
    "answer_unconfirmed" => "Fermix could not confirm the answer. Reopen the native session.",
    "invalid_event" =>
      "The CLI returned an unreadable event. Check its version on the execution computer.",
    "unsupported_decision" => "This request needs attention in the provider’s own interface.",
    "pending_decision" =>
      "The provider stopped with an unanswered request. Check the native history.",
    "review_not_isolated" =>
      "Review stopped because the requested read-only scope could not be verified.",
    "review_too_large" =>
      "The review exceeded its output limit. Select a smaller set of changes.",
    "permission_denied" => "The requested operation is outside this session’s permissions.",
    "incompatible" =>
      "The CLI did not confirm the chosen model or settings. Refresh the session options.",
    "native_error" =>
      "The coding agent reported an error. Check its history on the execution computer.",
    "signed_out" => "Sign in to the coding CLI on the selected computer, then check again.",
    "confirmation_required" =>
      "Review the exact rule and its scope before confirming it on this device.",
    "permission_required" => "Choose one of the current permission options before sending.",
    "permission_unavailable" => "The chosen model does not support these permissions.",
    "invalid_choice" => "Open the current request and select an available response.",
    "stale_options" =>
      "The provider settings changed. Review the current choices before sending.",
    "stale_revision" => "This item changed. Refresh it before acting.",
    "history_unavailable" =>
      "This computer cannot verify the original session history. Check the provider’s saved session.",
    "partial_history" =>
      "The provider has not finished writing this part of the history. Refresh when it is available.",
    "invalid_native_cursor" =>
      "The provider returned an unusable history position. Reopen the session on that computer.",
    "stale_page" => "The list changed. Reload it from the first page.",
    "config_too_large" =>
      "Review the project settings on the execution computer and restore a verifiable configuration.",
    "config_unverifiable" =>
      "Check that startup files are readable and stay inside the approved project on this computer.",
    "vendor_config_changed" =>
      "Review the changed project startup settings before another coding agent can load them.",
    "stale_config" => "These startup settings changed again. Review the current changes.",
    "workspace_locked" =>
      "Another operation may be writing to this checkout. Check its status first.",
    "resume_unconfirmed" =>
      "The CLI could not verify this saved session. Check its account, folder and active terminal.",
    "external_writer" =>
      "This session is active elsewhere. Follow it here and answer where it started.",
    "code_capacity_full" =>
      "All coding slots on this computer are in use. Wait for a turn to finish.",
    "restart_pending" => "A restart is pending. Finish current work or cancel the restart.",
    "executor_offline" => "This computer is offline. Keep the draft until it reconnects.",
    "executor_unavailable" =>
      "Code is unavailable on this computer. Keep the draft and check the original session after reconnecting.",
    "executor_timeout" => "The computer did not answer in time. Refresh the original view.",
    "executor_busy" =>
      "This computer could not start the request while it was busy. Check the current session.",
    "store_unavailable" =>
      "The coding database is unavailable on this computer. Check the engine before continuing.",
    "driver_unavailable" =>
      "The coding session could not start on this computer. Check the engine.",
    "worker_unavailable" =>
      "The coding worker is unavailable on this computer. Check the engine installation.",
    "previously_rejected" =>
      "This request was rejected. Refresh the session before choosing what to do next.",
    "stop_backlog" =>
      "The home is delivering earlier Stop requests. Check again after they settle.",
    "outcome_unknown" =>
      "Check the original request on this computer before sending anything again.",
    "already_resolved" => "This request was already answered. Refresh the session.",
    "expired_action" => "Reconnect and check the existing receipt before starting a new action.",
    "frame_too_large" => "This result is too large to display. Open a smaller selection.",
    "directory_too_large" => "This folder has too many entries to list. Choose a smaller folder.",
    "operation_failed" => "Code could not complete this request. Check the session status.",
    "attachments_unsupported" =>
      "Code cannot take files with this message here. Remove them and send again.",
    "attachment_missing" => "Fermix no longer has a file this message names. Attach it again.",
    "attachment_invalid" =>
      "Code cannot send one of these files to the coding agent. Remove it and send again."
  }

  @doc """
  A turn's outcome as the apps read it. The engine records a turn stopped by
  the owner, by revoked access or before it was sent as `interrupted`; the
  apps read every one of them as `stopped`.
  """
  @spec outcome(String.t() | nil) :: String.t() | nil
  def outcome("interrupted"), do: "stopped"
  def outcome(status) when is_binary(status) or is_nil(status), do: status

  @spec failure_message(String.t() | nil) :: String.t() | nil
  def failure_message(nil), do: nil

  def failure_message(code) when is_binary(code),
    do: Map.get(@messages, code, @messages["native_error"])

  @doc "Never reflect a filesystem path, native diagnostic or untrusted linked error."
  @spec error(String.t() | nil, term()) :: map()
  def error(id, {:stale_revision, n}) when is_integer(n),
    do: Map.put(error(id, :stale_revision), :revision, n)

  def error(id, {:workspace_locked, _}), do: error(id, :workspace_locked)
  def error(id, {:store_unavailable, :timeout}), do: error(id, :outcome_unknown)
  def error(id, {:store_unavailable, _}), do: error(id, :store_unavailable)

  def error(id, {:linked, code}) when is_binary(code) do
    if Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, code),
      do: failure(id, code),
      else: error(id, :operation_failed)
  end

  # The sentence names the file by the name the owner's app gave it.
  def error(id, {:attachment_invalid, sentence}) when is_binary(sentence),
    do: %{failure(id, "attachment_invalid") | message: sentence}

  def error(id, reason) when is_atom(reason), do: failure(id, Atom.to_string(reason))
  def error(id, _), do: error(id, :operation_failed)

  defp failure(id, code) do
    %{
      type: "coding_error",
      request_id: id,
      code: code,
      message: Map.get(@messages, code, @messages["operation_failed"])
    }
  end

  @spec version() :: pos_integer()
  def version, do: @version

  @spec offered?(map(), :mobile | :companion, non_neg_integer()) :: boolean()
  def offered?(%{"coding" => %{"version" => @version}}, transport, version)
      when is_integer(version) and transport in [:mobile, :companion],
      do: (transport == :mobile and version >= 3) or (transport == :companion and version >= 8)

  def offered?(_caps, _transport, _version), do: false

  @doc "Check the closed vocabulary before looking up any handle or touching a store."
  @spec validate(term()) :: :ok | {:error, atom()}
  # Files on a turn that sends no message are answered, not a broken
  # request: the home refuses them (`Attachments.admit/2`).
  def validate(%{"type" => "coding_turn", "intent" => intent, "attach_ids" => ids} = request)
      when intent not in @attaching do
    with :ok <- validate(Map.delete(request, "attach_ids")),
         true <- valid?({"attach_ids", ids}) do
      :ok
    else
      false -> {:error, :invalid_field}
      error -> error
    end
  end

  def validate(%{"coding_v" => @version, "type" => type} = request) do
    case Map.fetch(@commands, {type, request["intent"]}) do
      :error -> {:error, :unknown_operation}
      {:ok, {required, optional}} -> validate_fields(request, required, optional)
    end
  end

  def validate(_request), do: {:error, :unsupported_coding_version}

  @doc "Only the digest crosses into the ledger. Map order and the transport invocation ID play no role."
  @spec digest(map()) :: String.t()
  def digest(request) when is_map(request) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(request, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  defp validate_fields(request, required, optional) do
    keys = Map.keys(request)

    cond do
      required -- keys != [] ->
        {:error, :missing_field}

      keys -- (required ++ optional) != [] ->
        {:error, :unknown_field}

      not Enum.all?(request, &valid?/1) ->
        {:error, :invalid_field}

      true ->
        validate_revision(request)
    end
  end

  defp validate_revision(%{"type" => "coding_project_create", "expected_rev" => n}) when n != 0,
    do: {:error, :invalid_revision}

  defp validate_revision(%{"type" => "coding_update", "project_id" => _, "ungrouped" => _}),
    do: {:error, :invalid_field}

  defp validate_revision(%{"type" => "coding_login_begin", "expected_rev" => n}) when n != 0,
    do: {:error, :invalid_revision}

  defp validate_revision(%{"type" => "coding_login_cancel", "expected_rev" => n}) when n != 1,
    do: {:error, :invalid_revision}

  defp validate_revision(%{"type" => "coding_continue", "expected_rev" => n}) when n != 0,
    do: {:error, :invalid_revision}

  defp validate_revision(%{"intent" => action, "expected_rev" => n})
       when action in ["start", "build"] and n != 0,
       do: {:error, :invalid_revision}

  defp validate_revision(%{"task_id" => _, "expected_rev" => 0}), do: {:error, :invalid_revision}
  defp validate_revision(_), do: :ok

  defp answer?(%{"field_id" => id, "value" => value} = row) when map_size(row) == 2 do
    is_binary(id) and Regex.match?(@id, id) and valid_answer?(value)
  end

  defp answer?(_), do: false

  defp valid_answer?(list) when is_list(list) and length(list) in 1..24 do
    Enum.all?(list, &(is_binary(&1) and Regex.match?(@id, &1))) and
      length(list) == length(Enum.uniq(list))
  end

  defp valid_answer?(value),
    do:
      is_binary(value) and byte_size(value) in 1..2048 and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp valid?({"coding_v", @version}), do: true
  defp valid?({"draft_revision", n}), do: n in 0..9_007_199_254_740_991
  defp valid?({"mime", type}), do: type in ["audio/wav", "audio/ogg"]
  defp valid?({"size", n}), do: n in 1..20_000_000
  defp valid?({"offset", n}), do: n in 0..20_000_000

  defp valid?({"sha256", value}),
    do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp valid?({"data", value}),
    do:
      is_binary(value) and byte_size(value) in 4..24_576 and
        Regex.match?(~r/\A[A-Za-z0-9+\/]+={0,2}\z/, value)

  defp valid?({key, n}) when key in ["after_seq", "through_seq"],
    do: n in 0..9_007_199_254_740_991

  defp valid?({"answers", answers}) when is_list(answers) and length(answers) in 1..12 do
    Enum.all?(answers, &answer?/1) and
      length(Enum.uniq_by(answers, & &1["field_id"])) == length(answers)
  end

  defp valid?({"answers", _}), do: false
  defp valid?({"limit", n}), do: n in 1..50

  defp valid?({key, value}) when key in ["pinned", "default", "notify_when_finished"],
    do: is_boolean(value)

  defp valid?({"ungrouped", value}), do: value == true

  defp valid?({key, value}) when key in ["title", "label"] do
    is_binary(value) and byte_size(value) in 1..128 and String.valid?(value) and
      (key == "title" or String.length(value) <= 80) and String.trim(value) != "" and
      not Regex.match?(~r/[\x00-\x1f\x7f]/, value)
  end

  defp valid?({"filter", value}), do: value in ~w(active attention ungrouped pinned)
  defp valid?({"clear", value}), do: is_boolean(value)
  defp valid?({"archived", value}), do: is_boolean(value)

  defp valid?({"search", value}),
    do:
      is_binary(value) and byte_size(value) in 1..256 and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp valid?({"finding_ids", ids}) when is_list(ids) and length(ids) in 1..16,
    do: Enum.uniq(ids) == ids and Enum.all?(ids, &(is_binary(&1) and Regex.match?(@id, &1)))

  defp valid?({"finding_ids", _}), do: false

  defp valid?({"files", ids}) when is_list(ids) and length(ids) in 1..8,
    do: Enum.uniq(ids) == ids and Enum.all?(ids, &valid?({"file_id", &1}))

  defp valid?({"files", _}), do: false

  # Count and repeats are the home's checks, answered with a sentence.
  defp valid?({"attach_ids", ids}) when is_list(ids) and length(ids) in 1..64,
    do: Enum.all?(ids, &(is_binary(&1) and Companion.attach_id?(&1)))

  defp valid?({"attach_ids", _}), do: false

  defp valid?({key, value}) when key in ["constraints", "test_excerpt"],
    do:
      is_binary(value) and byte_size(value) in 1..4096 and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp valid?({"view", value}), do: value in ~w(file diff output)

  defp valid?({key, value}) when key in ["file_id", "directory_id"],
    do:
      is_binary(value) and byte_size(value) in 1..2048 and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp valid?({"cursor", value}),
    do:
      is_binary(value) and byte_size(value) in 1..1024 and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp valid?({"expected_rev", n}), do: n in 0..9_007_199_254_740_991

  defp valid?({k, n}) when k in ~w(binding_revision source_revision project_revision),
    do: n in 1..9_007_199_254_740_991

  defp valid?({"agent", value}), do: value in ~w(codex claude)

  defp valid?({"text", value}) do
    is_binary(value) and byte_size(value) in 1..49_152 and String.valid?(value) and
      not String.contains?(value, <<0>>) and String.trim(value) != ""
  end

  defp valid?({_key, value}),
    do: is_binary(value) and byte_size(value) <= 128 and Regex.match?(@id, value)
end
