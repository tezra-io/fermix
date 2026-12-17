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
