defmodule FermixCore.Trace.FileServerTest do
  @moduledoc """
  Every event the engine traces passes through `Trace`, which opens a file for
  each new day and record type and runs a retention pass at its start and every
  hour. None of that asks the VM's one file server, which runs every `File`
  call to its end in turn: Trace's calls queued there behind every other file
  call in the VM, and on a slow runner a test's `:sys.get_state` on Trace ran
  out while they waited. async: false: it watches that VM-wide server
  (`FermixTestSupport.FileServerCalls`).
  """
  use ExUnit.Case, async: false

  alias FermixCore.Trace
  alias FermixCore.Trace.Retention
  alias FermixTestSupport.FileServerCalls
  alias FermixTestSupport.SafeRm

  @today ~D[2026-10-30]
  @types [:llm_call, :tool_exec, :agent_event, :channel_msg, :error, :sandbox_event]

  test "a retention pass that lists, sizes and removes asks the file server nothing" do
    base = SafeRm.make_tmp_dir!("trace-retention-file-server")
    on_exit(fn -> SafeRm.rm_rf!(base) end)
    expired = day!(base, ~D[2026-09-01], ["llm_call.jsonl"])
    kept = day!(base, ~D[2026-10-28], ["llm_call.jsonl", "llm_call.bodies.jsonl"])

    {{bodies, days}, requests} =
      FileServerCalls.requests(fn ->
        {Retention.prune_bodies(base, @today), Retention.prune(base, @today)}
      end)

    assert requests == []
    assert bodies == %{removed: [~D[2026-10-28]], refused: []}
    assert days == %{removed: [~D[2026-09-01]], refused: []}
    refute File.exists?(expired)
    assert File.ls!(kept) == ["llm_call.jsonl"]
  end

  test "a Trace started on a folder not made yet, its first pass and a record of each type, ask the file server nothing" do
    dir = SafeRm.make_tmp_dir!("trace-file-server")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    base = Path.join(dir, "traces")
    name = :"trace_file_server_#{System.unique_integer([:positive])}"

    {_state, requests} =
      FileServerCalls.requests(fn ->
        start_supervised!({Trace, base_dir: base, name: name, today: fn -> @today end})
        for type <- @types, do: Trace.record(type, "main", %{n: 1}, server: name)
        :sys.get_state(name)
      end)

    assert requests == []

    for type <- @types do
      assert File.read!(Path.join([base, Date.to_iso8601(@today), "#{type}.jsonl"])) =~ ~s("n":1)
    end
  end

  defp day!(base, date, names) do
    dir = Path.join(base, Date.to_iso8601(date))
    File.mkdir_p!(dir)
    for name <- names, do: File.write!(Path.join(dir, name), "{}\n")
    dir
  end
end
