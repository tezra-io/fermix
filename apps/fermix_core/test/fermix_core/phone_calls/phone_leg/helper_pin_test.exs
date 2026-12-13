defmodule FermixCore.PhoneCalls.PhoneLeg.HelperPinTest do
  # M108: every release tree carries the fermix-sip build this pin names, and
  # the leg refuses a helper whose `hello` declares another protocol than the
  # one it speaks. A pin bump to a helper this engine would refuse fails here,
  # not on every phone call.
  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.PhoneLeg.Protocol
  alias FermixCore.Release.SipHelper

  @targets ~w(linux_aarch64 linux_x86_64 macos_aarch64 macos_x86_64)

  test "the pinned helper speaks the protocol the phone leg speaks" do
    assert SipHelper.read_pin!()["protocol_version"] == Protocol.protocol_version()
  end

  test "the pin names one fermix-sip release, its four targets and its notices" do
    pin = SipHelper.read_pin!()

    assert pin["repository"] == "tezra-io/fermix-sip"
    assert pin["tag"] == "v" <> pin["version"]
    assert pin["targets"] |> Map.keys() |> Enum.sort() == @targets

    for target <- @targets do
      asset = "fermix-sip-" <> String.replace(target, "_", "-", global: false)
      assert pin["targets"][target]["asset"] == asset
      assert pin["targets"][target]["sha256"] =~ ~r/\A[0-9a-f]{64}\z/
    end

    assert pin["notices"]["asset"] == "fermix-sip-THIRD-PARTY-NOTICES.txt"
    assert pin["notices"]["sha256"] =~ ~r/\A[0-9a-f]{64}\z/
  end
end
