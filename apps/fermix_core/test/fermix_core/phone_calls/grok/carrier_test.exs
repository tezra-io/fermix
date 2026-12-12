defmodule FermixCore.PhoneCalls.Grok.CarrierTest do
  @moduledoc """
  What the phone leg's events mean on a Grok call (`PhoneCalls.Grok.Carrier`):
  before `trying` the create's answer, proving nothing was dialed only where
  the leg proves it; after it the seam's events, closing the session only
  where the carrier confirmed the end. Pure; every id and word is invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.Grok.Carrier

  @session "grok_invented_1"

  defp failed(reason, status, sent \\ true),
    do: %{sent: sent, status: status, reason: reason, detail: "words"}

  describe "before trying" do
    test "only a request that never left, or a leg gone before its dial, placed nothing" do
      assert Carrier.unplaced({:failed, failed(:unreachable, nil, false)}, true) ==
               {:not_sent, {:carrier, :unreachable}}

      assert Carrier.unplaced({:down, {:crashed, :no_hello}}, false) ==
               {:not_sent, {:phone_leg_down, {:crashed, :no_hello}}}

      assert Carrier.unplaced({:down, :not_dialed}, false) ==
               {:not_sent, {:phone_leg_down, :not_dialed}}

      assert Carrier.unplaced({:down, {:crashed, {:exited, 1}}}, true) ==
               {:unknown, {:phone_leg_down, {:crashed, {:exited, 1}}}}

      assert Carrier.unplaced({:failed, failed(:rejected, 403)}, true) ==
               {:unknown, {:carrier, :rejected}}

      assert Carrier.unplaced({:ended, %{by: :local, acknowledged: true, duration_ms: 0}}, true) ==
               {:unknown, {:ended_before_trying, :local}}
    end
  end

  describe "a failure after trying" do
    test "the carrier's final answer proves no call: call_failed, then a confirmed close" do
      for {reason, status} <- [rejected: 404, unauthorized: 407, unreachable: nil] do
        assert [{:call_failed, failure}, {:session_closed, closed}] =
                 Carrier.failed(@session, failed(reason, status), 12.5)

        assert failure.session_id == @session
        assert closed == %{reason: "call_failed", seconds: 12.5, event_id: nil}
      end
    end

    # The design's row (M108 §08): busy or declined ends the call as nobody
    # answering does, with nothing agreed. The carrier's signalling says which.
    test "a busy line or a declined call is the confirmed end alone, never call_failed" do
      for {status, word} <- [{486, "busy"}, {600, "busy"}, {603, "declined"}] do
        assert Carrier.failed(@session, failed(:rejected, status), 4.5) ==
                 [{:session_closed, %{reason: word, seconds: 4.5, event_id: nil}}]
      end

      for status <- [403, 404, 480, 487, 503, 604] do
        assert [{:call_failed, %{code: code}}, {:session_closed, %{reason: "call_failed"}}] =
                 Carrier.failed(@session, failed(:rejected, status), 0)

        assert code == Integer.to_string(status)
      end
    end

    # A failure the helper found itself, with no answer in the carrier's
    # words: it names which in the seam's words, quotes nothing (the helper's
    # own description is no one's words), and closes nothing, since the
    # carrier never said the call is gone.
    test "no final answer, a lost connection or audio it could not carry: named, closing nothing" do
      for {reason, word} <- [
            no_answer_from_carrier: "carrier_unanswered",
            connection_lost: "carrier_connection_lost",
            srtp_not_agreed: "encryption_not_agreed",
            media_not_agreed: "audio_not_agreed"
          ] do
        assert Carrier.failed(@session, failed(reason, nil), 3) ==
                 [
                   {:call_failed,
                    %{
                      session_id: @session,
                      reason: word,
                      code: nil,
                      message: nil,
                      param: nil,
                      event_id: nil
                    }}
                 ]
      end
    end

    # A refusal is the carrier's final answer, its words its own: the status,
    # then its reason phrase, and no word of the helper's.
    test "the carrier's words keep its status before them, and nothing is invented" do
      assert [{:call_failed, %{code: "403", message: "403 Forbidden D35"} = refused} | _closed] =
               Carrier.failed(@session, %{failed(:rejected, 403) | detail: "Forbidden D35"}, 0)

      refute Map.has_key?(refused, :reason)

      assert [{:call_failed, %{code: "480", message: "480"}} | _closed] =
               Carrier.failed(@session, %{failed(:rejected, 480) | detail: ""}, 0)

      assert [{:call_failed, %{code: nil, message: "Unauthorized"}} | _closed] =
               Carrier.failed(@session, %{failed(:unauthorized, nil) | detail: "Unauthorized"}, 0)
    end
  end

  describe "an end" do
    test "closes the session only where the carrier confirmed it" do
      assert Carrier.closed_reason(%{by: :remote, acknowledged: true}, nil) == "remote_hangup"

      assert Carrier.closed_reason(%{by: :local, acknowledged: true}, "close_requested") ==
               "close_requested"

      assert Carrier.closed_reason(%{by: :local, acknowledged: true}, "no_media") == "no_media"
      assert Carrier.closed_reason(%{by: :limit, acknowledged: true}, nil) == "expired"
      assert Carrier.closed_reason(%{by: :local, acknowledged: false}, "close_requested") == nil
      assert Carrier.closed_reason(%{by: :limit, acknowledged: false}, nil) == nil
      assert Carrier.closed_reason(%{by: :connection_lost, acknowledged: false}, nil) == nil
    end
  end

  # A refused key is the phone's answer, not a vendor's words: its reason is
  # the error's type, and it carries no message or code a row could keep.
  test "keys: acknowledged under the press's id, refused in the keypad's shape" do
    assert Carrier.key_sent("k3", "7") ==
             {:dtmf_sent, %{key: "7", client_event_id: "k3", event_id: nil}}

    assert Carrier.key_failed("k4", :call_ended) ==
             {:vendor_error,
              %{
                type: "key_failed:call_ended",
                code: nil,
                message: nil,
                param: nil,
                client_event_id: "k4",
                event_id: nil
              }}
  end
end
