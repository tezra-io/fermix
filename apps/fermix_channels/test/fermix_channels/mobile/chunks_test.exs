defmodule FermixChannels.Mobile.ChunksTest do
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.Chunks
  alias FermixChannels.Mobile.Protocol, as: Wire
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Preview
  alias FermixCore.Coding.Protocol
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.SafeRm

  @chunk 60 * 1_024

  describe "split/2" do
    test "cuts a payload into pieces of at most 60 KiB, in order, the last marked" do
      payload = :crypto.strong_rand_bytes(2 * @chunk + 17)
      pieces = Chunks.split(payload)

      assert Enum.map(pieces, fn {index, last, bytes} -> {index, last, byte_size(bytes)} end) ==
               [{0, false, @chunk}, {1, false, @chunk}, {2, true, 17}]

      assert pieces |> Enum.map(&elem(&1, 2)) |> IO.iodata_to_binary() == payload
    end

    test "a payload that fills its chunks exactly ends on a full last chunk" do
      assert [{0, false, first}, {1, true, second}] = Chunks.split(String.duplicate("a", 8), 4)
      assert {first, second} == {"aaaa", "aaaa"}
    end

    test "an empty payload is one empty last piece, so every payload has a last" do
      assert Chunks.split(<<>>) == [{0, true, <<>>}]
    end

    test "a chunk size past 60 KiB is refused" do
      assert_raise FunctionClauseError, fn -> Chunks.split("x", @chunk + 1) end
    end
  end

  describe "the accumulator" do
    test "reassembles what split/2 cut, whatever the chunk size" do
      payload = :crypto.strong_rand_bytes(150_001)

      for size <- [1_000, 4_096, @chunk] do
        assert {:done, ^payload} = reassemble(Chunks.split(payload, size), byte_size(payload))
      end

      assert {:done, <<>>} = reassemble(Chunks.split(<<>>), 0)
    end

    test "refuses a gap" do
      {:more, acc} = Chunks.add(Chunks.new(100), 0, false, "ab")
      assert {:error, {:chunk_gap, 1, 2}} = Chunks.add(acc, 2, true, "cd")
      assert {:error, {:chunk_gap, 0, 1}} = Chunks.add(Chunks.new(100), 1, true, "cd")
    end

    test "refuses a repeat" do
      {:more, acc} = Chunks.add(Chunks.new(100), 0, false, "ab")
      {:more, acc} = Chunks.add(acc, 1, false, "cd")
      assert {:error, {:chunk_repeat, 2, 1}} = Chunks.add(acc, 1, false, "cd")
      assert {:error, {:chunk_repeat, 2, 0}} = Chunks.add(acc, 0, true, "ab")
    end

    test "refuses a payload past its bound, counted across its chunks" do
      {:more, acc} = Chunks.add(Chunks.new(5), 0, false, "abc")
      assert {:error, {:chunk_payload_too_large, 6, 5}} = Chunks.add(acc, 1, true, "def")
      assert {:done, "abcde"} = Chunks.add(acc, 1, true, "de")
    end

    # The accumulator ends at its last frame: a second `last` for the same
    # payload can only come at a later index, which is a gap for whatever
    # accumulator the receiver holds next, and index 0 begins a new payload.
    test "a second last after the payload ended is a gap, not a continuation" do
      assert {:done, "ab"} = Chunks.add(Chunks.new(100), 0, true, "ab")
      assert {:error, {:chunk_gap, 0, 1}} = Chunks.add(Chunks.new(100), 1, true, "cd")
    end
  end

  test "each chunked event names the field its payloads are told apart by, and its bound" do
    for type <- Chunks.chunked_events() do
      assert {:ok, field} = Chunks.key_field(type)
      assert is_binary(field)
      assert {:ok, bound} = Chunks.bound(type)
      assert bound > 0
      assert Chunks.chunked?(type)
    end

    assert Chunks.bound("manage") == {:ok, 1_048_576}
    assert Chunks.bound("manage_result") == {:ok, 4_194_304}
    assert Chunks.bound("loopback_response") == {:ok, 262_144}
    assert Chunks.key_field("companion_line") == {:ok, "channel"}
    refute Chunks.chunked?("snapshot_chunk")
    assert Chunks.bound("snapshot_chunk") == :error
  end

  # Live text and a call's audio pass between two parts, so a Code file's step
  # to a phone is one part, envelope and all, wherever in the file it lies.
  test "a phone's step of a Code file fits one part of its connection" do
    root = SafeRm.make_tmp_dir!("code-step")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    {:ok, dir} = PathPolicy.resolve_links(root)
    File.write!(Path.join(dir, "atlas.txt"), String.duplicate("Row.\n", 800_000))
    {s, task} = code_scope(dir)
    assert {:ok, %{files: [%{file_id: id}]}} = Files.page(s, task, %{})
    assert {:ok, open} = Preview.open(s, task, %{"file_id" => id, "view" => "file"})
    late = 80 * open.chunk_bytes
    ask = %{"blob_id" => open.blob_id, "sha256" => open.sha256, "offset" => late}
    assert {:ok, %{next_offset: next} = step} = Preview.fetch(s, task, ask)
    assert next - late == open.chunk_bytes

    # The longest request ID an app may send.
    frame = %{type: "coding_result", request_id: String.duplicate("r", 128), result: step}
    assert {:ok, line} = Protocol.encode_event(frame)
    assert [{0, true, ^line}] = Chunks.split(line)
    header = %{"channel" => 64, "index" => 0, "last" => true}
    assert {:ok, wire} = Wire.encode_server_frame("companion_line", header, 1, line)
    assert is_binary(wire)
  end

  defp code_scope(dir) do
    n = System.unique_integer([:positive])
    active = :"code_step_active_#{n}"
    clients = :"code_step_clients_#{n}"
    start_supervised!({Registry, keys: :unique, name: active})
    start_supervised!({Registry, keys: :duplicate, name: clients})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    store =
      CatalogStub.start!(fn
        :seal_key -> {:ok, "seal"}
        {:folder, _, "f1"} -> {:ok, %{approved: true, revision: 1, cwd: dir}}
      end)

    opts = [protected: [], home: "/elsewhere", active: active, registry: clients]

    s = %{
      store: store,
      opts: [sessions: sessions] ++ opts,
      home: "home",
      owner: "main",
      actor: "owner",
      executor_id: "lab",
      binding_revision: 1,
      device: "phone",
      client: :phone,
      authorized?: fn -> true end
    }

    {s, %{task_id: "t1", root: dir, cwd: dir, folder_id: "f1", generation: "g"}}
  end

  defp reassemble(pieces, bound) do
    Enum.reduce_while(pieces, {:more, Chunks.new(bound)}, fn {index, last, bytes}, {:more, acc} ->
      case Chunks.add(acc, index, last, bytes) do
        {:more, acc} -> {:cont, {:more, acc}}
        done_or_error -> {:halt, done_or_error}
      end
    end)
  end
end
