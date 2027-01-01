defmodule FermixCore.Management.ProtocolContractTest do
  @moduledoc """
  Guards the canonical wire-contract export under `priv/management/` against the
  source of truth (`FermixCore.Management.Protocol`). The macOS application
  vendors the schema and fixtures pinned by checksum, so if these drift from the
  module the app ships against a contract the daemon no longer speaks. This test
  is the daemon half of the cross-repo compatibility check described in
  `PROTOCOL.md`, mirroring the Realtime contract test.
  """

  use ExUnit.Case, async: true

  alias Fermix.CLI.Daemon.Client
  alias Fermix.CLI.Doctor.Checks
  alias FermixCore.Capabilities.MCP.Config, as: McpConfig
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Computers
  alias FermixCore.Computers.Consent
  alias FermixCore.Computers.Facts, as: ComputerFacts
  alias FermixCore.Computers.Journal
  alias FermixCore.Computers.Offers
  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerUse.Seat
  alias FermixCore.Cues.Config, as: CuesConfig
  alias FermixCore.Home.Candidates, as: HomeCandidates
  alias FermixCore.Home.ChangedFromComputer
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Home.EnrollmentCode
  alias FermixCore.Home.Epoch
  alias FermixCore.Home.Join, as: HomeJoin
  alias FermixCore.Home.Move, as: HomeMove
  alias FermixCore.Home.Moved
  alias FermixCore.Home.ServerPrimary
  alias FermixCore.Home.ServerRestart
  alias FermixCore.Home.Snapshot
  alias FermixCore.Home.Snapshot.Recipient, as: SnapshotRecipient
  alias FermixCore.Home.Snapshot.Scheduler, as: SnapshotScheduler
  alias FermixCore.Home.Snapshot.Status, as: SnapshotStatus
  alias FermixCore.Jobs.Registry, as: JobsRegistry
  alias FermixCore.Management.AlwaysOn
  alias FermixCore.Management.Capabilities
  alias FermixCore.Management.CodeRestart
  alias FermixCore.Management.Copy
  alias FermixCore.Management.Cues.MandateRow, as: CueMandateRow
  alias FermixCore.Management.Cues.SourceRow, as: CueSourceRow
  alias FermixCore.Management.Cues.WatcherRow, as: CueWatcherRow
  alias FermixCore.Management.Detect
  alias FermixCore.Management.Doctor
  alias FermixCore.Management.Doctor.Descriptor
  alias FermixCore.Management.Doctor.Remediation
  alias FermixCore.Management.Home, as: ManagementHome
  alias FermixCore.Management.HomeSummary
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Management.Logs
  alias FermixCore.Management.McpServers.Candidate
  alias FermixCore.Management.McpServers.Draft, as: McpDraft
  alias FermixCore.Management.McpServers.DraftValues
  alias FermixCore.Management.McpServers.ImportSources
  alias FermixCore.Management.McpServers.Interchange
  alias FermixCore.Management.McpServers.PastedValues
  alias FermixCore.Management.McpServers.Row, as: McpRow
  alias FermixCore.Management.PhoneCalls, as: ManagementPhoneCalls
  alias FermixCore.Management.Placement
  alias FermixCore.Management.Plugins.Row, as: PluginRow
  alias FermixCore.Management.Protocol
  alias FermixCore.Management.Router
  alias FermixCore.Management.Secrets
  alias FermixCore.Management.Settings
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Memory.Repo
  alias FermixCore.Memory.Repo.CuesSql
  alias FermixCore.Memory.Repo.PhoneCallsSql
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Readiness, as: PhoneCallReadiness
  alias FermixCore.Readiness
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixTestSupport.AccessoryGoldens
  alias FermixTestSupport.CueFixtures
  alias FermixTestSupport.HomeSummaryGoldens
  alias FermixTestSupport.MandateFixtures
  alias FermixTestSupport.PhoneCallGoldens
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.ScreenHelperDouble
  alias FermixTestSupport.WireSchema

  @protocol_doc Application.app_dir(:fermix_core, "priv/management/PROTOCOL.md")
  @schema_path Application.app_dir(:fermix_core, "priv/management/protocol.schema.json")
  @requests Application.app_dir(:fermix_core, "priv/management/fixtures/requests.jsonl")
  @successes Application.app_dir(:fermix_core, "priv/management/fixtures/success.jsonl")
  @errors Application.app_dir(:fermix_core, "priv/management/fixtures/errors.jsonl")
  @compatibility Application.app_dir(:fermix_core, "priv/management/fixtures/compatibility.jsonl")
  # The desktop whose forward the server's Always On steps answer.
  @desktop_id "6f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
  # The M97 goldens' other computer, a Linux one away from its server, and the
  # facts `HomeSummaryGoldens` draws its server and its move with.
  @loft_id "c4a71e93-2b5d-4f08-9e6a-3d7b1f0c5a82"
  @golden_now ~U[2031-05-04 12:00:00Z]
  @golden_server "fermix-general-a3f9"
  @golden_candidate "cand-5e2a9c1f7b3d4086"
  # M97 §3.1, §3.3: the join goldens, in the order `join_cases/0` answers them.
  @join_goldens ~w(home_enroll_open_computer home_enroll_approve home_enroll_deny
                   computer_join_start computer_join_cancel computer_disconnect)
  @join_now ~U[2031-05-04 10:00:00Z]
  @joined_id "7e1f0c2a-3b4d-4e5f-8a6b-7c8d9e0f1a2b"
  # M94 §12: each Phone calls golden, the world it is drawn from
  # (`phone_world/1`) and the request that draws it.
  @phone_call_goldens [
    {"phone_calls_status", :in_progress, "phone_calls.status", %{}},
    {"phone_calls_status_unresolved", :lost_off, "phone_calls.status", %{}},
    {"phone_calls_list", :history, "phone_calls.list", %{}},
    {"phone_calls_stop", :in_progress, "phone_calls.stop", %{"call_id" => "pc_0a1b2c3d4e5f"}},
    {"phone_calls_recovery_get", :lost, "phone_calls.recovery.get", %{}},
    {"phone_calls_recovery_get_unconfirmed", :history, "phone_calls.recovery.get", %{}},
    {"phone_calls_recovery_confirm", :lost, "phone_calls.recovery.confirm",
     %{"call_id" => "pc_3d4e5f607182"}}
  ]
  # M108 §09: the Grok home's goldens, drawn the same way: ready, needing the
  # setup only Grok needs, and its calls in their own engine's words.
  @grok_phone_call_goldens [
    {"phone_calls_status_grok", {:grok, :empty}, "phone_calls.status", %{}},
    {"phone_calls_status_grok_needs_setup", :grok_needs_setup, "phone_calls.status", %{}},
    {"phone_calls_list_grok", {:grok, :history}, "phone_calls.list", %{}},
    {"phone_calls_recovery_get_grok", {:grok, :history}, "phone_calls.recovery.get", %{}}
  ]

  @mcp_router_toml ~S"""
  [mcp.servers.filesystem]
  command = "/bin/sh"
  args = ["serve.sh"]
  origin = "added"

  [mcp.servers.linear]
  transport = "http"
  url = "https://mcp.linear.app/mcp"
  auth = "none"
  origin = "added"
  """

  # The servers the golden rows illustrate, as a hand edit would hold them.
  @mcp_golden_toml ~S"""
  [mcp.servers.context7]
  transport = "http"
  url = "https://mcp.context7.com/mcp"
  auth = "header"
  key_header = "CONTEXT7_API_KEY"
  header_secrets = ["CONTEXT7_API_KEY"]
  origin = "added"

  [mcp.servers.filesystem]
  command = "npx"
  args = ["-y", "@modelcontextprotocol/server-filesystem", "/Users/owner/Documents"]
  origin = "added"

  [mcp.servers.github]
  transport = "http"
  url = "https://api.githubcopilot.com/mcp/"
  origin = "added"

  [mcp.servers.linear]
  transport = "http"
  url = "https://mcp.linear.app/mcp"
  auth = "header"
  key_header = "Authorization"
  header_secrets = ["Authorization"]
  origin = "added"

  [mcp.servers.linear.tools.delete_comment]
  hidden_from_agent = true

  [mcp.servers.linear.tools.update_project]
  hidden_from_agent = true

  [mcp.servers.notes]
  command = "node"
  args = ["index.js"]
  cwd = "/Users/owner/mcp/notes-server"
  enabled = false

  [mcp.servers.postgres]
  command = "uvx"
  args = ["postgres-mcp", "--access-mode=restricted"]
  env_secrets = ["DATABASE_URI"]
  origin = "added"
  """

  # The server the sign-in goldens illustrate: a remote one that signs in by
  # itself (M74 E5).
  @mcp_sign_in_toml ~S"""
  [mcp.servers.linear]
  transport = "http"
  url = "https://mcp.linear.app/mcp"
  origin = "added"
  """

  setup_all do
    raw = File.read!(@schema_path)
    %{raw: raw, schema: Jason.decode!(raw)}
  end

  test "the schema's advertised version matches the protocol module", %{schema: schema} do
    {minimum, maximum} = Protocol.supported_version_range()

    assert schema["x-protocol-version"] == Protocol.protocol_version()
    assert schema["x-supported-version-range"] == %{"min" => minimum, "max" => maximum}
  end

  test "the schema's method enum matches the protocol module", %{schema: schema} do
    assert schema["$defs"]["request"]["properties"]["method"]["enum"] == Protocol.methods()
  end

  # The app refuses to decode a partial table: without a minimum for every
  # method it cannot tell "this method needs a newer engine" from "this daemon
  # does not serve it", and those are two states with two different remedies.
  test "the schema publishes a minimum version for every method", %{schema: schema} do
    published = schema["x-method-minimum-versions"]

    assert published == stringify_values(Protocol.method_minimum_versions())
    assert Map.keys(published) |> Enum.sort() == Enum.sort(Protocol.methods())
  end

  # A request frame's ceiling is the daemon's own maximum. A schema that allows
  # a version the daemon refuses validates frames that always answer
  # `daemon_too_old`.
  test "the schema's request version ceiling is the daemon's maximum", %{schema: schema} do
    {minimum, maximum} = Protocol.supported_version_range()
    version = schema["$defs"]["request"]["properties"]["protocol_version"]

    assert version["minimum"] == minimum
    assert version["maximum"] == maximum
  end

  # A job view's target is what an install installs: one of the targets
  # capabilities.install.start takes, or the browser. A client matches a
  # running job to its row by it, so the two vocabularies are one. An update's
  # is the harness by its name, which is an open list: which harnesses there
  # are is what the engine says.
  test "the job view's targets are the install targets, the browser and an update's harness",
       %{schema: schema} do
    defs = schema["$defs"]
    install_targets = defs["capabilities_install_start_params"]["properties"]["target"]["enum"]

    assert install_targets == Capabilities.targets()

    assert [by_kind] = defs["jobView"]["allOf"]
    assert by_kind["if"] == %{"properties" => %{"kind" => %{"const" => "harness_update"}}}
    assert by_kind["then"]["properties"]["target"] == WireSchema.ref("harnessName")

    assert by_kind["else"]["properties"]["target"]["enum"] ==
             Capabilities.targets() ++ ["browser", nil]

    params = named_request("capabilities_install_start")["frame"]["params"]
    assert named_fixture_result("capabilities_install_start")["target"] == params["target"]
  end

  test "the schema's error enum matches the protocol module", %{schema: schema} do
    assert error_code_enum(schema) == Protocol.error_codes()
  end

  test "the schema's published limits match the protocol module", %{schema: schema} do
    assert schema["x-limits"] == stringify(Protocol.limits())
  end

  # The app models its panes as exactly the schema's set and refuses a pane
  # outside it, so every pane this daemon can serve (a settings section's, or a
  # readiness failure's) must be in the enum. The browser section shipped with
  # a pane the schema did not list.
  test "every pane a section or a readiness failure names is in the schema's pane enum", %{
    schema: schema
  } do
    enum = schema["$defs"]["settingsPane"]["enum"]
    section_panes = for %{pane: pane} <- Settings.sections(), do: pane
    outside = Enum.uniq(section_panes ++ Readiness.panes()) -- enum

    assert outside == [],
           "the daemon serves panes the schema does not list: #{inspect(outside)}"
  end

  # The schema publishes a frame ceiling the app builds its packet-4 client
  # against. A client whose own ceiling is lower silently refuses frames the
  # contract promises; higher, and it sends frames the daemon drops.
  test "the published frame ceiling is the one the packet-4 client enforces" do
    ceiling = Protocol.limits().max_frame_bytes
    socket_dir = mkdir!()
    socket_path = Path.join(socket_dir, "m.sock")
    listen_socket = listen!(socket_path, ceiling)

    on_exit(fn ->
      :gen_tcp.close(listen_socket)
      FermixTestSupport.SafeRm.rm_rf(socket_dir)
    end)

    params = %{"value" => String.duplicate("x", ceiling)}

    assert {:error, {:request_too_large, size, maximum}} =
             Client.request_v1("hello", params, socket_path: socket_path, timeout: 1_000)

    assert maximum == ceiling
    assert size > ceiling
  end

  test "every method declares its own params and result definition", %{schema: schema} do
    defs = schema["$defs"]

    for method <- Protocol.methods() do
      key = def_key(method)

      assert is_map(defs["#{key}_params"]), "schema has no params def for #{method}"
      assert is_map(defs["#{key}_result"]), "schema has no result def for #{method}"
    end
  end

  # A per-method def that nothing $refs enforces nothing — the schema would then
  # validate frames the daemon rejects. A $ref to a def that does not exist is
  # the same drift from the other side.
  test "every schema def is referenced and every reference resolves", %{raw: raw, schema: schema} do
    defined = MapSet.new(Map.keys(schema["$defs"]))

    referenced =
      ~r{\#/\$defs/([A-Za-z0-9_]+)}
      |> Regex.scan(raw)
      |> MapSet.new(fn [_match, name] -> name end)

    assert MapSet.to_list(MapSet.difference(defined, referenced)) == [],
           "schema defs are defined but never referenced"

    assert MapSet.to_list(MapSet.difference(referenced, defined)) == [],
           "schema references point at defs that do not exist"
  end

  test "every golden request frame classifies through the live protocol" do
    for record <- fixtures(@requests), do: assert_classified(record)
  end

  test "the golden request fixtures cover every published method" do
    covered = @requests |> fixtures() |> Enum.map(& &1["method"]) |> Enum.uniq() |> Enum.sort()

    assert covered == Enum.sort(Protocol.methods())
  end

  test "every golden compatibility frame classifies through the live protocol" do
    for record <- fixtures(@compatibility), do: assert_classified(record)
  end

  test "the compatibility fixtures cover the v0 window and both negotiation directions" do
    expectations = @compatibility |> fixtures() |> Enum.map(&outcome_label/1) |> MapSet.new()

    for label <- ["v0", "invalid_v0", "invalid_request", "client_too_old", "daemon_too_old"] do
      assert label in expectations, "compatibility fixtures do not cover #{label}"
    end
  end

  # The refusal a released app meets first, and the one the per-method table
  # exists for: a client that negotiated 1 reaches every v1 surface and is told
  # which version the rest need. Driven through the live router, because the
  # gate is the router's, not the envelope validator's.
  test "an N-1 client is refused every v2 method by the live router" do
    refusals = Enum.filter(fixtures(@compatibility), &(&1["expect"] == "refused_by_router"))

    assert length(refusals) >= 2, "no N-1 refusal case in the compatibility fixtures"

    for record <- refusals do
      frame = record["frame"]

      request = %{
        request_id: frame["request_id"],
        protocol_version: frame["protocol_version"],
        method: frame["method"],
        params: frame["params"]
      }

      assert {:error, code, details} = Router.route(request, []),
             "golden N-1 refusal was served: #{record["name"]}"

      assert Atom.to_string(code) == record["error_code"]
      assert details == %{"method" => record["method"], "requires" => record["requires"]}
    end
  end

  # A golden response in the compatibility file shows an absent rendering rather
  # than a refusal: every optional field of one row null at once, so a client
  # that infers a state from a null fails here rather than in front of a user.
  test "every golden compatibility response is reproduced exactly by the responder" do
    responses = Enum.filter(fixtures(@compatibility), &(&1["expect"] == "response"))

    assert Enum.any?(responses, &(&1["method"] == "plugins.list")),
           "no plugin case in the compatibility fixtures"

    for record <- responses do
      response = record["response"]

      assert {:ok, built} = Protocol.respond(response["request_id"], {:ok, response["result"]})
      assert built == response, "responder did not round-trip #{record["name"]}"
    end
  end

  test "every golden success envelope is reproduced exactly by the responder" do
    for record <- fixtures(@successes) do
      response = record["response"]

      assert {:ok, built} = Protocol.respond(response["request_id"], {:ok, response["result"]})
      assert built == response, "responder did not round-trip #{record["name"]}"
      assert Jason.encode!(built) == Jason.encode!(response)
    end
  end

  test "the golden success fixtures cover every published method" do
    covered = @successes |> fixtures() |> Enum.map(& &1["method"]) |> Enum.uniq() |> Enum.sort()

    assert covered == Enum.sort(Protocol.methods())
  end

  test "every golden error envelope is reproduced exactly by the responder" do
    for record <- fixtures(@errors) do
      response = record["response"]
      code = String.to_existing_atom(record["code"])
      details = response["error"]["details"]

      assert {:ok, built} = Protocol.respond(response["request_id"], {:error, code, details})
      assert built == response, "responder did not round-trip #{record["name"]}"
      assert Jason.encode!(built) == Jason.encode!(response)
    end
  end

  test "the golden error fixtures cover every published error code" do
    covered = @errors |> fixtures() |> Enum.map(& &1["code"]) |> Enum.uniq() |> Enum.sort()

    assert covered == Enum.sort(Protocol.error_codes())
  end

  # `message` is fixed per code, so for the whole `invalid_params` family it says
  # "Request parameters are invalid." and nothing else. Everything the daemon has
  # to say about THIS request rides `details.sentence`, and a client that renders
  # `message` alone shows the operator the one sentence in the catalog that tells
  # them nothing. The shape is driven from the live router, not hand-written, so
  # a refusal that stopped carrying its sentence fails here.
  test "a refusal that has something to say carries it in details.sentence" do
    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "auth.start",
      params: %{"provider" => "anthropic"}
    }

    assert {:error, :invalid_params, details} = Router.route(request)

    assert details == golden_error_details("invalid_params_with_sentence")
    assert details["field"] == "provider"
    assert is_binary(details["sentence"]) and details["sentence"] != ""
  end

  test "the golden restart that working coding sessions hold says the engine's own sentence" do
    details = golden_error_details("busy_coding_restart_held")
    assert details["sentence"] == CodeRestart.working_sentence(1)
  end

  defp golden_error_details(name) do
    @errors
    |> fixtures()
    |> Enum.find(&(&1["name"] == name))
    |> get_in(["response", "error", "details"])
  end

  # The golden success fixtures are hand-written, and round-tripping them
  # through `respond/2` proves only that the responder does not mangle a map it
  # was handed. Nothing tied them to what the daemon actually sends, so renaming
  # a key in `Router.project_overview/2` or `hello/1` left every contract test
  # green while the vendored macOS target validated against a shape the daemon
  # no longer produces. This drives the real router and compares key shapes.
  test "every golden success result carries the key shape the router returns", %{} do
    # The golden file is read once for every case below: read per case, its
    # 134 reads went through the VM's one file server, which the runner's other
    # tests share, and a loaded runner took them past the test's 60 s.
    successes = fixtures(@successes)

    for {method, params, opts} <- router_cases(),
        do: assert_router_shape(successes, method, params, opts)

    # Minted only now, each just before it is read: a job left running holds
    # that state only for its kind's budget, and a loaded runner has taken
    # longer than a probe's 15 s to get through the cases above.
    for {method, params, opts} <- job_view_cases(),
        do: assert_router_shape(successes, method, params, opts)
  end

  defp assert_router_shape(successes, method, params, opts) do
    {:ok, minimum} = Protocol.minimum_version(method)
    request = %{request_id: "req-1", protocol_version: minimum, method: method, params: params}

    assert {:ok, result} = Router.route(request, opts), "router refused #{method}"

    assert shape(result) == shape(fixture_result(successes, method, params)),
           "the golden #{method} fixture no longer matches the router's own result shape"
  end

  # The one flow method whose golden result is a job in its TERMINAL state: the
  # grant's whole answer is the pair of booleans the OS prompts returned, and a
  # started view carries `result: null`, so a case that stopped at the reply
  # would leave those two keys pinned to nothing. It starts the real grant and
  # reads the job it minted, both against the live registry.
  test "the golden computer-use grant result is the one its job finishes with" do
    jobs = jobs()
    grant = fn -> {:ok, %{screen_capture: true, input_control: false}} end

    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "computer_use.grant.start",
      params: %{}
    }

    assert {:ok, started} = Router.route(request, operation_opts: [jobs: jobs, grant: grant])
    assert {:ok, finished} = eventually_terminal(jobs, started["job_id"])

    assert shape(finished) == shape(fixture_result("computer_use.grant.start", %{}))
  end

  # The Linux golden is the router's own answer to its facts, word for word:
  # its rows are the doctor's, so the golden shows exactly what the app renders.
  # The macOS golden names its platform, the one field a Mac answer gained.
  test "the golden Linux computer-use answer is the router's own" do
    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "computer_use.permissions.get",
      params: %{}
    }

    probe = fn -> {:ok, linux_permissions()} end
    assert {:ok, answer} = Router.route(request, operation_opts: [probe: probe])

    golden = named_fixture_result("computer_use_permissions_get_linux")
    assert json(%{answer | "probed_at" => golden["probed_at"]}) == golden
    assert named_fixture_result("computer_use_permissions_get")["platform"] == "macos"
  end

  # A row is closed and every field is always present. Its status is the
  # doctor's, so the enum is read from `Checks.status()` rather than repeated.
  test "the schema declares exactly what a computer-use row carries", %{schema: schema} do
    result = schema["$defs"]["computer_use_permissions_get_result"]
    rows = result["properties"]["rows"]
    golden = named_fixture_result("computer_use_permissions_get_linux")["rows"]
    fields = golden |> hd() |> Map.keys() |> Enum.sort()

    assert result["required"] == ~w(installed screen_capture input_control probed_at)
    assert rows["items"]["additionalProperties"] == false
    assert Enum.sort(rows["items"]["required"]) == fields
    assert rows["items"]["properties"] |> Map.keys() |> Enum.sort() == fields
    assert rows["items"]["properties"]["status"]["enum"] == doctor_statuses()
    assert length(golden) < rows["maxItems"]
  end

  # The iMessage grant and confirmation goldens are terminal job views, because
  # each job's whole answer is the probe it finishes with (plus, for a
  # confirmation, its outcome). Each runs the real job against the live registry
  # with only the helper injected.
  test "the golden iMessage grant and confirmation results are the ones their jobs finish with" do
    cases = [
      {"imessage.grant.start", %{"service" => "automation"}},
      {"imessage.policy.confirm", %{}}
    ]

    for {method, params} <- cases do
      jobs = jobs()
      request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}
      opts = [operation_opts: [jobs: jobs] ++ imessage_sources()]

      assert {:ok, started} = Router.route(request, opts)
      assert {:ok, finished} = eventually_terminal(jobs, started["job_id"])

      assert finished["status"] == "completed"
      assert shape(finished) == shape(fixture_result(method, params))
    end
  end

  # The browser download's goldens are its two terminal views: the one a client
  # reads the browser's name from, and the one it reads the daemon's sentence
  # from. Each is the job the real run finishes with, against the live registry,
  # with only the downloads and the launcher's answer injected.
  test "the golden browser download views are the ones its job finishes with" do
    installed = fn -> {:ok, "/tmp/fermix-meetbot"} end
    found = fn -> {:ok, %{path: "/tmp/chrome", label: "Google Chrome for Testing"}} end

    cases = [
      {"job_get_browser_install_completed", fn -> {:ok, :installed} end, "completed"},
      {"job_get_browser_install_failed", fn -> {:error, {:browser_install_failed, 1}} end,
       "failed"}
    ]

    for {golden, install_browser, status} <- cases do
      jobs = jobs()

      opts = [
        operation_opts: [
          jobs: jobs,
          install: installed,
          install_browser: install_browser,
          resolve: found
        ]
      ]

      request = %{
        request_id: "req-1",
        protocol_version: 2,
        method: "browser.install.start",
        params: %{}
      }

      assert {:ok, started} = Router.route(request, opts)
      assert {:ok, finished} = eventually_terminal(jobs, started["job_id"])
      expected = named_fixture_result(golden)

      assert finished["status"] == status
      assert finished["kind"] == expected["kind"]
      assert finished["target"] == expected["target"]
      assert shape(finished) == shape(expected)
    end
  end

  # The section inventory is what three consumers walk, so a fixture that lists
  # a section the daemon does not serve, or omits one it does, is a client
  # rendering a pane that answers nothing.
  # The export is the Mac's inventory: `channels.imessage` exists only there
  # (M54 §12), and the app that vendors this contract is a Mac app. The host is
  # named rather than inherited so every CI leg compares the same list.
  #
  # Provider sections are the exception: there is one per descriptor, and which
  # providers exist is data every app reads from the daemon, not wire shape. The
  # inventory illustrates some of them, so a provider added to the engine need
  # not join it; it still adds its own `settings.get` golden (the test below).
  test "the golden section inventory is the one the daemon publishes" do
    published = Enum.map(Settings.sections(macos?: true), & &1.id)

    fixture =
      "settings.sections"
      |> fixture_result(%{})
      |> Map.fetch!("sections")
      |> Enum.map(& &1["id"])

    {fixture_providers, fixture_rest} = Enum.split_with(fixture, &provider_section?/1)
    {published_providers, published_rest} = Enum.split_with(published, &provider_section?/1)

    assert fixture_rest == published_rest
    assert fixture_providers -- published_providers == []
  end

  # PROTOCOL.md's vendoring note: `settings.get` has one golden per section. A
  # section the daemon publishes with none is one an app built from the goldens
  # refuses as "not published by this daemon", as the Mac's fake daemon did for
  # `accessories`; said here by name rather than as a shape mismatch.
  test "the separate coding permissions match the versioned settings fixtures" do
    for section <- ~w(harness harness_machine) do
      params = %{"section" => section, "coding_v" => 1}
      assert named_fixture_result("settings_get_code_" <> section) == fresh_home(params)
    end

    plain = named_fixture_result("settings_get_harness_machine")
    assert plain == fresh_home(%{"section" => "harness_machine"})
  end

  # A coding section as a Mac answers it that approved nothing yet and never turned
  # a terminal's requests on.
  defp fresh_home(params) do
    off = %{on?: false, state: :off, failed: nil}
    home = [snapshot: %{fermix_core: [harness: []]}, terminal_requests: off]
    opts = [macos?: true, computer?: false] ++ home
    assert {:ok, actual} = Router.route(request("settings.get", params), opts)
    json(actual)
  end

  test "every section the daemon publishes has its own settings.get golden" do
    goldens =
      for fixture <- fixtures(@successes),
          fixture["method"] == "settings.get",
          into: MapSet.new(),
          do: get_in(fixture, ["response", "result", "id"])

    for %{id: id} <- Settings.sections(macos?: true) do
      assert id in goldens, "the #{id} section has no settings.get golden"
    end
  end

  # The goldens illustrate the wire, not the catalog. A provider section's Model
  # row shows example options, and the models a daemon offers are data every app
  # reads at runtime (`settings_test.exs` pins the live row to `ModelCatalog`),
  # so a model added to the catalog moves no export an app vendors. What a golden
  # must still do is hold a value one of its own options can show: the app's
  # choice control drew a blank popup for `gpt-6-astra` while the golden's
  # options began at `gpt-5.6-sol`.
  test "every golden provider section holds one of its own models" do
    for fixture <- fixtures(@successes),
        String.starts_with?(fixture["name"], "settings_get_providers_") do
      result = fixture["response"]["result"]
      row = Enum.find(result["rows"], &(&1["key"] == "default_model"))

      assert_holds_offered_model(row, result["id"])
    end
  end

  defp provider_section?(id), do: String.starts_with?(id, "providers.")

  # The voice section's rows depend on the engine, and the section's first
  # golden runs the default one, so the rows only Live publishes (its backend
  # and whether calls join the chat, M56 §6) have a golden of their own. It is
  # the producer's own answer for a Live block: the same rows in the same
  # order, and the conversation row exactly.
  test "the golden Live voice section is the one the daemon publishes under Live" do
    realtime = [enabled: false, engine: "openai_live", model: "gpt-live-1", voice: "marin"]
    providers = [openai: [primary: true, default_model: "gpt-5.4"]]

    snapshot =
      Map.update(ConfigStore.current_snapshot(), :fermix_core, [], fn core ->
        core
        |> Keyword.put(:realtime, realtime)
        |> Keyword.put(:providers, providers)
        |> Keyword.put(:agent, [])
      end)

    {:ok, live} = Settings.get("realtime", snapshot: snapshot)
    golden = named_fixture_result("settings_get_realtime_live")

    assert Enum.map(golden["rows"], & &1["key"]) == Enum.map(live["rows"], & &1["key"])

    assert Enum.find(golden["rows"], &(&1["key"] == "realtime_conversation")) ==
             Enum.find(live["rows"], &(&1["key"] == "realtime_conversation"))
  end

  # M129: the Dictation section with speech on the computer chosen on a machine
  # that has a build for it and has not installed it yet: the case an app
  # draws the install for. The backend row and the Speech language row are
  # the daemon's own, exactly.
  test "the golden dictation section is the one the daemon publishes with speech on the computer" do
    transcription = [backend: "openai", dictation_backend: "local", speech_language: "en"]

    snapshot =
      Map.update(ConfigStore.current_snapshot(), :fermix_core, [], fn core ->
        Keyword.put(core, :transcription, transcription)
      end)

    opts = [releases: FermixTestSupport.SttPins.for_this_host(), always_on_server: false]
    {:ok, dictation} = Settings.get("dictation", [snapshot: snapshot] ++ opts)
    golden = named_fixture_result("settings_get_dictation")

    assert json(dictation) == golden
    assert Enum.map(golden["rows"], & &1["key"]) == ~w(dictation_backend speech_language)
  end

  # Grok (M70 §06) publishes the task-engine rows Live does, its own voices, and
  # the SpaceXAI provider's key row where the other engines publish OpenAI's, so
  # its section has a golden of its own: the same rows in the same order, and
  # the rows only Grok words its own way exactly.
  test "the golden Grok voice section is the one the daemon publishes under Grok" do
    realtime = [enabled: false, engine: "xai_realtime", model: "grok-voice-3.0", voice: "eve"]
    providers = [openai: [primary: true, default_model: "gpt-5.4"], xai: [api_key: "xai-test"]]

    snapshot =
      Map.update(ConfigStore.current_snapshot(), :fermix_core, [], fn core ->
        core
        |> Keyword.put(:realtime, realtime)
        |> Keyword.put(:providers, providers)
        |> Keyword.put(:agent, [])
      end)

    {:ok, grok} = Settings.get("realtime", snapshot: snapshot)
    golden = named_fixture_result("settings_get_realtime_grok")

    assert Enum.map(golden["rows"], & &1["key"]) == Enum.map(grok["rows"], & &1["key"])

    for key <- ~w(realtime_model realtime_voice realtime_backend xai_api_key) do
      assert Enum.find(golden["rows"], &(&1["key"] == key)) ==
               Enum.find(grok["rows"], &(&1["key"] == key)),
             key
    end
  end

  # A provider whose models are discovered live (OpenAI Codex) ships no catalog,
  # so its section offers nothing and holds the empty value until one is chosen.
  defp assert_holds_offered_model(%{"options" => [], "value" => value}, id),
    do: assert(value == "", id)

  defp assert_holds_offered_model(row, id),
    do: assert(Enum.any?(row["options"], &(&1["value"] == row["value"])), id)

  # Every kind and format a row may carry is pinned to the module, so a kind
  # added in Elixir fails here rather than reaching a client that cannot render
  # it.
  # The router publishes `realtime.engine` on the overview and the golden
  # carries it; the schema must declare it too, or the app decodes a field the
  # contract never promised (the declaration was lost once in a merge).
  test "the overview's realtime object declares the engine field", %{schema: schema} do
    realtime = schema["$defs"]["overview_get_result"]["properties"]["realtime"]

    assert Map.has_key?(realtime["properties"], "engine")
    assert "engine" in realtime["required"]
  end

  # A desktop's link to its primary names its state in one closed word, so an
  # app draws a quiet renewal apart from an outage.
  test "the schema's primary status vocabulary is the one home.status answers", %{
    schema: schema
  } do
    primary = schema["$defs"]["homePrimary"]

    assert "status" in primary["required"]

    assert primary["properties"]["status"]["enum"] == ManagementHome.primary_statuses()
  end

  # The summary's closed words (M75 lean v1 §7): an app maps each state to a
  # screen, each kind to a problem and each id to what it calls, and refuses
  # one outside its set.
  test "the schema's summary vocabulary is the one home.status answers", %{schema: schema} do
    defs = schema["$defs"]

    assert defs["homeSummary"]["properties"]["state"]["enum"] == HomeSummary.states()
    assert defs["homeSummaryDetail"]["properties"]["kind"]["enum"] == HomeSummary.problems()
    assert defs["homeSummaryAction"]["properties"]["id"]["enum"] == HomeSummary.actions()

    # M97: what Always On does not do yet names every id Copy holds.
    not_yet = defs["homeSummaryDetail"]["properties"]["not_yet"]

    for id <- Copy.not_yet_ids(),
        do: assert(not_yet["description"] =~ Atom.to_string(id), "not_yet #{id}")

    result = defs["home_status_result"]["properties"]
    assert Enum.all?(~w(summary disk version), &Map.has_key?(result, &1))
  end

  # Each state family's golden is the record the engine builds from invented
  # facts (`HomeSummaryGoldens`), and the first one's summary is what the
  # router answers for its case, so no golden says what the engine does not.
  test "the golden home.status summaries are the engine's own" do
    for {name, result} <- HomeSummaryGoldens.rows() do
      assert named_fixture_result(name) == json(result),
             "the #{name} golden no longer matches what the engine builds"
    end

    {"home.status", params, opts} = Enum.find(router_cases(), &(elem(&1, 0) == "home.status"))
    request = %{request_id: "req-1", protocol_version: 2, method: "home.status", params: params}
    {:ok, %{"summary" => summary}} = Router.route(request, opts)

    assert named_fixture_result("home_status")["summary"] == json(summary)

    detail_keys = Map.keys(schema_detail_properties())

    for {_name, %{"summary" => %{"detail" => detail}}} <- HomeSummaryGoldens.rows(),
        do: assert(Map.keys(detail) -- detail_keys == [])
  end

  # M91 E3: every `accessories.*` golden is the router's own answer to its
  # case, value for value, and each family of the status the Pet screens draw
  # is the engine's own picture of its invented facts.
  test "the golden accessories answers are the engine's own" do
    for {method, params, opts, golden} <- AccessoryGoldens.cases() do
      request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}
      assert {:ok, result} = Router.route(request, operation_opts: [accessories: opts])

      assert named_fixture_result(golden) == json(result),
             "the #{golden} golden no longer matches what the engine answers"
    end

    for {name, result} <- AccessoryGoldens.rows() do
      assert named_fixture_result(name) == json(result),
             "the #{name} golden no longer matches what the engine builds"
    end
  end

  test "the golden accessories refusals are the engine's own" do
    id = AccessoryGoldens.record().accessory_id

    refused =
      AccessoryGoldens.base(
        records: {:ok, [AccessoryGoldens.record()]},
        provider_opts: [
          status: AccessoryGoldens.running([]),
          replies: %{
            call_start: {:error, {:refused, "call_in_progress"}},
            call_end: {:error, :stale_call}
          }
        ]
      )

    cases = [
      {"unavailable_accessories_call_refused", "accessories.call.start", %{"accessory_id" => id}},
      {"changed_accessories_call", "accessories.call.end",
       %{"accessory_id" => id, "call_id" => "voice-7c2e41d9"}}
    ]

    for {name, method, params} <- cases do
      request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}

      assert {:error, code, details} =
               Router.route(request, operation_opts: [accessories: refused])

      assert Atom.to_string(code) == golden_error_code(name)
      assert details == golden_error_details(name)
    end
  end

  defp golden_error_code(name) do
    @errors |> fixtures() |> Enum.find(&(&1["name"] == name)) |> Map.fetch!("code")
  end

  # M94 §12: every Phone calls golden is the engine's own answer to its case,
  # value for value, drawn from `PhoneCallGoldens`' invented calls.
  test "the golden phone calls answers are the engine's own" do
    for {golden, world, method, params} <- @phone_call_goldens ++ @grok_phone_call_goldens do
      request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}

      assert {:ok, result} =
               Router.route(request, operation_opts: [phone_calls: phone_world(world)])

      assert named_fixture_result(golden) == json(result),
             "the #{golden} golden no longer matches what the engine answers"
    end
  end

  # The section's goldens are what their homes publish: phone calls set up
  # and on, both credentials stored, calling with GPT-Live while Talk to
  # Fermix speaks with Grok, and the other way round.
  test "the golden Phone calls sections are the ones the daemon publishes" do
    for {golden, home, world} <- [
          {"settings_get_phone_calls", :gpt_live, :empty},
          {"settings_get_phone_calls_grok", :grok, {:grok, :empty}}
        ] do
      {:ok, view} =
        Settings.get("phone_calls",
          snapshot: PhoneCallGoldens.snapshot(home),
          phone_calls: PhoneCallGoldens.world(world)
        )

      assert named_fixture_result(golden) == json(view), golden
    end
  end

  test "the golden phone calls refusals are the engine's own" do
    in_progress = PhoneCallGoldens.world(:in_progress)
    history = PhoneCallGoldens.world(:history)
    stop = fn id, opts -> phone_route("phone_calls.stop", %{"call_id" => id}, opts) end

    cases = [
      {"unavailable_phone_calls_credential_in_use",
       Router.route(
         %{
           request_id: "req-1",
           protocol_version: 2,
           method: "secret.set",
           params: %{"id" => "openai_api_key", "value" => "sk-another-invented-key"}
         },
         secret_writer: &Secrets.set(&1, &2, phone_calls: in_progress)
       )},
      {"unavailable_phone_calls_call_ended", stop.(PhoneCallGoldens.ids().ended, history)},
      {"unavailable_phone_calls_restart_held",
       Router.route(
         %{
           request_id: "req-1",
           protocol_version: 2,
           method: "lifecycle.prepare_restart",
           params: %{}
         },
         lifecycle_server: lifecycle_server(),
         operation_opts: [phone_calls: in_progress]
       )},
      {"unavailable_phone_calls_confirm_in_progress",
       phone_route(
         "phone_calls.recovery.confirm",
         %{"call_id" => PhoneCallGoldens.ids().in_progress},
         in_progress
       )},
      # The lost dispatch's answer never came: a minute after its claim it
      # could still be placed, so the owner's word is not taken yet.
      {"unavailable_phone_calls_confirm_not_yet",
       phone_route(
         "phone_calls.recovery.confirm",
         %{"call_id" => PhoneCallGoldens.ids().lost},
         :lost
         |> PhoneCallGoldens.world()
         |> Keyword.put(:now, DateTime.add(PhoneCallGoldens.now(), -60, :second))
       )},
      {"invalid_params_phone_calls_call_id", stop.("pc_9f8e7d6c5b4a", history)},
      {"invalid_params_phone_calls_caller_number",
       Router.route(%{
         request_id: "req-1",
         protocol_version: 2,
         method: "settings.apply",
         params: %{
           "section" => "phone_calls",
           "values" => %{"phone_calls_caller_number" => "4155550142"}
         }
       })}
    ]

    for {name, answer} <- cases do
      assert {:error, code, details} = answer, name
      assert Atom.to_string(code) == golden_error_code(name), name
      assert details == golden_error_details(name), name
    end
  end

  # The closed words a phone call view, the status and the recovery view
  # publish are the ones the modules that mint them use.
  test "the schema's phone call vocabulary matches the modules that mint it", %{schema: schema} do
    defs = schema["$defs"]

    assert defs["phoneCallsSummary"]["properties"]["state"]["enum"] ==
             ManagementPhoneCalls.summary_states()

    missing = defs["phoneCallsReadiness"]["properties"]["missing"]
    requirement = missing["items"]["properties"]

    assert requirement["requirement"]["enum"] ==
             Enum.map(PhoneCallReadiness.reasons(), &Atom.to_string/1)

    assert missing["maxItems"] == length(PhoneCallReadiness.reasons())

    # The engines a status and a call name are the certified profiles'. A
    # call's is optional: it came after the method, and a client that finds
    # none names no engine for the call.
    engines = Enum.map(CarrierProfile.all(), & &1.engine_name)
    status = defs["phone_calls_status_result"]["properties"]["engine"]["properties"]
    assert status["name"]["enum"] == engines

    for view <- ~w(phoneCall phoneCallRecovery) do
      assert defs[view]["properties"]["engine_name"]["enum"] == engines, view
      refute "engine_name" in defs[view]["required"], view
    end

    call = defs["phoneCall"]["properties"]

    assert call["state"]["enum"] ==
             PhoneCallsSql.non_terminal_statuses() ++
               ["stopping"] ++ PhoneCallsSql.terminal_statuses()

    assert call["outcome"]["enum"] == ["pending" | PhoneCallsSql.terminal_outcomes()]
    # A call hung up with nothing established reads `finished`, its label among
    # the outcome's own words.
    assert "finished" in call["outcome"]["enum"]
    assert call["label"]["description"] =~ "Needs a decision, Finished)"
    assert call["report"]["enum"] == PhoneCallsSql.report_statuses()

    # A call never placed claims no voice time, so its state is null too.
    assert defs["phoneCallUsage"]["properties"]["voice_state"]["enum"] ==
             PhoneCallsSql.usage_states() ++ [nil]

    assert call["placed"]["enum"] == ~w(yes no unknown)

    assert defs["phoneCallRecovery"]["properties"]["state"]["enum"] ==
             PhoneCallsSql.uncertain_statuses()
  end

  # Every phone call golden, the Grok home's among them, holds the shape the
  # schema declares: each view carries every field its definition requires
  # and none it does not declare, each closed word is among its words, and
  # the status's engine and readiness are inside theirs.
  test "every phone call golden carries the shape the schema declares", %{schema: schema} do
    defs = schema["$defs"]

    goldens =
      Enum.filter(fixtures(@successes), &String.starts_with?(&1["method"], "phone_calls."))

    assert length(goldens) == length(@phone_call_goldens ++ @grok_phone_call_goldens)

    for record <- goldens, {view, name} <- phone_views(record) do
      assert_declared(view, defs[name], "#{record["name"]} #{name}")
    end

    for %{"method" => "phone_calls.status"} = record <- goldens do
      result = record["response"]["result"]
      status = defs["phone_calls_status_result"]["properties"]
      missing = defs["phoneCallsReadiness"]["properties"]["missing"]

      assert_declared(result["engine"], status["engine"], "#{record["name"]} engine")
      assert length(result["readiness"]["missing"]) <= missing["maxItems"]

      for item <- result["readiness"]["missing"],
          do: assert_declared(item, missing["items"], "#{record["name"]} readiness")
    end
  end

  defp phone_views(%{
         "method" => "phone_calls.recovery.get",
         "response" => %{"result" => result}
       }),
       do: Enum.map(result["calls"], &{&1, "phoneCallRecovery"})

  defp phone_views(%{"response" => %{"result" => result}}) do
    calls = Map.get(result, "calls", []) ++ List.wrap(result["call"])
    Enum.map(calls, &{&1, "phoneCall"})
  end

  defp assert_declared(view, definition, where) do
    properties = definition["properties"]

    assert definition["required"] -- Map.keys(view) == [], "#{where} lacks a required field"
    assert Map.keys(view) -- Map.keys(properties) == [], "#{where} has a field not declared"

    for {key, value} <- view, is_list(properties[key]["enum"]) do
      assert value in properties[key]["enum"], "#{where}: #{key} #{inspect(value)} is not a word"
    end
  end

  defp phone_route(method, params, opts) do
    request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}
    Router.route(request, operation_opts: [phone_calls: opts])
  end

  # The goldens' worlds (`PhoneCallGoldens.world/1`); `:lost_off` is the lost
  # dispatch with phone calls turned off.
  defp phone_world(:lost_off),
    do: :lost |> PhoneCallGoldens.world() |> Keyword.update!(:config, &%{&1 | enabled: false})

  # The Grok home with the setup only Grok needs missing: its key, a route
  # around the network proxy and the phone helper.
  defp phone_world(:grok_needs_setup) do
    missing = [api_key?: false, sip_password?: true, route?: false, phone_helper?: false]

    {:grok, :empty}
    |> PhoneCallGoldens.world()
    |> Keyword.put(:readiness, PhoneCallGoldens.host() ++ missing)
  end

  defp phone_world(world), do: PhoneCallGoldens.world(world)

  defp phone_calls_cases do
    for {_golden, world, method, params} <- @phone_call_goldens,
        do: {method, params, [operation_opts: [phone_calls: phone_world(world)]]}
  end

  # Always On setup §3.4: `home.act`'s golden is the router's own answer to
  # its case, the code for the owner's server cancelled, and its `changed`
  # refusal says so in a sentence and carries nothing else.
  test "the golden home.act answer and its changed refusal are the engine's own" do
    {"home.act", params, opts} = Enum.find(router_cases(), &(elem(&1, 0) == "home.act"))
    request = %{request_id: "req-1", protocol_version: 2, method: "home.act", params: params}
    {:ok, answer} = Router.route(request, opts)

    assert named_fixture_result("home_act") == json(answer)

    assert golden_error_details("changed") == %{
             "sentence" => "Always On changed since this was shown, so look at it again."
           }
  end

  # Review F10 (D18): `own_server`'s answer, the code with both commands, is
  # the router's own for its case: the apps decode it from this golden.
  test "the golden own_server answer is the engine's own" do
    {params, opts} = own_server_act_case()
    request = %{request_id: "req-1", protocol_version: 2, method: "home.act", params: params}
    {:ok, answer} = Router.route(request, opts)

    assert %{"result" => %{"tailscale" => %{"command" => _joins}}} = answer
    assert named_fixture_result("home_act_own_server") == json(answer)
  end

  # M97 D28c: the server's answer to a linked Mac's Restart <server>, and the
  # Mac's answer to the step its screen offers, are the router's own.
  test "the golden Restart <server> answers are the router's own" do
    {"home.restart", params, opts} = restart_case()
    assert {:ok, answer} = Router.route(request("home.restart", params), opts)
    assert named_fixture_result("home_restart") == json(answer)

    {params, opts} = restart_server_act_case()
    assert {:ok, answer} = Router.route(request("home.act", params), opts)
    assert named_fixture_result("home_act_restart_server") == json(answer)

    restart = HomeSummary.restart_server_action(@golden_server)
    assert hd(answer["summary"]["detail"]["alternatives"]) == restart
  end

  # M97 §3.1, §7.5: Add a computer's code and the computer added are the
  # router's own answers, each to the step as the screen before it offers it.
  test "the golden Add a computer answers are the engine's own" do
    for {golden, step} <- computer_act_cases() do
      {params, opts} = step.()
      assert {:ok, answer} = Router.route(request("home.act", params), opts), golden
      assert named_fixture_result(golden) == json(answer), golden
    end
  end

  # M97 §3.2, §7.3: a server lists its computers (with the notice that it
  # left out the settings it inherited), a linked Mac that moved before M97
  # waits for the owner's review, and the Mac that sets Always On up shows
  # what it keeps on for its server after the move. Each golden is the record
  # `Management.Home.picture/1` builds from invented facts, its computers the
  # ones `Computers.list/1` joins from their rows, sessions and records, and
  # its summary the one `HomeSummary.summary/1` answers for the same facts.
  test "the golden M97 home.status pictures are the engine's own" do
    detail_keys = Map.keys(schema_detail_properties())

    for {name, record} <- computer_status_goldens() do
      assert named_fixture_result(name) == json(record),
             "the #{name} golden no longer matches what the engine builds"

      assert Map.keys(record["summary"]["detail"]) -- detail_keys == []
    end
  end

  # `computers.rename` answers the computer under its new name as
  # `home.status` lists it; a name another computer holds, a computer the home
  # does not have, and `home.act` offers to keep that are not a list each
  # answer `invalid_params` with their field and sentence.
  test "the golden M97 answers and refusals are the router's own" do
    {"computers.rename", params, opts} = computers_case()

    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "computers.rename",
      params: params
    }

    assert {:ok, answer} = Router.route(request, opts)
    assert named_fixture_result("computers_rename") == json(answer)

    refusals = [
      {"invalid_params_computers_rename_name", "computers.rename",
       %{"device_id" => @loft_id, "name" => "studio-mac"}},
      {"invalid_params_computers_rename_device_id", "computers.rename",
       %{"device_id" => "0b8c2f61-7d4e-4a39-a5f2-e81c3d6b9047", "name" => "spare-linux"}},
      {"invalid_params_home_act_keep_offers", "home.act",
       %{"action" => "move_now", "key" => "k", "input" => %{"keep_offers" => "files"}}}
    ]

    for {name, method, params} <- refusals do
      {_method, _params, opts} = computers_case()
      request = %{request_id: "req-1", protocol_version: 2, method: method, params: params}

      assert {:error, :invalid_params, details} = Router.route(request, opts)
      assert details == golden_error_details(name), name
    end
  end

  # M97 §3.1, §3.3, §7.5: a computer's code, the owner's answer to the
  # computer that asks, the join on the computer itself and its leaving, each
  # the router's own answer; and each refusal in its own sentence.
  test "the golden join answers and refusals are the router's own" do
    for {{method, params, opts}, golden} <- Enum.zip(join_cases(), @join_goldens) do
      assert {:ok, answer} = Router.route(request(method, params), opts), method
      assert named_fixture_result(golden) == json(answer), golden
    end

    for {name, code, method, params, opts} <- join_refusals() do
      assert {:error, ^code, details} = Router.route(request(method, params), opts), name
      assert details == golden_error_details(name), name
    end
  end

  # M97 §6.3: what Fermix on its server did on this computer, read from its
  # own journal: an answer, a refusal before anything ran, and one that runs,
  # each with the owner's words for its capability and op.
  test "the golden computer journal is the router's own" do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("contract_journal")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)
    dir = Journal.dir(home)
    echo = "inv-gk4zq7m2xw5bj8c3tn6vd9hpra"
    at = ~U[2031-06-08 09:14:02.120Z]

    for record <- [
          {:started,
           %{
             id: echo,
             at: at,
             capability: "system",
             op: "echo",
             target: "echo",
             origin: :chat,
             epoch: 3,
             turn_session: "main-12"
           }},
          {:finished,
           %{
             id: echo,
             at: DateTime.add(at, 4, :millisecond),
             status: :ok,
             result_bytes: 96,
             duration_ms: 4
           }},
          {:finished,
           %{
             id: "inv-r2m7x4kq9vb3wz6hc8tj5nd2fe",
             at: ~U[2031-06-08 09:20:41.500Z],
             status: :refused,
             refusal: :off,
             result_bytes: 151,
             duration_ms: 0,
             capability: "files",
             op: "file.write",
             target: "drafts/plan.txt",
             origin: :scheduled
           }},
          {:started,
           %{
             id: "inv-t5bn8q3zk7mx2cw9vh4dj6rpfa",
             at: ~U[2031-06-08 09:22:10.000Z],
             capability: "shell",
             op: "shell.run",
             target: "ls drafts",
             origin: :chat,
             epoch: 3,
             turn_session: "main-12"
           }}
        ] do
      :ok =
        case record do
          {:started, fields} -> Journal.append_started(dir, fields)
          {:finished, fields} -> Journal.append_finished(dir, fields)
        end
    end

    request = %{
      request_id: "req-computer-journal-1",
      protocol_version: 2,
      method: "computer.journal.list",
      params: %{"limit" => 20}
    }

    assert {:ok, answer} = Router.route(request, operation_opts: [home: home])
    assert named_fixture_result("computer_journal_list") == json(answer)
  end

  # M97 §7.4: the Stop beside the mark a linked computer's app draws while its
  # server controls the screen. The golden is the answer for a held screen.
  test "the golden screen stop is the one a computer answers for a held screen" do
    {spec, _knobs} = ScreenHelperDouble.driver(self())
    name = :"contract_seat_#{System.unique_integer([:positive])}"
    home = SafeRm.make_tmp_dir!("contract_seat")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    start_supervised!(
      {Seat,
       name: name,
       driver: fn -> {:ok, spec} end,
       home: home,
       changed: fn -> :ok end,
       timer: fn _message, _delay -> make_ref() end}
    )

    {:ok, _held} = Seat.acquire(name, "cua_golden")

    request = %{
      request_id: "req-computer-screen-stop-1",
      protocol_version: 2,
      method: "computer.screen.stop",
      params: %{}
    }

    assert {:ok, answer} = Router.route(request, operation_opts: [seat: name])
    assert named_fixture_result("computer_screen_stop") == json(answer)
    assert {:ok, %{"stopped" => false}} = Router.route(request, operation_opts: [seat: name])
  end

  # M61: what an app runs in a terminal to sign Claude Code in.
  test "the golden sign-in command is the one a computer with Claude Code answers" do
    request = %{
      request_id: "req-computer-sign-in-1",
      protocol_version: 2,
      method: "computer.sign_in_command",
      params: %{"vendor" => "claude"}
    }

    found = fn "claude" -> "/Users/pat/.local/bin/claude" end
    opts = [find_executable: found, config_dir: fn "claude" -> nil end]
    assert {:ok, answer} = Router.route(request, operation_opts: opts)
    assert named_fixture_result("computer_sign_in_command") == json(answer)
  end

  # M97 §7.2: a computer linked to its server publishes `computer`, what Fermix
  # on the server may use on it, among its own sections; its inventory is the
  # server's sections and its own (provider sections are data, as above), and
  # the section's golden is the one it answers for its switches. The server is
  # an Always On server's primary, so its Backup settings are among its own
  # (ALWAYS_ON_PANE §3.12, D18).
  test "the golden linked computer's sections are the ones it publishes" do
    server = fn request, _opts ->
      Router.route(request, macos?: false, computer?: false, server_primary?: true)
    end

    sections = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "settings.sections",
      params: %{}
    }

    # M97 §19: the server says it applies the rule, so its machine sections
    # are listed under its name, and this computer's own follow as
    # `computer` and `computer.<id>`.
    assert {:ok, composed} =
             Router.route(sections,
               macos?: true,
               computer?: true,
               primary_forward: server,
               linked_server: %{name: "garden-server", machine_settings: true}
             )

    golden = named_fixture_result("settings_sections_computer")
    ids = fn result -> Enum.map(result["sections"], & &1["id"]) end
    {fixture_providers, fixture_rest} = Enum.split_with(ids.(golden), &provider_section?/1)
    {published_providers, published_rest} = Enum.split_with(ids.(composed), &provider_section?/1)

    assert fixture_rest == published_rest
    assert fixture_providers -- published_providers == []

    assert Enum.drop_while(fixture_rest, &(&1 != "computer")) ==
             ~w(computer computer.sandbox computer.browser computer.computer_use
                computer.computer_history)

    assert Enum.reject(golden["sections"], &provider_section?(&1["id"])) ==
             Enum.reject(composed["sections"], &provider_section?(&1["id"]))

    assert golden["primary_missing"] == composed["primary_missing"]

    snapshot =
      computer_snapshot(
        enabled: true,
        reviewed: true,
        files_and_shell: true,
        browser: true
      )

    params = %{"section" => "computer"}
    get = %{request_id: "req-1", protocol_version: 2, method: "settings.get", params: params}

    assert {:ok, view} = Router.route(get, macos?: true, computer?: true, snapshot: snapshot)
    assert named_fixture_result("settings_get_computer") == json(view)
  end

  # M89 D13: a server whose build has no Apple Maps helper and whose Mac
  # offers places shows that place search runs there; the golden is the
  # section the code answers for that home.
  test "the golden server web search section is the one the code publishes" do
    snapshot =
      Map.update(ConfigStore.current_snapshot(), :fermix_core, [], fn core ->
        Keyword.put(core, :tools, web_search: [backend: :duckduckgo], place_search: [])
      end)

    places = %{id: "places", state: :on, sentence: nil, detail: nil}

    row = %{
      device_id: @desktop_id,
      name: "studio-mac",
      platform: "macos",
      last_seen: ~U[2031-05-04 11:58:00Z],
      backups: true,
      connected: false,
      since: nil
    }

    computers = [
      role: :primary,
      rows: fn -> {:ok, [row]} end,
      live: %{},
      records: %{@desktop_id => %{engine_version: "1.2.3", offers: [places]}},
      version: "1.2.3"
    ]

    assert {:ok, view} =
             Settings.get("web_search",
               snapshot: snapshot,
               host: %{profile: :linux_package_cli, os: :linux},
               computers_opts: computers
             )

    assert named_fixture_result("settings_get_web_search_computer") == json(view)
  end

  # M97 D24: the notetaker row an Always On server answers says Google Meet
  # cannot run there before the Meetings pane offers anything; the golden is
  # the server's own row for a notetaker it never installed, its Zoom app set
  # up.
  test "the golden server notetaker row is the one the server answers" do
    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "setup.detect",
      params: %{"targets" => ["meetbot"]}
    }

    probes = [
      meetbot_installed: fn -> false end,
      meetbot_browser_installed: fn -> flunk("the browser was read with no sidecar") end,
      meetbot_signed_in: fn -> flunk("the sign-in was read with no sidecar") end,
      meet_here: fn -> {:error, :meet_unavailable_on_server} end,
      meet_zoom: fn -> true end
    ]

    assert {:ok, result} = Router.route(request, operation_opts: [probes: probes])
    assert named_fixture_result("setup_detect_server") == json(result)
  end

  # `available` came after setup.detect, with no method minimum of its own:
  # an older engine's notetaker row has none, which a newer app reads as
  # available. So the schema lets the notetaker's row leave it out, and still
  # keeps it off every other row.
  # The notetaker's row and speech on the computer's (M129) carry it; an older
  # engine's rows have none, and no other row ever does.
  test "the notetaker and speech rows may leave available out, and no other row carries it", %{
    schema: schema
  } do
    result = schema["$defs"]["detectResult"]
    refute "available" in result["required"]

    carriers =
      Enum.find(
        result["allOf"],
        &(get_in(&1, ["if", "properties", "target", "enum"]) == ["meetbot", "local_stt"])
      )

    refute "available" in (get_in(carriers, ["then", "required"]) || [])
    assert carriers["else"] == %{"not" => %{"required" => ["available"]}}
  end

  # M97 D28: a computer linked to its server lists the server's jobs, then the
  # ones it started itself, whose ids name it (`computer.job:<id>`) as
  # job.get takes them; the golden is that composed list.
  test "the golden linked computer's job list is the one it composes" do
    server_jobs = jobs()
    _theirs = probe_job(server_jobs, blocking_probe())
    server = fn request, _opts -> Router.route(request, operation_opts: [jobs: server_jobs]) end

    own = [server: jobs_server(computer?: true)]
    _mine = probe_job(own, blocking_probe())

    request = %{request_id: "req-1", protocol_version: 2, method: "job.list", params: %{}}

    assert {:ok, composed} =
             Router.route(request, primary_forward: server, operation_opts: [jobs: own])

    golden = named_fixture_result("job_list_computer")

    owners = fn result ->
      Enum.map(result["jobs"], &(&1["job_id"] |> String.split(":") |> hd()))
    end

    assert shape(json(composed)) == shape(golden)
    assert owners.(golden) == ["job", "computer.job"]
    assert owners.(json(composed)) == owners.(golden)
    assert golden["primary_missing"] == composed["primary_missing"]
  end

  test "the schema's row vocabulary matches the settings module", %{schema: schema} do
    row = schema["$defs"]["settingsRow"]["properties"]
    %{kinds: kinds, formats: formats} = Settings.vocabulary()

    assert row["kind"]["enum"] == Enum.map(kinds, &Atom.to_string/1)
    assert row["format"]["enum"] == Enum.map(formats, &Atom.to_string/1) ++ [nil]
  end

  # The row contract is "every field is always present", and the schema closes
  # the object, so a field added in Elixir and not declared here is a frame the
  # app's own validator refuses. Pinned to a built row rather than to a golden:
  # the builder is what mints the shape, and a golden can only lag it.
  test "the schema declares exactly the fields a row carries", %{schema: schema} do
    settings_row = schema["$defs"]["settingsRow"]
    fields = "key" |> Row.new(:text, "Label", restart: false) |> Map.keys() |> Enum.sort()

    assert settings_row["additionalProperties"] == false
    assert Enum.sort(settings_row["required"]) == fields
    assert settings_row["properties"] |> Map.keys() |> Enum.sort() == fields
  end

  # An example stands in an empty text or list field. A row with no such field
  # to show it in refuses one (a secret's above all), and so does an empty one,
  # which would show nothing where the client's own prompt stood.
  test "a row carries an example only where an empty field can show it" do
    assert Row.new("k", :text, "Label", restart: false, example: "id")["example"] == "id"
    assert Row.new("k", :list, "Label", restart: false, example: "news")["example"] == "news"
    assert Row.new("k", :secret, "Label", restart: false)["example"] == nil

    for {kind, example} <- [secret: "PK7Q2ZTW9M", toggle: "on", number: "5", text: ""] do
      assert_raise ArgumentError, ~r/unshowable example/, fn ->
        Row.new("k", kind, "Label", restart: false, example: example)
      end
    end
  end

  # Every job kind, status word and failure code a client may meet is pinned to
  # the module that mints them, so a kind added in Elixir fails here rather than
  # reaching a client whose decoder has never heard of it.
  test "the schema's job vocabulary matches the jobs module", %{schema: schema} do
    defs = schema["$defs"]

    assert defs["jobKind"]["enum"] == Enum.map(Jobs.kinds(), &Atom.to_string/1)
    assert defs["jobFailure"]["properties"]["code"]["enum"] == Jobs.failure_codes()
  end

  # A phase the daemon can report and the contract does not publish is a token a
  # client has no sentence for, so it draws nothing. PROTOCOL.md is where the
  # vocabulary is published, and this pins it to the module.
  test "PROTOCOL.md publishes every phase a job may report" do
    doc = File.read!(@protocol_doc)

    for kind <- Jobs.kinds(), phase <- Jobs.phases(kind) do
      assert doc =~ "`#{phase}`", "PROTOCOL.md does not publish the #{kind} phase #{phase}"
    end
  end

  # A status a plugin row can carry and the contract does not publish is a word
  # nobody reading a support log can look up, and a verb the daemon mints and
  # the contract does not name is a button label with no provenance. Both sets
  # are derived from the modules that mint them, so one added in Elixir fails
  # here rather than reaching a client.
  test "the schema's plugin vocabulary matches the modules that mint it", %{schema: schema} do
    published = schema["x-plugin-vocabulary"]

    assert published["statuses"] == Enum.map(PluginRow.statuses(), &Atom.to_string/1)
    assert published["verbs"] == PluginRow.verbs()
    assert published["actions"] == PluginRow.actions()
    assert published["runtime_kinds"] == PluginRow.runtime_kinds()
    assert published["auth_kinds"] == PluginRow.auth_kinds()
    assert published["setting_kinds"] == PluginRow.setting_kinds()
  end

  # An MCP server row's closed sets are published once, beside the plugin
  # vocabulary, and pinned to the builder that mints them (M74 §5).
  test "the schema's MCP server vocabulary matches the row builder", %{schema: schema} do
    published = schema["x-mcp-server-vocabulary"]
    defs = schema["$defs"]

    assert published["statuses"] == Enum.map(McpRow.statuses(), &Atom.to_string/1)
    assert published["actions"] == McpRow.actions()
    assert published["auth_states"] == McpRow.auth_states()
    assert defs["mcpServerAction"]["enum"] == McpRow.actions()

    assert defs["mcpServerRow"]["properties"]["auth"]["properties"]["state"]["enum"] ==
             McpRow.auth_states()
  end

  # The row is "every field always present" and the schema closes it, so a
  # field added in Elixir and not declared is a frame the app refuses. `tools`
  # is the one field only `mcp.servers.get` carries.
  test "the schema declares exactly the fields an MCP server row carries", %{schema: schema} do
    row_def = schema["$defs"]["mcpServerRow"]
    tool_def = schema["$defs"]["mcpServerTool"]
    [server] = McpConfig.from_toml(@mcp_router_toml) |> Enum.filter(&(&1.name == "linear"))
    tools = [%{name: "t", title: nil, description: nil, read_only: false, destructive: false}]

    entry = %{
      mcp_entry(:ready, nil)
      | discovery: %{tool_count: 1, server_info: nil, tools: tools}
    }

    row = McpRow.build(server, mcp_facts(%{entry: entry}), tools?: true)
    fields = row |> Map.delete("tools") |> Map.keys() |> Enum.sort()

    assert row_def["additionalProperties"] == false
    assert Enum.sort(row_def["required"]) == fields
    assert row_def["properties"] |> Map.keys() |> Enum.sort() == Enum.sort(["tools" | fields])
    assert Enum.sort(tool_def["required"]) == row["tools"] |> hd() |> Map.keys() |> Enum.sort()
  end

  # The golden rows are what the builder writes for the facts they illustrate,
  # sentences included, so a word changed in Elixir fails here rather than
  # reaching an app that renders the golden's.
  test "the golden MCP server rows are the ones the row builder writes" do
    servers = Map.new(McpConfig.from_toml(@mcp_golden_toml), &{&1.name, &1})
    get = named_fixture_result("mcp_servers_get")["server"]
    facts = mcp_golden_facts(Enum.map(get["tools"], &tool_metadata/1))
    build = fn name, opts -> McpRow.build(servers[name], facts[name], opts) end

    assert named_fixture_result("mcp_servers_list")["servers"] ==
             Enum.map(~w(filesystem github linear notes postgres), &build.(&1, []))

    assert get == build.("linear", tools?: true)
    assert named_fixture_result("mcp_servers_add_remote_key")["server"] == build.("context7", [])
  end

  # A signed-in row and an expired one, from the grant facts `OAuth.Grant`
  # reads (M74 E5), sentences, actions, account and issuer included.
  test "the golden signed-in and expired MCP server rows are the ones the row builder writes" do
    [server] = McpConfig.from_toml(@mcp_sign_in_toml)
    signed_in = named_fixture_result("mcp_servers_get_signed_in")["server"]

    discovery = %{
      tool_count: 2,
      server_info: info("linear", "Linear", "1.4.2"),
      tools: Enum.map(signed_in["tools"], &tool_metadata/1)
    }

    grant = %{
      state: :signed_in,
      account_label: "owner@example.com",
      issuer: "https://mcp.linear.app",
      wanted_scopes: []
    }

    ready =
      mcp_facts(%{
        entry: %{mcp_entry(:ready, nil) | discovery: discovery},
        alive?: true,
        grant: grant
      })

    asked = %{mcp_entry(:reauthorization_required, :sign_in_required) | discovery: discovery}
    expired = mcp_facts(%{entry: asked, grant: %{grant | state: :expired}})

    assert signed_in == McpRow.build(server, ready, tools?: true)

    assert named_fixture_result("mcp_servers_get_expired")["server"] ==
             McpRow.build(server, expired, tools?: true)
  end

  # `auth.start mcp:linear`, the job it starts read while it discovers and once
  # it completed, `auth.logout mcp:linear`, and the refusals, each driven
  # through the router with only the sign-in itself stood in for. The job id
  # and the clock are the daemon's, so they are the golden's only free fields.
  test "the golden MCP sign-in answers are the ones the router writes" do
    servers = McpConfig.from_toml(@mcp_sign_in_toml)
    jobs = jobs()
    test = self()

    login = fn %{name: "linear"}, login_opts ->
      Keyword.fetch!(login_opts, :phase).("discovering")
      send(test, {:discovering, self()})
      receive do: (:go -> :ok)
      Keyword.fetch!(login_opts, :phase).("registering")

      :ok =
        Keyword.fetch!(login_opts, :opener).(
          named_fixture_result("auth_start_mcp")["authorize_url"]
        )

      receive do: (:finish -> {:ok, %{account_label: "owner@example.com"}})
    end

    opts = [operation_opts: [jobs: jobs, servers: fn -> servers end, mcp_login: login]]

    start =
      Task.async(fn ->
        Router.route(request("auth.start", %{"provider" => "mcp:linear"}), opts)
      end)

    assert_receive {:discovering, run}

    {:ok, [%{"job_id" => job_id}]} = Jobs.list(jobs)
    {:ok, view} = Router.route(request("job.get", %{"job_id" => job_id}), opts)
    assert view == volatile(named_fixture_result("job_get_auth_discovering"), view)

    send(run, :go)
    assert {:ok, started} = Task.await(start)
    assert started == volatile(named_fixture_result("auth_start_mcp"), started)

    send(run, :finish)
    {:ok, _terminal} = eventually_terminal(jobs, job_id)
    {:ok, completed} = Router.route(request("job.get", %{"job_id" => job_id}), opts)
    assert completed == volatile(named_fixture_result("job_get_auth_completed"), completed)

    logout_opts = [
      operation_opts: [
        servers: fn -> servers end,
        mcp_forget: fn "linear" -> :ok end,
        mcp_supervisor: __MODULE__.FakeMcpTree
      ]
    ]

    {:ok, logout} =
      Router.route(request("auth.logout", %{"provider" => "mcp:linear"}), logout_opts)

    assert logout == %{"restart" => Settings.restart()}
    assert shape(logout) == shape(named_fixture_result("auth_logout_mcp"))
  end

  test "the golden MCP sign-in refusals are the ones the router answers" do
    servers =
      McpConfig.from_toml(~S"""
      [mcp.servers.files]
      command = "/bin/sh"

      [mcp.servers.keyed]
      transport = "http"
      url = "https://mcp.example.com/mcp"
      auth = "header"
      key_header = "X-Key"
      header_secrets = ["X-Key"]

      [mcp.servers.open]
      transport = "http"
      url = "https://mcp.example.com/mcp"
      auth = "none"
      """)

    opts = [operation_opts: [servers: fn -> servers end]]

    for {name, provider} <- [
          {"invalid_params_auth_start_mcp_unknown", "mcp:linear"},
          {"invalid_params_auth_start_mcp_stdio", "mcp:files"},
          {"invalid_params_auth_start_mcp_key", "mcp:keyed"},
          {"invalid_params_auth_start_mcp_none", "mcp:open"}
        ] do
      assert {:error, :invalid_params, details} =
               Router.route(request("auth.start", %{"provider" => provider}), opts)

      assert details == golden_error_details(name), name
    end
  end

  defp request(method, params),
    do: %{request_id: "req-1", protocol_version: 2, method: method, params: params}

  # The golden with the fields only the live job can know taken from it.
  defp volatile(golden, live),
    do: Map.merge(golden, Map.take(live, ["job_id", "started_at", "finished_at"]))

  # A draft is "every field always present" and the schema closes it, as it
  # closes the row.
  test "the schema declares exactly the fields an MCP server draft carries", %{schema: schema} do
    draft_def = schema["$defs"]["mcpServerDraft"]
    {:ok, [translated]} = Interchange.translate("uvx mcp-server-fetch", "/Users/owner")

    fields =
      translated
      |> McpDraft.build(%{resolution: nil, conflict: false, draft_id: nil})
      |> Map.keys()

    assert draft_def["additionalProperties"] == false
    assert Enum.sort(draft_def["required"]) == Enum.sort(fields)
    assert draft_def["properties"] |> Map.keys() |> Enum.sort() == Enum.sort(fields)
  end

  # The golden drafts are what the translator and the draft builder write for
  # the text each one's request sends, sentences and names included. The facts
  # beside the text are the golden's own: where its command resolves (the
  # sentence for a program this Mac lacks is the builder's), and the id its
  # values are held under, present exactly where the draft carried a value.
  test "the golden MCP server drafts are the ones the translator and the builder write" do
    goldens = ~w(
      mcp_servers_draft_url mcp_servers_draft_command mcp_servers_draft_command_uvx
      mcp_servers_draft_command_not_found mcp_servers_draft_pasted_config
      mcp_servers_draft_claude_add mcp_servers_draft_codex
    )

    for name <- goldens do
      text = named_request(name)["frame"]["params"]["text"]
      drafts = named_fixture_result(name)["drafts"]
      assert {:ok, translated} = Interchange.translate(text, "/Users/owner"), name
      assert length(translated) == length(drafts), name

      for {server, golden} <- Enum.zip(translated, drafts) do
        assert is_binary(golden["draft_id"]) == not PastedValues.empty?(server.values), name
        assert McpDraft.build(server, golden_draft_facts(server, golden)) == golden, name
      end
    end
  end

  test "the golden draft refusals are the ones the router answers" do
    holder = start_supervised!({DraftValues, name: :"contract_drafts_#{unique()}"})

    for {name, request} <- [
          {"invalid_params_mcp_servers_draft_text",
           {"mcp.servers.draft", %{"text" => ~s({"editor.fontSize": 14})}}},
          {"invalid_params_mcp_servers_add_draft_id",
           {"mcp.servers.add", named_request("mcp_servers_add_draft")["frame"]["params"]}}
        ] do
      {method, params} = request
      route = %{request_id: "req-1", protocol_version: 2, method: method, params: params}

      assert {:error, :invalid_params, details} =
               Router.route(route, operation_opts: [draft_values: holder])

      assert details == golden_error_details(name)
    end
  end

  # A candidate is "every field always present" and the schema closes it; the
  # skipped and refused entries are closed to the keys their goldens, pinned to
  # the import's own answers, carry.
  test "the schema declares exactly the fields an MCP import answers", %{schema: schema} do
    defs = schema["$defs"]
    {:ok, source} = ImportSources.fetch("cursor")

    {:ok, translated} =
      Interchange.translate_server(:toml, "fetch", %{"command" => "sh"}, "/Users/owner")

    candidate = Candidate.build(source, translated, %{resolution: nil, conflict: false})
    scan = named_fixture_result("mcp_servers_import_scan")
    import = named_fixture_result("mcp_servers_import")

    closed = fn name ->
      {defs[name]["additionalProperties"], Enum.sort(defs[name]["required"])}
    end

    assert closed.("mcpImportCandidate") == {false, candidate |> Map.keys() |> Enum.sort()}

    assert closed.("mcpImportSkipped") ==
             {false, scan["skipped"] |> hd() |> Map.keys() |> Enum.sort()}

    refused = defs["mcp_servers_import_result"]["properties"]["refused"]["items"]

    assert Enum.sort(refused["required"]) ==
             import["refused"] |> hd() |> Map.keys() |> Enum.sort()

    assert defs["mcpImportSource"]["enum"] == ImportSources.ids()
  end

  test "the golden import refusal is the one the router answers" do
    route = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "mcp.servers.import",
      params: %{"servers" => []}
    }

    assert {:error, :invalid_params, details} = Router.route(route)
    assert details == golden_error_details("invalid_params_mcp_servers_import_servers")
  end

  # The cue rows are "every field always present" and the schema closes them,
  # so a field added in Elixir and not declared is a frame the app refuses.
  # Pinned to the goldens, which `CuesTest` and the router cases above pin to
  # the builders.
  test "the schema declares exactly the fields the cue rows carry", %{schema: schema} do
    defs = schema["$defs"]

    rows = [
      {"cueSourceRow", named_fixture_result("cues_sources_list")["sources"] |> hd()},
      {"cueWatcherRow", named_fixture_result("cues_watchers_list")["watchers"] |> hd()},
      {"cueWatcherDetail", named_fixture_result("cues_watchers_get")["watcher"]},
      {"cueMandateRow", named_fixture_result("cues_mandates_list")["mandates"] |> hd()},
      {"cueProposalRecord", named_fixture_result("cues_proposals_list")["proposals"] |> hd()},
      {"cueProposalCard", named_fixture_result("cues_proposals_get")["proposal"]}
    ]

    for {name, row} <- rows do
      fields = row |> Map.keys() |> Enum.sort()

      assert defs[name]["additionalProperties"] == false, name
      assert Enum.sort(defs[name]["required"]) == fields, name
      assert defs[name]["properties"] |> Map.keys() |> Enum.sort() == fields, name
    end
  end

  test "the schema's cue vocabulary matches the row builders", %{schema: schema} do
    published = schema["x-cue-vocabulary"]
    defs = schema["$defs"]

    assert published["source_states"] == CueSourceRow.states()
    assert published["source_actions"] == CueSourceRow.actions()
    assert published["watcher_states"] == CueWatcherRow.states()
    assert published["follow_up_states"] == CueWatcherRow.follow_up_states()
    assert published["mandate_actions"] == CueMandateRow.actions()
    assert defs["cueSourceAction"]["enum"] == CueSourceRow.actions()
    assert defs["cueMandateAction"]["enum"] == CueMandateRow.actions()

    assert defs["cueProposalRecord"]["properties"]["state"]["enum"] ==
             published["proposal_states"]
  end

  # One golden per state a proposal can be in, so the app draws each card.
  test "the golden proposal cards cover every proposal state", %{schema: schema} do
    states =
      @successes
      |> fixtures()
      |> Enum.filter(&(&1["method"] == "cues.proposals.get"))
      |> Enum.map(& &1["response"]["result"]["proposal"]["state"])
      |> Enum.sort()

    assert states == Enum.sort(schema["x-cue-vocabulary"]["proposal_states"])
  end

  test "every golden cue row routes on its own closed actions" do
    for record <- fixtures(@successes),
        String.starts_with?(record["method"], "cues."),
        row <- cue_rows_in(record["response"]["result"]) do
      allowed =
        if Map.has_key?(row, "ref"), do: CueSourceRow.actions(), else: CueMandateRow.actions()

      assert Enum.all?(row["actions"], &(&1 in allowed)), record["name"]

      assert is_nil(row["primary_action"]) or row["primary_action"] in row["actions"],
             record["name"]
    end
  end

  defp cue_rows_in(%{"sources" => rows}) when is_list(rows), do: rows
  defp cue_rows_in(%{"mandates" => rows}) when is_list(rows), do: rows
  defp cue_rows_in(%{"source" => row}) when is_map(row), do: [row]
  defp cue_rows_in(%{"mandate" => row}) when is_map(row), do: [row]
  defp cue_rows_in(_result), do: []

  test "every golden MCP server row routes on its own closed actions", %{schema: schema} do
    published = schema["$defs"]["mcpServerAction"]["enum"]
    rows = golden_mcp_rows()

    assert length(rows) >= 10

    for row <- rows do
      assert Enum.all?(row["actions"], &(&1 in published)), row["name"]
      assert is_nil(row["primary_action"]) or row["primary_action"] in row["actions"], row["name"]
    end
  end

  defp golden_mcp_rows do
    @successes
    |> fixtures()
    |> Enum.filter(&String.starts_with?(&1["method"], "mcp.servers."))
    |> Enum.flat_map(&mcp_rows_in(&1["response"]["result"]))
  end

  defp mcp_rows_in(%{"servers" => rows}) when is_list(rows), do: rows
  defp mcp_rows_in(%{"server" => row}) when is_map(row), do: [row]
  defp mcp_rows_in(_result), do: []

  # A word is not a routing key. Every golden row therefore carries an action id
  # beside every verb word, in the same order and from the schema's closed set,
  # so a client paints `verbs[i]` and routes on `actions[i]` instead of deriving
  # the method from the row's state and disagreeing with its own label.
  test "every golden plugin row publishes a closed action beside every verb", %{schema: schema} do
    published = schema["$defs"]["pluginAction"]["enum"]

    assert published == PluginRow.actions()
    rows = golden_plugin_rows()

    # A walk over an empty list proves nothing: the five plugin methods that
    # answer with a row are what this gate exists for.
    assert length(rows) >= 5

    for row <- rows do
      assert length(row["actions"]) == length(row["verbs"]),
             "#{row["name"]} publishes #{length(row["verbs"])} verbs and " <>
               "#{length(row["actions"])} actions"

      assert Enum.all?(row["actions"], &(&1 in published)),
             "#{row["name"]} publishes an action outside the closed set"

      assert is_nil(row["primary_verb"]) == is_nil(row["primary_action"]),
             "#{row["name"]} publishes a leading verb and action that disagree about being absent"

      assert is_nil(row["primary_action"]) or row["primary_action"] in row["actions"],
             "#{row["name"]} leads with an action that is not one of its own"
    end
  end

  defp golden_plugin_rows do
    @successes
    |> fixtures()
    |> Enum.flat_map(&plugin_rows_in(&1["response"]["result"]))
  end

  defp plugin_rows_in(%{"plugins" => rows}) when is_list(rows), do: rows
  defp plugin_rows_in(%{"plugin" => row}) when is_map(row), do: [row]
  defp plugin_rows_in(_result), do: []

  # The row's two closed fields are enums in the schema as well as vocabulary, so
  # a client that validates a frame and a client that enumerates the words read
  # one set rather than two that can disagree.
  test "the plugin row's own enums are the published vocabulary", %{schema: schema} do
    row = schema["$defs"]["pluginRow"]["properties"]

    assert enum_of(row["runtime_kind"]) == PluginRow.runtime_kinds()
    assert enum_of(row["auth_kind"]) == PluginRow.auth_kinds()

    setting = schema["$defs"]["pluginSetting"]["properties"]
    assert enum_of(setting["kind"]) == PluginRow.setting_kinds()
  end

  # A setting's kind is what picks the control the app draws, so a golden entry
  # without one is a row the far side renders by guessing. Walked over every
  # settings entry in the export rather than the one the shape comparison
  # happens to reach, which is only the head of each list.
  test "every golden setting entry publishes a kind from the closed set" do
    settings = golden_plugin_rows() |> Enum.flat_map(& &1["settings"])

    assert settings != [], "no golden plugin row illustrates a setting"

    for setting <- settings do
      assert setting["kind"] in PluginRow.setting_kinds(),
             "a golden setting publishes #{inspect(setting["kind"])} as its kind"
    end
  end

  # `hello` is how a client learns what this daemon serves. A catalog in the
  # export that the daemon no longer publishes is the one drift a client cannot
  # detect for itself: it would refuse a method the daemon has, or call one it
  # does not.
  test "the golden hello fixture publishes the daemon's own catalog" do
    capabilities = "hello" |> fixture_result(%{}) |> Map.fetch!("capabilities")

    assert capabilities["methods"] == Protocol.methods()
    assert capabilities["minimum_versions"] == Protocol.method_minimum_versions()
  end

  # The detection catalog is closed and three consumers walk it, so a target the
  # daemon answers and the contract does not name is a row nothing can render.
  test "the schema's detection targets are the ones the daemon answers", %{schema: schema} do
    assert schema["$defs"]["detectTarget"]["enum"] == Detect.targets()
  end

  # The one shape the router cannot hand back inside a single call: a finished
  # check. It is pinned straight to the descriptor that builds it.
  test "the golden Doctor check shape is the one the descriptor produces" do
    spec = %{
      id: "readiness",
      category: :runtime,
      severity: :critical,
      applicability: :always,
      origin: :engine,
      run: fn -> %{name: "readiness", status: :ok, detail: "ready"} end
    }

    [golden | _rest] =
      "doctor.get" |> fixture_result(%{}) |> Map.fetch!("checks")

    assert shape(Descriptor.run(spec)) == shape(golden)
  end

  # A check whose remediation is always null illustrates the absent rendering and
  # nothing else, so the app would vendor a contract in which the action button
  # has never once been drawn. One golden check carries a whole remediation, and
  # it is pinned to the table that mints it rather than typed twice.
  test "the golden Doctor checks carry one whole remediation from the live table" do
    checks = "doctor.get" |> fixture_result(%{}) |> Map.fetch!("checks")
    remediated = Enum.filter(checks, &is_map(&1["remediation"]))

    assert [check] = remediated
    assert check["remediation"] == Remediation.fetch(check["id"], check["status"])
    assert check["remediation_code"] == "#{check["id"]}.#{check["status"]}"
    assert check["remediation"]["action"]["kind"] in Remediation.action_kinds()
  end

  test "PROTOCOL.md documents every method, error code, and published bound" do
    doc = File.read!(@protocol_doc)

    for method <- Protocol.methods() do
      assert doc =~ "`#{method}`", "PROTOCOL.md does not document method #{method}"
    end

    for code <- Protocol.error_codes() do
      assert doc =~ "`#{code}`", "PROTOCOL.md does not document error code #{code}"
    end

    for {bound, value} <- Protocol.limits() do
      assert doc =~ "`#{bound}`", "PROTOCOL.md does not document bound #{bound}"
      assert doc =~ Integer.to_string(value), "PROTOCOL.md does not publish #{bound}'s value"
    end
  end

  # A client looks a method up in the catalog, so every method's row is there,
  # once; the forward deadlines under "After a move" list only deadlines.
  test "PROTOCOL.md lists every method once in its catalog, and only deadlines as deadlines" do
    doc = File.read!(@protocol_doc)
    [_before, catalog] = String.split(doc, "\n## Method catalog\n", parts: 2)
    [catalog | _rest] = String.split(catalog, "\n## ", parts: 2)

    rows = Regex.scan(~r/^\| `([a-z_.]+)` \|/m, catalog, capture: :all_but_first)
    listed = List.flatten(rows)

    for method <- Protocol.methods() do
      assert Enum.count(listed, &(&1 == method)) == 1,
             "the method catalog does not list #{method} exactly once"
    end

    [_before, after_move] = String.split(doc, "- **Forward deadlines.**", parts: 2)
    [deadlines | _rest] = String.split(after_move, "\n- **", parts: 2)
    deadline_rows = Regex.scan(~r/^\s*\| `([a-z_.]+)` \|/m, deadlines, capture: :all_but_first)

    assert Enum.sort(List.flatten(deadline_rows)) ==
             Enum.sort(Map.keys(Placement.long_forward_deadlines()))
  end

  # Every seam here injects a *source*, never a result: the projection,
  # scrubbing, bounding, and cursor logic under test is the daemon's own.
  defp router_cases do
    [
      {"hello", %{},
       [identity_provider: fn -> {:ok, engine_identity()} end, endpoint_opts: port()]},
      {"setup.state.get", %{}, [setup_state_opts: setup_state_opts()]},
      {"overview.get", %{},
       [
         health_reporter: fn -> health() end,
         overview_provider: fn _health -> {:ok, snapshot()} end
       ]},
      {"setup.session.create", %{},
       [
         endpoint_opts: port(),
         launch_token_provider: fn -> {:ok, %{token: "t", expires_at_ms: 1_755_561_600_000}} end
       ]},
      {"logs.query", %{}, [logs_opts: [log_file: log_file()]]},
      {"lifecycle.prepare", %{}, [lifecycle_server: lifecycle_server()]},
      {"lifecycle.prepare_restart", %{}, [lifecycle_server: lifecycle_server()]},
      {"doctor.start", %{}, [doctor_server: doctor_server(), descriptors: []]},
      {"diagnostics.build", %{}, [diagnostics_opts: diagnostics_opts()]},
      # The two settings reads run against the daemon's own projection with no
      # seam at all: they read configuration and write nothing, so the shape
      # under test is the live one rather than an injected stand-in. The three
      # write methods are pinned beside their own writers, which own a home.
      {"settings.sections", %{}, []},
      # The job-backed methods run against the live job registry with only
      # their operation injected, so the view under test is the daemon's own.
      {"setup.detect", %{"targets" => Detect.targets()}, [operation_opts: detect_probes()]},
      # M98: the suite's home holds no coding store, so Check again clears
      # nothing and answers the agents' row read again.
      {"coding_agents.check", %{"vendors" => ["codex"]}, [operation_opts: detect_probes()]},
      {"providers.models.list", %{"provider" => "anthropic", "live" => false}, []},
      {"providers.probe.start", %{"provider" => "anthropic"},
       [operation_opts: [jobs: [server: jobs_server()], probe: probe()]]},
      {"computer_use.permissions.get", %{},
       [operation_opts: [probe: fn -> {:ok, permissions()} end]]},
      {"imessage.permissions.get", %{}, [operation_opts: imessage_sources()]},
      # The listing runs against the daemon's own registry and baked catalog with
      # no seam at all: it reads and writes nothing, so the shape under test is
      # the live projection rather than an injected stand-in.
      {"plugins.list", %{}, []}
    ] ++
      settings_cases() ++
      flow_cases() ++
      mobile_cases() ++
      mcp_cases() ++
      cues_cases() ++
      home_cases() ++
      accessories_cases() ++
      phone_calls_cases() ++
      [act_case(), computers_case(), restart_case()] ++
      join_cases()
  end

  # Every `accessories.*` method against `AccessoryGoldens`' invented facts,
  # through the router, so the family's own projection is what is compared.
  defp accessories_cases do
    for {method, params, opts, _golden} <- AccessoryGoldens.cases(),
        do: {method, params, [operation_opts: [accessories: opts]]}
  end

  # Stands in for `Cues.Proposals` with the record and the card in the shape
  # `Cues.ProposalView` mints, so the proposal reads and the answer are
  # compared without a proposal of their own in the Repo.
  defmodule FakeProposals do
    @moduledoc false

    def records(_which, _opts), do: {:ok, [record("waiting")]}

    def card(id, _opts) do
      card =
        Map.merge(record("waiting"), %{
          proposal_id: id,
          received_at: "2026-10-17T11:49:58Z",
          summary: "A task wants to run github_create_issue under your mandate release-issues.",
          outside: %{
            args_text: "{}",
            cue: %{type: "feed.item", subject: nil, text: "Invented.", occurred_at: nil}
          }
        })

      {:ok, card}
    end

    def decide(_id, _decision, _origin, _opts), do: {:ok, record("confirmed")}

    defp record(state) do
      %{
        proposal_id: "cpr_1",
        state: state,
        mandate: "release-issues",
        tool: "github_create_issue",
        task: %{job_id: "job_1", name: "Release watch"},
        watcher: "release-watch",
        source_ref: "eng-blogs",
        created_at: "2026-10-17T11:50:00Z",
        expires_at: "2026-10-17T12:20:00Z",
        decided_at: nil,
        decided_from: nil,
        result_status: nil,
        status_sentence: "Waiting for your answer; it runs only if you confirm."
      }
    end
  end

  # The cue reads against settings of this case's own (`:config`), a temp Repo
  # of its own and the proposal stand-in above; every write answers from a home
  # and is pinned to its golden in `CuesTest`.
  # The home family against a home holding what the goldens show: epoch 4, no
  # marker, an Always On server's targets, one verified S3 snapshot, a
  # recipient and a bucket, and a scheduler
  # whose run starts and finishes at once; and, for enrollment and the move, a
  # window a candidate used, that candidate, and a move to it that was undone.
  defp home_cases do
    home = SafeRm.make_tmp_dir!("contract_home")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 4)
    :ok = seed_move(home)

    attempt = %{
      at: ~U[2026-10-27 09:30:00Z],
      result: :verified,
      name: "20261027T093000Z-e4.fxsnap",
      epoch: 4,
      size: 48_211,
      sha256: String.duplicate("9", 64),
      location: "s3://invented-fermix-snapshots/fermix/general/20261027T093000Z-e4.fxsnap",
      key_id: "08c15ca36dd935c4",
      error: nil
    }

    status = SnapshotStatus.record(SnapshotStatus.empty(), "s3", attempt)

    :ok = SnapshotStatus.write(home, status)

    recipient = SnapshotRecipient.generate()

    config = [
      recipient: SnapshotRecipient.encode(recipient),
      s3_bucket: "invented-fermix-snapshots"
    ]

    scheduler = :"contract_snapshot_scheduler_#{System.unique_integer([:positive])}"

    start_supervised!(
      {SnapshotScheduler,
       name: scheduler,
       home: home,
       config: fn -> config end,
       targets: SnapshotScheduler.targets(:server),
       now: fn -> ~U[2026-10-27 09:30:00Z] end,
       timer: fn _message, _delay -> make_ref() end,
       run: fn _home, _config, _targets, _opts -> :not_configured end}
    )

    opts = [
      operation_opts: [
        home: [
          home: home,
          engine_role: %{role: :primary, primary: nil},
          config: config,
          scheduler: scheduler,
          # The goldens show an Always On server's snapshots (D18).
          snapshot_targets: SnapshotScheduler.targets(:server),
          profile: "general",
          save_recipient: fn _recipient -> {:ok, %{}} end,
          now: ~U[2026-10-27 09:30:00Z],
          host_os: :macos,
          # This Mac records its history (`ComputerHistory.recorder?/0`),
          # whatever host the suite runs on (M97).
          recorder?: true,
          version: "1.2.3",
          # The app engine, which starts again by itself after a move.
          restarts_itself: true,
          # This engine's own restart (M97 D28), in place of the suite's
          # daemon-wide `RestartState`, which other tests move.
          engine_restart: fn -> %{"required" => false, "reasons" => []} end,
          disk_usage: fn _home -> {:ok, %{used: 0.42, nearly_full: false}} end,
          link_status: fn ->
            %{
              primary: nil,
              desktops: [],
              enrollment: %{
                state: :used,
                expires_at: ~U[2026-10-27 09:22:00Z],
                candidate_id: "cand-5e2a9c1f7b3d4086"
              }
            }
          end,
          open_enrollment: fn _desktop ->
            {:ok, %{code: "fxenroll1.aW52ZW50ZWQ", expires_at: ~U[2026-10-27 09:40:00Z]}}
          end,
          withdraw_enrollment: fn -> :ok end,
          # A keychain reference this host could not resolve, as a home a
          # restore carried here without its values shows it.
          settings_snapshot: fn ->
            %{fermix_core: [providers: [anthropic: [api_key: "@keyring"]]]}
          end,
          # The live channel and cue settings are global: this home serves
          # no webhook.
          webhook_settings: fn -> %{whatsapp: [], cues: [], web_port: 4030} end
        ]
      ]
    ]

    # The server's Always On steps answer a desktop's forward alone.
    rail = [actor: {:desktop, @desktop_id}] ++ opts

    [
      {"home.status", %{}, opts},
      {"home.snapshots.status", %{}, opts},
      {"home.snapshots.run", %{}, rail},
      {"home.snapshots.passphrase", %{"recovery_passphrase" => "invented-lighthouse-meridian"},
       opts},
      {"home.enroll.open", %{}, rail},
      {"home.enroll.withdraw", %{}, rail},
      {"home.candidates.list", %{}, opts},
      move_readiness_case(),
      move_start_case()
    ]
  end

  # Always On's one step method on a home whose code for the owner's server
  # is open: Cancel the code, under the key that screen gave it; the answer
  # is the first screen again.
  defp act_case do
    home = SafeRm.make_tmp_dir!("contract_always_on")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 4)
    unique = System.unique_integer([:positive])
    serializer = :"contract_always_on_#{unique}"
    start_supervised!({AlwaysOn, name: serializer}, id: serializer)

    window = %{
      state: :open,
      expires_at: ~U[2026-10-30 09:30:00Z],
      candidate_id: nil
    }

    link =
      start_supervised!(
        {Agent, fn -> %{primary: nil, desktops: [], enrollment: window} end},
        id: :"contract_always_on_link_#{unique}"
      )

    seams = [
      home: home,
      engine_role: %{role: :primary, primary: nil},
      profile: "general",
      now: ~U[2026-10-30 09:00:00Z],
      host_os: :macos,
      recorder?: true,
      config: [],
      scheduler: nil,
      disk_usage: fn _home -> {:ok, %{used: 0.42, nearly_full: false}} end,
      link_status: fn -> Agent.get(link, & &1) end,
      withdraw_enrollment: fn -> Agent.update(link, &%{&1 | enrollment: nil}) end,
      settings_snapshot: fn -> %{} end,
      jobs: jobs(),
      serializer: serializer
    ]

    %{"detail" => %{"alternatives" => alternatives}} =
      seams |> ManagementHome.summary_facts() |> HomeSummary.summary()

    %{"key" => key} = Enum.find(alternatives, &(&1["id"] == "cancel"))
    {"home.act", %{"action" => "cancel", "key" => key}, [operation_opts: [always_on: seams]]}
  end

  # M97 §3.1, §7.5: on the server, Add a computer answers a computer's code
  # once; then, with a computer waiting on that code, Add it with the digits
  # it shows answers the computer added, and the screen after it tells the
  # owner's other surfaces.
  defp computer_act_cases do
    home = SafeRm.make_tmp_dir!("contract_add_computer")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 5)
    unique = System.unique_integer([:positive])
    serializer = :"contract_add_computer_#{unique}"
    start_supervised!({AlwaysOn, name: serializer}, id: serializer)
    desktop = %{device_id: @desktop_id, name: "studio-mac", connected: true}

    waiting = %{
      state: :awaiting_approval,
      expires_at: ~U[2031-05-04 10:30:00Z],
      candidate_id: nil,
      purpose: :computer,
      joiner: %{name: "loft-linux", platform: "linux"},
      joined: nil
    }

    joined = %{device_id: @joined_id, name: "loft-linux"}

    link =
      start_supervised!(
        {Agent, fn -> %{primary: nil, desktops: [desktop], enrollment: nil} end},
        id: :"contract_add_computer_link_#{unique}"
      )

    seams = [
      home: home,
      engine_role: %{role: :primary, primary: nil},
      profile: "general",
      now: @join_now,
      host_os: :linux,
      config: [],
      scheduler: nil,
      disk_usage: fn _home -> {:ok, %{used: 0.42, nearly_full: false}} end,
      link_status: fn -> Agent.get(link, & &1) end,
      open_join: fn ->
        Agent.update(link, &%{&1 | enrollment: %{waiting | state: :open, joiner: nil}})
        {:ok, %{code: join_code(:computer), expires_at: ~U[2031-05-04 10:30:00Z]}}
      end,
      approve_join: fn "482913" ->
        Agent.update(link, &%{&1 | enrollment: %{waiting | state: :approved, joined: joined}})
        {:ok, joined}
      end,
      settings_snapshot: fn -> %{} end,
      jobs: jobs(),
      serializer: serializer
    ]

    summary = fn -> seams |> ManagementHome.summary_facts() |> HomeSummary.summary() end
    opts = [operation_opts: [always_on: seams]]

    add = fn ->
      %{"key" => key} = Enum.find(HomeSummary.offered(summary.()), &(&1["id"] == "add_computer"))
      {%{"action" => "add_computer", "key" => key}, opts}
    end

    approve = fn ->
      Agent.update(link, &%{&1 | enrollment: waiting})
      %{"action" => %{"id" => "approve_computer", "key" => key}} = summary.()
      {%{"action" => "approve_computer", "key" => key, "input" => %{"sas" => "482 913"}}, opts}
    end

    [{"home_act_add_computer", add}, {"home_act_approve_computer", approve}]
  end

  # M97 D28c: the server's `home.restart` from a linked Mac's forward, with
  # nothing holding it; the stopper stands in.
  defp restart_case do
    name = :"contract_server_restart_#{System.unique_integer([:positive])}"
    start_supervised!({ServerRestart, name: name, timer: fn _m, _d -> make_ref() end}, id: name)

    seams = [
      server_restart: name,
      coding_store: FermixTestSupport.CodingStore.start!(),
      restart_hold: fn -> nil end,
      restarts_itself: true,
      restart: fn -> :ok end
    ]

    {"home.restart", %{}, [actor: {:desktop, @desktop_id}, operation_opts: [home: seams]]}
  end

  # The linked Mac of the `home_status_on_restart` golden pressing Restart
  # <server>, which its server answers with the work it waits for.
  defp restart_server_act_case do
    home = SafeRm.make_tmp_dir!("contract_restart_server")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 4)
    :ok = DesktopLink.write(home, golden_desktop_link())
    :ok = Moved.write(home, %{epoch: 4, moved_at: ~U[2031-05-01 09:00:00Z], to: @golden_server})
    unique = System.unique_integer([:positive])
    serializer = :"contract_restart_server_#{unique}"
    start_supervised!({AlwaysOn, name: serializer}, id: serializer)
    server = server_changed()

    waits = %{
      "when" => "after_work",
      "wait_s" => 540,
      "sentence" =>
        "Fermix on your server restarts once the work it runs on a computer ends, or in " <>
          "ten minutes at most."
    }

    forward = fn
      %{method: "home.status"}, _opts -> {:ok, server}
      %{method: "home.restart", params: %{}}, _opts -> {:ok, waits}
    end

    seams = [
      home: home,
      engine_role: %{role: :device, primary: @golden_server},
      profile: "general",
      now: @golden_now,
      host_os: :macos,
      recorder?: true,
      version: "1.2.3",
      config: [],
      scheduler: nil,
      link_status: fn -> %{primary: connected_server(), desktops: [], enrollment: nil} end,
      engine_restart: fn -> %{"required" => false, "reasons" => []} end,
      restarts_itself: true,
      move_progress: nil,
      computer_switches: Switches.only([:files_and_shell], reviewed: true),
      screen: fn -> nil end,
      jobs: jobs(),
      serializer: serializer,
      primary_forward: forward
    ]

    summary = seams |> ManagementHome.summary_facts() |> HomeSummary.summary()
    %{"key" => key} = Enum.find(HomeSummary.offered(summary), &(&1["id"] == "restart_server"))
    {%{"action" => "restart_server", "key" => key}, [operation_opts: [always_on: seams]]}
  end

  # The link of the Mac the `on` goldens draw, to the golden server.
  defp golden_desktop_link do
    %{
      device_id: @desktop_id,
      key: :keyring,
      primary: %{
        name: @golden_server,
        gateway_pk: :binary.copy(<<3>>, 32),
        node_id: String.duplicate("c4", 32),
        relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
        relays_rev: String.duplicate("a1", 8)
      },
      epoch: 5
    }
  end

  # Use my own Linux server pressed on the first screen: the window it opens
  # names an invented code, the release this engine runs is the golden's own,
  # and the screen after it waits for the server.
  defp own_server_act_case do
    home = SafeRm.make_tmp_dir!("contract_own_server")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 4)
    unique = System.unique_integer([:positive])
    serializer = :"contract_own_server_#{unique}"
    start_supervised!({AlwaysOn, name: serializer}, id: serializer)
    expires_at = ~U[2026-10-30 09:30:00Z]

    link =
      start_supervised!(
        {Agent, fn -> %{primary: nil, desktops: [], enrollment: nil} end},
        id: :"contract_own_server_link_#{unique}"
      )

    open = fn nil ->
      window = %{state: :open, expires_at: expires_at, candidate_id: nil}
      :ok = Agent.update(link, &%{&1 | enrollment: window})
      {:ok, %{code: invented_code(expires_at), expires_at: expires_at}}
    end

    seams = [
      home: home,
      engine_role: %{role: :primary, primary: nil},
      profile: "general",
      now: ~U[2026-10-30 09:00:00Z],
      host_os: :macos,
      recorder?: true,
      config: [],
      scheduler: nil,
      version: "1.2.3",
      disk_usage: fn _home -> {:ok, %{used: 0.42, nearly_full: false}} end,
      link_status: fn -> Agent.get(link, & &1) end,
      open_enrollment: open,
      settings_snapshot: fn -> %{} end,
      jobs: jobs(),
      serializer: serializer
    ]

    %{"action" => %{"id" => "own_server", "key" => key}} =
      seams |> ManagementHome.summary_facts() |> HomeSummary.summary()

    {%{"action" => "own_server", "key" => key}, [operation_opts: [always_on: seams]]}
  end

  # An enrollment code as the window encodes one, from invented facts.
  defp invented_code(expires_at) do
    {:ok, code} =
      EnrollmentCode.encode(%{
        secret: :binary.copy(<<0x5A>>, 32),
        gateway_pk: :binary.copy(<<0x3C>>, 32),
        node_id: String.duplicate("4f", 32),
        relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
        relays_rev: "0123456789abcdef",
        name: "studio-mac",
        expires_at: expires_at
      })

    code
  end

  # Stands in for the rail's device rows (`Home.Link`), held in the case's own
  # process, so a rename is read back as the rows a real one leaves.
  defmodule FakeComputerLink do
    @moduledoc false

    def computer_rows, do: {:ok, Process.get(:contract_computer_rows, [])}

    def rename_computer(device_id, name) do
      rows = Process.get(:contract_computer_rows, [])
      other? = &(&1.device_id != device_id and String.downcase(&1.name) == String.downcase(name))

      cond do
        not Enum.any?(rows, &(&1.device_id == device_id)) -> {:error, {:not_found, device_id}}
        Enum.any?(rows, other?) -> {:error, {:name_taken, name}}
        true -> renamed(rows, device_id, name)
      end
    end

    defp renamed(rows, device_id, name) do
      rows = Enum.map(rows, &if(&1.device_id == device_id, do: %{&1 | name: name}, else: &1))
      Process.put(:contract_computer_rows, rows)
      {:ok, Enum.find(rows, &(&1.device_id == device_id))}
    end
  end

  # M97 §3.1, §3.3, §7.5, in the order of `@join_goldens`: the server opens a
  # computer's code and its owner adds the computer that asks, with the
  # digits as they typed them, or does not; a computer joins with the code,
  # cancels a join under way, and one linked to its server leaves it.
  defp join_cases do
    [
      {"home.enroll.open", %{"purpose" => "computer"}, join_server([])},
      {"home.enroll.approve", %{"sas" => "482 913"}, join_server([])},
      {"home.enroll.deny", %{}, join_server([])},
      {"computer.join.start", %{"code" => join_code(:computer)}, joiner(join_home())},
      {"computer.join.cancel", %{}, joiner(joining_home())},
      {"computer.disconnect", %{}, leaver(fn _request, _opts -> {:ok, %{"revoked" => true}} end)}
    ]
  end

  # Each refusal's golden, its code, and the request that is refused.
  defp join_refusals do
    out_of_reach = fn _request, _opts -> {:error, :primary_unreachable, %{}} end
    mismatch = [approve_join: fn _sas -> {:error, :sas_mismatch} end]
    none = [approve_join: fn _sas -> {:error, :none} end]

    [
      {"invalid_params_computer_join_code", :invalid_params, "computer.join.start",
       %{"code" => join_code(:candidate)}, joiner(join_home())},
      {"unavailable_computer_join_home_of_its_own", :unavailable, "computer.join.start",
       %{"code" => join_code(:computer)}, joiner(linked_home())},
      # M102 J2: a link that does not say revoked, whose relay has no session
      # up with its server yet.
      {"unavailable_computer_join_not_reached", :unavailable, "computer.join.start",
       %{"code" => join_code(:computer)}, joiner(linked_home(), nil)},
      {"unavailable_computer_disconnect_not_told", :unavailable, "computer.disconnect", %{},
       leaver(out_of_reach)},
      {"invalid_params_home_enroll_approve_sas", :invalid_params, "home.enroll.approve",
       %{"sas" => "100200"}, join_server(mismatch)},
      {"unavailable_home_enroll_approve_none", :unavailable, "home.enroll.approve",
       %{"sas" => "482913"}, join_server(none)}
    ]
  end

  # The server's window, over a linked computer's forward: the code it
  # opens, and the owner's answer to the computer that waits.
  defp join_server(overrides) do
    seams =
      Keyword.merge(
        [
          engine_role: %{role: :primary, primary: nil},
          open_join: fn ->
            {:ok, %{code: join_code(:computer), expires_at: ~U[2031-05-04 10:30:00Z]}}
          end,
          approve_join: fn "482913" -> {:ok, %{device_id: @joined_id, name: "loft-linux"}} end,
          deny_join: fn -> :ok end
        ],
        overrides
      )

    [actor: {:desktop, @desktop_id}, operation_opts: [home: seams]]
  end

  # No relay runs here: letting go of a link stops none. `primary` is what
  # the relay says of the link, a session up with its server unless said.
  defp joiner(home, primary \\ %{name: @golden_server, connected: true, status: :connected}) do
    seams = [
      home: home,
      now: @join_now,
      restart: fn -> :ok end,
      release: fn _which -> :ok end,
      link_status: fn -> %{primary: primary, desktops: [], enrollment: nil} end
    ]

    [operation_opts: [computer_link: seams]]
  end

  defp leaver(forward), do: [primary_forward: forward] ++ joiner(linked_home())

  # A home that holds nothing, under a keychain profile of its own (the stub
  # keychain is one table for the VM).
  defp join_home do
    home = SafeRm.make_tmp_dir!("contract_join")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    profile = "contract-join-#{System.unique_integer([:positive])}"
    File.write!(Path.join(home, "config.toml"), ~s([fermix_core]\nprofile = "#{profile}"\n))
    home
  end

  defp joining_home do
    home = join_home()
    :ok = HomeJoin.start(home, join_code(:computer), now: @join_now, restart: fn -> :ok end)
    home
  end

  defp linked_home do
    home = join_home()

    :ok =
      DesktopLink.write(home, %{
        device_id: @joined_id,
        key: :keyring,
        primary: %{
          name: @golden_server,
          gateway_pk: :binary.copy(<<0x3C>>, 32),
          node_id: String.duplicate("4f", 32),
          relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
          relays_rev: "0123456789abcdef"
        },
        epoch: 5
      })

    home
  end

  defp join_code(purpose) do
    {:ok, code} =
      EnrollmentCode.encode(%{
        purpose: purpose,
        secret: :binary.copy(<<0x5A>>, 32),
        gateway_pk: :binary.copy(<<0x3C>>, 32),
        node_id: String.duplicate("4f", 32),
        relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
        relays_rev: "0123456789abcdef",
        name: @golden_server,
        expires_at: ~U[2031-05-04 10:30:00Z]
      })

    code
  end

  # M97 §3.2: name the Linux computer, against the two computers' rows, the
  # Mac's session and both records.
  defp computers_case do
    {"computers.rename", %{"device_id" => @loft_id, "name" => "attic-linux"},
     [operation_opts: [computers: computer_seams()]]}
  end

  # The server's two computers: the Mac connected directly, offering what its
  # session sent; the Linux one away, with the offers it last sent and when
  # the home last heard it, and keeping no backup copies.
  defp computer_seams do
    rows = [
      %{
        device_id: @desktop_id,
        name: "studio-mac",
        platform: "macos",
        last_seen: ~U[2031-05-04 09:00:00Z],
        backups: nil,
        connected: true,
        since: ~U[2031-05-04 09:00:00Z]
      },
      %{
        device_id: @loft_id,
        name: "loft-linux",
        platform: "linux",
        last_seen: ~U[2031-05-03 21:40:00Z],
        backups: false,
        connected: false,
        since: nil
      }
    ]

    Process.put(:contract_computer_rows, rows)
    mac = mac_offers()

    [
      role: :primary,
      link: FakeComputerLink,
      live: %{@desktop_id => %{offers: mac, path: :direct, since: ~U[2031-05-04 09:00:00Z]}},
      records: %{
        @desktop_id => %{engine_version: "1.2.3", seen_at: ~U[2031-05-04 11:58:00Z], offers: mac},
        @loft_id => %{
          engine_version: "1.2.3",
          seen_at: ~U[2031-05-03 21:42:00Z],
          offers: linux_offers()
        }
      },
      server_name: @golden_server,
      # The server's own version, which each computer stands against (M97 §3.4).
      version: "1.2.3"
    ]
  end

  # Each offer's state as the engine works it out: a Mac without the computer
  # use helper whose Fermix app carries Apple Maps, Messages switched off; a
  # Linux computer whose kernel holds commands to the sandbox, its screen
  # switched off, and no Apple Maps.
  defp mac_offers do
    facts =
      ComputerFacts.read(
        os: :macos,
        arch: "arm64",
        landlock: :not_asked,
        helpers: %{computer_use: false, apple_maps: true},
        permissions: %{},
        sandbox_mode: :standard,
        recording: true
      )

    Offers.compute(Offers.modules(), Switches.only(~w(files_and_shell browser places)a), facts)
  end

  defp linux_offers do
    facts =
      ComputerFacts.read(
        os: :linux,
        arch: "x86_64",
        landlock: :ok,
        helpers: %{computer_use: true, apple_maps: false},
        permissions: %{},
        sandbox_mode: :strict,
        recording: false
      )

    Offers.compute(Offers.modules(), Switches.only(~w(files_and_shell browser)a), facts)
  end

  defp computer_snapshot(switches) do
    Map.update(ConfigStore.current_snapshot(), :fermix_core, [], fn core ->
      Keyword.put(core, :computer, switches)
    end)
  end

  defp computer_status_goldens do
    server = server_computers(nil)

    [
      {"home_status_server_computers", server},
      # The server's part a linked Mac reads is the server's answer to its
      # own forward: its row is marked.
      {"home_status_on_review", on_review(server_computers(@desktop_id))},
      {"home_status_ready_keeps_on", ready_keeps_on()},
      {"home_status_on_screen", Map.put(golden_row("home_status_on"), "screen", held_screen())}
    ] ++ restart_status_goldens()
  end

  # M97 D28 (§19.5, §19.6): the server whose sandbox a computer set to Open,
  # its restart waiting for its next start, and the linked Mac of the `on`
  # golden reading it, with its own restart and profile: Restart <server>
  # first beside its steps, and the change told, naming the server.
  defp restart_status_goldens do
    server = server_changed()
    [{"home_status_server_changed", server}, {"home_status_on_restart", on_restart(server)}]
  end

  defp golden_change,
    do: %{
      at: ~U[2031-05-04 11:30:00Z],
      computer: "loft-linux",
      what: :sandbox_mode,
      value: "open"
    }

  # The restart a sandbox mode set from a computer waits for, in the
  # engine's own words for the section.
  defp sandbox_restart do
    {:sandbox, said} = List.keyfind(RestartState.boot_bound_sections(), :sandbox, 0)
    %{"required" => true, "reasons" => [%{"section" => "sandbox", "sentence" => said}]}
  end

  defp server_changed do
    server = server_computers(@desktop_id)
    desktops = server["desktops"] |> Enum.map(&desktop_fact/1)

    summary =
      golden_summary(
        host_os: :linux,
        link: %{primary: nil, desktops: desktops, enrollment: nil},
        snapshots: server["snapshots"],
        disk: server["disk"],
        computer_changes: [golden_change()]
      )

    %{server | "summary" => summary}
    |> Map.merge(%{
      "restart" => sandbox_restart(),
      "profile" => "general",
      "computer_changes" => [ChangedFromComputer.view(golden_change())]
    })
  end

  defp desktop_fact(%{"device_id" => id, "name" => name, "connected" => connected}),
    do: %{device_id: id, name: name, connected: connected}

  defp on_restart(server) do
    on = golden_row("home_status_on")
    moved = %{to: @golden_server, moved_at: ~U[2031-05-01 09:00:00Z], epoch: 4}

    summary =
      golden_summary(
        role: :device,
        linked: true,
        moved: moved,
        link: %{primary: connected_server(), desktops: [], enrollment: nil},
        snapshots: on["snapshots"],
        primary_home: server,
        copies_bytes: 3 * 48_211,
        copies: desktop_copies(),
        computer_changes: [golden_change()]
      )

    ManagementHome.picture(%{
      role: :device,
      epoch: 4,
      moved: moved,
      snapshots: on["snapshots"],
      summary: summary,
      version: "1.2.3",
      primary: connected_server(),
      primary_home: server,
      restart: %{"required" => false, "reasons" => []},
      profile: "general",
      computer_changes: []
    })
  end

  # M97 §7.4: the linked Mac of the `on` golden while Fermix on its server
  # controls its screen. The mark is this computer's own `home.status` part,
  # read as `Management.Home.status/1` reads it on a linked computer from the
  # seat its server holds; the rest of the picture is the `on` golden's.
  defp held_screen do
    {spec, _knobs} = ScreenHelperDouble.driver(self())
    name = :"contract_held_seat_#{System.unique_integer([:positive])}"
    home = SafeRm.make_tmp_dir!("contract_held_seat")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    start_supervised!(
      {Seat,
       name: name,
       driver: fn -> {:ok, spec} end,
       home: home,
       clock: fn -> ~U[2031-05-04 11:42:07.512Z] end,
       changed: fn -> :ok end,
       timer: fn _message, _delay -> make_ref() end},
      id: name
    )

    {:ok, _held} = Seat.acquire(name, "cua_golden")

    {:ok, status} =
      ManagementHome.status(
        home: home,
        engine_role: %{role: :device, primary: @golden_server},
        config: [],
        scheduler: nil,
        profile: "general",
        now: ~U[2031-05-04 12:00:00Z],
        host_os: :macos,
        version: "1.2.3",
        link_status: fn -> %{primary: connected_server(), desktops: [], enrollment: nil} end,
        webhook_settings: fn -> %{whatsapp: [], cues: [], web_port: 4030} end,
        screen: fn -> Seat.view(name) end
      )

    status["screen"]
  end

  # The server golden's own facts (`HomeSummaryGoldens`), with its two
  # computers, both desktops of it, and the settings it inherited left out
  # two days ago; `asking`, the computer whose forward it answers, or nil.
  defp server_computers(asking) do
    server = golden_row("home_status_server")
    computers = Computers.list(computer_seams())
    desktops = Enum.map(computers, &Map.take(&1, [:device_id, :name, :connected, :since]))

    summary =
      golden_summary(
        host_os: :linux,
        link: %{primary: nil, desktops: desktops, enrollment: nil},
        snapshots: server["snapshots"],
        disk: server["disk"],
        server_sandbox: ~U[2031-05-02 08:00:00Z]
      )

    ManagementHome.picture(%{
      role: :primary,
      epoch: server["epoch"],
      moved: nil,
      snapshots: server["snapshots"],
      summary: summary,
      version: server["version"],
      disk: server["disk"],
      update_ceiling: server["update_ceiling"],
      webhooks: server["webhooks"],
      desktops: desktops,
      computers: computers,
      asking: asking
    })
  end

  # The linked Mac of the `on` golden, moved before M97: its switches wait
  # for the owner's review, keeping what a move would have kept.
  defp on_review(server) do
    on = golden_row("home_status_on")
    moved = %{to: @golden_server, moved_at: ~U[2031-05-01 09:00:00Z], epoch: 4}

    summary =
      golden_summary(
        role: :device,
        linked: true,
        moved: moved,
        link: %{primary: connected_server(), desktops: [], enrollment: nil},
        snapshots: on["snapshots"],
        primary_home: server,
        copies_bytes: 3 * 48_211,
        copies: desktop_copies(),
        offers_review: true
      )

    ManagementHome.picture(%{
      role: :device,
      epoch: 4,
      moved: moved,
      snapshots: on["snapshots"],
      summary: summary,
      version: "1.2.3",
      primary: connected_server(),
      primary_home: server
    })
  end

  # The `ready` golden's facts, with what this Mac keeps on for its server
  # after the move: its screen too, and commands while its sandbox is open.
  defp ready_keeps_on do
    ready = golden_row("home_status_ready")

    window = %{
      state: :used,
      expires_at: ~U[2031-05-04 11:15:00Z],
      candidate_id: @golden_candidate
    }

    keep =
      Consent.block(~w(files_and_shell browser computer_use places)a,
        os: :macos,
        sandbox_mode: :open
      )

    summary =
      golden_summary(
        link: %{primary: nil, desktops: [], enrollment: window},
        candidates: ready["candidates"],
        review: elem(HomeSummaryGoldens.ready_review(), 0),
        move_items: elem(HomeSummaryGoldens.ready_review(), 1),
        snapshots: ready["snapshots"],
        disk: ready["disk"],
        keeps_on: Consent.view(keep)
      )

    ManagementHome.picture(%{
      role: :primary,
      epoch: 4,
      moved: nil,
      snapshots: ready["snapshots"],
      summary: summary,
      version: "1.2.3",
      disk: ready["disk"],
      enrollment: ready["enrollment"],
      candidates: ready["candidates"]
    })
  end

  # The summary of `overrides` over the facts `HomeSummaryGoldens` builds every
  # golden from.
  defp golden_summary(overrides) do
    %{
      role: :primary,
      host_os: :macos,
      now: @golden_now,
      linked: false,
      moved: nil,
      move: nil,
      link: %{primary: nil, desktops: [], enrollment: nil},
      candidates: [],
      review: nil,
      move_items: [],
      snapshots: nil,
      disk: nil,
      primary_home: nil,
      primary_too_old: false,
      copies_bytes: nil,
      stays_here: [],
      return_costs: [],
      zone: "Europe/Berlin",
      return: nil,
      returning: nil,
      restoring: false,
      copies: [],
      lapsed: nil,
      moved_back: false,
      primary_behind: false,
      restarts_itself: true
    }
    |> Map.merge(Map.new(overrides))
    |> served()
    |> HomeSummary.summary()
  end

  # Whether the primary is an Always On server's, by the rule
  # `HomeSummary.gather/5` sets it by (`ServerPrimary.of/2`).
  defp served(facts),
    do: Map.put(facts, :server, ServerPrimary.of(facts.host_os, facts.link.desktops) == :server)

  defp golden_row(name) do
    {^name, record} = List.keyfind(HomeSummaryGoldens.rows(), name, 0)
    record
  end

  defp connected_server do
    %{
      name: @golden_server,
      connected: true,
      status: :connected,
      since: ~U[2031-05-04 09:00:00Z],
      epoch: 5,
      sentence: "Fermix is connected to the server #{@golden_server}.",
      down_ms: nil,
      down_at: nil,
      path: :direct
    }
  end

  # The three copies of the server's snapshots the linked Mac keeps.
  defp desktop_copies do
    for hour <- [10, 4, 0] do
      at = DateTime.new!(~D[2031-05-04], Time.new!(hour, 0, 0), "Etc/UTC")
      %{name: Snapshot.name(at, 4), at: at}
    end
  end

  # Enrollment and the move as the `home.status` golden shows them: the
  # candidate the used window enrolled, and a move to it undone before the
  # candidate was ready, which leaves the home the primary.
  # The held server under the id the golden shows, so the summary's keys,
  # which name the server a move goes to, are the golden's own.
  defp seed_move(home) do
    {:ok, held} = HomeCandidates.add(home, contract_candidate(), ~U[2026-10-27 09:12:00Z])
    file = HomeCandidates.path(home)

    File.write!(
      file,
      String.replace(File.read!(file), held.candidate_id, "cand-5e2a9c1f7b3d4086")
    )

    File.mkdir_p!(HomeMove.dir(home))
    HomeMove.put_phase(home, "aborted", %{"candidate" => "north-box"}, ~U[2026-10-27 09:25:00Z])
  end

  # The readiness report reads a home of its own holding one candidate, with
  # the free space, this engine's version and host as seams.
  defp move_readiness_case do
    home = SafeRm.make_tmp_dir!("contract_readiness")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 4)
    {:ok, held} = HomeCandidates.add(home, contract_candidate(), ~U[2026-10-27 09:12:00Z])

    seams = [
      home: home,
      engine_role: %{role: :primary, primary: nil},
      now: ~U[2026-10-27 09:30:00Z]
    ]

    {"home.move.readiness", %{"candidate_id" => held.candidate_id},
     [actor: {:desktop, @desktop_id}, operation_opts: [home: seams ++ readiness_seams()]]}
  end

  defp readiness_seams,
    do: [
      free_bytes: fn _dir -> {:ok, 1_099_511_627_776} end,
      version: "0.9.0",
      host: "macos-aarch64",
      restarts_itself: true
    ]

  # `home.move.start` writes the move and the device role into its home, so it
  # runs against a home of its own holding epoch 4 and one candidate, and the
  # restart that follows it is a stand-in.
  defp move_start_case do
    home = SafeRm.make_tmp_dir!("contract_move")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    :ok = Epoch.write(home, 4)
    {:ok, held} = HomeCandidates.add(home, contract_candidate(), ~U[2026-10-27 09:12:00Z])

    seams =
      [
        home: home,
        engine_role: %{role: :primary, primary: nil},
        now: ~U[2026-10-27 09:30:00Z],
        restart: fn -> :ok end,
        # No recovery passphrase is set yet, so the start keeps the one typed.
        config: [],
        save_recipient: fn _recipient -> {:ok, %{}} end
      ] ++ readiness_seams()

    params = %{
      "candidate_id" => held.candidate_id,
      "recovery_passphrase" => "invented-harbor-juniper-lantern"
    }

    {"home.move.start", params, [actor: {:desktop, @desktop_id}, operation_opts: [home: seams]]}
  end

  # A candidate as the primary holds it after enrollment: invented facts, and
  # the bucket a host reports, so the goldens draw it.
  defp contract_candidate do
    %{
      name: "north-box",
      os: "linux",
      arch: "aarch64",
      version: "0.9.0",
      node_id: String.duplicate("b7", 32),
      relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
      noise_pk: :binary.copy(<<1>>, 32),
      recipient: :binary.copy(<<2>>, 32),
      snapshots: %{"s3_bucket" => "invented-fermix-snapshots", "s3_region" => "eu-central-1"}
    }
  end

  defp cues_cases do
    %{repo: repo, conn: conn} = CueFixtures.start_repo("contract")
    now = ~U[2026-10-17 12:00:00.000000Z]

    {:ok, job} =
      JobsRegistry.create_cue_job(
        %{
          name: "Release watch",
          task_prompt: "Open an issue for each release.",
          delivery_mode: "channel",
          delivery_target: %{"platform" => "telegram", "chat_id" => "4417"},
          created_by_trust: "operator"
        },
        repo: repo,
        scheduler: nil
      )

    watcher =
      CueFixtures.insert_watcher(conn, %{
        name: "release-watch",
        filter: "llm",
        sources: ["eng-blogs"]
      })

    CueFixtures.exec!(
      conn,
      "INSERT INTO cue_watcher_instructions (id, watcher_id, number, text, added_at) " <>
        "VALUES ('cwi_c1', ?, 1, 'Ignore opinion pieces.', '2026-10-12T09:00:00.000000Z')",
      [watcher]
    )

    CueFixtures.exec!(conn, "UPDATE cue_watchers SET listen_for = ? WHERE id = ?", [
      Jason.encode!(["release", "outage"]),
      watcher
    ])

    # The watcher's follow-up (M60_WATCHER_CODING_RUNS.md §3.5).
    {:ok, follow_up} =
      JobsRegistry.create_follow_up_job(
        %{
          name: "Deploy check",
          task_prompt: "Run the deploy check and report what it says.",
          allowed_tools: ["shell"],
          delivery_mode: "channel",
          delivery_target: %{"platform" => "telegram", "chat_id" => "4417"},
          created_by_trust: "operator"
        },
        repo: repo,
        scheduler: nil
      )

    CueFixtures.exec!(conn, "UPDATE cue_watchers SET follow_up_job_id = ? WHERE id = ?", [
      follow_up.id,
      watcher
    ])

    # Always allowed from one of its cards, so the list and get goldens show it
    # and the revoke golden shows it taken back.
    CueFixtures.always_allow!(conn, watcher)

    for request <- [
          {:source_reject, "gh-hooks", %{"unauthorized" => 3}, now},
          {:extend_gap, "gh-hooks", nil, "rate_limited", 4, nil, now}
        ] do
      {:ok, _} = Repo.cues_call(CuesSql, request, server: repo)
    end

    config =
      CuesConfig.normalize(%{
        "enabled" => true,
        "sources" => %{
          "eng-blogs" => %{"preset" => "rss", "url" => "https://example.org/releases.atom"},
          "gh-hooks" => %{
            "preset" => "github",
            "secret" => "@keyring",
            "path_secret" => "@keyring"
          },
          "home-alerts" => %{"kind" => "local_push", "token" => "@keyring"}
        },
        "mandates" => %{
          "release-issues" => %{
            "job" => job.id,
            "mode" => "approve",
            "tools" => ["github_create_issue"],
            "read_tools" => ["github_search_issues"]
          }
        }
      })

    plugin = %{
      name: "github",
      tools: [%{"name" => "github_create_issue", "title" => "Create an issue", "request" => %{}}]
    }

    opts = [
      operation_opts: [
        cues: [
          available?: true,
          memory?: true,
          running?: true,
          config: config,
          repo: repo,
          door: :contract_cues_no_door,
          now: fn -> now end,
          proposals: FakeProposals,
          mandate_opts: [plugin_tool: MandateFixtures.plugin_tool()],
          plugins: fn -> {:ok, [plugin]} end,
          enabled_plugins: fn -> ["github"] end,
          follow_up_opts: [plugins: fn -> {:ok, []} end, channel_ready?: fn _channel -> true end]
        ]
      ]
    ]

    [
      {"cues.status", %{}, opts},
      {"cues.sources.list", %{}, opts},
      {"cues.sources.get", %{"ref" => "gh-hooks"}, opts},
      {"cues.sources.form", %{"preset" => "github"}, opts},
      {"cues.watchers.list", %{}, opts},
      {"cues.watchers.get", %{"name" => "release-watch"}, opts},
      {"cues.watchers.always_allow.revoke", %{"name" => "release-watch"}, opts},
      {"cues.mandates.list", %{}, opts},
      {"cues.mandates.choices", %{}, opts},
      {"cues.proposals.list", %{}, opts},
      {"cues.proposals.get", %{"proposal_id" => "cpr_1"}, opts},
      {"cues.proposals.decide", %{"proposal_id" => "cpr_1", "decision" => "confirm"}, opts}
    ]
  end

  # Stands in for the MCP tree: every server's subtree runs and answers one
  # tool. Nothing else is asked of it by a read or a check of a ready server.
  defmodule FakeMcpTree do
    @moduledoc false

    def subtree_alive?(_source_id), do: true
    def list_tools(_source_id, _server), do: {:ok, [%{name: "create_issue"}]}
    def restart_server(_source_id), do: {:ok, self()}
  end

  # The three MCP reads and the check against servers whose declared values are
  # none, so no store is read, and a status table of this case's own in which
  # both servers have connected. The four writes answer from a home and are
  # pinned to their goldens in `McpServersTest`.
  defp mcp_cases do
    status = start_supervised!({RuntimeStatus, name: :"contract_mcp_status_#{unique()}"})

    tools = [
      %{name: "create_issue", title: nil, description: nil, read_only: false, destructive: true}
    ]

    info = %{name: "linear", title: "Linear", version: "1.4.2"}

    for name <- ~w(filesystem linear) do
      owner = spawn_link(fn -> receive do: (:stop -> :ok) end)
      {:ok, generation} = RuntimeStatus.register_owner(status, {:operator, name}, owner)
      discovery = %{tool_count: 1, server_info: info, tools: tools}
      :ok = RuntimeStatus.put_ready(status, {:operator, name}, generation, discovery)
    end

    servers = McpConfig.from_toml(@mcp_router_toml)
    sources = [servers: fn -> servers end, runtime_status: status, mcp_supervisor: FakeMcpTree]

    [
      {"mcp.servers.list", %{}, [operation_opts: sources]},
      {"mcp.servers.get", %{"name" => "linear"}, [operation_opts: sources]},
      {"mcp.servers.draft", %{"text" => "https://mcp.linear.app/mcp"}, [operation_opts: sources]},
      {"mcp.servers.check.start", %{"name" => "linear"},
       [operation_opts: [jobs: jobs()] ++ sources]},
      {"mcp.servers.import.scan", %{}, [operation_opts: [import_home: import_home()] ++ sources]}
    ]
  end

  # A home of this case's own holding one app's server and another app's file
  # that does not parse, so a scan answers both lists; never the real home.
  defp import_home do
    home = SafeRm.make_tmp_dir!("contract-mcp-import")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    for {path, contents} <- [
          {".cursor/mcp.json",
           ~s({"mcpServers": {"fetch": {"command": "/bin/sh", "env": {"K": "v"}}}})},
          {".codeium/windsurf/mcp_config.json", ~s({"mcpServers": {},})}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(home, path)))
      File.write!(Path.join(home, path), contents)
    end

    home
  end

  # Facts in the shape the phone channel hands over. `pair_get` answers a phone
  # waiting for a decision, the state whose request the golden illustrates.
  defmodule FakeMobileProvider do
    @moduledoc false

    @session_id "5b0c7d2e-8f41-4a6b-9c3d-2e7f1a8b4c60"
    @device_id "3f4a1a55-69a0-4f8a-9132-17d6ac728f84"

    def status(_opts) do
      {:ok,
       %{
         enabled: true,
         started: true,
         refused: false,
         refusal: nil,
         hold: nil,
         listener: %{
           status: :ready,
           reason: nil,
           port: 4031,
           bind: "0.0.0.0",
           candidates: ["wss://192.168.1.20:4031/ws"]
         },
         mdns: :advertising,
         tailnet: %{detected: true, candidates: ["100.101.102.103"]},
         identity: %{present: true, fingerprint: "3f9a 1c2e 7b4d 05a8"},
         remote: %{
           state: :ready,
           endpoint_id: "79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664",
           relay: "https://us1.relay.fermix.ai/",
           connected: true,
           relay_error: nil,
           refused: %{busy: 0, alpn: 0, bridge_unreachable: 0}
         },
         apns: %{enabled: false, credentials: :missing, delivery: :down, reason: nil},
         paired_devices: 1,
         protocol_version: 1,
         pairing: %{session_id: @session_id, state: :awaiting_decision}
       }}
    end

    def pair_start(_opts) do
      {:ok, %{session: session(:awaiting_scan, 120_000, nil, nil), uri: "fermix://pair?v=2"}}
    end

    def pair_get(_session_id, _opts),
      do: {:ok, session(:awaiting_decision, 83_400, request(), nil)}

    def pair_decide(_session_id, true, _opts),
      do: {:ok, session(:approved, nil, request(), %{device_id: @device_id})}

    def pair_cancel(_session_id, _opts),
      do: {:ok, session(:cancelled, nil, nil, %{reason: :cancelled})}

    def devices_list(_opts) do
      {:ok,
       [
         %{
           device_id: @device_id,
           name: "Sam's phone",
           model: "Google Pixel 9 Pro",
           kind: :phone,
           platform: nil,
           signer_role: nil,
           boot_state: nil,
           push_registered: false,
           created_at: "2026-09-26T12:01:05Z",
           last_seen: "2026-09-26T12:04:40Z"
         },
         desktop()
       ]}
    end

    # The one computer that keeps the server's backups is removed only once
    # the owner confirmed it, as the phone channel answers (M97 §3.3).
    def devices_revoke("c41e9d27-5a8b-4f63-9e20-7d1b3c5a8f94", opts) do
      if Keyword.get(opts, :confirmed),
        do: {:ok, %{device_id: "c41e9d27-5a8b-4f63-9e20-7d1b3c5a8f94"}},
        else: {:error, {:only_backups, "Studio Mac"}}
    end

    def devices_revoke(device_id, _opts), do: {:ok, %{device_id: device_id}}

    defp desktop do
      %{
        device_id: "c41e9d27-5a8b-4f63-9e20-7d1b3c5a8f94",
        name: "Studio Mac",
        model: "Mac15,8",
        kind: :desktop,
        platform: nil,
        signer_role: nil,
        boot_state: nil,
        push_registered: false,
        created_at: "2026-10-20T07:15:00Z",
        last_seen: "2026-10-21T08:02:11Z"
      }
    end

    defp session(state, ttl_ms, request, outcome) do
      %{
        session_id: @session_id,
        state: state,
        ttl_ms: ttl_ms,
        request: request,
        outcome: outcome,
        failure: nil
      }
    end

    defp request do
      %{
        device_name: "Sam's phone",
        model: "Google Pixel 9 Pro",
        platform: "android",
        app_version: "1.0.0",
        sas: "481062",
        build_role: :release,
        boot_state: %{verified: true, locked: true},
        attestation: :verified
      }
    end
  end

  test "removing the one computer that keeps the backups asks first, with the golden's sentence" do
    opts = [operation_opts: [mobile: [provider: FakeMobileProvider]]]
    params = %{"device_id" => "c41e9d27-5a8b-4f63-9e20-7d1b3c5a8f94"}

    assert {:error, :unavailable, details} =
             Router.route(request("mobile.devices.revoke", params), opts)

    assert details == golden_error_details("unavailable_mobile_desktop_revoke")

    assert {:ok, %{"device_id" => _id, "revoked" => true}} =
             Router.route(
               request("mobile.devices.revoke", Map.put(params, "confirmed", true)),
               opts
             )

    assert {:error, :invalid_params, %{"field" => "confirmed"}} =
             Router.route(
               request("mobile.devices.revoke", Map.put(params, "confirmed", "yes")),
               opts
             )
  end

  # The seven phone methods against the fake above: what is compared is the view
  # the adapter builds from the provider's facts, which is the daemon's own.
  defp mobile_cases do
    opts = [operation_opts: [mobile: [provider: FakeMobileProvider]]]
    session = %{"session_id" => "5b0c7d2e-8f41-4a6b-9c3d-2e7f1a8b4c60"}

    [
      {"mobile.status", %{}, opts},
      {"mobile.pair.start", %{}, opts},
      {"mobile.pair.get", session, opts},
      {"mobile.pair.decide", Map.put(session, "approved", true), opts},
      {"mobile.pair.cancel", session, opts},
      {"mobile.devices.list", %{}, opts},
      {"mobile.devices.revoke", %{"device_id" => "3f4a1a55-69a0-4f8a-9132-17d6ac728f84"}, opts}
    ]
  end

  # The seven flow methods whose golden result is the view the starting call
  # itself answers with, each against its own job registry so no case can make
  # another one `busy`, and every vendor call, keychain read, download and
  # browser sign-in injected. The seams are the ones `RouterTest` already drives
  # these through; what is compared is the view the router hands back, which is
  # the daemon's own. `computer_use.grant.start` is the eighth, pinned in its
  # own case above because its golden result is a terminal job view.
  #
  # Eight published methods are deliberately absent, and none of them for want
  # of a fixture:
  #
  #   * `providers.set_primary` and `auth.logout` both embed
  #     `Settings.restart()`, whose reason list is empty unless a boot-bound
  #     change stands in the daemon-wide `RestartState`. Seeding that here is
  #     exactly the leaked-global-state defect an async case must not create,
  #     and an empty list is its own shape, so the comparison would pass or
  #     fail on whichever module ran first. `SettingsTest` and `SecretsTest`
  #     pin the same `Settings.restart/0` projection against the same export,
  #     serially and with a home of their own.
  #   * `plugins.enable`, `plugins.disable`, `plugins.setting.set` and
  #     `plugins.oauth_client.set` commit through `Plugins.Config`, which
  #     rewrites `config.toml` under `FERMIX_HOME`. The router exposes no
  #     writer seam for them, so a case here would write the suite's own home.
  #   * `plugins.workspaces.discover.start` and `plugins.workspace.select.start`
  #     refuse before their job starts unless `Plugins.Registry` holds an
  #     installed plugin declaring a `resource_scope`. That read has no seam,
  #     and installing a fixture plugin needs a tmp home and a serial case.
  defp flow_cases do
    [
      {"auth.start", %{"provider" => "openai_codex"},
       [operation_opts: [jobs: jobs(), login: blocking_login()]]},
      # The route write and the token-manager reload are seams like every other
      # one here, and leaving them live made this async case do two things to
      # daemon-wide state: rewrite the suite's `config.toml` through the real
      # `Wizard`, and start a permanent `anthropic_oauth` manager under
      # `Auth.TokenSupervisor`'s dynamic supervisor, which nothing reaps. The
      # golden result is the started view, so neither showed up here while the
      # leaked manager failed `AuthCompletionTest` three cases at a time.
      {"auth.import.start", %{"source" => "claude_code"},
       [
         operation_opts: [
           jobs: jobs(),
           importer: importer(),
           set_auth_mode: fn :anthropic, :oauth -> {:ok, %{}} end,
           reload: fn -> :ok end,
           promote: fn _id -> :ok end
         ]
       ]},
      {"plugins.install.start", %{"name" => "obsidian"},
       [operation_opts: [jobs: jobs(), install: fn _name, _opts -> {:ok, :installed} end]]},
      {"plugins.check.start", %{"name" => "google_calendar"},
       [operation_opts: [jobs: jobs(), check: check()]]},
      # The one plugin write verb with no config writer behind it: forgetting a
      # credential is the injected half, and the row it answers with is read
      # from the live registry exactly as `plugins.list` above is.
      {"plugins.disconnect", %{"name" => "google_calendar"},
       [operation_opts: [logout: fn _name -> :ok end]]},
      {"capabilities.install.start", %{"target" => "computer_use_sidecar"},
       [operation_opts: [jobs: jobs(), install: fn -> {:ok, "/tmp/compux"} end]]},
      {"meetings.signin.start", %{}, [operation_opts: [jobs: jobs()] ++ signin()]},
      {"browser.install.start", %{}, [operation_opts: [jobs: jobs(), install: fn -> block() end]]}
    ]
  end

  # `job.get`, `job.list` and `job.cancel` answer about a job something else
  # started, so each mints a real one through the live probe method rather than
  # handing the registry a view to read back. One registry per case: the fixture
  # each is compared with illustrates one job state, and a shared registry would
  # make which state is read depend on case order.
  defp job_view_cases do
    # A finished job for the `job.get` fixture: its golden result is a completed
    # view, so the probe answers at once and the case waits for the registry to
    # close it rather than reading a view that is still running.
    finished = jobs()
    completed = probe_job(finished, probe())
    {:ok, _terminal} = eventually_terminal(finished, completed)

    # One job, still running, for each of the other two: both golden results are
    # of a job that has not finished. A probe that never answers holds that
    # state until the kind's budget runs out, so the caller reads these at once.
    listed = jobs()
    _running = probe_job(listed, blocking_probe())

    cancelling = jobs()
    doomed = probe_job(cancelling, blocking_probe())

    [
      {"job.get", %{"job_id" => completed}, [operation_opts: [jobs: finished]]},
      {"job.list", %{}, [operation_opts: [jobs: listed]]},
      {"job.cancel", %{"job_id" => doomed}, [operation_opts: [jobs: cancelling]]}
    ]
  end

  # Every section, not a representative one: the app's descriptor coverage test
  # reads the vendored fixture for the keys it binds, so a section with no
  # golden result is a pane whose keys nothing on the far side is held to.
  # The `computer` section is published only on a computer linked to its
  # server (M97 §7.2), and Backup settings only on an Always On server's
  # primary (ALWAYS_ON_PANE §3.12, D18), so each is asked for as one.
  defp settings_cases do
    for(
      section <- Settings.sections(macos?: true),
      do: {"settings.get", %{"section" => section.id}, [macos?: true]}
    ) ++
      [
        {"settings.get", %{"section" => "computer"}, [macos?: true, computer?: true]},
        {"settings.get", %{"section" => "snapshots"}, [macos?: false, server_primary?: true]}
      ]
  end

  # Sources, never rendered rows: the projection under test is the daemon's.
  defp detect_probes do
    [
      probes: [
        existing_primary: fn -> {:ok, :openai_codex} end,
        claude_code: fn -> true end,
        codex_cli: fn -> false end,
        ollama: fn -> {:error, :econnrefused} end,
        harness_vendors: fn ->
          %{
            "antigravity" => %{
              vendor: "antigravity",
              available?: false,
              version: nil,
              auth: :absent
            },
            "claude" => %{
              vendor: "claude",
              available?: true,
              version: "2.1.1",
              auth: :authenticated
            },
            "codex" => %{vendor: "codex", available?: true, version: "0.100.0", auth: :unverified}
          }
        end,
        meetbot_installed: fn -> true end,
        meetbot_browser_installed: fn -> true end,
        meetbot_signed_in: fn -> true end,
        meet_here: fn -> :ok end,
        local_stt_ready: fn -> {:error, :pack_not_installed} end,
        local_stt_available: fn -> true end
      ]
    ]
  end

  defp probe, do: fn :anthropic, _opts -> {:ok, %{model: "claude-opus-5", latency_ms: 812}} end

  defp permissions do
    %{state: :probed, screen_capture: true, input_control: false, platform: "macos"}
  end

  # The Linux golden's facts: Ubuntu 24.04 on GNOME Wayland, where the desktop
  # portal is the pixel route and a stored Screenshot no refuses its screenshots,
  # while the pointer and keys still go through it.
  defp linux_permissions do
    %{
      state: :probed,
      platform: "linux",
      display_server: "wayland",
      screen_capture: false,
      input_control: true,
      display_adopted: false,
      x11_pixels: %{xtest: true, keymap: true},
      portal: %{
        running: true,
        version: "1.18.4-1ubuntu2",
        registry: true,
        screenshot_permission: "no"
      },
      accessibility_bus: %{state: "answering", applications: 12, cause: nil, detail: nil},
      accessibility_packages: %{
        source: "dpkg",
        at_spi2_core: "2.52.0-1build1",
        atk_bridge: "2.52.0-1build1"
      },
      toolkit_notes: [
        %{
          toolkit: "qt",
          note:
            "the session's accessibility status reads off, so a Qt application publishes " <>
              "no tree: start it with QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1 in its environment"
        },
        %{
          toolkit: "chromium",
          note:
            "a Chromium-based application publishes no page tree by itself: start it with " <>
              "--force-renderer-accessibility, and with ACCESSIBILITY_ENABLED=1 in its environment"
        }
      ],
      pixel_route: %{route: "portal", cause: nil, desktop: nil, interface: nil}
    }
  end

  defp doctor_statuses do
    {:ok, types} = Code.Typespec.fetch_types(Checks)
    status = Enum.find(types, &match?({:type, {:status, _ast, []}}, &1))
    {:type, {:status, {:type, _anno, :union, members}, []}} = status

    Enum.map(members, fn {:atom, _anno, word} -> Atom.to_string(word) end)
  end

  # Sources for the iMessage methods: the helper's probe, its stored policy and
  # the saved section, never a rendered view.
  defp imessage_sources do
    probe = %{
      helper_version: "0.1.0",
      full_disk_access: :granted,
      db: :readable,
      automation: :granted,
      messages_running: true,
      signed_in: true,
      user_session: true,
      policy: :confirmed,
      self_aliases: nil
    }

    policy = %{
      posture: :dedicated_account,
      owner_handle: "+15551234567",
      handles: ["+15551234567"],
      confirmed_at: "2026-10-03T12:00:00Z"
    }

    [
      macos?: true,
      installed?: fn -> true end,
      config: [owner_user_id: "+15551234567"],
      probe: fn -> {:ok, probe} end,
      grant: fn _service -> {:ok, probe} end,
      policy: fn -> {:ok, policy} end,
      policy_set: fn _policy ->
        {:ok, %{confirmed_at: "2026-10-03T12:00:00Z", posture: :dedicated_account}}
      end
    ]
  end

  # `computer?: true` is a linked computer's job family, its ids naming it.
  defp jobs_server(opts \\ []) do
    tasks = :"contract_jobs_tasks_#{unique()}"
    start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

    start_supervised!(
      {Jobs, [name: :"contract_jobs_#{unique()}", task_supervisor: tasks] ++ opts},
      id: :"jobs_#{unique()}"
    )
  end

  defp jobs, do: [server: jobs_server()]

  # Sources, never rendered views. The sign-in blocks after minting its url, so
  # the reply the router awaits is the running job plus the url — the state the
  # golden fixture illustrates — and no credential is ever stored. The run is
  # owned by the case's own task supervisor and stops with it.
  defp blocking_login do
    fn login_opts ->
      :ok = Keyword.fetch!(login_opts, :opener).("https://auth.example/authorize")
      block()
    end
  end

  defp importer, do: fn -> {:ok, %{auth_mode: "oauth", tokens: %{}, expires_at: nil}} end

  defp check, do: fn _name, _opts -> {:ok, %{status: :ready, live_probe?: true}} end

  defp signin do
    [
      signin: fn -> {:ok, :signed_in} end,
      installed?: fn -> true end,
      browser_installed?: fn -> true end
    ]
  end

  defp blocking_probe, do: fn _id, _opts -> block() end

  defp block do
    receive do
      :never_sent -> {:ok, %{model: "m", latency_ms: 1}}
    end
  end

  defp probe_job(jobs, probe) do
    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: "providers.probe.start",
      params: %{"provider" => "anthropic"}
    }

    assert {:ok, view} = Router.route(request, operation_opts: [jobs: jobs, probe: probe])

    view["job_id"]
  end

  # Terminal status is what a poller waits for, so this polls the way the app
  # does rather than sleeping a guessed interval. Bounded at 200 × 10 ms: an
  # injected double that has not answered by then is a defect in the case, and
  # the caller's match on `{:ok, view}` fails rather than hangs.
  defp eventually_terminal(jobs, job_id, attempts \\ 200)

  defp eventually_terminal(_jobs, job_id, 0), do: {:error, {:never_terminal, job_id}}

  defp eventually_terminal(jobs, job_id, attempts) do
    {:ok, view} = Jobs.get(job_id, jobs)

    if view["status"] == "running" do
      Process.sleep(10)
      eventually_terminal(jobs, job_id, attempts - 1)
    else
      {:ok, view}
    end
  end

  # Sources, never rendered results: the projection under test is the daemon's.
  defp setup_state_opts do
    [
      readiness: fn ->
        %{
          status: :setup_required,
          failures: [
            %{
              component: "provider:anthropic",
              action: "Set ANTHROPIC_API_KEY.",
              gating: true,
              pane: "providers",
              detail_key: "provider:missing_credentials:anthropic"
            }
          ]
        }
      end,
      restart: fn ->
        %{
          required: true,
          reasons: [%{section: "providers", sentence: "Provider settings changed."}]
        }
      end,
      accounts: fn -> %{} end,
      sidecar_installed?: fn -> false end,
      legacy_service_unit: fn -> %{present: true, scope: :user, path: "/tmp/unit.plist"} end,
      secret_acl_restricted: fn -> %{present: false, keys: []} end,
      config_state: fn -> :clear end
    ]
  end

  # A method with more than one golden result is selected by the parameters that
  # produced it, so `settings.get` on one section is compared with the fixture
  # for that section rather than with whichever one comes first.
  defp fixture_result(method, params), do: fixture_result(fixtures(@successes), method, params)

  defp fixture_result(successes, method, params) do
    successes
    |> Enum.filter(&(&1["method"] == method))
    |> Enum.find(&matching_result?(&1, params))
    |> get_in(["response", "result"])
  end

  defp named_request(name), do: @requests |> fixtures() |> Enum.find(&(&1["name"] == name))

  defp golden_draft_facts(server, golden) do
    resolution =
      case {server.server, golden["resolved_command"]} do
        {%{transport: :http}, nil} -> nil
        {_stdio, nil} -> {:error, {:command_not_found, server.server.command}}
        {_stdio, program} -> {:ok, program}
      end

    %{resolution: resolution, conflict: golden["conflict"], draft_id: golden["draft_id"]}
  end

  # A result as it crosses the wire: what `Jason` makes of it.
  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  defp schema_detail_properties do
    @schema_path
    |> File.read!()
    |> Jason.decode!()
    |> get_in(["$defs", "homeSummaryDetail", "properties"])
  end

  defp named_fixture_result(name) do
    @successes
    |> fixtures()
    |> Enum.find(&(&1["name"] == name))
    |> get_in(["response", "result"])
  end

  defp matching_result?(record, %{"section" => section}),
    do: get_in(record, ["response", "result", "id"]) == section

  defp matching_result?(_record, _params), do: true

  # Keys and container kinds only — values differ between a fixture and a live
  # run by construction. An empty list is its own shape, so a fixture that
  # illustrates an element the router never returns still fails.
  defp shape(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, shape(v)} end)
  defp shape([]), do: []
  defp shape([head | _rest]), do: [shape(head)]
  defp shape(_value), do: :scalar

  defp port, do: [port: 4030]

  # What the daemon holds about each golden server: what is stored, its live
  # status and discovery, whether its subtree runs and where its command is.
  defp mcp_golden_facts(linear_tools) do
    linear = %{
      tool_count: 23,
      server_info: info("linear", "Linear", "1.4.2"),
      tools: linear_tools
    }

    fs_info = info("secure-filesystem-server", nil, "0.6.2")
    stopped = mcp_entry(:remote_unreachable, :shutdown)

    notes_discovery = %{
      tool_count: 4,
      server_info: info("notes-server", "Notes", "0.3.0"),
      tools: []
    }

    %{
      "context7" =>
        mcp_facts(%{
          presence: %{env: [], headers: [{"CONTEXT7_API_KEY", false}], client_secret: false}
        }),
      "filesystem" =>
        mcp_facts(%{
          entry: %{
            mcp_entry(:ready, nil)
            | discovery: %{tool_count: 11, server_info: fs_info, tools: []}
          },
          alive?: true,
          resolution: {:ok, "/opt/homebrew/bin/npx"}
        }),
      "github" => mcp_facts(%{entry: mcp_entry(:reauthorization_required, :sign_in_required)}),
      "linear" =>
        mcp_facts(%{
          presence: %{env: [], headers: [{"Authorization", true}], client_secret: false},
          entry: %{mcp_entry(:ready, nil) | discovery: linear},
          alive?: true
        }),
      "notes" =>
        mcp_facts(%{
          entry: %{stopped | discovery: notes_discovery},
          resolution: {:ok, "/opt/homebrew/bin/node"}
        }),
      "postgres" =>
        mcp_facts(%{
          presence: %{env: [{"DATABASE_URI", true}], headers: [], client_secret: false},
          entry: mcp_entry(:invalid_remote_config, :command_not_found),
          resolution: {:error, {:command_not_found, "uvx"}}
        })
    }
  end

  defp mcp_facts(facts) do
    Map.merge(
      %{
        presence: %{env: [], headers: [], client_secret: false},
        entry: nil,
        alive?: false,
        resolution: nil,
        grant: nil
      },
      facts
    )
  end

  defp mcp_entry(status, detail),
    do: %{status: status, detail: detail, subject: nil, discovery: nil, stderr_tail: []}

  defp info(name, title, version), do: %{name: name, title: title, version: version}

  defp tool_metadata(tool) do
    %{
      name: tool["name"],
      title: tool["title"],
      description: tool["description"],
      read_only: tool["read_only"],
      destructive: tool["destructive"]
    }
  end

  defp engine_identity do
    %{
      "engine_id" => "fermix-core",
      "product_version" => "0.9.0",
      "build_id" => "b",
      "source_commit" => "c",
      "distribution_identity" => "macos_app",
      "artifact_target" => "macos_aarch64",
      "architecture" => "arm64",
      "pid" => "1"
    }
  end

  defp health do
    %{
      status: :ok,
      restart_required?: true,
      restart_reasons: ["providers"],
      providers: [%{name: "openai_codex", status: :ok, auth_mode: :oauth, primary: true}],
      failures: []
    }
  end

  defp snapshot do
    %{
      generated_at: ~U[2026-08-19 12:00:00Z],
      readiness: %{status: :ready, failures: []},
      daemon: %{status: :running, version: "0.9.0", uptime_ms: 1, pid: "1"},
      provider: %{active: :openai_codex, model: "m", auth_mode: :oauth, reasoning_effort: :high},
      channels: [
        %{name: "telegram", status: :ok, enabled: true, mode: :polling, process_alive: true}
      ],
      memory: %{repo: :ready, conversation_store: :ready, store: :ready},
      jobs: %{
        scheduled: 1,
        running: 0,
        paused: 0,
        failed_recent: 0,
        next: %{id: "j", name: "n", next_run_at: "2026-08-19T12:00:00Z", state: "scheduled"},
        status: :ok
      },
      agents: %{
        main: %{
          health: :online,
          activity: :idle,
          status: :idle,
          active_conversations: 0,
          pending_conversations: 0
        },
        skill_workers: 0,
        running_skill_workers: 0
      },
      realtime: %{
        enabled: true,
        status: :ready,
        provider: :openai,
        engine: "openai_realtime",
        model: "m",
        socket_alive: true,
        active_sessions: 0,
        active_clients: 0,
        companion_connected?: true
      },
      capabilities: %{builtin: 1, skill: 1, mcp: 1, total: 3}
    }
  end

  defp diagnostics_opts do
    [
      identity_provider: fn -> {:ok, engine_identity()} end,
      service_provider: fn -> {:ok, %{scope: nil, state: :app_managed}} end,
      logs_provider: fn params -> Logs.query(params, log_file: log_file()) end,
      doctor_provider: fn -> {:ok, doctor_session_view()} end
    ]
  end

  defp doctor_session_view do
    fixture_result("doctor.get", %{})
  end

  defp log_file do
    dir = SafeRm.make_tmp_dir!("management_contract_logs")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    path = Path.join(dir, "fermix.log")

    File.write!(path, """
    2026-08-19T12:00:00.512431 info [realtime] local voice socket listening
    2026-08-19T12:00:01.884907 warning Daemon accept error
    """)

    path
  end

  defp lifecycle_server do
    start_supervised!({Lifecycle, name: :"contract_lifecycle_#{unique()}"}, id: :"lc_#{unique()}")
  end

  defp doctor_server do
    tasks = :"contract_doctor_tasks_#{unique()}"
    start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

    start_supervised!({Doctor, name: :"contract_doctor_#{unique()}", task_supervisor: tasks},
      id: :"doctor_#{unique()}"
    )
  end

  defp unique, do: System.unique_integer([:positive, :monotonic])

  defp assert_classified(%{"expect" => "v1"} = record) do
    assert {:ok, {:v1, request}} = classify(record), "golden v1 frame rejected: #{record["name"]}"
    assert request.method == record["method"]
  end

  defp assert_classified(%{"expect" => "v0"} = record) do
    assert {:ok, {:v0, _request}} = classify(record),
           "golden v0 frame rejected: #{record["name"]}"
  end

  defp assert_classified(%{"expect" => "invalid_v0"} = record) do
    assert {:error, :invalid_v0_request} = classify(record),
           "golden invalid frame accepted: #{record["name"]}"
  end

  # Both are valid v1 frames: what they prove happens after classification, in
  # the router and in the responder, so classification only has to accept them.
  defp assert_classified(%{"expect" => "refused_by_router"} = record) do
    assert {:ok, {:v1, request}} = classify(record),
           "golden N-1 frame rejected: #{record["name"]}"

    assert request.method == record["method"]
  end

  defp assert_classified(%{"expect" => "response"}), do: :ok

  defp assert_classified(%{"expect" => "error"} = record) do
    assert {:error, {:v1, response}} = classify(record),
           "golden reject frame accepted: #{record["name"]}"

    assert response["error"]["code"] == record["error_code"]
    refute Map.has_key?(response, "result")
  end

  defp classify(record), do: Protocol.decode_request(Jason.encode!(record["frame"]))

  defp outcome_label(%{"expect" => "error"} = record), do: record["error_code"]
  defp outcome_label(record), do: record["expect"]

  defp error_code_enum(schema) do
    schema["$defs"]["error"]["properties"]["error"]["properties"]["code"]["enum"]
  end

  defp def_key(method), do: String.replace(method, ".", "_")

  defp enum_of(%{"enum" => enum}), do: enum
  defp enum_of(%{"oneOf" => [%{"enum" => enum} | _rest]}), do: enum

  defp stringify_values(minimums) do
    Map.new(minimums, fn {method, minimum} -> {method, minimum} end)
  end

  defp stringify(limits) do
    Map.new(limits, fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp fixtures(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp listen!(socket_path, ceiling) do
    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        {:active, false},
        {:ifaddr, {:local, socket_path}},
        {:packet, 4},
        {:packet_size, ceiling},
        {:reuseaddr, true}
      ])

    socket
  end

  defp mkdir! do
    path =
      Path.join(
        System.tmp_dir!(),
        "fermix-management-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(path)
    path
  end
end
