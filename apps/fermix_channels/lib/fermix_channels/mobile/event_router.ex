defmodule FermixChannels.Mobile.EventRouter do
  @moduledoc """
  Post-authentication coordinator for decoded mobile client events.

  The chat request path itself is `Companion.Requests`, shared with the local
  companion socket; this module is its mobile front. It admits only the
  Noise-authenticated device context, which is passed separately from the
  decoded payload and never reconstructed from client-controlled JSON, and it
  supplies what only the phone has: attribution of each claim to its device,
  replies addressed to that device, link previews after a user row is written,
  and, once a request settles without a turn, the ending of the turn its
  `accepted` opened on the phones, and a push.
  """

  alias FermixChannels.Channels.Mobile
  alias FermixChannels.Companion.Fanout
  alias FermixChannels.Companion.Output
  alias FermixChannels.Companion.Requests
  alias FermixChannels.LinkPreviews
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.Session
  alias FermixCore.Companion.Timeline
  alias FermixCore.ReplyBlocks

  # A page above the 4 KiB header travels as continuation frames; this bounds
  # the one event they carry.
  @max_page_bytes 256 * 1_024
  # The one profile (`PROTOCOL.md`); `request_status` names none.
  @profile "main"

  @type ingress_context :: %{
          required(:transport) => :mobile,
          required(:authenticated_device_id) => String.t()
        }

  @spec route(map(), map(), keyword()) :: :ok | {:error, term()}
  def route(event, context, opts \\ [])
      when is_map(event) and is_map(context) and is_list(opts) do
    with {:ok, device_id} <- authenticated_device(context) do
      opts = with_default_sink(opts)
      dispatch(event, transport(device_id, context, opts), opts)
    end
  end

  @doc "Recover one stored authenticated request without re-claiming its client id."
  @spec recover_request(map(), map(), keyword()) :: :ok | {:error, term()}
  def recover_request(row, context, opts \\ [])
      when is_map(row) and is_map(context) and is_list(opts) do
    with {:ok, device_id} <- authenticated_device(context) do
      opts = with_default_sink(opts)
      Requests.recover(row, transport(device_id, context, opts), opts)
    end
  end

  defp dispatch(%{type: type, payload: payload} = event, transport, opts)
       when type in ["msg", "command"] and is_map(payload) do
    Requests.request(event, transport, opts)
  end

  defp dispatch(%{type: "history_pull", payload: payload}, transport, opts) do
    sink = Keyword.fetch!(opts, :event_sink)
    shaped = fn target, page -> sink.(target, mobile_page(page, payload)) end
    Requests.history(payload, transport, Keyword.put(opts, :event_sink, shaped))
  end

  defp dispatch(%{type: "read_state", payload: payload}, _transport, opts),
    do: Requests.read_state(payload, opts)

  defp dispatch(%{type: "cancel", payload: payload}, _transport, opts),
    do: Requests.cancel(payload, opts)

  defp dispatch(%{type: "request_status", payload: %{"client_msg_ids" => ids}}, transport, opts) do
    with {:ok, requests} <- request_outcomes(ids, opts) do
      page = %{"t" => "request_status_page", "requests" => requests}
      Keyword.fetch!(opts, :event_sink).(transport.reply_to, page)
    end
  end

  defp dispatch(%{type: "ping"}, transport, opts) do
    Keyword.fetch!(opts, :event_sink).(transport.reply_to, %{"t" => "pong"})
  end

  defp dispatch(%{type: type}, _transport, _opts),
    do: {:error, {:unsupported_event, type}}

  defp dispatch(_event, _transport, _opts), do: {:error, :invalid_event}

  # A page on this wire (mobile protocol 2) always carries `next_after_seq`,
  # and a backward one names its cursor `prev_before_seq`: the oldest row
  # sent, when an older row exists. A backward page's `next_after_seq` is
  # its newest row, or the row just before `before_seq` when it is empty.
  defp mobile_page(%{"t" => "history_page"} = page, %{"before_seq" => before_seq}) do
    {older, page} = Map.pop(page, "next_before_seq")

    page
    |> Map.put("next_after_seq", newest_seq(page["messages"], before_seq - 1))
    |> maybe_put("prev_before_seq", older)
  end

  defp mobile_page(page, _payload), do: page

  defp newest_seq([], empty), do: empty
  defp newest_seq(messages, _empty), do: List.last(messages)["server_seq"]

  # How each request a reconnecting phone asks after stands, read from its
  # durable claim, in the order asked. An id the daemon never claimed (or
  # whose claim expired) is left out.
  defp request_outcomes(ids, opts) do
    ids
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, outcomes} ->
      case store(opts).get_client_request(@profile, id, Keyword.get(opts, :store_opts, [])) do
        {:ok, request} -> {:cont, {:ok, [request_outcome(request) | outcomes]}}
        {:error, :not_found} -> {:cont, {:ok, outcomes}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> then(fn
      {:ok, outcomes} -> {:ok, Enum.reverse(outcomes)}
      {:error, reason} -> {:error, reason}
    end)
  end

  defp request_outcome(request) do
    %{"client_msg_id" => request.client_msg_id, "status" => wire_status(request.status)}
    |> maybe_put("turn_id", request.turn_id)
    |> maybe_put("result_server_seq", request.result_server_seq)
    |> maybe_put("error", failure_code(request))
  end

  # A request another boot held is settled `uncertain` (M75); on this wire it
  # is a failed one whose word says why, so every phone ends its turn.
  defp wire_status("uncertain"), do: "failed"
  defp wire_status(status), do: status

  # A failed request's word, as its turn's `turn_error` would have carried
  # it: `cancelled` when it was stopped, `uncertain_after_restart` when another
  # boot held it, `request_failed` otherwise.
  defp failure_code(%{status: "uncertain"}), do: Requests.uncertain_reason()
  defp failure_code(%{status: "failed", cancelled_at: %DateTime{}}), do: "cancelled"
  defp failure_code(%{status: "failed"}), do: "request_failed"
  defp failure_code(_request), do: nil

  defp transport(device_id, context, opts) do
    reply_to = {:device, device_id}
    sink = Keyword.fetch!(opts, :event_sink)

    %{
      name: :mobile,
      channel: Mobile,
      claimant: [authenticated_device_id: device_id],
      ingress_context: context,
      reply_to: reply_to,
      # A request that fails after its worker returned is told to the device
      # as the socket tells a failed worker's (`Session.request_error/2`).
      report_failure: fn client_msg_id, cause ->
        sink.(reply_to, Session.request_error({:request_failed, cause}, client_msg_id))
      end,
      attempt_key: :mobile_attempt,
      max_page_bytes: @max_page_bytes,
      after_user_append: &after_user_append/4,
      after_settle: &after_settle/3
    }
  end

  # The phone's row reaches everyone watching the profile as it is written: the
  # Mac's companion connections, and every phone, the sender's own included,
  # each wire in its own shape. A voice note's transcript replaces its text
  # only later (the gateway's enrichment), so the row a phone hears first is
  # the one written.
  defp after_user_append(profile, row, text, opts) do
    :ok = Keyword.fetch!(opts, :event_sink).({:profile, profile}, Output.row(profile, row))

    schedule_previews(profile, row, text, opts)
  end

  defp schedule_previews(profile, row, text, opts) do
    LinkPreviews.schedule(profile, row.server_seq, ReplyBlocks.links(text),
      resolver: Keyword.get(opts, :link_preview_resolver),
      launcher: Keyword.get(opts, :link_preview_launcher),
      event_sink: Keyword.get(opts, :event_sink),
      store: store(opts),
      store_opts: Keyword.get(opts, :store_opts, [])
    )
  end

  # A request settled here rather than by a turn (an inline answer, a deferred
  # command's end) streamed nothing that ends the turn its `accepted` opened
  # on the phones, so a completed one ends it with `turn_done` (mobile
  # protocol 2), on every phone, as its reply reached them. A failed one is
  # left to the phone's `request_status`.
  defp after_settle(profile, request, opts) do
    with :ok <- end_phone_turn(profile, request, opts) do
      schedule_settled_push(profile, request, opts)
    end
  end

  defp end_phone_turn(profile, %{status: "completed", client_msg_id: client_id}, opts) do
    event = Output.turn_done(Mobile.request_turn_id(client_id))
    Keyword.fetch!(opts, :event_sink).({:phones, profile}, event)
  end

  defp end_phone_turn(_profile, %{status: "failed"}, _opts), do: :ok

  defp schedule_settled_push(profile, request, opts) do
    case Map.get(request, :result_server_seq) do
      server_seq when is_integer(server_seq) and server_seq > 0 ->
        Mobile.push_row(profile, server_seq,
          store: store(opts),
          store_opts: Keyword.get(opts, :store_opts, []),
          push: Keyword.get(opts, :push),
          push_launcher: Keyword.get(opts, :push_launcher),
          phones: Keyword.get(opts, :phones)
        )

      _none ->
        :ok
    end
  end

  # A caller without a sink of its own (boot recovery) replies through the
  # device registry, which is where every mobile socket attaches.
  defp with_default_sink(opts), do: Keyword.put_new(opts, :event_sink, &emit_registered/2)

  defp emit_registered({:device, device_id}, event),
    do: DeviceRegistry.send_device_event(device_id, event)

  defp emit_registered({:profile, profile}, event), do: Fanout.announce(profile, event)

  defp emit_registered({:phones, profile}, event),
    do: Fanout.announce(profile, event, audience: :mobile)

  defp authenticated_device(%{
         transport: :mobile,
         authenticated_device_id: device_id
       })
       when is_binary(device_id) and device_id != "",
       do: {:ok, device_id}

  defp authenticated_device(_context), do: {:error, :unauthenticated_mobile_transport}

  defp store(opts), do: Keyword.get(opts, :store, Timeline)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
