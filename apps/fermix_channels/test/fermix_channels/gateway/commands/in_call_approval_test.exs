defmodule FermixChannels.Gateway.Commands.InCallApprovalTest do
  @moduledoc """
  Every confirm and deny surface answering a call that waits in its own
  process for the owner (M84: a sign-in, `AccessGate.ask_in_call/3`).

  Each surface ends in the typed `/confirm` or `/deny` `Commands.Sandbox`
  runs: the command itself, a chat's Approve and Deny buttons
  (`ApprovalButton`, Telegram and Discord), the Mac app's and the phone's card
  (`Companion.Output.approval/1`'s routes) and the owner's own inbox. These
  drive the real channel store and the application's gate store, so the module
  is not async.
  """
  use ExUnit.Case, async: false

  alias FermixChannels.Channels.Discord
  alias FermixChannels.Channels.Telegram
  alias FermixChannels.Companion.Output
  alias FermixChannels.Gateway.Authorizer
  alias FermixChannels.Gateway.Commands
  alias FermixChannels.Gateway.Commands.Sandbox, as: SandboxCommand
  alias FermixChannels.Gateway.Commands.Sandbox.Confirmations
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.OwnerInboxApproval
  alias FermixChannels.Gateway.Queue
  alias FermixChannels.Gateway.Source
  alias FermixChannels.Mobile.DeviceStore
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Repo
  alias FermixCore.Timeouts

  @owner "111"
  @prompt "Sign in to github.com as alice@example.com?"
  @confirm_expired "Confirmed, but that request expired or was already handled"
  @request_gone "That request expired or was already handled."
  # A waiting call's deny says only that; its turn tells the owner the outcome.
  @denied "Denied."
  @parked_denied "Not sent: the command was not approved."

  # An owner-inbox adapter. It is called from the waiting call's process, so it
  # reports to the test by the name the test registers.
  defmodule InboxAdapter do
    def build_text_reply(_message), do: fn _text -> :ok end
    def build_media_reply(_message), do: fn _part -> :ok end

    def send_approval(_message, text, token) do
      send(FermixChannels.Gateway.Commands.InCallApprovalTest, {:inbox_prompt, text, token})
      :ok
    end
  end

  # An owner-inbox adapter that draws a card, as Telegram does: it is handed
  # the whole approval spec.
  defmodule CardInboxAdapter do
    def build_text_reply(_message), do: fn _text -> :ok end
    def build_media_reply(_message), do: fn _part -> :ok end

    def send_approval(_message, spec) do
      send(FermixChannels.Gateway.Commands.InCallApprovalTest, {:inbox_card, spec})
      :ok
    end
  end

  # `MainAgent.checkout_turn_state/2` for the Queue: the turn state carries the
  # test pid the runner reports to.
  defmodule StubAgent do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:checkout_turn_state, _msg}, _from, test_pid),
      do: {:reply, {:ok, %{test_pid: test_pid}, :hit}, test_pid}
  end

  # A turn whose one tool call asks the owner, as `Browser.SignIn` does: the
  # context is the one `TurnRunner` builds from the gateway's message.
  defmodule AskingRunner do
    def run(msg, turn_state, deliver) do
      context = %{
        source_trust: :operator,
        computer_use_origin: :interactive,
        session_id: "in-call-turn-#{System.unique_integer([:positive])}",
        reply_fn: deliver,
        approval_fn: msg.approval_fn
      }

      send(turn_state.test_pid, {:turn_waiting, self()})
      result = AccessGate.ask_in_call(msg.content, context, Timeouts.sign_in_approval())
      send(turn_state.test_pid, {:turn_result, result})
      {:ok, "signed in", 0}
    end

    def commit(_msg, _turn_state, _response, _context_tokens), do: :ok
    def error_reply(_reason), do: "error reply"
  end

  # `/stop`'s other two participants (`stop_all/1` is a `:stop_all` call).
  defmodule NothingRunning do
    use GenServer

    def start_link(counts), do: GenServer.start_link(__MODULE__, counts)

    @impl true
    def init(counts), do: {:ok, counts}

    @impl true
    def handle_call(:stop_all, _from, counts), do: {:reply, counts, counts}
  end

  setup do
    previous_telegram = Application.get_env(:fermix_channels, :telegram, [])
    previous_discord = Application.get_env(:fermix_channels, :discord)

    Application.put_env(:fermix_channels, :telegram,
      owner_user_id: @owner,
      allowed_user_ids: [@owner],
      command_allowlist: []
    )

    Application.put_env(:fermix_channels, :discord,
      owner_user_id: @owner,
      allowed_user_ids: [@owner],
      command_allowlist: []
    )

    FermixTestSupport.NamedTest.register!(__MODULE__)

    on_exit(fn ->
      Application.put_env(:fermix_channels, :telegram, previous_telegram)
      restore(:discord, previous_discord)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_channels, key)
  defp restore(key, value), do: Application.put_env(:fermix_channels, key, value)

  defp chat_origin(channel \\ "telegram", chat_id \\ "123", user_id \\ @owner) do
    %{channel: channel, chat_id: chat_id, thread_ts: nil, user_id: user_id, resume: nil}
  end

  # The context a sign-in's call carries on a chat turn, its approval closure
  # the one `Gateway.build_approval_fn/2` builds for that chat.
  defp turn_context(origin) do
    test_pid = self()

    %{
      source_trust: :operator,
      computer_use_origin: :interactive,
      session_id: "in-call-#{System.unique_integer([:positive])}",
      conversation_key: {origin.channel, origin.chat_id, :root},
      reply_fn: fn part -> send(test_pid, {:owner_prompt, part}) end,
      approval_fn: fn request -> SandboxCommand.store_pending_grant(request, origin) end
    }
  end

  defp wait_in_call(context) do
    task =
      Task.async(fn ->
        AccessGate.ask_in_call(@prompt, context, Timeouts.sign_in_approval())
      end)

    assert_receive {:owner_prompt, {:approval_prompt, text, token}}
    {task, token, intent(token), text}
  end

  defp intent(token) do
    assert {:ok, %{mutation: {:access_sensitive, id}}} = Confirmations.peek(token)
    id
  end

  defp result(task), do: Task.await(task, 10_000)

  # The apps' side of an answer: told a card's end (`approval_resolution_fn`,
  # `Companion.Requests`), which this test hears.
  defp tell do
    test_pid = self()

    %{
      approval_resolution_fn: fn resolution ->
        send(test_pid, {:approval_resolution, resolution})
        :ok
      end
    }
  end

  # The card's end is told before the reply that echoes it, and the reply
  # names the card the end named.
  defp assert_ended_before_echo(token) do
    receive do
      {:approval_resolution, %{kind: :sandbox, token: ^token}} -> :ok
      {:command_echo, _approval_id} -> flunk("the reply named its card before the card ended")
    after
      2_000 -> flunk("the card's end was never told")
    end

    approval_id = Output.approval_id(:sandbox, token)
    assert_receive {:command_echo, ^approval_id}
  end

  defp telegram(content, chat_id \\ "123") do
    Message.new!(%{
      id: "msg-#{System.unique_integer([:positive])}",
      content: content,
      sender: "alice",
      channel: "telegram",
      chat_id: chat_id,
      reply_target: chat_id,
      metadata: %{user_id: @owner}
    })
  end

  defp app_message(channel, content) do
    Message.new!(%{
      id: "msg-#{System.unique_integer([:positive])}",
      content: content,
      sender: channel,
      channel: channel,
      chat_id: "main",
      reply_target: "main",
      metadata: %{}
    })
  end

  # An answer that only repeats how its card ended names the card first.
  defp dispatch(message, context \\ %{}, ingress_context \\ nil) do
    test_pid = self()

    reply_fn = fn
      {:text, text} ->
        send(test_pid, {:command_reply, text})

      {:approval_echo, approval_id, text} ->
        send(test_pid, {:command_echo, approval_id})
        send(test_pid, {:command_reply, text})
    end

    Commands.dispatch(
      Commands.parse(message),
      reply_fn,
      Map.put(context, :authorization, authorization(message, ingress_context))
    )
  end

  # An answer dispatched from a process of its own, as two transports' answers
  # are, told the card's end as `tell/0` tells it; its reply parts come back
  # tagged with `answer`.
  defp answer_async(answer, message) do
    test_pid = self()
    context = Map.put(tell(), :authorization, authorization(message, nil))

    reply_fn = fn part ->
      send(test_pid, {:answer, answer, part})
      :ok
    end

    Task.async(fn -> Commands.dispatch(Commands.parse(message), reply_fn, context) end)
  end

  # While the test holds the gate's store, a call to it about `id` waits in its
  # mailbox: an answer is inside its gate call once its call is there. Polled
  # every 10 ms, for 2 s at most.
  defp await_gate_calls(gate, id, count, polls \\ 200)

  defp await_gate_calls(_gate, id, count, 0),
    do: flunk("the gate never held #{count} calls about #{id}")

  defp await_gate_calls(gate, id, count, polls) do
    {:messages, messages} = Process.info(gate, :messages)

    if Enum.count(messages, &match?({:"$gen_call", _from, {_request, ^id}}, &1)) >= count do
      :ok
    else
      Process.sleep(10)
      await_gate_calls(gate, id, count, polls - 1)
    end
  end

  defp authorization(message, ingress_context) do
    {:ok, authorization} =
      message |> Map.from_struct() |> Source.from_message(ingress_context) |> Authorizer.resolve()

    authorization
  end

  describe "the confirm" do
    # On the Mac app and the phone a `/confirm` is a client request; one that
    # answers a waiting call replies at once, so it is never deferred.
    test "/confirm answers the waiting call at once and says only that it was approved" do
      {task, token, _id, text} = wait_in_call(turn_context(chat_origin()))
      assert text =~ "/confirm #{token}"
      assert text =~ "Fermix goes ahead only once you confirm."

      test_pid = self()
      defer = fn -> send(test_pid, :command_deferred) end

      assert :ok =
               dispatch(telegram("/confirm #{token}"), Map.put(tell(), :defer_command_fn, defer))

      assert_receive {:command_reply, "Approved."}
      assert_ended_before_echo(token)
      assert result(task) == {:ok, :confirmed}
      refute_received :command_deferred
      refute_received {:command_reply, _}
    end

    # A bare /confirm answers the one thing waiting in the chat, so its answer
    # names the card that ended as a typed token's does.
    test "a bare /confirm answers the one call waiting, and names its card" do
      chat_id = "bare-confirm-#{System.unique_integer([:positive])}"
      {task, token, _id, _text} = wait_in_call(turn_context(chat_origin("telegram", chat_id)))

      assert :ok = dispatch(telegram("/confirm", chat_id), Map.merge(bare_context(), tell()))
      assert_receive {:command_reply, "Approved."}
      assert_ended_before_echo(token)
      assert result(task) == {:ok, :confirmed}
    end

    test "a chat's Approve button answers it" do
      {task, token, _id, _text} = wait_in_call(turn_context(chat_origin()))

      {:ok, [tap]} = Telegram.parse_update(callback("grant:" <> token))
      assert :ok = dispatch(tap)
      assert_receive {:command_reply, "Approved."}
      assert result(task) == {:ok, :confirmed}
    end

    test "a confirm after the wait ended keeps the sentence for a request that is gone" do
      {task, token, id, _text} = wait_in_call(turn_context(chat_origin()))
      send(task.pid, {:access_timeout, id})
      assert result(task) == {:error, :unanswered}

      assert :ok = dispatch(telegram("/confirm #{token}"))
      assert_receive {:command_reply, reply}
      assert reply =~ @confirm_expired
      refute_received {:command_echo, _approval_id}
    end
  end

  describe "every deny path reaches the waiting call" do
    test "the typed /deny" do
      {task, token, _id, _text} = wait_in_call(turn_context(chat_origin()))

      assert :ok = dispatch(telegram("/deny #{token}"), tell())
      assert_receive {:command_reply, @denied}
      assert_ended_before_echo(token)
      assert result(task) == {:error, :denied}
    end

    test "Telegram's Deny button" do
      {task, token, _id, _text} = wait_in_call(turn_context(chat_origin()))

      {:ok, [tap]} = Telegram.parse_update(callback("deny:" <> token))
      assert tap.content == "/deny #{token}"
      assert :ok = dispatch(tap)
      assert_receive {:command_reply, @denied}
      assert result(task) == {:error, :denied}
    end

    test "Discord's Deny button" do
      origin = chat_origin("discord", "dm-channel-1")
      {task, token, _id, _text} = wait_in_call(turn_context(origin))

      assert {:ok, %{message: tap}} = Discord.parse_interaction(interaction("deny:" <> token))
      assert tap.content == "/deny #{token}"
      assert :ok = dispatch(tap)
      assert_receive {:command_reply, @denied}
      assert result(task) == {:error, :denied}
    end

    test "the Mac app's card" do
      origin =
        Map.put(chat_origin("companion", "main", nil), :ingress_context, %{transport: :companion})

      {task, token, _id, text} = wait_in_call(turn_context(origin))
      card = Output.approval(%{kind: :sandbox, text: text, token: token})

      assert :ok = dispatch(app_message("companion", card["deny_command"]))
      assert_receive {:command_reply, @denied}
      assert result(task) == {:error, :denied}
    end

    test "the phone's card, which can approve too" do
      device = pair_device!()
      ingress = %{transport: :mobile, authenticated_device_id: device}
      origin = Map.put(chat_origin("mobile", "main", nil), :ingress_context, ingress)

      for {route, answer, reply} <- [
            {"deny_command", {:error, :denied}, @denied},
            {"approve_command", {:ok, :confirmed}, "Approved."}
          ] do
        {task, token, _id, text} = wait_in_call(turn_context(origin))
        card = Output.approval(%{kind: :sandbox, text: text, token: token})

        assert :ok = dispatch(app_message("mobile", card[route]), %{}, ingress)
        assert_receive {:command_reply, ^reply}
        assert result(task) == answer
      end
    end

    # A turn on a channel with no slash commands (ACP) asks in the owner's DM.
    test "the owner's own inbox" do
      inbox = [
        jobs_config: [],
        configured_owners: %{"telegram" => @owner},
        adapter: InboxAdapter
      ]

      context =
        chat_origin("acp", "session-1", nil)
        |> turn_context()
        |> Map.delete(:approval_fn)
        |> Map.put(:owner_inbox_approval_fn, &OwnerInboxApproval.request(&1, inbox))

      task =
        Task.async(fn ->
          AccessGate.ask_in_call(@prompt, context, Timeouts.sign_in_approval())
        end)

      assert_receive {:inbox_prompt, text, token}
      assert text =~ @prompt
      assert text =~ "Fermix goes ahead only once you confirm."
      refute text =~ "runs exactly this command"

      assert :ok = dispatch(telegram("/deny #{token}", @owner))
      assert_receive {:command_reply, @denied}
      assert result(task) == {:error, :denied}
    end

    test "a deny after the wait ended says the request is gone" do
      {task, token, id, _text} = wait_in_call(turn_context(chat_origin()))
      send(task.pid, {:access_timeout, id})
      assert result(task) == {:error, :unanswered}

      assert :ok = dispatch(telegram("/deny #{token}"))
      assert_receive {:command_reply, @request_gone}
      refute_received {:command_echo, _approval_id}
    end

    # A bare /deny answers the one thing waiting in the chat, so its answer
    # names the card that ended as a typed token's does. The chat is the
    # test's own: the store of held records is the application's, and another
    # module's records in a shared chat would make the deny ask which one.
    test "a bare /deny answers the one call waiting, and names its card" do
      chat_id = "bare-deny-#{System.unique_integer([:positive])}"
      {task, token, _id, _text} = wait_in_call(turn_context(chat_origin("telegram", chat_id)))

      assert :ok = dispatch(telegram("/deny", chat_id), Map.merge(bare_context(), tell()))
      assert_receive {:command_reply, @denied}
      assert_ended_before_echo(token)
      assert result(task) == {:error, :denied}
    end

    # D3 for a parked call: the deny now drops its gate record too, so nothing
    # of it can be run under that record afterwards.
    test "a parked call's /deny drops its gate record" do
      registry = :"in_call_caps_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: registry})
      :ok = CapabilityRegistry.register(registry, flagged_capability())

      context =
        chat_origin()
        |> turn_context()
        |> Map.merge(%{
          capability_registry: registry,
          chat_type: "private",
          outside_sources: MapSet.new([{:tool, "web_fetch"}])
        })

      {:ok, capability} = CapabilityRegistry.find(registry, "tesla_unlock_doors")
      assert {:ok, %{success: false}} = Capability.execute(capability, %{"vin" => "5YJ"}, context)
      assert_receive {:owner_prompt, {:approval_prompt, _text, token}}
      id = intent(token)

      assert :ok = dispatch(telegram("/deny #{token}"), tell())
      assert_receive {:command_reply, @parked_denied}
      assert_ended_before_echo(token)
      assert {:error, "that request expired or was already handled"} = AccessGate.confirm(id)
      refute_received {:unlocked, _args}
    end
  end

  @job_prompt ~s(Let the new job "Order check" sign in to websites with your saved logins on its own?)
  @always_approved "Approved. Fermix will not ask this again."
  @always_cards_only "Nothing waiting in this chat offers Always allow."

  # The question about a job that signs in offers a third answer, Always allow
  # (`AccessGate.confirm_sign_in_job/4` asks it this way).
  defp wait_always(context) do
    task =
      Task.async(fn ->
        AccessGate.ask_in_call(@job_prompt, context, Timeouts.sign_in_approval(), always: true)
      end)

    assert_receive {:owner_prompt, {:approval_prompt, %{kind: :sandbox, token: token} = spec}}
    {task, token, intent(token), spec}
  end

  # A bare command reads what waits in the chat from memory, here a store of
  # the test's own.
  defp bare_context do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-in-call-bare-#{unique}.db")
    repo = :"in_call_bare_repo_#{unique}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{cue_proposal_opts: [repo: repo]}
  end

  describe "always" do
    test "/always answers a question that offers it, once, and says it will not ask again" do
      {task, token, id, spec} = wait_always(turn_context(chat_origin()))
      assert spec.text =~ "`/always #{token}` approves and stops this question."

      assert :ok = dispatch(telegram("/always #{token}"), tell())
      assert_receive {:command_reply, @always_approved}
      assert_ended_before_echo(token)
      assert result(task) == {:ok, :always}
      assert :error = Confirmations.peek(token)
      assert {:error, :not_in_call} = AccessGate.always_in_call(id)
    end

    test "Telegram's Always allow button answers it" do
      {task, token, _id, _spec} = wait_always(turn_context(chat_origin()))

      {:ok, [tap]} = Telegram.parse_update(callback("always:" <> token))
      assert tap.content == "/always #{token}"
      assert :ok = dispatch(tap)
      assert_receive {:command_reply, @always_approved}
      assert result(task) == {:ok, :always}
    end

    # In a chat of the test's own, as the bare /deny's, and it names its card.
    test "a bare /always answers the one question waiting that offers it" do
      chat_id = "bare-always-#{System.unique_integer([:positive])}"
      {task, token, _id, _spec} = wait_always(turn_context(chat_origin("telegram", chat_id)))

      assert :ok = dispatch(telegram("/always", chat_id), Map.merge(bare_context(), tell()))
      assert_receive {:command_reply, @always_approved}
      assert_ended_before_echo(token)
      assert result(task) == {:ok, :always}
    end

    test "/always leaves the sign-in's question, its token and its wait untouched" do
      {task, token, id, _text} = wait_in_call(turn_context(chat_origin()))

      assert :ok = dispatch(telegram("/always #{token}"))
      assert_receive {:command_reply, @always_cards_only}
      refute_received {:command_echo, _approval_id}
      assert {:ok, %{mutation: {:access_sensitive, ^id}}} = Confirmations.peek(token)

      assert :ok = dispatch(telegram("/always"), bare_context())
      assert_receive {:command_reply, @always_cards_only}

      assert :ok = dispatch(telegram("/confirm #{token}"))
      assert_receive {:command_reply, "Approved."}
      assert result(task) == {:ok, :confirmed}
    end

    test "/confirm and /deny still answer a question that offers always" do
      {task, token, _id, _spec} = wait_always(turn_context(chat_origin()))
      assert :ok = dispatch(telegram("/confirm #{token}"))
      assert_receive {:command_reply, "Approved."}
      assert result(task) == {:ok, :confirmed}

      {task, token, _id, _spec} = wait_always(turn_context(chat_origin()))
      assert :ok = dispatch(telegram("/deny #{token}"))
      assert_receive {:command_reply, @denied}
      assert result(task) == {:error, :denied}
    end

    # Of two answers to one question, the one that takes its token answers
    # it. The gate is held while /always asks it about the call, so a /deny
    # takes the token in that window: the deny answers the call and ends the
    # card, and /always answers nothing, tells no end, names no card and says
    # the request was already handled.
    test "a /deny that takes the token while /always checks the call answers it alone" do
      {task, token, id, _spec} = wait_always(turn_context(chat_origin()))
      gate = Process.whereis(AccessGate.Pending)
      :ok = :sys.suspend(gate)

      answers =
        try do
          always = answer_async(:always, telegram("/always #{token}"))
          await_gate_calls(gate, id, 1)
          deny = answer_async(:deny, telegram("/deny #{token}"))
          assert_receive {:approval_resolution, %{token: ^token, outcome: :denied}}
          [always, deny]
        after
          :ok = :sys.resume(gate)
        end

      assert [:ok, :ok] = Enum.map(answers, &Task.await(&1, 10_000))
      approval_id = Output.approval_id(:sandbox, token)
      assert_received {:answer, :always, {:text, @request_gone}}
      assert_received {:answer, :deny, {:approval_echo, ^approval_id, @denied}}
      refute_received {:approval_resolution, _resolution}
      assert result(task) == {:error, :denied}
    end

    # The call can stop waiting after /always checked it (its deadline passes
    # while the gate is held past the check): the token is spent by then, so
    # the card ends expired, and the reply says the request is gone and names
    # no card.
    test "an /always whose call stops waiting after the check ends its card expired" do
      {task, token, id, _spec} = wait_always(turn_context(chat_origin()))
      gate = Process.whereis(AccessGate.Pending)
      :ok = :sys.suspend(gate)

      always =
        try do
          always = answer_async(:always, telegram("/always #{token}"))
          await_gate_calls(gate, id, 1)
          send(task.pid, {:access_timeout, id})
          await_gate_calls(gate, id, 2)
          always
        after
          :ok = :sys.resume(gate)
        end

      assert :ok = Task.await(always, 10_000)
      assert_received {:approval_resolution, %{token: ^token, outcome: :expired}}
      assert_received {:answer, :always, {:text, @request_gone}}
      refute_received {:approval_resolution, _resolution}
      assert :error = Confirmations.peek(token)
      assert result(task) == {:error, :unanswered}
    end

    # The Mac app's and the phone's card carries the third answer's route
    # beside its two, so an app draws all three as buttons, and shows the
    # question with one sentence on the third answer, never the token. The
    # sentence still names `/always`, which an app that draws two buttons
    # takes typed in its chat.
    test "the app's card carries the third answer's route, and its text names /always" do
      origin =
        Map.put(chat_origin("companion", "main", nil), :ingress_context, %{transport: :companion})

      {task, token, _id, spec} = wait_always(turn_context(origin))
      card = Output.approval(spec)

      assert card["approve_command"] == "/confirm #{token}"
      assert card["deny_command"] == "/deny #{token}"
      assert card["always_command"] == "/always #{token}"

      assert card["text"] ==
               @job_prompt <> "\n\nAlways allow, or /always, approves and stops this question."

      refute card["text"] =~ token

      assert :ok = dispatch(app_message("companion", "/always #{token}"))
      assert_receive {:command_reply, @always_approved}
      assert result(task) == {:ok, :always}
    end

    test "the owner's own inbox carries the third answer" do
      inbox = [
        jobs_config: [],
        configured_owners: %{"telegram" => @owner},
        adapter: CardInboxAdapter
      ]

      context =
        chat_origin("acp", "session-1", nil)
        |> turn_context()
        |> Map.delete(:approval_fn)
        |> Map.put(:owner_inbox_approval_fn, &OwnerInboxApproval.request(&1, inbox))

      task =
        Task.async(fn ->
          AccessGate.ask_in_call(@job_prompt, context, Timeouts.sign_in_approval(), always: true)
        end)

      assert_receive {:inbox_card, %{kind: :sandbox, text: text, token: token, actions: actions}}
      assert text =~ @job_prompt
      assert text =~ "`/always #{token}` approves and stops this question."
      assert actions.always_allow == "Always allow"

      assert :ok = dispatch(telegram("/always #{token}", @owner))
      assert_receive {:command_reply, @always_approved}
      assert result(task) == {:ok, :always}
    end
  end

  # The turn a sign-in waits in is a Queue turn task; `/stop` kills it at
  # ingress while it waits, and `/confirm` answers it there while it runs.
  describe "a running turn" do
    setup do
      supervisor = start_supervised!(Task.Supervisor)
      agent = start_supervised!({StubAgent, self()})

      store =
        start_supervised!(
          {ConversationStore,
           name: :"in_call_cs_#{System.unique_integer([:positive])}", max_messages: 32, repo: nil}
        )

      queue =
        start_supervised!(
          {Queue,
           name: :"in_call_queue_#{System.unique_integer([:positive])}",
           main_agent: agent,
           turn_runner: AskingRunner,
           task_supervisor: supervisor,
           conversation_store: store}
        )

      %{queue: queue}
    end

    defp start_turn(queue) do
      origin = chat_origin()
      test_pid = self()

      Queue.enqueue(queue, %{
        content: @prompt,
        sender: "alice",
        channel: "telegram",
        chat_id: "123",
        source_trust: :operator,
        reply_fn: fn part -> send(test_pid, {:turn_reply, part}) end,
        approval_fn: fn request -> SandboxCommand.store_pending_grant(request, origin) end
      })

      assert_receive {:turn_waiting, turn}, 10_000
      assert_receive {:turn_reply, {:approval_prompt, _text, token}}, 10_000
      {turn, token}
    end

    test "/confirm at ingress answers the call while its turn runs", %{queue: queue} do
      {_turn, token} = start_turn(queue)
      assert %{active_requests: 1} = Queue.status(queue)

      assert :ok = dispatch(telegram("/confirm #{token}"))
      assert_receive {:command_reply, "Approved."}
      assert_receive {:turn_result, {:ok, :confirmed}}
      assert_receive {:turn_reply, {:text, "signed in"}}, 10_000
    end

    test "/stop kills the turn mid-wait; its record goes, and a late answer finds nothing", %{
      queue: queue
    } do
      {turn, token} = start_turn(queue)
      id = intent(token)
      watch = Process.monitor(turn)
      {:ok, work} = NothingRunning.start_link(%{cancelled: 0})

      assert :ok =
               dispatch(telegram("/stop"), %{
                 agent_server: queue,
                 work_registry: work,
                 harness_manager: work
               })

      assert_receive {:command_reply, stopped}
      assert stopped =~ "cancelled 1 active turn"
      assert_receive {:DOWN, ^watch, :process, ^turn, :shutdown}
      refute_received {:turn_result, _result}

      assert :ok = dispatch(telegram("/confirm #{token}"))
      assert_receive {:command_reply, reply}
      assert reply =~ @confirm_expired
      assert {:error, :not_found} = AccessGate.deny(id)
      refute_received {:turn_result, _result}
    end
  end

  def unlock(args, _context) do
    send(__MODULE__, {:unlocked, args})
    {:ok, %{success: true, output: ~s({"result":true}), error: nil}}
  end

  defp flagged_capability do
    Capability.new(%{
      name: "tesla_unlock_doors",
      description: "Unlock the car's doors.",
      parameters: %{"type" => "object"},
      kind: :mcp,
      executor: {__MODULE__, :unlock, []},
      policy_class: :external_api,
      metadata: %{access_sensitive?: true, plugin_owned?: true, plugin: "tesla"}
    })
  end

  defp callback(data) do
    %{
      "callback_query" => %{
        "id" => "cbq-#{System.unique_integer([:positive])}",
        "data" => data,
        "from" => %{"id" => String.to_integer(@owner), "username" => "alice"},
        "message" => %{"message_id" => 55, "chat" => %{"id" => 123, "type" => "private"}}
      }
    }
  end

  defp interaction(custom_id) do
    %{
      "t" => "INTERACTION_CREATE",
      "d" => %{
        "id" => "interaction-#{System.unique_integer([:positive])}",
        "token" => "interaction-token-1",
        "type" => 3,
        "channel_id" => "dm-channel-1",
        "user" => %{"id" => @owner, "username" => "alice"},
        "data" => %{"custom_id" => custom_id, "component_type" => 2}
      }
    }
  end

  # A device paired in a throwaway trust store, under the name the authorizer
  # asks: a paired device is authorized only while the store holds it.
  defp pair_device! do
    root = FermixTestSupport.SafeRm.make_tmp_dir!("in-call-device")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(root) end)
    start_supervised!({DeviceStore, root: root, name: DeviceStore})
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    id =
      [{a, 8}, {b, 4}, {c, 4}, {d, 4}, {e, 12}]
      |> Enum.map_join("-", fn {part, width} ->
        part |> Integer.to_string(16) |> String.pad_leading(width, "0") |> String.downcase()
      end)

    {:ok, _device} =
      DeviceStore.add(DeviceStore, %{
        device_id: id,
        name: "iPhone",
        model: "iPhone17,1",
        noise_pk: :crypto.strong_rand_bytes(32),
        created_at: ~U[2026-10-29 09:00:00Z],
        apns_key_salt: :crypto.strong_rand_bytes(32)
      })

    id
  end
end
