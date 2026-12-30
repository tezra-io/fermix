defmodule FermixTestSupport.AppSettings do
  @moduledoc """
  Puts the applications' settings back as they were when a test began.

  A save of the settings, or applying a snapshot of them, writes every section into
  application environment. A list of keys to restore, kept by hand, misses the ones
  it does not name, and every later test in the VM then runs on what was left: whether
  the engine needs a restart, for one, is read off all of them.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  @apps [:fermix_core, :fermix_channels, :fermix_web]

  @doc """
  All of them, once the test is over: `setup {FermixTestSupport.AppSettings,
  :restore_on_exit}`, before any other `setup` of the module.
  """
  @spec restore_on_exit(map()) :: :ok
  def restore_on_exit(context) when is_map(context) do
    before = for app <- @apps, do: {app, Application.get_all_env(app)}
    on_exit(fn -> Enum.each(before, &restore/1) end)
  end

  defp restore({app, entries}) do
    for {key, _value} <- Application.get_all_env(app),
        not Keyword.has_key?(entries, key),
        do: Application.delete_env(app, key)

    for {key, value} <- entries, do: Application.put_env(app, key, value)
  end
end
