defmodule FermixCore.PhoneCalls.CallTransportRulesTest do
  @moduledoc """
  The rules every transport of the seam shares (`PhoneCalls.CallTransport`):
  whether the composition root wired a transport to send at all, and what
  an API key sent as a bearer token can be. Pure; every key is invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.CallTransport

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
end
