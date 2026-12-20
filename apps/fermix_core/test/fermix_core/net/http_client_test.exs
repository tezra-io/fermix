defmodule FermixCore.Net.HttpClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Net.Egress
  alias FermixCore.Net.HttpClient

  defp request(opts) do
    plug = Keyword.fetch!(opts, :plug)
    Req.new(url: "https://example.test", method: :post, json: %{}, plug: plug, retry: false)
  end

  defp counter_stub(test_id, fun) do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    parent = self()

    Req.Test.stub(test_id, fn conn ->
      attempt = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)
      send(parent, {:attempt, attempt})
      fun.(conn, attempt)
    end)

    test_id
  end

  test "passes through a successful response on the first attempt" do
    test_id = :"http_client_ok_#{System.unique_integer([:positive])}"

    counter_stub(test_id, fn conn, _attempt ->
      Plug.Conn.send_resp(conn, 200, "ok")
    end)

    assert {:ok, %Req.Response{status: 200, body: "ok"}} =
             HttpClient.request(request(plug: {Req.Test, test_id}), "test")

    assert_received {:attempt, 1}
    refute_received {:attempt, 2}
  end

  test ":closed retries once and succeeds on the second attempt" do
    test_id = :"http_client_closed_then_ok_#{System.unique_integer([:positive])}"

    counter_stub(test_id, fn conn, attempt ->
      case attempt do
        1 -> Req.Test.transport_error(conn, :closed)
        _ -> Plug.Conn.send_resp(conn, 200, "recovered")
      end
    end)

    log =
      capture_log(fn ->
        assert {:ok, %Req.Response{status: 200, body: "recovered"}} =
                 HttpClient.request(request(plug: {Req.Test, test_id}), "test-label")
      end)

    assert log =~ "test-label transport closed"
    assert_received {:attempt, 1}
    assert_received {:attempt, 2}
    refute_received {:attempt, 3}
  end

  test ":econnrefused retries once and succeeds on the second attempt" do
    test_id = :"http_client_econnrefused_then_ok_#{System.unique_integer([:positive])}"

    counter_stub(test_id, fn conn, attempt ->
      case attempt do
        1 -> Req.Test.transport_error(conn, :econnrefused)
        _ -> Plug.Conn.send_resp(conn, 200, "recovered")
      end
    end)

    assert {:ok, %Req.Response{status: 200, body: "recovered"}} =
             HttpClient.request(request(plug: {Req.Test, test_id}), "test")

    assert_received {:attempt, 1}
    assert_received {:attempt, 2}
    refute_received {:attempt, 3}
  end

  test ":closed retries exactly once; a second :closed surfaces as the error" do
    test_id = :"http_client_closed_exhaust_#{System.unique_integer([:positive])}"

    counter_stub(test_id, fn conn, _attempt ->
      Req.Test.transport_error(conn, :closed)
    end)

    assert {:error, %Req.TransportError{reason: :closed}} =
             HttpClient.request(request(plug: {Req.Test, test_id}), "test")

    assert_received {:attempt, 1}
    assert_received {:attempt, 2}
    refute_received {:attempt, 3}
  end

  describe "merge/2" do
    defp merged(test_id, options) do
      HttpClient.merge(
        Req.new(url: "https://example.test", method: :post, json: %{}),
        [plug: {Req.Test, test_id}, retry: false] ++ options
      )
    end

    test "stale_retry: false sends the request once, on a closed or a refused connection" do
      for reason <- [:closed, :econnrefused] do
        test_id = :"http_client_once_#{reason}_#{System.unique_integer([:positive])}"
        counter_stub(test_id, fn conn, _attempt -> Req.Test.transport_error(conn, reason) end)

        assert {:error, %Req.TransportError{reason: ^reason}} =
                 HttpClient.request(merged(test_id, stale_retry: false), "test")

        assert_received {:attempt, 1}
        refute_received {:attempt, 2}
      end
    end

    test "without stale_retry the resend stays on, as for a request merged by Req.merge/2" do
      for options <- [[], [stale_retry: true]] do
        test_id = :"http_client_merged_#{System.unique_integer([:positive])}"

        counter_stub(test_id, fn conn, attempt ->
          if attempt == 1,
            do: Req.Test.transport_error(conn, :closed),
            else: Plug.Conn.send_resp(conn, 200, "recovered")
        end)

        capture_log(fn ->
          assert {:ok, %Req.Response{status: 200, body: "recovered"}} =
                   HttpClient.request(merged(test_id, options), "test")
        end)

        assert_received {:attempt, 1}
        assert_received {:attempt, 2}
      end
    end

    test "every other option is Req's own, and stale_retry takes only a boolean" do
      assert merged(:unused, receive_timeout: 1_234).options.receive_timeout == 1_234

      assert_raise ArgumentError, ~r/stale_retry must be a boolean/, fn ->
        merged(:unused, stale_retry: "no")
      end

      assert_raise ArgumentError, fn -> merged(:unused, not_a_req_option: true) end
    end
  end

  test ":timeout does NOT retry — single attempt, error surfaces" do
    test_id = :"http_client_timeout_#{System.unique_integer([:positive])}"

    counter_stub(test_id, fn conn, _attempt ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, %Req.TransportError{reason: :timeout}} =
             HttpClient.request(request(plug: {Req.Test, test_id}), "test")

    assert_received {:attempt, 1}
    refute_received {:attempt, 2}
  end

  test "non-2xx HTTP responses are passed through unchanged (no retry)" do
    test_id = :"http_client_500_#{System.unique_integer([:positive])}"

    counter_stub(test_id, fn conn, _attempt ->
      Plug.Conn.send_resp(conn, 500, "boom")
    end)

    assert {:ok, %Req.Response{status: 500, body: "boom"}} =
             HttpClient.request(request(plug: {Req.Test, test_id}), "test")

    assert_received {:attempt, 1}
    refute_received {:attempt, 2}
  end

  test "the shared FermixCore.Finch pool is supervised and running" do
    # The idle-age-capped pool (conn_max_idle_time) is what prevents the
    # daemon from reusing keep-alive sockets that a cloud LB RST'd while
    # the host slept — without it, the first request after idle surfaces
    # as a :closed transport error.
    assert pid = Process.whereis(FermixCore.Finch)
    assert Process.alive?(pid)
  end

  test "the shared pool caps idle connection age (the stale-socket fix)" do
    # Finch exposes no API to read pool config back, so pin the spec
    # literals — Finch's default conn_max_idle_time is :infinity, which is
    # the exact bug this pool exists to fix.
    pools = FermixCore.Application.finch_pools()

    assert pools[:default][:conn_max_idle_time] == 15_000
  end

  # The chatgpt.com pool served the private Codex backend, which is gone:
  # `openai_codex` calls the public API on the shared pool.
  test "no pool is kept for chatgpt.com" do
    refute Map.has_key?(FermixCore.Application.finch_pools(), "https://chatgpt.com")
  end

  test "web-search hosts ride the shared hardened pool with their fail-fast connect budget" do
    # The search backends' 3s connect budget moved here from per-request
    # `connect_options` — which had silently forked them onto Req-managed
    # dynamic Finch pools with conn_max_idle_time: :infinity (the
    # exa-fails-after-an-idle-gap :closed bug). Pin both halves: the
    # hardened idle cap AND the connect budget, per host.
    pools = FermixCore.Application.finch_pools()

    hosts = [
      "https://api.exa.ai",
      "https://api.firecrawl.dev",
      "https://api.parallel.ai",
      "https://api.perplexity.ai",
      "https://api.search.brave.com",
      "https://api.tavily.com",
      "https://html.duckduckgo.com"
    ]

    for host <- hosts do
      assert pools[host][:conn_max_idle_time] == 15_000, "#{host} is missing the idle cap"
      assert Keyword.keys(pools[host][:conn_opts]) == [:transport_opts]
      assert Enum.sort(pools[host][:conn_opts][:transport_opts]) == [inet6: true, timeout: 3_000]
    end
  end

  # `Egress.prefer_ipv6/1` on every pool. EgressTest's "a name whose IPv6
  # address alone answers" proves the option reaches the dial.
  test "every shared pool dials IPv6 first and falls back to IPv4" do
    for {origin, pool} <- FermixCore.Application.finch_pools() do
      assert pool[:conn_opts][:transport_opts][:inet6] == true, "#{inspect(origin)} is IPv4 only"
    end
  end

  describe "the outbound proxy" do
    @proxied Egress.new(proxy: "http://proxy.test:3128", proxy_bypass: ["git.corp.test"])

    defp pool_recorder(parent, result \\ nil) do
      fn request ->
        send(parent, {:pool, request.url.host, request.options[:finch]})
        {request, result || Req.Response.new(status: 200, body: "ok")}
      end
    end

    # Asserted against the egress this VM booted on rather than assumed: the
    # claim is that request/2 and the pools agree, whatever that egress is.
    test "request/2 runs on the egress the pools were built from" do
      req = Req.new(url: "https://example.test", retry: false, adapter: pool_recorder(self()))

      expected =
        case Egress.route(Egress.active(), "https://example.test") do
          :direct -> FermixCore.Finch
          {:proxy, _proxy} -> FermixCore.Finch.Proxied
        end

      assert {:ok, %Req.Response{status: 200}} = HttpClient.request(req, "test")
      assert_received {:pool, "example.test", ^expected}
    end

    test "request/3 sends a proxied destination to the proxied pool, a bypassed one direct" do
      for {host, pool} <- [
            {"api.openai.test", FermixCore.Finch.Proxied},
            {"git.corp.test", FermixCore.Finch},
            {"localhost", FermixCore.Finch}
          ] do
        req = Req.new(url: "https://#{host}", retry: false, adapter: pool_recorder(self()))

        assert {:ok, %Req.Response{status: 200}} = HttpClient.request(req, "test", @proxied)
        assert_received {:pool, ^host, ^pool}
      end
    end

    test "a refused tunnel is one failed request: the proxy's answer, never retried" do
      # A refused tunnel as the HTTP stack returns it (EgressTest's real proxy).
      refused = %Req.HTTPError{protocol: :http1, reason: {:proxy, {:unexpected_status, 407}}}

      req =
        Req.new(
          url: "https://api.openai.test",
          retry: false,
          adapter: pool_recorder(self(), refused)
        )

      {result, _log} = with_log(fn -> HttpClient.request(req, "test", @proxied) end)

      assert result == {:error, %Req.TransportError{reason: :proxy_auth_required}}

      assert_received {:pool, "api.openai.test", FermixCore.Finch.Proxied}
      refute_received {:pool, _host, _pool}
    end

    # `:econnrefused` on a direct hop is the stale-socket class this wrapper
    # retries once. On a proxied hop it is the proxy that refused, and a second
    # attempt would only knock on the same closed door.
    test "a dead proxy is not mistaken for a stale socket and retried" do
      req =
        Req.new(
          url: "https://api.openai.test",
          retry: false,
          adapter: pool_recorder(self(), %Req.TransportError{reason: :econnrefused})
        )

      {result, _log} = with_log(fn -> HttpClient.request(req, "test", @proxied) end)

      assert result == {:error, %Req.TransportError{reason: :proxy_unreachable}}
      assert_received {:pool, "api.openai.test", FermixCore.Finch.Proxied}
      refute_received {:pool, _host, _pool}
    end

    test "the proxied pool runs exactly when the active egress has a proxy" do
      proxied? = Egress.describe(Egress.active()) != nil

      assert is_pid(Process.whereis(FermixCore.Finch.Proxied)) == proxied?
    end

    test "finch_instances/1 is the direct pool alone, or both when a proxy is set" do
      assert [[name: FermixCore.Finch, pools: direct]] =
               FermixCore.Application.finch_instances(Egress.new([]))

      assert direct == FermixCore.Application.finch_pools()

      assert [
               [name: FermixCore.Finch, pools: ^direct],
               [name: FermixCore.Finch.Proxied, pools: proxied]
             ] =
               FermixCore.Application.finch_instances(@proxied)

      assert {:http, "proxy.test", 3128, _phases} = proxied[:default][:conn_opts][:proxy]
      # The proxied table is the direct one plus the proxy: the idle cap that
      # fixes the stale-socket class holds on both.
      assert proxied[:default][:conn_max_idle_time] == direct[:default][:conn_max_idle_time]
    end
  end

  test "a Finch pool-exhaustion raise is returned as {:error, exception}, not propagated" do
    # Finch reraises a RuntimeError (not an {:error, _} tuple) when a pool
    # checkout exceeds its queue timeout ("excess queuing for connections").
    # Unwrapped, that raise crashes the caller — a starved api.telegram.org
    # pool once aborted a whole agent turn through the cosmetic typing
    # indicator. The wrapper must convert it to the {:error, Exception.t()}
    # its @spec already promises, and must NOT retry it (don't hammer a pool
    # that is already over capacity).
    parent = self()

    message =
      "Finch was unable to provide a connection within the timeout due to " <>
        "excess queuing for connections."

    req =
      Req.new(
        url: "https://example.test",
        method: :post,
        json: %{},
        retry: false,
        adapter: fn _request ->
          send(parent, :attempt)
          raise RuntimeError, message
        end
      )

    log =
      capture_log(fn ->
        assert {:error, %RuntimeError{message: ^message}} =
                 HttpClient.request(req, "telegram-typing")
      end)

    assert log =~ "telegram-typing HTTP request failed"
    assert log =~ "excess queuing"
    assert_received :attempt
    refute_received :attempt
  end

  describe "connection_unavailable?/1" do
    test "classifies the Finch pool-checkout timeout RuntimeError" do
      # The exact raise Finch reraises when a checkout exceeds the pool queue
      # timeout — pool contention, a pool process blocked tearing down stale
      # sockets, or stalled connects just after a wake from sleep.
      exception =
        RuntimeError.exception(
          "Finch was unable to provide a connection within the timeout due to " <>
            "excess queuing for connections."
        )

      assert HttpClient.connection_unavailable?(exception)
    end

    test "does not classify unrelated RuntimeErrors or non-exceptions" do
      refute HttpClient.connection_unavailable?(RuntimeError.exception("something else broke"))
      refute HttpClient.connection_unavailable?(%ArgumentError{message: "bad arg"})
      refute HttpClient.connection_unavailable?(:closed)
      refute HttpClient.connection_unavailable?("a string")
    end
  end
end
