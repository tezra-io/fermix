defmodule FermixOpik.ArizePhoenix.ClientTest do
  # async: false — a reply's warning is read from the global log.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixOpik.ArizePhoenix.Client

  defmodule StubReq do
    @moduledoc false
    # Client.send_trace runs synchronously in the caller, so this executes in the
    # test process — `self()` is the test pid.
    def post(url, opts) do
      send(self(), {:post, url, opts[:json]})
      Process.get(:stub_response, {:ok, %{status: 202, body: %{"total_received" => 3}}})
    end
  end

  defmodule TransportReq do
    @moduledoc false
    # Exercise Req's actual retry and decode pipeline; only the transport and
    # the sleep are fake.
    def post(url, opts) do
      Req.post(url, Keyword.merge(opts, adapter: &respond/1, retry_delay: fn _ -> 0 end))
    end

    defp respond(request) do
      send(self(), {:request, request.url.path, IO.iodata_to_binary(request.body)})
      [response | rest] = Process.get(:transport_responses)
      Process.put(:transport_responses, rest)

      case response do
        status when is_integer(status) ->
          {request, Req.Response.new(status: status, body: "")}

        {status, text_body} ->
          # Phoenix answers a refused batch as text/plain holding JSON.
          response =
            Req.Response.new(status: status, body: text_body)
            |> Req.Response.put_header("content-type", "text/plain; charset=utf-8")

          {request, response}

        exception ->
          {request, exception}
      end
    end
  end

  @config %{base_url: "http://localhost:6006", project: "fermix-dev"}

  @trace_id "019b3a1e-4c00-7a11-8b22-3c44d55e6f70"

  @closed %{
    trace: %{
      id: @trace_id,
      project_name: "fermix",
      name: "agent:main",
      start_time: "2026-12-19T09:15:02.000Z",
      end_time: "2026-12-19T09:15:09.480Z"
    },
    spans: [
      %{
        id: "019b3a1e-4c01-7b22-9c33-4d55e6f70a81",
        trace_id: @trace_id,
        name: "llm:gpt-5.2",
        type: "llm",
        start_time: "2026-12-19T09:15:02.010Z",
        end_time: "2026-12-19T09:15:03.000Z"
      },
      %{
        id: "019b3a1e-4c05-7c33-ad44-5e66f70a8192",
        trace_id: @trace_id,
        name: "shell",
        type: "tool",
        start_time: "2026-12-19T09:15:03.010Z",
        end_time: "2026-12-19T09:15:03.100Z"
      }
    ]
  }

  defp duplicate_reply(received, duplicates, invalid) do
    Jason.encode!(%{
      "error" => "Request contains invalid or duplicate spans",
      "total_received" => received,
      "total_queued" => 0,
      "total_duplicates" => duplicates,
      "total_invalid" => invalid
    })
  end

  test "posts every span of the trace in one request to the project's spans path" do
    assert :ok = Client.send_trace(@config, @closed, req_module: StubReq)

    assert_receive {:post, "http://localhost:6006/v1/projects/fermix-dev/spans", %{data: spans}}
    assert length(spans) == 3
    assert Enum.map(spans, & &1.span_kind) == ["CHAIN", "LLM", "TOOL"]
    refute_receive {:post, _url, _body}
  end

  test "percent-encodes the project in the path" do
    config = %{@config | project: "fermix dev"}
    assert :ok = Client.send_trace(config, @closed, req_module: StubReq)

    assert_receive {:post, "http://localhost:6006/v1/projects/fermix%20dev/spans", _body}
  end

  test "a 202 reply is delivered" do
    Process.put(:transport_responses, [202])

    assert :ok = Client.send_trace(@config, @closed, req_module: TransportReq)
    assert_receive {:request, "/v1/projects/fermix-dev/spans", body}
    assert %{"data" => [_, _, _]} = Jason.decode!(body)
  end

  test "a 400 that names every span a duplicate and none invalid was delivered earlier" do
    Process.put(:transport_responses, [{400, duplicate_reply(3, 3, 0)}])

    assert :ok = Client.send_trace(@config, @closed, req_module: TransportReq)
  end

  test "a 400 with only some duplicates is an error whose delivery is logged as unknown" do
    # A retry that landed while an earlier attempt was still being inserted: that
    # attempt may yet complete, so the trace is not logged as refused.
    config = %{@config | project: "fermix-partial"}
    Process.put(:transport_responses, [{400, duplicate_reply(3, 1, 0)}])

    log =
      capture_log(fn ->
        assert {:error, {:http, 400, excerpt}} =
                 Client.send_trace(config, @closed, req_module: TransportReq)

        assert excerpt =~ "invalid or duplicate spans"
      end)

    assert log =~
             "Arize Phoenix delivery state unknown for project fermix-partial: " <>
               "1 of 3 spans already stored"

    refute log =~ "refused spans for project fermix-partial"
  end

  test "a 400 with invalid spans is logged as refused" do
    config = %{@config | project: "fermix-invalid"}
    Process.put(:transport_responses, [{400, duplicate_reply(3, 2, 1)}])

    log = capture_log(fn -> Client.send_trace(config, @closed, req_module: TransportReq) end)

    assert log =~ "Arize Phoenix refused spans for project fermix-invalid: HTTP 400"
  end

  @tag capture_log: true
  test "a 400 with invalid spans is an error even when the rest are duplicates" do
    Process.put(:transport_responses, [{400, duplicate_reply(3, 2, 1)}])

    assert {:error, {:http, 400, _excerpt}} =
             Client.send_trace(@config, @closed, req_module: TransportReq)
  end

  @tag capture_log: true
  test "a 400 whose body is not JSON is an error" do
    Process.put(:transport_responses, [{400, "Bad Request"}])

    assert {:error, {:http, 400, "Bad Request"}} =
             Client.send_trace(@config, @closed, req_module: TransportReq)
  end

  @tag capture_log: true
  test "a long body is cut to a short excerpt" do
    Process.put(:stub_response, {:ok, %{status: 422, body: String.duplicate("x", 5_000)}})

    assert {:error, {:http, 422, excerpt}} =
             Client.send_trace(@config, @closed, req_module: StubReq)

    assert String.length(excerpt) <= 300
  end

  @tag capture_log: true
  test "a 5xx is retried twice with the same body, then an error" do
    Process.put(:transport_responses, [503, 503, 503, 202])

    assert {:error, {:http, 503, _excerpt}} =
             Client.send_trace(@config, @closed, req_module: TransportReq)

    assert_receive {:request, _path, body}
    assert_receive {:request, _path, ^body}
    assert_receive {:request, _path, ^body}
    assert Process.get(:transport_responses) == [202]
    refute_receive {:request, _, _}
  end

  @tag capture_log: true
  test "a transient failure followed by the duplicates reply counts as delivered" do
    # The first attempt reached Phoenix but its answer was lost; the retry is
    # told every span is already there.
    Process.put(:transport_responses, [
      %Req.TransportError{reason: :timeout},
      {400, duplicate_reply(3, 3, 0)}
    ])

    assert :ok = Client.send_trace(@config, @closed, req_module: TransportReq)
  end

  @tag capture_log: true
  test "a transport failure that outlasts the retries is returned" do
    error = %Req.TransportError{reason: :econnrefused}
    Process.put(:transport_responses, [error, error, error])

    assert {:error, %Req.TransportError{reason: :econnrefused}} =
             Client.send_trace(@config, @closed, req_module: TransportReq)
  end

  test "a body that is not UTF-8 is replaced, so encoding never raises" do
    [llm | rest] = @closed.spans

    llm =
      llm
      |> Map.put(:input, %{value: %{page: <<0xFF>>}})
      |> Map.put(:output, %{text: <<0xFF, 0xFE>>})

    Process.put(:transport_responses, [202])

    assert :ok =
             Client.send_trace(@config, %{@closed | spans: [llm | rest]},
               req_module: TransportReq
             )

    assert_receive {:request, _path, body}
    assert %{"data" => [_root, %{"attributes" => attributes}, _tool]} = Jason.decode!(body)
    assert attributes["input.value"] == ~s({"page":"[non-utf8: 1 bytes]"})
    assert attributes["output.value"] == "[non-utf8: 2 bytes]"
  end
end
