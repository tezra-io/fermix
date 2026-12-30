defmodule FermixCore.ComputerUse.HelperFetch do
  @moduledoc """
  Fetches this build's screen helper once the engine answers, when a feature
  that needs it is on and this home has not got it: what an upgrade to a build
  with a newer helper leaves a home in.

  It starts after the control socket, which waits for none of it. `fermix
  upgrade` gives a new version ten seconds to answer there before it goes back
  to the old one, and a slow line takes longer than that for the helper.

  Until the helper is here, what needs it stays off, as on any home without it.
  Nothing restarts once it is: computer use and the recorder ask for the helper
  each time (`ComputerUse.ready?/0`, `ComputerHistory.Controller`'s tick), and
  this task tells the two that would not ask: `HelperActions`, which reads what
  a helper offers at its own start, and the reporter of what a linked computer
  offers its server.

  `:temporary`: a fetch that fails is logged and tried again at the next start,
  or by Install in Settings, and a crash restarts nothing after it.

  Seams: `:wanted?`, `:installer` and `:timeout_ms`
  (`ComputerUse.ensure_sidecar_installed/1`), `:read` (0-arity, what the
  installed helper offers), `:actions` (the `HelperActions` told) and
  `:offers_changed` (0-arity).
  """

  use Task, restart: :temporary

  require Logger

  alias FermixCore.ComputerHistory
  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerUse
  alias FermixCore.ComputerUse.Capabilities
  alias FermixCore.ComputerUse.HelperActions

  @spec start_link(keyword()) :: {:ok, pid()}
  def start_link(opts) when is_list(opts), do: Task.start_link(__MODULE__, :run, [opts])

  @doc "Fetches the helper if it is wanted and missing, and tells who offers it once it is here."
  @spec run(keyword()) :: :ok
  def run(opts \\ []) when is_list(opts) do
    fetch =
      opts
      |> Keyword.take([:installer, :timeout_ms])
      |> Keyword.put(:wanted?, Keyword.get_lazy(opts, :wanted?, &wanted?/0))

    case ComputerUse.ensure_sidecar_installed(fetch) do
      :installed -> announce(opts)
      _none_came -> :ok
    end
  end

  # The one helper serves both.
  defp wanted?, do: ComputerUse.enabled?() or ComputerHistory.operative?()

  # What it offers first: the offers sent to a server carry that reading.
  defp announce(opts) do
    actions = Keyword.get(opts, :actions, HelperActions)

    case Keyword.get(opts, :read, &Capabilities.read/0).() do
      {:ok, reading} ->
        :ok = HelperActions.record(reading, actions)

      {:error, reason} ->
        Logger.warning(
          "computer_use: the helper just fetched did not say which actions it offers, so the " <>
            "tool's offer stays as it was: #{inspect(reason)}"
        )
    end

    Keyword.get(opts, :offers_changed, &Switches.offers_changed/0).()
  end
end
