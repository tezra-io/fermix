defmodule FermixCore.Delivery.ChannelSendTest do
  # The retry/rescue loop is exercised end-to-end through the Jobs.Delivery
  # delegation tests; this covers the new public surface directly.
  use ExUnit.Case, async: true

  alias FermixCore.Delivery.ChannelSend
  alias FermixTestSupport.WatchedProcess

  defmodule OkAdapter do
    def send_message(_destination, _text, _opts), do: :ok
  end

  defmodule FailAdapter do
    def send_message(_destination, _text, _opts), do: {:error, :permanent}
  end

  defmodule MediaAdapter do
    def send_message(_destination, _text, _opts), do: :ok

    def send_media(destination, part, opts) do
      send(self(), {:media_sent, destination, part, opts})
      Process.get(:media_result, :ok)
    end
  end

  defmodule FlakyMediaAdapter do
    def send_message(_destination, _text, _opts), do: :ok

    def send_media(_destination, _part, _opts) do
      attempts = Process.get(:media_attempts, 0) + 1
      Process.put(:media_attempts, attempts)
      # The exact Finch pool-checkout signature `HttpClient.connection_unavailable?/1`
      # classifies as transient; it fires before any byte reaches the channel.
      {:error, %RuntimeError{message: "unable to provide a connection during checkout timeout"}}
    end
  end

  defmodule ProposalAdapter do
    def send_message(_destination, _text, _opts), do: {:error, :wrong_path}

    def send_proposal(target, text, token) do
      send(self(), {:proposal_sent, target, text, token})
      :ok
    end
  end

  describe "send/5" do
    test "resolves an injected adapter and passes send_opts through" do
      assert :ok = ChannelSend.send("telegram", "c1", "hi", [thread_ts: "9"], adapter: OkAdapter)
    end

    test "fails fast on a non-transient error with a single attempt" do
      assert {:error, :permanent} =
               ChannelSend.send("telegram", "c1", "hi", [],
                 adapter: FailAdapter,
                 delivery_max_attempts: 1
               )
    end

    test "reports an unsupported platform when no adapter is configured" do
      assert {:error, {:unsupported_delivery_platform, "telegram"}} =
               ChannelSend.send("telegram", "c1", "hi", [], channels: %{})
    end

    test "the proposal dispatch routes through send_proposal/3 with the target map" do
      assert :ok =
               ChannelSend.send("telegram", "c1", "proposal text", [],
                 adapter: ProposalAdapter,
                 dispatch: {:send_proposal, "TOK12345"}
               )

      assert_received {:proposal_sent, %{chat_id: "c1"}, "proposal text", "TOK12345"}
    end

    test "the proposal dispatch refuses an adapter without send_proposal/3" do
      assert {:error, {:invalid_delivery_adapter, OkAdapter}} =
               ChannelSend.send("telegram", "c1", "proposal text", [],
                 adapter: OkAdapter,
                 dispatch: {:send_proposal, "TOK12345"}
               )
    end
  end

  describe "send_media/5" do
    @part %{kind: :image, path: "/tmp/preview.png", filename: "preview.png"}

    test "hands the part, destination and send opts to the adapter verbatim" do
      assert :ok =
               ChannelSend.send_media("telegram", "c1", @part, [message_thread_id: "77"],
                 adapter: MediaAdapter
               )

      assert_received {:media_sent, "c1", part, opts}
      assert part == @part
      assert Keyword.fetch!(opts, :message_thread_id) == "77"
    end

    test "refuses an adapter that cannot send media instead of degrading to text" do
      assert {:error, {:invalid_delivery_adapter, OkAdapter}} =
               ChannelSend.send_media("telegram", "c1", @part, [], adapter: OkAdapter)
    end

    test "reports an unsupported platform when no adapter is configured" do
      assert {:error, {:unsupported_delivery_platform, "telegram"}} =
               ChannelSend.send_media("telegram", "c1", @part, [], channels: %{})
    end

    test "fails fast on a non-transient channel error — an upload is never repeated" do
      Process.put(:media_result, {:error, {:http_status, 400}})

      assert {:error, {:http_status, 400}} =
               ChannelSend.send_media("telegram", "c1", @part, [],
                 adapter: MediaAdapter,
                 delivery_max_attempts: 3,
                 delivery_backoff_ms: 0
               )

      assert_received {:media_sent, "c1", _part, _opts}
      refute_received {:media_sent, _destination, _part, _opts}
    end

    test "retries the connection-unavailable error up to the ceiling" do
      Process.put(:media_attempts, 0)

      assert {:error, %RuntimeError{}} =
               ChannelSend.send_media("telegram", "c1", @part, [],
                 adapter: FlakyMediaAdapter,
                 delivery_max_attempts: 3,
                 delivery_backoff_ms: 0
               )

      assert Process.get(:media_attempts) == 3
    end
  end

  describe "resolve_adapter/2" do
    test "prefers an explicit adapter" do
      assert {:ok, OkAdapter} = ChannelSend.resolve_adapter("telegram", adapter: OkAdapter)
    end

    test "reads the channels map by platform" do
      assert {:ok, OkAdapter} =
               ChannelSend.resolve_adapter("telegram", channels: %{"telegram" => OkAdapter})
    end

    # A keyword-shaped channel table is read by the platform's atom, so a
    # platform with no atom clause would be "unsupported" there while the map
    # shape delivered to it.
    test "reads a keyword channels table by the platform's atom, iMessage included" do
      assert {:ok, OkAdapter} =
               ChannelSend.resolve_adapter("imessage", channels: [imessage: OkAdapter])

      assert {:ok, OkAdapter} =
               ChannelSend.resolve_adapter("signal", channels: [signal: OkAdapter])
    end

    test "rejects an adapter lacking send_message/3" do
      assert {:error, {:invalid_delivery_adapter, Enum}} =
               ChannelSend.resolve_adapter("telegram", adapter: Enum)
    end
  end

  describe "with_timeout/2" do
    test "returns the function result inline for a zero timeout" do
      assert :done = ChannelSend.with_timeout(0, fn -> :done end)
    end

    test "returns the function result within the timeout" do
      assert {:ok, 42} = ChannelSend.with_timeout(1_000, fn -> {:ok, 42} end)
    end

    test "returns a timeout error when the function overruns" do
      assert {:error, :delivery_timeout} =
               ChannelSend.with_timeout(20, fn -> Process.sleep(500) end)
    end

    test "returns a crash error when the function raises" do
      assert {:error, {:delivery_crashed, _reason}} =
               ChannelSend.with_timeout(1_000, fn -> raise "boom" end)
    end

    # A caller killed mid-send (a supervisor shutdown, a `:rest_for_one`
    # restart) must take its send with it: an orphaned send has no watchdog
    # left and can land after its caller's state was reset (REMIND-2).
    test "the send process dies with its caller" do
      test_pid = self()

      caller =
        spawn(fn ->
          ChannelSend.with_timeout(60_000, fn ->
            send(test_pid, {:send_pid, self()})
            Process.sleep(:infinity)
          end)
        end)

      assert_receive {:send_pid, send_pid}
      on_exit(fn -> Process.exit(send_pid, :kill) end)
      ref = WatchedProcess.monitor!(send_pid)

      Process.exit(caller, :shutdown)

      assert_receive {:DOWN, ^ref, :process, ^send_pid, :shutdown}
    end

    # Regression test: the watchdog used to kill the send and flush with a
    # zero timeout, so the killed send's :DOWN usually arrived afterwards and
    # sat in the caller's mailbox. A caller that traps exits must also never
    # keep the link's {:EXIT, ...} message. The test waits for the timed-out
    # send to be dead before the caller reads its mailbox.
    test "regression: nothing of a finished send is left in a trapping caller's mailbox" do
      test_pid = self()

      caller =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          returned = ChannelSend.with_timeout(1_000, fn -> :ok end)

          timed_out =
            ChannelSend.with_timeout(500, fn ->
              send(test_pid, {:send_pid, self()})
              Process.sleep(:infinity)
            end)

          receive do
            :continue -> :ok
          end

          crashed = ChannelSend.with_timeout(1_000, fn -> raise "boom" end)
          {:messages, left} = Process.info(self(), :messages)
          send(test_pid, {:results, [returned, timed_out, crashed], left})
        end)

      on_exit(fn -> Process.exit(caller, :kill) end)

      assert_receive {:send_pid, send_pid}
      ref = Process.monitor(send_pid)
      assert_receive {:DOWN, ^ref, :process, ^send_pid, _reason}
      send(caller, :continue)

      assert_receive {:results, [returned, timed_out, crashed], left}
      assert returned == :ok
      assert timed_out == {:error, :delivery_timeout}
      assert {:error, {:delivery_crashed, _reason}} = crashed
      assert left == []
    end
  end
end
