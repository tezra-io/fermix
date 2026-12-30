defmodule FermixCoding.StreamTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Driver
  alias FermixCoding.Stream

  defp bound do
    spec = %{
      "driver" => "claude",
      "vendor" => "claude",
      "mode" => "interactive",
      "session_id" => Driver.uuid(),
      "permissions" => %{"mode" => "manual"},
      "cwd" => "/project"
    }

    open = Jason.encode!(%{"type" => "open", "native_id" => nil})
    assert {:ok, s, [{:write, init}]} = Stream.control(Stream.new(spec), open)

    response = %{
      "type" => "control_response",
      "response" => %{
        "subtype" => "success",
        "request_id" => init["request_id"],
        "response" => %{
          "claude_code_version" => "2.1.348",
          "current_permission_mode" => "default",
          "sandbox_enabled" => false
        }
      }
    }

    assert {:ok, s, [{:event, %{"type" => "bound"}}]} =
             Stream.output(s, Jason.encode!(response) <> "\n")

    s
  end

  defp send_message(s, images),
    do: Stream.control(s, Jason.encode!(%{"type" => "send", "text" => "Go", "images" => images}))

  # One native line of about `bytes`, fed as the pipe delivers it.
  defp feed(s, line) do
    chunks = for <<chunk::binary-size(65_536) <- line>>, do: chunk
    rest = binary_part(line, length(chunks) * 65_536, byte_size(line) - length(chunks) * 65_536)

    Enum.reduce(chunks ++ [rest], {:ok, s, []}, fn chunk, {:ok, s, actions} ->
      assert {:ok, s, more} = Stream.output(s, chunk)
      {:ok, s, actions ++ more}
    end)
  end

  defp long_reply(bytes) do
    text = String.duplicate("a", bytes)
    content = [%{"type" => "text", "text" => text}]
    Jason.encode!(%{"type" => "assistant", "message" => %{"content" => content}}) <> "\n"
  end

  test "a native line past the engine's frame is read whole, as the history reader reads it" do
    assert {:ok, _s, [{:event, %{"type" => "item", "kind" => "reply"}}]} =
             feed(bound(), long_reply(5_000_000))
  end

  test "a native line past the line bound becomes a gap, and the lines after it are read" do
    small = long_reply(10)
    assert {:ok, s, actions} = feed(bound(), long_reply(17_000_000) <> small)

    assert [{:event, %{"kind" => "gap", "reason" => "item_too_large"} = gap}, {:event, reply}] =
             actions

    # A live app keeps a gap as it keeps any item, by its kind and ID.
    assert is_binary(gap["item_id"]) and byte_size(gap["item_id"]) > 16
    assert %{"kind" => "reply"} = reply
    assert byte_size(IO.iodata_to_binary(s.tail)) == 0
  end

  # Claude Code repeats each message it reads. One with pictures can pass the
  # line bound, and what is not shown of it is no gap in the agent's work.
  @tag :tmp_dir
  test "a message of the owner's too long to read back is no gap, and the next long line is one",
       %{tmp_dir: dir} do
    bytes = :binary.copy(<<0>>, 7_000_000)
    path = Path.join(dir, "wide.png")
    File.write!(path, bytes)
    picture = %{"path" => path, "media_type" => "image/png", "bytes" => byte_size(bytes)}

    assert {:ok, s, [{:write, %{"uuid" => uuid} = user}]} =
             send_message(bound(), [picture, picture])

    repeated = Jason.encode!(Map.put(user, "isReplay", true)) <> "\n"
    assert byte_size(repeated) > 16_777_216
    assert {:ok, read, []} = feed(s, repeated)
    assert {:ok, _, [{:event, %{"kind" => "gap"}}]} = feed(read, long_reply(17_000_000))

    # One Claude Code repeated in a line that was read is waited for no more.
    small = %{"type" => "user", "uuid" => uuid, "isReplay" => true, "message" => %{}}
    assert {:ok, read, []} = feed(s, Jason.encode!(small) <> "\n")
    assert {:ok, _, [{:event, %{"kind" => "gap"}}]} = feed(read, long_reply(17_000_000))
  end

  @tag :tmp_dir
  test "the worker reads a picture's copy for Claude and refuses one it cannot trust", %{
    tmp_dir: dir
  } do
    s = bound()
    bytes = <<0x89, "PNG\r\n", 0x1A, "\n", "picture bytes">>
    path = Path.join(dir, "shot.png")
    File.write!(path, bytes)
    picture = %{"path" => path, "media_type" => "image/png", "bytes" => byte_size(bytes)}

    assert {:ok, _, [{:write, user}]} = send_message(s, [picture])
    assert [image, %{"type" => "text"}] = user["message"]["content"]

    assert image["source"] == %{
             "type" => "base64",
             "media_type" => "image/png",
             "data" => Base.encode64(bytes)
           }

    link = Path.join(dir, "link.png")
    File.ln_s!(path, link)

    for bad <- [
          %{picture | "path" => Path.join(dir, "gone.png")},
          %{picture | "bytes" => byte_size(bytes) + 1},
          %{picture | "path" => link},
          %{picture | "path" => "shot.png"},
          %{picture | "bytes" => 7_500_001}
        ] do
      assert {:error, :input_failed} = send_message(s, [bad])
    end

    assert {:error, :invalid_control} = send_message(s, [Map.delete(picture, "bytes")])
  end
end
