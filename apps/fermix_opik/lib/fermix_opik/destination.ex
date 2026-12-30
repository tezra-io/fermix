defmodule FermixOpik.Destination do
  @moduledoc """
  A place closed traces are sent to: Opik (`FermixOpik.Client`) or Arize Phoenix
  (`FermixOpik.ArizePhoenix.Client`).

  Every destination receives the same closed trace (`FermixOpik.Aggregation`'s
  `%{trace: map, spans: [map]}`) and translates it, if it needs to, on its own
  side. Each runs in its own `FermixOpik.Sender`, so one destination being slow,
  down or refusing never touches another's deliveries.
  """

  @doc """
  Send one closed trace with the destination's client config.

  Returns `:ok` once the destination holds the trace, `{:error, reason}`
  otherwise (logged by the client). Never raises on a reply or transport failure.
  """
  @callback send_trace(config :: map(), closed :: FermixOpik.Aggregation.closed()) ::
              :ok | {:error, term()}
end
