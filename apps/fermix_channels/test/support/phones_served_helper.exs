defmodule FermixChannels.Test.PhonesServed do
  @moduledoc """
  A device transport that serves phones, for a test of what is sent, pushed
  or offered to one (`Mobile.Supervisor.serving_phones?/1`).

  Phones are served while the phone channel's switch is on and the subtree
  runs. `start!/1` gives both: the running config's switch, put back when the
  test ends (the test config pins it off), and a process registered under the
  subtree's name, which is all `running?/1` reads. Stopping that process
  (`stop_supervised/1` of the id) leaves a channel that is on and not
  running. A module that uses it is `async: false`: the switch is the
  application's.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias FermixChannels.Mobile.Supervisor, as: MobileSupervisor

  @spec start!(atom()) :: :ok
  def start!(id \\ :phone_subtree) when is_atom(id) do
    :ok = switch_on!()

    start_supervised!(%{
      id: id,
      start: {Agent, :start_link, [fn -> id end, [name: MobileSupervisor]]}
    })

    :ok
  end

  @doc "Turns the phone channel's switch on in the running config until the test ends."
  @spec switch_on!() :: :ok
  def switch_on!, do: switch!(true)

  @doc """
  Turns the phone channel's switch off in the running config until the test
  ends, so a test of what happens while it is off says so rather than leaning
  on the test config's.
  """
  @spec switch_off!() :: :ok
  def switch_off!, do: switch!(false)

  defp switch!(enabled) do
    before = Application.get_env(:fermix_channels, :mobile, [])
    on_exit(fn -> Application.put_env(:fermix_channels, :mobile, before) end)
    Application.put_env(:fermix_channels, :mobile, Keyword.put(before, :enabled, enabled))
  end
end
