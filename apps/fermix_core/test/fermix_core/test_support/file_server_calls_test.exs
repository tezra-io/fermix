defmodule FermixTestSupport.FileServerCallsTest do
  @moduledoc """
  `FermixTestSupport.FileServerCalls` holds shared helpers to working outside
  the VM's one file server, so its empty count has to mean nothing was sent:
  it sees a plain `File` call from the test and from a process the test
  started, keeps it whatever the test does to its mailbox, and does not count
  a call run in the caller. A probe whose caller dies first must not stay on
  the server. async: false: it watches that VM-wide server.
  """
  use ExUnit.Case, async: false

  alias FermixTestSupport.FileServerCalls
  alias FermixTestSupport.SafeRm

  @arrival 10_000

  setup do
    dir = SafeRm.make_tmp_dir!("file-server-calls")
    on_exit(fn -> SafeRm.rm_rf(dir) end)
    %{dir: dir}
  end

  test "a File call from the test is a request, with its path", %{dir: dir} do
    assert {true, [{:read_file_info, ^dir}]} = FileServerCalls.requests(fn -> File.dir?(dir) end)
  end

  test "a File call from a process the test started is a request", %{dir: dir} do
    in_a_task = fn -> fn -> File.dir?(dir) end |> Task.async() |> Task.await(@arrival) end

    assert {true, [{:read_file_info, ^dir}]} = FileServerCalls.requests(in_a_task)
  end

  test "a request is kept when the test empties its mailbox", %{dir: dir} do
    emptied = fn ->
      true = File.dir?(dir)
      flush(100)
    end

    assert {:ok, [{:read_file_info, ^dir}]} = FileServerCalls.requests(emptied)
  end

  test "a call run in the caller is not a request", %{dir: dir} do
    assert {true, []} = FileServerCalls.requests(fn -> File.dir?(dir, [:raw]) end)
  end

  test "a probe whose caller died is gone after the next request", %{dir: dir} do
    before = installed()

    {pid, ref} =
      spawn_monitor(fn -> FileServerCalls.requests(fn -> Process.exit(self(), :kill) end) end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, @arrival
    assert installed() == before + 1

    assert File.dir?(dir)
    assert installed() == before
  end

  defp installed do
    {:status, _pid, _module, [_dictionary, _sys_state, _parent, debug | _misc]} =
      :sys.get_status(:file_server_2, @arrival)

    length(debug)
  end

  defp flush(0), do: :ok

  defp flush(remaining) do
    receive do
      _message -> flush(remaining - 1)
    after
      0 -> :ok
    end
  end
end
