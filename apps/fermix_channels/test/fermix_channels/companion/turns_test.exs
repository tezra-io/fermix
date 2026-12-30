defmodule FermixChannels.Companion.TurnsTest do
  # The shared request path end to end on both transports: the real Gateway,
  # `Companion.Turns` as its agent, the request coordinator and the timeline on
  # a throwaway repo. Only the queue is a stand-in, so a turn's outcome is
  # fired here the way the queue fires it. `Companion.Turns`, the companion
  # registry and the mobile trust store run under their application names, so
  # the tests run alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Channels.Mobile
  alias FermixChannels.Companion.ApprovalBackfill
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Connection
  alias FermixChannels.Companion.Fanout
  alias FermixChannels.Companion.Output
  alias FermixChannels.Companion.Requests
  alias FermixChannels.Companion.Supervisor, as: CompanionSupervisor
  alias FermixChannels.Companion.Turns
  alias FermixChannels.Gateway
  alias FermixChannels.Gateway.Commands.Sandbox
  alias FermixChannels.Gateway.Commands.Sandbox.Confirmations
  alias FermixChannels.Gateway.DraftStream
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.WorkRegistry
  alias FermixChannels.Harness.ContinuationDispatcher
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.EventRouter
  alias FermixChannels.Mobile.Management
  alias FermixChannels.Mobile.Protocol, as: MobileProtocol
  alias FermixChannels.Mobile.RequestCoordinator
  alias FermixChannels.Test.PhonesServed
  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Companion.Protocol, as: CompanionProtocol
  alias FermixCore.Companion.Timeline
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.Continuation, as: PhoneCallContinuation
  alias FermixCore.Realtime.CallRegistry
  alias FermixCore.Realtime.DeviceIdentity
  alias FermixCore.ReplyBlocks
  alias FermixCore.SkillCuration.Proposals
  alias FermixTestSupport.HealCards

  @repo :companion_turns_test_repo
  @work_registry :companion_turns_test_work

  # The timeline on this module's repo, the one store every writer here is
  # handed: the request path, `Companion.Turns` and both channel adapters.
  defmodule RepoTimeline do
    @opts [repo: :companion_turns_test_repo]

    def append(p, attrs, o), do: Timeline.append(p, attrs, o ++ @opts)

    def append_client_message(p, id, a, o),
      do: Timeline.append_client_message(p, id, a, o ++ @opts)

    def append_proactive(p, key, a, o), do: Timeline.append_proactive(p, key, a, o ++ @opts)
    def history_page(p, o), do: Timeline.history_page(p, o ++ @opts)

    def advance_push_cursor(p, seq, o),
      do: Timeline.advance_push_cursor(p, seq, o ++ @opts)

    def attach_link_preview(p, seq, preview, o),
      do: Timeline.attach_link_preview(p, seq, preview, o ++ @opts)

    def record_answered_approval(p, seq, answer, o),
      do: Timeline.record_answered_approval(p, seq, answer, o ++ @opts)

    def get_client_request(p, id, o), do: Timeline.get_client_request(p, id, o ++ @opts)
    def cancel_client_request(p, id, o), do: Timeline.cancel_client_request(p, id, o ++ @opts)
    def cancel_device_requests(device, o), do: Timeline.cancel_device_requests(device, o ++ @opts)
    def start_client_request(p, id, e, o), do: Timeline.start_client_request(p, id, e, o ++ @opts)

    def claim_client_request(p, id, type, payload, o),
      do: Timeline.claim_client_request(p, id, type, payload, o ++ @opts)

    def complete_client_request(p, id, n, f, o),
      do: Timeline.complete_client_request(p, id, n, f, o ++ @opts)

    def fail_client_request(p, id, n, f, o),
      do: Timeline.fail_client_request(p, id, n, f, o ++ @opts)

    def abandon_client_request(p, id, n, o),
      do: Timeline.abandon_client_request(p, id, n, o ++ @opts)

    def append_client_output(p, id, n, key, a, o),
      do: Timeline.append_client_output(p, id, n, key, a, o ++ @opts)

    def append_client_response(p, id, n, a, o),
      do: Timeline.append_client_response(p, id, n, a, o ++ @opts)

    def update_client_message(p, id, n, a, o),
      do: Timeline.update_client_message(p, id, n, a, o ++ @opts)
  end

  # The queue a turn is handed to: it reports each message and each stop.
  defmodule QueueSink do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_cast({:enqueue, message}, test_pid) do
      send(test_pid, {:enqueued, message})
      {:noreply, test_pid}
    end

    @impl true
    def handle_call({:stop_turn, key, message_id}, _from, test_pid) do
      send(test_pid, {:stop_turn, key, message_id})
      {:reply, {:ok, :dequeued}, test_pid}
    end
  end

  # Runs a message's slash command as the gateway's command path does: the
  # reply goes out through the channel's own delivery, and the context carries
  # the owner's authorization and the request's own hooks. Only /background's
  # seams are this test's, its work registry and a run the test releases, so no
  # model runs.
  defmodule CommandGateway do
    alias FermixChannels.Gateway.Authorization
    alias FermixChannels.Gateway.Commands
    alias FermixChannels.Gateway.Delivery
    alias FermixChannels.Gateway.ReplyContext

    def ingest([message], opts) do
      reply_fn = Delivery.build_deliver(ReplyContext.new(Keyword.fetch!(opts, :channel), message))

      context = %{
        authorization: %Authorization{role: :operator, trust: :operator},
        conversation_key: {message.channel, message.chat_id, :root},
        work_registry: :companion_turns_test_work,
        background_run: FermixChannels.Companion.TurnsTest.HeldBackgroundRun,
        defer_command_fn: Keyword.get(opts, :defer_command_fn),
        # As the gateway's command context carries it: an answer ends its card
        # on the apps through the request path's approval store.
        approval_resolution_fn: Keyword.get(opts, :approval_resolution_fn)
      }

      # The command runs in the test's own process, which may name the stores a
      # skill's or a job's answer goes to.
      context = Map.merge(context, Process.get(:command_context, %{}))
      Commands.dispatch(Commands.parse(message), reply_fn, context)
    end
  end

  # Another answer lands once this request has read its card as waiting, and
  # before its command runs: `:other_answer`, run here in the test's process.
  defmodule BeatenGateway do
    def ingest(messages, opts) do
      Process.get(:other_answer).()
      CommandGateway.ingest(messages, opts)
    end
  end

  # Takes the command and ends no card with it.
  defmodule NothingEndsGateway do
    def ingest(_messages, _opts), do: :ok
  end

  # The request path's store, too slow to keep a card within its call.
  defmodule SlowToKeepStore do
    defdelegate claim_client_request(p, id, type, payload, o), to: RepoTimeline
    defdelegate append_client_message(p, id, a, o), to: RepoTimeline
    defdelegate update_client_message(p, id, n, a, o), to: RepoTimeline
    defdelegate get_client_request(p, id, o), to: RepoTimeline
    defdelegate complete_client_request(p, id, n, f, o), to: RepoTimeline
    defdelegate fail_client_request(p, id, n, f, o), to: RepoTimeline

    def record_answered_approval(_p, _seq, _answer, _o),
      do: exit({:timeout, {GenServer, :call, [:memory_repo, :record, 5_000]}})
  end

  # A background run that tells the test it started, then answers what the
  # test releases it with.
  defmodule HeldBackgroundRun do
    def run(%{prompt: prompt}) do
      send(:companion_turns_test, {:background_running, prompt, self()})

      receive do
        {:release, result} -> result
      after
        5_000 -> {:error, :never_released}
      end
    end
  end

  # `Companion.Turns`' own store, whose settling writes exit as a Repo call
  # that timed out does; a request whose id starts `exit-` cannot even be read.
  defmodule ExitingStore do
    @timeout {:timeout, {GenServer, :call, [:memory_repo, :settle, 5_000]}}

    def get_client_request(_profile, "exit-" <> _id, _opts), do: exit(@timeout)

    def get_client_request(_profile, "defect-" <> _id, _opts),
      do: raise(ArgumentError, "a store-code defect")

    def get_client_request(p, id, o), do: RepoTimeline.get_client_request(p, id, o)

    def append_client_output(p, id, n, key, a, o),
      do: RepoTimeline.append_client_output(p, id, n, key, a, o)

    def complete_client_request(_p, _id, _n, _f, _o), do: exit(@timeout)
    def fail_client_request(_p, _id, _n, _f, _o), do: exit(@timeout)
    def cancel_device_requests(_device_id, _opts), do: exit(@timeout)
  end

  # The request path's store, whose completion of a request answered without a
  # turn fails by its id's prefix: `unsettled-` and `unfailable-` exit as a Repo
  # call that timed out does, `refused-` returns an error, and `defect-` raises,
  # as a bug in settle code would. `unfailable-` cannot be failed either, and
  # every failure write is reported to the test.
  defmodule UnsettlingStore do
    @timeout {:timeout, {GenServer, :call, [:memory_repo, :settle, 5_000]}}

    defdelegate claim_client_request(p, id, type, payload, o), to: RepoTimeline
    defdelegate append_client_message(p, id, a, o), to: RepoTimeline
    defdelegate update_client_message(p, id, n, a, o), to: RepoTimeline
    defdelegate get_client_request(p, id, o), to: RepoTimeline
    defdelegate history_page(p, o), to: RepoTimeline

    def complete_client_request(_p, "unsettled-" <> _id, _n, _f, _o), do: exit(@timeout)
    def complete_client_request(_p, "unfailable-" <> _id, _n, _f, _o), do: exit(@timeout)
    def complete_client_request(_p, "refused-" <> _id, _n, _f, _o), do: {:error, :disk_io}

    def complete_client_request(_p, "defect-" <> _id, _n, _f, _o),
      do: raise(ArgumentError, "a settle-code defect")

    def complete_client_request(p, id, n, f, o),
      do: RepoTimeline.complete_client_request(p, id, n, f, o)

    def fail_client_request(p, id, n, f, o) do
      send(:companion_turns_test, {:fail_write, id, n})
      if String.starts_with?(id, "unfailable-"), do: exit(@timeout)
      RepoTimeline.fail_client_request(p, id, n, f, o)
    end
  end

  # A queue busy in its stop: it reports the stop and never answers it, so
  # only its death ends the wait.
  defmodule StallingQueue do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_cast({:enqueue, message}, test_pid) do
      send(test_pid, {:enqueued, message})
      {:noreply, test_pid}
    end

    @impl true
    def handle_call({:stop_turn, _key, message_id}, _from, test_pid) do
      send(test_pid, {:stop_waiting, message_id, self()})
      {:noreply, test_pid}
    end
  end

  @app_env ~w(companion_store mobile_store mobile_event_sink mobile_push mobile_push_launcher
              link_preview_launcher link_preview_resolver companion_approvals mobile_approval_push)a

  setup do
    test_pid = self()
    previous = Map.new(@app_env, &{&1, Application.fetch_env(:fermix_channels, &1)})
    Application.put_env(:fermix_channels, :companion_store, RepoTimeline)
    Application.put_env(:fermix_channels, :mobile_store, RepoTimeline)

    Application.put_env(:fermix_channels, :mobile_event_sink, fn profile, event ->
      send(test_pid, {:mobile_event, profile, event})
      :ok
    end)

    Application.put_env(:fermix_channels, :mobile_push, fn profile, seq, _preview ->
      send(test_pid, {:push, profile, seq})
      {:ok, %{status: :sent, sent: 1}}
    end)

    Application.put_env(:fermix_channels, :mobile_push_launcher, fn task -> task.() end)
    Application.put_env(:fermix_channels, :link_preview_launcher, fn _task -> :ok end)

    Application.put_env(:fermix_channels, :mobile_approval_push, fn profile, _id, _ttl_s ->
      send(test_pid, {:approval_push, profile})
      {:ok, %{status: :sent, sent: 1}}
    end)

    approvals =
      start_supervised!({Approvals, name: nil, schedule: fn _message, _delay -> make_ref() end})

    Application.put_env(:fermix_channels, :companion_approvals, approvals)
    on_exit(fn -> Enum.each(previous, &restore_env/1) end)

    dir = FermixTestSupport.SafeRm.make_tmp_dir!("companion-turns")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)

    start_supervised!(
      {Repo, name: @repo, enabled: true, database_path: Path.join(dir, "memory.db")}
    )

    # The place records a turn's replies are drawn with, held for this test.
    reply_blocks = start_supervised!({ReplyBlocks, name: nil})
    start_supervised!({Turns, reply_blocks: reply_blocks})
    {:ok, _owner} = Registry.register(Companion.registry(), "main", nil)
    queue = start_supervised!({QueueSink, test_pid})

    coordinator =
      start_supervised!(
        {RequestCoordinator,
         name: nil, store: RepoTimeline, boot_epoch: "boot-#{unique()}", recover?: false}
      )

    %{
      queue: queue,
      coordinator: coordinator,
      device_id: pair_device!(),
      approvals: approvals,
      reply_blocks: reply_blocks
    }
  end

  # M72: a companion turn's reply is drawn with the places its run's searches
  # found that the text links. The tool keeps them under its context's key,
  # which `TurnRunner` derives from the message the queue was handed
  # (`ConversationKey.from/1`, held to the tool context in its own tests); here
  # the test keeps them there in the tool's stead.
  describe "a reply drawn with the places it links (M72)" do
    test "a Mac turn that searched ends with text_done carrying them, stored and paged", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "somewhere quiet for coffee?")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}

      conversation = ConversationKey.from(turn)
      assert conversation == Companion.chat_conversation_key()
      :ok = ReplyBlocks.put_places(ctx.reply_blocks, conversation, [place(1), place(2), place(3)])

      reply =
        "Two quiet ones: [Cafe 2](https://cafe2.example/) has long tables, and " <>
          "[Cafe 1](https://cafe1.example/) opens early."

      assert :ok = turn.reply_fn.({:text, reply})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event,
                      %{"t" => "text_done", "server_seq" => seq, "blocks" => blocks} = done}

      assert done["text"] == reply
      assert [%{"type" => "places", "places" => places}] = blocks
      assert Enum.map(places, & &1["name"]) == ["Cafe 2", "Cafe 1"]
      assert {:ok, _line} = CompanionProtocol.encode_server_event("text_done", done)

      # The phones hear the reply as its row, the whole history message.
      assert_receive {:mobile_event, "main",
                      %{"t" => "row", "server_seq" => ^seq, "blocks" => ^blocks}}

      # The row holds them, and a history pull returns them.
      assert {:ok, %{messages: [%{blocks: ^blocks}]}} =
               RepoTimeline.history_page("main", after_seq: seq - 1, limit: 1)

      assert :ok =
               Requests.history(
                 %{"profile_id" => "main", "after_seq" => seq - 1, "limit" => 1},
                 companion_transport(),
                 request_opts(ctx)
               )

      assert_receive {:reply, _target, %{"t" => "history_page", "messages" => [message]}}
      assert %{"server_seq" => ^seq, "blocks" => ^blocks} = message

      # The turn took the records: the next reply finds none.
      assert ReplyBlocks.take(ctx.reply_blocks, conversation) == []
    end

    test "a reply that links no place it found carries no blocks key", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "what is a flat white?")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      :ok = ReplyBlocks.put_places(ctx.reply_blocks, ConversationKey.from(turn), [place(1)])

      reply = "A flat white is espresso with steamed milk; see https://coffee.example/guide."
      assert :ok = turn.reply_fn.({:text, reply})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event, %{"t" => "text_done", "server_seq" => seq} = done}
      refute Map.has_key?(done, "blocks")
      assert_receive {:mobile_event, "main", %{"t" => "row", "server_seq" => ^seq} = row}
      refute Map.has_key?(row, "blocks")

      assert {:ok, %{messages: [%{blocks: []}]}} =
               RepoTimeline.history_page("main", after_seq: seq - 1, limit: 1)
    end

    # With no phone paired: the links are the timeline's, previewed on every
    # reply, less the pages its places' cards already stand for.
    test "a Mac reply's other links are previewed on its row, never its places' pages", ctx do
      test_pid = self()
      Application.put_env(:fermix_channels, :link_preview_launcher, &Task.start/1)

      Application.put_env(:fermix_channels, :link_preview_resolver, fn links,
                                                                       _thumb,
                                                                       on_preview ->
        send(test_pid, {:previewing, links})
        guide = "https://guide.example/soho"
        on_preview.(%{link: guide, url: guide <> "/", site: "Guide", title: "SoHo on foot"})
        {:ok, []}
      end)

      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "coffee and a walk?")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      :ok = ReplyBlocks.put_places(ctx.reply_blocks, ConversationKey.from(turn), [place(1)])

      reply =
        "[Cafe 1](https://cafe1.example/) has its [menu](https://cafe1.example/menu) online, " <>
          "and the [guide](https://guide.example/soho) has a walk from there."

      assert :ok = turn.reply_fn.({:text, reply})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event, %{"t" => "text_done", "server_seq" => seq}}
      assert_receive {:previewing, ["https://cafe1.example/menu", "https://guide.example/soho"]}
      assert_receive {:companion_event, %{"t" => "row_updated", "server_seq" => ^seq}}

      assert {:ok, %{messages: [%{link_previews: [preview]}]}} =
               RepoTimeline.history_page("main", after_seq: seq - 1, limit: 1)

      assert preview["link"] == "https://guide.example/soho"
      assert preview["url"] == "https://guide.example/soho/"
    end
  end

  # A companion turn takes its records once for every reply it holds (M72
  # §8.4). The answers it offered and the drafts it sealed are its last
  # reply's alone, the one that ends with the question and the drafts' words;
  # an earlier reply keeps the places it links, as before.
  describe "a turn that holds several replies" do
    test "a Mac turn's answers and sealed drafts go under its last reply alone", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "draft a mail to Anna, then ask")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      last = stage_last_reply_records(ctx, ConversationKey.from(turn))

      log =
        capture_log(fn ->
          assert :ok = turn.reply_fn.({:text, interim_reply()})
          assert :ok = turn.reply_fn.({:text, last})
          turn.turn_result_fn.({:completed})

          assert_receive {:companion_event,
                          %{"t" => "text_done", "text" => "Drafting" <> _} = one}

          assert_receive {:companion_event, %{"t" => "text_done", "text" => ^last} = two}
          send(self(), {:replies, one, two})
        end)

      assert_received {:replies, interim, final}
      assert_last_reply_alone(log, interim, final)
    end

    test "a report's answers and sealed drafts go under its last reply alone", ctx do
      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, turn}
      last = stage_last_reply_records(ctx, ConversationKey.from(turn))

      log =
        capture_log(fn ->
          assert :ok = turn.reply_fn.({:text, interim_reply()})
          assert :ok = turn.reply_fn.({:text, last})
          turn.turn_result_fn.({:completed})

          assert_receive {:companion_event, %{"t" => "row", "text" => "Drafting" <> _} = one}
          assert_receive {:companion_event, %{"t" => "row", "text" => ^last} = two}
          send(self(), {:replies, one, two})
        end)

      assert_received {:replies, interim, final}
      assert_last_reply_alone(log, interim, final)
    end
  end

  # A reply that finishes while a client watches says when it was written, the
  # time its row stores, as a history page gives it for that seq: the client
  # shows it without reading history again.
  describe "a reply's time (text_done.ts)" do
    test "each reply of a Mac turn carries its own row's time, as history gives it", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "two things, please")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}

      assert :ok = turn.reply_fn.({:text, "The first thing."})
      assert :ok = turn.reply_fn.({:text, "The second thing."})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event,
                      %{"t" => "text_done", "server_seq" => first, "ts" => first_ts} = done}

      assert {:ok, _line} = CompanionProtocol.encode_server_event("text_done", done)

      assert_receive {:companion_event,
                      %{"t" => "text_done", "server_seq" => second, "ts" => second_ts}}

      assert second == first + 1

      assert :ok =
               Requests.history(
                 %{"profile_id" => "main", "after_seq" => first - 1, "limit" => 2},
                 companion_transport(),
                 request_opts(ctx)
               )

      assert_receive {:reply, _target, %{"t" => "history_page", "messages" => messages}}
      assert [%{"server_seq" => ^first}, %{"server_seq" => ^second}] = messages
      assert Enum.map(messages, & &1["ts"]) == [first_ts, second_ts]

      # The time its row stores, never a clock read when the event was built.
      assert {:ok, %{messages: rows}} =
               RepoTimeline.history_page("main", after_seq: first - 1, limit: 2)

      assert Enum.map(rows, &DateTime.to_iso8601(&1.created_at)) == [first_ts, second_ts]
    end

    test "a phone turn's reply carries its row's time too", ctx do
      id = unique()
      command = decoded("command", command_payload(id, "model", "fast"))

      assert :ok = EventRouter.route(command, mobile_context(ctx), request_opts(ctx))
      assert_receive {:enqueued, turn}

      assert :ok = turn.reply_fn.({:text, "switched"})
      turn.turn_result_fn.({:completed})

      assert {:ok, %{status: "completed", result_server_seq: seq}} = request(id)

      assert_receive {:mobile_event, "main",
                      %{"t" => "text_done", "server_seq" => ^seq, "ts" => ts} = done}

      assert {:ok, _frame} =
               MobileProtocol.encode_server_event("text_done", Map.delete(done, "t"), 1, <<>>, [])

      assert {:ok, %{messages: [row]}} =
               RepoTimeline.history_page("main", after_seq: seq - 1, limit: 1)

      assert DateTime.to_iso8601(row.created_at) == ts
    end
  end

  describe "a command that becomes a turn (STB-3)" do
    test "on the Mac, /ultra is answered and settled by its turn", ctx do
      id = unique()
      command = %{type: "command", payload: command_payload(id, "ultra", "think it through")}

      assert :ok = Requests.request(command, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      assert {:ok, %{status: "running"}} = request(id)

      assert :ok = turn.reply_fn.({:text, "the thorough answer"})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event, %{"t" => "text_done", "text" => "the thorough answer"}}
      assert {:ok, %{status: "completed", result_server_seq: seq}} = request(id)
      assert is_integer(seq)

      # The phones never saw the Mac's turn start, so its reply reaches them as a
      # row, carrying what a phone renders a row it did not write with (R1-6).
      assert_receive {:mobile_event, "main",
                      %{
                        "t" => "row",
                        "server_seq" => ^seq,
                        "text" => "the thorough answer",
                        "kind" => "text",
                        "media_refs" => [],
                        "in_reply_to" => ^id,
                        "metadata" => %{"turn_id" => "turn-" <> ^id}
                      }}
    end

    test "on the phone, an unregistered command is answered and settled by its turn", ctx do
      # A phone's request arrives only while phones are served, and its reply
      # is pushed by the same decision (`Mobile.push_row/3`).
      :ok = PhonesServed.start!(:phone_tree)
      id = unique()
      command = decoded("command", command_payload(id, "model", "fast"))

      assert :ok = EventRouter.route(command, mobile_context(ctx), request_opts(ctx))
      assert_receive {:enqueued, %{content: "/model fast"} = turn}
      assert {:ok, %{status: "running"}} = request(id)

      assert :ok = turn.reply_fn.({:text, "switched"})
      turn.turn_result_fn.({:completed})

      assert {:ok, %{status: "completed", result_server_seq: seq}} = request(id)
      assert_receive {:mobile_event, "main", %{"t" => "text_done", "server_seq" => ^seq}}

      # The bubble is sealed; the turn ends after it, on the phones alone
      # (mobile protocol 2), or the phone would hold every later message.
      turn_id = "turn-" <> id
      assert_receive {:mobile_event, "main", %{"t" => "turn_done", "turn_id" => ^turn_id}}
      refute_received {:companion_event, %{"t" => "turn_done"}}
      assert_receive {:push, "main", ^seq}
    end
  end

  describe "a request the gateway answers without a turn (STB-4)" do
    test "a slash command typed as text is completed at once on the Mac", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "/help")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      drain(ctx)
      refute_received {:enqueued, _turn}
      assert {:ok, %{status: "completed", result_server_seq: seq}} = request(id)
      assert is_integer(seq)

      # Its answer reaches both transports as a row.
      assert_receive {:companion_event, %{"t" => "row", "server_seq" => ^seq}}
      assert_receive {:mobile_event, "main", %{"t" => "row", "server_seq" => ^seq}}
    end

    # A command's answer is written while a phone turn of the shared chat may
    # still run: whatever it takes, that turn's loose drafts stay for its seal.
    test "a slash command answered on the Mac leaves a running turn's drafts to its seal", ctx do
      chat = Companion.chat_conversation_key()

      draft = %{
        "draft_id" => "dr_0a1b2c3d4e",
        "from" => %{"plugin" => "gmail", "name" => "Gmail"},
        "to" => ["anna@example.com"],
        "subject" => "Lunch",
        "body" => "Hi,\nLunch?",
        "text" => "Email draft from Gmail, not sent\n\n- To: anna@example.com\n- Subject: Lunch"
      }

      {:ok, [_]} = ReplyBlocks.put_draft(ctx.reply_blocks, chat, draft)
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "/help")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      drain(ctx)
      assert {:ok, %{status: "completed", result_server_seq: seq}} = request(id)
      assert_receive {:companion_event, %{"t" => "row", "server_seq" => ^seq}}
      assert ReplyBlocks.seal_drafts(ctx.reply_blocks, chat) == [draft]
    end

    test "a slash command typed as text and an empty message are completed on the phone", ctx do
      for {id, text} <- [{unique(), "/help"}, {unique(), ""}] do
        assert :ok =
                 EventRouter.route(
                   decoded("msg", msg_payload(id, text)),
                   mobile_context(ctx),
                   request_opts(ctx)
                 )

        drain(ctx)
        refute_received {:enqueued, _turn}
        assert {:ok, %{status: "completed"}} = request(id)

        # The `accepted` opened a turn on the phone that no turn ends.
        turn_id = "turn-" <> id
        assert_receive {:mobile_event, "main", %{"t" => "turn_done", "turn_id" => ^turn_id}}
        refute_received {:companion_event, %{"t" => "turn_done"}}
      end
    end
  end

  test "a dead queue fails its phone turns once, never releasing them to run again (STB-7)",
       ctx do
    id = unique()
    msg = decoded("msg", msg_payload(id, "a long question"))

    assert :ok = EventRouter.route(msg, mobile_context(ctx), request_opts(ctx))
    assert_receive {:enqueued, _turn}

    ref = Process.monitor(ctx.queue)
    Process.exit(ctx.queue, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}

    assert_receive {:mobile_event, "main", %{"t" => "turn_error", "code" => "interrupted"}}
    refute_received {:companion_event, %{"t" => "turn_error"}}
    _epoch = RequestCoordinator.epoch(ctx.coordinator)
    assert {:ok, %{status: "failed"}} = request(id)
  end

  # The phone's turns run in the chat's lane (M56 D9), so its stop names that
  # lane and its own turn's message id, which no other turn there shares.
  test "the phone cancels one request's turn in the queue (STB-10)", ctx do
    id = unique()
    msg = decoded("msg", msg_payload(id, "stop me"))
    assert :ok = EventRouter.route(msg, mobile_context(ctx), request_opts(ctx))
    assert_receive {:enqueued, _turn}

    cancel = decoded("cancel", %{"profile_id" => "main", "client_msg_id" => id})
    assert :ok = EventRouter.route(cancel, mobile_context(ctx), request_opts(ctx))
    assert_receive {:stop_turn, {"companion", "main", :root}, ^id}
  end

  describe "a revoked device (SEC-3)" do
    test "its handed-off turn is stopped and its later work never runs", ctx do
      registry =
        start_supervised!({DeviceRegistry, name: :"sec3_registry_#{unique()}"})

      running = unique()

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(running, "go")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      assert_receive {:enqueued, _turn}

      waiting = unique()

      claim = [
        transport: "mobile",
        authenticated_device_id: ctx.device_id,
        runner_epoch: "boot-a"
      ]

      assert {:ok, {:claimed, _request}} =
               RepoTimeline.claim_client_request(
                 "main",
                 waiting,
                 "msg",
                 msg_payload(waiting, "later"),
                 claim
               )

      assert :ok = DeviceRegistry.revoke(registry, ctx.device_id)
      assert_receive {:stop_turn, {"companion", "main", :root}, ^running}
      assert {:ok, %{cancelled_at: %DateTime{}}} = request(waiting)

      late = unique()

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(late, "still here")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      drain(ctx)
      refute_received {:enqueued, _turn}
    end

    # With the phone channel off its trust store is a file, and a revocation
    # from it stops the device's work by the same revocation (R4-1).
    test "revoked with the phone channel off, its work is stopped the same way" do
      device_id = new_device_id()
      root = FermixTestSupport.SafeRm.make_tmp_dir!("turns-offline-devices")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)
      {:ok, _device} = DeviceStore.add(device_attrs(device_id), root: root)

      waiting = unique()
      claim = [transport: "mobile", authenticated_device_id: device_id, runner_epoch: "boot-a"]

      assert {:ok, {:claimed, _request}} =
               RepoTimeline.claim_client_request(
                 "main",
                 waiting,
                 "msg",
                 msg_payload(waiting, "later"),
                 claim
               )

      assert {:ok, %{device_id: ^device_id}} =
               Management.devices_revoke(device_id, root: root, whereis: fn _name -> nil end)

      _state = :sys.get_state(Turns)
      assert {:ok, %{cancelled_at: %DateTime{}}} = request(waiting)
    end
  end

  # A grant is confirmed only on the transport that raised it, and resumes its
  # request on that request's own channel, through this agent: another
  # channel's resume is queued as that channel's turn, and never tracked here.
  test "another channel's resumed request goes to the queue untracked", ctx do
    test_pid = self()
    resume = %{id: "grant-resume-1", channel: "telegram", chat_id: "chat-1", content: "go on"}
    assert :ok = Turns.handle_message(resume, ctx.queue)
    assert_receive {:enqueued, %{id: "grant-resume-1"}}

    settlement = %{
      settle: fn ->
        send(test_pid, :settled_here)
        :ok
      end,
      fail: fn cause -> send(test_pid, {:failed_here, cause}) end,
      report: fn cause -> send(test_pid, {:reported_here, cause}) end
    }

    :ok = Turns.settle_unless_handed_off(Turns, "chat-1", "grant-resume-1", 1, settlement)
    assert_receive :settled_here
    _state = :sys.get_state(Turns)
    refute_received {:failed_here, _cause}
    refute_received {:reported_here, _cause}
  end

  # A finished phone call's or coding run's report re-enters the chat as a
  # turn Fermix starts itself. The continuation dispatcher hands it to this
  # agent, as the chat's own transport hands its turns, but no client started
  # it, so none is shown a turn: its reply arrives as a row when it completes.
  describe "a report Fermix starts in the chat" do
    test "is shown as no turn, and its reply arrives as a row once it completes", ctx do
      # Phones are served: their channel is on and the subtree's name is registered.
      :ok = PhonesServed.start!(:phone_tree)

      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, turn}
      assert turn.channel == "companion"
      assert turn.metadata.phone_call_result == "pc_1"

      turn.stream_spec.callback.({:session_started, "session-1"})
      turn.stream_spec.callback.({:text_delta, "The dentist"})
      turn.stream_spec.callback.({:reasoning_done, "Reading the call's report."})
      assert :ok = turn.activity_callback.({:tool_start, "web_search"})

      # The reply is held for the turn's outcome, as a typed message's is.
      assert :ok = turn.reply_fn.({:text, "The dentist confirmed Tuesday at three."})
      drain(ctx)
      refute_received {:companion_event, _nothing_yet}
      refute_received {:companion_stream, _turn, _update}
      assert {:ok, %{messages: []}} = RepoTimeline.history_page("main", limit: 10)

      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event,
                      %{"t" => "row", "role" => "assistant", "server_seq" => seq} = row}

      assert row["text"] == "The dentist confirmed Tuesday at three."
      assert row["metadata"]["turn_id"] == Turns.turn_id(turn)
      assert {:ok, _line} = CompanionProtocol.encode_server_event("row", row)

      # It answers no request, so it is a delivery: a phone hears its row, and
      # one that is away is pushed for it, as for a job's message.
      assert_receive {:mobile_event, "main", %{"t" => "row", "server_seq" => ^seq} = phone_row}
      refute Map.has_key?(phone_row, "in_reply_to")
      assert_receive {:push, "main", ^seq}

      # Nothing ends on the wire: no client was shown a turn.
      drain(ctx)
      refute_received {:companion_event, _turn_event}
      assert {:ok, %{messages: [_only]}} = RepoTimeline.history_page("main", limit: 10)
    end

    # A report must not be lost in silence: the call it is about may have
    # agreed something. No client was shown a turn, so none is told it failed,
    # and one row says the report could not be written, in a failed run's own
    # sentence for the reason.
    test "one that fails leaves a row that says it could not be written", ctx do
      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, turn}

      assert :ok = turn.reply_fn.({:text, "A reply the turn never committed."})
      turn.turn_result_fn.({:failed, :provider_down})

      assert_receive {:companion_event, %{"t" => "row", "role" => "assistant", "text" => said}}
      assert said =~ "I had a report for you here and could not write it."
      assert said =~ TurnRunner.error_reply(:provider_down, surface: :job)
      refute said =~ "never committed"

      drain(ctx)
      refute_received {:companion_event, _turn_event}
      assert {:ok, %{messages: [_only]}} = RepoTimeline.history_page("main", limit: 10)
    end

    test "one that is stopped writes nothing and tells no client", ctx do
      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, turn}

      assert :ok = turn.reply_fn.({:text, "A reply the turn never committed."})
      turn.turn_result_fn.({:cancelled})
      drain(ctx)

      refute_received {:companion_event, _any}
      refute_received {:mobile_event, "main", _any}
      assert {:ok, %{messages: []}} = RepoTimeline.history_page("main", limit: 10)
    end

    test "one whose queue dies under it leaves the same row, once", ctx do
      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, turn}

      ref = Process.monitor(ctx.queue)
      Process.exit(ctx.queue, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, :killed}

      assert_receive {:companion_event, %{"t" => "row", "text" => said}}
      assert said =~ "I had a report for you here and could not write it."

      # Its outcome, behind the queue's death, finds the turn ended.
      turn.turn_result_fn.({:completed})
      _turns = :sys.get_state(Turns)
      refute_received {:companion_event, _second}
      assert {:ok, %{messages: [_only]}} = RepoTimeline.history_page("main", limit: 10)
    end

    # A preview is a fetch of an address the called person could have
    # dictated, so a call's report asks for none (M94 D23); a coding run's does.
    test "a phone call's report previews no link, a coding run's does", ctx do
      test_pid = self()

      Application.put_env(:fermix_channels, :link_preview_launcher, fn _task ->
        send(test_pid, :preview_asked)
        :ok
      end)

      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, call}
      assert :ok = call.reply_fn.({:text, "They said to see https://clinic.example/forms."})
      call.turn_result_fn.({:completed})
      assert_receive {:companion_event, %{"t" => "row"}}
      drain(ctx)
      refute_received :preview_asked

      assert :ok = ContinuationDispatcher.dispatch(run_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, run}
      assert :ok = run.reply_fn.({:text, "Opened https://code.example/pull/7."})
      run.turn_result_fn.({:completed})
      assert_receive {:companion_event, %{"t" => "row"}}
      assert_receive :preview_asked
    end
  end

  describe "a command that replies after ingest returns (R2-1)" do
    setup do
      FermixTestSupport.NamedTest.register!(:companion_turns_test)
      work = start_supervised!({Task.Supervisor, []}, id: :background_work)
      start_supervised!({WorkRegistry, name: @work_registry, work_supervisor: work})
      :ok
    end

    test "on the Mac, a /bg typed as a message posts its result, and settles only then", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "/bg reply with the word pong")}

      assert :ok =
               Requests.request(msg, companion_transport(settled_to: self()), command_opts(ctx))

      assert_receive {:companion_event, %{"t" => "row", "text" => "Started background work" <> _}}
      assert_receive {:background_running, "reply with the word pong", run}
      assert {:ok, %{status: "running"}} = request(id)

      send(run, {:release, {:ok, "pong"}})

      assert_receive {:companion_event,
                      %{"t" => "row", "server_seq" => seq, "text" => "Background work " <> done}}

      assert done =~ "pong"
      assert_receive {:settled, ^id, "completed"}
      assert {:ok, %{status: "completed", result_server_seq: ^seq}} = request(id)
    end

    # M72: a background run's result is written outside any queue turn, and is
    # drawn with the places its searches found that it links, as a reply is.
    test "on the Mac, a /bg result that links a place it found carries the place", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "/bg find a quiet cafe")}
      chat = Companion.chat_conversation_key()

      assert :ok =
               Requests.request(msg, companion_transport(settled_to: self()), command_opts(ctx))

      assert_receive {:companion_event, %{"t" => "row", "text" => "Started background work" <> _}}
      assert_receive {:background_running, "find a quiet cafe", run}

      :ok = ReplyBlocks.put_places(ctx.reply_blocks, chat, [place(1), place(2)])
      send(run, {:release, {:ok, "Try [Cafe 2](https://cafe2.example/) before ten."}})

      assert_receive {:companion_event,
                      %{"t" => "row", "server_seq" => seq, "text" => "Background work " <> _} =
                        row}

      assert [%{"type" => "places", "places" => [%{"name" => "Cafe 2"}]}] = row["blocks"]
      assert {:ok, _line} = CompanionProtocol.encode_server_event("row", Map.delete(row, "t"))
      assert_receive {:settled, ^id, "completed"}

      assert {:ok, %{messages: [%{blocks: [_block]}]}} =
               RepoTimeline.history_page("main", after_seq: seq - 1, limit: 1)
    end

    test "on the phone, a /bg typed as a message posts its result, and settles only then", ctx do
      # A phone's request arrives only while phones are served, and its reply
      # is pushed by the same decision (`Mobile.push_row/3`).
      :ok = PhonesServed.start!(:phone_tree)
      id = unique()
      msg = decoded("msg", msg_payload(id, "/bg reply with the word pong"))

      assert :ok = EventRouter.route(msg, mobile_context(ctx), command_opts(ctx))

      assert_receive {:mobile_event, "main",
                      %{"t" => "text_done", "text" => "Started background work" <> _}}

      assert_receive {:background_running, "reply with the word pong", run}
      assert {:ok, %{status: "running"}} = request(id)

      send(run, {:release, {:ok, "pong"}})

      assert_receive {:mobile_event, "main",
                      %{
                        "t" => "text_done",
                        "server_seq" => seq,
                        "text" => "Background work " <> _
                      }}

      # The request settles once the result is written, its turn ends on the
      # phones, and its push follows.
      turn_id = "turn-" <> id
      assert_receive {:mobile_event, "main", %{"t" => "turn_done", "turn_id" => ^turn_id}}
      assert_receive {:push, "main", ^seq}
      assert {:ok, %{status: "completed", result_server_seq: ^seq}} = request(id)
    end
  end

  # Turns is the settlement fence of both transports: nothing a store or the
  # queue does may crash it, or every fenced request is released to run again
  # and every tracked turn loses its ending (R1-3).
  describe "a Turns that cannot crash" do
    test "a cancel that reaches a dead queue ahead of its DOWN ends the turn once", ctx do
      id = unique()

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(id, "a long question")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      assert_receive {:enqueued, _turn}
      turns = Process.whereis(Turns)

      # The device's revocation is in Turns' mailbox before the queue dies, so
      # its stop reaches the dead queue ahead of the queue's DOWN.
      :ok = :sys.suspend(turns)
      :ok = Turns.revoke_device(turns, ctx.device_id)
      ref = Process.monitor(ctx.queue)
      Process.exit(ctx.queue, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, :killed}

      log =
        capture_log(fn ->
          :ok = :sys.resume(turns)

          assert_receive {:mobile_event, "main", %{"t" => "turn_error", "code" => "interrupted"}},
                         1_000

          _state = :sys.get_state(turns)
        end)

      assert log =~ "could not stop"
      assert Process.whereis(Turns) == turns
      refute_received {:mobile_event, "main", %{"t" => "turn_error"}}
      assert {:ok, %{status: "failed"}} = request(id)
    end

    # The stop waits for the queue however busy it is, so the one other way
    # that wait ends is the queue dying in it (R3-2): that queue took the turn
    # with it, and its :DOWN ends the turn.
    test "a queue that dies in its stop leaves the :DOWN to end the turn once", ctx do
      queue = start_supervised!({StallingQueue, self()}, id: :stalling_queue)
      opts = Keyword.put(request_opts(ctx), :agent_server, queue)
      id = unique()

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(id, "a long question")),
                 mobile_context(ctx),
                 opts
               )

      assert_receive {:enqueued, %{id: ^id}}
      turns = Process.whereis(Turns)
      cancel = Task.async(fn -> Turns.cancel(Turns, "main", id) end)
      assert_receive {:stop_waiting, ^id, ^queue}

      log =
        capture_log(fn ->
          Process.exit(queue, :kill)
          assert :ok = Task.await(cancel)

          assert_receive {:mobile_event, "main",
                          %{"t" => "turn_error", "turn_id" => "turn-" <> ^id, "code" => code}}

          assert code == "interrupted"
          _state = :sys.get_state(turns)
        end)

      assert log =~ "the queue that held it is gone"
      assert Process.whereis(Turns) == turns
      refute_received {:mobile_event, "main", %{"t" => "turn_error"}}
      assert {:ok, %{status: "failed"}} = request(id)
    end

    test "a store call that exits is logged, and every turn still ends once", ctx do
      stop_supervised!(Turns)
      turns = start_supervised!({Turns, store: ExitingStore})
      mac = unique()
      phone = unique()
      unread = "exit-" <> unique()

      assert :ok =
               Requests.request(
                 %{type: "msg", payload: msg_payload(mac, "hi from the Mac")},
                 companion_transport(),
                 request_opts(ctx)
               )

      assert_receive {:enqueued, %{id: ^mac} = mac_turn}

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(phone, "hi from the phone")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      assert_receive {:enqueued, %{id: ^phone} = phone_turn}

      log =
        capture_log(fn ->
          assert :ok = mac_turn.turn_result_fn.({:failed, :provider_down})
          assert :ok = phone_turn.turn_result_fn.({:completed})

          # A hand-off whose cancel mark cannot be read never reaches the queue.
          assert :ok =
                   EventRouter.route(
                     decoded("msg", msg_payload(unread, "unreadable")),
                     mobile_context(ctx),
                     request_opts(ctx)
                   )

          assert_receive {:mobile_event, "main",
                          %{"t" => "turn_error", "turn_id" => "turn-" <> ^unread}}
        end)

      assert log =~ "exited"
      assert_receive {:companion_event, %{"t" => "turn_error", "turn_id" => "turn-" <> ^mac}}
      refute_received {:enqueued, %{id: ^unread}}
      assert Process.whereis(Turns) == turns

      # A late outcome finds each turn ended, and no request was released to
      # run again: each is still this boot's, fenced on the live Turns.
      assert :ok = mac_turn.turn_result_fn.({:completed})
      refute_received {:companion_event, %{"t" => "text_done"}}
      _epoch = RequestCoordinator.epoch(ctx.coordinator)
      assert {:ok, %{status: "running"}} = request(mac)
      assert {:ok, %{status: "running"}} = request(phone)
    end
  end

  # A device's revocation reaches the store from Turns, where an exit is the
  # revocation's logged failure, never from the device registry, whose crash
  # would restart every phone's socket with it (R4-1).
  test "a revocation whose store exits is logged, and crashes neither the registry nor Turns",
       ctx do
    stop_supervised!(Turns)
    turns = start_supervised!({Turns, store: ExitingStore})

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: :"r41_registry_#{unique()}", delete_device: fn _store, _id -> :ok end}
      )

    log =
      capture_log(fn ->
        assert :ok = DeviceRegistry.revoke(registry, ctx.device_id)
        _state = :sys.get_state(turns)
      end)

    assert log =~ "companion device revocation for #{ctx.device_id} failed: ** (exit)"
    assert log =~ "mobile device #{ctx.device_id} was revoked but its requests were not stopped"
    assert Process.whereis(Turns) == turns
    assert DeviceRegistry.list(registry) == []
  end

  # Turns survives a store that fails, by an error or an exit, but a raise in
  # its own store calls is a defect, not a store failure: it is not caught as
  # one, and crashes Turns to its supervisor, where it shows (R3-4).
  test "a raise in one of its store calls is a defect it does not catch", ctx do
    stop_supervised!(Turns)
    turns = start_supervised!({Turns, store: ExitingStore})
    ref = Process.monitor(turns)
    id = "defect-" <> unique()

    capture_log(fn ->
      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(id, "hello")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      assert_receive {:DOWN, ^ref, :process, ^turns,
                      {%ArgumentError{message: "a store-code defect"}, _stack}}
    end)

    refute_received {:enqueued, %{id: ^id}}
    refute_received {:mobile_event, "main", %{"t" => "turn_error"}}
  end

  # Its worker has returned, so Turns is the only one left to end a request
  # answered without a turn: left running, the next boot would run its command
  # again (R3-4).
  describe "an inline settlement that fails" do
    setup do
      FermixTestSupport.NamedTest.register!(:companion_turns_test)
      :ok
    end

    test "fails its request once for its attempt, and tells its client, on either wire", ctx do
      opts = Keyword.put(request_opts(ctx), :store, UnsettlingStore)
      mac = "unsettled-" <> unique()
      phone = "refused-" <> unique()

      log =
        capture_log(fn ->
          assert :ok =
                   Requests.request(
                     %{type: "msg", payload: msg_payload(mac, "/help")},
                     companion_transport(),
                     opts
                   )

          assert :ok =
                   EventRouter.route(
                     decoded("msg", msg_payload(phone, "/help")),
                     mobile_context(ctx),
                     opts
                   )

          drain(ctx)
        end)

      assert log =~ "exited"
      assert log =~ ":disk_io"

      for id <- [mac, phone] do
        assert_received {:fail_write, ^id, 1}
        refute_received {:fail_write, ^id, _attempt}
        assert {:ok, %{status: "failed"}} = request(id)
      end

      # Each client is told in its own wire's error: the Mac through its
      # connection's own builder, the phone as its socket builds one (R4-2).
      assert_received {:companion_request_failed, ^mac, {:request_failed, _cause}}

      phone_client = {:device, ctx.device_id}

      assert_received {:reply, ^phone_client,
                       %{"t" => "error", "code" => "request_failed", "client_msg_id" => ^phone} =
                         phone_error}

      assert {:ok, _frames} =
               MobileProtocol.encode_server_event(
                 "error",
                 Map.delete(phone_error, "t"),
                 1,
                 <<>>,
                 []
               )
    end

    test "a raise in its settle code is logged as the defect it is, and fails it", ctx do
      opts = Keyword.put(request_opts(ctx), :store, UnsettlingStore)
      id = "defect-" <> unique()
      turns = Process.whereis(Turns)

      log =
        capture_log([level: :error], fn ->
          assert :ok =
                   Requests.request(
                     %{type: "msg", payload: msg_payload(id, "/help")},
                     companion_transport(),
                     opts
                   )

          drain(ctx)
        end)

      assert log =~ "raised"
      assert log =~ "(ArgumentError) a settle-code defect"
      assert log =~ "UnsettlingStore.complete_client_request"
      assert Process.whereis(Turns) == turns
      assert_received {:fail_write, ^id, 1}
      assert {:ok, %{status: "failed"}} = request(id)

      assert_received {:companion_request_failed, ^id, {:request_failed, {:raised, _defect}}}
    end

    test "tells its client even when the store cannot record the failure either", ctx do
      opts = Keyword.put(request_opts(ctx), :store, UnsettlingStore)
      id = "unfailable-" <> unique()
      turns = Process.whereis(Turns)

      capture_log(fn ->
        assert :ok =
                 Requests.request(
                   %{type: "msg", payload: msg_payload(id, "/help")},
                   companion_transport(),
                   opts
                 )

        drain(ctx)
      end)

      assert_received {:fail_write, ^id, 1}
      refute_received {:fail_write, ^id, _attempt}

      assert_received {:companion_request_failed, ^id, {:request_failed, _cause}}
      assert Process.whereis(Turns) == turns

      # Neither ending reached the store, so the row is still this boot's
      # running attempt, fenced on the live Turns: the one case left for the
      # next boot, which only a store down for both writes reaches.
      assert {:ok, %{status: "running"}} = request(id)
    end
  end

  # A request's worker never waits on Turns for its hand-off or for whether it
  # had one, so a Turns that is slow to answer cannot fail a request whose turn
  # it may already hold (R1-4).
  describe "a Turns that has not answered yet" do
    test "never fails a request: its turn is queued, or it settles, once Turns runs", ctx do
      turns = Process.whereis(Turns)
      handed = unique()
      inline = unique()
      :ok = :sys.suspend(turns)

      assert :ok =
               Requests.request(
                 %{type: "msg", payload: msg_payload(handed, "think it through")},
                 companion_transport(),
                 request_opts(ctx)
               )

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(inline, "/help")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      assert {:ok, %{status: "running"}} = request(handed)
      assert {:ok, %{status: "running"}} = request(inline)

      :ok = :sys.resume(turns)
      assert_receive {:enqueued, %{id: ^handed}}
      _state = :sys.get_state(turns)
      assert {:ok, %{status: "running"}} = request(handed)
      assert {:ok, %{status: "completed"}} = request(inline)
    end
  end

  # Turns is shared settlement, not socket plumbing: a boot that serves no
  # daemon socket (`iex -S mix`) with the phone on still settles (R1-7).
  test "a boot that serves no companion socket still runs a phone request", ctx do
    stop_supervised!(Turns)
    n = System.unique_integer([:positive])

    start_supervised!(
      {CompanionSupervisor,
       name: nil,
       serve?: false,
       settle?: true,
       boot_epoch: "boot-source",
       registry: :"source_boot_registry_#{n}",
       approvals: :"source_boot_approvals_#{n}"}
    )

    assert is_pid(Process.whereis(Turns))
    id = unique()

    assert :ok =
             EventRouter.route(
               decoded("msg", msg_payload(id, "hello")),
               mobile_context(ctx),
               request_opts(ctx)
             )

    assert_receive {:enqueued, turn}
    assert :ok = turn.reply_fn.({:text, "hi"})
    assert :ok = turn.turn_result_fn.({:completed})
    assert {:ok, %{status: "completed"}} = request(id)
  end

  # Sandbox and soul tokens resolve only from the transport that raised them
  # (M19 §9.5), so a card, its re-send, its resolution and its push stay there
  # (R1-2).
  describe "an approval card" do
    test "reaches only the transport that raised it, and is kept for that one", ctx do
      assert :ok =
               Companion.send_approval(
                 approval_message("companion"),
                 "Mac? /confirm MAC-T",
                 "MAC-T"
               )

      assert_receive {:companion_event, %{"t" => "approval", "token" => "MAC-T"}}

      assert :ok =
               Mobile.send_approval(
                 approval_message("mobile"),
                 "Phone? /confirm PHONE-T",
                 "PHONE-T"
               )

      assert_receive {:mobile_event, "main", %{"t" => "approval", "token" => "PHONE-T"}}
      assert_receive {:approval_push, "main"}

      refute_received {:mobile_event, "main", %{"t" => "approval", "token" => "MAC-T"}}
      refute_received {:companion_event, %{"t" => "approval", "token" => "PHONE-T"}}
      refute_received {:approval_push, _profile}

      assert [%{"token" => "MAC-T"}] = Approvals.pending(ctx.approvals, "main", :companion)
      assert [%{"token" => "PHONE-T"}] = Approvals.pending(ctx.approvals, "main", :mobile)
    end
  end

  # An answer whose line only repeats how its card ended is written and sent
  # as every reply is, and names the card (`echoes_approval`, the card's
  # `approval_id`) on its row: live on both wires, in either's history page,
  # and on no row after it. A client whose card shows an end that says what
  # the row says may hide it. No phone is pushed for it.
  describe "an answer that only echoes a card's end" do
    @denied "Sandbox change denied — the pending grant was discarded."

    test "a phone's /deny is a row that names the card, live and in history", ctx do
      token = pending_grant!("mobile")
      approval_id = Output.approval_id(:sandbox, token)
      command = decoded("command", command_payload(unique(), "deny", token))

      assert :ok = EventRouter.route(command, mobile_context(ctx), command_opts(ctx))

      assert_receive {:mobile_event, "main", %{"t" => "text_done", "server_seq" => seq} = done}
      assert %{"text" => @denied, "echoes_approval" => ^approval_id} = done

      assert {:ok, _frame} =
               MobileProtocol.encode_server_event("text_done", Map.delete(done, "t"), 1, <<>>, [])

      assert_receive {:companion_event, %{"t" => "row", "server_seq" => ^seq} = row}
      assert %{"text" => @denied, "echoes_approval" => ^approval_id} = row
      assert {:ok, _line} = CompanionProtocol.encode_server_event("row", Map.delete(row, "t"))

      for message <- history_messages(ctx, seq) do
        assert %{"content" => @denied, "echoes_approval" => ^approval_id} = message
        refute Map.has_key?(message["metadata"] || %{}, "echoes_approval")
      end
    end

    # The answer is no news to the owner who gave it, so no phone is pushed
    # for its echo; the row is in the timeline when a phone next connects. A
    # /deny whose reply says more (it found no card) is pushed as before, and
    # is the control that a settled answer's push is reached at all. Both
    # settle in Turns, in the order they were handed to it, so once Turns has
    # run both, each push that was coming has come.
    test "a phone's /deny pushes no phone for its echo, and an unmarked reply still pushes",
         ctx do
      # A phone's request arrives only while phones are served, and its reply
      # is pushed by the same decision (`Mobile.push_row/3`).
      :ok = PhonesServed.start!(:phone_tree)
      token = pending_grant!("mobile")
      echoed = unique()
      command = decoded("command", command_payload(echoed, "deny", token))
      assert :ok = EventRouter.route(command, mobile_context(ctx), command_opts(ctx))

      assert_receive {:mobile_event, "main",
                      %{"t" => "text_done", "server_seq" => seq, "echoes_approval" => _id}}

      failed = unique()
      again = decoded("command", command_payload(failed, "deny", token))
      assert :ok = EventRouter.route(again, mobile_context(ctx), command_opts(ctx))

      assert_receive {:mobile_event, "main",
                      %{"t" => "text_done", "server_seq" => failed_seq} = done}

      assert done["text"] == "Denial failed: :unknown_token"
      refute Map.has_key?(done, "echoes_approval")

      drain(ctx)
      assert {:ok, %{status: "completed", result_server_seq: ^seq}} = request(echoed)
      assert {:ok, %{status: "completed", result_server_seq: ^failed_seq}} = request(failed)
      assert_received {:push, "main", ^failed_seq}
      refute_received {:push, "main", ^seq}
    end

    test "a Mac's /deny is a row that names the card on both wires", ctx do
      token = pending_grant!("companion")
      approval_id = Output.approval_id(:sandbox, token)
      command = %{type: "command", payload: command_payload(unique(), "deny", token)}

      assert :ok = Requests.request(command, companion_transport(), command_opts(ctx))

      assert_receive {:companion_event,
                      %{"t" => "row", "role" => "assistant", "server_seq" => seq} = row}

      assert %{"text" => @denied, "echoes_approval" => ^approval_id} = row
      assert {:ok, _line} = CompanionProtocol.encode_server_event("row", Map.delete(row, "t"))

      assert_receive {:mobile_event, "main", %{"t" => "row", "server_seq" => ^seq} = phone_row}
      assert phone_row["echoes_approval"] == approval_id

      for message <- history_messages(ctx, seq),
          do: assert(message["echoes_approval"] == approval_id)
    end

    test "the reply of a turn that follows names no card", ctx do
      token = pending_grant!("mobile")
      command = decoded("command", command_payload(unique(), "deny", token))
      assert :ok = EventRouter.route(command, mobile_context(ctx), command_opts(ctx))
      assert_receive {:mobile_event, "main", %{"t" => "text_done", "echoes_approval" => _id}}

      msg = decoded("msg", msg_payload(unique(), "then do it another way"))
      assert :ok = EventRouter.route(msg, mobile_context(ctx), request_opts(ctx))
      assert_receive {:enqueued, turn}
      assert :ok = turn.reply_fn.({:text, "Done another way."})

      assert_receive {:mobile_event, "main",
                      %{"t" => "text_done", "text" => "Done another way.", "server_seq" => seq} =
                        done}

      refute Map.has_key?(done, "echoes_approval")
      assert_receive {:companion_event, %{"t" => "row", "server_seq" => ^seq} = row}
      refute Map.has_key?(row, "echoes_approval")

      for message <- history_messages(ctx, seq),
          do: refute(Map.has_key?(message, "echoes_approval"))
    end

    # The answer ends the card before it writes its reply: every connection the
    # card's end goes to is sent it before the reply that echoes the card, and
    # the reply names the card by the `approval_id` its `approval` carried on
    # the wire, the one its `approval_resolved` carries.
    test "a phone's tap ends a card both transports show before its echo, on both", ctx do
      {token, approval_id} = card_on_both!(ctx, "mobile")
      command = decoded("command", command_payload(unique(), "deny", token))

      assert :ok = EventRouter.route(command, mobile_context(ctx), command_opts(ctx))

      assert %{mac: [:ended, %{"t" => "row"}], phone: [:ended, %{"t" => "text_done"}]} =
               ended_then_echoed(approval_id)
    end

    test "a Mac's typed /deny ends a card both transports show before its echo, on both", ctx do
      {token, approval_id} = card_on_both!(ctx, "companion")
      typed = %{type: "msg", payload: msg_payload(unique(), "/deny #{token}")}

      assert :ok = Requests.request(typed, companion_transport(), command_opts(ctx))

      assert %{mac: [:ended, %{"t" => "row"}], phone: [:ended, %{"t" => "row"}]} =
               ended_then_echoed(approval_id)
    end
  end

  # The user's row that answered a card holds only the command that carried the
  # answer, so it keeps what was asked and how it ended (`answers_approval`):
  # in either transport's history from then on, never with the token, and told
  # to the Mac as a row that changed.
  describe "a row that answered a card" do
    test "a phone's tap keeps the card it denied, on both transports", ctx do
      {token, approval_id} = card_on_both!(ctx, "mobile")
      command = decoded("command", command_payload(unique(), "deny", token))

      assert :ok = EventRouter.route(command, mobile_context(ctx), command_opts(ctx))

      seq = user_row()
      assert_receive {:companion_event, %{"t" => "row_updated", "server_seq" => ^seq}}

      for message <- history_messages(ctx, seq) do
        assert message["content"] == "/deny #{token}"

        assert message["answers_approval"] == %{
                 "approval_id" => approval_id,
                 "kind" => "sandbox",
                 "text" => "Allow /tmp/echo?",
                 "outcome" => "denied"
               }

        refute Map.has_key?(message, "metadata")
      end
    end

    test "the Mac hears the card's end before the row that keeps it changed", ctx do
      {token, _approval_id} = card_on_both!(ctx, "companion")
      typed = %{type: "msg", payload: msg_payload(unique(), "  /deny   #{token} ")}

      assert :ok = Requests.request(typed, companion_transport(), command_opts(ctx))

      assert ["approval_resolved", "row_updated"] = changes_told_to_mac()
      assert %{"outcome" => "denied"} = kept_answer(ctx)
    end

    # A command with no token answers the one card that waits in its chat, so
    # what the tests before this one left waiting there is taken first.
    test "a /deny that names no token keeps the one card it answered", ctx do
      for {token, _record} <- Confirmations.list(), do: Confirmations.take(token)
      Process.put(:command_context, %{cue_proposal_opts: [repo: @repo]})
      {_token, approval_id} = card_on_both!(ctx, "companion")
      typed = %{type: "msg", payload: msg_payload(unique(), "/deny")}

      assert :ok = Requests.request(typed, companion_transport(), command_opts(ctx))
      assert %{"approval_id" => ^approval_id, "outcome" => "denied"} = kept_answer(ctx)
    end

    test "an answer that finds no card, and a command that answers none, keep none", ctx do
      {token, _approval_id} = card_on_both!(ctx, "mobile")
      deny = &decoded("command", command_payload(unique(), "deny", &1))
      assert :ok = EventRouter.route(deny.(token), mobile_context(ctx), command_opts(ctx))
      _first = user_row()

      for content <- ["/deny #{token}", "/deny NO-SUCH-TOKEN", "/help"] do
        typed = %{type: "msg", payload: msg_payload(unique(), content)}
        assert :ok = Requests.request(typed, companion_transport(), command_opts(ctx))
        assert kept_answer(ctx) == nil, "#{content} kept a card"
      end
    end

    test "a skill proposal's card is kept with its detail, denied from the Mac", ctx do
      {ctx, token} = skill_card!(ctx)
      deny = fn -> answer_skill(ctx, "deny #{token}") end

      deny.()

      assert kept_answer(ctx) == %{
               "approval_id" => Output.approval_id(:skill, token),
               "kind" => "skill",
               "text" => "Add the skill tide_tables?",
               "detail" => "Why: You ask before every sail.",
               "outcome" => "denied"
             }

      # The same words again end nothing, and the next start gives them no
      # card either.
      deny.()
      assert kept_answer(ctx) == nil
      assert {:ok, _earlier} = ApprovalBackfill.run(repo: @repo)
      assert kept_answer(ctx) == nil
    end

    # A card that was offered again waits with an end behind it, which is not
    # the end of the answer given now.
    test "a card offered again keeps the end of its last answer, told once", ctx do
      {ctx, token} = skill_card!(ctx)
      :ok = Approvals.skill_card_ended("main", token, :expired)
      _before = received_by_mac()

      answer_skill(ctx, "deny #{token}")

      assert ["approval_resolved", "row_updated"] = changes_told_to_mac()
      assert %{"outcome" => "denied"} = kept_answer(ctx)
    end

    test "an answer that ends nothing keeps no card, whatever end the card had before", ctx do
      {ctx, token} = skill_card!(ctx)
      :ok = Approvals.skill_card_ended("main", token, :expired)

      answer_skill(ctx, "deny #{token}", NothingEndsGateway)

      assert kept_answer(ctx) == nil
    end

    # Two answers to one card: another device's lands after this request read
    # the card as waiting, and before its command took the token.
    test "an answer that another one beat keeps no card, whichever way it asked", ctx do
      for {typed, outcome} <- [deny: :approved, confirm: :approved, deny: :denied] do
        {token, _approval_id} = card_on_both!(ctx, "companion")

        Process.put(:other_answer, fn ->
          {:ok, _record} = Confirmations.take(token)
          resolved = Output.approval_resolved(:sandbox, token, outcome)
          :ok = Approvals.resolve(ctx.approvals, "main", resolved, :all, {"the phone's", 1})
        end)

        event = %{type: "msg", payload: msg_payload(unique(), "/#{typed} #{token}")}
        opts = Keyword.put(command_opts(ctx), :gateway, BeatenGateway)

        assert :ok = Requests.request(event, companion_transport(), opts)
        assert kept_answer(ctx) == nil, "/#{typed} kept the end #{outcome} of another answer"
      end
    end

    test "a skill's answer that another one beat the other way keeps no card", ctx do
      {ctx, token} = skill_card!(ctx)

      Process.put(:other_answer, fn ->
        {:ok, _row} = Proposals.decline(token, ~U[2031-03-04 07:20:00Z], repo: @repo)
        :ok = Approvals.skill_card_ended("main", token, :denied)
      end)

      answer_skill(ctx, "approve #{token}", BeatenGateway)

      assert kept_answer(ctx) == nil
    end

    test "a command's word is read in any case, as the gateway reads it", ctx do
      {token, _approval_id} = card_on_both!(ctx, "companion")
      typed = %{type: "msg", payload: msg_payload(unique(), "/Deny #{token}")}

      assert :ok = Requests.request(typed, companion_transport(), command_opts(ctx))
      assert %{"outcome" => "denied"} = kept_answer(ctx)
    end

    # The answer was given and carried out: a store too slow to keep the card
    # is logged, and the request ends as it did.
    test "a row that cannot keep its card fails nothing", ctx do
      {token, _approval_id} = card_on_both!(ctx, "companion")
      id = unique()
      typed = %{type: "msg", payload: msg_payload(id, "/deny #{token}")}
      opts = Keyword.put(command_opts(ctx), :store, SlowToKeepStore)

      log =
        capture_log(fn ->
          assert :ok = Requests.request(typed, companion_transport(), opts)
        end)

      assert log =~ "could not keep the approval it answered"
      refute log =~ token
      assert Confirmations.peek(token) == :error
      drain(ctx)
      assert {:ok, %{status: "completed"}} = request(id)
      assert kept_answer(ctx) == nil
    end

    # A job's change is made after ingest returned, so its card ends then.
    test "a job's change approved from the phone is kept once it was made", ctx do
      listener = Application.fetch_env(:fermix_core, :app_approval_listener)
      Application.put_env(:fermix_core, :app_approval_listener, Approvals)

      on_exit(fn ->
        case listener do
          {:ok, value} -> Application.put_env(:fermix_core, :app_approval_listener, value)
          :error -> Application.delete_env(:fermix_core, :app_approval_listener)
        end
      end)

      %{heal: heal} = HealCards.waiting_card!(@repo, OwnerInbox.app_origin("main"))
      now = DateTime.add(HealCards.delivered_at(), 600, :second)
      ctx = offered_from_records(ctx, &Approvals.job_change_cards(&1, repo: @repo, now: now))
      [%{"text" => question}] = Approvals.pending(ctx.approvals, "main", :mobile)

      Process.put(:command_context, %{
        cue_proposal_opts: [repo: @repo, now: now, scheduler: nil]
      })

      command = decoded("command", command_payload(unique(), "confirm", heal.id))
      assert :ok = EventRouter.route(command, mobile_context(ctx), command_opts(ctx))

      assert_receive {:companion_event, %{"t" => "row_updated", "server_seq" => seq}}, 10_000

      for message <- history_messages(ctx, seq) do
        assert %{"kind" => "job_change", "text" => ^question, "outcome" => "approved"} =
                 message["answers_approval"]
      end
    end
  end

  # M56 §4.3: during a Live call in the chat, a message typed in the chat and
  # the chat's answer to it are told to the call, which this test process
  # stands in for: it holds the claim in Core's call registry, so the casts a
  # session would get arrive here.
  describe "a voice call in the chat" do
    setup do
      start_supervised!({CallRegistry, name: CallRegistry})
      chat_key = Companion.chat_conversation_key()
      :ok = ConversationStore.clear(chat_key)
      on_exit(fn -> ConversationStore.clear(chat_key) end)
      %{chat_key: chat_key}
    end

    test "a typed message is told to the call, and so is the answer it gets", ctx do
      :ok = CallRegistry.claim(CallRegistry, call_in("chat"))
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "use https://x.test/lease")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      assert_receive {:"$gen_cast", {:chat, {:typed, "use https://x.test/lease"}}}

      # The turn commits its answer to the chat before its outcome fires.
      :ok = ConversationStore.add_message(ctx.chat_key, "user", "use https://x.test/lease")
      :ok = ConversationStore.add_message(ctx.chat_key, "assistant", "Saved the lease.")
      assert :ok = turn.reply_fn.({:text, "Saved the lease."})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event, %{"t" => "text_done"}}

      assert_receive {:"$gen_cast",
                      {:chat, {:answered, %{role: "assistant", content: "Saved the lease."}}}}
    end

    # Nobody typed a report, and its answer rests on words someone else wrote:
    # a call in the chat hears neither.
    test "a report Fermix starts is told to the call neither as typed nor by its answer", ctx do
      :ok = CallRegistry.claim(CallRegistry, call_in("chat"))

      assert :ok = ContinuationDispatcher.dispatch(report_notice(), agent_server: ctx.queue)
      assert_receive {:enqueued, turn}

      :ok = ConversationStore.add_message(ctx.chat_key, "assistant", "They confirmed Tuesday.")
      assert :ok = turn.reply_fn.({:text, "They confirmed Tuesday."})
      turn.turn_result_fn.({:completed})

      assert_receive {:companion_event, %{"t" => "row", "text" => "They confirmed Tuesday."}}
      drain(ctx)
      refute_received {:"$gen_cast", {:chat, _told}}
    end

    test "a turn that ends without an answer of its own tells the call nothing more", ctx do
      :ok = CallRegistry.claim(CallRegistry, call_in("chat"))
      id = unique()

      assert :ok =
               Requests.request(
                 %{type: "msg", payload: msg_payload(id, "hello")},
                 companion_transport(),
                 request_opts(ctx)
               )

      assert_receive {:enqueued, turn}
      assert_receive {:"$gen_cast", {:chat, {:typed, "hello"}}}
      :ok = ConversationStore.add_message(ctx.chat_key, "user", "hello")
      turn.turn_result_fn.({:failed, :provider_down})
      drain(ctx)

      refute_received {:"$gen_cast", {:chat, {:answered, _message}}}
    end

    # The phone's turns run in the chat's conversation (M56 D9), where a
    # hand-off reads them, so a message typed on the phone is told to the call
    # as it is handed off, and its answer once, as its turn completes: the
    # phone writes its own reply rows, and `Turns` tells the call from the
    # turn's outcome, the one place both transports' answers pass.
    test "a message typed on the phone is told to the call, and so is its answer, once", ctx do
      :ok = CallRegistry.claim(CallRegistry, call_in("chat"))
      id = unique()

      assert :ok =
               EventRouter.route(
                 decoded("msg", msg_payload(id, "from the phone")),
                 mobile_context(ctx),
                 request_opts(ctx)
               )

      assert_receive {:enqueued, turn}
      assert turn.conversation_key == ctx.chat_key
      assert_receive {:"$gen_cast", {:chat, {:typed, "from the phone"}}}

      # The turn commits its answer to the chat before its outcome fires.
      :ok = ConversationStore.add_message(ctx.chat_key, "user", "from the phone")
      :ok = ConversationStore.add_message(ctx.chat_key, "assistant", "Got it on the phone.")
      assert :ok = turn.reply_fn.({:text, "Got it on the phone."})
      turn.turn_result_fn.({:completed})
      drain(ctx)

      assert_received {:"$gen_cast",
                       {:chat, {:answered, %{role: "assistant", content: "Got it on the phone."}}}}

      refute_received {:"$gen_cast", {:chat, {:answered, _again}}}
    end

    # M56 §4.4: a typed message may be material for the call, and its turn may
    # end with no reply: its runner says so before the reply arrives.
    test "a turn ended silently writes no row, ends with turn_done, and tells no answer", ctx do
      :ok = CallRegistry.claim(CallRegistry, call_in("chat"))
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "https://x.test/lease")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      assert_receive {:"$gen_cast", {:chat, {:typed, "https://x.test/lease"}}}

      turn.stream_spec.callback.(:silent_reply)
      assert :ok = turn.reply_fn.({:text, "[SILENT]"})
      # The queue commits the sentinel as the turn's answer, closing it in history.
      :ok = ConversationStore.add_message(ctx.chat_key, "assistant", "[SILENT]")
      turn.turn_result_fn.({:completed})

      turn_id = "turn-" <> id
      assert_receive {:companion_event, %{"t" => "turn_done", "turn_id" => ^turn_id}}
      assert {:ok, %{status: "completed", result_server_seq: nil}} = request(id)
      drain(ctx)

      refute_received {:companion_event, %{"t" => "text_done"}}
      refute_received {:mobile_event, "main", %{"t" => "row", "role" => "assistant"}}
      refute_received {:"$gen_cast", {:chat, {:answered, _message}}}
    end

    # M56 §4.4: the chat does not know a private call exists.
    test "a private call is told nothing, and the chat is not read for it", ctx do
      :ok = CallRegistry.claim(CallRegistry, call_in("private"))
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "a private aside")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      :ok = ConversationStore.add_message(ctx.chat_key, "assistant", "Noted.")
      assert :ok = turn.reply_fn.({:text, "Noted."})
      turn.turn_result_fn.({:completed})
      assert_receive {:companion_event, %{"t" => "text_done"}}
      drain(ctx)

      refute_received {:"$gen_cast", {:chat, _event}}
    end

    test "with no call in progress nothing is told", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "no call now")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))
      assert_receive {:enqueued, turn}
      :ok = ConversationStore.add_message(ctx.chat_key, "assistant", "Fine.")
      turn.turn_result_fn.({:completed})
      drain(ctx)

      refute_received {:"$gen_cast", {:chat, _event}}
    end
  end

  # One announcer for everyone watching a profile (STB-9).
  describe "fan-out across the transports" do
    # The Mac's row carries the message's kind and metadata too (M56 §6), and
    # its media refs and link previews (companion protocol 3), never a field
    # its wire does not have.
    test "a phone hears a row as the history message it renders, the Mac its own fields (R1-6)" do
      image = String.duplicate("c", 64)
      thumbnail = String.duplicate("d", 64)

      media = %{
        "ref" => image,
        "sha256" => image,
        "kind" => "image",
        "mime" => "image/png",
        "size_bytes" => 5
      }

      row = %{
        server_seq: 8,
        role: "user",
        content: "look at this",
        kind: "media",
        client_msg_id: "phone-1",
        in_reply_to: nil,
        media_refs: [media],
        metadata: %{"turn_id" => nil, "source" => "phone"},
        link_previews: [
          %{
            "url" => "https://shop.test/lamp",
            "site" => "Shop",
            "title" => "Lamp",
            "image" => %{"ref" => thumbnail, "kind" => "image", "mime" => "image/png"}
          }
        ],
        created_at: ~U[2026-09-27 09:00:00Z]
      }

      card = %{
        "url" => "https://shop.test/lamp",
        "site" => "Shop",
        "title" => "Lamp",
        "image_ref" => thumbnail
      }

      assert :ok = Fanout.announce("main", Output.row("main", row))

      assert_receive {:companion_event, mac_row}

      assert mac_row == %{
               "t" => "row",
               "profile_id" => "main",
               "server_seq" => 8,
               "role" => "user",
               "text" => "look at this",
               "ts" => "2026-09-27T09:00:00Z",
               "client_msg_id" => "phone-1",
               "kind" => "media",
               "metadata" => %{"source" => "phone"},
               "media_refs" => [media],
               "link_previews" => [card]
             }

      assert_receive {:mobile_event, "main", phone_row}

      assert phone_row == %{
               "t" => "row",
               "profile_id" => "main",
               "server_seq" => 8,
               "role" => "user",
               "text" => "look at this",
               "ts" => "2026-09-27T09:00:00Z",
               "client_msg_id" => "phone-1",
               "kind" => "media",
               "media_refs" => [media],
               "metadata" => %{"source" => "phone"},
               "link_previews" => [card]
             }

      assert {:ok, _frames} =
               MobileProtocol.encode_server_event("row", Map.delete(phone_row, "t"), 1, <<>>, [])

      assert {:ok, _line} = CompanionProtocol.encode_server_event("row", Map.delete(mac_row, "t"))
    end

    # R4-9: each user's row as its own transport writes it, through the
    # request path, reaches the other transport in that wire's shape.
    test "a Mac user's row reaches the phones as the history message a phone renders", ctx do
      id = unique()
      msg = %{type: "msg", payload: msg_payload(id, "hello from the Mac")}

      assert :ok = Requests.request(msg, companion_transport(), request_opts(ctx))

      assert_receive {:mobile_event, "main",
                      %{"t" => "row", "client_msg_id" => ^id, "server_seq" => seq} = phone_row}

      assert phone_row["text"] == "hello from the Mac"
      assert phone_row["kind"] == "text"
      assert phone_row["media_refs"] == []

      assert {:ok, _frames} =
               MobileProtocol.encode_server_event("row", Map.delete(phone_row, "t"), 1, <<>>, [])

      assert_receive {:companion_event, %{"t" => "row", "server_seq" => ^seq}}
    end

    test "a phone user's row reaches the Mac with only the fields its row carries", ctx do
      id = unique()
      msg = decoded("msg", msg_payload(id, "hello from the phone"))

      assert :ok = EventRouter.route(msg, mobile_context(ctx), request_opts(ctx))

      assert_receive {:companion_event, %{"t" => "row", "client_msg_id" => ^id} = mac_row}

      assert %{
               "profile_id" => "main",
               "server_seq" => seq,
               "role" => "user",
               "text" => "hello from the phone",
               "ts" => _ts
             } = mac_row

      assert Map.keys(mac_row) |> Enum.sort() ==
               ~w(client_msg_id kind media_refs profile_id role server_seq t text ts)

      assert {:ok, _line} = CompanionProtocol.encode_server_event("row", Map.delete(mac_row, "t"))

      assert_receive {:mobile_event, "main",
                      %{"t" => "row", "server_seq" => ^seq, "kind" => "text"}}
    end

    test "each wire hears only what it carries, and a turn's ending only its own transport" do
      preview = %{
        "t" => "link_preview",
        "in_reply_to" => 3,
        "url" => "u",
        "site" => "s",
        "title" => "t"
      }

      assert :ok = Fanout.announce("main", preview)
      assert_receive {:mobile_event, "main", %{"t" => "link_preview"}}
      refute_received {:companion_event, %{"t" => "link_preview"}}

      ending = %{
        "t" => "turn_error",
        "turn_id" => "turn-1",
        "code" => "cancelled",
        "message" => "x"
      }

      assert :ok = Fanout.announce("main", ending, audience: :companion)
      assert_receive {:companion_event, %{"t" => "turn_error"}}
      refute_received {:mobile_event, "main", %{"t" => "turn_error"}}
    end
  end

  # The phone's whole wire for a reply whose last streamed edit already holds
  # the final text, the ordinary case: through the draft spec the gateway put
  # on the queued turn, on the real timeline store.
  # A request the owner's approval resumed has no request row behind it. Its
  # turn still streams and ends on the phones under the one id it started
  # with, or a phone is left holding a turn that nothing ends.
  describe "a resumed request on the phone" do
    test "streams and ends under one turn id", ctx do
      resume =
        Message.new!(%{
          id: "grant-resume-9",
          content: "go on",
          sender: "Mobile owner",
          channel: "mobile",
          chat_id: "main",
          reply_target: "main",
          metadata: %{resumed_from_grant: "TOK"}
        })

      assert :ok =
               Gateway.ingest([resume],
                 channel: Mobile,
                 agent: Turns,
                 agent_server: ctx.queue,
                 ingress_context: mobile_context(ctx),
                 keep_chain_metadata: true
               )

      assert_receive {:enqueued, %{stream_spec: %DraftStream.Spec{} = spec} = turn}
      turn_id = "turn-grant-resume-9"
      pid = DraftStream.start_link(spec)
      DraftStream.push(pid, {:text_delta, "Done."})

      assert_receive {:mobile_event, "main",
                      %{
                        "t" => "turn_started",
                        "turn_id" => ^turn_id,
                        "in_reply_to" => "grant-resume-9"
                      }}

      assert_receive {:mobile_event, "main", %{"t" => "text_delta", "turn_id" => ^turn_id}}
      assert :ok = DraftStream.discard(pid)

      assert :ok = turn.reply_fn.({:text, "Done."})
      assert_receive {:mobile_event, "main", %{"t" => "text_done", "turn_id" => ^turn_id}}

      turn.turn_result_fn.({:completed})
      assert_receive {:mobile_event, "main", %{"t" => "turn_done", "turn_id" => ^turn_id}}
    end
  end

  describe "a phone reply streamed in full" do
    test "its seal stores the row and completes the request; the turn then ends once", ctx do
      # A phone's request arrives only while phones are served, and its reply
      # is pushed by the same decision (`Mobile.push_row/3`).
      :ok = PhonesServed.start!(:phone_tree)
      id = unique()
      answer = "The whole answer, streamed."
      turn_id = "turn-" <> id
      msg = decoded("msg", msg_payload(id, "hello"))

      assert :ok = EventRouter.route(msg, mobile_context(ctx), request_opts(ctx))
      assert_receive {:enqueued, %{stream_spec: %DraftStream.Spec{} = spec} = turn}
      assert spec.seal_persists? == true
      assert {:ok, %{status: "running", attempt: attempt}} = request(id)

      log =
        capture_log(fn ->
          pid = DraftStream.start_link(spec)
          DraftStream.push(pid, {:text_delta, answer})

          assert_receive {:mobile_event, "main",
                          %{"t" => "text_delta", "turn_id" => ^turn_id, "text" => ^answer}}

          assert {:ok, nil} = DraftStream.seal(pid, answer)

          # The seal itself wrote the row and completed the request, before any outcome.
          assert {:ok, %{status: "completed", attempt: ^attempt, result_server_seq: seq}} =
                   request(id)

          assert is_integer(seq) and seq > 0

          assert_receive {:mobile_event, "main",
                          %{
                            "t" => "text_done",
                            "turn_id" => ^turn_id,
                            "server_seq" => ^seq,
                            "text" => ^answer
                          }}

          assert {:ok, %{messages: [row]}} =
                   RepoTimeline.history_page("main", after_seq: seq - 1, limit: 1)

          assert %{server_seq: ^seq, role: "assistant", content: ^answer, in_reply_to: ^id} = row

          # The Mac's chat takes the reply as a live row.
          assert_receive {:companion_event,
                          %{
                            "t" => "row",
                            "server_seq" => ^seq,
                            "role" => "assistant",
                            "text" => ^answer
                          }}

          refute_received {:mobile_event, "main", %{"t" => "turn_done"}}

          # The outcome finds the request already completed: one turn_done, the
          # push at the row, and nothing settled twice or logged.
          turn.turn_result_fn.({:completed})
          drain(ctx)

          assert_receive {:mobile_event, "main", %{"t" => "turn_done", "turn_id" => ^turn_id}}
          refute_received {:mobile_event, "main", %{"t" => "turn_done"}}
          # The turn ends on the phones alone (mobile protocol 2).
          refute_received {:companion_event, %{"t" => "turn_done"}}
          refute_received {:mobile_event, "main", %{"t" => "turn_error"}}
          refute_received {:mobile_event, "main", %{"t" => "text_done"}}
          assert_receive {:push, "main", ^seq}
          refute_received {:push, _, _}

          assert {:ok, %{status: "completed", result_server_seq: ^seq}} = request(id)
        end)

      assert log == ""
    end
  end

  # A place as `PlaceSearch.Brave` normalizes it (M31 §10.2).
  defp place(n) do
    %{
      name: "Cafe #{n}",
      canonical_url: "https://cafe#{n}.example/",
      source_url: "https://search.brave.com/local/place/#{n}",
      location: %{latitude: 40.72 + n / 1_000, longitude: -74.0},
      rating: %{value: 4.5, best: 5, count: 100 + n},
      opening_hours: %{current_day: "Thursday 07:00-19:00"}
    }
  end

  # A reply to one client comes back here; a profile event goes to every
  # watcher, as both transports' sinks send it.
  defp request_opts(ctx) do
    test_pid = self()

    sink = fn
      {:profile, profile}, event ->
        Fanout.announce(profile, event)

      {:phones, profile}, event ->
        Fanout.announce(profile, event, audience: :mobile)

      target, event ->
        send(test_pid, {:reply, target, event})
        :ok
    end

    [
      store: RepoTimeline,
      request_coordinator: ctx.coordinator,
      agent_server: ctx.queue,
      approvals: ctx.approvals,
      event_sink: sink
    ]
  end

  # The request path with the command-running gateway stand-in.
  defp command_opts(ctx), do: Keyword.put(request_opts(ctx), :gateway, CommandGateway)

  # The companion socket's own transport, with this test process as its
  # connection; `settled_to:` names a process told when a request settles
  # outside a turn.
  defp companion_transport(opts \\ []) do
    %{Connection.transport(self()) | after_settle: settled_to(Keyword.get(opts, :settled_to))}
  end

  defp settled_to(nil), do: nil

  defp settled_to(pid) do
    fn _profile, request, _opts ->
      send(pid, {:settled, request.client_msg_id, request.status})
      :ok
    end
  end

  defp approval_message(channel) do
    Message.new!(%{
      id: unique(),
      content: "go",
      sender: "owner",
      channel: channel,
      chat_id: "main",
      reply_target: "main",
      metadata: %{}
    })
  end

  defp mobile_context(ctx), do: %{transport: :mobile, authenticated_device_id: ctx.device_id}

  # Turns and the queue answer in order, so once both have answered, every
  # hand-off and settlement sent to them before is done.
  defp drain(ctx) do
    _turns = :sys.get_state(Turns)
    _queue = :sys.get_state(ctx.queue)
    :ok
  end

  defp request(id), do: RepoTimeline.get_client_request("main", id, [])

  # A turn's records for two replies: a place the first links, the answers the
  # turn offered, and the drafts it sealed, whose words end its last reply,
  # which is returned.
  defp stage_last_reply_records(ctx, conversation) do
    :ok = ReplyBlocks.put_places(ctx.reply_blocks, conversation, [place(1)])
    :ok = ReplyBlocks.put_choices(ctx.reply_blocks, conversation, ["Send it", "Not now"])

    draft = %{
      "draft_id" => "dr_5e6f7a8b9c",
      "from" => %{"plugin" => "gmail", "name" => "Gmail"},
      "to" => ["anna@example.com"],
      "subject" => "Lunch",
      "body" => "Hi,\nLunch at Cafe 1?",
      "text" => "Email draft from Gmail, not sent\n\n- To: anna@example.com\n- Subject: Lunch"
    }

    {:ok, [_]} = ReplyBlocks.put_draft(ctx.reply_blocks, conversation, draft)
    sealed = ReplyBlocks.seal_drafts(ctx.reply_blocks, conversation)
    ReplyBlocks.stored_text("Send it from your Gmail?", sealed)
  end

  defp interim_reply, do: "Drafting it now; we would meet at [Cafe 1](https://cafe1.example/)."

  defp assert_last_reply_alone(log, interim, final) do
    assert [%{"type" => "places"}] = interim["blocks"]

    assert [%{"type" => "email_drafts"}, %{"type" => "choices"} = chips] = final["blocks"]
    assert chips["choices"] == ["Send it", "Not now"]

    refute log =~ "a reply's text does not end with its sealed drafts' words"
  end

  # A finished phone call's notice for the Mac chat, as core builds it.
  defp report_notice do
    row = %{
      id: "pc_1",
      status: "ended",
      carrier_profile: "telnyx_credential_v1",
      platform: "companion",
      destination: "main",
      thread: nil
    }

    {:ok, notice} = PhoneCallContinuation.notice(row)
    notice
  end

  # A finished coding run's notice for the Mac chat.
  defp run_notice do
    %{
      platform: "companion",
      destination: "main",
      thread: nil,
      client_origin: nil,
      content: "[coding run hr_1 finished]\ncodex · completed · /repo",
      metadata: %{
        harness_continuation: true,
        harness_continuation_depth: 1,
        harness_run_id: "hr_1"
      }
    }
  end

  defp msg_payload(id, text),
    do: %{"client_msg_id" => id, "profile_id" => "main", "text" => text, "attach_ids" => []}

  defp command_payload(id, name, args),
    do: %{"client_msg_id" => id, "profile_id" => "main", "name" => name, "args" => args}

  # A sandbox grant a turn on `channel` asked for, waiting there for the
  # owner: its token, which only a /deny or /confirm from that transport takes.
  # A grant waiting for `channel`'s owner whose card goes to both transports,
  # as an access confirmation asked in the app does, with the card's id as
  # both wires carried it.
  defp card_on_both!(ctx, channel) do
    token = pending_grant!(channel)
    card = Output.approval(%{kind: :sandbox, text: "Allow /tmp/echo?", token: token})
    assert :ok = Approvals.announce(ctx.approvals, "main", card, :all)
    assert_receive {:companion_event, %{"t" => "approval", "token" => ^token} = shown}
    approval_id = shown["approval_id"]
    assert_receive {:mobile_event, "main", %{"t" => "approval", "approval_id" => ^approval_id}}
    {token, approval_id}
  end

  # What each transport was sent of the card's end and of the reply that
  # echoes it, in the order it was sent them, until both were sent the echo:
  # at most eight such events.
  defp ended_then_echoed(approval_id),
    do: ended_then_echoed(approval_id, %{mac: [], phone: []}, 8)

  defp ended_then_echoed(_approval_id, seen, 0),
    do: flunk("both transports were not sent the echo: #{inspect(seen)}")

  defp ended_then_echoed(approval_id, seen, left) do
    if Enum.all?(Map.values(seen), fn events -> Enum.any?(events, &is_map/1) end) do
      seen
    else
      {transport, event} = next_end_or_echo(approval_id)
      ended_then_echoed(approval_id, Map.update!(seen, transport, &(&1 ++ [event])), left - 1)
    end
  end

  # The first of the card's end and its echo still waiting, on either wire.
  defp next_end_or_echo(id) do
    receive do
      {:companion_event, %{"t" => "approval_resolved", "approval_id" => ^id}} ->
        {:mac, :ended}

      {:companion_event, %{"echoes_approval" => ^id} = event} ->
        {:mac, event}

      {:mobile_event, "main", %{"t" => "approval_resolved", "approval_id" => ^id}} ->
        {:phone, :ended}

      {:mobile_event, "main", %{"echoes_approval" => ^id} = event} ->
        {:phone, event}
    after
      2_000 -> flunk("neither the end of #{id} nor its echo arrived")
    end
  end

  defp pending_grant!(channel) do
    request = %{path: "/tmp/echo-#{unique()}", reason: "a test", diff: "", provenance: %{}}
    origin = %{channel: channel, chat_id: "main", thread_ts: nil, user_id: nil, resume: nil}
    {:ok, token, :new} = Sandbox.store_pending_grant(request, origin)
    token
  end

  # A store that offers what `durable` reads from a record, as a real boot's
  # does, reached by the request path and by the commands alike.
  defp offered_from_records(ctx, durable) do
    approvals = start_supervised!({Approvals, name: nil, durable: durable}, id: :from_records)
    Application.put_env(:fermix_channels, :companion_approvals, approvals)
    %{ctx | approvals: approvals}
  end

  # The newest row the user wrote.
  defp user_row do
    {:ok, %{messages: rows}} = RepoTimeline.history_page("main", limit: 50)
    rows |> Enum.filter(&(&1.role == "user")) |> List.last() |> Map.fetch!(:server_seq)
  end

  # What that row keeps of the card it answered, as the Mac's history gives it.
  defp kept_answer(ctx) do
    [_phone, mac] = history_messages(ctx, user_row())
    mac["answers_approval"]
  end

  # A skill proposal waiting on its card in the app, and its token.
  defp skill_card!(ctx) do
    {:ok, row} =
      Proposals.insert(
        %{
          cycle_session_id: "skill_curation:test",
          kind: "new_skill",
          skill_name: "tide_tables",
          task_signature: "sig-#{unique()}",
          summary: "Skill proposal: tide_tables (new skill)\nWhy: You ask before every sail.",
          status: "pending",
          created_at: ~U[2031-03-04 07:00:00Z]
        },
        repo: @repo
      )

    now = ~U[2031-03-04 07:10:00Z]
    {:ok, _bound} = Proposals.stamp_origin(row.token, "companion", "main", now, repo: @repo)
    Process.put(:command_context, %{skill_curation_opts: [repo: @repo]})
    {offered_from_records(ctx, &Approvals.skill_cards(&1, repo: @repo)), row.token}
  end

  defp answer_skill(ctx, args, gateway \\ CommandGateway) do
    typed = %{type: "command", payload: command_payload(unique(), "skills", args)}
    opts = Keyword.put(command_opts(ctx), :gateway, gateway)
    assert :ok = Requests.request(typed, companion_transport(), opts)
  end

  defp changes_told_to_mac do
    for %{"t" => t} <- received_by_mac(), t in ["approval_resolved", "row_updated"], do: t
  end

  defp received_by_mac do
    receive do
      {:companion_event, event} -> [event | received_by_mac()]
    after
      0 -> []
    end
  end

  # Row `seq` as each transport's history page gives it: the phone's, then
  # the Mac's.
  defp history_messages(ctx, seq) do
    pull = %{"profile_id" => "main", "after_seq" => seq - 1, "limit" => 1}

    assert :ok =
             EventRouter.route(
               decoded("history_pull", pull),
               mobile_context(ctx),
               request_opts(ctx)
             )

    assert_receive {:reply, {:device, _id}, %{"t" => "history_page", "messages" => [phone]}}
    assert :ok = Requests.history(pull, companion_transport(), request_opts(ctx))
    assert_receive {:reply, _mac, %{"t" => "history_page", "messages" => [mac]}}
    [phone, mac]
  end

  defp decoded(type, payload),
    do: %{type: type, payload: payload, seq: 1, version: 1, bytes: <<>>}

  # The application repo outlives a run, so every request id is new.
  defp unique, do: "e2e-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

  # The claim a Live session takes, held by this test process in its stead.
  defp call_in(conversation),
    do: %{
      call_uuid: DeviceIdentity.generate_uuid(),
      conversation: conversation,
      started_at: DateTime.utc_now()
    }

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:fermix_channels, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:fermix_channels, key)

  defp pair_device! do
    root = FermixTestSupport.SafeRm.make_tmp_dir!("turns-device")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)
    start_supervised!({DeviceStore, root: root, name: DeviceStore})
    id = new_device_id()
    {:ok, _device} = DeviceStore.add(DeviceStore, device_attrs(id))
    id
  end

  defp new_device_id do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    [{a, 8}, {b, 4}, {c, 4}, {d, 4}, {e, 12}]
    |> Enum.map_join("-", fn {part, width} ->
      part |> Integer.to_string(16) |> String.pad_leading(width, "0") |> String.downcase()
    end)
  end

  defp device_attrs(id) do
    %{
      device_id: id,
      name: "iPhone",
      model: "iPhone17,1",
      noise_pk: :crypto.strong_rand_bytes(32),
      created_at: ~U[2026-09-27 09:00:00Z],
      apns_key_salt: :crypto.strong_rand_bytes(32)
    }
  end
end
