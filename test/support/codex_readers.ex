defmodule FermixTestSupport.CodexReaders do
  @moduledoc """
  A place for the calling test's own Codex readers
  (`FermixCore.Coding.Executor.CodexReader`), which outlive the read that
  started them. Started after the test's worker, they stop before it. They wait
  a minute for each reply, longer than a busy runner makes a stand-in take.
  """
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @doc "The options that send a test's Codex reads to readers of its own."
  @spec start!() :: keyword()
  def start! do
    active = :"codex_readers_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    child = Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
    [active: active, readers: start_supervised!(child), reply_ms: 60_000]
  end
end
