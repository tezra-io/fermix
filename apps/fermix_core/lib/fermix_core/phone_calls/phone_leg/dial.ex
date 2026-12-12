defmodule FermixCore.PhoneCalls.PhoneLeg.Dial do
  @moduledoc """
  What one call asks the `fermix-sip` helper to place: the `dial` op's values,
  which `PhoneLeg.Protocol.dial/1` checks and writes.

  `server` is the carrier's signalling address (`host`, `port`, and
  `roots_pem` only for a stand-in carrier in a test), `stun` the
  address-discovery server or `nil`, `destination` and `caller_number` E.164
  numbers, `username` and `password` the carrier connection's, and
  `max_call_ms` the helper's own bound on the call from `trying`.

  The password is the connection's secret. It is left out of `inspect/1`, so
  a held dial prints without it in the leg's state, a status print or a crash
  report.
  """

  @enforce_keys [:server, :destination, :caller_number, :username, :password, :max_call_ms]
  @derive {Inspect, except: [:password]}
  defstruct [:server, :destination, :caller_number, :username, :password, :max_call_ms, stun: nil]

  @typedoc "An address the helper reaches: a host name or IP address, and a port."
  @type address :: %{host: String.t(), port: 1..65_535}

  @typedoc "The carrier's signalling address, with the roots a stand-in carrier is verified against."
  @type server :: %{
          required(:host) => String.t(),
          required(:port) => 1..65_535,
          optional(:roots_pem) => String.t()
        }

  @type t :: %__MODULE__{
          server: server(),
          stun: address() | nil,
          destination: String.t(),
          caller_number: String.t(),
          username: String.t(),
          password: String.t(),
          max_call_ms: pos_integer()
        }
end
