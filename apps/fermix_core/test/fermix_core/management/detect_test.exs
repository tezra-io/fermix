defmodule FermixCore.Management.DetectTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Harness
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Vendors
  alias FermixCore.Management.Detect
  alias FermixCore.Management.Router
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.WireSchema

  # What is said of a harness and beside it is asked of a computer with these two.
  @two [Harness.Codex, Harness.Claude]

  defp run(targets, opts), do: Detect.run(targets, [harnesses: @two] ++ opts)

  defp probes do
    [
      existing_primary: fn -> {:ok, :openai_codex} end,
      claude_code: fn -> true end,
      codex_cli: fn -> false end,
      ollama: fn -> {:error, :econnrefused} end,
      harness_vendors: fn -> vendors(true) end,
      sign_in_marks: fn -> {:ok, %{}} end,
      machine: fn -> "this computer" end,
      engine_role: fn -> :primary end
    ] ++ meetbot_probes(true, true, true) ++ local_stt_probes(:ok, true)
  end

  defp local_stt_probes(ready, available?) do
    [local_stt_ready: fn -> ready end, local_stt_available: fn -> available? end]
  end

  defp meetbot_probes(installed?, browser?, signed_in?) do
    [
      meetbot_installed: fn -> installed? end,
      meetbot_browser_installed: fn -> browser? end,
      meetbot_signed_in: fn -> signed_in? end,
      meet_here: fn -> :ok end
    ]
  end

  test "answers one row per target, in the order asked" do
    targets = ~w(harness_vendors existing_primary claude_code)

    assert %{"results" => results} = run(targets, probes: probes())
    assert Enum.map(results, & &1["target"]) == targets

    assert results == [
             %{
               "target" => "harness_vendors",
               "present" => true,
               "detail" => "claude, codex",
               "vendors" => vendor_rows(),
               "guidance" => nil
             },
             %{"target" => "existing_primary", "present" => true, "detail" => "openai_codex"},
             %{"target" => "claude_code", "present" => true, "detail" => nil}
           ]
  end

  test "every row carries the three published fields, present or not" do
    assert %{"results" => results} = run(Detect.targets(), probes: probes())

    for row <- results do
      # The per-target extras beside the three fields every row carries: the
      # harness row's vendors and guidance, the notetaker row's sign-in, and
      # whether Google Meet or speech on the computer can run here.
      extras = ~w(vendors guidance signed_in available)
      assert row |> Map.drop(extras) |> Map.keys() |> Enum.sort() == ~w(detail present target)

      assert is_boolean(row["present"])
      assert is_nil(row["detail"]) or is_binary(row["detail"])
      assert Map.has_key?(row, "available") == row["target"] in ~w(meetbot local_stt)
    end
  end

  # A home that has never chosen a provider is what tells onboarding to ask.
  test "a home with no chosen primary reports the target absent" do
    probes = Keyword.put(probes(), :existing_primary, fn -> {:ok, nil} end)

    assert %{"results" => [row]} = Detect.run(["existing_primary"], probes: probes)
    assert row == %{"target" => "existing_primary", "present" => false, "detail" => nil}
  end

  # Two blocks flagged primary is a configuration that exists and is ambiguous.
  # Reporting it absent would send onboarding through a first-run flow over a
  # home that already has providers configured.
  test "an ambiguous primary is present with no single name" do
    probes = Keyword.put(probes(), :existing_primary, fn -> {:error, :multiple_primary} end)

    assert %{"results" => [row]} = Detect.run(["existing_primary"], probes: probes)
    assert row == %{"target" => "existing_primary", "present" => true, "detail" => nil}
  end

  test "a reachable Ollama reports how many models it serves" do
    probes = Keyword.put(probes(), :ollama, fn -> {:ok, [%{id: "a"}, %{id: "b"}]} end)

    assert %{"results" => [row]} = Detect.run(["ollama"], probes: probes)
    assert row == %{"target" => "ollama", "present" => true, "detail" => "2 models"}

    single = Keyword.put(probes(), :ollama, fn -> {:ok, [%{id: "a"}]} end)
    assert %{"results" => [one]} = Detect.run(["ollama"], probes: single)
    assert one["detail"] == "1 model"
  end

  test "no installed harness vendor is absent rather than an empty name list" do
    probes = Keyword.put(probes(), :harness_vendors, fn -> vendors(false) end)

    assert %{"results" => [row]} = run(["harness_vendors"], probes: probes)
    refute row["present"]
    assert row["detail"] == nil
    assert length(row["vendors"]) == 2
    assert is_binary(row["guidance"])
  end

  test "harness readiness publishes installed, version and auth facts without paths" do
    detections = %{
      "claude" => %{
        vendor: "claude",
        binary: "/private/claude",
        available?: false,
        version: nil,
        auth: :absent
      },
      "codex" => %{
        vendor: "codex",
        binary: "/private/codex",
        available?: true,
        version: "codex 1.2",
        auth: :authenticated
      }
    }

    result = run(["harness_vendors"], probes: [harness_vendors: fn -> detections end])
    [row] = result["results"]

    assert row["present"]
    assert row["detail"] == "codex"
    assert row["guidance"] == nil

    assert row["vendors"] == [
             %{
               "vendor" => "claude",
               "installed" => false,
               "version" => nil,
               "auth" => "absent",
               "signed_out" => false,
               "update_confirm" => nil
             },
             %{
               "vendor" => "codex",
               "installed" => true,
               "version" => "codex 1.2",
               "auth" => "authenticated",
               "signed_out" => false,
               "update_confirm" => update_confirm("codex")
             }
           ]

    refute Jason.encode!(result) =~ "/private/"
  end

  # M98 D10: a run that failed to sign in marked its agent. `auth` keeps its
  # three published values (released apps decode it as a closed set); the mark
  # is its own optional fact beside it, with a sentence the apps already draw.
  describe "a sign-in mark" do
    test "a marked agent reads signed out, with the sentence that says what clears it" do
      probes = marked_probes({:ok, %{"codex" => %{run_id: "hr_0a1b2c3d4e5f"}}})

      assert %{"results" => [row]} = run(["harness_vendors"], probes: probes)

      assert [%{"vendor" => "claude"} = claude, %{"vendor" => "codex"} = codex] = row["vendors"]
      assert codex["signed_out"] == true
      assert codex["auth"] == "authenticated"
      assert claude["signed_out"] == false

      assert row["guidance"] ==
               "Codex failed to sign in on its last run on this Mac. Sign in again (run codex " <>
                 "login in a terminal); the next run that works clears this."
    end

    test "marks that cannot be read leave the fact out rather than guess it" do
      probes = marked_probes({:error, :enotdir})

      assert %{"results" => [row]} = run(["harness_vendors"], probes: probes)
      for vendor <- row["vendors"], do: refute(Map.has_key?(vendor, "signed_out"))
      assert row["guidance"] == nil
    end

    test "a computer whose home is on a server says whose agents these are" do
      probes = Keyword.put(marked_probes({:ok, %{}}), :engine_role, fn -> :device end)

      assert %{"results" => [row]} = run(["harness_vendors"], probes: probes)

      assert row["guidance"] ==
               "These are this Mac's coding harnesses. While your home is on your server, " <>
                 "Fermix runs coding harnesses there, approved and signed in there."
    end
  end

  # M98 G1b-3: the owner pressed Check again, their word that they signed in:
  # the named agents' marks are cleared in this machine's store, and the answer
  # is this machine's agents read again.
  test "the versioned check reports individual CLI evidence and capacity with no token" do
    probe = fn vendor, _opts ->
      %{
        vendor: vendor,
        state: :ready,
        ready: true,
        recovery: :device_code,
        account_id: "acct_01",
        version: "0.177.4",
        account_label: "Example",
        billing: :subscription,
        checked_at: 123,
        token: "never"
      }
    end

    options = [
      harnesses: @two,
      probes: probes(),
      sign_in: [
        path:
          Path.join(System.tmp_dir!(), "fermix-absent-#{System.unique_integer([:positive])}.db")
      ],
      coding: [check: probe, total_memory_bytes: 8_589_934_592, executor_id: "studio"]
    ]

    request = %{
      request_id: "check",
      protocol_version: 2,
      method: "coding_agents.check",
      params: %{"vendors" => ["codex"], "coding_v" => 1, "executor_id" => "studio"}
    }

    assert {:ok, %{"coding" => status}} = Router.route(request, operation_opts: options)
    assert status["executor_id"] == "studio"
    assert status["total_memory_bytes"] == 8_589_934_592
    assert status["code_session_limit"] == 4

    assert [
             %{
               "vendor" => "codex",
               "ready" => true,
               "version" => "0.177.4",
               "account_label" => "Example",
               "recovery" => "device_code",
               "billing" => "subscription"
             }
           ] = status["agents"]

    examples = Application.app_dir(:fermix_core, "priv/management/fixtures/success.jsonl")

    fixture =
      examples
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["name"] == "coding_agents_check_code"))

    assert status == fixture["response"]["result"]["coding"]
    refute inspect(status) =~ "never"
    wrong = put_in(request, [:params, "executor_id"], "other")
    assert {:error, :unavailable, _} = Router.route(wrong, operation_opts: options)

    assert {:error, :invalid_params, _} =
             Router.route(put_in(request, [:params, "coding_v"], 2), operation_opts: options)
  end

  test "an agent the worker could not check reads as checked, with no recovery, and holds to the schema" do
    probe = fn vendor, _opts ->
      %{vendor: vendor, state: :worker_unavailable, ready: false, recovery: nil, checked_at: 123}
    end

    options = [
      harnesses: @two,
      probes: probes(),
      sign_in: [
        path:
          Path.join(System.tmp_dir!(), "fermix-absent-#{System.unique_integer([:positive])}.db")
      ],
      coding: [check: probe, total_memory_bytes: 8_589_934_592, executor_id: "studio"]
    ]

    request = %{
      request_id: "check",
      protocol_version: 2,
      method: "coding_agents.check",
      params: %{"vendors" => ["codex"], "coding_v" => 1, "executor_id" => "studio"}
    }

    assert {:ok, %{"coding" => status}} = Router.route(request, operation_opts: options)
    wire = status |> Jason.encode!() |> Jason.decode!()

    assert [%{"state" => "worker_unavailable", "ready" => false, "recovery" => nil}] =
             wire["agents"]

    schema =
      Application.app_dir(:fermix_core, "priv/management/protocol.schema.json")
      |> File.read!()
      |> Jason.decode!()

    account = FermixTestSupport.WireSchema.ref("codingAccount")
    assert FermixTestSupport.WireSchema.errors(hd(wire["agents"]), account, schema) == []
  end

  # M127: a CLI that ends with an error says why in its own words, and the row of its check
  # carries them (`coding_agents_check_refused`).
  test "a check's row carries what a CLI that refused to run said last, as its golden has it" do
    told = golden("success", "coding_agents_check_refused")["response"]["result"]
    [%{"vendor_message" => said, "checked_at" => at}] = told["coding"]["agents"]

    check = fn "claude", _opts ->
      %{vendor: "claude", state: :unverified, ready: false, recovery: nil}
      |> Map.merge(%{checked_at: at, vendor_message: said})
    end

    detected = %{
      "antigravity" => %{
        vendor: "antigravity",
        available?: false,
        version: nil,
        auth: :absent
      },
      "claude" => %{vendor: "claude", available?: true, version: nil, auth: :authenticated},
      "codex" => %{vendor: "codex", available?: false, version: nil, auth: :absent}
    }

    options = [
      probes: Keyword.put(probes(), :harness_vendors, fn -> detected end),
      sign_in: [
        path: Path.join(System.tmp_dir!(), "fermix-absent-#{System.unique_integer()}.db")
      ],
      coding: [check: check, total_memory_bytes: 8_589_934_592, executor_id: "studio"]
    ]

    ask = golden("requests", "coding_agents_check_refused")["frame"]
    request = %{request_id: "r", protocol_version: 2, method: ask["method"]}

    assert {:ok, answer} =
             Router.route(Map.put(request, :params, ask["params"]), operation_opts: options)

    assert answer |> Jason.encode!() |> Jason.decode!() == told

    schema =
      Application.app_dir(:fermix_core, "priv/management/protocol.schema.json")
      |> File.read!()
      |> Jason.decode!()

    assert errors(told["coding"], "codingStatus", schema) == []

    for row <- hd(told["results"])["vendors"],
        do: assert(errors(row, "harnessVendor", schema) == [])
  end

  # The three lists of harness names are open: the harness list is the check, not the schema.
  describe "a harness beyond the first two" do
    setup do
      detected =
        for {name, version, auth} <- [
              {"claude", "2.1.1", :authenticated},
              {"codex", "0.100.0", :unverified},
              {"paper", "3.1.4", :unverified}
            ],
            into: %{},
            do: {name, %{vendor: name, available?: true, version: version, auth: auth}}

      check = fn vendor, _opts ->
        %{
          vendor: vendor,
          state: :ready,
          ready: true,
          version: "3.1.4",
          billing: :subscription,
          recovery: :host,
          checked_at: 123
        }
      end

      options = [
        harnesses: [Harness.Codex, Harness.Claude, PaperHarness],
        probes: Keyword.put(probes(), :harness_vendors, fn -> detected end),
        sign_in: [
          path: Path.join(System.tmp_dir!(), "fermix-absent-#{System.unique_integer()}.db")
        ],
        coding: [check: check, total_memory_bytes: 8_589_934_592, executor_id: "studio"]
      ]

      schema =
        Application.app_dir(:fermix_core, "priv/management/protocol.schema.json")
        |> File.read!()
        |> Jason.decode!()

      %{options: options, schema: schema}
    end

    test "is checked by its name and answered as the contract and its golden have it", ctx do
      ask = golden("requests", "coding_agents_check_harness")["frame"]
      assert errors(ask["params"], "coding_agents_check_params", ctx.schema) == []

      request = %{
        request_id: ask["request_id"],
        protocol_version: ask["protocol_version"],
        method: ask["method"],
        params: ask["params"]
      }

      assert {:ok, answer} = Router.route(request, operation_opts: ctx.options)
      told = golden("success", "coding_agents_check_harness")["response"]
      assert told["request_id"] == ask["request_id"]
      assert answer |> Jason.encode!() |> Jason.decode!() == told["result"]

      assert %{"coding" => coding, "results" => [%{"vendors" => rows}]} = told["result"]
      assert Enum.map(rows, & &1["vendor"]) == ~w(claude codex paper)
      assert errors(coding, "codingStatus", ctx.schema) == []
      all = for %{"vendor" => name} <- rows, do: Map.put(hd(coding["agents"]), "vendor", name)
      assert errors(%{coding | "agents" => all}, "codingStatus", ctx.schema) == []
      named = %{"vendors" => Enum.map(rows, & &1["vendor"])}
      assert errors(named, "coding_agents_check_params", ctx.schema) == []
      vendors = get_in(ctx.schema, ["$defs", "detectResult", "properties", "vendors"])
      assert WireSchema.errors(rows, vendors, ctx.schema) == []
    end

    test "is looked for on this computer where nothing answers for it", ctx do
      gone = fn _name -> nil end
      harnesses = ctx.options[:harnesses]
      found = Vendors.detect_all(harnesses: harnesses, find_executable: gone, home: "/nowhere")
      assert found |> Map.keys() |> Enum.sort() == ~w(claude codex paper)

      assert Vendors.detect_all(find_executable: gone) |> Map.keys() ==
               ~w(antigravity claude codex)
    end

    test "has a plain name of at most 32 letters, and each is asked for once", ctx do
      for bad <- ["", "Paper", "paper harness", "../paper", "1paper", String.duplicate("a", 33)] do
        refute errors(%{"vendors" => [bad]}, "coding_agents_check_params", ctx.schema) == []
        row = %{"vendor" => bad, "installed" => true, "version" => nil, "auth" => "absent"}
        refute errors(row, "harnessVendor", ctx.schema) == []
      end

      twice = %{"vendors" => ["paper", "paper"]}
      refute errors(twice, "coding_agents_check_params", ctx.schema) == []
    end

    test "is not one this computer offers: its name is refused, whatever the schema takes",
         ctx do
      request = %{
        request_id: "check",
        protocol_version: 2,
        method: "coding_agents.check",
        params: %{"vendors" => ["paper"]}
      }

      assert {:error, :invalid_params, %{"field" => "vendors"}} =
               Router.route(request, operation_opts: Keyword.delete(ctx.options, :harnesses))
    end

    defp errors(value, name, schema), do: WireSchema.errors(value, WireSchema.ref(name), schema)

    defp golden(file, name) do
      Application.app_dir(:fermix_core, "priv/management/fixtures/#{file}.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["name"] == name)) || flunk("there is no golden #{name}")
    end
  end

  describe "check_agents/2" do
    setup do
      home = FermixTestSupport.SafeRm.make_tmp_dir!("detect-check-agents")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)

      path = MachineStore.path(home)
      store = start_supervised!({MachineStore, name: nil, path: path, open?: true})

      for {vendor, run_id} <- [{"codex", "hr_0a1b2c3d4e5f"}, {"claude", "hr_1234abcd5678"}] do
        mark = %{marked_at: ~U[2026-03-14 09:26:53Z], run_id: run_id}
        :ok = MachineStore.put_mark(vendor, mark, server: store)
      end

      opts = [
        harnesses: @two,
        probes: Keyword.take(marked_probes(nil), [:harness_vendors, :machine, :engine_role]),
        sign_in: [path: path, vendor_opts: [codex_home: home, claude_config_dir: home]]
      ]

      %{store: store, opts: opts}
    end

    test "clears the named agents' marks and answers the agents' row", ctx do
      assert {:ok, %{"results" => [row]}} = Detect.check_agents(["claude"], ctx.opts)

      assert row["target"] == "harness_vendors"
      assert [%{"vendor" => "claude"} = claude, %{"vendor" => "codex"} = codex] = row["vendors"]
      assert claude["signed_out"] == false
      assert codex["signed_out"] == true
      assert {:ok, marks} = MachineStore.marks(server: ctx.store)
      assert Map.keys(marks) == ["codex"]
    end

    test "a store that cannot be read is refused with a sentence, nothing cleared", ctx do
      blocked = Path.join(ctx.opts[:sign_in][:path], "not-a-folder/coding.db")
      opts = put_in(ctx.opts, [:sign_in, :path], blocked)

      assert {:error, {:unavailable, "coding_agents", sentence}} =
               Detect.check_agents(["codex"], opts)

      assert sentence =~ "sign-in"
      assert {:ok, marks} = MachineStore.marks(server: ctx.store)
      assert map_size(marks) == 2
    end
  end

  test "no coding CLI carries installation guidance and preserves unverified auth" do
    detections = %{
      "claude" => %{vendor: "claude", available?: false, version: nil, auth: :unverified},
      "codex" => %{vendor: "codex", available?: false, version: nil, auth: :absent}
    }

    result = run(["harness_vendors"], probes: [harness_vendors: fn -> detections end])
    [row] = result["results"]

    refute row["present"]
    assert row["guidance"] =~ "Install the Codex or Claude Code CLI"
    assert hd(row["vendors"])["auth"] == "unverified"
  end

  test "no coding CLI names every harness there is to install" do
    harnesses = [Harness.Codex, Harness.Claude, PaperHarness]
    gone = fn _name -> nil end
    found = Vendors.detect_all(harnesses: harnesses, find_executable: gone, home: "/nowhere")
    opts = [harnesses: harnesses, probes: [harness_vendors: fn -> found end]]

    %{"results" => [row]} = Detect.run(["harness_vendors"], opts)
    assert row["guidance"] =~ "Install the Codex, Claude Code or Paper Harness CLI, then"
  end

  defp marked_probes(marks) do
    detections = %{
      "claude" => %{vendor: "claude", available?: true, version: "2.1.9", auth: :unverified},
      "codex" => %{vendor: "codex", available?: true, version: "codex 0.9", auth: :authenticated}
    }

    [
      harness_vendors: fn -> detections end,
      sign_in_marks: fn -> marks end,
      machine: fn -> "this Mac" end,
      engine_role: fn -> :primary end
    ]
  end

  defp vendors(installed) do
    Map.new(["claude", "codex"], fn vendor ->
      {vendor, %{vendor: vendor, available?: installed, version: nil, auth: :absent}}
    end)
  end

  defp vendor_rows do
    Enum.map(["claude", "codex"], fn vendor ->
      %{
        "vendor" => vendor,
        "installed" => true,
        "version" => nil,
        "auth" => "absent",
        "signed_out" => false,
        "update_confirm" => update_confirm(vendor)
      }
    end)
  end

  defp update_confirm(vendor) do
    label = %{"claude" => "Claude Code", "codex" => "Codex"}[vendor]
    "Updating #{label} may interrupt sessions that are working on that computer."
  end

  # The notetaker's sign-in is the one fact the app cannot see for itself: the
  # marker lives beside a browser profile nothing on the wire exposes. Without
  # this row the Meetings pane keeps drawing the idle sign-in control over a
  # notetaker that signed in yesterday.
  describe "the meetbot row" do
    test "both halves installed and signed in reports the sign-in" do
      probes = Keyword.merge(probes(), meetbot_probes(true, true, true))

      assert %{"results" => [row]} = Detect.run(["meetbot"], probes: probes)

      assert row == %{
               "target" => "meetbot",
               "present" => true,
               "detail" => "Signed in to Google",
               "signed_in" => true,
               "available" => true
             }
    end

    test "installed but never signed in says so rather than saying nothing" do
      probes = Keyword.merge(probes(), meetbot_probes(true, true, false))

      assert %{"results" => [row]} = Detect.run(["meetbot"], probes: probes)

      assert row == %{
               "target" => "meetbot",
               "present" => true,
               "detail" => "Not signed in to Google",
               "signed_in" => false,
               "available" => true
             }
    end

    # Absent the notetaker there is nothing to be signed in to, so the row says
    # nothing rather than "not signed in", and the marker is never read.
    test "a sidecar with no browser is absent and carries no sign-in detail" do
      probes =
        Keyword.merge(
          probes(),
          meetbot_installed: fn -> true end,
          meetbot_browser_installed: fn -> false end,
          meetbot_signed_in: fn -> flunk("the sign-in was read for an absent notetaker") end
        )

      assert %{"results" => [row]} = Detect.run(["meetbot"], probes: probes)

      assert row == %{
               "target" => "meetbot",
               "present" => false,
               "detail" => nil,
               "signed_in" => nil,
               "available" => true
             }
    end

    test "no sidecar at all is absent" do
      probes =
        Keyword.merge(
          probes(),
          meetbot_installed: fn -> false end,
          meetbot_browser_installed: fn -> flunk("the browser was read with no sidecar") end,
          meetbot_signed_in: fn -> flunk("the sign-in was read with no sidecar") end
        )

      assert %{"results" => [row]} = Detect.run(["meetbot"], probes: probes)

      assert row == %{
               "target" => "meetbot",
               "present" => false,
               "detail" => nil,
               "signed_in" => nil,
               "available" => true
             }
    end

    # M97 D24: an Always On server has no screen to sign the notetaker in to
    # Google on, so the row says Google Meet cannot run there before the
    # Meetings pane offers anything, in the sentence every surface says. What
    # is installed and signed in is still read as it is.
    test "on an Always On server Google Meet is unavailable, in the D24 sentence" do
      for {installed?, signed_in?} <- [{true, true}, {false, nil}],
          {zoom?, zoom_words} <- [
            {true, "Zoom meetings work on your server."},
            {false, "Zoom meetings work on your server once Zoom is set up."}
          ] do
        probes =
          probes()
          |> Keyword.merge(meetbot_probes(installed?, installed?, signed_in?))
          |> Keyword.merge(
            meet_here: fn -> {:error, :meet_unavailable_on_server} end,
            meet_zoom: fn -> zoom? end
          )

        assert %{"results" => [row]} = Detect.run(["meetbot"], probes: probes)

        assert row == %{
                 "target" => "meetbot",
                 "present" => installed?,
                 "detail" =>
                   "Google Meet is not available on your server yet: the notetaker needs a " <>
                     "Google sign-in on a computer with a screen. " <> zoom_words,
                 "signed_in" => signed_in?,
                 "available" => false
               }

        assert row["detail"] == FermixCore.Meetings.meet_unavailable_sentence(zoom?)
      end
    end
  end

  # M129: an app that finds speech on the computer chosen in the Voice section
  # and this row absent starts the install on a new computer. `present` is the
  # sidecar and the Speech language's pack both installed; `available` is
  # whether this machine has a build at all, so an app never starts an install
  # that can only refuse.
  describe "the local_stt row" do
    test "installed is present" do
      probes = Keyword.merge(probes(), local_stt_probes(:ok, true))

      assert %{"results" => [row]} = Detect.run(["local_stt"], probes: probes)

      assert row == %{
               "target" => "local_stt",
               "present" => true,
               "detail" => nil,
               "available" => true
             }
    end

    test "a missing half is absent, and the machine can still install it" do
      for reason <- [:sidecar_not_installed, :pack_not_installed, {:unknown_language, "xx"}] do
        probes = Keyword.merge(probes(), local_stt_probes({:error, reason}, true))

        assert %{"results" => [row]} = Detect.run(["local_stt"], probes: probes)

        assert row == %{
                 "target" => "local_stt",
                 "present" => false,
                 "detail" => nil,
                 "available" => true
               }
      end
    end

    test "a machine with no build says so" do
      probes = Keyword.merge(probes(), local_stt_probes({:error, :no_release_pinned}, false))

      assert %{"results" => [row]} = Detect.run(["local_stt"], probes: probes)
      assert %{"present" => false, "available" => false} = row
    end
  end

  test "the published target catalog is closed" do
    assert Detect.targets() ==
             ~w(existing_primary claude_code codex_cli ollama harness_vendors meetbot local_stt)

    assert Enum.all?(Detect.targets(), &Detect.target?/1)
    refute Detect.target?("something_else")
    refute Detect.target?(:existing_primary)
  end
end

defmodule FermixCore.Management.DetectClaudeCodeTest do
  @moduledoc """
  The `claude_code` row with NO probe injected.

  Every other case here injects the probe, which is exactly how a detection
  that read the credential VALUE — one `security ... -w` per call, and a macOS
  allow dialog with it — stayed invisible to the suite. This case drives the
  default path, so the argv is the daemon's own.

  `async: false` and `PATH` restored in `on_exit`: `PATH` is host state, and a sync
  module has the VM to itself.

  The home is host state that no test can move: `System.user_home!/0` keeps the one
  the VM started with, whatever `HOME` is set to later. So a case that reaches the
  file half of the probe gives it a place of its own for the file, and leaves the
  keychain half as the daemon runs it. Left to the real home, that case was red on
  every computer where Claude Code keeps its sign-in in a file.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Auth.AnthropicLogin
  alias FermixCore.Management.Detect
  alias FermixTestSupport.SafeRm

  setup do
    path = System.get_env("PATH")
    dir = SafeRm.make_tmp_dir!("detect_claude_code")
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    System.put_env("PATH", bin <> ":" <> path)

    on_exit(fn ->
      System.put_env("PATH", path)
      SafeRm.rm_rf!(dir)
    end)

    %{bin: bin, log: Path.join(dir, "argv.log"), credentials: Path.join(dir, ".credentials.json")}
  end

  test "asks the keychain for presence, never for the value", %{bin: bin, log: log} do
    write_security(bin, log, 0)

    assert %{"results" => [row]} = Detect.run(["claude_code"])
    assert row == %{"target" => "claude_code", "present" => true, "detail" => nil}

    argv = log |> File.read!() |> String.split("\n", trim: true)

    assert argv == ["find-generic-password", "-s", "Claude Code-credentials"]
    refute "-w" in argv
  end

  test "no keychain item and no credentials file is absent", %{
    bin: bin,
    log: log,
    credentials: file
  } do
    write_security(bin, log, 44)

    assert %{"results" => [row]} = Detect.run(["claude_code"], probes: [claude_code: at(file)])
    assert row["present"] == false
    assert File.read!(log) =~ "find-generic-password"
  end

  test "a credentials file with no keychain item is present", %{
    bin: bin,
    log: log,
    credentials: file
  } do
    write_security(bin, log, 44)
    File.write!(file, "{}")

    assert %{"results" => [row]} = Detect.run(["claude_code"], probes: [claude_code: at(file)])
    assert row["present"] == true
  end

  # The daemon's own probe, with the file looked for at `file` and not in the home.
  defp at(file), do: fn -> AnthropicLogin.claude_code_present?(credentials_path: file) end

  defp write_security(bin, log, exit_status) do
    path = Path.join(bin, "security")

    File.write!(path, """
    #!/bin/sh
    for arg in "$@"; do printf '%s\\n' "$arg" >> #{log}; done
    exit #{exit_status}
    """)

    File.chmod!(path, 0o755)
    # macOS checks a new program at its first launch, which can take longer than
    # the probe's two seconds on a busy machine. So that launch is this one, which
    # has no limit; without an argument it writes nothing to the log.
    assert {"", ^exit_status} = System.cmd(path, [])
  end
end
