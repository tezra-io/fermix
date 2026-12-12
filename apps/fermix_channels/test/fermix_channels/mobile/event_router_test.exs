defmodule FermixChannels.Mobile.EventRouterTest do
  use ExUnit.Case, async: true

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Output
  alias FermixChannels.Mobile.EventRouter
  alias FermixChannels.Mobile.Protocol
  alias FermixChannels.Mobile.RequestCoordinator
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo

  # An arrival across processes and the SQLite store, on a loaded runner.
  @arrival_ms 10_000

  defmodule StoreStub do
    def claim_client_request(_profile, "duplicate", _type, _payload, _opts) do
      {:ok, {:duplicate, %{status: "completed", result_server_seq: 44}}}
    end

    def claim_client_request(_profile, "conflict", _type, _payload, _opts) do
      {:ok, {:conflict, %{status: "completed"}}}
    end

    def claim_client_request(_profile, "stranded", _type, _payload, _opts) do
      {:ok, {:duplicate, %{status: "accepted", result_server_seq: nil}}}
    end

    def claim_client_request(profile, id, type, payload, opts) do
      send(self(), {:claimed, profile, id, type, payload, opts[:authenticated_device_id]})
      {:ok, {:claimed, %{status: "running"}}}
    end

    def append_client_message(profile, client_id, attrs, _opts) do
      send(self(), {:appended, profile, attrs})

      status = if client_id == "stranded", do: :existing, else: :created

      row =
        Map.merge(attrs, %{
          role: "user",
          client_msg_id: client_id,
          server_seq: 12,
          created_at: ~U[2026-08-12 12:00:00Z]
        })

      {:ok, {status, row}}
    end

    def settle_client_request(profile, id, status, fields, _opts) do
      send(self(), {:settled, profile, id, status, fields})
      {:ok, Map.merge(fields, %{status: Atom.to_string(status), result_server_seq: nil})}
    end

    def complete_client_request(profile, id, attempt, fields, _opts) do
      send(self(), {:completed, profile, id, attempt, fields})
      seq = if id in ["command-output", "deferred-output"], do: 88, else: nil
      {:ok, %{client_msg_id: id, status: "completed", attempt: attempt, result_server_seq: seq}}
    end

    def fail_client_request(profile, id, attempt, fields, _opts) do
      send(self(), {:failed, profile, id, attempt, fields})
      {:ok, %{client_msg_id: id, status: "failed", attempt: attempt, result_server_seq: 88}}
    end

    def update_client_message(profile, id, attempt, attrs, _opts) do
      send(self(), {:enriched, profile, id, attempt, attrs})
      {:ok, Map.merge(attrs, %{server_seq: 12})}
    end

    def history_page("main", opts) do
      case Keyword.get(opts, :after_seq) do
        87 -> {:ok, %{messages: [timeline_row(88, "done")], next_after_seq: 88}}
        50 -> {:ok, %{messages: [previewed_row()], next_after_seq: 51}}
        _other -> {:ok, %{messages: [timeline_row(9, "hi")], next_after_seq: 9}}
      end
    end

    # The push cursor a row's push task moves once it has ended, or the
    # settle moves past a row written while the phone channel is switched off.
    def advance_push_cursor("main", server_seq, _opts) do
      send(self(), {:push_cursor, "main", server_seq})
      {:ok, server_seq}
    end

    # A proactive row written before FEAT-4, with the preview STB-11 stores.
    defp previewed_row do
      image = String.duplicate("b", 64)

      51
      |> timeline_row("see https://example.com")
      |> Map.put(:metadata, %{"turn_id" => nil})
      |> Map.put(:link_previews, [
        %{
          "url" => "https://example.com",
          "site" => "Example",
          "title" => "Example",
          "image" => %{
            "ref" => image,
            "sha256" => image,
            "kind" => "image",
            "mime" => "image/png",
            "size_bytes" => 9
          }
        }
      ])
    end

    # Shaped exactly like `Repo.mobile_timeline_row()`, internal columns included.
    defp timeline_row(server_seq, content) do
      %{
        agent_id: "agent",
        owner_id: "owner",
        profile_id: "main",
        server_seq: server_seq,
        kind: "text",
        role: "assistant",
        content: content,
        client_msg_id: nil,
        in_reply_to: "client-1",
        media_refs: [],
        metadata: nil,
        proactive_key: nil,
        request_client_msg_id: "client-1",
        request_attempt: 3,
        output_key: "final",
        created_at: ~U[2026-08-12 12:00:00Z]
      }
    end

    def attach_link_preview(profile, server_seq, preview, _opts) do
      send(self(), {:preview_attached, profile, server_seq, preview})
      {:ok, %{server_seq: server_seq, link_previews: [preview]}}
    end

    def advance_read_frontier("main", reported, _opts), do: {:ok, max(8, reported)}
  end

  defmodule CoordinatorStub do
    def epoch(:coordinator), do: "boot-router"

    def acquire(_server, _profile, "duplicate", _opts) do
      {:ok, {:completed, %{attempt: 1, result_server_seq: 44}}}
    end

    def acquire(_server, _profile, _id, opts) do
      send(self(), {:acquired, opts})
      {:ok, {:started, %{attempt: 3}}}
    end

    def handoff(_server, profile, id, attempt, owner) do
      send(self(), {:handoff, profile, id, attempt, owner})
      :ok
    end
  end

  defmodule GatewayStub do
    def ingest(messages, opts) do
      send(self(), {:gateway_ingest, messages, opts})
      :ok
    end
  end

  defmodule DeferredGatewayStub do
    def ingest(messages, opts) do
      finish = opts |> Keyword.fetch!(:defer_command_fn) |> then(& &1.())
      send(self(), {:gateway_ingest, messages, opts})
      send(self(), {:deferred_finish, finish})
      :ok
    end
  end

  defmodule MediaStoreStub do
    def attachment(:media, "photo-1") do
      {:ok,
       %{
         attach_id: "photo-1",
         ref: String.duplicate("a", 64),
         kind: "image",
         mime_type: "image/jpeg",
         size_bytes: 42
       }}
    end

    def attachment(:media, "doc-1") do
      {:ok,
       %{
         attach_id: "doc-1",
         ref: String.duplicate("b", 64),
         kind: "document",
         mime_type: "application/pdf",
         size_bytes: 3,
         file_name: "answer.pdf"
       }}
    end

    def attachment(:media, "clip-1") do
      {:ok,
       %{
         attach_id: "clip-1",
         ref: String.duplicate("c", 64),
         kind: "video",
         mime_type: "video/mp4",
         size_bytes: 900,
         file_name: "clip.mp4"
       }}
    end

    def attachment(:media, "clip-1-poster") do
      {:ok,
       %{
         attach_id: "clip-1-poster",
         ref: String.duplicate("d", 64),
         kind: "image",
         mime_type: "image/jpeg",
         size_bytes: 40,
         poster_of: "clip-1"
       }}
    end

    def attachment(:media, _id), do: {:error, :unknown_attachment}
  end

  # Blocks the pre-ingest span until the test releases it, which is the window
  # in which the router process is killed.
  defmodule GatedMediaStore do
    def attachment(test_pid, attach_id) do
      send(test_pid, {:media_wait, self(), attach_id})

      receive do
        {:media_release, attachment} -> {:ok, attachment}
      after
        5_000 -> {:error, :media_gate_timeout}
      end
    end
  end

  defmodule BrokenRequestStore do
    def get_client_request("main", _id, _opts), do: {:error, :repo_unavailable}
  end

  defmodule CrashingMediaStore do
    def attachment(_server, "raise-1"), do: raise("attachment store exploded")
    def attachment(_server, "exit-1"), do: exit(:attachment_store_down)
  end

  # Stands in for `Companion.Turns`: a request whose id is in `turned` became a
  # turn; any other is handed back to the test to settle in its own process, as
  # Turns settles it, and every cancel it is asked for is reported.
  defmodule TurnsStub do
    use GenServer

    def start_link({test_pid, turned}), do: GenServer.start_link(__MODULE__, {test_pid, turned})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:cancel, profile, client_id}, _from, {test_pid, _turned} = state) do
      send(test_pid, {:turn_cancelled, profile, client_id})
      {:reply, :ok, state}
    end

    @impl true
    def handle_cast(
          {:settle_unless_handed_off, {_profile, client_id}, _attempt, %{settle: settle}},
          {test_pid, turned} = state
        ) do
      if client_id not in turned, do: send(test_pid, {:settle_inline, client_id, settle})
      {:noreply, state}
    end
  end

  defmodule ForwardingGatewayStub do
    def ingest(messages, opts) do
      send(Keyword.fetch!(opts, :agent_server), {:gateway_ingest, messages, opts})
      :ok
    end
  end

  setup do
    test_pid = self()
    turns = start_supervised!({TurnsStub, {test_pid, ["client-1", "phone-row-1"]}})

    opts = [
      settlement_owner: turns,
      store: StoreStub,
      coordinator: CoordinatorStub,
      request_coordinator: :coordinator,
      gateway: GatewayStub,
      media_store: MediaStoreStub,
      media_server: :media,
      event_sink: fn target, event ->
        send(test_pid, {:event, target, event})
        :ok
      end,
      agent: FermixChannels.Gateway.Queue,
      agent_server: self(),
      link_preview_launcher: fn task ->
        send(test_pid, :previews_started)
        task.()
        :ok
      end,
      link_preview_resolver: fn links, _store_thumbnail, on_preview ->
        send(test_pid, {:previews_resolved, links})

        on_preview.(%{
          link: "https://example.com",
          url: "https://example.com",
          site: "Example",
          title: "Example title",
          description: nil,
          image: nil
        })

        {:ok, []}
      end
    ]

    context = %{transport: :mobile, authenticated_device_id: "device-1"}
    {:ok, opts: opts, context: context}
  end

  test "a claimed message is durably recorded and enters Gateway with transport proof", ctx do
    test_pid = self()

    approvals =
      start_supervised!(
        {Approvals,
         name: nil,
         schedule: fn _message, _delay -> make_ref() end,
         announce: fn profile, event, audience ->
           send(test_pid, {:announced, profile, event, audience})
           :ok
         end},
        id: :resolution_approvals
      )

    token = "SECRET-TOKEN"
    card = Output.approval(%{kind: :sandbox, text: "Allow?", token: token})
    assert :ok = Approvals.announce(approvals, "main", card, :mobile)
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :approvals, approvals)}

    event =
      decoded("msg", %{
        "client_msg_id" => "client-1",
        "profile_id" => "main",
        "text" => "look at https://example.com",
        "attach_ids" => ["photo-1"]
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)
    assert_received {:claimed, "main", "client-1", "msg", _payload, "device-1"}

    assert_received {:appended, "main",
                     %{
                       content: "look at https://example.com",
                       media_refs: [ref]
                     }}

    assert ref["ref"] == String.duplicate("a", 64)
    assert_received {:event, {:device, "device-1"}, %{"t" => "accepted", "duplicate" => false}}

    assert_received {:gateway_ingest, [message], gateway_opts}
    assert message.channel == "mobile"
    assert message.chat_id == "main"
    assert [%{file_id: "photo-1", hint: :photo}] = message.attachments
    assert gateway_opts[:ingress_context] == ctx.context
    assert message.metadata.mobile_attempt == 3

    assert :ok = gateway_opts[:ingest_enriched_fn].(%{message | content: "enriched"})
    assert_received {:enriched, "main", "client-1", 3, %{content: "enriched"}}
    resolution = gateway_opts[:approval_resolution_fn]
    assert :ok = resolution.(%{kind: :sandbox, token: token, outcome: :approved})
    # A resolved card is no longer sent to a client that connects later, and
    # its resolution reaches only the transport that raised it (R1-2).
    assert Approvals.pending(approvals, "main", :mobile) == []

    assert_received {:announced, "main",
                     %{
                       "t" => "approval_resolved",
                       "approval_id" => approval_id,
                       "outcome" => "approved"
                     }, :mobile}

    refute approval_id =~ token
    assert_received :previews_started
    assert_received {:previews_resolved, ["https://example.com"]}
    assert_received {:preview_attached, "main", 12, %{"url" => "https://example.com"}}

    assert_received {:event, {:profile, "main"},
                     %{
                       "t" => "link_preview",
                       "in_reply_to" => 12,
                       "url" => "https://example.com"
                     } = preview}

    refute Map.has_key?(preview, "description")
    refute Map.has_key?(preview, "image_ref")

    # The stored preview changed the row, which the Mac hears as `row_updated`.
    assert_received {:event, {:profile, "main"},
                     %{"t" => "row_updated", "profile_id" => "main", "server_seq" => 12}}
  end

  # M66: a voice note's transcript replaces its row's text through the
  # gateway's enrichment, and the Mac hears that the row changed; a text the
  # enrichment leaves as it was announces nothing.
  test "an enrichment that changes the row's text announces row_updated, and only then", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "client-1",
        "profile_id" => "main",
        "text" => "",
        "attach_ids" => ["clip-1"]
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)
    assert_received {:gateway_ingest, [message], gateway_opts}
    enrich = gateway_opts[:ingest_enriched_fn]

    assert :ok = enrich.(message)
    assert_received {:enriched, "main", "client-1", 3, %{content: ""}}
    refute_received {:event, _target, %{"t" => "row_updated"}}

    assert :ok = enrich.(%{message | content: "Pick up milk"})
    assert_received {:enriched, "main", "client-1", 3, %{content: "Pick up milk"}}

    assert_received {:event, {:profile, "main"},
                     %{"t" => "row_updated", "profile_id" => "main", "server_seq" => 12}}

    refute_received {:event, _target, %{"t" => "row_updated"}}
  end

  # The Mac's companion connections and every phone share the phone's
  # timeline, so the phone's user row reaches all of them as it is written.
  test "a phone's user row is announced to everyone watching the profile", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "phone-row-1",
        "profile_id" => "main",
        "text" => "from the phone",
        "attach_ids" => []
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)

    assert_receive {:event, {:profile, "main"},
                    %{
                      "t" => "row",
                      "profile_id" => "main",
                      "server_seq" => 12,
                      "role" => "user",
                      "text" => "from the phone",
                      "client_msg_id" => "phone-row-1"
                    }}
  end

  # R1-6: another phone renders the row whole, its photo included, as a
  # history page would give it.
  test "a phone's photo row reaches the other phones with its attachment", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "phone-row-1",
        "profile_id" => "main",
        "text" => "look",
        "attach_ids" => ["photo-1"]
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)

    assert_receive {:event, {:profile, "main"},
                    %{"t" => "row", "kind" => "media", "media_refs" => [ref]} = row}

    assert ref["ref"] == String.duplicate("a", 64)
    refute Enum.any?(row, fn {_field, value} -> is_nil(value) end)
  end

  # M67: a still sent with `poster_of` is its video's poster frame, not an
  # attachment of its own, and no row shows it.
  test "a still sent as a video's poster rides with that video, not on its own", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "poster-1",
        "profile_id" => "main",
        "text" => "",
        "attach_ids" => ["clip-1-poster", "clip-1"]
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)
    assert_received {:gateway_ingest, [message], _gateway_opts}

    assert [
             %{
               file_id: "clip-1",
               hint: :video,
               file_name: "clip.mp4",
               poster: %{file_id: "clip-1-poster", mime_type: "image/jpeg", size_bytes: 40}
             }
           ] = message.attachments

    assert_received {:appended, "main", %{media_refs: [ref]}}
    assert ref["ref"] == String.duplicate("c", 64)
  end

  test "a poster whose video is not in the message is refused, never dropped", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "poster-alone",
        "profile_id" => "main",
        "text" => "",
        "attach_ids" => ["clip-1-poster"]
      })

    assert {:error, {:invalid_field, "poster_of"}} =
             EventRouter.route(event, ctx.context, ctx.opts)

    refute_received {:gateway_ingest, _messages, _opts}
  end

  # Without a sink of its own (boot recovery), a profile event reaches the
  # Mac's connections as well as the phones.
  test "the default sink announces a profile event on both transports", ctx do
    {:ok, _owner} = Registry.register(Companion.registry(), "main", nil)
    read = decoded("read_state", %{"profile_id" => "main", "read_up_to_seq" => 11})

    assert :ok = EventRouter.route(read, ctx.context, Keyword.delete(ctx.opts, :event_sink))
    assert_receive {:companion_event, %{"t" => "read_state", "read_up_to_seq" => 11}}
  end

  # A `msg` or `command` the gateway answered without a turn (a slash command
  # typed as text, an empty message, an ingress failure it replied to) is
  # complete once ingest returns, instead of staying `running` and being run
  # again at every boot.
  test "a request answered without a turn is completed once ingest returns", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "inline-1",
        "profile_id" => "main",
        "text" => "/status",
        "attach_ids" => []
      })

    owner = ctx.opts[:settlement_owner]
    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)
    assert_received {:gateway_ingest, [_message], _gateway_opts}

    # Turns decides, in order with the hand-offs, that none was made, and
    # settles the request; its fence is Turns' from the moment ingest returns.
    assert_received {:handoff, "main", "inline-1", 3, ^owner}
    assert_receive {:settle_inline, "inline-1", settle}
    refute_received {:completed, "main", "inline-1", 3, %{}}
    assert :ok = settle.()
    assert_received {:completed, "main", "inline-1", 3, %{}}

    # The phone's `accepted` opened a turn no turn ran to end: every phone is
    # told it ended, and the Mac, which never saw it, is not.
    assert_received {:event, {:phones, "main"},
                     %{"t" => "turn_done", "turn_id" => "turn-inline-1"}}
  end

  # R2-1: a `msg` the gateway reads as a deferring command (`/bg` typed in the
  # composer) has the lifecycle a `command` has.
  test "a message whose command defers stays running until its terminal callback", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "deferred-output",
        "profile_id" => "main",
        "text" => "/background do it",
        "attach_ids" => []
      })

    opts = Keyword.put(ctx.opts, :gateway, DeferredGatewayStub)
    assert :ok = EventRouter.route(event, ctx.context, opts)
    assert_received {:deferred_finish, finish}
    _turns = :sys.get_state(ctx.opts[:settlement_owner])
    refute_received {:settle_inline, "deferred-output", _settle}
    refute_received {:completed, "main", "deferred-output", 3, %{}}

    assert :ok = finish.(:completed)
    assert_received {:completed, "main", "deferred-output", 3, %{}}

    assert_received {:event, {:phones, "main"},
                     %{"t" => "turn_done", "turn_id" => "turn-deferred-output"}}
  end

  test "a request that became a turn is left to the turn, its fence on the owner", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "client-1",
        "profile_id" => "main",
        "text" => "think about it",
        "attach_ids" => []
      })

    owner = ctx.opts[:settlement_owner]
    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)
    assert_received {:handoff, "main", "client-1", 3, ^owner}
    refute_received {:completed, "main", "client-1", _attempt, _fields}
  end

  # The phone stops one request's turn as the Mac does: the mark first, then
  # the settlement owner that handed the turn to the queue.
  test "cancel marks the named request, then stops its turn", ctx do
    store_opts = [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]
    claim = store_opts ++ [transport: "mobile", authenticated_device_id: "device-1"]
    claim = claim ++ [runner_epoch: "boot-1"]
    payload = %{"client_msg_id" => "phone-cancel", "profile_id" => "main"}

    assert {:ok, {:claimed, _request}} =
             Timeline.claim_client_request("main", "phone-cancel", "msg", payload, claim)

    opts = Keyword.merge(ctx.opts, store: Timeline, store_opts: store_opts)
    cancel = decoded("cancel", %{"profile_id" => "main", "client_msg_id" => "phone-cancel"})

    assert :ok = EventRouter.route(cancel, ctx.context, opts)
    assert_received {:turn_cancelled, "main", "phone-cancel"}

    assert {:ok, %{cancelled_at: %DateTime{}}} =
             Timeline.get_client_request("main", "phone-cancel", store_opts)

    unknown = decoded("cancel", %{"profile_id" => "main", "client_msg_id" => "never-sent"})
    assert :ok = EventRouter.route(unknown, ctx.context, opts)
    refute_received {:turn_cancelled, _profile, "never-sent"}
  end

  # The wire allows any u64 cursor; SQLite holds i64. On the phone's transport a
  # cursor past every row answers an empty page, and a read frontier past the
  # history clamps to its head, with the Repo process untouched.
  test "cursors beyond SQLite's range answer on the phone's transport", ctx do
    repo = start_mobile_repo()
    store_opts = [repo: repo, agent_id: "agent-a", owner_id: "owner-a"]
    assert {:ok, _row} = Timeline.append("main", %{role: "user", content: "hi"}, store_opts)
    opts = Keyword.merge(ctx.opts, store: Timeline, store_opts: store_opts)
    repo_pid = Process.whereis(repo)

    for cursor <- [
          9_223_372_036_854_775_807,
          9_223_372_036_854_775_808,
          18_446_744_073_709_551_615
        ] do
      pull =
        decoded("history_pull", %{"profile_id" => "main", "after_seq" => cursor, "limit" => 5})

      assert :ok = EventRouter.route(pull, ctx.context, opts)

      assert_received {:event, {:device, "device-1"},
                       %{"t" => "history_page", "messages" => [], "next_after_seq" => ^cursor}}

      read = decoded("read_state", %{"profile_id" => "main", "read_up_to_seq" => cursor})
      assert :ok = EventRouter.route(read, ctx.context, opts)
      assert_received {:event, {:profile, "main"}, %{"t" => "read_state", "read_up_to_seq" => 1}}
    end

    assert Process.whereis(repo) == repo_pid
  end

  # One page must fit the one event the phone's transport carries: rows are
  # cut at the byte budget and the cursor names the last one sent.
  test "a history page is cut to the phone's byte budget", ctx do
    store_opts = [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]
    long = String.duplicate("x", 100 * 1_024)

    for _row <- 1..4 do
      assert {:ok, _row} =
               Timeline.append("main", %{role: "assistant", content: long}, store_opts)
    end

    opts = Keyword.merge(ctx.opts, store: Timeline, store_opts: store_opts)
    pull = decoded("history_pull", %{"profile_id" => "main", "after_seq" => 0, "limit" => 10})
    assert :ok = EventRouter.route(pull, ctx.context, opts)

    assert_received {:event, {:device, "device-1"},
                     %{"t" => "history_page", "messages" => messages} = page}

    assert Enum.map(messages, & &1["server_seq"]) == [1, 2]
    assert page["next_after_seq"] == 2
    assert page["history_head_seq"] == 4
    assert byte_size(Jason.encode!(page)) <= 256 * 1_024

    huge = String.duplicate("y", 300 * 1_024)
    assert {:ok, _row} = Timeline.append("main", %{role: "assistant", content: huge}, store_opts)
    pull = decoded("history_pull", %{"profile_id" => "main", "after_seq" => 4, "limit" => 10})
    assert :ok = EventRouter.route(pull, ctx.context, opts)

    assert_received {:event, {:device, "device-1"},
                     %{"t" => "history_page", "messages" => [%{"server_seq" => 5}]}}
  end

  # A reconnecting phone asks how the requests it never saw end stand, and
  # ends the turns of those that ended while it was away (mobile protocol 2).
  test "request_status answers each held request from its durable claim, in order", ctx do
    store_opts = [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]

    claim =
      store_opts ++
        [transport: "mobile", authenticated_device_id: "device-1", runner_epoch: "boot-1"]

    for id <- ~w(waiting running done failed stopped unsure) do
      payload = %{"client_msg_id" => id, "profile_id" => "main"}

      assert {:ok, {:claimed, _request}} =
               Timeline.claim_client_request("main", id, "msg", payload, claim)
    end

    for id <- ~w(running done failed stopped unsure) do
      assert {:ok, {:started, %{attempt: 1}}} =
               Timeline.start_client_request("main", id, "boot-1", store_opts)
    end

    # Another boot ran it: a later boot settles it uncertain (M75).
    assert {:ok, {:settled_uncertain, _unsure}} =
             Timeline.start_client_request("main", "unsure", "boot-2", store_opts)

    done = %{result_server_seq: 7, turn_id: "turn-done"}
    assert {:ok, _done} = Timeline.complete_client_request("main", "done", 1, done, store_opts)
    failure = %{error: %{type: "msg", reason: ":timeout"}}
    assert {:ok, _failed} = Timeline.fail_client_request("main", "failed", 1, failure, store_opts)

    assert {:ok, {:marked, _stopped}} =
             Timeline.cancel_client_request("main", "stopped", store_opts)

    assert {:ok, _stopped} =
             Timeline.fail_client_request("main", "stopped", 1, failure, store_opts)

    opts = Keyword.merge(ctx.opts, store: Timeline, store_opts: store_opts)
    ids = ~w(done never waiting running failed stopped unsure)
    status = decoded("request_status", %{"client_msg_ids" => ids})
    assert :ok = EventRouter.route(status, ctx.context, opts)

    assert_received {:event, {:device, "device-1"}, %{"t" => "request_status_page"} = page}

    assert page["requests"] == [
             %{
               "client_msg_id" => "done",
               "status" => "completed",
               "turn_id" => "turn-done",
               "result_server_seq" => 7
             },
             %{"client_msg_id" => "waiting", "status" => "accepted"},
             %{"client_msg_id" => "running", "status" => "running"},
             %{"client_msg_id" => "failed", "status" => "failed", "error" => "request_failed"},
             %{"client_msg_id" => "stopped", "status" => "failed", "error" => "cancelled"},
             %{
               "client_msg_id" => "unsure",
               "status" => "failed",
               "error" => "uncertain_after_restart"
             }
           ]

    assert {:ok, _frames} =
             Protocol.encode_server_event(
               "request_status_page",
               Map.delete(page, "t"),
               1,
               <<>>,
               []
             )
  end

  test "request_status fails loudly when the store cannot answer", ctx do
    opts = Keyword.put(ctx.opts, :store, BrokenRequestStore)
    status = decoded("request_status", %{"client_msg_ids" => ["any"]})

    assert {:error, :repo_unavailable} = EventRouter.route(status, ctx.context, opts)
    refute_received {:event, _target, %{"t" => "request_status_page"}}
  end

  # A fresh phone pulls the newest page first, then older ones (mobile protocol
  # 2): a backward page names its cursor `prev_before_seq`, only while an older
  # row exists, and carries `next_after_seq` as every page on this wire does.
  test "a backward pull answers the newest rows before the cursor, in the phone's page shape",
       ctx do
    store_opts = [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]

    for index <- 1..5 do
      assert {:ok, _row} =
               Timeline.append("main", %{role: "user", content: "row #{index}"}, store_opts)
    end

    opts = Keyword.merge(ctx.opts, store: Timeline, store_opts: store_opts)

    newest = backward_page(6, 2, opts, ctx)
    assert Enum.map(newest["messages"], & &1["server_seq"]) == [4, 5]
    assert newest["prev_before_seq"] == 4
    assert newest["next_after_seq"] == 5
    assert newest["history_head_seq"] == 5
    refute Map.has_key?(newest, "next_before_seq")

    oldest = backward_page(3, 5, opts, ctx)
    assert Enum.map(oldest["messages"], & &1["server_seq"]) == [1, 2]
    refute Map.has_key?(oldest, "prev_before_seq")
    assert oldest["next_after_seq"] == 2

    empty = backward_page(1, 5, opts, ctx)
    assert empty["messages"] == []
    refute Map.has_key?(empty, "prev_before_seq")
    assert empty["next_after_seq"] == 0
  end

  test "a backward page cut to the byte budget keeps its newest rows", ctx do
    store_opts = [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]
    long = String.duplicate("x", 100 * 1_024)

    for _row <- 1..4 do
      assert {:ok, _row} =
               Timeline.append("main", %{role: "assistant", content: long}, store_opts)
    end

    opts = Keyword.merge(ctx.opts, store: Timeline, store_opts: store_opts)
    page = backward_page(5, 10, opts, ctx)

    assert Enum.map(page["messages"], & &1["server_seq"]) == [3, 4]
    assert page["prev_before_seq"] == 3
    assert page["next_after_seq"] == 4
  end

  # One wire object, one rule: an absent optional field is an absent key, never
  # an explicit null. `Channels.Mobile` already omits it, so the inbound side
  # must too or the client sees two shapes for the same `mediaRef`.
  test "a timeline media ref omits the filename an attachment does not carry", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "client-refs",
        "profile_id" => "main",
        "text" => "look",
        "attach_ids" => ["photo-1", "doc-1"]
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)
    assert_received {:appended, "main", %{media_refs: [unnamed, named]}}

    refute Map.has_key?(unnamed, "filename")
    assert named["filename"] == "answer.pdf"
  end

  test "accepted fanout failure never gates durable execution", ctx do
    test_pid = self()

    opts =
      Keyword.put(ctx.opts, :event_sink, fn
        {:device, "device-1"}, %{"t" => "accepted"} ->
          {:error, :disconnected}

        target, event ->
          send(test_pid, {:event, target, event})
          :ok
      end)

    event =
      decoded("msg", %{
        "client_msg_id" => "client-disconnected",
        "profile_id" => "main",
        "text" => "still run",
        "attach_ids" => []
      })

    assert :ok = EventRouter.route(event, ctx.context, opts)
    assert_received {:appended, "main", %{content: "still run"}}
    assert_received {:gateway_ingest, [_message], _gateway_opts}
    refute_received {:settled, "main", "client-disconnected", :failed, _fields}
  end

  test "a stored request is recovered with a new fenced attempt", ctx do
    row = %{
      profile_id: "main",
      client_msg_id: "stranded",
      request_type: "msg",
      payload: %{
        "client_msg_id" => "stranded",
        "profile_id" => "main",
        "text" => "recover",
        "attach_ids" => []
      }
    }

    assert :ok = EventRouter.recover_request(row, ctx.context, ctx.opts)
    assert_received {:appended, "main", %{content: "recover"}}
    assert_received {:gateway_ingest, [message], _gateway_opts}
    assert message.metadata.mobile_attempt == 3
    refute_received :previews_started
  end

  test "a durable duplicate is acknowledged without running Gateway twice", ctx do
    event =
      decoded("msg", %{
        "client_msg_id" => "duplicate",
        "profile_id" => "main",
        "text" => "same",
        "attach_ids" => []
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)

    assert_received {:event, {:device, "device-1"},
                     %{"t" => "accepted", "duplicate" => true, "server_seq" => 44}}

    refute_received {:gateway_ingest, _messages, _opts}
  end

  test "a reused client id with different content fails loud", ctx do
    event =
      decoded("command", %{
        "client_msg_id" => "conflict",
        "profile_id" => "main",
        "name" => "help"
      })

    assert {:error, :client_message_conflict} = EventRouter.route(event, ctx.context, ctx.opts)
    refute_received {:event, {:device, "device-1"}, %{"t" => "error"}}
  end

  test "a synchronous command coalesces push after Gateway returns", ctx do
    test_pid = self()

    opts =
      Keyword.merge(ctx.opts,
        push_launcher: fn task ->
          task.()
          :ok
        end,
        push: fn profile, seq, preview ->
          send(test_pid, {:push, profile, seq, preview})
          {:ok, %{status: :sent, sent: 1}}
        end,
        phones: fn -> :served end
      )

    event =
      decoded("command", %{
        "client_msg_id" => "command-output",
        "profile_id" => "main",
        "name" => "help"
      })

    assert :ok = EventRouter.route(event, ctx.context, opts)
    assert_received {:gateway_ingest, [_message], _gateway_opts}
    assert_receive {:settle_inline, "command-output", settle}
    assert :ok = settle.()
    assert_received {:completed, "main", "command-output", 3, %{}}
    assert_received {:push, "main", 88, "done"}
    refute_received {:push, _, _, _}
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4: a reply settled after the phone channel
  # was switched off (its request was in flight) is pushed to nobody, then or
  # later: the cursor passes over it.
  test "a reply settled while the phone channel is switched off is passed over", ctx do
    opts =
      Keyword.merge(ctx.opts,
        push_launcher: fn _task -> flunk("a push task was launched") end,
        phones: fn -> :off end
      )

    event =
      decoded("command", %{
        "client_msg_id" => "command-output",
        "profile_id" => "main",
        "name" => "help"
      })

    assert :ok = EventRouter.route(event, ctx.context, opts)
    assert_receive {:settle_inline, "command-output", settle}
    assert :ok = settle.()
    assert_received {:completed, "main", "command-output", 3, %{}}
    assert_received {:push_cursor, "main", 88}
  end

  test "a deferred command remains running until its terminal callback", ctx do
    test_pid = self()

    opts =
      Keyword.merge(ctx.opts,
        gateway: DeferredGatewayStub,
        push_launcher: fn task ->
          task.()
          :ok
        end,
        push: fn profile, seq, preview ->
          send(test_pid, {:push, profile, seq, preview})
          {:ok, %{status: :sent, sent: 1}}
        end,
        phones: fn -> :served end
      )

    event =
      decoded("command", %{
        "client_msg_id" => "deferred-output",
        "profile_id" => "main",
        "name" => "background",
        "args" => "do it"
      })

    assert :ok = EventRouter.route(event, ctx.context, opts)
    assert_received {:gateway_ingest, [message], _gateway_opts}
    assert message.content == "/background do it"
    assert_received {:deferred_finish, finish}
    refute_received {:completed, "main", "deferred-output", 3, %{}}

    assert :ok = finish.(:completed)
    assert_received {:completed, "main", "deferred-output", 3, %{}}
    assert_received {:push, "main", 88, "done"}
    refute_received {:push, _, _, _}
  end

  test "a command whose args are not a string is refused and settled failed", ctx do
    event =
      decoded("command", %{
        "client_msg_id" => "bad-args",
        "profile_id" => "main",
        "name" => "background",
        "args" => ["do", "it"]
      })

    assert {:error, :invalid_command} = EventRouter.route(event, ctx.context, ctx.opts)
    refute_received {:gateway_ingest, _messages, _opts}
    assert_received {:failed, "main", "bad-args", 3, %{error: %{type: "command"}}}
  end

  test "a history page ships the exported message shape, never the store row", ctx do
    history = decoded("history_pull", %{"profile_id" => "main", "after_seq" => 0, "limit" => 20})
    assert :ok = EventRouter.route(history, ctx.context, ctx.opts)

    assert_received {:event, {:device, "device-1"},
                     %{"t" => "history_page", "messages" => [message]}}

    assert message == %{
             "server_seq" => 9,
             "role" => "assistant",
             "content" => "hi",
             "kind" => "text",
             "in_reply_to" => "client-1",
             "media_refs" => [],
             "ts" => "2026-08-12T12:00:00Z"
           }
  end

  test "a history row carries its link previews as the phone's cards, and no null", ctx do
    history = decoded("history_pull", %{"profile_id" => "main", "after_seq" => 50, "limit" => 20})
    assert :ok = EventRouter.route(history, ctx.context, ctx.opts)

    assert_received {:event, {:device, "device-1"},
                     %{"t" => "history_page", "messages" => [message]}}

    assert message["link_previews"] == [
             %{
               "url" => "https://example.com",
               "site" => "Example",
               "title" => "Example",
               "image_ref" => String.duplicate("b", 64)
             }
           ]

    refute Map.has_key?(message, "metadata")
  end

  test "history and monotonic read state use the durable store", ctx do
    history = decoded("history_pull", %{"profile_id" => "main", "after_seq" => 0, "limit" => 20})
    assert :ok = EventRouter.route(history, ctx.context, ctx.opts)

    assert_received {:event, {:device, "device-1"},
                     %{"t" => "history_page", "profile_id" => "main", "messages" => [_]}}

    read = decoded("read_state", %{"profile_id" => "main", "read_up_to_seq" => 11})
    assert :ok = EventRouter.route(read, ctx.context, ctx.opts)

    assert_received {:event, {:profile, "main"}, %{"t" => "read_state", "read_up_to_seq" => 11}}
  end

  test "mobile events cannot route without exact authenticated-device context", ctx do
    event = decoded("ping", %{})

    assert {:error, :unauthenticated_mobile_transport} = EventRouter.route(event, %{}, ctx.opts)

    assert {:error, :unauthenticated_mobile_transport} =
             EventRouter.route(
               event,
               %{transport: :acp, authenticated_device_id: "device-1"},
               ctx.opts
             )
  end

  test "a crash inside the pre-ingest span settles the attempt and still propagates", ctx do
    opts = Keyword.put(ctx.opts, :media_store, CrashingMediaStore)

    assert_raise RuntimeError, "attachment store exploded", fn ->
      EventRouter.route(crashing_event("raised", "raise-1"), ctx.context, opts)
    end

    assert_received {:failed, "main", "raised", 3, %{error: %{type: "msg"}}}

    assert catch_exit(EventRouter.route(crashing_event("exited", "exit-1"), ctx.context, opts)) ==
             :attachment_store_down

    assert_received {:failed, "main", "exited", 3, %{error: %{type: "msg"}}}
  end

  test "a runner killed before ingest releases its attempt so a resend re-runs" do
    test_pid = self()
    store_opts = [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]

    coordinator =
      start_supervised!(
        {RequestCoordinator,
         store: Timeline,
         store_opts: store_opts,
         recover?: false,
         boot_epoch: "boot-router-kill",
         name: nil}
      )

    opts = [
      settlement_owner:
        start_supervised!({TurnsStub, {test_pid, ["killed-runner"]}}, id: :killed_runner_turns),
      store: Timeline,
      store_opts: store_opts,
      request_coordinator: coordinator,
      gateway: ForwardingGatewayStub,
      media_store: GatedMediaStore,
      media_server: test_pid,
      agent_server: test_pid,
      link_preview_launcher: fn _task -> :ok end,
      event_sink: fn _target, _event -> :ok end
    ]

    context = %{transport: :mobile, authenticated_device_id: "device-1"}

    event =
      decoded("msg", %{
        "client_msg_id" => "killed-runner",
        "profile_id" => "main",
        "text" => "run me",
        "attach_ids" => ["photo-1"]
      })

    killed = spawn(fn -> EventRouter.route(event, context, opts) end)
    assert_receive {:media_wait, ^killed, "photo-1"}

    assert {:ok, %{status: "running", attempt: 1}} =
             Timeline.get_client_request("main", "killed-runner", store_opts)

    kill_and_settle(coordinator, killed)

    assert {:ok, %{status: "accepted", attempt: 1, runner_epoch: "boot-router-kill"}} =
             Timeline.get_client_request("main", "killed-runner", store_opts)

    resend = spawn(fn -> EventRouter.route(event, context, opts) end)
    assert_receive {:media_wait, ^resend, "photo-1"}
    send(resend, {:media_release, gated_attachment()})

    assert_receive {:gateway_ingest, [message], _gateway_opts}
    assert message.content == "run me"
    assert message.metadata.mobile_attempt == 2

    assert {:ok, %{status: "running", attempt: 2, runner_epoch: "boot-router-kill"}} =
             Timeline.get_client_request("main", "killed-runner", store_opts)
  end

  # M75: after a restart a request that may already have run is never run
  # again. One that never started a turn runs, unless the home moved or was
  # restored since (another engine, a new primary epoch); a turn another boot
  # started is settled, and its turn ends on every phone with the word that
  # says so. A phone that was away reads the same word from `request_status`.
  describe "a request another boot held" do
    test "at the same primary epoch, one never started runs; one another boot ran is settled",
         ctx do
      %{store_opts: store_opts} = held = held_store()
      record_primary_epoch(held, 2)

      for id <- ["phone-waiting", "phone-running", "phone-stopped"] do
        assert {:ok, {:claimed, _request}} = claim_held(held, id, "boot-earlier")
      end

      for id <- ["phone-running", "phone-stopped"] do
        assert {:ok, {:started, %{attempt: 1}}} =
                 Timeline.start_client_request("main", id, "boot-earlier", store_opts)
      end

      assert {:ok, {:marked, _request}} =
               Timeline.cancel_client_request("main", "phone-stopped", store_opts)

      start_recovering_coordinator(held, "boot-later", {:ok, 2}, :later_boot, ctx)

      assert_receive {:gateway_ingest, [%{id: "phone-waiting"} = message], _opts}, @arrival_ms
      assert message.metadata.mobile_attempt == 1

      assert_receive {:event, {:phones, "main"},
                      %{
                        "t" => "turn_error",
                        "turn_id" => "turn-phone-running",
                        "code" => "uncertain_after_restart"
                      }},
                     @arrival_ms

      assert_receive {:event, {:phones, "main"},
                      %{
                        "t" => "turn_error",
                        "turn_id" => "turn-phone-stopped",
                        "code" => "cancelled"
                      }},
                     @arrival_ms

      refute_receive {:gateway_ingest, [%{id: "phone-running"}], _opts}, 200
      refute_received {:gateway_ingest, [%{id: "phone-stopped"}], _opts}

      assert {:ok, %{status: "uncertain", attempt: 1, runner_epoch: "boot-earlier"}} =
               Timeline.get_client_request("main", "phone-running", store_opts)

      assert {:ok, %{status: "failed", cancelled_at: %DateTime{}}} =
               Timeline.get_client_request("main", "phone-stopped", store_opts)
    end

    test "after a move from epoch 2 to 3 every unfinished one is settled; the next boot is normal",
         ctx do
      %{store_opts: store_opts} = held = held_store()
      record_primary_epoch(held, 2)

      for id <- ["phone-waiting", "phone-running"] do
        assert {:ok, {:claimed, _request}} = claim_held(held, id, "boot-earlier")
      end

      assert {:ok, {:started, %{attempt: 1}}} =
               Timeline.start_client_request("main", "phone-running", "boot-earlier", store_opts)

      start_recovering_coordinator(held, "boot-moved", {:ok, 3}, :moved_boot, ctx)

      for id <- ["phone-waiting", "phone-running"] do
        turn_id = "turn-" <> id

        assert_receive {:event, {:phones, "main"},
                        %{
                          "t" => "turn_error",
                          "turn_id" => ^turn_id,
                          "code" => "uncertain_after_restart"
                        }},
                       @arrival_ms

        assert {:ok, %{status: "uncertain"}} = Timeline.get_client_request("main", id, store_opts)
      end

      refute_receive {:gateway_ingest, _messages, _opts}, 200
      assert {:ok, :unchanged} = record_primary_epoch(held, 3)

      # The next boot at 3 is the same engine: what it never started runs.
      assert {:ok, {:claimed, _request}} = claim_held(held, "phone-after", "boot-moved")
      start_recovering_coordinator(held, "boot-next", {:ok, 3}, :next_boot, ctx)

      assert_receive {:gateway_ingest, [%{id: "phone-after"}], _opts}, @arrival_ms

      assert {:ok, %{status: "running", runner_epoch: "boot-next"}} =
               Timeline.get_client_request("main", "phone-after", store_opts)
    end

    test "boot recovery runs again a request this boot holds", ctx do
      %{store_opts: store_opts} = held = held_store()
      assert {:ok, {:claimed, _request}} = claim_held(held, "phone-mine", "boot-now")

      assert {:ok, {:started, %{attempt: 1}}} =
               Timeline.start_client_request("main", "phone-mine", "boot-now", store_opts)

      # Its runner died under this boot, and this boot's coordinator restarted.
      assert {:ok, %{status: "accepted", runner_epoch: "boot-now"}} =
               Timeline.abandon_client_request("main", "phone-mine", 1, store_opts)

      start_recovering_coordinator(held, "boot-now", {:ok, 1}, :same_boot, ctx)

      assert_receive {:gateway_ingest, [message], _opts}, @arrival_ms
      assert message.content == "held"
      assert message.metadata.mobile_attempt == 2

      assert {:ok, %{status: "running", attempt: 2, runner_epoch: "boot-now"}} =
               Timeline.get_client_request("main", "phone-mine", store_opts)
    end

    # A cancel the owner made ends as the cancel, and a resend is told so again.
    test "a resend of one a restart settled cancelled is told cancelled again", ctx do
      %{store_opts: store_opts} = held = held_store()
      assert {:ok, {:claimed, _request}} = claim_held(held, "phone-stopped", "boot-earlier")

      assert {:ok, {:started, %{attempt: 1}}} =
               Timeline.start_client_request("main", "phone-stopped", "boot-earlier", store_opts)

      assert {:ok, {:marked, _request}} =
               Timeline.cancel_client_request("main", "phone-stopped", store_opts)

      assert {:ok, {:settled_cancelled, _request}} =
               Timeline.start_client_request("main", "phone-stopped", "boot-later", store_opts)

      coordinator =
        start_supervised!(
          {RequestCoordinator,
           store: Timeline,
           store_opts: store_opts,
           recover?: false,
           boot_epoch: "boot-later",
           name: nil},
          id: :cancelled_resend_coordinator
        )

      opts = held_router_opts(store_opts, coordinator, ctx, self())
      assert :ok = EventRouter.route(held_event("phone-stopped"), ctx.context, opts)

      assert_received {:event, {:device, "device-1"},
                       %{
                         "t" => "accepted",
                         "client_msg_id" => "phone-stopped",
                         "duplicate" => true
                       }}

      assert_received {:event, {:device, "device-1"},
                       %{
                         "t" => "turn_error",
                         "turn_id" => "turn-phone-stopped",
                         "code" => "cancelled"
                       }}

      refute_received {:gateway_ingest, _messages, _opts}
    end

    test "a resend of its id is a duplicate that never runs; a new id runs", ctx do
      %{store_opts: store_opts} = held = held_store()
      assert {:ok, {:claimed, _request}} = claim_held(held, "phone-again", "boot-earlier")

      assert {:ok, {:started, %{attempt: 1}}} =
               Timeline.start_client_request("main", "phone-again", "boot-earlier", store_opts)

      coordinator =
        start_supervised!(
          {RequestCoordinator,
           store: Timeline,
           store_opts: store_opts,
           recover?: false,
           boot_epoch: "boot-later",
           name: nil},
          id: :resend_coordinator
        )

      opts = held_router_opts(store_opts, coordinator, ctx, self())

      # The phone resends what it never saw end, under the same id. It reaches
      # the request before recovery does, and still never runs it.
      assert :ok = EventRouter.route(held_event("phone-again"), ctx.context, opts)

      assert_received {:event, {:device, "device-1"},
                       %{"t" => "accepted", "client_msg_id" => "phone-again", "duplicate" => true}}

      assert_received {:event, {:phones, "main"},
                       %{"t" => "turn_error", "turn_id" => "turn-phone-again"} = ending}

      assert ending["code"] == "uncertain_after_restart"

      # Settled once: a second resend (an outbox that missed the ending) is a
      # duplicate that never runs, and that phone alone is told the ending again.
      assert :ok = EventRouter.route(held_event("phone-again"), ctx.context, opts)

      assert_received {:event, {:device, "device-1"},
                       %{"t" => "accepted", "client_msg_id" => "phone-again", "duplicate" => true}}

      assert_received {:event, {:device, "device-1"}, ^ending}
      refute_received {:event, {:phones, "main"}, %{"t" => "turn_error"}}
      refute_received {:gateway_ingest, _messages, _opts}

      # Sending it again is a new request, under a new id.
      assert :ok = EventRouter.route(held_event("phone-again-2"), ctx.context, opts)

      assert_received {:event, {:device, "device-1"},
                       %{
                         "t" => "accepted",
                         "client_msg_id" => "phone-again-2",
                         "duplicate" => false
                       }}

      assert_receive {:gateway_ingest, [%{content: "held"}], _opts}

      assert {:ok, %{status: "uncertain"}} =
               Timeline.get_client_request("main", "phone-again", store_opts)

      assert {:ok, %{status: "running", runner_epoch: "boot-later"}} =
               Timeline.get_client_request("main", "phone-again-2", store_opts)
    end
  end

  test "an ingested client event counts one inbound message for the mobile channel", ctx do
    handler_id = attach_message_telemetry(self())
    on_exit(fn -> :telemetry.detach(handler_id) end)

    event =
      decoded("msg", %{
        "client_msg_id" => "client-telemetry",
        "profile_id" => "main",
        "text" => "hello",
        "attach_ids" => []
      })

    assert :ok = EventRouter.route(event, ctx.context, ctx.opts)

    assert_receive {:telemetry, [:fermix, :channel, :message], %{count: 1, duration_us: us},
                    %{channel: :mobile, direction: :inbound}}

    assert us >= 0
  end

  defp attach_message_telemetry(test_pid) do
    handler_id = "router-message-telemetry-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:fermix, :channel, :message],
        fn event, measurements, metadata, pid ->
          send(pid, {:telemetry, event, measurements, metadata})
        end,
        test_pid
      )

    handler_id
  end

  defp held_store do
    %{store_opts: [repo: start_mobile_repo(), agent_id: "agent-a", owner_id: "owner-a"]}
  end

  defp claim_held(%{store_opts: store_opts}, client_msg_id, epoch) do
    claim =
      store_opts ++
        [transport: "mobile", authenticated_device_id: "device-1", runner_epoch: epoch]

    Timeline.claim_client_request(
      "main",
      client_msg_id,
      "msg",
      held_event(client_msg_id).payload,
      claim
    )
  end

  defp held_event(client_msg_id) do
    decoded("msg", %{
      "client_msg_id" => client_msg_id,
      "profile_id" => "main",
      "text" => "held",
      "attach_ids" => []
    })
  end

  # The router's options over the real store and coordinator, the turn queue
  # and the settlement owner stood in for.
  defp held_router_opts(store_opts, coordinator, ctx, test_pid) do
    Keyword.merge(ctx.opts,
      store: Timeline,
      store_opts: store_opts,
      coordinator: RequestCoordinator,
      request_coordinator: coordinator,
      gateway: ForwardingGatewayStub,
      agent_server: test_pid
    )
  end

  # What an earlier boot of the phone's requests recorded.
  defp record_primary_epoch(%{store_opts: store_opts}, primary_epoch) do
    Timeline.record_boot_primary_epoch(primary_epoch, [transport: "mobile"] ++ store_opts)
  end

  # A coordinator for `epoch`, its home at `primary_epoch`, whose boot recovery
  # runs at once through the phone's router, every device it names still
  # paired.
  defp start_recovering_coordinator(%{store_opts: store_opts}, epoch, primary_epoch, id, ctx) do
    test_pid = self()

    recover = fn row, context, opts ->
      router = held_router_opts(store_opts, opts[:request_coordinator], ctx, test_pid)
      EventRouter.recover_request(row, context, Keyword.merge(router, opts))
    end

    start_supervised!(
      {RequestCoordinator,
       store: Timeline,
       store_opts: [transport: "mobile"] ++ store_opts,
       boot_epoch: epoch,
       name: nil,
       recover_request: recover,
       authorize_device: fn _store, "device-1" -> {:ok, %{device_id: "device-1"}} end,
       primary_epoch: fn -> primary_epoch end,
       recovery_launcher: fn task -> {:ok, spawn(fn -> task.() end)} end},
      id: id
    )
  end

  defp start_mobile_repo do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-mobile-router-#{unique}.db")
    repo = :"mobile_router_repo_#{unique}"

    {Repo, name: repo, enabled: true, database_path: db_path}
    |> Supervisor.child_spec(id: repo)
    |> start_supervised!()

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    repo
  end

  # Kill the fenced process and block until the coordinator has drained the
  # resulting `:DOWN`, so the durable assertion never races the fence.
  defp kill_and_settle(coordinator, pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    _epoch = RequestCoordinator.epoch(coordinator)
    :ok
  end

  defp crashing_event(client_id, attach_id) do
    decoded("msg", %{
      "client_msg_id" => client_id,
      "profile_id" => "main",
      "text" => "crash",
      "attach_ids" => [attach_id]
    })
  end

  defp gated_attachment do
    %{
      attach_id: "photo-1",
      ref: String.duplicate("a", 64),
      kind: "image",
      mime_type: "image/jpeg",
      size_bytes: 42
    }
  end

  # Every page the router answers is one the phone's codec encodes.
  defp backward_page(before_seq, limit, opts, ctx) do
    payload = %{"profile_id" => "main", "before_seq" => before_seq, "limit" => limit}
    assert :ok = EventRouter.route(decoded("history_pull", payload), ctx.context, opts)

    assert_received {:event, {:device, "device-1"}, %{"t" => "history_page"} = page}

    assert {:ok, _frames} =
             Protocol.encode_server_event("history_page", Map.delete(page, "t"), 1, <<>>, [])

    page
  end

  defp decoded(type, payload),
    do: %{type: type, payload: payload, seq: 2, version: 2, bytes: <<>>}
end
