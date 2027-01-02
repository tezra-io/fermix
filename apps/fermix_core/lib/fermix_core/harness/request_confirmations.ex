defmodule FermixCore.Harness.RequestConfirmations do
  @moduledoc """
  Behaviour for the tokens with which a chat answers what a coding run of its own asks
  (`Harness.RunQuestion`): `/confirm <token>` and `/deny <token>`, the confirmation every other
  question of Fermix's in a chat has.

  The chats are `fermix_channels`', which `fermix_core` must never compile-depend on, so the
  implementation is injected by module through `config :fermix_core,
  :harness_request_confirmations`. Without one a request is answered in Code only.
  """

  @typedoc "A run, and the chat it is from, as the run's row has them."
  @type run :: %{
          run_id: String.t(),
          platform: String.t() | nil,
          destination: String.t() | nil,
          thread: String.t() | nil
        }

  @typedoc "What a token answers: this one request, as it was when the chat was asked."
  @type request :: %{decision_id: String.t(), digest: String.t()}

  @typedoc """
  Why a token answers nothing any more: its request waits no more while the run goes on
  (`:settled`), the run is over or is being stopped (`:over`), or the chat never got it
  (`:unsent`).
  """
  @type ended :: :settled | :over | :unsent

  @doc """
  A token that answers `request` once, for the next `window_ms` milliseconds, and only from the
  chat of `run` and from its owner. The same request has one: asked for again, it is `:existing`.
  """
  @callback open(run(), request(), window_ms :: pos_integer()) ::
              {:ok, token :: String.t(), :new | :existing} | {:error, term()}

  @doc """
  The tokens of these requests (`decision_id`) of `run`, or of all it has, answer nothing any
  more. Whoever sends one later is told why, but for one the chat never got.
  """
  @callback close(run(), [String.t()] | :all, ended()) :: :ok
end
