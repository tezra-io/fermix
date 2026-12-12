defmodule FermixCore.PhoneCalls.PhoneLeg.Protocol do
  @moduledoc """
  The codec of the `fermix-sip` helper protocol: the ops the daemon writes to
  the helper's stdin and the events the helper writes to its stdout, one
  compact JSON object per line.

  This module is the protocol's source of truth;
  `fermix_core/priv/sip_helper/PROTOCOL.md` and its fixtures are its export,
  and the contract test holds them together. The `tezra-io/fermix-sip`
  repository vendors that export. Pure: `PhoneCalls.PhoneLeg` owns the helper
  process.

  Every op is checked before it is written, because a value the helper would
  refuse ends the call with `bad_request`: the numbers are E.164
  (`UsNumbers.e164?/1`), the hosts are DNS names or IPv4 addresses, the
  username and password follow the connection's one credential rule
  (`CarrierProfile.check_credential/2`), the keypad key is one the telephone
  has (`Call.Keypad.dtmf_key?/1`, the engine's one definition of a key), an
  audio frame is the base64 of exactly 160 bytes. A refusal names the field
  and never its value, so a password reaches no error.

  Every event is read as strictly as the protocol states it: an unknown event,
  an unknown, missing or repeated field, a value of the wrong type, out of its
  range or at odds with another field of the same event is an error that names
  the event and the field, and never carries the value. Audio stays base64
  from end to end: a frame is checked by its shape and passed on as the string
  the helper wrote.
  """

  alias FermixCore.PhoneCalls.Call.Keypad
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.PhoneLeg.Dial
  alias FermixCore.PhoneCalls.UsNumbers

  @protocol_version 1
  @max_line_bytes 65_536
  @max_text_bytes 512
  @max_call_id_bytes 255
  # A SIP Call-ID as the carrier's records show it: printable ASCII with no
  # space, the shape the ledger keeps a carrier's call id in.
  @call_id ~r/\A[\x21-\x7E]+\z/
  @max_key_id_bytes 64
  @max_call_ms 7_200_000

  # The base64 of exactly 160 bytes: 53 whole groups and one byte left over,
  # whose second character carries two bits and four zero bits.
  @frame ~r/\A[A-Za-z0-9+\/]{213}[AQgw]==\z/
  # A host name: dot-separated labels of letters, digits and inner hyphens, at
  # most 63 bytes each and 253 in all. An IPv4 address is the other host: the
  # helper's call travels over IPv4 only.
  @hostname ~r/
    \A(?=.{1,253}\z)
    [A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?
    (?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*
    \z/x

  @ops ~w(dial audio clear key hangup)
  @event_fields %{
    "hello" => ~w(protocol_version helper_version),
    "trying" => ~w(call_id),
    "ringing" => [],
    "answered" => [],
    "audio" => ~w(pcmu),
    "key_sent" => ~w(id),
    "key_failed" => ~w(id reason),
    "no_media" => [],
    "failed" => ~w(sent status reason detail),
    "ended" => ~w(by acknowledged duration_ms),
    "log" => ~w(level message),
    "error" => ~w(code message)
  }
  @event_atoms Map.new(@event_fields, fn {name, _fields} -> {name, String.to_atom(name)} end)
  @field_atoms @event_fields
               |> Map.values()
               |> List.flatten()
               |> Map.new(&{&1, String.to_atom(&1)})

  @key_failures %{"not_negotiated" => :not_negotiated, "call_ended" => :call_ended}
  @failures %{
    "unreachable" => :unreachable,
    "rejected" => :rejected,
    "unauthorized" => :unauthorized,
    "no_answer_from_carrier" => :no_answer_from_carrier,
    "srtp_not_agreed" => :srtp_not_agreed,
    "media_not_agreed" => :media_not_agreed,
    "connection_lost" => :connection_lost
  }
  # The reasons a carrier gave no final status for: the request never left,
  # no final answer came, or the carrier answered and the helper could not
  # carry the call's audio.
  @statusless [
    :unreachable,
    :no_answer_from_carrier,
    :srtp_not_agreed,
    :media_not_agreed,
    :connection_lost
  ]
  @ended_by %{
    "remote" => :remote,
    "local" => :local,
    "limit" => :limit,
    "connection_lost" => :connection_lost
  }
  @log_levels %{"info" => :info, "warn" => :warn}
  @error_codes %{"bad_request" => :bad_request, "internal" => :internal}

  @typedoc "A value of an op the codec refused to write, by the op's field."
  @type field ::
          :server
          | :roots_pem
          | :stun
          | :destination
          | :caller_number
          | :username
          | :password
          | :max_call_ms
          | :pcmu
          | :id
          | :key

  @typedoc "Why an op was not written: the field it refused, or a line past the protocol's bound."
  @type refusal :: {:invalid, field()} | :line_too_long

  @type event_name ::
          :hello
          | :trying
          | :ringing
          | :answered
          | :audio
          | :key_sent
          | :key_failed
          | :no_media
          | :failed
          | :ended
          | :log
          | :error

  @typedoc "Why a line the helper wrote is not an event: never the line or a value in it."
  @type decode_error ::
          :line_too_long
          | :not_json
          | :not_an_event
          | :unknown_event
          | {:unknown_field, event_name()}
          | {:repeated_field, event_name()}
          | {:missing_field, event_name(), atom()}
          | {:invalid_field, event_name(), atom()}

  @type key_failure :: :not_negotiated | :call_ended
  @type failure ::
          :unreachable
          | :rejected
          | :unauthorized
          | :no_answer_from_carrier
          | :srtp_not_agreed
          | :media_not_agreed
          | :connection_lost
  @type error_code :: :bad_request | :internal

  @typedoc "A `failed` event's fields."
  @type failed :: %{
          sent: boolean(),
          status: 300..699 | nil,
          reason: failure(),
          detail: String.t()
        }

  @typedoc "An `ended` event's fields."
  @type ended :: %{
          by: :remote | :local | :limit | :connection_lost,
          acknowledged: boolean(),
          duration_ms: non_neg_integer()
        }

  @typedoc "One event the helper wrote, decoded and checked."
  @type event ::
          {:hello, pos_integer(), String.t()}
          | {:trying, String.t()}
          | :ringing
          | :answered
          | {:audio, String.t()}
          | {:key_sent, String.t()}
          | {:key_failed, String.t(), key_failure()}
          | :no_media
          | {:failed, failed()}
          | {:ended, ended()}
          | {:log, :info | :warn, String.t()}
          | {:error, error_code(), String.t()}

  @doc "The protocol's `protocol_version`, the one `hello` must declare."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version

  @doc "The longest line in either direction, its newline not counted."
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  @doc "The ops the codec writes, by their wire names."
  @spec ops() :: [String.t(), ...]
  def ops, do: @ops

  @doc "The events the codec reads, by their wire names."
  @spec events() :: [String.t(), ...]
  def events, do: Map.keys(@event_fields)

  # -- ops ---------------------------------------------------------------------

  @doc """
  The `dial` op, as the one line the helper reads, or the first field it
  refuses. The line holds the password, so it goes from here to the helper's
  stdin and nowhere else.
  """
  @spec dial(Dial.t()) :: {:ok, iodata()} | {:error, refusal()}
  def dial(%Dial{} = dial) do
    with :ok <- check(:server, server?(dial.server)),
         :ok <- check(:roots_pem, roots_pem?(dial.server)),
         :ok <- check(:stun, stun?(dial.stun)),
         :ok <- check(:destination, UsNumbers.e164?(dial.destination)),
         :ok <- check(:caller_number, UsNumbers.e164?(dial.caller_number)),
         :ok <- check(:username, credential?(:username, dial.username)),
         :ok <- check(:password, credential?(:password, dial.password)),
         :ok <- check(:max_call_ms, max_call_ms?(dial.max_call_ms)) do
      dial |> dial_object() |> line()
    end
  end

  @doc "The `audio` op: one frame to play, the base64 of exactly 160 bytes."
  @spec audio(term()) :: {:ok, iodata()} | {:error, {:invalid, :pcmu}}
  def audio(pcmu) do
    with :ok <- check(:pcmu, frame?(pcmu)) do
      line(Jason.OrderedObject.new([{"op", "audio"}, {"pcmu", pcmu}]))
    end
  end

  @doc "The `clear` op."
  @spec clear() :: iodata()
  def clear, do: ~s({"op":"clear"}\n)

  @doc "The `key` op: one keypad key, named by `id` (1 to 64 bytes) in the answer."
  @spec key(term(), term()) :: {:ok, iodata()} | {:error, {:invalid, :id | :key}}
  def key(id, key) do
    with :ok <- check(:id, key_id?(id)),
         :ok <- check(:key, Keypad.dtmf_key?(key)) do
      line(Jason.OrderedObject.new([{"op", "key"}, {"id", id}, {"key", key}]))
    end
  end

  @doc "The `hangup` op."
  @spec hangup() :: iodata()
  def hangup, do: ~s({"op":"hangup"}\n)

  defp check(_field, true), do: :ok
  defp check(field, false), do: {:error, {:invalid, field}}

  defp server?(%{host: host, port: port} = server),
    do: Map.keys(server) -- [:host, :port, :roots_pem] == [] and host?(host) and port?(port)

  defp server?(_server), do: false

  defp roots_pem?(%{roots_pem: pem}), do: text?(pem, 1, @max_line_bytes)
  defp roots_pem?(_server), do: true

  defp stun?(nil), do: true

  defp stun?(%{host: host, port: port} = stun),
    do: map_size(stun) == 2 and host?(host) and port?(port)

  defp stun?(_stun), do: false

  defp host?(host) when is_binary(host),
    do: Regex.match?(@hostname, host) or ip_address?(host)

  defp host?(_host), do: false

  defp ip_address?(host) do
    String.valid?(host) and
      match?({:ok, _ip}, :inet.parse_ipv4strict_address(String.to_charlist(host)))
  end

  defp port?(port), do: is_integer(port) and port in 1..65_535

  # The connection's one credential rule, which the settings save under, and
  # text a JSON line can carry.
  defp credential?(kind, value),
    do: CarrierProfile.check_credential(kind, value) == :ok and String.valid?(value)

  defp max_call_ms?(ms), do: is_integer(ms) and ms in 1..@max_call_ms

  defp dial_object(dial) do
    Jason.OrderedObject.new(
      [{"op", "dial"}, {"server", address(dial.server)}] ++
        stun_field(dial.stun) ++
        [
          {"destination", dial.destination},
          {"caller_number", dial.caller_number},
          {"username", dial.username},
          {"password", dial.password},
          {"max_call_ms", dial.max_call_ms}
        ]
    )
  end

  defp address(%{host: host, port: port} = address),
    do: Jason.OrderedObject.new([{"host", host}, {"port", port}] ++ roots_field(address))

  defp roots_field(%{roots_pem: pem}), do: [{"roots_pem", pem}]
  defp roots_field(_address), do: []

  defp stun_field(nil), do: []
  defp stun_field(stun), do: [{"stun", address(stun)}]

  # Every string in an op was checked as valid UTF-8, so the encoding cannot fail.
  defp line(object) do
    json = Jason.encode_to_iodata!(object)

    if IO.iodata_length(json) <= @max_line_bytes,
      do: {:ok, [json, ?\n]},
      else: {:error, :line_too_long}
  end

  # -- events ------------------------------------------------------------------

  @doc "Decodes and checks one line the helper wrote, its newline not included."
  @spec decode_event(binary()) :: {:ok, event()} | {:error, decode_error()}
  def decode_event(line) when is_binary(line) and byte_size(line) > @max_line_bytes,
    do: {:error, :line_too_long}

  def decode_event(line) when is_binary(line) do
    with {:ok, frame, written} <- json_object(line),
         {:ok, name, fields} <- known_event(frame),
         :ok <- once_each(name, frame, written),
         :ok <- exact_fields(name, frame, fields) do
      event(name, frame)
    end
  end

  # Decoded with its keys in order, so a key written twice is seen before a
  # map would keep one of its values (`exact_fields/3`).
  defp json_object(line) do
    case Jason.decode(line, objects: :ordered_objects) do
      {:ok, %Jason.OrderedObject{values: pairs}} -> {:ok, Map.new(pairs), length(pairs)}
      {:ok, _not_an_object} -> {:error, :not_an_event}
      {:error, %Jason.DecodeError{}} -> {:error, :not_json}
    end
  end

  defp known_event(%{"event" => name}) when is_map_key(@event_fields, name),
    do: {:ok, Map.fetch!(@event_atoms, name), Map.fetch!(@event_fields, name)}

  defp known_event(%{"event" => name}) when is_binary(name), do: {:error, :unknown_event}
  defp known_event(_frame), do: {:error, :not_an_event}

  defp once_each(_name, frame, written) when map_size(frame) == written, do: :ok
  defp once_each(name, _frame, _written), do: {:error, {:repeated_field, name}}

  defp exact_fields(name, frame, fields) do
    keys = frame |> Map.delete("event") |> Map.keys()

    case {fields -- keys, keys -- fields} do
      {[], []} ->
        :ok

      {[missing | _], _unknown} ->
        {:error, {:missing_field, name, Map.fetch!(@field_atoms, missing)}}

      {[], _unknown} ->
        {:error, {:unknown_field, name}}
    end
  end

  defp event(:hello, %{"protocol_version" => version, "helper_version" => helper}) do
    with :ok <- field(:hello, :protocol_version, is_integer(version) and version > 0),
         :ok <- field(:hello, :helper_version, text?(helper, 1, @max_line_bytes)) do
      {:ok, {:hello, version, helper}}
    end
  end

  defp event(:trying, %{"call_id" => call_id}) do
    with :ok <- field(:trying, :call_id, call_id?(call_id)),
         do: {:ok, {:trying, call_id}}
  end

  defp event(:audio, %{"pcmu" => pcmu}) do
    with :ok <- field(:audio, :pcmu, frame?(pcmu)), do: {:ok, {:audio, pcmu}}
  end

  defp event(:key_sent, %{"id" => id}) do
    with :ok <- field(:key_sent, :id, key_id?(id)), do: {:ok, {:key_sent, id}}
  end

  defp event(:key_failed, %{"id" => id, "reason" => reason}) do
    with :ok <- field(:key_failed, :id, key_id?(id)),
         {:ok, reason} <- one_of(:key_failed, :reason, @key_failures, reason),
         do: {:ok, {:key_failed, id, reason}}
  end

  defp event(:failed, frame), do: failed(frame)
  defp event(:ended, frame), do: ended(frame)

  defp event(:log, %{"level" => level, "message" => message}) do
    with {:ok, level} <- one_of(:log, :level, @log_levels, level),
         :ok <- field(:log, :message, text?(message, 0, @max_text_bytes)),
         do: {:ok, {:log, level, message}}
  end

  defp event(:error, %{"code" => code, "message" => message}) do
    with {:ok, code} <- one_of(:error, :code, @error_codes, code),
         :ok <- field(:error, :message, text?(message, 0, @max_text_bytes)),
         do: {:ok, {:error, code, message}}
  end

  defp event(bare, _frame) when bare in [:ringing, :answered, :no_media], do: {:ok, bare}

  # `sent` is false exactly when the reason is `unreachable`; a rejection
  # always has a carrier status, and a reason the carrier gave no final status
  # for never has one.
  defp failed(%{"sent" => sent, "status" => status, "reason" => reason, "detail" => detail}) do
    with :ok <- field(:failed, :sent, is_boolean(sent)),
         :ok <- field(:failed, :status, is_nil(status) or sip_final?(status)),
         {:ok, reason} <- one_of(:failed, :reason, @failures, reason),
         :ok <- field(:failed, :detail, text?(detail, 0, @max_text_bytes)),
         :ok <- field(:failed, :sent, sent == (reason != :unreachable)),
         :ok <- field(:failed, :status, status_fits?(sent, reason, status)) do
      {:ok, {:failed, %{sent: sent, status: status, reason: reason, detail: detail}}}
    end
  end

  defp sip_final?(status), do: is_integer(status) and status in 300..699

  defp status_fits?(_sent, :rejected, status), do: is_integer(status)
  defp status_fits?(_sent, reason, status) when reason in @statusless, do: is_nil(status)
  defp status_fits?(_sent, :unauthorized, _status), do: true

  # The carrier confirms a remote hang-up by sending it, and a lost connection
  # confirms nothing.
  defp ended(%{"by" => by, "acknowledged" => acknowledged, "duration_ms" => duration}) do
    with {:ok, by} <- one_of(:ended, :by, @ended_by, by),
         :ok <- field(:ended, :acknowledged, acknowledged_fits?(by, acknowledged)),
         :ok <- field(:ended, :duration_ms, is_integer(duration) and duration >= 0) do
      {:ok, {:ended, %{by: by, acknowledged: acknowledged, duration_ms: duration}}}
    end
  end

  defp acknowledged_fits?(:remote, acknowledged), do: acknowledged == true
  defp acknowledged_fits?(:connection_lost, acknowledged), do: acknowledged == false
  defp acknowledged_fits?(_by, acknowledged), do: is_boolean(acknowledged)

  defp field(_event, _field, true), do: :ok
  defp field(event, field, false), do: {:error, {:invalid_field, event, field}}

  defp one_of(event, field, values, value) do
    case values do
      %{^value => atom} -> {:ok, atom}
      _other -> {:error, {:invalid_field, event, field}}
    end
  end

  # -- shared ------------------------------------------------------------------

  defp frame?(pcmu), do: is_binary(pcmu) and Regex.match?(@frame, pcmu)

  defp key_id?(id), do: text?(id, 1, @max_key_id_bytes)

  defp call_id?(id),
    do: text?(id, 1, @max_call_id_bytes) and Regex.match?(@call_id, id)

  defp text?(text, min, max),
    do: is_binary(text) and byte_size(text) in min..max and String.valid?(text)
end
