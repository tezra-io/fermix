defmodule FermixChannels.Mobile.Push do
  @moduledoc """
  Tells the owner's phones of a row they have not read, or an approval that
  waits for them, phone by phone (M99 §6).

  **Who is pushed: by evidence, in two steps** (NOTIFY_ON_ACKNOWLEDGEMENT
  draft 2). Each registered phone (one with a `push_token`) is decided by
  `phone_decision/3`: nobody is pushed for a row the profile has read (its
  read frontier covers the row); a phone whose connection has acknowledged
  the row is skipped; a phone with a connection that has not is held; any
  other phone is pushed at once. When a phone was held, the same call waits
  once, until `@hold_ms` after the first decision (`:wait` is handed the
  milliseconds left, `:now_ms` is the clock): what the first step took is not
  waited again, and a first step that took longer than the hold, a relay
  retrying another phone, delays the second until it returns. It then decides
  the held phones alone again, a connection that still has not acknowledged
  the row being read as a push: a connection by itself skips nobody, and a
  connection that ends takes its acknowledgements with it
  (`DeviceRegistry.acked/2`). A phone pushed in the first step is never
  pushed in the second.

  An approval, which a phone cannot acknowledge, takes the same two steps:
  a phone with no connection is pushed at once, and a held one 5 s later if
  the approval still waits (`Companion.Approvals.waiting/3`), for what it has
  left; a check that fails pushes them and is logged.

  Every read is settled before any credential is loaded or any push service
  reached. Each step that decides a phone says so in one log line: its kind,
  the row's number, and how many phones were pushed, held, had acknowledged
  it, or were skipped as read or answered; never a text or an address. A
  step with no registered phone decides nothing and logs nothing. A read
  that fails ends the call with `{:push_undecided, reason}`, so the caller can
  tell a decision that was never made from one whose sends failed.

  **Which way.** One route per phone, by what it registered; never both, and
  never a second try through the other:
  - a phone holding a subscription (`push_service` set) goes through Fermix's
    push relay (`PushRelay`, in `Push.RelayLeg`): a row's push lives a day at
    Google, an approval's as long as the approval waits;
  - a phone holding only a token, whose platform is `ios` or `nil` (a phone
    paired before pairing recorded a platform was an iPhone), goes through
    APNs, its preview encrypted for that phone alone;
  - any other phone, an Android phone holding an older app's token, is
    refused by name with a typed reason in the log: it holds no subscription.

  **The APNs config is the APNs route's alone.** APNs off: iPhones are not
  sent, and subscribed phones still are; `:disabled` means APNs is off and no
  away phone holds a subscription. A config that does not resolve fails each
  away iPhone with the config's reason, said once in the log, and subscribed
  phones are still sent; with no away iPhone to send, it changes no answer.

  **An approval** is announced with no content but its id: through APNs the
  encrypted object holds the `approval_id` and a null preview, and the alert
  is a fixed string; through the relay the message names its kind and the
  `approval_id`, and carries neither a row number nor text. The id is what
  lets a phone that already announced the card, a connected one pushed in the
  second step, show nothing, as it does for a row it already notified.

  **What the relay said** of itself in a leg (`Push.RelayLeg`) is told to the
  phone channel's `DeviceRegistry`, which holds whether the relay can be
  reached for the channel's status and Doctor.

  At most `max_devices/0` registered phones are traversed. Each phone sent to
  gets one `[:fermix, :channel, :push]` event; `sent` counts the phones of both
  routes, and any phone that failed makes the answer `{:push_failed, failures}`,
  each a device id and a typed reason.
  """

  require Logger

  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.DeviceStore.Device
  alias FermixChannels.Mobile.Identity
  alias FermixChannels.Mobile.Push.Config
  alias FermixChannels.Mobile.Push.PigeonDispatcher
  alias FermixChannels.Mobile.Push.RelayLeg
  alias FermixChannels.Mobile.PushRelay
  alias FermixChannels.Mobile.WebPush.Payload
  alias FermixChannels.Telemetry
  alias FermixCore.Coding.Protocol, as: CodingProtocol
  alias FermixCore.Companion.Timeline
  alias Pigeon.APNS.Notification

  @info "fermix-push-v1"
  @nonce_bytes 12
  @tag_bytes 16
  @max_payload_bytes 4_096
  @max_preview_bytes 1_048_576
  @max_devices 64
  @zero_key <<0::256>>
  # A row's push lives a day at Google. An approval's lives as long as the
  # approval waits, at most a day: the caller's `ttl_s`, or 300 s, the longest
  # fixed wait (a soul change; a sandbox confirm waits 60 s,
  # `Companion.Output`), since an alert after the approval expired is noise.
  @row_ttl_s 86_400
  @max_ttl_s 86_400
  @approval_ttl_s 300
  # Past `PushRelay.send/4`'s own worst case, about 75 s.
  @relay_timeout_ms 90_000

  # How long a phone with a connection is held before it is decided again.
  # U1 (2026-12-11, mobile data): a connected phone's ack reached the engine
  # within 239 ms of its row.
  @hold_ms 5_000

  @type delivery_status ::
          %{
            status: :disabled | :no_registered_devices | :unconfigured_platform | :sent,
            sent: non_neg_integer()
          }
          | %{status: :suppressed, reason: :acked | :read | :answered, sent: 0}

  @typedoc "One phone's decision for one row (`phone_decision/3`)."
  @type phone_decision :: :read | :acked | :hold | :push

  @typedoc "A phone's connection: none, or the highest row it acknowledged."
  @type connection :: :none | non_neg_integer()

  @doc "Maximum APNs JSON payload size accepted by the v1 contract."
  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: @max_payload_bytes

  @doc "Maximum paired-device count traversed by one push delivery."
  @spec max_devices() :: pos_integer()
  def max_devices, do: @max_devices

  @doc "Derive one device push key from the paired X25519 identities."
  @spec derive_key(binary(), binary(), binary()) :: {:ok, binary()} | {:error, term()}
  def derive_key(gateway_private, device_public, salt) do
    with :ok <- binary_size(:gateway_private_key, gateway_private, 32),
         :ok <- binary_size(:device_public_key, device_public, 32),
         :ok <- binary_size(:apns_key_salt, salt, 32),
         {:ok, shared} <- x25519(gateway_private, device_public) do
      prk = :crypto.mac(:hmac, :sha256, salt, shared)
      {:ok, :crypto.mac(:hmac, :sha256, prk, @info <> <<1>>)}
    end
  end

  @doc """
  Build one E2E preview notification for a registered paired device;
  `{:approval, approval_id}` in place of the preview builds the approval one,
  which holds the approval's id and no content.
  """
  @spec build_notification(
          Device.t(),
          binary(),
          String.t(),
          String.t() | {:approval, String.t()} | {:code, String.t(), pos_integer()},
          String.t(),
          keyword()
        ) ::
          {:ok, Notification.t()} | {:error, term()}
  def build_notification(device, gateway_private, profile_id, preview_text, topic, opts \\ [])

  def build_notification(
        %Device{} = device,
        gateway_private,
        profile_id,
        preview_text,
        topic,
        opts
      )
      when is_list(opts) do
    with :ok <- validate_device(device),
         :ok <- validate_profile(profile_id),
         :ok <- validate_preview(preview_text),
         :ok <- validate_topic(topic),
         {:ok, key} <- derive_key(gateway_private, device.noise_pk, device.apns_key_salt),
         {:ok, inner, alert} <- choose_payload(profile_id, preview_text),
         {:ok, nonce} <- nonce(opts),
         {:ok, encrypted} <- encrypt(key, nonce, inner),
         {:ok, payload} <- outer_payload(alert, nonce, encrypted),
         :ok <- validate_payload_size(payload) do
      {:ok,
       %Notification{
         device_token: device.push_token,
         topic: topic,
         payload: payload,
         push_type: "alert"
       }}
    end
  end

  def build_notification(device, _private, _profile, _preview, _topic, _opts),
    do: {:error, {:invalid_push_device, device}}

  @doc """
  One phone's decision for one row (moduledoc): `:read` when the read
  frontier covers the row, `:acked` when the phone's connection acknowledged
  it, `:hold` when the phone has a connection that has not, `:push` when it
  has none. The second step reads `:hold` as `:push`.
  """
  @spec phone_decision(non_neg_integer(), pos_integer(), connection()) ::
          {:ok, phone_decision()} | {:error, term()}
  def phone_decision(read_frontier, server_seq, connection) do
    with :ok <- validate_read_frontier(read_frontier),
         :ok <- validate_server_seq(server_seq),
         :ok <- validate_connection(connection) do
      {:ok, decide(read_frontier, server_seq, connection)}
    end
  end

  @doc """
  Tell the owner's phones of an unread timeline row, in the two steps of the
  moduledoc; it returns once the second step, if any, has run.
  """
  @spec notify(String.t(), pos_integer(), String.t(), keyword()) ::
          {:ok, delivery_status()} | {:error, term()}
  def notify(profile_id, server_seq, preview_text, opts \\ []) when is_list(opts) do
    with :ok <- validate_profile(profile_id),
         :ok <- validate_server_seq(server_seq),
         :ok <- validate_preview(preview_text) do
      fields = %{
        kind: :message,
        profile_id: profile_id,
        server_seq: server_seq,
        approval_id: nil,
        preview_text: preview_text
      }

      two_steps(%{fields: fields, ttl_s: @row_ttl_s}, opts)
    end
  end

  @doc """
  Tell the owner's phones, with no content but its id, that the approval
  `approval_id` waits, in the two steps of the moduledoc. `ttl_s:` is how long
  the approval waits, and so how long its push through the relay lives: at
  most a day, 300 s when not given; the second step's push lives what is
  left.
  """
  @spec notify_approval(String.t(), String.t(), keyword()) ::
          {:ok, delivery_status()} | {:error, term()}
  def notify_approval(profile_id, approval_id, opts) when is_list(opts) do
    with :ok <- validate_profile(profile_id),
         :ok <- nonempty_text(:approval_id, approval_id, 255),
         {:ok, ttl_s} <- approval_ttl(opts) do
      fields = %{
        kind: :approval,
        profile_id: profile_id,
        server_seq: nil,
        approval_id: approval_id,
        preview_text: nil
      }

      two_steps(%{fields: fields, ttl_s: ttl_s}, opts)
    end
  end

  @doc "Opaque pairing identity, independent of relay registration and key rotation for push."
  @spec pairing(Device.t()) :: String.t()
  def pairing(%Device{
        device_id: id,
        noise_pk: <<_::256>> = key,
        created_at: %DateTime{} = created
      }) do
    CodingProtocol.digest(%{
      device: id,
      noise: key,
      enrolled: DateTime.to_unix(created, :microsecond)
    })
  end

  @doc "One exact Code delivery. No chat cursor, other device or implicit transport retry."
  @spec notify_code(map(), keyword()) ::
          :accepted | :disabled | :revoked | :rejected | {:retry, non_neg_integer()}
  def notify_code(delivery, opts \\ [])

  def notify_code(%{device: device, pairing: stamp, notice_id: id, revision: rev}, opts)
      when is_binary(device) and is_binary(stamp) and is_list(opts) do
    list = Keyword.get(opts, :list_devices, &DeviceStore.list/0)

    with {:ok, _} <- Payload.code(id, rev),
         {:ok, devices} when is_list(devices) <- call_dependency(:list_devices, list, []),
         [%Device{kind: :phone, code_notices: 1} = phone] <-
           Enum.filter(devices, &(&1.device_id == device)),
         true <- pairing(phone) == stamp do
      deliver_code(phone, id, rev, opts)
    else
      {:error, :invalid_reference} -> :rejected
      {:error, _store} -> {:retry, 0}
      _ -> :revoked
    end
  end

  defp deliver_code(phone, id, rev, opts) do
    apns = apns_config(opts)
    devices = if registered?(phone), do: [phone], else: []

    case routes(devices, apns) do
      %{relay: [target]} ->
        deps = opts |> Keyword.put_new(:relay_send, &PushRelay.send_once/4) |> relay_deps()
        RelayLeg.code(target, id, rev, @row_ttl_s, deps)

      %{apns: [target]} ->
        code_apns(apns, target, id, rev, opts)

      _ ->
        :disabled
    end
  end

  defp code_apns({:ok, config}, phone, id, rev, opts) do
    case send_apns([phone], config, "main", {:code, id, rev}, opts) do
      {:ok, %{sent: 1}} ->
        :accepted

      {:error, {:push_failed, [%{reason: reason}]}}
      when reason in [
             :service_unavailable,
             :too_many_requests,
             :internal_server_error,
             :shutdown,
             :timeout,
             :missing_response
           ] ->
        {:retry, 0}

      {:error, {:push_dispatch_failed, _}} ->
        {:retry, 0}

      {:error, _reason} ->
        :rejected
    end
  end

  defp code_apns({:error, _}, _, _, _, _), do: :disabled

  # The first step at once, and the second after the one wait, only when a
  # phone was held (moduledoc).
  defp two_steps(push, opts) do
    held_from = now_ms(opts)

    with {:ok, first, held} <- step(:first, push, opts) do
      second_step(first, held, push, held_from, opts)
    end
  end

  defp second_step(first, [], _push, _held_from, _opts), do: first

  defp second_step(first, held, push, held_from, opts) do
    :ok = hold_rest(held_from, opts)

    with {:ok, second, _none_held} <- step({:second, held}, push, opts) do
      combine_steps(first, second)
    end
  end

  # The rest of the one hold, counted from the first decision: what the first
  # step took is not waited again, and a first step that took longer than the
  # hold (a relay retrying another phone) waits no more.
  defp hold_rest(held_from, opts) do
    left = max(@hold_ms - (now_ms(opts) - held_from), 0)
    :ok = Keyword.get(opts, :wait, &Process.sleep/1).(left)
  end

  defp now_ms(opts),
    do: Keyword.get(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end).()

  # Both steps' answers: what either sent counts, and what either failed is
  # the answer (each step's own line has already said it).
  defp combine_steps({:ok, first}, {:ok, second}) do
    case first.sent + second.sent do
      0 -> {:ok, second}
      sent -> {:ok, %{status: :sent, sent: sent}}
    end
  end

  defp combine_steps({:error, {:push_failed, first}}, {:error, {:push_failed, second}}),
    do: {:error, {:push_failed, first ++ second}}

  defp combine_steps(first, {:ok, _second}), do: first
  defp combine_steps(_first, second), do: second

  # One step: its reads and decision, then its sends, said in one line. A
  # read that fails decides nothing.
  defp step(which, push, opts) do
    apns = apns_config(opts)

    case decide_step(which, push, opts) do
      {:ok, group} ->
        push = Map.merge(push, Map.take(group, [:ttl_s]))
        result = deliver_decision(outcome(group, apns), apns, push, opts)
        log_step(which, push, group, result)
        {:ok, result, group.held}

      {:error, reason} ->
        Logger.error(
          "mobile push #{push_label(push)}, #{step_name(which)} step, decided nothing: " <>
            inspect(reason)
        )

        {:error, {:push_undecided, reason}}
    end
  end

  # One line for each step that decides a phone (moduledoc): a step with no
  # registered phone, every reply of a home that paired none, says nothing.
  defp log_step(_which, _push, %{push: [], held: [], acked: 0, read: 0, answered: 0}, _result),
    do: :ok

  defp log_step(which, push, group, result) do
    Logger.log(
      log_level(result),
      "mobile push #{push_label(push)}, #{step_name(which)} step: " <>
        "pushed #{length(group.push)}, held #{length(group.held)}, acked #{group.acked}, " <>
        "read #{group.read}, answered #{group.answered}; #{result_words(result)}"
    )
  end

  defp log_level({:ok, _status}), do: :info
  defp log_level({:error, _reason}), do: :warning

  defp push_label(%{fields: %{kind: :message, server_seq: seq}}), do: "row #{seq}"
  defp push_label(%{fields: %{kind: :approval, approval_id: id}}), do: "approval #{id}"

  defp step_name(:first), do: "first"
  defp step_name({:second, _held}), do: "second"

  defp result_words({:ok, %{status: status, sent: sent}}), do: "#{status}, sent #{sent}"
  defp result_words({:error, reason}), do: "failed: #{inspect(reason)}"

  defp approval_ttl(opts) do
    case Keyword.get(opts, :ttl_s, @approval_ttl_s) do
      ttl_s when is_integer(ttl_s) and ttl_s > 0 -> {:ok, min(ttl_s, @max_ttl_s)}
      other -> {:error, {:invalid_ttl_s, other}}
    end
  end

  # Resolved for the APNs route alone, so a config that does not resolve
  # reaches only the iPhones it would have sent.
  defp apns_config(opts), do: opts |> config_input() |> Config.new()

  defp apns_off?({:ok, %Config{enabled: false}}), do: true
  defp apns_off?(_resolved_or_not), do: false

  # Every registered phone of the step, grouped by its decision: in the first
  # step all of them, in the second the held ones alone.
  defp decide_step(which, %{fields: %{kind: :message} = fields}, opts) do
    with {:ok, connections} <- acked_devices(fields.profile_id, opts),
         {:ok, devices} <- step_devices(which, opts),
         {:ok, frontier} <- read_frontier(fields.profile_id, opts) do
      decide_phones(devices, which, fn device ->
        decide(frontier, fields.server_seq, Map.get(connections, device.device_id, :none))
      end)
    end
  end

  # An approval has no number to acknowledge: a connection holds its phone,
  # and the second step pushes every held phone while it still waits.
  defp decide_step(:first, %{fields: %{kind: :approval} = fields}, opts) do
    with {:ok, connections} <- acked_devices(fields.profile_id, opts),
         {:ok, devices} <- step_devices(:first, opts) do
      decide_phones(devices, :first, &approval_first(connections, &1))
    end
  end

  defp decide_step({:second, _held} = which, %{fields: %{kind: :approval}} = push, opts) do
    with {:ok, devices} <- step_devices(which, opts),
         {:ok, waiting} <- approval_waiting(push, opts),
         {:ok, group} <- decide_phones(devices, which, fn _device -> held_approval(waiting) end) do
      {:ok, with_ttl(group, waiting)}
    end
  end

  defp approval_first(connections, device),
    do: if(Map.has_key?(connections, device.device_id), do: :hold, else: :push)

  defp step_devices(which, opts) do
    with {:ok, devices} <- list_registered_devices(opts),
         :ok <- validate_device_count(devices) do
      {:ok, in_step(devices, which)}
    end
  end

  defp in_step(devices, :first), do: devices
  defp in_step(devices, {:second, held}), do: Enum.filter(devices, &(&1.device_id in held))

  defp decide_phones(devices, which, decide_one) do
    groups =
      Enum.group_by(devices, fn device -> second_reading(which, decide_one.(device)) end)

    {:ok,
     %{
       push: Map.get(groups, :push, []),
       held: groups |> Map.get(:hold, []) |> Enum.map(& &1.device_id),
       acked: length(Map.get(groups, :acked, [])),
       read: length(Map.get(groups, :read, [])),
       answered: length(Map.get(groups, :answered, []))
     }}
  end

  defp second_reading({:second, _held}, :hold), do: :push
  defp second_reading(_which, decision), do: decision

  defp held_approval(:ended), do: :answered
  defp held_approval({:waiting, _ttl_s}), do: :push

  defp with_ttl(group, {:waiting, ttl_s}), do: Map.put(group, :ttl_s, ttl_s)
  defp with_ttl(group, :ended), do: group

  # What one step does with its phones. A phone held for the second step is
  # sent nothing now; a step that pushes nobody says why.
  defp outcome(%{push: [], held: [_ | _]}, _apns), do: :held
  defp outcome(%{push: []} = group, apns), do: skipped_all(group) || send_outcome([], apns)
  defp outcome(group, apns), do: send_outcome(group.push, apns)

  defp skipped_all(%{answered: answered}) when answered > 0, do: :suppress_answered
  defp skipped_all(%{acked: acked}) when acked > 0, do: :suppress_acked
  defp skipped_all(%{read: read}) when read > 0, do: :suppress_read
  defp skipped_all(_group), do: nil

  defp send_outcome(phones, apns) do
    if apns_off?(apns) and not Enum.any?(phones, &subscribed?/1),
      do: :disabled,
      else: {:deliver, phones}
  end

  defp deliver_decision(:held, _apns, _push, _opts),
    do: {:ok, %{status: :held, sent: 0}}

  defp deliver_decision(:disabled, _apns, _push, _opts),
    do: {:ok, %{status: :disabled, sent: 0}}

  defp deliver_decision(:suppress_acked, _apns, _push, _opts),
    do: {:ok, %{status: :suppressed, reason: :acked, sent: 0}}

  defp deliver_decision(:suppress_answered, _apns, _push, _opts),
    do: {:ok, %{status: :suppressed, reason: :answered, sent: 0}}

  defp deliver_decision(:suppress_read, _apns, _push, _opts),
    do: {:ok, %{status: :suppressed, reason: :read, sent: 0}}

  defp deliver_decision({:deliver, []}, _apns, _push, _opts),
    do: {:ok, %{status: :no_registered_devices, sent: 0}}

  defp deliver_decision({:deliver, away}, apns, push, opts),
    do: away |> routes(apns) |> send_routes(apns, push, opts)

  # One route per phone, by what it registered: its subscription through the
  # relay, or an iPhone's APNs token unless APNs is off. Every other phone is
  # refused by name, its typed reason in the log, and never sent through APNs.
  defp routes(phones, apns) do
    {subscribed, tokens} = Enum.split_with(phones, &subscribed?/1)
    {iphones, refused} = Enum.split_with(tokens, &(&1.platform in [nil, "ios"]))
    Enum.each(refused, &log_refusal/1)
    %{relay: subscribed, apns: if(apns_off?(apns), do: [], else: iphones)}
  end

  defp subscribed?(%Device{push_service: service}), do: is_binary(service)

  defp send_routes(%{relay: [], apns: []}, _apns, _push, _opts),
    do: {:ok, %{status: :unconfigured_platform, sent: 0}}

  defp send_routes(%{relay: [], apns: iphones}, apns, push, opts),
    do: apns_leg(iphones, apns, push.fields, opts)

  defp send_routes(%{relay: phones, apns: []}, _apns, push, opts),
    do: send_relay(phones, push, opts)

  defp send_routes(%{relay: phones, apns: iphones}, apns, push, opts) do
    apns_result = apns_leg(iphones, apns, push.fields, opts)
    combine(iphones, apns_result, send_relay(phones, push, opts))
  end

  defp apns_leg(iphones, {:ok, config}, fields, opts),
    do: send_apns(iphones, config, fields.profile_id, apns_preview(fields), opts)

  defp apns_leg(iphones, {:error, reason}, _fields, _opts) do
    Logger.error(
      "mobile push could not use its APNs config (#{inspect(reason)}); " <>
        "#{length(iphones)} iPhone(s) not pushed"
    )

    {:error, reason}
  end

  defp apns_preview(%{kind: :approval, approval_id: approval_id}), do: {:approval, approval_id}
  defp apns_preview(%{kind: :message, preview_text: preview_text}), do: preview_text

  # Both routes ran: every phone that failed is listed, and an APNs failure
  # that names no phone (the identity, the dispatcher) is each iPhone's.
  defp combine(iphones, apns_result, relay_result) do
    {apns_sent, apns_failed} = leg_outcome(apns_result, iphones)
    {relay_sent, relay_failed} = leg_outcome(relay_result, [])

    case apns_failed ++ relay_failed do
      [] -> {:ok, %{status: :sent, sent: apns_sent + relay_sent}}
      failures -> {:error, {:push_failed, failures}}
    end
  end

  defp leg_outcome({:ok, %{sent: sent}}, _phones), do: {sent, []}
  defp leg_outcome({:error, {:push_failed, failures}}, _phones), do: {0, failures}

  defp leg_outcome({:error, reason}, phones),
    do: {0, Enum.map(phones, &%{device_id: &1.device_id, reason: reason})}

  defp send_relay(phones, push, opts),
    do: RelayLeg.deliver(phones, push.fields, push.ttl_s, relay_deps(opts))

  # Every call the leg makes goes through `call_dependency/3`, in its tasks
  # too, so a raising sender is a typed failure and never a crash report that
  # quotes a subscription.
  defp relay_deps(opts) do
    sender = Keyword.get(opts, :relay_send, &PushRelay.send/4)
    update = Keyword.get(opts, :update_device, &DeviceStore.update/2)
    report = Keyword.get(opts, :report_relay, &DeviceRegistry.relay_outcome/1)

    %{
      send: fn subscription, plaintext, ttl_s, send_opts ->
        call_dependency(:relay_send, sender, [subscription, plaintext, ttl_s, send_opts])
      end,
      update_device: fn id, attrs -> call_dependency(:update_device, update, [id, attrs]) end,
      report: fn outcome -> call_dependency(:report_relay, report, [outcome]) end,
      timeout_ms: Keyword.get(opts, :relay_timeout_ms, @relay_timeout_ms)
    }
  end

  defp send_apns(devices, config, profile_id, preview_text, opts) do
    with {:ok, gateway_private} <- load_gateway_private(opts),
         {:ok, deliveries} <-
           build_deliveries(devices, gateway_private, profile_id, preview_text, config, opts) do
      dispatch(deliveries, config, opts)
    end
  end

  defp log_refusal(%Device{device_id: device_id, platform: platform}) do
    {reason, sentence} = refusal(platform)

    Logger.warning(
      "mobile push refused #{device_id} #{inspect(reason)}: #{sentence}; nothing was sent"
    )
  end

  defp refusal("android") do
    {{:no_push_subscription, :android},
     "an Android phone is pushed through Fermix's push relay, and this one holds no " <>
       "subscription"}
  end

  defp refusal(platform),
    do: {{:no_push_service, :unknown_platform}, "its platform #{inspect(platform)} has no push"}

  defp build_deliveries(devices, gateway_private, profile_id, preview_text, config, opts) do
    Enum.reduce_while(devices, {:ok, []}, fn device, {:ok, deliveries} ->
      case build_notification(
             device,
             gateway_private,
             profile_id,
             preview_text,
             config.topic,
             nonce_fun: nonce_fun(opts)
           ) do
        {:ok, notification} ->
          {:cont, {:ok, [{device, notification} | deliveries]}}

        {:error, reason} ->
          Telemetry.emit_push(:mobile, :failed, 0)
          {:halt, {:error, {:notification_build_failed, device.device_id, reason}}}
      end
    end)
    |> reverse_deliveries()
  end

  defp reverse_deliveries({:ok, deliveries}), do: {:ok, Enum.reverse(deliveries)}
  defp reverse_deliveries({:error, _reason} = error), do: error

  defp dispatch(deliveries, config, opts) do
    notifications = Enum.map(deliveries, &elem(&1, 1))
    started = System.monotonic_time()
    result = call_dispatcher(notifications, config, opts)
    duration_us = elapsed_us(started)
    handle_dispatch_result(result, deliveries, duration_us)
  end

  defp handle_dispatch_result({:ok, responses}, deliveries, duration_us)
       when is_list(responses) and length(responses) == length(deliveries) do
    with :ok <- validate_response_tokens(deliveries, responses) do
      summarize_responses(deliveries, responses, duration_us)
    else
      {:error, reason} -> fail_all(deliveries, duration_us, reason)
    end
  end

  defp handle_dispatch_result({:ok, responses}, deliveries, duration_us)
       when is_list(responses) do
    reason = {:invalid_dispatch_response, :count_mismatch, length(responses), length(deliveries)}
    fail_all(deliveries, duration_us, reason)
  end

  defp handle_dispatch_result({:ok, _responses}, deliveries, duration_us),
    do: fail_all(deliveries, duration_us, {:invalid_dispatch_response, :not_a_list})

  defp handle_dispatch_result({:error, reason}, deliveries, duration_us),
    do: fail_all(deliveries, duration_us, {:push_dispatch_failed, dispatch_error_class(reason)})

  defp handle_dispatch_result(_result, deliveries, duration_us),
    do: fail_all(deliveries, duration_us, {:invalid_dispatch_result, :unexpected_shape})

  defp dispatch_error_class(reason) when is_atom(reason), do: reason

  defp dispatch_error_class(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      class when is_atom(class) -> class
      _other -> :unknown
    end
  end

  defp dispatch_error_class(_reason), do: :unknown

  defp validate_response_tokens(deliveries, responses) do
    matches? =
      Enum.zip(deliveries, responses)
      |> Enum.all?(fn {{_device, sent}, response} ->
        match?(%Notification{}, response) and response.device_token == sent.device_token
      end)

    if matches?, do: :ok, else: {:error, :mismatched_dispatch_responses}
  end

  defp summarize_responses(deliveries, responses, duration_us) do
    failures =
      Enum.zip(deliveries, responses)
      |> Enum.reduce([], fn {{device, _sent}, response}, errors ->
        case response.response do
          :success ->
            Telemetry.emit_push(:mobile, :sent, duration_us)
            errors

          reason ->
            Telemetry.emit_push(:mobile, :failed, duration_us)
            [%{device_id: device.device_id, reason: response_error_class(reason)} | errors]
        end
      end)
      |> Enum.reverse()

    case failures do
      [] -> {:ok, %{status: :sent, sent: length(deliveries)}}
      _nonempty -> {:error, {:push_failed, failures}}
    end
  end

  defp response_error_class(nil), do: :missing_response
  defp response_error_class(reason) when is_atom(reason), do: reason
  defp response_error_class(_reason), do: :invalid_response

  defp fail_all(deliveries, duration_us, reason) do
    Enum.each(deliveries, fn _delivery ->
      Telemetry.emit_push(:mobile, :failed, duration_us)
    end)

    {:error, reason}
  end

  defp choose_payload(_profile, {:code, id, rev}) do
    with {:ok, inner} <- Payload.code(id, rev),
         do: {:ok, inner, %{"title" => "Fermix", "body" => "Code update"}}
  end

  defp choose_payload(profile_id, {:approval, approval_id}) do
    {:ok, %{"approval_id" => approval_id, "profile_id" => profile_id, "preview_text" => nil},
     %{"title" => "Fermix", "body" => "Approval needed"}}
  end

  defp choose_payload(profile_id, preview_text) do
    full = %{"profile_id" => profile_id, "preview_text" => preview_text}
    full_alert = %{"title" => "Fermix", "body" => "New message"}

    with {:ok, full_size} <- projected_payload_size(full, full_alert) do
      if full_size <= @max_payload_bytes do
        {:ok, full, full_alert}
      else
        choose_title_only(profile_id)
      end
    end
  end

  defp choose_title_only(profile_id) do
    inner = %{"profile_id" => profile_id, "preview_text" => nil}
    alert = %{"title" => "Fermix"}

    with {:ok, size} <- projected_payload_size(inner, alert) do
      if size <= @max_payload_bytes,
        do: {:ok, inner, alert},
        else: {:error, {:push_payload_too_large, size, @max_payload_bytes}}
    end
  end

  defp projected_payload_size(inner, alert) do
    with {:ok, plaintext} <- Jason.encode(inner) do
      nonce_b64 = String.duplicate("A", encoded64_size(@nonce_bytes))
      ciphertext_b64 = String.duplicate("A", encoded64_size(byte_size(plaintext) + @tag_bytes))

      alert
      |> build_outer(nonce_b64, ciphertext_b64)
      |> Jason.encode()
      |> case do
        {:ok, encoded} -> {:ok, byte_size(encoded)}
        {:error, reason} -> {:error, {:push_payload_encode_failed, reason}}
      end
    else
      {:error, reason} -> {:error, {:push_preview_encode_failed, reason}}
    end
  end

  defp nonce(opts) do
    case nonce_fun(opts).(@nonce_bytes) do
      nonce when is_binary(nonce) and byte_size(nonce) == @nonce_bytes -> {:ok, nonce}
      value -> {:error, {:invalid_push_nonce, value}}
    end
  end

  defp nonce_fun(opts), do: Keyword.get(opts, :nonce_fun, &:crypto.strong_rand_bytes/1)

  defp encrypt(key, nonce, inner) do
    with {:ok, plaintext} <- Jason.encode(inner) do
      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(
          :chacha20_poly1305,
          key,
          nonce,
          plaintext,
          <<>>,
          @tag_bytes,
          true
        )

      {:ok, ciphertext <> tag}
    else
      {:error, reason} -> {:error, {:push_preview_encode_failed, reason}}
    end
  end

  defp outer_payload(alert, nonce, encrypted) do
    payload = build_outer(alert, Base.encode64(nonce), Base.encode64(encrypted))

    case Jason.encode(payload) do
      {:ok, _encoded} -> {:ok, payload}
      {:error, reason} -> {:error, {:push_payload_encode_failed, reason}}
    end
  end

  defp build_outer(alert, nonce_b64, ciphertext_b64) do
    %{
      "aps" => %{"alert" => alert, "mutable-content" => 1},
      "fx" => %{"n" => nonce_b64, "c" => ciphertext_b64}
    }
  end

  defp validate_payload_size(payload) do
    size = payload |> Jason.encode!() |> byte_size()
    if size <= @max_payload_bytes, do: :ok, else: {:error, :push_payload_too_large}
  end

  # The phones with a connection for the profile at this moment, each with the
  # highest row that connection has acknowledged.
  defp acked_devices(profile_id, opts) do
    callback =
      Keyword.get(opts, :acked_devices, fn profile ->
        {:ok, DeviceRegistry.acked(DeviceRegistry, profile)}
      end)

    case call_dependency(:acked_devices, callback, [profile_id]) do
      {:ok, connections} when is_list(connections) -> connections_map(connections)
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_acked_devices_result, other}}
    end
  end

  defp connections_map(connections) do
    if Enum.all?(connections, &valid_connection_entry?/1),
      do: {:ok, Map.new(connections)},
      else: {:error, {:invalid_acked_devices_result, connections}}
  end

  defp valid_connection_entry?({id, acked}),
    do: is_binary(id) and is_integer(acked) and acked >= 0

  defp valid_connection_entry?(_entry), do: false

  # Whether the approval still waits, and what it has left: `{:waiting,
  # ttl_s}` or `:ended`. A check that fails pushes the held phones for what
  # the approval had left after the wait, and is logged (moduledoc).
  defp approval_waiting(push, opts) do
    callback = Keyword.get(opts, :approval_waiting, &default_approval_waiting/2)

    case call_dependency(:approval_waiting, callback, [
           push.fields.profile_id,
           push.fields.approval_id
         ]) do
      {:ok, :ended} -> {:ok, :ended}
      {:ok, {:waiting, ttl_s}} when is_integer(ttl_s) -> waiting_left(ttl_s)
      {:error, reason} -> unknown_wait(push, reason)
      other -> unknown_wait(push, {:invalid_approval_waiting_result, other})
    end
  end

  defp waiting_left(ttl_s) when ttl_s > 0, do: {:ok, {:waiting, min(ttl_s, @max_ttl_s)}}
  defp waiting_left(_ttl_s), do: {:ok, :ended}

  defp unknown_wait(push, reason) do
    Logger.error(
      "mobile push could not tell whether approval #{push.fields.approval_id} still waits " <>
        "(#{inspect(reason)}); its held phones are pushed"
    )

    waiting_left(push.ttl_s - div(@hold_ms, 1_000))
  end

  defp default_approval_waiting(profile_id, approval_id),
    do: Approvals.waiting(Approvals.server(), profile_id, approval_id)

  # A frontier that is no number would read as later than every row in
  # Erlang's term order, and push nobody: it is refused instead.
  defp read_frontier(profile_id, opts) do
    callback = Keyword.get(opts, :read_frontier, &Timeline.read_frontier/1)

    case call_dependency(:read_frontier, callback, [profile_id]) do
      {:ok, frontier} -> with :ok <- validate_read_frontier(frontier), do: {:ok, frontier}
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_read_frontier_result, other}}
    end
  end

  defp list_registered_devices(opts) do
    callback = Keyword.get(opts, :list_devices, &DeviceStore.list/0)

    with {:ok, devices} <- call_dependency(:list_devices, callback, []),
         true <- is_list(devices) or {:error, {:invalid_device_list, devices}} do
      {:ok, Enum.filter(devices, &registered?/1)}
    end
  end

  defp registered?(%Device{push_token: token}) when is_binary(token), do: token != ""
  defp registered?(_device), do: false

  defp load_gateway_private(opts) do
    callback = Keyword.get(opts, :load_identity, &Identity.load/0)

    with {:ok, identity} <- call_dependency(:load_identity, callback, []),
         {:ok, private} <- identity_private(identity) do
      {:ok, private}
    end
  end

  defp identity_private(%{gateway_private_key: private}),
    do: binary_result(:gateway_private_key, private, 32)

  defp identity_private(identity), do: {:error, {:invalid_mobile_identity, identity}}

  defp call_dispatcher(notifications, config, opts) do
    dispatcher = Keyword.get(opts, :dispatcher, PigeonDispatcher)

    cond do
      is_function(dispatcher, 2) ->
        call_dependency(:dispatcher, dispatcher, [notifications, config])

      is_atom(dispatcher) ->
        call_dependency(:dispatcher, fn -> dispatcher.dispatch(notifications, config) end, [])

      true ->
        {:error, {:invalid_push_dependency, :dispatcher, dispatcher}}
    end
  end

  # A dependency callback that raises is either a vendor fault or a Fermix
  # defect, and the two used to be indistinguishable: everything collapsed into
  # one reason with no type and no stacktrace, so a `FunctionClauseError` in our
  # own code read as an APNs hiccup and got blind-retried. The exception class
  # now travels in the reason and the full trace is logged. Stack frame
  # arguments are dropped before formatting because they carry the notification
  # list — device tokens and encrypted payloads never belong in a log line.
  defp call_dependency(name, callback, args) when is_function(callback, length(args)) do
    apply(callback, args)
  rescue
    error ->
      Logger.error(
        "mobile push dependency #{inspect(name)} raised:\n" <>
          Exception.format(:error, error, arity_only(__STACKTRACE__))
      )

      {:error, {:push_dependency_exception, name, error.__struct__, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:push_dependency_exit, name, reason}}
  end

  defp call_dependency(name, callback, _args),
    do: {:error, {:invalid_push_dependency, name, callback}}

  defp arity_only(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, args, location} when is_list(args) ->
        {module, function, length(args), location}

      entry ->
        entry
    end)
  end

  defp config_input(opts) do
    Keyword.get_lazy(opts, :config, fn ->
      :fermix_channels
      |> Application.get_env(:mobile, [])
      |> nested_value(:push, [])
    end)
  end

  defp nested_value(values, key, default) when is_list(values),
    do: Keyword.get(values, key, default)

  defp nested_value(values, key, default) when is_map(values) do
    Map.get(values, key, Map.get(values, Atom.to_string(key), default))
  end

  defp nested_value(_values, _key, default), do: default

  defp decide(frontier, seq, _connection) when frontier >= seq, do: :read
  defp decide(_frontier, seq, acked) when is_integer(acked) and acked >= seq, do: :acked
  defp decide(_frontier, _seq, acked) when is_integer(acked), do: :hold
  defp decide(_frontier, _seq, :none), do: :push

  defp validate_device(%Device{push_token: token, noise_pk: key, apns_key_salt: salt}) do
    with :ok <- nonempty_text(:push_token, token, 255),
         :ok <- binary_size(:noise_pk, key, 32),
         :ok <- binary_size(:apns_key_salt, salt, 32) do
      :ok
    end
  end

  defp validate_profile(value), do: nonempty_text(:profile_id, value, 255)
  defp validate_topic(value), do: nonempty_text(:topic, value, 255)

  defp validate_preview({:code, id, rev}) do
    with {:ok, _} <- Payload.code(id, rev), do: :ok
  end

  defp validate_preview({:approval, approval_id}),
    do: nonempty_text(:approval_id, approval_id, 255)

  defp validate_preview(value) when is_binary(value) and byte_size(value) <= @max_preview_bytes do
    if String.valid?(value), do: :ok, else: {:error, {:invalid_preview_text, :invalid_utf8}}
  end

  defp validate_preview(value) when is_binary(value) do
    {:error, {:invalid_preview_text, :too_large, byte_size(value), @max_preview_bytes}}
  end

  defp validate_preview(_value), do: {:error, {:invalid_preview_text, :not_binary}}

  defp validate_connection(:none), do: :ok
  defp validate_connection(acked) when is_integer(acked) and acked >= 0, do: :ok
  defp validate_connection(value), do: {:error, {:invalid_connection, value}}

  defp validate_read_frontier(value) when is_integer(value) and value >= 0, do: :ok
  defp validate_read_frontier(value), do: {:error, {:invalid_read_frontier, value}}

  defp validate_server_seq(value) when is_integer(value) and value > 0, do: :ok
  defp validate_server_seq(value), do: {:error, {:invalid_server_seq, value}}

  defp validate_device_count(devices) when length(devices) <= @max_devices, do: :ok

  defp validate_device_count(devices),
    do: {:error, {:too_many_registered_devices, length(devices), @max_devices}}

  defp nonempty_text(_field, value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max do
    if String.valid?(value), do: :ok, else: {:error, :invalid_utf8}
  end

  defp nonempty_text(field, value, _max), do: {:error, {:invalid_push_field, field, value}}

  defp binary_size(_field, value, size) when is_binary(value) and byte_size(value) == size,
    do: :ok

  defp binary_size(field, _value, size), do: {:error, {:invalid_push_field, field, size}}

  defp binary_result(field, value, size) do
    case binary_size(field, value, size) do
      :ok -> {:ok, value}
      {:error, _reason} = error -> error
    end
  end

  defp x25519(private, public) do
    case :crypto.compute_key(:ecdh, public, private, :x25519) do
      @zero_key -> {:error, :invalid_device_public_key}
      <<shared::binary-size(32)>> -> {:ok, shared}
    end
  rescue
    ErlangError -> {:error, :invalid_device_public_key}
  end

  defp encoded64_size(bytes), do: 4 * div(bytes + 2, 3)

  defp elapsed_us(started) do
    (System.monotonic_time() - started)
    |> System.convert_time_unit(:native, :microsecond)
    |> max(0)
  end
end
