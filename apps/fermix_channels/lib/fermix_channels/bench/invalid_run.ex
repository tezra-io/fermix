defmodule FermixChannels.Bench.InvalidRun do
  @moduledoc """
  Raised when a benchmark run measured something other than the turns its
  scenario defines, so no number it took can be trusted. `reason` names what
  went wrong and `detail` says what was seen:

    * `:no_reply`: the turn ended, or the wait for it ran out, before it sent
      a reply;
    * `:send_rejected`: the channel refused the reply's send;
    * `:wrong_reply`: the reply was not the scenario's (an empty completion
      reaches the channel as the queue's retry text, so it lands here too);
    * `:no_terminal_outcome`: the turn's task ended without reporting one;
    * `:wrong_outcome`: the outcome was not the scenario's;
    * `:turn_crashed`: the turn's task exited abnormally;
    * `:durable_write_dropped`: the store took no durable write for a row;
    * `:durable_write_failed`: a row's durable write failed on every attempt;
    * `:durable_rows_unreadable`: the database does not hold the turn's rows;
    * `:shape`: a pass's stages or counts are not its scenario's;
    * `:timeout`: a wait reached the bound on a turn that hangs.
  """

  @type reason ::
          :no_reply
          | :send_rejected
          | :wrong_reply
          | :no_terminal_outcome
          | :wrong_outcome
          | :turn_crashed
          | :durable_write_dropped
          | :durable_write_failed
          | :durable_rows_unreadable
          | :shape
          | :timeout

  defexception [:scenario, :reason, :detail]

  @impl true
  def message(%__MODULE__{scenario: scenario, reason: reason, detail: detail}),
    do: "#{scenario}: invalid run (#{reason}): #{detail}"
end
