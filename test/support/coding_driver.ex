defmodule FermixTestSupport.CodingDriver do
  @moduledoc "Disposable execution computer with a real worker and a deterministic native event stream."
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias FermixCore.Coding.WorkerManager

  @spec options() :: keyword()
  def options do
    registry = :"code_streams_#{System.unique_integer([:positive])}"
    active = :"code_active_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    start_supervised!({Registry, keys: :unique, name: active})

    sessions =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())
      )

    tails =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one, max_children: 64},
          id: make_ref()
        )
      )

    worker = start_supervised!({WorkerManager, name: nil})

    [
      registry: registry,
      active: active,
      sessions: sessions,
      tails: tails,
      worker: worker,
      prepare: &prepare/3,
      total_memory_bytes: 2_147_483_648
    ]
  end

  @spec prepare(map(), map(), keyword()) :: {:ok, map()}
  def prepare(task, _request, _opts) when is_map(task) do
    # The only output before Send is the native conversation identity.
    # The two reads hold the real child without a sleep or a timeout.
    script = ~S"""
    set -eu
    printf '%s\n' opened >> starts
    IFS= read -r open
    printf '%s\n' '{"type":"bound","native_id":"session-A"}'
    IFS= read -r prompt
    printf '%s\n' '{"type":"item","kind":"progress","text":"Testing"}'
    printf '%s\n' '{"type":"decision","ref":"link-1","kind":"command","title":"Run tests","detail":"make test","choices":[{"id":"yes","kind":"allow_once","label":"Allow once"},{"id":"no","kind":"deny","label":"Deny"}]}'
    IFS= read -r answer
    printf '%s\n' "$answer" >> answers
    printf '%s\n' '{"type":"resolved","ref":"link-1"}'
    printf '%s\n' '{"type":"item","kind":"usage","output":41,"reasoning":11,"scope":"turn","token":"secret"}'
    printf '%s\n' '{"type":"result","outcome":"completed","text":"Checked"}'
    """

    script =
      if task[:spec_id] || task[:native_id],
        do:
          String.replace(
            script,
            "IFS= read -r prompt",
            "IFS= read -r prompt\nprintf '%s' \"$prompt\" > build-input"
          ),
        else: script

    {:ok, %{program: "/bin/sh", argv: ["-c", script], env: %{"LANG" => "C"}, cwd: task.cwd}}
  end

  @spec request(map(), String.t(), map()) :: map()
  def request(scope, op, attrs \\ %{}) do
    base = %{
      "type" => "coding_" <> op,
      "coding_v" => 1,
      "request_id" => "r_#{System.unique_integer([:positive])}",
      "executor_id" => scope.executor_id,
      "binding_revision" => scope.binding_revision
    }

    if Map.has_key?(attrs, "expected_rev") do
      Map.merge(Map.put(base, "action_window", scope.window), attrs)
    else
      Map.merge(base, attrs)
    end
  end
end
