defmodule FermixCore.Companion.Timeline do
  @moduledoc """
  Durable, append-only timeline of a companion profile: the one conversation the
  phone (mobile channel) and the Mac (companion socket) both show.

  This timeline is intentionally separate from the mutable conversation context:
  compaction and `/new` may rewrite prompt history, but they cannot rewrite rows
  already synchronized to a client. The rows live in the `mobile_*` tables, whose
  names predate the companion socket.
  """

  alias FermixCore.Memory.Config
  alias FermixCore.Memory.Repo
  alias FermixCore.Plugins.CanonicalJson

  @request_ttl_seconds 86_400
  # How long a push lives, and so how old a row the start-up check resumes.
  @push_life_seconds 86_400
  # The wire types every sequence and cursor as u64; SQLite integers are i64.
  # No row can sit above this, so a larger cursor means the same as this one.
  @max_sqlite_integer 9_223_372_036_854_775_807
  @max_history_limit 200
  @default_history_limit 50
  @default_search_limit 20
  @default_recovery_limit 50
  @sha256 ~r/\A[0-9a-f]{64}\z/

  @type timeline_attrs :: %{
          required(:role) => String.t(),
          required(:content) => String.t(),
          optional(:kind) => String.t(),
          optional(:client_msg_id) => String.t() | nil,
          optional(:in_reply_to) => String.t() | nil,
          optional(:media_refs) => [map()],
          optional(:blocks) => [map()],
          optional(:metadata) => map() | nil,
          optional(:created_at) => DateTime.t()
        }

  @type request_status :: :running | :completed | :failed

  @typedoc "One media ref a row names, as `normalize_media_descriptor/2` gives it to a client."
  @type media :: %{
          server_seq: pos_integer(),
          ref: String.t(),
          sha256: String.t(),
          kind: String.t(),
          mime: String.t(),
          size_bytes: non_neg_integer(),
          filename: String.t() | nil,
          caption: String.t() | nil
        }

  @typedoc """
  The transport that claimed a request. A `"mobile"` claim names its
  Noise-authenticated device in `:authenticated_device_id`; a `"companion"`
  claim names none, because the 0600 socket is its authentication.
  """
  @type transport :: String.t()

  @spec append(String.t(), timeline_attrs(), keyword()) ::
          {:ok, Repo.mobile_timeline_row()} | {:error, term()}
  def append(profile_id, attrs, opts \\ []) when is_binary(profile_id) and is_map(attrs) do
    attrs
    |> Map.merge(profile_selector(profile_id, opts))
    |> Repo.append_mobile_timeline(repo_opts(opts))
  end

  @spec append_client_message(String.t(), String.t(), map(), keyword()) ::
          {:ok, {:created | :existing, Repo.mobile_timeline_row()}} | {:error, term()}
  def append_client_message(profile_id, client_msg_id, attrs, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(attrs) do
    attrs
    |> Map.merge(profile_selector(profile_id, opts))
    |> Map.put(:role, "user")
    |> Map.put(:client_msg_id, client_msg_id)
    |> Repo.append_mobile_client_message(repo_opts(opts))
  end

  @spec append_proactive(String.t(), String.t(), timeline_attrs(), keyword()) ::
          {:ok, {:created | :existing, Repo.mobile_timeline_row()}} | {:error, term()}
  def append_proactive(profile_id, dedupe_key, attrs, opts \\ [])
      when is_binary(profile_id) and is_binary(dedupe_key) and is_map(attrs) do
    attrs
    |> Map.merge(profile_selector(profile_id, opts))
    |> Map.put(:proactive_key, dedupe_key)
    |> Repo.append_mobile_proactive(repo_opts(opts))
  end

  @doc """
  One page of a profile's timeline, oldest first. `:after_seq` (default 0)
  pages forward and answers `next_after_seq`; `:before_seq` pages backward
  from it and answers `next_before_seq` only when an older row exists. The two
  cursors exclude each other. A cursor past every row pages from the newest
  row a timeline can hold.
  """
  @spec history_page(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def history_page(profile_id, opts \\ []) when is_binary(profile_id) do
    limit = Keyword.get(opts, :limit, @default_history_limit)

    with {:ok, cursor} <- history_cursor(opts),
         :ok <- validate_history_limit(limit) do
      fetch_history(profile_selector(profile_id, opts), cursor, limit, repo_opts(opts))
    end
  end

  @doc """
  Full-text search of a profile's timeline, newest first, below `:before_seq`
  when given, at most `:limit` hits (default 20). The query is user text; a
  query with no searchable word matches nothing.
  """
  @spec search(String.t(), String.t(), keyword()) ::
          {:ok, Repo.mobile_search_page()} | {:error, term()}
  def search(profile_id, query, opts \\ []) when is_binary(profile_id) and is_binary(query) do
    before_seq = Keyword.get(opts, :before_seq)
    limit = Keyword.get(opts, :limit, @default_search_limit)

    with :ok <- validate_before_seq(before_seq),
         :ok <- validate_history_limit(limit) do
      Repo.search_mobile_timeline(
        profile_selector(profile_id, opts),
        query,
        clamp_optional(before_seq),
        limit,
        repo_opts(opts)
      )
    end
  end

  @spec history_head(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def history_head(profile_id, opts \\ []) when is_binary(profile_id) do
    Repo.mobile_history_head(profile_selector(profile_id, opts), repo_opts(opts))
  end

  @spec media_descriptor(String.t(), String.t(), keyword()) ::
          {:ok, Repo.mobile_media_descriptor()}
          | {:error, :not_found | {:invalid_media_ref, String.t()} | term()}
  def media_descriptor(profile_id, ref, opts \\ [])
      when is_binary(profile_id) and is_binary(ref) do
    with :ok <- validate_media_ref(ref) do
      Repo.get_mobile_media_descriptor(profile_selector(profile_id, opts), ref, repo_opts(opts))
    end
  end

  @doc """
  The media a `media_descriptor/3` answer describes, as either companion
  transport hands it to a client: the row's `server_seq`, and the ref's `ref`,
  `sha256` (the ref itself when the row names none), `kind`, `mime`,
  `size_bytes`, `filename` and `caption` (`nil` when the row names none), held
  to `ref`. A descriptor in any other shape is
  `{:error, :invalid_media_descriptor}`.
  """
  @spec normalize_media_descriptor(term(), String.t()) ::
          {:ok, media()} | {:error, :invalid_media_descriptor}
  def normalize_media_descriptor(descriptor, ref) when is_map(descriptor) and is_binary(ref) do
    server_seq = descriptor_value(descriptor, :server_seq)
    media = descriptor_value(descriptor, :media)

    with true <- is_integer(server_seq) and server_seq > 0,
         true <- is_map(media),
         {:ok, fields} <- media_fields(media, ref) do
      {:ok, Map.put(fields, :server_seq, server_seq)}
    else
      false -> {:error, :invalid_media_descriptor}
      {:error, _reason} = error -> error
    end
  end

  def normalize_media_descriptor(_descriptor, ref) when is_binary(ref),
    do: {:error, :invalid_media_descriptor}

  @doc """
  Store one link preview on its row (`url`, `site`, `title`, an optional
  `description`, and optional `image` and `icon` media descriptors). The row's
  history carries it from then on, and `media_descriptor/3` serves its image
  and icon.
  """
  @spec attach_link_preview(String.t(), pos_integer(), map(), keyword()) ::
          {:ok, Repo.mobile_timeline_row()} | {:error, term()}
  def attach_link_preview(profile_id, server_seq, preview, opts \\ [])
      when is_binary(profile_id) and is_integer(server_seq) and server_seq > 0 and
             is_map(preview) do
    Repo.attach_mobile_link_preview(
      profile_selector(profile_id, opts),
      server_seq,
      preview,
      repo_opts(opts)
    )
  end

  @doc """
  Keep, on the user's row that answered an approval card, the card and how it
  ended (`Companion.Protocol.validate_answered_approval/1`): the row's history
  message names it from then on, and a search finds the row no more, since its
  text is only the command that answered.
  """
  @spec record_answered_approval(String.t(), pos_integer(), map(), keyword()) ::
          {:ok, Repo.mobile_timeline_row()} | {:error, term()}
  def record_answered_approval(profile_id, server_seq, answer, opts \\ [])
      when is_binary(profile_id) and is_integer(server_seq) and server_seq > 0 and
             is_map(answer) do
    Repo.record_mobile_answered_approval(
      profile_selector(profile_id, opts),
      server_seq,
      answer,
      repo_opts(opts)
    )
  end

  @doc """
  Move the profile's read frontier to `reported_seq`, never backward and never
  past the newest row: a frontier ahead of the timeline would mark every later
  row read before it exists.
  """
  @spec advance_read_frontier(String.t(), non_neg_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def advance_read_frontier(profile_id, reported_seq, opts \\ [])
      when is_binary(profile_id) and is_integer(reported_seq) and reported_seq >= 0 do
    Repo.advance_mobile_read_frontier(
      profile_selector(profile_id, opts),
      clamp_cursor(reported_seq),
      now(opts),
      repo_opts(opts)
    )
  end

  @spec read_frontier(String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def read_frontier(profile_id, opts \\ []) when is_binary(profile_id) do
    Repo.get_mobile_read_frontier(profile_selector(profile_id, opts), repo_opts(opts))
  end

  @doc """
  Move the profile's push cursor (NOTIFY_ON_ACKNOWLEDGEMENT §3.4: the newest
  row whose push was decided, its push task finished or the row written with
  the phone channel switched off) to `server_seq`, never back and never past
  the newest row.
  """
  @spec advance_push_cursor(String.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def advance_push_cursor(profile_id, server_seq, opts \\ []) when is_binary(profile_id) do
    with :ok <- validate_push_seq(server_seq) do
      Repo.advance_mobile_push_cursor(
        profile_selector(profile_id, opts),
        server_seq,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec push_cursor(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def push_cursor(profile_id, opts \\ []) when is_binary(profile_id) do
    Repo.get_mobile_push_cursor(profile_selector(profile_id, opts), repo_opts(opts))
  end

  @doc """
  The profiles with a phone timeline, by name, at most `limit`: the ones the
  start-up check looks at (NOTIFY_ON_ACKNOWLEDGEMENT §3.4).
  """
  @spec profiles(pos_integer(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def profiles(limit, opts \\ []) when is_integer(limit) and limit > 0 and is_list(opts) do
    Repo.mobile_profiles(owner_selector(opts), limit, repo_opts(opts))
  end

  @doc """
  The row whose push the start-up check resumes (NOTIFY_ON_ACKNOWLEDGEMENT
  §3.4, `MobileSql.push_resume_row/3`): the newest row a push could be for,
  above the push cursor and the read frontier and younger than a day (the
  life of a push) at `:now`; or nil.
  """
  @spec push_resume_row(String.t(), keyword()) :: {:ok, pos_integer() | nil} | {:error, term()}
  def push_resume_row(profile_id, opts \\ []) when is_binary(profile_id) do
    since = DateTime.add(now(opts), -@push_life_seconds, :second)
    Repo.mobile_push_resume_row(profile_selector(profile_id, opts), since, repo_opts(opts))
  end

  @doc """
  Claim `client_msg_id` for 24 hours before anything runs. The claim records
  the boot that holds it, `:runner_epoch` (required): only that boot ever
  starts it (`start_client_request/4`). A resend of the same request is a
  `:duplicate` and changes nothing, the boot that holds it included.
  """
  @spec claim_client_request(String.t(), String.t(), String.t(), term(), keyword()) ::
          {:ok, {:claimed | :duplicate | :conflict, Repo.mobile_client_request_row()}}
          | {:error, term()}
  def claim_client_request(profile_id, client_msg_id, request_type, payload, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_binary(request_type) do
    claimed_at = now(opts)

    with {:ok, claimant} <- claimant(opts),
         {:ok, runner_epoch} <- required_option(opts, :runner_epoch),
         {:ok, payload_digest} <- CanonicalJson.digest(payload) do
      Repo.claim_mobile_client_request(
        profile_selector(profile_id, opts),
        Map.merge(claimant, %{
          client_msg_id: client_msg_id,
          request_type: request_type,
          payload: payload,
          payload_digest: payload_digest,
          runner_epoch: runner_epoch,
          claimed_at: claimed_at,
          expires_at: DateTime.add(claimed_at, @request_ttl_seconds, :second)
        }),
        repo_opts(opts)
      )
    end
  end

  @spec get_client_request(String.t(), String.t(), keyword()) ::
          {:ok, Repo.mobile_client_request_row()} | {:error, :not_found | term()}
  def get_client_request(profile_id, client_msg_id, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) do
    Repo.get_mobile_client_request(
      profile_selector(profile_id, opts),
      client_msg_id,
      repo_opts(opts)
    )
  end

  @doc """
  Record a cancel on a request before it settles. `:marked` means the mark is
  on the request: a request not yet handed to the queue never is, and boot
  recovery ends it as cancelled instead of running it. `:settled` means it had
  already ended, and nothing changed.
  """
  @spec cancel_client_request(String.t(), String.t(), keyword()) ::
          {:ok, {:marked | :settled, Repo.mobile_client_request_row()}}
          | {:error, :not_found | term()}
  def cancel_client_request(profile_id, client_msg_id, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) do
    Repo.cancel_mobile_client_request(
      profile_selector(profile_id, opts),
      client_msg_id,
      now(opts),
      repo_opts(opts)
    )
  end

  @doc """
  Record a cancel on every unsettled request a device claimed, as its
  revocation does, and answer the requests it marked.
  """
  @spec cancel_device_requests(String.t(), keyword()) ::
          {:ok, [Repo.mobile_client_request_row()]} | {:error, term()}
  def cancel_device_requests(device_id, opts \\ [])
      when is_binary(device_id) and device_id != "" do
    Repo.cancel_mobile_device_requests(
      owner_selector(opts),
      device_id,
      now(opts),
      repo_opts(opts)
    )
  end

  @doc """
  Start the next attempt of a request under this boot's `runner_epoch`.

  A request that never started a turn has had no effect, so it starts
  whichever boot of this engine claimed it, and one this boot ran whose runner
  died (`abandon_client_request/4`) starts again. A turn another boot started
  (a request running there, or released after its turn began), and a request
  that names no boot of this engine (written before claims recorded one, or
  released by a move or a restore, `record_boot_primary_epoch/2`), may have
  run in part or in full, so it is never started: it is settled once,
  `:settled_cancelled` (status `failed`) when it carried a cancel and
  `:settled_uncertain` otherwise, recording the word `uncertain_after_restart`;
  every start after that answers its status. Its claim stays, so a resend of
  its id is a duplicate that never runs. `:active` is a request already
  running under this boot; a `:completed` or `:failed` one ended.
  """
  @spec start_client_request(String.t(), String.t(), String.t(), keyword()) ::
          {:ok,
           {:started
            | :active
            | :completed
            | :failed
            | :uncertain
            | :settled_uncertain
            | :settled_cancelled, Repo.mobile_client_request_row()}}
          | {:error, term()}
  def start_client_request(profile_id, client_msg_id, runner_epoch, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_binary(runner_epoch) do
    with :ok <- validate_nonempty(runner_epoch, :runner_epoch) do
      Repo.start_mobile_client_request(
        profile_selector(profile_id, opts),
        client_msg_id,
        runner_epoch,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @doc """
  Requests the named `:transport` claimed that a boot must recover: every one
  still accepted, and every one running under another boot. Recovery starts
  each (`start_client_request/4`), which runs the ones that may not have run
  and settles the rest.
  """
  @spec recoverable_client_requests(String.t(), keyword()) ::
          {:ok, [Repo.mobile_client_request_row()]} | {:error, term()}
  def recoverable_client_requests(runner_epoch, opts \\ []) when is_binary(runner_epoch) do
    limit = Keyword.get(opts, :limit, @default_recovery_limit)

    with :ok <- validate_nonempty(runner_epoch, :runner_epoch),
         :ok <- validate_recovery_limit(limit),
         {:ok, transport} <- transport_option(opts) do
      Repo.get_recoverable_mobile_client_requests(
        Map.put(owner_selector(opts), :transport, transport),
        runner_epoch,
        limit,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @doc """
  Record the primary epoch the named `:transport`'s requests boot at, against
  the one its last boot recorded (M75). The epoch counts the engines this home
  has been: it rises on a move to another host and on a restore from a
  snapshot. A different one is another engine, so every request of the
  transport still accepted or running is released from its boot in the same
  transaction (`{:moved, previous, released}`), and its next start settles it.
  The first epoch recorded releases nothing (`:recorded`).
  """
  @spec record_boot_primary_epoch(pos_integer(), keyword()) ::
          {:ok, :recorded | :unchanged | {:moved, pos_integer(), non_neg_integer()}}
          | {:error, term()}
  def record_boot_primary_epoch(primary_epoch, opts \\ []) when is_list(opts) do
    with :ok <- validate_primary_epoch(primary_epoch),
         {:ok, transport} <- transport_option(opts) do
      Repo.record_mobile_boot_primary_epoch(
        Map.put(owner_selector(opts), :transport, transport),
        primary_epoch,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec settle_client_request(String.t(), String.t(), request_status(), map(), keyword()) ::
          {:ok, Repo.mobile_client_request_row()} | {:error, term()}
  def settle_client_request(profile_id, client_msg_id, status, fields, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(fields) do
    with {:ok, normalized_status} <- normalize_request_status(status),
         {:ok, attempt} <- required_attempt(fields) do
      Repo.settle_mobile_client_request(
        profile_selector(profile_id, opts),
        client_msg_id,
        normalized_status,
        Map.put(fields, :attempt, attempt),
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec append_client_output(
          String.t(),
          String.t(),
          non_neg_integer(),
          String.t(),
          map(),
          keyword()
        ) ::
          {:ok, {:created | :existing, Repo.mobile_timeline_row()}} | {:error, term()}
  def append_client_output(profile_id, client_msg_id, attempt, output_key, attrs, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(attrs) do
    with :ok <- validate_attempt(attempt),
         :ok <- validate_nonempty(output_key, :output_key) do
      Repo.append_mobile_client_output(
        profile_selector(profile_id, opts),
        client_msg_id,
        attempt,
        output_key,
        attrs,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec complete_client_request(String.t(), String.t(), non_neg_integer(), map(), keyword()) ::
          {:ok, Repo.mobile_client_request_row()} | {:error, term()}
  def complete_client_request(profile_id, client_msg_id, attempt, fields, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(fields) do
    with :ok <- validate_attempt(attempt) do
      Repo.complete_mobile_client_request(
        profile_selector(profile_id, opts),
        client_msg_id,
        attempt,
        fields,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec fail_client_request(String.t(), String.t(), non_neg_integer(), map(), keyword()) ::
          {:ok, Repo.mobile_client_request_row()} | {:error, term()}
  def fail_client_request(profile_id, client_msg_id, attempt, fields, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(fields) do
    with :ok <- validate_attempt(attempt) do
      settle_client_request(
        profile_id,
        client_msg_id,
        :failed,
        Map.put(fields, :attempt, attempt),
        opts
      )
    end
  end

  @doc """
  Release a running attempt whose runner died without settling it.

  Returns the claim to `accepted`, still held by this boot, so a resend or
  this boot's recovery scan starts the next attempt, instead of a wedged
  `running` row that answers every resend as an already-running duplicate.
  Another boot settles it `uncertain` instead.
  """
  @spec abandon_client_request(String.t(), String.t(), non_neg_integer(), keyword()) ::
          {:ok, Repo.mobile_client_request_row()} | {:error, term()}
  def abandon_client_request(profile_id, client_msg_id, attempt, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) do
    with :ok <- validate_attempt(attempt) do
      Repo.abandon_mobile_client_request(
        profile_selector(profile_id, opts),
        client_msg_id,
        attempt,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec append_client_response(String.t(), String.t(), non_neg_integer(), map(), keyword()) ::
          {:ok, {:created | :existing, Repo.mobile_timeline_row()}} | {:error, term()}
  def append_client_response(profile_id, client_msg_id, attempt, attrs, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(attrs) do
    with :ok <- validate_attempt(attempt) do
      Repo.append_mobile_client_response(
        profile_selector(profile_id, opts),
        client_msg_id,
        attempt,
        attrs,
        now(opts),
        repo_opts(opts)
      )
    end
  end

  @spec update_client_message(String.t(), String.t(), non_neg_integer(), map(), keyword()) ::
          {:ok, Repo.mobile_timeline_row()} | {:error, term()}
  def update_client_message(profile_id, client_msg_id, attempt, attrs, opts \\ [])
      when is_binary(profile_id) and is_binary(client_msg_id) and is_map(attrs) do
    with :ok <- validate_attempt(attempt),
         :ok <- validate_update_attrs(attrs) do
      Repo.update_mobile_client_message(
        profile_selector(profile_id, opts),
        client_msg_id,
        attempt,
        attrs,
        repo_opts(opts)
      )
    end
  end

  defp profile_selector(profile_id, opts) do
    Map.put(owner_selector(opts), :profile_id, profile_id)
  end

  defp owner_selector(opts) do
    %{
      agent_id: Config.agent_id(opts),
      owner_id: Config.owner_id(opts)
    }
  end

  defp repo_opts(opts), do: [server: Config.repo_server(opts)]
  defp now(opts), do: Keyword.get(opts, :now, DateTime.utc_now())

  defp validate_push_seq(value) when is_integer(value) and value > 0, do: :ok
  defp validate_push_seq(value), do: {:error, {:invalid_server_seq, value}}

  defp validate_after_seq(value) when is_integer(value) and value >= 0, do: :ok
  defp validate_after_seq(value), do: {:error, {:invalid_after_seq, value}}

  defp validate_before_seq(nil), do: :ok
  defp validate_before_seq(value) when is_integer(value) and value > 0, do: :ok
  defp validate_before_seq(value), do: {:error, {:invalid_before_seq, value}}

  defp history_cursor(opts) do
    case {Keyword.fetch(opts, :after_seq), Keyword.fetch(opts, :before_seq)} do
      {{:ok, _after}, {:ok, _before}} ->
        {:error, :conflicting_history_cursors}

      {:error, {:ok, before}} ->
        with :ok <- validate_before_seq(before), do: {:ok, {:before, clamp_cursor(before)}}

      {{:ok, after_seq}, :error} ->
        with :ok <- validate_after_seq(after_seq), do: {:ok, {:after, after_seq}}

      {:error, :error} ->
        {:ok, {:after, 0}}
    end
  end

  defp clamp_cursor(seq), do: min(seq, @max_sqlite_integer)

  defp clamp_optional(nil), do: nil
  defp clamp_optional(seq), do: clamp_cursor(seq)

  # An empty page answers the cursor it was asked for, even one past the
  # range a row can have.
  defp fetch_history(selector, {:after, after_seq}, limit, repo_opts) do
    with {:ok, page} <-
           Repo.get_mobile_history(selector, clamp_cursor(after_seq), limit, repo_opts) do
      {:ok, %{page | next_after_seq: max(page.next_after_seq, after_seq)}}
    end
  end

  defp fetch_history(selector, {:before, before_seq}, limit, repo_opts),
    do: Repo.get_mobile_history_before(selector, before_seq, limit, repo_opts)

  defp claimant(opts) do
    with {:ok, transport} <- transport_option(opts) do
      claimant(transport, opts)
    end
  end

  defp claimant("mobile", opts) do
    with {:ok, device_id} <- required_option(opts, :authenticated_device_id) do
      {:ok, %{transport: "mobile", authenticated_device_id: device_id}}
    end
  end

  defp claimant("companion", opts) do
    case Keyword.fetch(opts, :authenticated_device_id) do
      :error -> {:ok, %{transport: "companion"}}
      {:ok, device_id} -> {:error, {:invalid_option, :authenticated_device_id, device_id}}
    end
  end

  defp transport_option(opts) do
    case Keyword.fetch(opts, :transport) do
      {:ok, transport} when transport in ["mobile", "companion"] -> {:ok, transport}
      {:ok, other} -> {:error, {:invalid_option, :transport, other}}
      :error -> {:error, {:missing_option, :transport}}
    end
  end

  defp validate_history_limit(value)
       when is_integer(value) and value > 0 and value <= @max_history_limit,
       do: :ok

  defp validate_history_limit(value), do: {:error, {:invalid_history_limit, value}}

  defp validate_media_ref(ref) do
    if Regex.match?(@sha256, ref), do: :ok, else: {:error, {:invalid_media_ref, ref}}
  end

  defp media_fields(media, ref) do
    fields = %{
      ref: descriptor_value(media, :ref),
      sha256: descriptor_value(media, :sha256) || ref,
      kind: descriptor_value(media, :kind),
      mime: descriptor_value(media, :mime),
      size_bytes: descriptor_value(media, :size_bytes),
      filename: descriptor_value(media, :filename),
      caption: descriptor_value(media, :caption)
    }

    with :ok <- validate_media_fields(fields, ref) do
      {:ok, fields}
    end
  end

  defp validate_media_fields(fields, ref) do
    valid_required =
      fields.ref == ref and fields.sha256 == ref and nonempty?(fields.kind) and
        nonempty?(fields.mime) and is_integer(fields.size_bytes) and fields.size_bytes >= 0

    if valid_required and optional_nonempty?(fields.filename) and
         optional_nonempty?(fields.caption),
       do: :ok,
       else: {:error, :invalid_media_descriptor}
  end

  defp nonempty?(value), do: is_binary(value) and value != ""
  defp optional_nonempty?(nil), do: true
  defp optional_nonempty?(value), do: nonempty?(value)

  # A descriptor the store answers is atom-keyed around string-keyed media; a
  # transport's stand-in may key either way.
  defp descriptor_value(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp validate_recovery_limit(value)
       when is_integer(value) and value > 0 and value <= @max_history_limit,
       do: :ok

  defp validate_recovery_limit(value), do: {:error, {:invalid_recovery_limit, value}}

  defp validate_primary_epoch(value) when is_integer(value) and value > 0, do: :ok
  defp validate_primary_epoch(value), do: {:error, {:invalid_field, :primary_epoch, value}}

  defp validate_attempt(value) when is_integer(value) and value >= 0, do: :ok
  defp validate_attempt(value), do: {:error, {:invalid_attempt, value}}

  defp required_attempt(fields) do
    case Map.fetch(fields, :attempt) do
      {:ok, attempt} -> with :ok <- validate_attempt(attempt), do: {:ok, attempt}
      :error -> {:error, {:missing_field, :attempt}}
    end
  end

  defp required_option(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> with :ok <- validate_nonempty(value, key), do: {:ok, value}
      :error -> {:error, {:missing_option, key}}
    end
  end

  defp validate_nonempty(value, _key) when is_binary(value) and value != "", do: :ok
  defp validate_nonempty(value, key), do: {:error, {:invalid_field, key, value}}

  defp validate_update_attrs(attrs) do
    allowed = MapSet.new([:content, :media_refs, :metadata])

    case Enum.find(Map.keys(attrs), &(not MapSet.member?(allowed, &1))) do
      nil -> :ok
      key -> {:error, {:invalid_update_field, key}}
    end
  end

  defp normalize_request_status(status) when status in [:running, :completed, :failed] do
    {:ok, Atom.to_string(status)}
  end

  defp normalize_request_status(status) when status in ["running", "completed", "failed"] do
    {:ok, status}
  end

  defp normalize_request_status(status), do: {:error, {:invalid_request_status, status}}
end
