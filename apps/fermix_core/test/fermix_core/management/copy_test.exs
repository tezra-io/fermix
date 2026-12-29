defmodule FermixCore.Management.CopyTest do
  @moduledoc """
  The daemon-side copy gate (M34 native setup §7.7, §7.8 step 4).

  Every sentence in this file's case set is one a front-end renders verbatim:
  the app cannot correct it and the browser door does not try. The case set is
  walked out of the live producers rather than listed here, so a row, a
  remediation, a restart reason or a readiness action added in Elixir joins the
  gate on the day it lands instead of on the day someone remembers.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Auth.AnthropicLogin
  alias FermixCore.Auth.ClientRejection
  alias FermixCore.Auth.OAuthProviders
  alias FermixCore.Auth.Redaction
  alias FermixCore.Capabilities.MCP.Config, as: McpConfig
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Computers
  alias FermixCore.Computers.Consent
  alias FermixCore.Computers.Facts, as: ComputerFacts
  alias FermixCore.Computers.Offers
  alias FermixCore.Computers.Offers.ComputerUse, as: ComputerUseOffer
  alias FermixCore.Computers.Offers.Places, as: PlacesOffer
  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerTask.PlannerModels
  alias FermixCore.Cues.Config, as: CuesConfig
  alias FermixCore.Cues.Filter.Decision
  alias FermixCore.Cues.FollowUpReadiness
  alias FermixCore.Cues.FollowUps
  alias FermixCore.Cues.Mandates
  alias FermixCore.Cues.ProposalView
  alias FermixCore.Harness.SignIn
  alias FermixCore.Home.Archive
  alias FermixCore.Home.Candidate, as: HomeCandidate
  alias FermixCore.Home.Join, as: HomeJoin
  alias FermixCore.Home.Leave, as: HomeLeave
  alias FermixCore.Home.Move, as: HomeMove
  alias FermixCore.Home.MoveReadiness
  alias FermixCore.Home.ReleaseTable
  alias FermixCore.Home.RestartHold
  alias FermixCore.Home.ServerPrimary
  alias FermixCore.Home.ServerRestart
  alias FermixCore.Home.Snapshot.Recipient, as: SnapshotRecipient
  alias FermixCore.Home.Snapshot.Recovery
  alias FermixCore.Home.Snapshot.Run, as: SnapshotRun
  alias FermixCore.Home.Snapshot.S3, as: SnapshotS3
  alias FermixCore.Home.Snapshot.Status, as: SnapshotStatus
  alias FermixCore.Management.Accessories
  alias FermixCore.Management.AlwaysOn
  alias FermixCore.Management.AlwaysOn.Input, as: AlwaysOnInput
  alias FermixCore.Management.Computer, as: ComputerJournal
  alias FermixCore.Management.ComputerLink
  alias FermixCore.Management.ComputerSettings
  alias FermixCore.Management.ComputerUse
  alias FermixCore.Management.Copy
  alias FermixCore.Management.Cues, as: ManagementCues
  alias FermixCore.Management.Cues.MandateRow, as: CueMandateRow
  alias FermixCore.Management.Cues.SourceForm, as: CueSourceForm
  alias FermixCore.Management.Cues.SourceRow, as: CueSourceRow
  alias FermixCore.Management.Cues.WatcherRow, as: CueWatcherRow
  alias FermixCore.Management.Detect
  alias FermixCore.Management.Doctor.Remediation
  alias FermixCore.Management.Home, as: ManagementHome
  alias FermixCore.Management.HomeMove, as: ManagementHomeMove
  alias FermixCore.Management.HomeSummary
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.McpServers.Row, as: McpRow
  alias FermixCore.Management.Mobile
  alias FermixCore.Management.PhoneCalls
  alias FermixCore.Management.Placement
  alias FermixCore.Management.Plugins
  alias FermixCore.Management.Plugins.Row, as: PluginRow
  alias FermixCore.Management.Protocol
  alias FermixCore.Management.Router
  alias FermixCore.Management.Settings
  alias FermixCore.Management.Settings.CodingMachine
  alias FermixCore.Management.Settings.PhoneCalls, as: PhoneCallsSection
  alias FermixCore.Management.Settings.TerminalRequests
  alias FermixCore.Management.Settings.ThisComputer
  alias FermixCore.Management.Settings.Traces
  alias FermixCore.PhoneCalls.Report, as: PhoneCallReport
  alias FermixCore.Providers.DecisionModel
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Readiness
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretWriter
  alias FermixTestSupport.TestSourceScan

  # What the two renderers really answer for a reason the plugin installer
  # produces: a tuple, a map, and the operator's own home directory.
  @internal_term Redaction.format({:tree_missing, %{root: "/Users/example/.fermix/plugins"}})
  @placeholder "Value"

  # A backticked span is a literal the operator types, which is the one place a
  # path belongs; the rest of the sentence is prose and may carry none.
  @backticked ~r/`[^`]*`/
  @term_shapes [map: ~r/%\{/, tuple: ~r/\{:/, absolute_path: ~r{(?<![\w~])/[A-Za-z0-9._-]+/}]
  # A `fermix` verb, quoted or bare: what the CLI's user types, never what an
  # app or the setup page asks of its owner.
  @fermix_command ~r/\bfermix\s+[a-z]/
  @recovery_refusals [
    :passphrase_too_short,
    :passphrase_not_text,
    :wrong_passphrase,
    :key_unreadable,
    {:not_saved, :eacces}
  ]

  describe "the rules themselves" do
    # A rule the module publishes and nothing here provokes is a rule nobody has
    # ever seen fire, so the offenders are asserted against `rules/0` rather
    # than listed loosely beside it.
    test "each rule names its own offender" do
      offenders = [
        {:em_dash, "A sentence — with a dash."},
        {:exclamation, "Welcome!"},
        {:mix_task, "Run mix fermix.setup now."},
        {:version_number, "Needs Fermix 0.9.0."},
        {:wire_token, "Set bot_token here."},
        {:sentence_case, "Set the Token here."}
      ]

      assert Enum.map(offenders, &elem(&1, 0)) == Copy.rules()

      for {rule, text} <- offenders do
        assert rule in Enum.map(Copy.violations(text, :prose), &elem(&1, 0)),
               "#{rule} did not fire on #{inspect(text)}"
      end
    end

    test "a backticked literal is what the operator types, not prose" do
      assert Copy.violations("Set `bot_token` in the settings file.", :prose) == []
      assert Copy.violations("Run `fermix setup`.", :prose) == []
    end

    test "a name is held to the four rules that apply to a name" do
      assert Copy.violations("GPT-5.6 Sol (default, latest)", :name) == []
      assert Copy.violations("New York", :name) == []
      assert {:em_dash, "—"} in Copy.violations("Grok — fast", :name)
    end

    test "an initialism and a proper noun are not capitalisation defects" do
      assert Copy.violations("Your Telegram user ID is needed.", :prose) == []

      assert Copy.violations("Runs as Fermix Computer Use, a separate signed helper.", :prose) ==
               []
    end

    # The four sentences this slice rewrote, kept as the proof the gate is not
    # vacuous: each one shipped, each one is what the rule exists to catch.
    test "the sentences this gate was written for are still caught" do
      assert [{:mix_task, _} | _] =
               Copy.violations(
                 "Run mix fermix.setup to provide your name, timezone, and communication style.",
                 :prose
               )

      assert {:em_dash, "—"} in Copy.violations(
               ~s(Invalid auth_mode "x" — set it to "api_key" or "oauth".),
               :prose
             )

      assert {:wire_token, "bot_token"} in Copy.violations(
               "Set the Telegram bot token: run `fermix setup` or set bot_token in config.toml.",
               :prose
             )

      assert {:wire_token, "base_url"} in Copy.violations(
               "Set [fermix_core.providers.ollama] base_url.",
               :prose
             )
    end

    test "an interpolated name is data the call site declares" do
      sentence = "Your prompt reaches Acme."

      assert {:sentence_case, "Acme"} in Copy.violations(sentence, :prose)
      assert Copy.violations(sentence, :prose, ["Acme"]) == []
    end

    # A variable name an operator allowed is data under every rule, not only
    # the capitalisation one: the label of its row IS the name, and a name is
    # `UPPER_SNAKE` by convention. Undeclared, it is still a wire token.
    test "a declared name is exempt from the wire-token rule too" do
      assert {:wire_token, "ALPACA_API_KEY"} in Copy.violations("ALPACA_API_KEY", :prose)
      assert Copy.violations("ALPACA_API_KEY", :prose, ["ALPACA_API_KEY"]) == []
      assert Copy.violations("Set ALPACA_API_KEY.", :prose, ["OTHER_KEY"]) != []
    end
  end

  describe "the copy the management wire publishes" do
    test "every published error sentence obeys the rules" do
      for {code, message} <- Protocol.error_messages() do
        assert_clean(message, :prose, [], "error #{code}")
      end
    end

    test "every section title obeys the rules" do
      for section <- Settings.sections() do
        assert_clean(section.title, :prose, [], "section title #{section.id}")
      end
    end

    test "every row label, footer, info, unit and option obeys the rules" do
      for section <- Settings.sections(), row <- rows(section.id) do
        where = "#{section.id}.#{row["key"]}"

        assert_clean(row["label"], :prose, row_names(row), "row label #{where}")
        assert_clean(row["footer"], :prose, [], "row footer #{where}")
        assert_clean(row["info"], :prose, [], "row info #{where}")
        assert_clean(row["unit"], :name, [], "row unit #{where}")

        for option <- row["options"] do
          assert_clean(option["label"], :name, [], "option label #{where}")
          assert_clean(option["hint"], :prose, [], "option hint #{where}")
        end
      end
    end

    # The live snapshot of an async case allows whatever the suite configured,
    # which is usually nothing, so the sandbox name rows are walked here from a
    # snapshot that carries every shape M45 §4.4 publishes.
    test "every sandbox name row obeys the rules, with the name declared as data" do
      rows = sandbox_name_rows()

      assert length(rows) == 6

      for row <- rows do
        where = "sandbox.#{row["key"]}"

        assert_clean(row["label"], :prose, row_names(row), "row label #{where}")
        assert_clean(row["footer"], :prose, [], "row footer #{where}")
        assert_clean(row["info"], :prose, [], "row info #{where}")
        assert internal_terms(row["footer"] || "") == []
      end
    end

    # The suite's snapshot runs the default engine, so the rows only the Live
    # engine publishes (its backend and whether calls join the chat) are walked
    # here from a Live snapshot.
    test "every row only the Live voice engine publishes obeys the rules" do
      realtime = [enabled: true, engine: "openai_live", model: "gpt-live-1"]

      snapshot =
        Map.update(ConfigStore.current_snapshot(), :fermix_core, [realtime: realtime], fn core ->
          Keyword.put(core, :realtime, realtime)
        end)

      {:ok, view} = Settings.get("realtime", snapshot: snapshot)
      keys = Enum.map(view["rows"], & &1["key"])

      assert "realtime_backend" in keys and "realtime_conversation" in keys
      assert "realtime_camera_share" in keys and "realtime_screen_share" in keys

      for row <- view["rows"] do
        where = "realtime.#{row["key"]}"

        assert_clean(row["label"], :prose, [], "row label #{where}")
        assert_clean(row["footer"], :prose, [], "row footer #{where}")

        for option <- row["options"] do
          assert_clean(option["label"], :name, [], "option label #{where}")
        end
      end
    end

    # Grok publishes the task-engine rows under its own words and the SpaceXAI
    # key row in place of OpenAI's (M70 §06), so they are walked from a Grok
    # snapshot too.
    test "every row only the Grok voice engine publishes obeys the rules" do
      realtime = [enabled: true, engine: "xai_realtime", model: "grok-voice-3.0"]

      snapshot =
        Map.update(ConfigStore.current_snapshot(), :fermix_core, [realtime: realtime], fn core ->
          Keyword.put(core, :realtime, realtime)
        end)

      {:ok, view} = Settings.get("realtime", snapshot: snapshot)
      keys = Enum.map(view["rows"], & &1["key"])

      assert "realtime_backend" in keys and "xai_api_key" in keys
      assert "realtime_camera_share" in keys and "realtime_screen_share" in keys

      for row <- view["rows"] do
        where = "realtime.#{row["key"]}"

        assert_clean(row["label"], :prose, [], "row label #{where}")
        assert_clean(row["footer"], :prose, [], "row footer #{where}")

        for option <- row["options"] do
          assert_clean(option["label"], :name, [], "option label #{where}")
        end
      end
    end

    # The planner model row's offered entries, and a saved one that cannot run,
    # are walked with every candidate offered: ready, its provider not set up,
    # dropped by a release, and an ID this engine does not know. A provider's name in a hint is
    # interpolated, so it is declared.
    test "every planner model row state obeys the rules" do
      names = Enum.map(Descriptor.all(), & &1.label)

      for saved <- ["", "mistral_5_flash", "vercel_qwen_4_35b", "retired_entry_9"],
          offered <- [PlannerModels.candidates(), []] do
        snapshot = %{
          fermix_core: [
            computer_use: [window_planner: saved],
            providers: [
              anthropic: [api_key: "sk-ant-test"],
              openai: [api_key: "sk-test"],
              openrouter: [api_key: "sk-or-test"],
              vercel: [api_key: "vck-test"]
            ]
          ]
        }

        {:ok, view} = Settings.get("computer_use", snapshot: snapshot, planner_offered: offered)
        row = Enum.find(view["rows"], &(&1["key"] == "computer_use_window_planner"))
        where = "computer_use.#{row["key"]} (#{saved})"

        assert_clean(row["label"], :prose, [], "row label #{where}")
        assert_clean(row["footer"], :prose, [], "row footer #{where}")

        for option <- row["options"] do
          assert_clean(option["label"], :name, [], "option label #{where}")
          assert_clean(option["hint"], :prose, names, "option hint #{where}")
        end
      end
    end

    # A Grok phone-call section publishes Grok's voices and the SpaceXAI key
    # row in place of OpenAI's (M108 §09), so it is walked from a Grok
    # snapshot too.
    test "every row only a Grok phone-call section publishes obeys the rules" do
      phone_calls = [engine: "xai_realtime"]

      snapshot =
        Map.update(
          ConfigStore.current_snapshot(),
          :fermix_core,
          [phone_calls: phone_calls],
          fn core ->
            Keyword.put(core, :phone_calls, phone_calls)
          end
        )

      {:ok, view} = Settings.get("phone_calls", snapshot: snapshot)
      keys = Enum.map(view["rows"], & &1["key"])

      assert "xai_api_key" in keys
      refute "openai_api_key" in keys

      for row <- view["rows"] do
        where = "phone_calls.#{row["key"]}"

        assert_clean(row["label"], :prose, [], "row label #{where}")
        assert_clean(row["footer"], :prose, [], "row footer #{where}")

        for option <- row["options"] do
          assert_clean(option["label"], :name, [], "option label #{where}")
        end
      end
    end

    test "every remediation title and body obeys the rules" do
      for key <- Remediation.keys() do
        [id, status] = String.split(key, ".")
        entry = Remediation.fetch(id, status)

        assert_clean(entry["title"], :prose, [], "remediation title #{key}")
        assert_clean(entry["body"], :prose, [], "remediation body #{key}")
      end
    end

    test "every restart reason obeys the rules" do
      for {section, sentence} <- RestartState.boot_bound_sections() do
        assert_clean(sentence, :prose, [], "restart reason #{section}")
      end

      assert_clean(
        RestartState.waiting_transports_sentence(),
        :prose,
        [],
        "restart reason waiting"
      )
    end

    test "every readiness action obeys the rules" do
      for {detail_key, action} <- Readiness.published_actions() do
        assert_clean(action, :prose, [], "readiness action #{detail_key}")
      end
    end

    # A pairing refusal is only produced by the failure it names, so the adapter
    # publishes the whole set rather than leaving it to a live call to reach.
    test "every phone pairing sentence obeys the rules" do
      for sentence <- Mobile.sentences() do
        assert_clean(sentence, :prose, [], "mobile sentence")
        assert internal_terms(sentence) == []
      end
    end

    # M91 E3: the StackChan screens draw these as they are, in both doors.
    test "every accessory sentence obeys the rules" do
      for sentence <- Accessories.sentences() do
        assert_clean(sentence, :prose, [], "accessories sentence")
        assert internal_terms(sentence) == []
      end
    end

    # M94 §12: what Phone calls says, composed ones and the readiness reasons
    # its summary carries included, and what its write refuses with.
    test "every phone call sentence obeys the rules" do
      sentences = PhoneCalls.sentences() ++ PhoneCallsSection.refusal_sentences()

      assert length(sentences) > 40

      for sentence <- sentences do
        assert_clean(sentence, :prose, [], "phone calls sentence")
        assert internal_terms(sentence) == []
        refute_command(sentence, "phone calls sentence")
      end
    end

    # The reader rule (M94 §12): a call's own sentences (`PhoneCalls.Report`:
    # its report, its call view, a stop and its refusal) are relayed by a
    # model and shown in the apps alike, so they never address their reader;
    # only the family's own sentences for the owner in a settings surface say
    # "you".
    test "a call's own sentences address no reader" do
      sentences = PhoneCallReport.sentences()
      assert length(sentences) > 60

      for sentence <- sentences do
        refute sentence =~ ~r/\b(you|your|yours)\b/i, sentence
        assert_clean(sentence, :prose, [], "phone call report sentence")
      end
    end

    # The owner's decision (StackChan is not part of Always On): why StackChan
    # is off on this engine is said in the owner's words, never the engine's
    # for a role, and This Mac's refusal of its StackChan says the same.
    test "why StackChan is off here is said in the owner's words" do
      for place <- [:device, :candidate, :not_mac] do
        sentence = Accessories.not_here_sentence(place)
        assert sentence in Accessories.sentences()
        assert_owner_words(sentence, :prose, [], "accessories off here, #{place}")
      end

      for sentence <- Accessories.sentences() do
        refute sentence =~ ~r/\b(?:primary|candidate)\b/i, "accessories: #{inspect(sentence)}"
      end
    end

    test "every plugin verb obeys the rules" do
      for verb <- PluginRow.verbs(), do: assert_clean(verb, :name, [], "plugin verb")
    end

    test "every plugin row sentence obeys the rules" do
      for row <- plugin_rows() do
        where = row["name"]
        names = [row["title"], row["account_label"]] |> Enum.reject(&is_nil/1)

        assert_clean(row["status_sentence"], :prose, names, "plugin status #{where}")
        assert_clean(row["consent_sentence"], :prose, names, "plugin consent #{where}")
        assert_clean(row["remote_disclosure"], :prose, names, "plugin disclosure #{where}")

        for setting <- row["settings"] do
          assert_clean(setting["label"], :prose, names, "plugin setting #{where}")
        end
      end
    end

    # An MCP server row names what the owner typed and what its program said:
    # a command, a host, a folder, a variable, a stderr line. Those are data the
    # row reflects, declared at the call site; the words around them are copy.
    test "every MCP server row sentence obeys the rules, with what it names declared" do
      rows = mcp_rows()

      assert length(rows) >= 20

      for {row, names} <- rows do
        where = "mcp row #{row["name"]} #{row["status"]}"

        assert_clean(row["status_sentence"], :prose, names, "#{where} status")
        assert_clean(row["consent_sentence"], :prose, names, "#{where} consent")
        assert_clean(row["last_error"], :prose, names, "#{where} last error")
      end
    end

    test "every plugin status has a sentence, and it obeys the rules" do
      for status <- PluginRow.statuses() do
        assert_clean(PluginRow.check_sentence(status), :prose, [], "check sentence #{status}")
      end
    end

    # A wrong-region row names the account's own region, and a region label is a
    # proper noun the daemon interpolates rather than writes: it is declared as
    # data at the call site, exactly like a plugin's display name, rather than
    # widening the hand-listed set with words no fixed sentence uses.
    test "every region label a row can name obeys the rules as the data it is" do
      labels =
        Enum.flat_map(OAuthProviders.providers(), fn id ->
          Enum.map(OAuthProviders.regions(id), & &1.label)
        end)

      assert labels != []

      for label <- labels do
        assert_clean(label, :name, [], "region label #{label}")

        sentence =
          "The account belongs to the #{label} region. " <>
            "Choose it for the sign-in client and sign in again."

        assert_clean(sentence, :prose, [label], "region sentence #{label}")
        assert internal_terms(sentence) == []
      end
    end

    # The refused-client sentences are written once in `Auth.ClientRejection`
    # and rendered verbatim by the app, the browser door and the CLI. The case
    # set is every plugin provider and every refusal code it declares, read
    # from the provider registry rather than listed here.
    test "every refused sign-in client sentence obeys the rules" do
      refusals =
        Enum.flat_map(OAuthProviders.providers(), fn id ->
          {:ok, provider} = OAuthProviders.definition(id, client_config(id))
          Enum.map(provider.client_rejection_errors, &refusal(provider, &1))
        end)

      assert length(refusals) >= length(OAuthProviders.providers())

      for detail <- refusals do
        names = [detail.provider_name]
        where = "#{detail.provider} #{detail.error}"

        assert_clean(ClientRejection.sentence(detail), :prose, names, "refusal #{where}")
        assert_clean(ClientRejection.grant_sentence(detail.provider), :prose, names, where)
        assert internal_terms(ClientRejection.sentence(detail)) == []
      end
    end
  end

  # A Claude Code import that failed answers the Mac app's `auth_import` job
  # with one of these as its `failure.sentence`, verbatim. They are written in
  # `Auth.AnthropicLogin`, outside the management tree the sweep below reads.
  describe "the Claude Code import's failure sentences" do
    test "every one obeys the rules" do
      failures = AnthropicLogin.worded_failures()
      assert failures != []

      for failure <- failures do
        sentence = AnthropicLogin.failure_sentence(failure)
        assert_clean(sentence, :prose, [], "import failure #{inspect(failure)}")
        assert internal_terms(sentence) == []
      end
    end
  end

  # The Linux rows of `computer_use.permissions.get` are the doctor's own, and
  # the Linux app's Computer pane renders them verbatim. The case set reaches
  # every branch of every producer through the management answer; what the
  # helper or the package database supplies (the bus's free-text detail, a
  # toolkit's name and note, the portal and bridge versions, a display server
  # word this build does not know) is declared as data. The bus's cause is a
  # closed word the row backticks, so the wire-token rule reads it.
  describe "the Linux computer-use rows" do
    # Every fault in one answer, by the row it is in: one sentence is reached by
    # many cases, and the first failure alone hides the rest.
    test "every row name and detail obeys the rules, with what the helper said declared" do
      cases = linux_computer_use_cases()

      assert length(cases) > 60

      broken =
        for {probe, names} <- cases,
            row <- linux_computer_use_rows(probe),
            fault <-
              Copy.violations(row["name"], :name, names) ++
                Copy.violations(row["detail"], :prose, names) ++
                internal_terms(row["detail"]),
            uniq: true,
            do: {row["name"], fault}

      assert broken == [], "the Linux computer-use rows break the copy rules: #{inspect(broken)}"
    end

    # Each fact's producer answers more than one sentence, so a case set that
    # stopped reaching a branch would pass on the ones left. These are the
    # distinct sentences the set must reach, counted per row.
    test "the case set reaches every sentence each producer writes" do
      reached =
        linux_computer_use_cases()
        |> Enum.flat_map(fn {probe, _names} -> linux_computer_use_rows(probe) end)
        |> Enum.group_by(& &1["name"], & &1["detail"])
        |> Map.new(fn {name, details} -> {name, details |> Enum.uniq() |> length()} end)

      floors = %{
        "display server" => 9,
        "accessibility bus" => 15,
        "atk bridge" => 6,
        "pixel route" => 15,
        "x11 pixels" => 5,
        "desktop portal" => 11,
        "portal screenshot" => 6
      }

      for {name, floor} <- floors, do: assert(Map.get(reached, name, 0) >= floor, name)

      assert Map.has_key?(reached, "toolkit qt") and Map.has_key?(reached, "toolkit chromium")
    end
  end

  # A refusal sentence is only produced by the failure it names, so no live call
  # can enumerate the set. The modules that write them can: every complete
  # sentence literal in the management tree is copy a client renders, and
  # reading them out of the source cannot go stale the way a list beside it
  # would. Docs are skipped; an interpolated fragment is not a whole sentence
  # and does not reach this set.
  # The cue surface (M60 app surface §3): every sentence a row, the form, a gap
  # or a refusal answers, walked out of the producers with what each one names
  # (a source's ref, a host, a tool) declared as data.
  describe "the cue copy" do
    test "every source row sentence and label obeys the rules" do
      rows = cue_source_rows()

      assert length(rows) >= 30

      for {row, names} <- rows do
        where = "cue source #{row["ref"]} #{row["state"]}"

        assert_clean(row["status_sentence"], :prose, names, "#{where} status")
        assert_clean(row["label"], :name, names, "#{where} label")

        for secret <- row["secrets"],
            do: assert_clean(secret["label"], :name, [], "#{where} secret")
      end
    end

    test "every watcher and mandate row sentence obeys the rules" do
      # The tools a held follow-up names are data, like a plugin's name.
      tools = ~w(github_create_issue linear_create deploy_check)

      for row <- cue_watcher_rows() do
        assert_clean(row["status_sentence"], :prose, [], "cue watcher #{row["state"]}")

        if follow_up = row["follow_up"] do
          where = "cue follow-up #{follow_up["state"]}"
          assert_clean(follow_up["status_sentence"], :prose, ["GitHub", "Linear" | tools], where)
        end
      end

      assert length(follow_up_held_sentences()) >= 15

      for row <- cue_mandate_rows() do
        where = "cue mandate #{row["status_sentence"]}"
        assert_clean(row["status_sentence"], :prose, [row["job"]["id"]], where)
        assert_clean(row["consent_sentence"], :prose, [], where)
        assert_clean(row["approval"]["detail"], :prose, [], where)
      end
    end

    test "every form the daemon offers obeys the rules" do
      forms =
        for {kind, preset, verify} <- [
              {nil, nil, nil},
              {"stream", nil, nil},
              {"local_push", nil, nil},
              {"webhook", nil, "hmac"},
              {"webhook", nil, "shared_secret"},
              {"webhook", nil, "standard_webhooks"},
              {nil, "github", nil},
              {nil, "rss", nil},
              {nil, "x_accounts", nil}
            ] do
          {:ok, form} = CueSourceForm.form(kind, preset, verify, x_sign_in: fn -> :ready end)
          form
        end

      for form <- forms do
        assert_clean(form["consent_sentence"], :prose, [], "cue form consent")
        Enum.each(form["notes"], &assert_clean(&1, :prose, [], "cue form note"))

        for kind <- form["kinds"] do
          assert_clean(kind["label"], :name, [], "cue kind label")
          assert_clean(kind["sentence"], :prose, [], "cue kind sentence")
        end

        Enum.each(form["presets"], &assert_clean(&1["label"], :name, [], "cue preset label"))

        for choice <- form["choices"] do
          assert_clean(choice["label"], :name, [], "cue choice label")
          assert_clean(choice["sentence"], :prose, [], "cue choice sentence")
        end

        for row <- form["rows"] do
          assert_clean(row["label"], :name, [], "cue form row #{row["key"]}")
          # A cue row explains itself behind an info control, never in a footer.
          assert row["footer"] == nil, "cue form footer #{row["key"]}"
          assert_clean(row["info"], :prose, [], "cue form info #{row["key"]}")
          Enum.each(row["options"], &assert_clean(&1["label"], :name, [], "cue form option"))
        end

        # Two rows of one form never share a name, so a value is not typed in
        # the row that only reads like its own.
        labels = Enum.map(form["rows"], & &1["label"])
        assert labels == Enum.uniq(labels), "cue form labels repeat: #{inspect(labels)}"
      end

      for sign_in <- [fn -> :ready end, fn -> {:error, :no_token} end] do
        %{"sentence" => sentence} = CueSourceForm.requirement("x_accounts", x_sign_in: sign_in)
        assert_clean(sentence, :prose, [], "cue requirement")
      end
    end

    test "every gap and refused-request sentence obeys the rules" do
      for reason <- ~w(disconnect inbox_full rate_limited budget expired stale identity_conflict
                       watcher_removed read_limit page_limit backfill_limit),
          count <- [1, 12] do
        assert_clean(ManagementCues.gap_sentence(count, reason), :prose, [], "gap #{reason}")
      end

      for reason <- ~w(unauthorized rate_limited busy too_large malformed unsupported_media_type
                       timeout unavailable invalid stale over_budget elsewhere) do
        assert_clean(
          ManagementCues.rejected_sentence(3, reason),
          :prose,
          [],
          "rejected #{reason}"
        )
      end
    end

    # Lane E2's sentences, which reach the app through the proposal methods and
    # the approve-mode load check: written in core, rendered verbatim here.
    test "every proposal and reach sentence obeys the rules" do
      sentences = [
        Mandates.approve_inbox_sentence(),
        "Fermix has no proposal with that id; nothing ran.",
        "Fermix recorded your answer but could not read the proposal back.",
        "Not run: Fermix could not finish checking it.",
        ManagementCues.memory_off_sentence(),
        ManagementCues.owner_only_sentence()
      ]

      for sentence <- sentences, do: assert_clean(sentence, :prose, [], "cue sentence")

      for row <- cue_proposal_rows() do
        record = ProposalView.record(row)
        assert_clean(record.status_sentence, :prose, [row.tool], "proposal #{row.state}")
      end
    end

    # M60_WATCHER_CODING_RUNS.md §6.2: a watcher's follow-up card reaches the
    # Mac's chat as a card, its summary and status sentence drawn verbatim,
    # after Run and after an Always allow that allowed or found a change.
    test "every follow-up card sentence obeys the rules" do
      names = ["codex-limits", "Codex review"]

      for state <- ~w(waiting starting started skipped expired refused),
          always_allow <- [nil, "allowed", "changed"] do
        card = state |> follow_up_card() |> Map.put(:always_allow, always_allow)
        card = ProposalView.follow_up_card(card, [])
        assert_clean(card.summary, :prose, names, "follow-up summary")
        assert_clean(card.status_sentence, :prose, names, "follow-up #{state}")
      end
    end
  end

  # The snapshot sentences `home.status` and `home.snapshots.*` publish are
  # written in `Home.Snapshot`, outside the management tree the sweep below
  # reads, so each producer is walked here with every state it can answer.
  describe "the snapshot copy" do
    test "every status sentence obeys the rules" do
      recipient = SnapshotRecipient.encode(SnapshotRecipient.generate())
      on = [recipient: recipient, s3_bucket: "invented-bucket"]

      verified = %{
        at: ~U[2026-10-27 09:30:00Z],
        result: :verified,
        name: "n",
        epoch: 4,
        size: 1,
        sha256: "s",
        location: "s3://invented-bucket/n",
        error: nil
      }

      failed = %{
        verified
        | result: :failed,
          error: SnapshotS3.sentence({:unreachable, "timeout"})
      }

      stored = SnapshotStatus.record(SnapshotStatus.empty(), "s3", verified)

      for {status, config, running} <- [
            {SnapshotStatus.empty(), [], false},
            {SnapshotStatus.empty(), [recipient: recipient], false},
            {SnapshotStatus.empty(), on, false},
            {%{SnapshotStatus.empty() | next_run_at: ~U[2026-10-27 09:35:00Z]}, on, false},
            {stored, on, false},
            {SnapshotStatus.record(stored, "s3", failed), on, false},
            {stored, on, true}
          ] do
        view =
          SnapshotStatus.view(status, %{
            config: config,
            targets: [SnapshotS3],
            running: running,
            profile: "general"
          })

        assert_clean(view["sentence"], :prose, [], "snapshot status")
        refute_command(view["sentence"], "snapshot status")
      end

      # A primary that is no Always On server's has no target (D18).
      off_server =
        SnapshotStatus.view(SnapshotStatus.empty(), %{
          config: on,
          targets: [],
          running: false,
          profile: "general"
        })

      assert_clean(off_server["sentence"], :prose, [], "snapshot status off a server")
      refute_command(off_server["sentence"], "snapshot status off a server")

      for reason <- [:macos, :no_desktop, {:device_list, :eacces}] do
        assert_clean(ServerPrimary.sentence(reason), :prose, [], "server primary")
        refute_command(ServerPrimary.sentence(reason), "server primary")
      end
    end

    test "every target and capture failure sentence obeys the rules" do
      target_reasons = [
        {:too_large, 6_000_000_000, 5_368_709_120},
        {:refused, 403, "AccessDenied", "Access Denied"},
        {:unreachable, "connection refused"},
        {:checksum_mismatch, "x"},
        {:keys_missing, :snapshot_s3_access_key_id},
        {:secret_unreadable, :snapshot_s3_secret_access_key, :missing_secret},
        # E1: the instance role's session and the bucket's owner.
        {:not_the_owners_bucket, "invented-bucket", "111122223333", 403, "Access Denied"},
        {:session_missing, nil},
        {:session_missing,
         "AWS STS refused the snapshot session (HTTP 403 AccessDenied: Access Denied)."},
        {:session_unreadable, :eacces},
        :session_malformed,
        {:session_expired, ~U[2026-10-27 09:30:30Z], nil}
      ]

      capture_reasons = [
        {:home_moved, %{to: "invented host"}},
        :epoch_absent,
        {:changed_during_capture, "journals/today.md"},
        {:vacuum, "database is locked"},
        {:too_many_files, 100_001, 100_000},
        {:insufficient_space, 21_474_836_480, 1_073_741_824},
        {:free_space_unknown, :df_unavailable}
      ]

      # S3's own code and message are its words, declared as data.
      vendor = ["AccessDenied", "Access Denied"]

      for reason <- target_reasons,
          do: assert_clean(SnapshotS3.sentence(reason), :prose, vendor, "S3 failure")

      for reason <- capture_reasons do
        assert_clean(SnapshotRun.capture_sentence(reason), :prose, [], "capture failure")
        refute_command(SnapshotRun.capture_sentence(reason), "capture failure")
      end
    end
  end

  # The move sentences `home.status` and `home.move.start` publish are written
  # in `Home.Move`, outside the management tree the sweep below reads, so each
  # phase and each refusal that reaches the wire is walked here.
  describe "the move copy" do
    test "every phase sentence and every move refusal obeys the rules" do
      for phase <- HomeMove.phases() do
        assert_clean(HomeMove.sentence(phase, "north-box"), :prose, [], "move #{phase}")
      end

      refusals = [
        {:not_primary, :device},
        {:not_primary, :candidate},
        {:move_pending, "streaming"},
        :epoch_absent,
        {:unknown_candidate, "cand-5e2a9c1f7b3d4086"},
        {:not_ready, ["This home is about 4 GiB; the move needs about 9 GiB free."]}
      ]

      for reason <- refusals,
          do: assert_clean(HomeMove.error_sentence(reason), :prose, [], "move refusal")

      for reason <- @recovery_refusals,
          do: assert_clean(Recovery.error_sentence(reason), :prose, [], "recovery refusal")
    end

    # The readiness report's every item, in each status it can take: an
    # unreadable keychain value, an older server, a full disk, a home over
    # one S3 upload, plugins built for this Mac, and the warnings always said.
    test "every readiness sentence obeys the rules" do
      home = FermixTestSupport.SafeRm.make_tmp_dir!("copy_readiness")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)
      profile = "copy-#{System.unique_integer([:positive])}"

      File.write!(Path.join(home, "config.toml"), """
      [fermix_core]
      profile = "#{profile}"

      [fermix_core.providers.anthropic]
      api_key = "@keyring"
      """)

      File.mkdir_p!(Path.join(home, "plugins"))
      File.write!(Path.join(home, "plugins/installed.json"), ~s({"invented-notes": {}}))

      candidate = %{
        name: "north-box",
        os: "linux",
        arch: "aarch64",
        version: "0.9.0",
        snapshots: %{"s3_bucket" => "invented-bucket", "s3_region" => "eu-central-1"},
        returning: nil
      }

      # M97 §9.5: the meeting the notetaker is in blocks, by its title, its
      # platform, or neither.
      meetings = [
        {:ok, %{id: "mtg_00000000001", platform: "zoom", title: "Quarter planning"}},
        {:ok, %{id: "mtg_00000000001", platform: "meet", title: nil}}
      ]

      for {free, version, bytes, restarts?, meeting} <- [
            {1_000, "0.16.0", 6_442_450_944, false, Enum.at(meetings, 0)},
            {1_099_511_627_776, "0.9.0", 10, true, Enum.at(meetings, 1)}
          ] do
        report =
          MoveReadiness.report(home, candidate,
            free_bytes: fn _dir -> {:ok, free} end,
            version: version,
            host: "macos-aarch64",
            home_bytes: bytes,
            restarts_itself: restarts?,
            meeting_holder: fn -> meeting end
          )

        # The summary shows a block as its sentence and each warning in
        # Details, so each item is a summary word too.
        for item <- report.items do
          assert_clean(item.sentence, :prose, ["invented-notes", "Quarter planning"], item.id)
          assert Copy.summary_violations(item.sentence) == [], "#{item.id}: #{item.sentence}"
          refute_command(item.sentence, item.id)
        end
      end

      # A home the walk refuses blocks the review in the walk's own words.
      for reason <- [
            {:unsupported_link, "workspace/notes", "/etc"},
            {:unsupported_entry, "workspace/pipe", :other},
            {:unsupported_entry, "workspace/disk", :device},
            {:unsupported_name, <<"workspace/", 0xFF>>},
            {:too_deep, "workspace/deep"},
            {:too_many_files, 100_001, 100_000},
            {:too_many_bytes, 1_073_741_825, 1_073_741_824},
            {:file, "/home/owner/.fermix/workspace", :eacces}
          ] do
        sentence = Archive.collect_sentence(reason)
        assert_clean(sentence, :prose, [], "walk refusal #{inspect(reason)}")
        assert Copy.summary_violations(sentence) == [], sentence
        refute_command(sentence, "walk refusal")
      end
    end
  end

  # Production Fermix is managed through the apps and the setup page, so a
  # sentence they can show says what to do there, or names the server, and
  # never prescribes a `fermix` command (AGENTS.md, "App-managed production
  # configuration"). The Always On producers are walked whole: the move's
  # phases and refusals, the readiness items, the snapshot sentences, the
  # snapshots section, the owner decisions, and the refusals a server shows
  # while it enrolls.
  describe "the Always On copy an app shows" do
    test "names no fermix command" do
      # Backup settings are an Always On server's alone (ALWAYS_ON_PANE §3.12, D18).
      {:ok, view} = Settings.get("snapshots", server_primary?: true)

      section_rows =
        for row <- view["rows"],
            text <- [row["label"], row["footer"], row["info"]],
            is_binary(text),
            do: {"snapshots.#{row["key"]}", text}

      move =
        Enum.map(HomeMove.phases(), &{"move #{&1}", HomeMove.sentence(&1, "north-box")}) ++
          for reason <- [
                {:move_pending, "streaming"},
                {:unknown_candidate, "cand-5e2a9c1f7b3d4086"},
                {:not_primary, :device},
                :epoch_absent
              ],
              do: {"move refusal", HomeMove.error_sentence(reason)}

      enrolling =
        for reason <- [
              {:code_expired, ~U[2026-10-27 12:30:00Z]},
              {:invalid_code, "a bad checksum"},
              :already_candidate,
              {:same_window, :enrolled},
              {:same_window, :enrolling},
              :moved
            ],
            do: {"candidate refusal", HomeCandidate.error_sentence(reason)}

      owner = [
        {"home owner decision", ManagementHomeMove.owner_only_sentence()},
        {"setup owner decision", setup_owner_sentence()},
        {"computer owner decision", computer_owner_sentence()}
      ]

      recovery =
        for reason <- @recovery_refusals, do: {"recovery", Recovery.error_sentence(reason)}

      service =
        for restarts? <- [true, false],
            item <-
              MoveReadiness.summary_items(
                MoveReadiness.settings(unwritten_home(), unreadable_files: nil),
                false,
                "north-box",
                restarts_itself: restarts?
              ),
            item.id == "service",
            do: {"service", item.sentence}

      # The answer to a move's start whose answer was lost.
      {:error, :unconfirmed, %{"sentence" => unconfirmed}} =
        Placement.unconfirmed("north-box", "home.move.start")

      {:error, :unconfirmed, %{"sentence" => restart_unconfirmed}} =
        Placement.unconfirmed("north-box", "home.restart")

      device = [{"move unconfirmed", unconfirmed}, {"restart unconfirmed", restart_unconfirmed}]

      for {where, text} <-
            section_rows ++
              move ++ enrolling ++ owner ++ device ++ recovery ++ service ++ always_on_steps(),
          do: refute_command(text, where)
    end

    # Always On setup §3.4, §3.5: every sentence `home.act` refuses with of its
    # own, its input's, and the refusal of a server step sent on the socket.
    test "home.act's own refusals obey the rules" do
      for {where, text} <- always_on_steps(),
          do: assert_clean(text, :prose, ["Always On"], where)
    end

    defp always_on_steps do
      {:error, :unavailable, %{"sentence" => rail_only}} =
        Placement.rail_only_refusal("home.move.start")

      inputs =
        for field <- ["input" | AlwaysOnInput.fields()] do
          {:error, {:invalid_params, _field, sentence}} =
            AlwaysOnInput.decode(%{field => 1})

          {"input #{field}", sentence}
        end

      Enum.map(AlwaysOn.sentences(), &{"home.act", &1}) ++
        Enum.map(ServerRestart.sentences(), &{"home.restart", &1}) ++
        [{"rail-only step", rail_only} | inputs]
    end

    # A home with no settings file, which turns nothing on; nothing is written.
    defp unwritten_home,
      do: Path.join(System.tmp_dir!(), "fermix-copy-#{System.unique_integer([:positive])}")

    # The daemon's refusal of a setup session, as the golden its own test
    # holds the daemon to.
    defp setup_owner_sentence, do: golden_owner_sentence("unavailable_setup_owner_decision")

    # The daemon's refusal of this computer's switches (M97 §7.2), likewise.
    defp computer_owner_sentence,
      do: golden_owner_sentence("unavailable_computer_owner_decision")

    defp golden_owner_sentence(name) do
      :fermix_core
      |> Application.app_dir("priv/management/fixtures/errors.jsonl")
      |> File.stream!()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["name"] == name))
      |> get_in(["response", "error", "details", "sentence"])
    end

    # A gate nothing provokes is a gate nobody has seen fire.
    test "catches a command, bare or quoted, and nothing else" do
      assert command?("Run fermix home status to see where it stands.")
      assert command?("Get a new code, then run `fermix home enroll-code` on the primary.")
      refute command?("Fermix restarts as a desktop of fermix-vm.")
      refute command?("Get a new code in Always On on the primary.")
    end
  end

  # The sentence that keeps the owner's decisions the owner's, written in
  # `Management.HomeMove`.
  describe "the Always On owner copy" do
    test "the owner decision obeys the rules" do
      assert_clean(ManagementHomeMove.owner_only_sentence(), :prose, ["Always On"], "owner")
      refute_command(ManagementHomeMove.owner_only_sentence(), "owner")
    end
  end

  # M97: what a computer offers its server (`home.status` `computers`), the
  # block of what it keeps on (the summary's `keeps_on` and `review`), a
  # rename's refusals and the `computer` section. The apps print each as it
  # is, so beside the rules each names no fermix command and none of the
  # engine's own words for the move.
  describe "the computer copy" do
    test "every offer sentence and label obeys the rules" do
      for {where, text} <- offer_copy(), do: assert_owner_words(text, :prose, [], where)

      # `home.status` names every offer a computer reports by its label
      # (`Offers.label/1`).
      for module <- Offers.modules(),
          do: assert_owner_words(module.label(), :name, [], "offer label #{module.id()}")
    end

    # This computer's record of what its server did here (M97 §6.3) names
    # each entry's capability and op in the owner's words, from the
    # capability's own module: every capability a computer can be asked has
    # them, for every op, and each obeys the rules (`Management.Computer`).
    test "every capability and op a computer journals has the owner's words" do
      capabilities = Application.fetch_env!(:fermix_core, :computer_capabilities).capabilities()

      assert map_size(capabilities) >= 6

      for {id, module} <- capabilities do
        Code.ensure_loaded!(module)
        assert function_exported?(module, :label, 0), "the #{id} capability has no label"
        assert_owner_words(module.label(), :name, [], "capability label #{id}")

        for op <- module.ops() do
          label = module.op_label(op)
          assert is_binary(label) and byte_size(label) in 1..64, "#{id} #{op}"
          # Lower case, as an offer's label: a client capitalises it.
          refute label =~ ~r/\A\p{Lu}/u, "#{id} #{op}: #{label}"
          assert_owner_words(label, :name, ["Git", "PDF", "Messages"], "op label #{id} #{op}")
        end
      end
    end

    # A block names the offers it keeps on by their labels, for a Mac and a
    # Linux computer, in every sandbox mode, its warning included.
    test "every block of what a computer keeps on obeys the rules" do
      sentences = Consent.sentences()

      assert length(sentences) > 10
      assert Enum.any?(sentences, &String.starts_with?(&1, "With files and commands on"))

      for text <- sentences, do: assert_owner_words(text, :prose, [], "keep block")
    end

    # M97 §8.2: what switching history on agrees to, with and without a
    # server, from the one function every surface says it with. A provider is
    # named by its label, which stands as data.
    test "every sentence of the history promise obeys the rules" do
      alias FermixCore.ComputerHistory.Promise

      for text <- Promise.sentences(),
          do: assert_owner_words(String.trim(text), :prose, ["Anthropic"], "history promise")
    end

    # M97 §4: what the summarizer row says while this Mac's machine file
    # decides over the summarizer in config.toml.
    test "the summarizer row's footer obeys the rules" do
      footer = FermixCore.ComputerHistory.Config.shadowed_footer()
      assert_clean(footer, :prose, [], "summarizer footer")
      refute_command(footer, "summarizer footer")
    end

    # A rename refusal names the computer or the server as the owner typed it.
    test "every rename refusal and switch refusal obeys the rules" do
      for text <- Computers.sentences(),
          do: assert_owner_words(text, :prose, ["studio Mac", "garden server"], "rename")

      # A command the daemon started is refused the switches in words of their own.
      assert_owner_words(computer_owner_sentence(), :prose, [], "computer owner")

      # This computer's record of what its server did here (M97 §6.3): a
      # management refusal, which points at the log as the others do.
      for text <- ComputerJournal.sentences(),
          do: assert_clean(text, :prose, [], "computer journal")
    end

    # M97 §3.1, §3.3: a computer joining a home, its owner's answer on the
    # server, and a computer leaving, each printed as it is.
    test "every sentence of a computer joining and leaving obeys the rules" do
      names = ["studio Mac", "garden server"]

      golden =
        for name <- ~w(invalid_params_home_enroll_approve_sas unavailable_home_enroll_approve_none
                       unavailable_computer_disconnect_not_told),
            do: golden_owner_sentence(name)

      sentences =
        HomeJoin.sentences("garden server") ++
          HomeLeave.sentences() ++
          ComputerLink.sentences() ++
          [Mobile.only_backups_sentence("studio Mac") | golden]

      assert length(sentences) > 20
      for text <- sentences, do: assert_owner_words(text, :prose, names, "join")
    end

    test "the This computer section obeys the rules, reviewed and waiting" do
      [section] = ThisComputer.sections(computer?: true)
      assert_owner_words(section.title, :prose, [], "section title computer")

      for text <- ThisComputer.sentences(),
          do: assert_owner_words(text, :prose, [], "computer footer")

      for reviewed <- [true, false],
          macos? <- [true, false],
          row <-
            ThisComputer.rows(
              "computer",
              %{fermix_core: [computer: [reviewed: reviewed]]},
              macos?: macos?
            ),
          {field, text} <- [label: row["label"], footer: row["footer"]],
          is_binary(text),
          do: assert_owner_words(text, :prose, [], "computer.#{row["key"]} #{field}")
    end

    # M98 D5: the coding approval's section is named for the machine that
    # answers, so every host's words are held to the rules, whichever this
    # is: a Mac, another computer, and an Always On server (M97 §19.9).
    test "this machine's coding section obeys the rules on a Mac and elsewhere" do
      for {macos?, server?} <- [{true, false}, {false, false}, {false, true}],
          opts = [macos?: macos?, computer?: false, server_primary?: server?],
          section <- CodingMachine.sections(opts),
          row <- CodingMachine.rows(section.id, %{}, opts),
          {field, text} <- [title: section.title, label: row["label"], footer: row["footer"]],
          do: assert_owner_words(text, :prose, [], "harness_machine #{field} #{inspect(opts)}")

      assert length(CodingMachine.sentences()) == 124

      for text <- CodingMachine.sentences(),
          do: assert_owner_words(text, :prose, [], "harness_machine")
    end

    # M61 D10: the one sentence of the coding section that names a `fermix` command,
    # in backticks. It is told on another computer, and only of a home whose settings
    # that command changes: no Mac's.
    test "where a terminal's requests are changed obeys the rules, and gives a Mac no command" do
      for machine <- ["Mac", "computer", "server"] do
        where = TerminalRequests.where_sentence(machine)
        assert_clean(where, :prose, [], "where on a #{machine}")
        assert Copy.internal_words(where) == []
        assert String.contains?(where, "`fermix settings`") == (machine != "Mac")
        refute where in CodingMachine.sentences()
      end
    end

    # The Traces switch says more on an Always On server, where it keeps the
    # text of prompts and replies too, so both footers are held to the rules.
    test "the Traces switch obeys the rules on an Always On server and elsewhere" do
      for server? <- [false, true],
          row <- Traces.rows("traces", %{}, server_primary?: server?),
          {field, text} <- [label: row["label"], footer: row["footer"]],
          do: assert_owner_words(text, :prose, [], "traces #{field} server: #{server?}")
    end

    # M98 D10: what `setup.detect` and `coding_agents.check` say about this
    # machine's coding agents, and the sentence a run that failed to sign in
    # carries, for each agent and each machine word.
    test "the coding agents' sign-in sentences obey the rules" do
      assert length(SignIn.sentences()) == 12

      for text <- Detect.sentences(),
          do: assert_owner_words(text, :prose, [], "coding harnesses sign-in")
    end

    # Each offer's state rests on more than one fact, so a case set that
    # stopped reaching a branch would pass on the sentences left. These are
    # the ones it must reach.
    test "the case set reaches every sentence each offer says" do
      reached = offer_copy() |> Enum.map(&elem(&1, 1)) |> MapSet.new()

      switched =
        for machine <- ["Mac", "computer"],
            say <- [
              &Offers.waiting_sentence/1,
              &Offers.master_off_sentence/1,
              &Offers.switched_off_sentence/1
            ],
            do: say.(machine)

      wanted =
        [Offers.no_system_sentence(), PlacesOffer.needs_mac_app_sentence() | switched] ++
          ComputerUseOffer.sentences()

      assert Enum.reject(wanted, &MapSet.member?(reached, &1)) == []
      assert MapSet.size(reached) >= length(wanted) + 3
    end
  end

  # Every sentence an offer says across invented machines and switches, from
  # the offer modules themselves.
  defp offer_copy do
    for facts <- offer_facts(),
        switches <- offer_switches(),
        offer <- Offers.compute(Offers.modules(), switches, facts),
        is_binary(offer.sentence),
        uniq: true,
        do: {"offer #{offer.id}", offer.sentence}
  end

  # A Mac and a Linux computer as they should be; each on the wrong processor,
  # without the computer use helper, and refusing the screen; a Linux computer
  # whose kernel does not hold commands to the sandbox; and a system Fermix
  # offers nothing on.
  defp offer_facts do
    base = [
      helpers: %{computer_use: true},
      permissions: %{},
      sandbox_mode: :standard,
      recording: true
    ]

    mac = [os: :macos, arch: "arm64", landlock: :not_asked]
    linux = [os: :linux, arch: "x86_64", landlock: :ok]
    no_helper = [helpers: %{computer_use: false}]
    no_screen = [permissions: %{screen: false}]

    for machine <- [mac, linux],
        change <- [[], [arch: "riscv64"], no_helper, no_screen, [recording: false]] do
      ComputerFacts.read(base |> Keyword.merge(machine) |> Keyword.merge(change))
    end ++
      [
        ComputerFacts.read(base ++ [os: :linux, arch: "x86_64", landlock: {:error, "no ABI"}]),
        ComputerFacts.read(base ++ [os: :other, arch: "x86_64", landlock: :not_asked])
      ]
  end

  # Waiting for the review, the master off, every offer off, every offer on.
  defp offer_switches do
    [
      Switches.only(Switches.switches(), reviewed: false),
      Switches.only(Switches.switches(), enabled: false),
      Switches.only([]),
      Switches.only(Switches.switches())
    ]
  end

  defp assert_owner_words(text, kind, names, where) do
    assert_clean(text, kind, names, where)

    assert Copy.summary_violations(text) == [],
           "#{where}: #{inspect(text)} breaks #{inspect(Copy.summary_violations(text))}"

    refute_command(text, where)
  end

  # The words of `home.status.summary` (M75 lean v1 §7): every sentence key
  # Copy holds, for a Mac and for a Linux computer, every action's label, and
  # the refusal that asks a desktop to update. The apps and
  # the setup page print them as they are, so beside the rules they carry
  # none of the engine's own words for the move and no fermix command.
  @restored_day "Saturday, May 3, 2031"
  # When a failed backup was tried, as `FermixCore.Clock` states it.
  @failed_at "Sunday, May 4, 2031 at 10:00 AM UTC"

  describe "the Always On summary copy" do
    test "every sentence, label and step obeys the rules and names nothing internal" do
      for {where, text, kind} <- summary_copy() do
        assert_clean(text, kind, summary_names(), where)

        assert Copy.summary_violations(text) == [],
               "#{where}: #{inspect(text)} breaks #{inspect(Copy.summary_violations(text))}"

        refute_command(text, where)
      end
    end

    # A summary word is plain words an owner reads: a backticked span is a
    # literal to type or a code, which `violations/3` lets stand as one, and
    # an internal word is the engine's own.
    test "the summary's own rule catches a backticked code and an internal word" do
      assert Copy.summary_violations("Your server refused the request (422 `invalid_input`).") ==
               [{:backtick, "`invalid_input`"}]

      assert Copy.summary_violations("A stray ` mark.") == [{:backtick, "`"}]

      assert Copy.summary_violations("Only the primary opens a code.") == [
               {:internal_word, "primary"}
             ]

      assert Copy.summary_violations("Fermix runs on your server.") == []
    end

    # A secret is named by what the settings call it, never by the id
    # `secret.set` takes, which `violations/3` lets a call site declare.
    test "the summary's own rule catches a secret's id" do
      assert Copy.summary_violations("The keychain did not give Fermix anthropic_api_key.") ==
               [{:secret_id, "anthropic_api_key"}]

      assert Copy.summary_violations("Set cue_source:invented-feed:key again.") ==
               [{:secret_id, "cue_source:invented-feed:key"}]

      assert Copy.summary_violations("The keychain did not give Fermix your Anthropic key.") ==
               []
    end

    # Always On setup §3.1: Details are lines the engine finishes, its times
    # absolute in the owner's zone, so no surface formats a time or a size.
    test "each Details line is a label and a value the engine finished" do
      ctx = %{zone: "Europe/Berlin", machine: "Mac"}
      at = ~U[2031-05-04 10:00:00Z]

      assert Copy.summary_line(:s3_bucket, "invented-larch-backups", ctx) ==
               %{"label" => "S3 bucket", "value" => "invented-larch-backups"}

      assert Copy.summary_line(:backup, {"S3", at}, ctx) ==
               %{
                 "label" => "Last backup to S3",
                 "value" => "Sunday, May 4, 2031 at 12:00 PM CEST"
               }

      assert Copy.summary_line(:copies, 3_221_225_472, ctx) ==
               %{"label" => "Backups on this Mac", "value" => "3 GiB"}

      assert Copy.summary_line(:disk, 0.42, ctx) ==
               %{"label" => "Server disk", "value" => "42% used"}

      assert Copy.summary_line(:server, "fermix-general-a3f9", ctx)["label"] == "Server"

      for key <- Copy.summary_line_keys() do
        assert Copy.violations(Copy.summary_line_label(key), :name) == [], inspect(key)
      end
    end

    # Move now's confirm names what the move costs the owner, in the
    # review's own words, one per line, and never a time or a price, so it is
    # stable (the pane's D3).
    test "Move now's confirm asks once, says the way back, and names each warning on its line" do
      warnings = [
        "WhatsApp stops after the move: it needs an address on the internet that WhatsApp " <>
          "can send messages to, and north-box has none.",
        "This computer serves nothing while the move runs."
      ]

      assert Copy.move_confirm(warnings, "Mac") ==
               "Move Fermix to your server now? You can move it back to this Mac any time.\n" <>
                 "WhatsApp stops after the move: it needs an address on the internet that " <>
                 "WhatsApp can send messages to, and north-box has none.\n" <>
                 "This computer serves nothing while the move runs."

      assert Copy.move_confirm([], "computer") ==
               "Move Fermix to your server now? You can move it back to this computer any time."
    end

    # R1: a screen's own words are short. Seen failing on the copy before the
    # pane's draft 3 (`off` 47 words with what stops, `connect` 55, the
    # webhooks sentence 50).
    test "every screen's sentence, note, progress and webhooks say at most the word bound" do
      over =
        for {"summary " <> key, text, :prose} <- summary_copy(),
            String.to_existing_atom(key) not in Copy.unbounded_keys(),
            (words = text |> String.split(~r/\s+/, trim: true) |> length()) > Copy.word_bound(),
            do: {key, words, text}

      assert over == []
      assert Copy.word_bound() == 20
    end

    # §4: the anchors are the contract with the docs page.
    test "each screen's help is the docs page at one of its anchors" do
      for anchor <- Copy.docs_anchors() do
        assert Copy.always_on_docs_url(anchor) == "https://fermix.ai/docs/always-on/#" <> anchor
      end

      assert_raise FunctionClauseError, fn -> Copy.always_on_docs_url("nowhere") end
    end

    test "a flow's steps, its route and the bytes it counted are the engine's words" do
      assert Copy.step_labels(:move, "Mac") ==
               ["Connect your server", "Move now", "Send your home", "Switch over"]

      assert Copy.step_labels(:return, "computer") ==
               ["Get this computer ready", "Move now", "Receive your home", "Put Fermix in place"]

      assert Copy.route_here("Mac") == "This Mac"
      assert Copy.transfer_label(526_385_152, 1_503_238_554, :sent) == "502 MiB of 1.4 GiB sent"
      assert Copy.transfer_label(0, 104_857_600, :received) == "0 MiB of 100 MiB received"

      for label <- Copy.step_labels(:move, "Mac") ++ Copy.step_labels(:return, "Mac") do
        assert Copy.violations(label, :name) == [], label
        assert Copy.summary_violations(label) == [], label
      end
    end

    # The systems the code's sentence names are the ones the server's first
    # boot takes: read from the script it runs, so the two cannot drift. Its
    # architectures and kernel are the docs page's.
    test "the systems the code's sentence names are the ones the first boot takes" do
      script =
        File.read!(Path.join(TestSourceScan.umbrella_root(), "packaging/cloud/first-boot.sh"))

      [_all, systems] = Regex.run(~r/\n\s*("debian [^\n]*)\) ;;/, script)
      [_all, arches] = Regex.run(~r/\n\s*(aarch64 \| x86_64)\) ;;/, script)

      taken =
        ~r/"(\w+) ([\d.]+)"/
        |> Regex.scan(systems)
        |> Enum.map(fn [_all, id, version] -> "#{String.capitalize(id)} #{version}" end)

      assert taken == Copy.own_server_names()
      assert arches == "aarch64 | x86_64"

      said = Copy.summary_sentence(:own_server, %{at: ~U[2031-06-03 13:30:00Z], zone: "Etc/UTC"})

      assert said ==
               "Run this on your Debian 12 or 13, or Ubuntu 24.04 server, then paste the code " <>
                 "when it asks. The code works once, until Tuesday, June 3, 2031 at 1:30 PM UTC."
    end

    test "the own-server command and its Tailscale step are the engine's to word" do
      assert Copy.tailscale_label() == "Also join your tailnet (optional)"

      # The server installs the release this computer runs (design §6).
      assert Copy.own_server_command() ==
               "curl -fsSL https://fermix.ai/install | sudo sh -s -- --always-on --version " <>
                 FermixCore.BuildInfo.product_version()

      refute Copy.own_server_command() =~ "FERMIX_ENROLL_CODE"

      # The optional Tailscale step: the server asks for its auth key at the
      # terminal without echo, so the key is on no command line.
      assert Copy.own_server_tailscale_command() ==
               "curl -fsSL https://fermix.ai/install | sudo sh -s -- --always-on --version " <>
                 FermixCore.BuildInfo.product_version() <> " --tailscale"

      refute Copy.own_server_tailscale_command() =~ "TS_AUTHKEY"
      refute Copy.own_server_tailscale_command() =~ "--ts-authkey"
    end

    # The pane's R4: where it went is the sentence, the try's own words and
    # when it was tried the note.
    test "a failed backup says where it went, and its note the try's own words and when" do
      values = %{
        place: "S3",
        at: ~U[2031-05-04 10:00:00Z],
        zone: "Etc/UTC",
        error: "S3 refused the snapshot",
        machine: "Mac"
      }

      assert Copy.summary_sentence(:backup_failed, values) == "Backing up to S3 failed."

      assert Copy.summary_sentence(:backup_failed_note, values) ==
               "S3 refused the snapshot. Tried #{@failed_at}."

      done = %{values | error: "Your desk did not confirm the snapshot in time."}
      assert Copy.summary_sentence(:backup_failed_note, done) =~ ~r/in time\. Tried /
    end

    test "each Funnel mount is labelled by what it carries" do
      assert Copy.mount_label(:whatsapp) == "WhatsApp"
      assert Copy.mount_label({:cue, "gh-hooks"}) == "Webhook source gh-hooks"
    end

    # M97 §19.5: every change a computer can make to the server's sandbox or
    # coding approval, said on the server and on a computer.
    test "a change from a computer is said in plain words, everywhere it is told" do
      changes =
        Enum.map(~w(strict standard open), &{:sandbox_mode, &1}) ++
          Enum.map(~w(bare assistant extended), &{:sandbox_profile, &1}) ++
          [
            {:sandbox_env_allow, ["LEDGER_TOKEN"]},
            {:sandbox_env_allow, []},
            {:harness_approved, true},
            {:harness_approved, false}
          ]

      for change <- changes, server <- [:this, :yours, "garden-server"] do
        said =
          Copy.summary_sentence(:notice_computer_change, %{
            name: "loft-linux",
            change: change,
            server: server
          })

        assert Copy.violations(said, :prose, ["loft-linux", "garden-server"]) == [], said
        assert Copy.summary_violations(said) == [], said
        assert said =~ "from loft-linux."
      end

      said = fn change ->
        Copy.summary_sentence(:notice_computer_change, %{
          name: "loft-linux",
          change: change,
          server: "garden-server"
        })
      end

      assert said.({:sandbox_profile, "extended"}) ==
               "garden-server's command profile was set to Extended from loft-linux."

      assert said.({:sandbox_env_allow, ["LEDGER_TOKEN"]}) ==
               "garden-server's allowed environment variables were changed from loft-linux."

      assert Copy.summary_label(:restart_server, %{name: "garden-server"}) ==
               "Restart garden-server"
    end

    # M97: what Always On does not do yet, one short sentence each in the
    # owner's words, for a Mac and a Linux computer, with the server named
    # and not.
    test "every entry of what Always On does not do yet is short and in the owner's words" do
      assert Copy.not_yet_ids() ==
               ~w(google_meet coding_signin whatsapp slack stackchan dev_plugins
                  computer_history)a

      for id <- Copy.not_yet_ids(),
          machine <- ["Mac", "computer"],
          to <- [nil, "garden-server"],
          zoom <- [true, false] do
        said = Copy.not_yet(id, %{machine: machine, to: to, zoom: zoom})
        assert_owner_words(said, :prose, ["garden-server"], "not yet #{id}")
        words = said |> String.split(~r/\s+/, trim: true) |> length()
        assert words <= Copy.word_bound(), "not yet #{id}: #{words} words in #{inspect(said)}"
      end
    end

    # Google Meet's entry says what the server joins instead, true of this
    # home: Zoom's meetings only where a Zoom app is set up, else none.
    test "Google Meet's entry says the server joins Zoom's meetings only where Zoom is set up" do
      assert Copy.not_yet(:google_meet, %{zoom: true}) ==
               "Google Meet needs the notetaker signed in on a computer with a screen, so your " <>
                 "server joins only Zoom meetings."

      assert Copy.not_yet(:google_meet, %{zoom: false}) ==
               "Google Meet needs a computer with a screen, so your server joins no meetings " <>
                 "until Zoom is set up."

      assert Copy.not_yet(:google_meet, %{}) == Copy.not_yet(:google_meet, %{zoom: false})
    end

    # Never two wordings of one fact: WhatsApp's entry is the sentence the
    # webhooks' Funnel mounts start with, and the dev plugins' the review's
    # own item.
    test "an entry another sentence already says is said in that sentence's words" do
      assert Copy.summary_sentence(:webhooks, %{carried: [:whatsapp]}) ==
               Copy.not_yet(:whatsapp, %{}) <> " Run each command once, on the server."

      assert Copy.not_yet(:dev_plugins, %{machine: "Mac", to: "north-box"}) ==
               "Dev plugins stay on this Mac: north-box runs none of them."

      assert Copy.not_yet(:dev_plugins, %{machine: "computer", to: nil}) ==
               "Dev plugins stay on this computer: your server runs none of them."

      # StackChan's is the sentence every Mac in the device role is told,
      # one that never held the home included.
      assert Copy.not_yet(:stackchan, %{machine: "Mac", to: nil}) ==
               Accessories.not_here_sentence(:device)

      assert Accessories.not_here_sentence(:device) ==
               "StackChan works only while Fermix runs on this Mac."
    end

    test "every key and every action answers its words" do
      assert length(Copy.summary_keys()) >= 38
      assert length(HomeSummary.actions()) == length(Enum.uniq(HomeSummary.actions()))
      assert Enum.count(summary_copy()) > 2 * length(Copy.summary_keys())
    end
  end

  # What the summary's words interpolate rather than write: the systems the
  # server's first boot takes, and the day a restored backup was taken, as
  # `FermixCore.Clock` states it.
  defp summary_names, do: [@restored_day, @failed_at | Copy.own_server_names()]

  defp summary_copy do
    values = %{
      age: 7_200,
      days: 5,
      percent: 90,
      block: "This home is about 4 GiB; the move needs about 9 GiB free.",
      stays_here: [:meetings, :accessories],
      ports: [whatsapp: 4030, cues: 4032],
      carried: [:whatsapp, :cues],
      costs: [:telegram],
      telegram: true,
      leaving: ["loft-linux", "attic-pc"],
      to: "studio-mac",
      name: "loft-linux",
      system: "Linux",
      sas: "482913",
      day: @restored_day,
      place: "your desktop",
      at: ~U[2031-05-04 10:00:00Z],
      zone: "Etc/UTC",
      error: "the snapshot could not be read to send it",
      change: {:sandbox_mode, "open"},
      server: "garden-server"
    }

    sentences =
      for key <- Copy.summary_keys(),
          machine <- ["Mac", "computer"],
          restore <- [true, false],
          uniq: true,
          do:
            {"summary #{key}",
             Copy.summary_sentence(key, Map.merge(values, %{machine: machine, restore: restore})),
             :prose}

    labels =
      for id <- HomeSummary.actions(),
          extra <- [%{}, %{code: true}, %{forget: true}, %{renew: true}, %{first: true}],
          machine <- ["Mac", "computer"],
          values = Map.merge(extra, %{machine: machine, name: "garden-server"}),
          do: {"action #{id}", Copy.summary_label(String.to_existing_atom(id), values), :name}

    {:too_old, too_old} =
      Placement.primary_part(
        fn _request, _opts -> {:error, :client_too_old, %{}} end,
        "home.status"
      )

    mounts =
      for mount <- [:whatsapp, {:cue, "gh-hooks"}],
          do: {"mount #{inspect(mount)}", Copy.mount_label(mount), :name}

    words = Copy.backup_words(true)

    flows =
      for flow <- [:move, :return],
          machine <- ["Mac", "computer"],
          label <- Copy.step_labels(flow, machine),
          uniq: true,
          do: {"step", label, :name}

    backup = [{"backup", words.footer, :prose}, {"backup", words.s3, :prose}]

    names = [
      {"tailscale", Copy.tailscale_label(), :name},
      {"route", Copy.route_here("Mac"), :name}
    ]

    sentences ++ labels ++ mounts ++ flows ++ backup ++ names ++ [{"too old", too_old, :prose}]
  end

  # The older copy the apps and the setup page show (readiness actions and
  # every settings row) is held to the same rule: what to do in the app, or
  # on the server, never a `fermix` command.
  # The summary prints sentences written outside `Copy` as they are: a
  # refused code (the enrollment window's and the rail's, `Home.Link`, in the
  # channels app) and the readiness items. They are swept from source with
  # every template rendered, so a fixed word of the engine's own, a code, or
  # a term an interpolation inlines fails here rather than in an owner's pane.
  describe "the sentences the summary takes from elsewhere" do
    test "every one is plain words, with no internal word, code or term" do
      offenders =
        for {file, sentence} <- summary_sources(),
            (found = Copy.summary_violations(sentence) ++ internal_terms(sentence)) != [],
            do: {Path.basename(file), sentence, found}

      assert offenders == []
    end

    test "the sweep reads every producer" do
      files = summary_sources() |> Enum.map(&Path.basename(elem(&1, 0))) |> Enum.uniq()

      assert Enum.sort(files) == ~w(enrollment.ex join.ex link.ex move_readiness.ex)
      assert Enum.count(summary_sources()) > 40
    end
  end

  describe "the readiness and settings copy an app pane shows" do
    test "names no fermix command" do
      readiness =
        for {key, action} <- Readiness.published_actions(), do: {"readiness #{key}", action}

      rows =
        for section <- Settings.sections(),
            row <- rows(section.id),
            text <- [row["label"], row["footer"], row["info"]],
            is_binary(text),
            do: {"#{section.id}.#{row["key"]}", text}

      for {where, text} <- readiness ++ rows, do: refute_command(text, where)
    end
  end

  describe "the sentences the management modules write" do
    test "every one obeys the rules" do
      for {file, sentence} <- source_sentences() do
        assert_clean(sentence, :prose, [], "sentence in #{Path.basename(file)}")
      end
    end

    test "the sweep reads the whole management tree" do
      files = source_sentences() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

      assert length(files) > 10
      assert Enum.count(source_sentences()) > 100
      assert Enum.any?(files, &String.ends_with?(&1, "plugins.ex"))
      assert Enum.any?(files, &String.ends_with?(&1, "readiness.ex"))
    end
  end

  # The one defect the rules above cannot see. `inspect/1` and
  # `Redaction.format/1` answer Elixir term syntax, and the reasons that reach
  # these sentences carry the operator's own paths, so a sentence assembled from
  # one reads as a crash dump in the app, on the browser door, and again in the
  # `management_job` bookend that carries it. The set is the same source sweep,
  # with the templates rendered: a fixed sentence plus a daemon-side log is what
  # passes, and nothing else does.
  describe "the internal terms a published sentence must never carry" do
    test "no published sentence carries a map, a tuple or an absolute path" do
      for {file, sentence} <- published_sentences() do
        assert internal_terms(sentence) == [],
               "sentence in #{Path.basename(file)}: #{inspect(sentence)} " <>
                 "carries #{inspect(internal_terms(sentence))}"
      end
    end

    # A gate nothing provokes is a gate nobody has seen fire, so each shape is
    # asserted against a sentence assembled the way the refused ones were.
    test "each forbidden shape names its own offender" do
      assert :map in internal_terms("The install did not finish: #{@internal_term}.")
      assert :tuple in internal_terms("The install did not finish: #{@internal_term}.")
      assert :absolute_path in internal_terms("The install did not finish: #{@internal_term}.")
      assert internal_terms("The install did not finish. See the daemon log.") == []
    end

    test "the template half of the sweep reads real sentences" do
      templates = source_templates() |> Enum.map(&elem(&1, 1))

      assert length(templates) > 10
      assert Enum.any?(templates, &String.contains?(&1, @placeholder))
    end
  end

  # A producer that answers nothing turns its whole clause above into a loop
  # over an empty list, which passes. The floors are the shapes of the live
  # registries, not round numbers.
  test "every producer the gate walks answers something" do
    assert length(Settings.sections()) >= length(Descriptor.all())
    assert Enum.count(published_copy()) > 200
    assert plugin_rows() != []
    assert Readiness.published_actions() != []
    assert Remediation.keys() != []
    assert Enum.any?(Settings.sections(), &(rows(&1.id) != []))
  end

  # A proper noun nothing publishes any more is a rule that has quietly widened:
  # the list is the only hand-maintained part of the gate, so it is asserted
  # against the copy rather than trusted.
  test "every hand-listed proper noun is still used by published copy" do
    corpus = Enum.join(published_copy(), "\n")
    unused = Enum.reject(hand_listed(), &String.contains?(corpus, &1))

    assert unused == [], "proper nouns no published sentence uses: #{inspect(unused)}"
  end

  # The derived half comes from the provider descriptors and cannot go stale;
  # only what the module writes by hand has to be asserted against the copy.
  defp hand_listed do
    derived =
      Descriptor.all()
      |> Enum.flat_map(&String.split(&1.label, ~r/[\s()]+/, trim: true))
      |> MapSet.new()

    Enum.reject(Copy.proper_nouns(), &MapSet.member?(derived, &1))
  end

  defp published_copy do
    section_copy() ++
      Enum.map(Settings.sections(), & &1.title) ++
      Enum.flat_map(Remediation.keys(), fn key ->
        [id, status] = String.split(key, ".")
        entry = Remediation.fetch(id, status)
        [entry["title"], entry["body"]]
      end) ++
      Enum.map(RestartState.boot_bound_sections(), fn {_section, sentence} -> sentence end) ++
      [RestartState.waiting_transports_sentence()] ++
      Enum.map(Readiness.published_actions(), fn {_key, action} -> action end) ++
      Map.values(Protocol.error_messages()) ++
      PluginRow.verbs() ++
      Enum.map(PluginRow.statuses(), &PluginRow.check_sentence/1) ++
      plugin_copy() ++
      Enum.map(summary_copy(), &elem(&1, 1)) ++
      Enum.map(source_sentences(), &elem(&1, 1)) ++
      linux_computer_use_copy() ++
      PhoneCalls.sentences()
  end

  defp linux_computer_use_copy do
    for {probe, _names} <- linux_computer_use_cases(),
        row <- linux_computer_use_rows(probe),
        do: row["detail"]
  end

  defp section_copy do
    for section <- Settings.sections(),
        row <- rows(section.id),
        text <- [row["label"], row["footer"], row["info"], row["unit"]] ++ option_copy(row),
        is_binary(text) do
      text
    end
  end

  defp option_copy(row) do
    Enum.flat_map(row["options"], &[&1["label"], &1["hint"]])
  end

  defp plugin_copy do
    for row <- plugin_rows(),
        text <- [row["status_sentence"], row["consent_sentence"], row["remote_disclosure"]],
        is_binary(text) do
      text
    end
  end

  defp rows(section) do
    {:ok, view} = Settings.get(section)
    view["rows"]
  end

  # A sandbox name row is labelled with the variable name the operator allowed,
  # which is data the row reflects rather than copy the daemon wrote.
  defp row_names(%{"key" => "env:" <> name}), do: [name]
  defp row_names(_row), do: []

  defp sandbox_name_rows do
    managed = &SecretWriter.command_source({:external_env, &1})

    sandbox =
      SandboxConfig.normalize(
        env: [
          allow: ~w(STORED_KEY UNSTORED_KEY HELPER_KEY ALIAS_KEY HOME),
          sources: %{
            "STORED_KEY" => managed.("STORED_KEY"),
            "HELPER_KEY" => %{source: :command, command: "/usr/local/bin/op"},
            "ALIAS_KEY" => %{source: :env, name: "OLD_NAME"},
            "PARKED_KEY" => managed.("PARKED_KEY")
          }
        ]
      )

    snapshot = Map.put(ConfigStore.current_snapshot(), :sandbox, sandbox)
    {:ok, view} = Settings.get("sandbox", snapshot: snapshot)
    Enum.filter(view["rows"], &String.starts_with?(&1["key"], "env:"))
  end

  # compux's own toolkit notes, word for word: the helper's sentences, not ours.
  @qt_note "the session's accessibility status reads off, so a Qt application publishes no " <>
             "tree: start it with QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1 in its environment"
  @chromium_note "a Chromium-based application publishes no page tree by itself: start it " <>
                   "with --force-renderer-accessibility, and with ACCESSIBILITY_ENABLED=1 " <>
                   "in its environment"
  @linux_base_names ["1.14.4-1ubuntu2~22.04.2", "2.38.0-3", "qt", "chromium", @qt_note] ++
                      [@chromium_note]

  defp linux_computer_use_rows(probe) do
    {:ok, view} = ComputerUse.permissions(probe: fn -> {:ok, probe} end)
    view["rows"]
  end

  # One fact's states at a time against a 22.04 base, each on X11 and on
  # Wayland, since the pixel route's facts read differently by server. A case
  # is the probe and the data it carries.
  defp linux_computer_use_cases do
    states =
      linux_display_states() ++
        Enum.map(linux_bus_states(), fn {bus, names} -> {%{accessibility_bus: bus}, names} end) ++
        linux_package_states() ++
        linux_pixel_states() ++
        linux_route_states() ++ linux_portal_states() ++ linux_screenshot_states()

    for {overrides, names} <- states, server <- ~w(x11 wayland) do
      probe = linux_base_probe() |> Map.put(:display_server, server) |> Map.merge(overrides)
      {probe, names ++ @linux_base_names}
    end
  end

  defp linux_base_probe do
    %{
      state: :probed,
      platform: "linux",
      display_server: "x11",
      screen_capture: true,
      input_control: true,
      display_adopted: false,
      x11_pixels: %{xtest: true, keymap: true},
      portal: %{
        running: true,
        version: "1.14.4-1ubuntu2~22.04.2",
        registry: false,
        screenshot_permission: "unset"
      },
      accessibility_bus: %{state: "answering", applications: 7, cause: nil, detail: nil},
      accessibility_packages: %{source: "dpkg", at_spi2_core: "2.44.0-3", atk_bridge: "2.38.0-3"},
      toolkit_notes: [
        %{toolkit: "qt", note: @qt_note},
        %{toolkit: "chromium", note: @chromium_note}
      ],
      pixel_route: %{route: "x11", cause: nil, desktop: nil, interface: nil}
    }
  end

  # A display server word this build does not know is the helper's, so data.
  defp linux_display_states do
    for(
      server <- ~w(x11 wayland none),
      adopted <- [true, false, nil],
      do: {%{display_server: server, display_adopted: adopted}, []}
    ) ++ for(word <- ~w(mir unknown), do: {%{display_server: word}, [word]})
  end

  # Every cause compux names, with and without its detail, and neither. A cause
  # is a word the row backticks, so only the helper's free-text detail is data.
  defp linux_bus_states do
    detail = "org.a11y.Bus is not provided"
    causes = [nil | ~w(no_session_bus not_installed no_address unreachable not_answering)]
    bus = &%{state: &1, applications: &2, cause: &3, detail: &4}

    for(count <- [1, 7, nil, 0], do: {bus.("answering", count, nil, nil), []}) ++
      for(
        cause <- causes,
        said <- [nil, detail],
        do: {bus.("unavailable", nil, cause, said), Enum.reject([said], &is_nil/1)}
      ) ++
      [{bus.("empty", 0, nil, nil), []}, {bus.("unknown", nil, nil, nil), []}, {nil, []}]
  end

  # The ATK bridge older, older with an epoch, current, unreadable, not
  # installed and unread; then the toolkit notes present and none.
  defp linux_package_states do
    packages = &%{source: &1, at_spi2_core: "2.44.0-3", atk_bridge: &2}

    bridges =
      for version <- ["2.38.0-3", "1:2.50.1-1", "2.52.0-1build1", "snapshot"],
          do: {%{accessibility_packages: packages.("dpkg", version)}, [version]}

    bridges ++
      [
        {%{accessibility_packages: packages.("dpkg", nil)}, []},
        {%{accessibility_packages: %{source: nil, at_spi2_core: nil, atk_bridge: nil}}, []},
        {%{accessibility_packages: nil}, []},
        {%{toolkit_notes: []}, []},
        {%{toolkit_notes: nil}, []}
      ]
  end

  defp linux_pixel_states do
    for pixels <- [nil, %{xtest: false, keymap: nil}, %{xtest: true, keymap: false}],
        do: {%{x11_pixels: pixels}, []}
  end

  # Every route and every cause of none, with each desktop and interface a cause
  # names and neither; a route this build does not know; and no route named. The
  # interface is a closed word the row backticks, so the wire-token and case
  # rules read it.
  defp linux_route_states do
    route = &%{route: &1, cause: &2, desktop: &3, interface: &4}

    causes =
      for cause <-
            [nil | ~w(no_display no_session_bus portal_not_running portal_unanswered
                       portal_no_registry)],
          do: route.("none", cause, nil, nil)

    desktops =
      for desktop <- [nil, "kde", "other"],
          do: route.("none", "unsupported_desktop", desktop, nil)

    interfaces =
      for interface <- [nil | ~w(Screenshot RemoteDesktop ScreenCast)],
          do: route.("none", "portal_missing", nil, interface)

    routes = [
      route.("x11", nil, nil, nil),
      route.("portal", nil, nil, nil),
      route.("unknown", nil, nil, nil)
    ]

    for pixel_route <- [nil | routes ++ causes ++ desktops ++ interfaces],
        do: {%{pixel_route: pixel_route}, []}
  end

  defp linux_portal_states do
    portal = &Map.merge(linux_base_probe().portal, &1)

    [{%{portal: nil}, []}, {%{portal: portal.(%{version: nil})}, []}] ++
      for running <- [true, false, nil],
          registry <- [true, false, nil],
          do: {%{portal: portal.(%{running: running, registry: registry})}, []}
  end

  defp linux_screenshot_states do
    for answer <- ["yes", "no", "unset", "not_running", nil] do
      {%{portal: %{linux_base_probe().portal | screenshot_permission: answer}}, []}
    end
  end

  @mcp_servers ~S"""
  [mcp.servers.files]
  command = "npx"
  args = ["-y", "server-filesystem"]
  cwd = "/Users/owner/mcp"
  env_secrets = ["GITHUB_TOKEN"]

  [mcp.servers.linear]
  transport = "http"
  url = "https://mcp.linear.app/mcp"
  auth = "header"
  key_header = "Authorization"
  header_secrets = ["X-Workspace", "Authorization"]
  oauth_client_id = "fermix"

  [mcp.servers.notion]
  transport = "http"
  url = "https://mcp.notion.com/mcp"
  """

  # One row for every status and every class a failed server can end in, for a
  # local and a remote server, each with the names it reflects.
  defp mcp_rows do
    servers = McpConfig.from_toml(@mcp_servers)
    tail = ["the server said: fatal error"]

    entries =
      [nil, {:connecting, nil}, {:ready, nil}, {:reauthorization_required, :sign_in_required}] ++
        [{:insufficient_credential_scope, nil}] ++
        for(
          detail <- ~w(command_not_found cwd_not_found env_unavailable header_unavailable
                       reserved_header invalid_url other)a,
          do: {:invalid_remote_config, detail}
        ) ++
        for(
          detail <- ~w(exited retries_exhausted spawn_failed rate_limited econnrefused)a,
          do: {:remote_unreachable, detail}
        ) ++
        [
          {:reauthorization_required, :key_refused},
          {:reauthorization_required, nil},
          {:remote_protocol_error, :legacy_sse_transport},
          {:remote_protocol_error, :jsonrpc_error},
          {:remote_security_blocked, :link_local},
          {:capability_conflict, nil},
          {:upstream_contract_mismatch, :missing_tool}
        ]

    for server <- servers,
        enabled? <- [true, false],
        stored? <- [true, false],
        entry <- entries,
        alive? <- [true, false],
        grant <- mcp_grants() do
      row =
        McpRow.build(%{server | enabled?: enabled?}, %{
          presence: mcp_presence(server, stored?),
          entry: mcp_entry(entry, tail),
          alive?: alive?,
          resolution: nil,
          grant: grant
        })

      names = ["npx", "mcp.linear.app", "mcp.notion.com", "/Users/owner/mcp", "GITHUB_TOKEN"]
      {row, names ++ ["X-Workspace"] ++ tail}
    end
  end

  # Every state an `auto` server's grant reads as on its row (M74 E5).
  defp mcp_grants do
    grant = %{
      state: :signed_in,
      account_label: "owner@example.com",
      issuer: "https://auth.example.com",
      wanted_scopes: []
    }

    [nil, grant, %{grant | state: :expired}, %{grant | wanted_scopes: ["admin"]}]
  end

  defp cue_source_rows do
    cues =
      CuesConfig.normalize(%{
        "sources" => %{
          "eng-blogs" => %{"preset" => "rss", "url" => "https://example.org/feed.xml"},
          "live-open" => %{
            "kind" => "stream",
            "url" => "wss://stream.example.org/open",
            "id_path" => "id"
          },
          "gh-hooks" => %{"preset" => "github", "secret" => "@keyring"},
          "gh-new" => %{"preset" => "github", "path_secret" => "@keyring"},
          "shared" => %{
            "kind" => "webhook",
            "verify" => "shared_secret",
            "header" => "X-Token",
            "id" => "content_hash"
          },
          "space-posts" => %{"preset" => "x_accounts", "handles" => ["nasa"]},
          "home-alerts" => %{"kind" => "local_push", "token" => "@keyring"},
          "new-alerts" => %{"kind" => "local_push"},
          "live-news" => %{
            "kind" => "stream",
            "url" => "wss://stream.example.org/news",
            "id_path" => "id",
            "key_header" => "X-Feed-Key",
            "auth_message" => ~s({"secret":"{{secret}}"})
          },
          "live-keyed" => %{
            "kind" => "stream",
            "url" => "wss://stream.example.org/news",
            "id_path" => "id",
            "key_header" => "X-Feed-Key",
            "secret_header" => "X-Feed-Secret",
            "key" => "@keyring"
          }
        }
      })

    statuses = ~w(idle polling connected reconnecting auth_failed over_budget stopped unavailable)

    facts =
      [
        %{row: nil, running?: false, cues_on?: false, memory?: false},
        %{row: nil, running?: false, cues_on?: false, memory?: true},
        %{row: nil, running?: false, cues_on?: true, memory?: true},
        %{row: nil, running?: true, cues_on?: true, memory?: true}
        | Enum.map(statuses, fn status ->
            %{
              row: %{status: status, last_accepted_at: ~U[2026-10-17 10:00:00Z]},
              running?: true,
              cues_on?: true,
              memory?: true
            }
          end)
      ] ++
        [
          %{
            row: %{status: "unavailable", stop_reason: "too_large"},
            running?: true,
            cues_on?: true,
            memory?: true
          },
          %{
            row: %{status: "auth_failed", stop_reason: "x_sign_in"},
            running?: true,
            cues_on?: true,
            memory?: true
          }
        ]

    for source <- CuesConfig.sources(cues),
        variant <- [source, %{source | enabled?: false}],
        fact <- facts do
      row = CueSourceRow.build(variant, Map.merge(fact, %{summary: nil, window_s: 86_400}))
      {row, [source.ref, "example.org"]}
    end
  end

  defp cue_watcher_rows do
    base = %{
      id: "cwt_1",
      name: "release-watch",
      enabled?: true,
      filter: "llm",
      held?: false,
      needs_update: nil,
      offered: 56,
      waiting: 12,
      passed: 3,
      dropped: 41,
      acted: 2,
      failed: 0,
      sources: ["eng-blogs"],
      task_job_id: "job_1",
      task_name: "Release watch",
      follow_up: nil,
      task_paused?: false,
      task_notes?: false,
      daily_cap: 0,
      filter_budget: 0,
      instruction_count: 1,
      created_at: nil
    }

    for watcher <-
          [
            base,
            %{base | enabled?: false},
            %{base | held?: true},
            %{base | held?: true, waiting: 1},
            %{base | needs_update: :words},
            %{base | filter: "none", needs_update: :filter},
            %{base | filter: "none"},
            %{base | filter: "none", task_job_id: nil, follow_up: follow_up_view(false)}
          ] ++
            Enum.map(follow_up_views(), &%{base | follow_up: &1}) ++
            Enum.map(screen_holds(), &Map.merge(base, %{held?: true, held_sentence: &1})) do
      CueWatcherRow.build(watcher, %{window_s: 86_400})
    end
  end

  # Every sentence a hold whose cause is the screen's decision model names.
  defp screen_holds,
    do: Enum.map([nil | DecisionModel.providers()], &Decision.not_set_up_sentence/1)

  # A watcher's follow-up asking first and always allowed, and held for each
  # reason the readiness check words (M60_WATCHER_CODING_RUNS.md §3.2).
  defp follow_up_views do
    held = follow_up_held_sentences()

    [follow_up_view(false), follow_up_view(true)] ++
      Enum.map(held, &%{follow_up_view(false) | held: &1})
  end

  defp follow_up_view(always_allowed?),
    do: %{
      job_id: "job_2",
      name: "Codex review",
      always_allowed?: always_allowed?,
      held: nil,
      paused?: false
    }

  # Every sentence `Cues.FollowUpReadiness` and the hold can answer, walked out of
  # the check with every read a seam.
  defp follow_up_held_sentences do
    registry = :"copy_follow_up_caps_#{System.unique_integer([:positive])}"
    start_supervised!({CapabilityRegistry, name: registry}, id: registry)

    plugin = %{
      name: "github",
      display_name: "GitHub",
      runtime: nil,
      tools: [%{"name" => "github_create_issue"}]
    }

    runtime_plugin = %{
      plugin
      | name: "linear",
        display_name: "Linear",
        runtime: %{"kind" => "node"}
    }

    base = [capability_registry: registry, plugins: fn -> {:ok, [plugin, runtime_plugin]} end]

    harnesses = [
      [enabled: false],
      [enabled: true, approved: false],
      [enabled: true, approved: true],
      [enabled: true, approved: true, cloud_enabled: true]
    ]

    statuses = ~w(not_configured needs_auth needs_secret needs_config not_installed ready error)a

    coding =
      for harness <- harnesses,
          path <- [[], ["codex", "claude"]],
          tools <- [["codex_run"], ["claude_code_run"], ["codex_cloud_run"]] do
        follow_up_check(tools, base,
          harness_config: harness,
          vendor_opts: [
            find_executable: fn name -> if name in path, do: "/stub/#{name}" end,
            codex_home: "/nonexistent/codex",
            claude_config_dir: "/nonexistent/claude"
          ]
        )
      end

    plugins =
      for status <- statuses, tool <- ["github_create_issue", "linear_create", "deploy_check"] do
        follow_up_check([tool], base, plugin_status: fn _plugin -> status end)
      end

    channels =
      for platform <- ~w(telegram slack discord whatsapp) do
        follow_up_check([], base, target: platform, channel_ready?: fn _key -> false end)
      end

    switch_off =
      {_label, _sentence} =
      FollowUps.held(
        %{allowed_tools: []},
        cues_config: [mandates_enabled: false]
      )

    Enum.uniq(coding ++ plugins ++ channels ++ folder_sentences(base) ++ [elem(switch_off, 1)]) --
      [nil]
  end

  # Outside the roots, blocked, protected and past the bound, against a strict
  # sandbox in a folder never made: each path is judged where it would be.
  defp folder_sentences(base) do
    root =
      Path.join(
        PathPolicy.canonical_path(System.tmp_dir!()),
        "fermix-copy-#{System.unique_integer([:positive])}"
      )

    sandbox = %{
      mode: :strict,
      home: Path.join(root, "fermix"),
      os_home: Path.join(root, "home"),
      workspace_root: Path.join(root, "workspace"),
      allowed_roots: [Path.join(root, "src")],
      blocked_roots: [Path.join(root, "src/vault")]
    }

    for instructions <- [
          "Review #{root}/elsewhere.",
          "Back up #{root}/src/vault/keys.",
          "Copy ~/.ssh/config.",
          "Review " <> Enum.map_join(1..11, ", ", &"#{root}/src/p#{&1}") <> "."
        ] do
      follow_up_check([], base, sandbox_config: sandbox, instructions: instructions)
    end
  end

  defp follow_up_check(tools, base, extra) do
    {target, extra} = Keyword.pop(extra, :target, "companion")
    {instructions, extra} = Keyword.pop(extra, :instructions)

    job = %{
      allowed_tools: tools,
      task_prompt: instructions,
      delivery_target: %{"platform" => target, "chat_id" => "1"}
    }

    case FollowUpReadiness.check(job, base ++ extra) do
      :ready -> nil
      {:not_ready, sentence} -> sentence
    end
  end

  defp cue_mandate_rows do
    mandate = %Mandates{
      name: "release-issues",
      job: "job_1",
      mode: :approve,
      tools: ["github_create_issue"],
      read_tools: [],
      approve_within_s: 1_800,
      max_cue_age_s: 900
    }

    status = fn state ->
      {:ok,
       %{
         name: "release-issues",
         state: state,
         approved_at: nil,
         approved_from: nil,
         disabled_at: nil,
         disabled_reason: nil,
         detail: nil
       }}
    end

    approvals =
      Enum.map(~w(unapproved approved changed disabled)a, status) ++
        [{:error, :memory_off}, {:error, :timeout}]

    for variant <- [
          mandate,
          %{mandate | mode: :auto},
          %{mandate | enabled?: false},
          %{mandate | status: {:inactive, "Job job_1 does not exist."}}
        ],
        approval <- approvals do
      CueMandateRow.build(%{mandate: variant, approval: approval}, %{
        counts: %{},
        window_s: 86_400
      })
    end
  end

  defp cue_proposal_rows do
    base = %{
      id: "cpr_1",
      mandate: "release-issues",
      tool: "github_create_issue",
      job_id: "job_1",
      job_name: "Release watch",
      watcher: "release-watch",
      source_ref: "eng-blogs",
      created_at: ~U[2026-10-17 11:50:00Z],
      expires_at: ~U[2026-10-17 12:20:00Z],
      decided_at: nil,
      decided_from: nil,
      result_status: nil
    }

    [
      Map.put(base, :state, "waiting"),
      Map.merge(base, %{state: "confirmed", decided_from: "management"}),
      Map.merge(base, %{state: "confirmed", result_status: "ok"}),
      Map.merge(base, %{state: "confirmed", result_status: "unknown"}),
      Map.merge(base, %{state: "confirmed", result_status: "error"}),
      Map.put(base, :state, "denied"),
      Map.put(base, :state, "expired"),
      Map.put(base, :state, "refused"),
      Map.merge(base, %{state: "refused", decided_from: "companion"})
    ]
  end

  defp follow_up_card(state) do
    %{
      trigger_id: "cft_1",
      state: state,
      mode: "approve",
      reason: if(state == "refused", do: "Not started: it is already running."),
      created_at: ~U[2026-10-30 12:00:00Z],
      expires_at: ~U[2026-10-30 12:30:00Z],
      decided_at: nil,
      decided_from: nil,
      run_id: nil,
      watcher: %{id: "cwt_1", name: "codex-limits"},
      follow_up: %{
        job_id: "job_1",
        name: "Codex review",
        instructions: "Review the last day's commits on dev.",
        tools: ["codex_run"],
        delivery: %{mode: "origin", target: %{"platform" => "telegram", "chat_id" => "1"}}
      },
      outside: %{
        source_ref: "x-feed",
        received_at: ~U[2026-10-30 11:59:00Z],
        occurred_at: nil,
        type: "x.post",
        subject: "limits",
        text: "Limits reset.",
        reason: "a reset"
      }
    }
  end

  defp mcp_presence(server, stored?) do
    %{
      env: Enum.map(Map.get(server, :env_secrets, []), &{&1, stored?}),
      headers: Enum.map(Map.get(server, :header_secrets, []), &{&1, stored?}),
      client_secret: stored?
    }
  end

  defp mcp_entry(nil, _tail), do: nil

  defp mcp_entry({status, detail}, tail) do
    discovery = %{tool_count: 3, server_info: nil, tools: []}
    %{status: status, detail: detail, subject: nil, discovery: discovery, stderr_tail: tail}
  end

  defp plugin_rows do
    {:ok, %{"plugins" => rows}} = Plugins.list()
    rows
  end

  # A regional provider's client is incomplete without a region, so the sweep
  # over every provider carries the first region each one offers.
  defp client_config(id) do
    region =
      case OAuthProviders.regions(id) do
        [] -> []
        [%{id: region} | _rest] -> [region: region]
      end

    [client_id: "id", client_secret: "s"] ++ region
  end

  defp refusal(provider, error) do
    body = %{"error" => error, "error_description" => "The vendor's own words."}
    {:oauth_client_rejected, detail} = ClientRejection.classify(provider, 401, body)
    detail
  end

  @lib Path.expand("../../../lib/fermix_core", __DIR__)
  @channels_lib Path.expand("../../../../fermix_channels/lib/fermix_channels", __DIR__)

  defp published_sentences, do: source_sentences() ++ source_templates()

  defp internal_terms(sentence) do
    prose = Regex.replace(@backticked, sentence, "``")

    for {shape, pattern} <- @term_shapes, Regex.match?(pattern, prose), do: shape
  end

  defp source_files do
    TestSourceScan.files_under(Path.join(@lib, "management"), [".ex"]) ++
      [
        Path.join(@lib, "readiness.ex"),
        Path.join(@lib, "setup/restart_state.ex"),
        Path.join(@lib, "setup/coexistence.ex")
      ]
  end

  defp source_sentences, do: collect(&literal/1)

  defp summary_sources do
    files =
      Enum.map(
        ["home/move_readiness.ex"],
        &Path.join(@lib, &1)
      ) ++
        Enum.map(
          # A computer's join that was not added: its sentence is the screen's
          # (M102 N9).
          ["home/enrollment.ex", "home/link.ex", "desktop/join.ex"],
          &Path.join(@channels_lib, &1)
        )

    collect(files, &literal/1) ++ collect(files, &template/1) ++ collect(files, &joined/1)
  end

  # A sentence written over several lines is `<>`-joined fragments, none of
  # them a sentence alone: rendered whole, so the sweep reads what is shown.
  defp joined({:<>, _meta, [left, right]}), do: keep(fragment(left) <> fragment(right))
  defp joined(_node), do: :skip

  defp fragment({:<>, _meta, [left, right]}), do: fragment(left) <> fragment(right)
  defp fragment({:<<>>, _meta, parts}), do: Enum.map_join(parts, &part/1)
  defp fragment(text) when is_binary(text), do: text
  defp fragment(_other), do: @placeholder

  # The same sweep, reading the sentences that are assembled rather than
  # written: every interpolation is rendered, so a template that inlines a
  # reason is judged on the text a client would actually be shown.
  defp source_templates, do: collect(&template/1)

  defp collect(render), do: collect(source_files(), render)

  defp collect(files, render) do
    Enum.flat_map(files, fn file ->
      {:ok, ast} = Code.string_to_quoted(TestSourceScan.read!(file))
      {_ast, found} = Macro.prewalk(ast, [], &collect_sentence(&1, &2, render))

      found |> Enum.uniq() |> Enum.map(&{file, &1})
    end)
  end

  defp collect_sentence({:@, meta, [{doc, _, _}]}, acc, _render)
       when doc in [:moduledoc, :doc, :typedoc],
       do: {{:@, meta, []}, acc}

  defp collect_sentence(node, acc, render) do
    case render.(node) do
      {:ok, text} -> {node, [text | acc]}
      :skip -> {node, acc}
    end
  end

  defp literal(node) when is_binary(node), do: keep(node)
  defp literal(_node), do: :skip

  defp template({:<<>>, _meta, parts}), do: parts |> Enum.map_join(&part/1) |> keep()
  defp template(_node), do: :skip

  defp keep(text), do: if(sentence?(text), do: {:ok, text}, else: :skip)

  defp part(text) when is_binary(text), do: text

  defp part({:"::", _meta, [{{:., _dot, [Kernel, :to_string]}, _call, [expr]}, _binary]}),
    do: interpolated(expr)

  defp part(_other), do: @placeholder

  # `inspect/1` and `Redaction.format/1` (and auth's one-line delegate to it)
  # answer an internal term; everything else a sentence interpolates is a
  # bounded scalar the daemon has already chosen. The placeholder is
  # capitalised so a template that opens with an interpolation still reads as a
  # sentence to `sentence?/1`.
  defp interpolated({:inspect, _meta, [_term]}), do: @internal_term
  defp interpolated({:format, _meta, [_term]}), do: @internal_term
  defp interpolated({{:., _meta, [_module, :format]}, _call, [_term]}), do: @internal_term
  defp interpolated(_expr), do: @placeholder

  # A whole sentence: it opens with a capital, closes with a full stop, and has
  # more than one word. A key, a format fragment and a log prefix do not.
  defp sentence?(text) do
    String.contains?(text, " ") and String.ends_with?(text, ".") and
      String.match?(text, ~r/^[A-Z]/)
  end

  defp command?(text), do: Regex.match?(@fermix_command, text)

  defp refute_command(text, where) do
    refute command?(text), "#{where}: #{inspect(text)} prescribes a fermix command"
  end

  defp assert_clean(nil, _kind, _names, _where), do: :ok

  # M97 §3.4, the server leads: what `home.status.update` and
  # `restart_hold` say, the problem sentences and the label in place of Move
  # back, all without a version number (the version is a field).
  describe "the server leads" do
    test "every sentence of the update, the table and the restart hold is plain words" do
      held =
        for waits_for <- [[:macos], [:linux], [:macos, :linux], [:macos, :unknown], [:unknown]],
            do: {"held #{inspect(waits_for)}", ManagementHome.held_sentence(waits_for)}

      table = for said <- ReleaseTable.sentences(), do: {"table", said}
      hold = for said <- RestartHold.sentences(), do: {"restart hold", said}

      for {where, sentence} <- held ++ table ++ hold do
        assert_clean(sentence, :prose, ["Mac", "Linux"], where)
        assert Copy.summary_violations(sentence) == [], "#{where}: #{sentence}"
      end

      # The Always On pane's R1: the update words an app draws are short.
      for {where, sentence} <- held do
        words = sentence |> String.split(~r/\s+/, trim: true) |> length()
        assert words <= Copy.word_bound(), "#{where}: #{words} words"
      end

      for machine <- ["Mac", "computer"],
          key <- [:update_settings_only, :server_older, :server_ahead] do
        said = Copy.summary_sentence(key, %{machine: machine})
        refute said =~ ~r/\d+\.\d+/, "#{key}: #{said}"
      end

      assert Copy.summary_label(:update, %{first: true, machine: "Mac"}) ==
               "Update Fermix on this Mac first"
    end
  end

  defp assert_clean(text, kind, names, where) when is_binary(text) do
    assert Copy.violations(text, kind, names) == [],
           "#{where}: #{inspect(text)} breaks #{inspect(Copy.violations(text, kind, names))}"
  end

  # M97 §19 (D28): the words of one set of settings after a move, the
  # refusals a computer and a server give, the owner decision's, and the
  # titles a linked computer draws for its own sections and its server's.
  describe "one set of settings" do
    test "its refusals and titles obey the rules" do
      {:error, :unavailable, %{"sentence" => older_server}} =
        Placement.older_server("garden server")

      {:answer, {:error, :unavailable, %{"sentence" => older_server_does}}} =
        Placement.to_older_server(
          %{request_id: "r-1", method: "coding_agents.check", params: %{}},
          "garden server"
        )

      {:error, :unavailable, %{"sentence" => older_computer}} = Placement.older_computer()
      machine_owner = golden_owner_sentence("unavailable_machine_owner_decision")

      for {where, text} <- [
            {"older server", older_server},
            {"older server, no setting", older_server_does},
            {"older computer", older_computer},
            {"machine owner", machine_owner}
          ],
          do: assert_owner_words(text, :prose, ["garden server"], where)

      rows = for section <- Settings.sections(macos?: true, computer?: true), do: row(section)

      titles =
        Enum.map(
          ComputerSettings.own_sections(rows, macos?: true, computer?: true),
          & &1["title"]
        ) ++
          for id <- ~w(sandbox browser harness_machine),
              do: ComputerSettings.server_title(id, "Sandbox", "garden server")

      assert "Sandbox on this Mac" in titles
      assert "garden server" in titles
      for title <- titles, do: assert_clean(title, :name, ["garden server", "Mac"], "title")
    end

    # A linked computer's job list whose server answered in a form it does not
    # read: its own jobs are listed, and `primary_missing` says why the
    # server's are not.
    test "the words for a server's jobs it cannot read obey the rules" do
      tasks = start_supervised!(Task.Supervisor)
      name = :"copy_jobs_#{System.unique_integer([:positive])}"
      start_supervised!({Jobs, name: name, task_supervisor: tasks, computer?: true})
      request = %{request_id: "req-1", protocol_version: 2, method: "job.list", params: %{}}

      {:ok, %{"primary_missing" => unread}} =
        Router.route(request,
          primary_forward: fn _request, _opts -> {:ok, %{}} end,
          operation_opts: [jobs: [server: name]]
        )

      assert_owner_words(unread, :prose, [], "jobs unread")
    end

    defp row(section), do: %{"id" => section.id, "pane" => section.pane, "title" => section.title}
  end
end
