defmodule FermixCore.Coding.Protocol do
  @moduledoc """
  The first-party Code scope shared by phone, desktop and linked computers.
  The authenticated channel supplies identity and role. A request describes
  only what the owner asked to do on one advertised execution computer.

  The Code version is negotiated separately. Neither an old companion hello
  nor the mobile hello-less paths (join, enrollment, move) opt into Code.
  """

  alias FermixCore.Coding.Harnesses
  alias FermixCore.Companion.Protocol, as: Companion
  alias FermixCore.Harness.Config
  require Logger

  @version 2
  @line_bytes 1_048_576
  @item_bytes 700_000
  # The longest word of the owner's on what a compressed session's summary is to keep.
  @compact_bytes 4_000
  @goal_bytes 4_000
  @reason_bytes 4_000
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

  @types @commands |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

  @doc "Every request type the contract defines."
  @spec types() :: [String.t(), ...]
  def types, do: @types

  @doc """
  `types` unchanged when every one is a request type of the contract. A list
  that picks some request types out, such as the ones the home answers
  itself, passes through this where it is defined, so a type outside the
  contract fails the build.
  """
  @spec subset!([String.t()]) :: [String.t()]
  def subset!(types) when is_list(types) do
    case types -- @types do
      [] -> types
      unknown -> raise ArgumentError, "not a Code request type: #{Enum.join(unknown, ", ")}"
    end
  end

  @doc """
  Whether a turn of that intent is a service to the session: it is shortened, or its files are
  given back. Such a turn gives the agent no message and takes none as it runs, can have no
  name in the session's history, and leaves nothing a recap could tell of.
  """
  defguard is_service(intent) when intent in ["compact", "restore_files"]

  @doc """
  Whether a scope is that of the home's own run, which a chat or a job started
  (`Coding.Home.Runs`), and no app's. Its `run` holds the run's ID, its lineage and its origin.
  """
  defguard is_run(scope) when is_map_key(scope, :run)

  # The outcomes a turn settles with; `Coding.Store.Turn` records one.
  @outcomes ~w(completed failed interrupted unknown)a

  @doc "The outcomes a turn settles with, as the ledger and the journal spell them."
  @spec outcomes() :: [String.t(), ...]
  def outcomes, do: Enum.map(@outcomes, &Atom.to_string/1)

  @doc "Each outcome with the status `Coding.Executor.Activity.publish/3` announces for it."
  @spec outcome_statuses() :: %{String.t() => atom()}
  def outcome_statuses, do: Map.new(@outcomes, &{Atom.to_string(&1), &1})

  # What a turn announces while it runs, then its outcome when it settles
  # (`Coding.Executor.Activity.publish/3`).
  @turn_statuses ~w(running needs_input resolved stopping)a ++ @outcomes
  @turn_words Enum.map(@turn_statuses, &Atom.to_string/1)

  @doc "Every status a turn announces, while it runs and when it settles."
  @spec turn_status_atoms() :: [atom(), ...]
  def turn_status_atoms, do: @turn_statuses

  @doc "Every status a turn announces, as a linked computer carries it home."
  @spec turn_statuses() :: [String.t(), ...]
  def turn_statuses, do: @turn_words

  @doc """
  Every status a `coding_changed` can carry: a turn's, in the apps' words
  (`stopped` among them), and a session's tail that moved (`progress`) or
  ended (`tail_ended`).
  """
  @spec changed_statuses() :: [String.t(), ...]
  def changed_statuses, do: Enum.map(@turn_words, &outcome/1) ++ ~w(progress tail_ended)

  @doc """
  A turn's status, or its tail's end, as a `coding_changed` says it: a
  turn the engine records `interrupted` reads `stopped`, as on every other
  surface.
  """
  @spec changed_status(atom() | String.t()) :: String.t()
  def changed_status(:tail_ended), do: "tail_ended"
  def changed_status(status) when status in @turn_statuses, do: changed_status("#{status}")
  def changed_status(status) when status in @turn_words, do: outcome(status)

  # How a turn ended other than completed, as its `failure` says it: what
  # the agent's worker reports (`FermixCoding.Wire.failures/0`), the
  # worker's word for its own exit (`FermixCoding.Wire.reasons/0`), and the
  # engine's own words below. A reason outside them is `operation_failed`.
  @engine_failures ~w(owner_stop engine_stopped access_revoked access_changed folder_unreadable stale_spec binding_mismatch
                      open_failed handshake_timeout invalid_event answer_unconfirmed
                      resume_unconfirmed too_many_decisions pending_decision stop_unconfirmed
                      worker_lost transport_timeout worker_unavailable store_unavailable
                      message_unread operation_failed)
  @failures Enum.uniq(
              FermixCoding.Wire.failures() ++ FermixCoding.Wire.reasons() ++ @engine_failures
            )
  # The failures that are the CLI account's: a sign-in notice follows them.
  @account_failures ~w(signed_out authentication_required)
  # The harness went no further: its plan is used up, or too many requests came at once. Which
  # of the two it was, neither word says for every harness.
  @limit_failures ~w(rate_limited quota)

  @doc """
  The item that shows a steer the agent never read, live and in history alike:
  its CLI held the owner's words, and turn `turn` ended first. `n` counts the
  turn's own.
  """
  @spec unread_steer(String.t(), pos_integer(), String.t()) :: map()
  def unread_steer(turn, n, text) when is_binary(turn) and is_integer(n) and is_binary(text) do
    id = "unread-#{turn}-#{n}"

    worded(%{
      kind: "warning",
      item_id: id,
      status: "failed",
      failure: "message_unread",
      text: text
    })
  end

  @doc """
  An item as the apps get it, live (string keys) and in history alike: beside
  a warning's `failure`, its sentence.
  """
  @spec worded(map()) :: map()
  def worded(%{failure: code} = item), do: Map.put(item, :failure_message, sentence(code))
  def worded(%{"failure" => code} = item), do: Map.put(item, "failure_message", sentence(code))
  def worded(item) when is_map(item), do: item

  defp sentence(code) when is_binary(code), do: code |> failure() |> failure_message()

  @doc "Every word a turn's `failure` can be. The apps choose the icon and the alert from it."
  @spec failures() :: [String.t(), ...]
  def failures, do: @failures

  @doc "The failures that mean the CLI's account needs the owner (`Coding.Store.Journal`)."
  @spec account_failures() :: [String.t(), ...]
  def account_failures, do: @account_failures

  @doc """
  The failures of a turn that its harness refused at a limit, of the plan or not: what is left
  of the plan is asked after one, unless that is how it was found (`Coding.Executor.LimitsReached`).
  """
  @spec limit_failures() :: [String.t(), ...]
  def limit_failures, do: @limit_failures

  @doc """
  `reason` as a turn's `failure` is written and as every read serves it:
  one of `failures/0`, or nil for none. A reason outside them, such as a
  word an earlier engine recorded, is `operation_failed`, and the log
  names it.
  """
  @spec failure(String.t() | nil) :: String.t() | nil
  def failure(nil), do: nil
  def failure(reason) when reason in @failures, do: reason

  def failure(reason) when is_binary(reason) do
    Logger.warning("A Code turn's failure has no word in the contract: #{reason}")
    "operation_failed"
  end

  # Most reads are identified by the absence of a mutation revision in
  # the contract. Probes, consumed login results and uploads also change state.
  @reads for {{type, _}, {fields, _}} <- @commands,
             "expected_rev" not in fields,
             type not in ~w(coding_check coding_refresh coding_login_status coding_dictation_chunk coding_release coding_read),
             into: MapSet.new(),
             do: type

  @spec read?(String.t()) :: boolean()
  def read?(type) when is_binary(type), do: type == "coding_rule_preview" or type in @reads

  @row_fields @contract
              |> get_in(["$defs", "coding_row", "properties"])
              |> Map.keys()
              |> Enum.sort()

  @doc "The fields a list row can have, as the contract names them."
  @spec row_fields() :: [String.t(), ...]
  def row_fields, do: @row_fields

  @coverage_reasons get_in(@contract, ["$defs", "coverage_reason", "enum"])

  @doc "Whether `reason` is one of the words for why a source's list is incomplete."
  @spec coverage_reason?(term()) :: boolean()
  def coverage_reason?(reason), do: reason in @coverage_reasons

  @uncertain ~w(outcome_unknown executor_offline executor_unavailable worker_lost answer_unconfirmed stop_unconfirmed)
  @spec uncertain?(term()) :: boolean()
  def uncertain?({:store_unavailable, :timeout}), do: true
  def uncertain?({:linked, code}) when is_binary(code), do: code in @uncertain
  def uncertain?({:outcome_unknown, sentence}) when is_binary(sentence), do: true
  def uncertain?(reason) when is_atom(reason), do: Atom.to_string(reason) in @uncertain
  def uncertain?(_), do: false

  @doc "Code follows the execution host's master switch, independent of chat and job consent."
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) when is_list(opts),
    do: Keyword.get(opts, :enabled?, &Config.enabled?/0).()

  @doc """
  `answer` as the wire carries it: string keys and JSON values, the shape a
  linked computer's answer arrives in. Never turn a wire key into an atom:
  a linked computer's keys are its own input, and a newer one has keys this
  engine does not know.
  """
  @spec wire(map()) :: map()
  def wire(answer) when is_map(answer), do: answer |> Jason.encode!() |> Jason.decode!()

  @doc "The most bytes one Code line has, its line terminator included."
  @spec line_bytes() :: pos_integer()
  def line_bytes, do: @line_bytes

  @doc """
  The most bytes one item has as JSON. A line that carries an item this large
  still has room for its envelope, the turn's open cards and its message.
  """
  @spec item_bytes() :: pos_integer()
  def item_bytes, do: @item_bytes

  @doc "The event budget includes the Code envelope, JSON escapes and line terminator."
  @spec encode_event(map()) :: {:ok, binary()} | {:error, :frame_too_large | :invalid_output}
  def encode_event(frame) when is_map(frame) do
    case Jason.encode(Map.put(frame, :coding_v, @version)) do
      {:ok, json} when byte_size(json) < @line_bytes -> {:ok, json <> "\n"}
      {:ok, _} -> {:error, :frame_too_large}
      {:error, _} -> {:error, :invalid_output}
    end
  end

  # What `held_elsewhere` says of a session whose harness can make no copy of it.
  @closed_elsewhere "This session is open in a terminal. Close it there to continue here. " <>
                      "That can take up to a minute."

  # What a code says of a folder that a session works in beside its own, where the code's own
  # sentence speaks of the session's.
  @of_an_extra %{
    "access_required" =>
      "A folder for this session to work in is not allowed for Code. Allow it, or take it " <>
        "out of the list. Where it cannot be taken out, start a new session.",
    "folder_unavailable" =>
      "A folder this session also works in is gone from that computer or is one Code " <>
        "never opens. Put it back, or take it out of the list. Where it cannot be taken " <>
        "out, start a new session."
  }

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
    "cli_unavailable" => "Install the coding CLI on the selected computer and check again.",
    "agent_not_set_up" =>
      "Code is not set up for this session's coding CLI on that computer. Check the harnesses there.",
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
    "engine_stopped" =>
      "Fermix stopped or restarted on that computer, which ended this turn. Check for partial changes before continuing.",
    "access_revoked" => "Code access was withdrawn. Check permissions on the execution computer.",
    "access_changed" =>
      "The project, its settings or its access changed, so Fermix did not send this.",
    "stale_spec" =>
      "The approved specification changed. Review the current file before building.",
    "binding_mismatch" =>
      "The CLI opened a different session. Check the original session before resuming.",
    "too_many_decisions" =>
      "The harness asked for too many answers at once, so the turn was stopped. Check for partial changes before continuing.",
    "input_failed" =>
      "The harness could not receive the prompt. Check the session before retrying.",
    "worker_lost" =>
      "Fermix was interrupted while this ran. Check for partial changes before continuing.",
    "stop_unconfirmed" => "Fermix could not confirm the stop. Check the original computer.",
    "message_unread" =>
      "The harness did not read this message before its turn ended. Send it again if it is still needed.",
    "incomplete_result" => "The CLI closed without a final result. Check for partial changes.",
    "subscriber_stalled" =>
      "Fermix fell behind the harness’s output and stopped the turn. Check for partial changes.",
    "input_stalled" =>
      "The CLI stopped reading what Fermix sent, so the turn was stopped. Check for partial changes.",
    "port_closed" => "The CLI closed its input before the turn ended. Check for partial changes.",
    "invalid_input" =>
      "Fermix could not pass its input to the CLI and stopped the turn. Check for partial changes.",
    "output_limit" =>
      "The harness’s output passed its limit, so the turn was stopped. Check for partial changes.",
    "transport_timeout" =>
      "Fermix lost contact with the harness. Check for partial changes before continuing.",
    "cleanup_unconfirmed" =>
      "Fermix could not confirm that the harness stopped. Check the execution computer before continuing.",
    "launch_failed" => "The harness could not start. Check the CLI and project access.",
    "invalid_launch" =>
      "Fermix could not prepare the harness’s launch. Check the CLI and project on the execution computer.",
    "start_failed" =>
      "The harness did not start, so nothing ran. Send it again. If it still does not start, check the CLI on the execution computer.",
    "unsupported_platform" =>
      "This computer’s system cannot run harnesses for Fermix. Use a Mac or a Linux computer.",
    "open_failed" =>
      "Fermix could not ask the CLI to open the session, so your message was not sent. Send it again.",
    "cancelled" =>
      "The work was cancelled before it finished. Check the execution computer before trying again.",
    "timeout" =>
      "The harness ran past its time limit, so it was stopped. Check for partial changes.",
    "handshake_timeout" =>
      "The CLI did not open its session in time, so the turn was stopped. Check the CLI on the execution computer.",
    "answer_unconfirmed" =>
      "Fermix could not confirm that the harness got your answer, so the turn was stopped. Check for partial changes before continuing.",
    "invalid_event" =>
      "The CLI returned an unreadable event. Check its version on the execution computer.",
    "unsupported_decision" => "This request needs attention in the provider’s own interface.",
    "pending_decision" =>
      "The harness stopped with a request still unanswered. Check for partial changes before continuing.",
    "incompatible" =>
      "The CLI did not confirm the chosen model or settings. Refresh the session options.",
    "unexpected_turn" =>
      "The CLI did something Fermix did not expect, so the turn was stopped. Check for partial changes before continuing.",
    "native_error" =>
      "The harness reported an error. Check its history on the execution computer.",
    "not_compacted" =>
      "The session was not compressed. It is as it was, and you can go on with it.",
    "folders_unconfirmed" =>
      "The CLI did not open every folder this session works in, so nothing was sent. Update " <>
        "it, or go on without those folders.",
    "not_rewound" =>
      "The session did not go back to that message, so yours was not sent. The session is as it was.",
    "files_not_restored" =>
      "The files were not given back. The conversation is as it was, and you can go on with it.",
    "files_partly_restored" =>
      "Some files were not given back, because each is a link now. The others were, and the " <>
        "conversation is as it was.",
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
    "history_too_large" =>
      "This session’s history is larger than Fermix can show. Open it in its harness on that computer.",
    "partial_history" =>
      "The provider has not finished writing this part of the history. Refresh when it is available.",
    "invalid_native_cursor" =>
      "The provider returned an unusable history position. Reopen the session on that computer.",
    "stale_page" => "The list changed. Reload it from the first page.",
    "invalid_cursor" => "This place in the inbox no longer exists. Reload the inbox.",
    "stale_notice" => "This notice was withdrawn. Refresh the inbox.",
    "notice_unavailable" => "This notice is no longer available. Refresh the inbox.",
    "busy" => "Too many Code requests are waiting for an answer. Try again in a moment.",
    "config_too_large" =>
      "Review the project settings on the execution computer and restore a verifiable configuration.",
    "config_unverifiable" =>
      "Check that startup files are readable and stay inside the approved project on this computer.",
    "vendor_config_changed" =>
      "The project's startup settings changed. Review them before a session goes on there.",
    "stale_config" => "These startup settings changed again. Review the current changes.",
    "workspace_locked" =>
      "Another operation may be writing to this checkout. Check its status first.",
    "resume_unconfirmed" =>
      "The CLI could not verify this saved session. Check its account, folder and active terminal.",
    "external_writer" =>
      "This session is active elsewhere. Follow it here and answer where it started.",
    "held_elsewhere" =>
      "This session is open in a terminal. Fork it, or close it there to continue here. That can take up to a minute.",
    "hold_unknown" =>
      "This session was started outside Fermix and may still be open there. Fork it to continue here.",
    "no_live_external_turn" =>
      "There is no turn running in the other app to follow. Refresh the session to see where it stands.",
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
      "Fermix cannot run harnesses on this computer right now. Restart Fermix there and try again.",
    "previously_rejected" =>
      "This request was rejected. Refresh the session before choosing what to do next.",
    "stop_backlog" =>
      "The home is delivering earlier Stop requests. Check again after they settle.",
    "outcome_unknown" =>
      "Check the original request on this computer before sending anything again.",
    "never_started" => "This never reached the harness. Send it again if you still want it.",
    "already_resolved" => "This request was already answered. Refresh the session.",
    "expired_action" => "Reconnect and check the existing receipt before starting a new action.",
    "frame_too_large" => "This result is too large to display. Open a smaller selection.",
    "directory_too_large" => "This folder has too many entries to list. Choose a smaller folder.",
    "operation_failed" => "Code could not complete this request. Check the session status.",
    "attachments_unsupported" =>
      "Code cannot take files with this message here. Remove them and send again.",
    "attachment_missing" => "Fermix no longer has a file this message names. Attach it again.",
    "attachment_invalid" =>
      "Code cannot send one of these files to the harness. Remove it and send again.",
    "unknown_attachment" =>
      "This file is not one Fermix received for this message. Attach it again.",
    "invalid_field" =>
      "That computer does not accept a value in this request. Update Fermix and the app, then try again.",
    "unknown_field" =>
      "This request carries a field that computer does not know. Update Fermix on it.",
    "missing_field" =>
      "This request is missing a value that computer needs. Update the app and try again.",
    "unknown_operation" =>
      "That computer's Fermix does not know this request. Update Fermix on it.",
    "unsupported_coding_version" =>
      "This app and that computer speak different Code versions. Update both to continue.",
    "invalid_revision" =>
      "This request names a revision that computer cannot read. Refresh the item and try again.",
    "invalid_limit" =>
      "This request asked for a page size that computer does not serve. Update the app.",
    "invalid_index" => "This list position is not one that computer gave. Reload the list.",
    "invalid_reference" =>
      "This history position belongs to another view of the session. Open the session again.",
    "invalid_offset" =>
      "This position is not one that computer gave for the file. Open it again from the start.",
    "folder_unreadable" =>
      "That computer could not read this folder when it last looked. Refresh to check again.",
    "folder_changed" =>
      "This folder changed on that computer since it was chosen. Choose it again.",
    "unknown_folder" => "That computer no longer knows this folder. Browse to it again.",
    "stale_folder" => "This folder's access changed. Refresh the folder list and try again.",
    "protected_root" =>
      "Code never opens this folder, such as the home folder or Fermix's own. Choose a folder inside it.",
    "folder_too_deep" => "This folder is nested too deeply for Code. Choose one nearer the top.",
    "invalid_git_directory" =>
      "This folder's Git repository could not be read. Check its .git on that computer.",
    "invalid_folder" => "This is not a folder Code can use. Choose another folder.",
    "invalid_directory" => "This folder cannot be listed. Choose another folder.",
    "metadata_too_large" =>
      "This session's details are too large to show here. Open it on the computer that ran it.",
    "stale_or_active" =>
      "This session changed or has a turn running. Refresh it before trying again.",
    "empty_update" => "This update changes nothing. Choose a new value and send it again.",
    "not_found" => "This item no longer exists on that computer. Refresh the session.",
    "turn_active" =>
      "A turn or a rename is running in this session. Wait for it to finish, or stop the turn first.",
    "task_not_running" =>
      "No turn is running in this session. Refresh it to see where it stands.",
    "already_terminal" => "This turn already ended. Refresh the session to see its result.",
    "request_conflict" =>
      "Another request already changed this session. Refresh it before sending again.",
    "holder_busy" => "Another turn holds this session. Wait for it to finish, then send again.",
    "max_active" =>
      "That computer is running as many one-shot turns as it can. Wait for one to finish.",
    "code_capacity_unavailable" =>
      "That computer cannot take another coding turn now. Wait for one to finish.",
    "missing_native_session" =>
      "The harness's saved session is missing. Check it on the computer that ran it.",
    "resume_not_owned" =>
      "Fermix did not start this saved session, so it cannot resume it. Continue it where it started.",
    "wrong_project" =>
      "This session belongs to another project. Refresh the list and choose again.",
    "wrong_turn" => "This request names a turn that is not the current one. Refresh the session.",
    "unknown_thread" => "That computer no longer knows this helper session. Refresh the session.",
    "unsupported_operation" =>
      "This session cannot do that on that computer. Refresh it to see what it offers.",
    "unknown_receipt" =>
      "That computer has no record of this request. Refresh the session before sending again.",
    "invalid_receipt" =>
      "This request's receipt is not one that computer gave. Refresh the session.",
    "executor_changed" => "Code moved to another computer. Refresh the list before continuing.",
    "stale_generation" =>
      "The harness's account or setup changed. Refresh the session before continuing.",
    "stopping" => "This session is closing on this device. Open it again.",
    "steering_unavailable" =>
      "This turn cannot take a message while it runs. Wait for it to finish.",
    "step_not_stopped" =>
      "This step was not stopped. It may have ended by itself. Check the session for what runs.",
    "expired_decision" =>
      "This request expired before the answer arrived. Check the session for what happened.",
    "invalid_resolution" =>
      "This answer does not fit the request. Open the current request and choose again.",
    "answer_required" => "This request needs an answer to continue. Choose one of its answers.",
    "invalid_answer" => "This answer is not one the request offers. Open it and choose again.",
    "invalid_fields" =>
      "Some answers do not fit this request's questions. Review them and send again.",
    "changed_action" =>
      "This request changed before the answer arrived. Open the current request.",
    "empty_prompt" => "This message is empty. Write a prompt before sending.",
    "no_commit" =>
      "This checkout has no commit yet. Commit once on that computer to compare changes.",
    "git_unavailable" => "Git is not available on that computer. Install it to see changes.",
    "diff_unavailable" =>
      "That computer could not compare these changes. Check the checkout there.",
    "file_changed" => "This file changed since it was opened. Open it again.",
    "file_too_large" => "This file is too large to show here. Open it on that computer.",
    "unsupported_format" => "This file cannot be shown here. Open it on that computer.",
    "unsupported_object" =>
      "This change cannot be shown here, such as a submodule or a link. Check it on that computer.",
    "expired_blob" => "This preview expired. Open the file again.",
    "wrong_digest" => "This file is not the one the preview opened. Open it again.",
    "output_changed" => "This step changed since it was opened. Open it again.",
    "item_too_large" =>
      "This history item is too large to show here. Open the session on that computer.",
    "spec_too_large" => "This specification is too large to approve here. Shorten it first.",
    "invalid_spec" => "This specification cannot be read. Check the file on that computer.",
    "invalid_model" => "This model is not one this session offers. Review the choices.",
    "invalid_effort" => "This effort level is not one this model offers. Review the choices.",
    "ultracode_unavailable" => "Ultracode is not available for this session. Review the choices.",
    "fast_unavailable" => "Fast mode is not available for this model. Review the choices.",
    "folders_unavailable" => "A session of this harness works in its own folder only.",
    "folder_kept" =>
      "This harness cannot take a folder away from a session once it has it. Keep it on the " <>
        "list, or start a new session without it.",
    "rewind_unavailable" =>
      "You cannot go back to this message. It did not start a turn, or the session cannot go on from before it.",
    "rewind_copy_only" =>
      "This session itself cannot go back that far. Fork it from that message instead.",
    "command_unavailable" => "This command is no longer there. Choose it again.",
    "goal_unavailable" =>
      "This session has no goal that can take this now. Refresh it to see how its goal stands.",
    "invalid_permission" => "This permission is not one this session offers. Review the choices.",
    "model_limit" =>
      "The provider's limit for this model was reached. Choose another model or wait.",
    "models_unavailable" =>
      "That computer could not read the provider's models. Check the CLI sign-in there.",
    "unverified_cli" =>
      "The coding CLI on that computer could not be verified. Check its installation.",
    "no_coding_agent" =>
      "No coding CLI is installed on that computer. Install one and check again.",
    "request_failed" => "The coding CLI did not answer this request. Check it on that computer.",
    "rename_refused" =>
      "The coding CLI did not accept this name, so the session keeps its name. Check the session on that computer.",
    "login_pending" =>
      "A sign-in is already waiting on that computer. Finish or cancel it first.",
    "login_failed" => "The sign-in did not finish. Start it again.",
    "login_mismatch" =>
      "That answer belongs to another sign-in. Finish the one Fermix opened in your browser.",
    "login_unavailable" => "Sign-in is not offered for this CLI here. Sign in on that computer.",
    "host_sign_in_required" =>
      "This sign-in needs that computer itself. Sign in there to continue.",
    "not_permitted" => "This device may not do that on that computer. Check the device's role.",
    "cancellation_unconfirmed" =>
      "Fermix could not confirm the sign-in was cancelled. Check the CLI on that computer.",
    "invalid_project" => "This project cannot be used. Refresh the project list.",
    "project_full" =>
      "This project holds as many folders as it can. Remove one before adding another.",
    "project_unavailable" => "This project is no longer available. Refresh the project list.",
    "consent_required" => "This needs your consent first. Review it in Code settings.",
    "route_changed" => "The way to that computer changed. Refresh and try again.",
    "link_denied" =>
      "That computer does not let Fermix use its harnesses. Check that they are on in its settings, under Coding harnesses.",
    "update_required" =>
      "That computer needs a Fermix update before it can run Code. Update it and check again.",
    "unsupported" => "That computer cannot do this yet. Update Fermix on it.",
    "stale_epoch" => "That computer's link changed. Reconnect it and try again.",
    "stale_binding" =>
      "This session moved to another device or computer. Refresh it before continuing.",
    "wrong_executor" =>
      "This session belongs to another computer. Choose that computer to continue.",
    "reader_stalled" => "This device stopped reading updates. Reconnect it.",
    "unavailable" => "Code is not running on that computer. Check the engine there.",
    "store_not_running" =>
      "The coding database is not running on that computer. Start the engine there.",
    "disabled" => "Code is turned off on that computer. Turn it on in its settings.",
    "transcription_unavailable" =>
      "Dictation is not available on that computer. Type the message instead.",
    "transcription_failed" =>
      "Dictation could not turn this recording into text. Try again or type the message.",
    "upload_unavailable" => "That computer cannot take a recording now. Try again shortly.",
    "upload_failed" => "The recording did not arrive. Record it again.",
    "upload_closed" => "This recording already ended. Start a new one.",
    "incomplete_upload" => "The recording arrived incomplete. Record it again.",
    "invalid_chunk" => "Part of the recording could not be read. Record it again.",
    "invalid_audio" => "This recording cannot be read. Record it in another format.",
    "already_consumed" => "This result was already used. Start again.",
    "cloud_auth" =>
      "This harness's cloud needs a sign-in on that computer. Sign in there and try again.",
    "query_too_large" => "This search is too long. Shorten it and try again.",
    "memory_off" => "Memory is off on that computer. Turn it on to save this.",
    "writers_changed" => "Another writer started on this checkout. Check it before restarting."
  }

  # Why Code refused a run, for what only a run is refused. No app is ever sent one, so
  # they are no codes of the contract.
  @run_messages %{
    not_for_a_run: "Code does this for its owner only, never for a chat or a job.",
    unattended_unavailable:
      "This harness cannot work in Code while nobody is there. Choose another one.",
    unattended_not_allowed:
      "The settings of this harness leave it no way to work while nobody is there. " <>
        "Check its permissions."
  }

  # What a run is told of a code of the contract whose own sentence is for an app: it would be
  # untrue of a run, or send its reader to a screen or to a computer that a chat has not got.
  @of_a_run %{
    "access_changed" =>
      "The folder, its settings or its access changed as the run began, so the harness was not " <>
        "given the task.",
    "answer_unconfirmed" =>
      "Fermix could not confirm that the harness got the answer to what it asked, so the run " <>
        "was stopped.",
    "authentication_required" =>
      "The account of this harness needs attention. Check it in the harness itself.",
    "cancelled" => "The work was cancelled before it finished.",
    "cleanup_unconfirmed" =>
      "Fermix could not confirm that the harness stopped. It may be at work still.",
    "cli_unavailable" =>
      "The CLI of this harness was not found on the computer that Fermix runs on.",
    "disabled" => "Code is turned off, and this harness works only there.",
    "expired" => "The sign-in of this harness ran out. Sign in to it again.",
    "external_writer" =>
      "Another app is at work in that session. It can go on here once that is done.",
    "folder_changed" => "The folder changed after this run was asked for.",
    "folder_unavailable" =>
      "The folder is gone, or is one Code never opens, such as the home folder.",
    "folder_unreadable" => "Fermix could not read the folder.",
    "handshake_timeout" =>
      "The harness did not open its session in time, so it was stopped. Check its CLI.",
    "held_elsewhere" =>
      "That session is open in another app. It can go on here once it is closed there.",
    "incompatible" => "The harness did not confirm the model or the settings it was given.",
    "invalid_effort" => "This model does not offer the effort that was asked for.",
    "invalid_event" => "The harness sent something Fermix could not read. Check its version.",
    "invalid_field" => "Code cannot take this task. It may be too long.",
    "invalid_launch" =>
      "Fermix could not prepare the harness’s launch. Check its CLI and the folder.",
    "invalid_model" => "This harness does not offer the model that was asked for.",
    "model_unavailable" => "The model is not available.",
    "native_error" => "The harness reported an error and did not say which.",
    "not_found" => "That session is no longer in Code.",
    "open_failed" =>
      "Fermix could not ask the harness to open its session, so it was not given the task.",
    "operation_failed" => "Code could not do this. The log of Fermix says more.",
    "pending_decision" =>
      "The harness asked something that nobody answered, so the run ended there.",
    "quota" => "The provider’s usage or spending limit was reached.",
    "restart_pending" => "Fermix is waiting to restart, and takes no new work until then.",
    "resume_not_owned" =>
      "That session was taken over in Code, or belongs to another chat or job, so a run cannot " <>
        "go on in it.",
    "sandbox_unavailable" => "The harness reported a sandbox error. Check its setup.",
    "signed_out" => "This harness is signed out.",
    "start_failed" => "The harness did not start, so nothing ran. Check its CLI.",
    "stop_unconfirmed" => "Fermix could not confirm the stop. The harness may be at work still."
  }

  # The same for a word that says another thing of a start than of the turn that began.
  @before_a_run %{
    "binding_mismatch" =>
      "In Code, this folder belongs to another project than the one this run was started on.",
    "outcome_unknown" => "Code did not answer when this run was to begin."
  }

  @doc """
  The closed vocabulary of `coding_error` codes, each with its own sentence.
  A reason outside it is not a code the apps know (`error/2`).
  """
  @spec error_codes() :: [String.t()]
  def error_codes, do: Map.keys(@messages)

  # By the word a run's record keeps, of how its turn ended and of why it got none.
  @run_failures Map.merge(@messages, @of_a_run)
  @refusals @run_failures
            |> Map.merge(@before_a_run)
            |> Map.merge(
              Map.new(@run_messages, fn {why, said} -> {Atom.to_string(why), said} end)
            )

  @doc """
  The sentence for the `reason` a run's request was refused with (`Coding.Home.Runs`), or for
  the word that a run's record keeps of it: nil for a word Code has no sentence for. It is a
  run's own where the one an app is told reads wrong for a run.
  """
  @spec refusal(term()) :: String.t() | nil
  def refusal(word) when is_binary(word), do: @refusals[word]
  def refusal(reason), do: reason |> refusal_word() |> refusal()

  @doc "The same for the word that the record keeps of a turn of a run's that began and failed."
  @spec run_failure(String.t() | nil) :: String.t() | nil
  def run_failure(nil), do: nil
  def run_failure(word) when is_binary(word), do: @run_failures[word]

  @doc "The word for the `reason` a run's request was refused with, as the run's record keeps it."
  @spec refusal_word(term()) :: String.t()
  def refusal_word(reason) when is_map_key(@run_messages, reason), do: Atom.to_string(reason)
  def refusal_word(reason), do: error(nil, reason).code

  @doc """
  A turn's outcome as the apps read it. The engine records a turn stopped by
  the owner, by revoked access or before it was sent as `interrupted`; the
  apps read every one of them as `stopped`.
  """
  @spec outcome(String.t() | nil) :: String.t() | nil
  def outcome("interrupted"), do: "stopped"
  def outcome(status) when is_binary(status) or is_nil(status), do: status

  @doc "The sentence for a turn's `failure`, a word `failure/1` gave."
  @spec failure_message(String.t() | nil) :: String.t() | nil
  def failure_message(nil), do: nil
  def failure_message(code) when code in @failures, do: Map.fetch!(@messages, code)

  @doc """
  The same for a turn of `agent`'s, or a request to one: what it says to do is
  something that harness can.
  """
  @spec failure_message(String.t() | nil, String.t()) :: String.t() | nil
  def failure_message("held_elsewhere" = code, agent) when is_binary(agent),
    do: if(Harnesses.offers?(agent, "fork"), do: failure_message(code), else: @closed_elsewhere)

  def failure_message(code, agent) when is_binary(agent), do: failure_message(code)

  @doc """
  The reason for `error/2` when a session of `agent`'s takes no turn since another app has
  it open, or may have (`Store.Pages.hold/1`). Its sentence says to fork the session only
  where an app is offered that (`fork?`).
  """
  @spec held(:held_elsewhere | :hold_unknown, String.t(), boolean()) ::
          :held_elsewhere | {:held_elsewhere | :hold_unknown, String.t()}
  def held(:held_elsewhere, agent, true) when is_binary(agent), do: :held_elsewhere

  def held(:held_elsewhere, agent, false) when is_binary(agent),
    do: {:held_elsewhere, @closed_elsewhere}

  def held(:hold_unknown, agent, fork?) when is_binary(agent) and is_boolean(fork?) do
    next = if fork?, do: "Fork it to continue here.", else: "Continue it there."
    open = "may still be open in #{Harnesses.label(agent)}"
    {:hold_unknown, "This session was started outside Fermix and #{open}. #{next}"}
  end

  @doc """
  The reason for `error/2` when a linked computer refused a request with `code` and `said`,
  its sentence or nil. Only a sentence that is Fermix's own here too is taken from it: for
  any other the code speaks.
  """
  @spec linked(String.t(), term()) ::
          {:linked, String.t()} | {:held_elsewhere | :hold_unknown, String.t()}
  def linked("held_elsewhere", @closed_elsewhere = said), do: {:held_elsewhere, said}

  def linked("hold_unknown", said) when is_binary(said) do
    ours =
      for harness <- Harnesses.all(),
          fork? <- [true, false],
          do: held(:hold_unknown, harness.name(), fork?)

    Enum.find(ours, {:linked, "hold_unknown"}, &(&1 == {:hold_unknown, said}))
  end

  def linked(code, _said) when is_binary(code), do: {:linked, code}

  @doc """
  A `coding_error` is Fermix's own: it never reflects a filesystem path,
  native diagnostic or untrusted linked error. The type is Fermix's, the
  words are the vendor's: a provider's own words for a turn's failure, and a
  CLI's, reach an app only as that turn's `vendor_message`, and those of a CLI
  that refused a check as that harness's, never in an error reply.
  """
  @spec error(String.t() | nil, term()) :: map()
  def error(id, {:stale_revision, n}) when is_integer(n),
    do: Map.put(error(id, :stale_revision), :revision, n)

  # About one of the folders a session works in beside its own (`Executor.ExtraFolders`): it
  # says which, so that an app can offer to take that one out of the list.
  def error(id, {:extra_folder, reason, folder}) when is_binary(folder) do
    said = Map.put(error(id, reason), :folder_id, folder)
    %{said | message: Map.get(@of_an_extra, said.code, said.message)}
  end

  def error(id, {:workspace_locked, _}), do: error(id, :workspace_locked)
  def error(id, {:store_unavailable, :timeout}), do: error(id, :outcome_unknown)
  def error(id, {:store_unavailable, _}), do: error(id, :store_unavailable)

  def error(id, {:linked, code}) when is_binary(code) do
    if Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, code) do
      failure(id, code)
    else
      Logger.warning(
        "Code answered a request with a linked computer's word that is not a code: #{inspect(code)}"
      )

      error(id, :operation_failed)
    end
  end

  # A code whose sentence says more than the code's own: the file by the name the
  # owner's app gave it, the harness that a request waits in, or what that one can do.
  @saying [
    :attachment_invalid,
    :outcome_unknown,
    :already_resolved,
    :held_elsewhere,
    :hold_unknown
  ]
  def error(id, {code, sentence}) when code in @saying and is_binary(sentence),
    do: %{failure(id, Atom.to_string(code)) | message: sentence}

  def error(id, reason) when is_atom(reason), do: failure(id, Atom.to_string(reason))

  def error(id, reason) do
    Logger.warning(
      "Code answered a request with a failure that is not a code: #{inspect(reason)}"
    )

    error(id, :operation_failed)
  end

  # Only a code with a sentence of its own reaches an app. Any other
  # reason goes out as `operation_failed`, and the log names it.
  defp failure(id, code) do
    case Map.fetch(@messages, code) do
      {:ok, message} -> %{type: "coding_error", request_id: id, code: code, message: message}
      :error -> unnamed(id, code)
    end
  end

  defp unnamed(id, code) do
    Logger.warning("Code answered a request with a failure that has no sentence: #{code}")
    failure(id, "operation_failed")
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
  def validate(%{"coding_v" => @version, "type" => type} = request) do
    case Map.fetch(@commands, {type, request["intent"]}) do
      :error -> {:error, :unknown_operation}
      {:ok, {required, optional}} -> validate_fields(request, required, optional)
    end
  end

  def validate(_request), do: {:error, :unsupported_coding_version}

  @doc "Whether a change's `subject` is the sign-in of a harness: `login.` and its name."
  @spec login_subject?(term()) :: boolean()
  def login_subject?("login." <> name), do: Harnesses.member?(name)
  def login_subject?(_subject), do: false

  @doc "A fresh opaque handle: 16 random bytes in lowercase hex."
  @spec id() :: String.t()
  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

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

  defp validate_revision(%{"type" => "coding_inbox", "before" => _, "after" => _}),
    do: {:error, :invalid_field}

  defp validate_revision(%{"type" => "coding_login_begin", "expected_rev" => n}) when n != 0,
    do: {:error, :invalid_revision}

  defp validate_revision(%{"type" => type, "expected_rev" => n})
       when type in ["coding_login_cancel", "coding_login_callback"] and n != 1,
       do: {:error, :invalid_revision}

  defp validate_revision(%{"type" => "coding_continue", "expected_rev" => n}) when n != 0,
    do: {:error, :invalid_revision}

  defp validate_revision(%{"intent" => action, "expected_rev" => n})
       when action in ["start", "build"] and n != 0,
       do: {:error, :invalid_revision}

  defp validate_revision(%{"intent" => "compact", "text" => text})
       when byte_size(text) > @compact_bytes,
       do: {:error, :invalid_field}

  # A goal is a sentence alone, and in a turn of its own.
  defp validate_revision(%{"goal" => _, "text" => text}) when byte_size(text) > @goal_bytes,
    do: {:error, :invalid_field}

  defp validate_revision(%{"goal" => _} = request)
       when is_map_key(request, "command_id") or is_map_key(request, "before_item_id"),
       do: {:error, :invalid_field}

  defp validate_revision(%{"type" => "coding_presented", "expected_rev" => 0}),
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

  defp valid?({key, n}) when key in ["after_seq", "after", "through"],
    do: n in 0..9_007_199_254_740_991

  defp valid?({"before_seq", n}), do: n in 1..9_007_199_254_740_991

  defp valid?({"goal", %{"token_limit" => n} = goal}) when map_size(goal) == 1,
    do: is_nil(n) or n in 1..9_007_199_254_740_991

  defp valid?({"goal", _}), do: false
  defp valid?({"action", action}), do: action in ["pause", "clear"]
  defp valid?({"history", value}), do: is_boolean(value)

  defp valid?({"answers", answers}) when is_list(answers) and length(answers) in 1..12 do
    Enum.all?(answers, &answer?/1) and
      length(Enum.uniq_by(answers, & &1["field_id"])) == length(answers)
  end

  defp valid?({"answers", _}), do: false
  defp valid?({"limit", n}), do: n in 1..50

  defp valid?({key, value})
       when key in ["pinned", "default", "notify_when_finished", "ultracode", "fast"],
       do: is_boolean(value)

  defp valid?({"ungrouped", value}), do: value == true

  defp valid?({key, value}) when key in ["title", "label"] do
    is_binary(value) and byte_size(value) in 1..128 and String.valid?(value) and
      (key == "title" or String.length(value) <= 80) and String.trim(value) != "" and
      not Regex.match?(~r/[\x00-\x1f\x7f]/, value)
  end

  defp valid?({"on", value}), do: is_boolean(value)

  defp valid?({"filter", value}), do: value in ~w(active attention ungrouped pinned)
  defp valid?({"clear", value}), do: is_boolean(value)
  defp valid?({key, value}) when key in ["archived", "automated"], do: is_boolean(value)

  defp valid?({"search", value}),
    do:
      is_binary(value) and byte_size(value) in 1..256 and String.valid?(value) and
        not String.contains?(value, <<0>>)

  # Count and repeats are the home's checks, answered with a sentence.
  defp valid?({"attach_ids", ids}) when is_list(ids) and length(ids) in 1..64,
    do: Enum.all?(ids, &(is_binary(&1) and Companion.attach_id?(&1)))

  defp valid?({"attach_ids", _}), do: false

  defp valid?({"extra_folders", ids}),
    do: is_list(ids) and length(ids) <= 32 and Enum.all?(ids, &valid?({"folder_id", &1}))

  defp valid?({"view", value}), do: value in ~w(file diff output)

  defp valid?({key, value}) when key in ["file_id", "directory_id"],
    do:
      is_binary(value) and byte_size(value) in 1..2048 and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp valid?({key, value}) when key in ["cursor", "before"],
    do:
      is_binary(value) and byte_size(value) in 1..1024 and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp valid?({"expected_rev", n}), do: n in 0..9_007_199_254_740_991

  defp valid?({k, n}) when k in ~w(binding_revision source_revision project_revision),
    do: n in 1..9_007_199_254_740_991

  defp valid?({"agent", value}), do: Harnesses.member?(value)
  defp valid?({"method", value}), do: value == "browser"

  # What a browser was sent back with, as it stands in the address.
  defp valid?({"query", value}),
    do:
      is_binary(value) and byte_size(value) in 1..8192 and
        Regex.match?(~r/\A[A-Za-z0-9._~%!$&'()*+,;=:@\/?-]+\z/, value)

  defp valid?({"text", value}), do: words?(value, 49_152)
  defp valid?({"reason", value}), do: words?(value, @reason_bytes)

  defp valid?({_key, value}),
    do: is_binary(value) and byte_size(value) <= 128 and Regex.match?(@id, value)

  defp words?(value, most) do
    is_binary(value) and byte_size(value) in 1..most and String.valid?(value) and
      not String.contains?(value, <<0>>) and String.trim(value) != ""
  end
end
