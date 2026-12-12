defmodule FermixCore.PhoneCalls.CallTransportRulesTest do
  @moduledoc """
  The rules every transport of the seam shares (`PhoneCalls.CallTransport`):
  whether the composition root wired a transport to send at all, what an
  API key sent as a bearer token can be, how a hangup's answer is taken in,
  and whether another hangup follows it. Pure; every key is invented.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.OpenAILive

  @vendor %{message: "Session is not active.", code: nil, type: nil}
  @nothing %{message: nil, code: nil, type: nil}

  describe "wired/1" do
    test "a refused wiring sends nothing, in the refusal's own words; any other wiring may send" do
      assert CallTransport.wired(refused: :test_build) == {:error, {:not_sent, :test_build}}

      assert CallTransport.wired(refused: {:eval_origin, :not_honoured}, base_url: "x") ==
               {:error, {:not_sent, {:eval_origin, :not_honoured}}}

      assert CallTransport.wired([]) == :ok
      assert CallTransport.wired(base_url: "http://127.0.0.1:9") == :ok
    end
  end

  describe "sendable_api_key?/1" do
    test "a bearer token is printable ASCII with no space" do
      for key <- ["sk-proj-Invented_0123-xyz", "xai-Invented0123", "a"] do
        assert CallTransport.sendable_api_key?(key), inspect(key)
      end

      for key <- [
            "sk-invented\n",
            "sk-invented ",
            "sk invented",
            "sk-\tinvented",
            "sk-invénted",
            ""
          ] do
        refute CallTransport.sendable_api_key?(key), inspect(key)
      end

      refute CallTransport.sendable_api_key?(nil)
      refute CallTransport.sendable_api_key?(:sk_invented)
    end
  end

  describe "hangup_again?/1" do
    test "accepted, or nothing left to end, is followed by none; any failure is" do
      for answer <- [:ok, {:ok, :accepted}, {:ok, {:already_ended, 404, @vendor}}] do
        refute CallTransport.hangup_again?(answer), inspect(answer)
      end

      for answer <- [
            {:error, {:rejected, 400, @vendor}},
            {:error, {:unknown, {:transport, :timeout}}},
            {:error, {:unknown, :bridge_timeout}},
            {:error, {:unknown, {:bridge_down, :killed}}},
            {:error, {:not_sent, :test_build}},
            {:error, {:not_sent, {:cleanup_not_counted, :timeout}}}
          ] do
        assert CallTransport.hangup_again?(answer), inspect(answer)
      end
    end

    # GPT-Live's hangup reads one answer of the rule's kinds from whatever
    # came back: every status with the vendor's envelope, with a page and
    # with nothing, and every way the request can fail to answer.
    test "is decided for every answer GPT-Live's hangup can read" do
      bodies = [~s({"error":{"message":"Session is not active."}}), "<html>a page</html>", ""]

      responses =
        for status <- 100..599,
            body <- bodies,
            do: {:ok, %Req.Response{status: status, body: body}}

      failures = [
        {:error, {:not_sent, %Req.TransportError{reason: :econnrefused}}},
        {:error, {:not_sent, %RuntimeError{message: "unable to provide a connection"}}},
        {:error, {:unknown, %Req.TransportError{reason: :timeout}}},
        {:error, {:unknown, %RuntimeError{message: "invented"}}}
      ]

      for answer <- responses ++ failures do
        read = OpenAILive.classify_hangup(answer, ["sk-invented-phone-key"])
        assert CallTransport.hangup_answer(read) == read
        assert is_boolean(CallTransport.hangup_again?(read))
      end
    end
  end

  describe "hangup_answer/1 and cleanup_answer/1" do
    test "an answer of the seam is taken as it is" do
      failures = [
        {:error, {:rejected, 409, @vendor}},
        {:error, {:unknown, {:http_status, 504, @vendor}}},
        {:error, {:unknown, :bridge_timeout}},
        {:error, {:not_sent, {:invalid, :api_key}}}
      ]

      for answer <-
            [{:ok, :accepted}, {:ok, {:already_ended, nil, @nothing}}] ++ failures do
        assert CallTransport.hangup_answer(answer) == answer
      end

      for answer <- [:ok | failures] do
        assert CallTransport.cleanup_answer(answer) == answer
      end
    end

    # A transport that answers outside the seam has a defect, and what became
    # of its request is not known: its sender reads it as unknown, by its
    # codes alone, and goes on.
    test "an answer outside the seam is unknown, by its codes alone, and logged as an error" do
      words = "the vendor's own words"

      for {read, answer, shape} <- [
            {&CallTransport.hangup_answer/1, {:error, :timeout}, {:error, :timeout}},
            {&CallTransport.hangup_answer/1, :ok, :ok},
            {&CallTransport.hangup_answer/1, {:error, {:closed, :tcp, words}},
             {:error, {:closed, :tcp, :redacted}}},
            {&CallTransport.hangup_answer/1, {:error, {:rejected, words, @vendor}},
             {:error, {:rejected, :redacted, :redacted}}},
            {&CallTransport.cleanup_answer/1, {:error, :timeout}, {:error, :timeout}},
            {&CallTransport.cleanup_answer/1, {:ok, :accepted}, {:ok, :accepted}},
            {&CallTransport.cleanup_answer/1, nil, nil}
          ] do
        log =
          capture_log(fn ->
            assert read.(answer) == {:error, {:unknown, {:unexpected_answer, shape}}}
          end)

        assert log =~ "[error]"
        assert log =~ "outside the transport seam"
        refute log =~ words
        assert CallTransport.hangup_again?(read.(answer))
      end
    end
  end
end
