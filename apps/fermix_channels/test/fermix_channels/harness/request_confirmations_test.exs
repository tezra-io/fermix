defmodule FermixChannels.Harness.RequestConfirmationsTest do
  @moduledoc """
  The tokens with which a chat answers what a coding run of its own asks
  (`FermixChannels.Harness.RequestConfirmations`), by the commands that the chat sends. In the
  place of the run manager is a process that tells the test what it was given.
  """
  # The tokens and who owns a chat are the application's.
  use ExUnit.Case, async: false

  alias FermixChannels.CLI
  alias FermixChannels.Gateway.Authorization
  alias FermixChannels.Gateway.Authorizer
  alias FermixChannels.Gateway.Commands
  alias FermixChannels.Gateway.Commands.Sandbox
  alias FermixChannels.Gateway.Commands.Sandbox.Confirmations
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Source
  alias FermixChannels.Harness.RequestConfirmations
  alias FermixCore.Harness.RunQuestion
  alias FermixTestSupport.CueFixtures

  @minute 60_000
  @answered "That was answered already, or the harness no longer asks for it."
  @over "That run waits for no answer any more."
  @owners_only "This command requires owner permissions."
  @elsewhere ": :origin_mismatch"

  defmodule Runs do
    use GenServer

    def start_link(args), do: GenServer.start_link(__MODULE__, args)

    @impl true
    def init(args), do: {:ok, args}

    @impl true
    def handle_call({:answer, run, answer}, _from, {test, result} = state) do
      send(test, {:answer, run, answer})
      {:reply, result, state}
    end
  end

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    owned = [owner_user_id: "owner-pear", allowed_user_ids: ["owner-pear", "guest-plum"]]
    Application.put_env(:fermix_channels, :telegram, owned)
    Application.put_env(:fermix_channels, :slack, [])

    on_exit(fn ->
      for {token, %{mutation: {:run_request, _}}} <- Confirmations.list(),
          do: Confirmations.take(token)
    end)

    %{runs: runs!({:ok, %{}})}
  end

  describe "a token" do
    test "answers its request once, with a yes or with a no", ctx do
      for {command, answer, said} <- [
            {"/confirm", :allow_once, "Allowed once."},
            {"/deny", :deny, "Refused."}
          ] do
        run = run()
        assert {:ok, token, :new} = open(run, "ask-1")
        says!(ctx, "#{command} #{token}", said)

        assert_received {:answer, id, %{decision_id: "ask-1", digest: "d-1", answer: ^answer}}
        assert id == run.run_id

        for again <- ["/confirm", "/deny"], do: says!(ctx, "#{again} #{token}", @answered)
        refute_received {:answer, _, _}
      end
    end

    test "is one for a request, and another for it once it is another", _ctx do
      run = run()
      assert {:ok, token, :new} = open(run, "ask-1")
      assert {:ok, ^token, :existing} = open(run, "ask-1")
      assert {:ok, other, :new} = open(run, "ask-1", "d-2")
      assert {:ok, third, :new} = open(run(), "ask-1")
      assert [token, other, third] |> Enum.uniq() |> length() == 3
    end

    test "answers for its owner, from the chat and the thread the run is from, and for nobody else",
         ctx do
      for {thread, here, another} <- [{nil, nil, 78}, {"77", 77, 78}, {"1.5", "1.5", nil}] do
        assert {:ok, token, :new} = open(%{run() | thread: thread}, "ask-1")
        from = [thread_ts: here]

        for command <- ["/confirm", "/deny"] do
          typed = "#{command} #{token}"
          assert told(ctx, typed, [chat_id: "chat-fig"] ++ from) =~ @elsewhere
          assert told(ctx, typed, thread_ts: another) =~ @elsewhere
          says!(ctx, typed, @owners_only, [user_id: "guest-plum"] ++ from)
        end

        assert told(ctx, "/confirm #{token}", caller: :daemon_descendant, thread_ts: here) =~
                 "This command must come from the owner in person"

        refute_received {:answer, _, _}
        says!(ctx, "/confirm #{token}", "Allowed once.", from)
        assert_received {:answer, _, _}
      end
    end

    test "is its owner's, and not of whoever owns the chat later", ctx do
      assert {:ok, token, :new} = open(run(), "ask-1")
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "owner-fig")

      for command <- ["/confirm", "/deny"],
          do: assert(told(ctx, "#{command} #{token}", user_id: "owner-fig") =~ @elsewhere)

      refute_received {:answer, _, _}
    end

    test "of a run from the Fermix app answers on the Mac and on a phone, and nowhere else",
         ctx do
      for here <- ["companion", "mobile"] do
        assert {:ok, token, :new} = open(run("companion", "home-pear"), "ask-1")
        typed = "/confirm #{token}"
        assert told(ctx, typed, channel: here, chat_id: "home-fig", user_id: nil) =~ @elsewhere
        assert told(ctx, typed, chat_id: "home-pear") =~ @elsewhere
        says!(ctx, typed, "Allowed once.", channel: here, chat_id: "home-pear", user_id: nil)
        assert_received {:answer, _, _}
      end
    end

    test "of a run from the terminal answers in the session of it that the run is from", ctx do
      assert {:ok, token, :new} = open(run("cli", "session-pear"), "ask-1")
      {:ok, [elsewhere]} = CLI.parse_input("/deny #{token}", session_id: "session-fig")
      assert said(ctx, elsewhere) =~ @elsewhere
      {:ok, [here]} = CLI.parse_input("/deny #{token}", session_id: "session-pear")
      assert said(ctx, here) == "Refused."
      assert_received {:answer, _, %{answer: :deny}}
    end

    test "is given for no chat in which nobody can answer", _ctx do
      for {run, why} <- [
            {run("acp", "session-pear"), :no_commands},
            {run("voice", "call-pear"), :no_commands},
            {run("slack", "C-PEAR"), :no_owner},
            {run(nil, nil), :no_chat}
          ] do
        assert {:error, ^why} = open(run, "ask-1")
      end
    end

    test "is good for as long as the run has, and no other confirmation is for longer", ctx do
      assert {:ok, short, :new} = open(run(), "ask-1", "d-1", @minute)
      assert {:ok, long, :new} = open(run(), "ask-1", "d-1", 240 * @minute)
      assert {:ok, %{expires_at: first}} = Confirmations.peek(short)
      assert {:ok, %{expires_at: last} = record} = Confirmations.peek(long)
      assert last - first >= 239 * @minute

      origin = Map.take(record, [:channel, :chat_id, :thread_ts, :user_id])
      parked = %{access_sensitive: "intent-pear", ttl_ms: 15 * @minute + 1}

      for too_long <- [
            fn -> open(run(), "ask-1", "d-1", 240 * @minute + 1) end,
            fn -> Sandbox.store_pending_grant(parked, origin) end
          ],
          do: assert_raise(ArgumentError, ~r/window must be/, too_long)

      # Its time is over.
      :ok = Confirmations.store(long, %{record | expires_at: first - 2 * 240 * @minute})
      assert told(ctx, "/confirm #{long}") =~ ": :expired"
      refute_received {:answer, _, _}
    end
  end

  describe "a token that answers nothing any more" do
    test "says why, to whoever could have answered with it", ctx do
      for {how, said} <- [settled: @answered, over: @over] do
        run = run()
        assert {:ok, token, :new} = open(run, "ask-1")
        assert :ok = RequestConfirmations.close(run, ["ask-1"], how)

        for command <- ["/confirm", "/deny"] do
          says!(ctx, "#{command} #{token}", said)
          assert told(ctx, "#{command} #{token}", chat_id: "chat-fig") =~ @elsewhere
        end

        # And once its time is over too.
        assert {:ok, record} = Confirmations.peek(token)
        late = %{record | expires_at: record.expires_at - 480 * @minute}
        :ok = Confirmations.store(token, late)
        says!(ctx, "/confirm #{token}", said)
        refute_received {:answer, _, _}
      end
    end

    test "is that of the request that ended, and not of another", ctx do
      {run, other} = {run(), run()}
      assert {:ok, first, :new} = open(run, "ask-1")
      assert {:ok, second, :new} = open(run, "ask-2")
      assert {:ok, third, :new} = open(other, "ask-1")

      assert :ok = RequestConfirmations.close(run, ["ask-1"], :settled)
      says!(ctx, "/deny #{second}", "Refused.")
      assert :ok = RequestConfirmations.close(run, :all, :over)
      # What was answered by then stays answered.
      for token <- [first, second], do: says!(ctx, "/confirm #{token}", @answered)
      says!(ctx, "/confirm #{third}", "Allowed once.")
    end

    test "is gone where its chat never got it", ctx do
      run = run()
      assert {:ok, token, :new} = open(run, "ask-1")
      assert :ok = RequestConfirmations.close(run, ["ask-1"], :unsent)
      assert :error = Confirmations.peek(token)
      assert told(ctx, "/confirm #{token}") =~ ": :unknown_token"
      assert {:ok, _another, :new} = open(run, "ask-1")
    end

    test "is no error while the channels are not at work", _ctx do
      run = run()
      assert :ok = Supervisor.terminate_child(FermixChannels.Supervisor, Confirmations)

      on_exit(fn ->
        assert {:ok, _} = Supervisor.restart_child(FermixChannels.Supervisor, Confirmations)
      end)

      assert {:error, :not_running} = open(run, "ask-1")
      assert :ok = RequestConfirmations.close(run, :all, :over)
    end
  end

  describe "a command without a token" do
    setup do
      %{repo: repo} = CueFixtures.start_repo("run_requests")
      %{cards: [repo: repo, now: ~U[2031-05-06 09:00:00.000000Z], scheduler: nil]}
    end

    test "answers the one request that waits", ctx do
      chat = "chat-#{System.unique_integer([:positive])}"
      assert {:ok, ended, :new} = open(run("telegram", chat), "ask-1")
      assert {:ok, _token, :new} = open(run("telegram", chat), "ask-2")
      says!(ctx, "/deny #{ended}", "Refused.", chat_id: chat)
      assert_received {:answer, _, %{decision_id: "ask-1"}}

      says!(ctx, "/always", "Nothing waiting in this chat offers Always allow.", chat_id: chat)
      says!(ctx, "/confirm", "Allowed once.", chat_id: chat)
      assert_received {:answer, _, %{decision_id: "ask-2"}}
      says!(ctx, "/confirm", "Nothing is waiting for your answer here.", chat_id: chat)
    end

    test "names each of several", ctx do
      chat = "chat-#{System.unique_integer([:positive])}"
      assert {:ok, first, :new} = open(run("telegram", chat), "ask-1", "d-1", @minute)
      assert {:ok, second, :new} = open(run("telegram", chat), "ask-1", "d-1", 2 * @minute)

      says!(
        ctx,
        "/confirm",
        """
        Several things are waiting for your answer here:
        - What a coding run asks /confirm #{first}
        - What a coding run asks /confirm #{second}
        Send the one you mean.\
        """,
        chat_id: chat
      )

      refute_received {:answer, _, _}
    end
  end

  test "an answer that the run did not get is said to be none", _ctx do
    for {reason, said} <- [
          already_resolved: @answered,
          changed_action: RunQuestion.said(:allow_once, {:error, :changed_action}),
          already_terminal: @over,
          outcome_unknown: RunQuestion.said(:allow_once, {:error, :outcome_unknown})
        ] do
      assert {:ok, token, :new} = open(run(), "ask-1")
      says!(%{runs: runs!({:error, reason})}, "/confirm #{token}", said)
      assert_received {:answer, _, _}
      says!(%{runs: runs!({:ok, %{}})}, "/confirm #{token}", @answered)
      refute_received {:answer, _, _}
    end
  end

  # No card of an app's stands for such a request, so none is told of its end.
  test "an app's own request to answer ends once the answer was said", ctx do
    test = self()

    for {runs, ends} <- [
          {ctx.runs, :completed},
          {runs!({:error, :already_resolved}), {:failed, :already_resolved}}
        ] do
      assert {:ok, token, :new} = open(run(), "ask-1")

      more = [
        defer_command_fn: fn -> fn ended -> send(test, {:said, {:ended, ended}}) end end,
        approval_resolution_fn: fn told -> send(test, {:said, {:card, told}}) end
      ]

      :ok = dispatch(%{runs: runs}, typed("/confirm #{token}"), more)

      for part <- [:text, :ended] do
        assert_receive {:said, said}, 10_000
        assert {^part, word} = said
        if part == :ended, do: assert(word == ends)
      end

      refute_received {:said, _}
    end
  end

  defp run(platform \\ "telegram", destination \\ "chat-pear") do
    id = "hr_pear#{System.unique_integer([:positive])}"
    %{run_id: id, platform: platform, destination: destination, thread: nil}
  end

  defp open(run, decision, digest \\ "d-1", window_ms \\ 30 * @minute) do
    request = %{decision_id: decision, digest: digest}
    RequestConfirmations.open(run, request, window_ms)
  end

  defp runs!(result) do
    spec = Supervisor.child_spec({Runs, {self(), result}}, id: make_ref())
    start_supervised!(spec)
  end

  # What the chat gets for what its owner types there.
  defp says!(ctx, text, said, from \\ []), do: assert(told(ctx, text, from) == said)

  defp told(ctx, text, from \\ []), do: said(ctx, typed(text, from))

  defp said(ctx, message) do
    _ = dispatch(ctx, message, cue_proposal_opts: ctx[:cards] || [])
    assert_receive {:said, {:text, said}}, 10_000
    said
  end

  defp dispatch(ctx, message, more) do
    test = self()

    context =
      Map.merge(
        %{
          conversation_key: {message.channel, message.chat_id, :root},
          authorization: authorized(message),
          harness_manager: ctx.runs
        },
        Map.new(more)
      )

    say = fn part ->
      send(test, {:said, part})
      :ok
    end

    with {:error, :unauthorized} <- Commands.dispatch(Commands.parse(message), say, context),
         do: :ok
  end

  # A phone's device is proved by its transport, which this stands in for.
  defp authorized(%{channel: "mobile"}), do: %Authorization{role: :operator, trust: :operator}

  defp authorized(message) do
    {:ok, authorization} =
      message |> Map.from_struct() |> Source.from_message() |> Authorizer.resolve()

    authorization
  end

  defp typed(text, from \\ []) do
    chat = Keyword.get(from, :chat_id, "chat-pear")

    Message.new!(%{
      id: "msg-#{System.unique_integer([:positive])}",
      content: text,
      sender: "pear",
      channel: Keyword.get(from, :channel, "telegram"),
      chat_id: chat,
      reply_target: chat,
      thread_ts: Keyword.get(from, :thread_ts),
      metadata: from |> Keyword.take([:caller]) |> Map.new() |> Map.put(:user_id, person(from))
    })
  end

  defp person(from), do: Keyword.get(from, :user_id, "owner-pear")
end
