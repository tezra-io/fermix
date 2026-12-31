defmodule FermixCore.Net.StreamDownloadTest do
  use ExUnit.Case, async: true

  alias FermixCore.Net.StreamDownload

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "fermix-stream-download-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf(tmp) end)
    %{tmp: tmp}
  end

  def body_plug(%Plug.Conn{} = conn) do
    Plug.Conn.send_resp(conn, 200, "artifact-bytes")
  end

  def not_found_plug(%Plug.Conn{} = conn) do
    Plug.Conn.send_resp(conn, 404, "nope")
  end

  describe "download/3" do
    test "streams a 200 response to disk", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")

      assert :ok =
               StreamDownload.download("https://example.com/a", path,
                 plug: &__MODULE__.body_plug/1
               )

      assert File.read!(path) == "artifact-bytes"
    end

    test "returns an error tuple on a non-200 status", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")

      assert {:error, {:download_status, 404, "https://example.com/a"}} =
               StreamDownload.download("https://example.com/a", path,
                 plug: &__MODULE__.not_found_plug/1
               )
    end

    test "wraps a transport error as {:download_failed, reason, url}", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")
      adapter = fn req -> {req, %Req.TransportError{reason: :timeout}} end

      assert {:error,
              {:download_failed, %Req.TransportError{reason: :timeout}, "https://example.com/a"}} =
               StreamDownload.download("https://example.com/a", path, adapter: adapter)
    end
  end

  describe "download/4" do
    def chunked_plug(%Plug.Conn{} = conn) do
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, "first-")
      {:ok, conn} = Plug.Conn.chunk(conn, "second")
      conn
    end

    test "tells each piece's size as it arrives, and they add up to the file", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")
      test_pid = self()

      assert :ok =
               StreamDownload.download(
                 "https://example.com/a",
                 path,
                 [plug: &__MODULE__.chunked_plug/1],
                 &send(test_pid, {:bytes, &1})
               )

      assert File.read!(path) == "first-second"
      assert Enum.sum(received_bytes()) == byte_size("first-second")
    end

    test "counts nothing of a body that is not the file", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")
      test_pid = self()

      assert {:error, {:download_status, 404, _url}} =
               StreamDownload.download(
                 "https://example.com/a",
                 path,
                 [plug: &__MODULE__.not_found_plug/1],
                 &send(test_pid, {:bytes, &1})
               )

      assert received_bytes() == []
    end

    # A file host answers the URL with a redirect whose body is a line of text.
    def redirect_plug(%Plug.Conn{request_path: "/a"} = conn) do
      conn
      |> Plug.Conn.put_resp_header("location", "https://example.com/b")
      |> Plug.Conn.send_resp(302, "Found. Redirecting to https://example.com/b")
    end

    def redirect_plug(%Plug.Conn{request_path: "/b"} = conn), do: chunked_plug(conn)

    test "writes only the file's body when the URL redirects with a body", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")
      test_pid = self()

      assert :ok =
               StreamDownload.download(
                 "https://example.com/a",
                 path,
                 [plug: &__MODULE__.redirect_plug/1],
                 &send(test_pid, {:bytes, &1})
               )

      assert File.read!(path) == "first-second"
      assert Enum.sum(received_bytes()) == byte_size("first-second")
    end

    # The connection drops partway through the file, and the retry starts the
    # file over; what the first try wrote is not kept.
    test "starts the file over when a dropped download is retried", %{tmp: tmp} do
      path = Path.join(tmp, "out.bin")
      {:ok, tries} = Agent.start_link(fn -> 0 end)

      adapter = fn request ->
        write = fn data, acc ->
          {:cont, acc} = request.into.({:data, data}, acc)
          acc
        end

        acc = write.("first-", {request, Req.Response.new(status: 200)})

        case Agent.get_and_update(tries, &{&1, &1 + 1}) do
          0 -> {request, %Req.TransportError{reason: :closed}}
          1 -> write.("second", acc)
        end
      end

      assert :ok =
               StreamDownload.download("https://example.com/a", path,
                 adapter: adapter,
                 retry_delay: 0,
                 retry_log_level: false
               )

      assert File.read!(path) == "first-second"
    end

    defp received_bytes do
      receive do
        {:bytes, bytes} -> [bytes | received_bytes()]
      after
        0 -> []
      end
    end
  end

  describe "check_sha256/2" do
    test "accepts a matching hash (case-insensitive)", %{tmp: tmp} do
      path = Path.join(tmp, "blob")
      File.write!(path, "the artifact")
      hex = :sha256 |> :crypto.hash("the artifact") |> Base.encode16(case: :lower)

      assert :ok = StreamDownload.check_sha256(path, hex)
      assert :ok = StreamDownload.check_sha256(path, String.upcase(hex))
    end

    test "rejects a mismatching hash with expected/actual", %{tmp: tmp} do
      path = Path.join(tmp, "blob")
      File.write!(path, "the artifact")

      assert {:error, {:sha256_mismatch, expected: "deadbeef", actual: actual}} =
               StreamDownload.check_sha256(path, "deadbeef")

      assert actual == :sha256 |> :crypto.hash("the artifact") |> Base.encode16(case: :lower)
    end

    test "hashes a file larger than the 64 KB chunk size correctly", %{tmp: tmp} do
      path = Path.join(tmp, "big.bin")
      # 200 KB exercises the streaming reduce over multiple 64 KB chunks.
      content = :binary.copy(<<0xAB>>, 200 * 1024)
      File.write!(path, content)
      hex = :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)

      assert :ok = StreamDownload.check_sha256(path, hex)
    end
  end
end
