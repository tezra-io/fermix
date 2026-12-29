defmodule FermixCore.Agents.SelfKnowledgeSkillTest do
  use ExUnit.Case, async: true

  alias Fermix.CLI.SettingsCommand.Args, as: SettingsArgs
  alias FermixCore.Agents.SkillRegistry
  alias FermixCore.Checklists.Access, as: ChecklistAccess
  alias FermixCore.Checklists.Registry, as: ChecklistRegistry
  alias FermixCore.Delivery.OwnerInbox
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Management.PhoneCalls, as: ManagementPhoneCalls
  alias FermixCore.Management.Settings.TerminalRequests
  alias FermixCore.NativeHost.Server, as: NativeHostServer
  alias FermixCore.PhoneCalls.CallControls, as: PhoneCallControls
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Grants, as: PhoneCallGrants
  alias FermixCore.PhoneCalls.Grok.Transport, as: GrokCallTransport
  alias FermixCore.PhoneCalls.Limits, as: PhoneCallLimits
  alias FermixCore.PhoneCalls.OpenAILive.Sideband, as: PhoneCallSideband
  alias FermixCore.PhoneCalls.Readiness, as: PhoneCallReadiness
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Realtime.WindowControl
  alias FermixCore.Realtime.XAIRealtimeClient
  alias FermixCore.Temporal.Registry, as: TemporalRegistry
  alias FermixCore.Trace
  alias FermixCore.Trips.Lookup, as: TripLookup
  alias FermixCore.Trips.Registry, as: TripRegistry

  test "bundled self-knowledge skill loads as a core skill with no tools" do
    local =
      Path.join(
        System.tmp_dir!(),
        "fermix-self-knowledge-local-#{System.unique_integer([:positive])}"
      )

    core = Path.expand("../../../priv/skills", __DIR__)
    File.mkdir_p!(local)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(local) end)

    registry =
      start_supervised!(
        {SkillRegistry,
         name: :"self_knowledge_#{System.unique_integer([:positive])}",
         skills_dir: local,
         core_dir: core,
         seed_defaults: false},
        id: :"self_knowledge_child_#{System.unique_integer([:positive])}"
      )

    assert {:ok, definition} = SkillRegistry.load(registry, "self-knowledge")
    assert definition.trust == :operator
    assert definition.allowed_tools == []
    assert definition.system_prompt =~ "Fermix is"
    assert definition.system_prompt =~ "Built-in capabilities"
  end

  test "documents the ACP agent surface: how to add it and what is absent on it" do
    acp_text = acp_paragraph()

    assert acp_text != "", "self-knowledge never mentions the ACP surface"
    assert acp_text =~ "[fermix_channels.acp]"
    assert acp_text =~ "fermix acp"

    # The absences ARE the surface's posture (M29 §11), so each is named in the
    # same place rather than left to be inferred from the rest of the doc.
    # Coding-harness delegation left this list when identities became durable
    # (§17.6) — it is asserted as PRESENT by the test below instead.
    for absent <- ["slash-command", "approval", "origin-mode"] do
      assert acp_text =~ absent, "self-knowledge does not say #{absent} is absent on ACP"
    end
  end

  test "documents durable client identities and the harness delegation they unlock" do
    acp_text = acp_paragraph()

    # Custody and its one disconnect verb (M29 §17.3): an operator reading this
    # must learn that credentials outlive the connection and how to sever them.
    assert acp_text =~ "fermix acp forget"
    assert acp_text =~ "npub"

    # The harness half, which the absence list above used to claim was missing.
    for present <- ["codex_run", "claude_code_run"] do
      assert acp_text =~ present, "self-knowledge does not offer #{present} on ACP"
    end
  end

  # The proxy has no pane and no setup flag, so the skill is the only place an
  # operator's question about it can be answered, and it must not promise a
  # surface that does not exist or an environment variable Fermix ignores.
  test "documents the outbound proxy, where it is set and what it does not cover" do
    body = File.read!(self_knowledge_path())
    reference = File.read!(config_reference_path())

    assert body =~ "[fermix_core.network]"
    assert body =~ "does not read `HTTPS_PROXY`"

    for required <- [
          "[fermix_core.network]",
          "proxy_bypass",
          "HTTPS_PROXY",
          "never prints the value",
          "Nothing falls back to a direct connection",
          "no Mac Settings pane",
          "fermix doctor"
        ] do
      assert reference =~ required, "config self-knowledge does not mention #{required}"
    end

    assert reference =~ "fermix setup --proxy"
  end

  # On a server reached over SSH the terminal verb is the settings surface, and
  # a secret enters it only through `secret set`, prompted or piped, so the
  # reference must name both or the agent answers with an argument.
  test "documents fermix settings and how a secret enters it" do
    reference = File.read!(config_reference_path())

    for required <- ["fermix settings", "secret set", "--stdin"] do
      assert reference =~ required, "config self-knowledge does not mention #{required}"
    end
  end

  # A sandbox that exported ANTHROPIC_API_KEY into every process made the
  # stored key unused, and a daemon run with `fermix run` cannot be restarted by
  # `fermix restart`: the agent has to know both to answer "why is my key
  # ignored" and "how do I restart".
  test "documents the environment overrides of stored secrets and a restart that fits the daemon" do
    reference = File.read!(config_reference_path())

    for required <- ["ANTHROPIC_API_KEY", "overrides the stored value", "blank", "fermix run"] do
      assert reference =~ required, "config self-knowledge does not mention #{required}"
    end

    settings_line =
      self_knowledge_path()
      |> File.read!()
      |> String.split("\n")
      |> Enum.find(&String.starts_with?(&1, "- Settings:"))

    assert settings_line =~ "fermix run"
    refute settings_line =~ "`config.toml`, then `fermix restart`."
  end

  test "documents the mobile companion setup and its v1 boundaries" do
    body = File.read!(self_knowledge_path())
    reference = File.read!(mobile_reference_path())

    assert body =~ ~s(file: "mobile")

    for required <- [
          "fermix pair",
          "fermix devices list",
          "fermix devices revoke",
          "FERMIX_APNS_KEY",
          "media_store_max_bytes",
          "2 GiB",
          "Noise",
          "voice notes",
          "realtime voice",
          "fermix doctor"
        ] do
      assert reference =~ required, "mobile self-knowledge does not mention #{required}"
    end
  end

  # The channel's surface is the management protocol: a settings section and
  # the `mobile.*` methods the Mac app's Phone row is built on, with the config
  # flag the route on a host with no pane. The self-reference must
  # name both, must say pairing on an app-managed Mac is the app's, and must not
  # point an owner at surfaces that do not exist. The refutations name concrete
  # withdrawn artifacts rather than a phrasing allowlist, so a true sentence
  # that happens to mention setup (e.g. `--migrate-secrets`) stays legal while a
  # re-added mobile setup step or flag, or the withdrawn "no setup surface"
  # claim, fails here.
  test "documents mobile's management surface, its Phone surfaces and the config route" do
    reference = File.read!(mobile_reference_path())
    paragraph = mobile_paragraph()

    for text <- [reference, paragraph] do
      assert text =~ "[fermix_channels.mobile]"
      assert text =~ "enabled = true"
      assert text =~ "channels.mobile"
      assert text =~ "mobile.*"
      assert text =~ "fermix pair"
      assert text =~ "never the CLI"
      assert text =~ "Phone row"
      assert text =~ "Phone card"
      assert text =~ "browser setup"
      refute text =~ "Phone pane on them yet"
      refute text =~ "Phone pane yet"
      refute text =~ "Channels page"
      refute text =~ "--mobile-enabled"
      refute text =~ "--mobile-push"
      refute text =~ "no setup surface"
    end

    assert reference =~ "config.toml"
    assert reference =~ "restart"

    for word <- ~w(awaiting_scan awaiting_decision cancelled device_disconnected) do
      assert reference =~ word, "the mobile reference does not describe #{word}"
    end
  end

  # M99: an Android phone is notified through Fermix's push relay with nothing
  # for the owner to set up, and the reference says what the relay and Google
  # see and what happens when the relay cannot be reached. Draft 1's direct
  # route and its key are gone and must not come back in the owner's answer.
  test "documents Android push through the relay, with nothing to set up" do
    reference = mobile_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    paragraph = mobile_paragraph()

    assert paragraph =~ "relayed push to an Android phone"

    for words <- [
          "push.fermix.ai",
          "There is nothing to set up",
          "Firebase project",
          "Fermix holds no key of its own",
          "Neither can read the text",
          "the push service cannot be reached",
          "shows when the app is opened",
          "There is no second route"
        ] do
      assert reference =~ words, "the mobile reference does not say #{words}"
    end

    for gone <- ["Web Push", "webpush_key", "Mobile started WITHOUT Web Push"] do
      refute reference =~ gone, gone
      refute paragraph =~ gone, gone
    end
  end

  # M51 D3 is enforced: the agent must not tell an owner that an emulator or
  # an unlocked phone can pair, nor that the hardware goes unchecked.
  test "documents that a phone proves its secure hardware to pair" do
    reference = File.read!(mobile_reference_path())

    refute reference =~ "does not check a phone's secure hardware yet"
    refute reference =~ "takes it without verifying it"
    assert reference =~ "emulator"
    assert reference =~ "Already paired phones keep working"
    assert reference =~ "*Attestation*"
  end

  # The announcement ships off and the phone app finds the host through the
  # pairing link, so the reference names the switch and never blames a missing
  # announcement for a phone that cannot connect.
  test "documents the local-network announcement as off by default, with its switch" do
    reference = File.read!(mobile_reference_path())

    assert reference =~ "off by default"
    assert reference =~ "advertise_mdns = true"
    assert reference =~ "Announce on the local network"
    refute reference =~ "mDNS is off or blocked"
  end

  # The companion socket has no setting, so the runtime self-reference must not
  # invent one. The app half shipped with the Mac app's chat window, so the
  # skill must no longer tell an owner it has not (M76 §8).
  test "documents the companion chat socket, its boundaries and its reads" do
    paragraph = companion_paragraph()
    # The reference is hard-wrapped; a phrase may span a line break.
    reference = companion_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    assert paragraph =~ ~s(file: "companion")

    for text <- [paragraph, reference] do
      assert text =~ "companion.sock"
      assert text =~ "0600"
      assert text =~ "client message id"
      assert text =~ ~s(delivery_mode: "origin")
      assert text =~ "the Fermix app's chat window"
      refute text =~ ~r/(?i)no released Fermix\.app has the chat/
      refute text =~ "[fermix_channels.companion]"
    end

    for required <- [
          "still waiting behind another turn, or not yet queued",
          "/stop",
          "forward",
          "backward",
          "Full-text search",
          "whether or not the app is connected",
          "companion:main"
        ] do
      assert reference =~ required, "companion self-knowledge does not mention #{required}"
    end

    # Companion protocol 7: the owner attaches files in the Mac chat, so the
    # skill no longer says they cannot, and says how they travel and where.
    for text <- [paragraph, reference] do
      assert text =~ "companion/inbox/"
      refute text =~ ~r/(?i)no attachments from the Mac|attachments do not travel/
    end

    for required <- ["## Files the owner attaches", "max_media_bytes", "Attach it again."] do
      assert reference =~ required, "companion self-knowledge does not mention #{required}"
    end
  end

  # M76 §4.10: the prompt's `## This Fermix` section says which install this
  # is, so "how do I…" keys on it: the model answers for that one and never
  # asks, where it used to guess and give a Mac app owner `fermix setup`.
  test "answers for the install the prompt's ## This Fermix section names, never asking which" do
    paragraph = install_paragraph()

    assert paragraph != "", "self-knowledge never says which install it answers for"
    assert paragraph =~ "`## This Fermix`"
    assert paragraph =~ "answer for that one and never ask the person which they have"
    assert paragraph =~ ~s(file: "linux_app")

    # The map of what each kind owns stays, with the Linux desktop app on it.
    for kind <- [
          "Fermix.app",
          "Linux `.deb`/`.rpm` package",
          "standalone binary",
          "io.tezra.Fermix"
        ] do
      assert paragraph =~ kind, "the install paragraph does not name #{kind}"
    end
  end

  # M76 §4.10: the Linux desktop app's own labels, read from tezra-io/fermix-linux
  # (`desktop/core/src/settings.rs` PANES, `desktop/app/src/shell.rs` PAGES, Home's
  # switches, the tray, Chat's cards in `desktop/app/src/chat/`, its updater's words
  # in `desktop/core/src/update/view.rs`). A Linux app owner is answered with them
  # for anything the app has a control for. The reference names the app by its id
  # and labels, never by a package or binary name. Its chat is the companion chat
  # the phone shares, so `/new` works and no New conversation button exists.
  test "the linux_app reference names the Linux app's pages, panes and controls" do
    reference = "linux_app" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    panes =
      ~w(Providers Personality Memory Channels Integrations Cues Voice) ++
        ["Phone calls" | ~w(Meetings Computer Code Search Images Browser)] ++
        ["Always On", "This computer" | ~w(Secrets Sandbox Permissions Updates)]

    assert reference =~ Enum.join(panes, ", "),
           "linux_app reference does not list the app's panes in order"

    refute reference =~ ~r/\b(Fourteen|fourteen|Fifteen|fifteen|Sixteen|sixteen) panes\b/,
           "linux_app reference counts panes, which Cues shows only where cues are served"

    for label <- [
          "**Chat**",
          "**Pet**",
          "**Home**",
          "**Doctor**",
          "**Logs**",
          "**Settings**",
          "**Run in the background**",
          "**Open at login**",
          "**Begin voice call**",
          "**Restart Fermix…**",
          "**Run Doctor**"
        ] do
      assert reference =~ label, "linux_app reference does not name #{label}"
    end

    for fact <- [
          "io.tezra.Fermix",
          "daemon.sock",
          "companion.sock",
          "realtime.sock",
          "fermix.service",
          "**Phone** row",
          "**Pair a phone…**",
          "read-only",
          "carries the engine and replaces the engine-only package",
          "**Check for Updates…**",
          "**Check Now** in Settings > Updates",
          "signed update feed",
          "(PackageKit)",
          "The earlier Flatpak app had no bundled engine and no updater of its own",
          "Installing the package does not remove the Flatpak",
          "`/new` starts the conversation afresh",
          "a card with **Approve** and **Deny**",
          "a card with **Deny** and **Confirm**",
          "**Something needs your answer**: the owner answers it in their own chat",
          "never from a paired phone",
          "**A task is waiting for your decision**",
          "**Continue Setup…**"
        ] do
      assert reference =~ fact, "linux_app reference does not say #{fact}"
    end

    for stale <- ["fermix-desktop", "acp.sock", "**New conversation**", "no slash commands"] do
      refute reference =~ stale, "linux_app reference still says #{stale}"
    end

    # A Linux daemon never runs iMessage (it reads the Mac's Messages), so no
    # owner chat on this host is one.
    refute reference =~ "iMessage", "linux_app reference names iMessage as a Linux owner chat"
  end

  # The reference drifted from the code twice over (M76 §8): it named five
  # reminder platforms and a three-channel derived order while the registry
  # had six and `OwnerInbox` four. Both are read from the code here, so the
  # next platform fails this test until the reference names it.
  # M85: the lists reference quotes the engine's own refusals, so a reworded
  # sentence fails here until the reference follows.
  test "documents the owner's lists, their tools and the sentences their refusals say" do
    body = File.read!(self_knowledge_path())
    reference = "lists" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    for tool <- ["checklist_read", "checklist_edit"] do
      assert body =~ "`#{tool}`"
      assert reference =~ "`#{tool}`"
    end

    # The owner's Mac app draws lists (companion protocol 6), so the skill's
    # summary must say so, as the reference and the turn's own prompt do.
    assert body =~ "under the reply, live"

    for sentence <- [
          ChecklistAccess.outside_refusal(),
          ChecklistRegistry.describe_error({:list_full, "Fermix"}),
          ChecklistRegistry.describe_error({:stale, 112, 113}),
          PluginRegistry.reserved_name_sentence("checklist")
        ] do
      assert reference =~ sentence
    end
  end

  # M89: the trips reference quotes the engine's own refusals, as the lists'
  # does, so a reworded sentence fails here until the reference follows.
  test "documents the owner's trips, their tools and the sentences their refusals say" do
    body = File.read!(self_knowledge_path())
    reference = "trips" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    for tool <- ["trip_read", "trip_edit"] do
      assert body =~ "`#{tool}`"
      assert reference =~ "`#{tool}`"
    end

    assert body =~ ~s{skill_view(name: "self-knowledge", file: "trips")}

    for sentence <- [
          TripRegistry.describe_error(:too_many_lookups),
          TripRegistry.describe_error(:unknown_place_link),
          TripRegistry.describe_error({:trip_full, "Varonne"}),
          TripRegistry.describe_error({:last_day, "Varonne"}),
          TripRegistry.describe_error(:too_many_ops),
          TripRegistry.describe_error({:place_conflict, 7, 2, 3}),
          TripRegistry.describe_error(:day_move_conflict),
          TripLookup.offered_heading(:no_anchor),
          PluginRegistry.reserved_name_sentence("trip")
        ] do
      assert reference =~ sentence
    end

    # D9: after outside content every trip op runs, so no refusal or wait is told.
    refute reference =~ "can only add stops"
    refute reference =~ "waits for the owner"
    refute body =~ "rests on a search waits"
  end

  # Reply chips: the body names the tool among the channel tools, and the
  # phone's and the computer chat's references say where it is offered and
  # what the owner sees: an app of either kind that names `choices`.
  test "documents reply chips and the one place they are offered" do
    body = File.read!(self_knowledge_path())
    reference = "mobile" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    companion = "companion" |> reference_path() |> File.read!() |> squash()

    assert body =~ "`offer_replies`"
    refute body =~ "offered only on a turn from a phone app"

    for text <- [reference, companion] do
      assert text =~ "`offer_replies`"
      assert text =~ "names `choices` in its hello"
      refute text =~ "The Mac, a phone app that names none"
    end
  end

  # An answer whose reply only repeats how its card ended: an app may hide
  # it once its card shows the end, except Always allow's reply to an answer
  # sent elsewhere, the one place it may learn the question is switched off;
  # and no phone is pushed for it.
  test "documents which answer replies an app may hide, and that none is pushed" do
    mobile = "mobile" |> reference_path() |> File.read!() |> squash()
    companion = "companion" |> reference_path() |> File.read!() |> squash()

    for reference <- [mobile, companion] do
      assert reference =~ "may hide the reply once the card shows it ended"
      assert reference =~ "ended approved after an answer sent from elsewhere"
    end

    assert mobile =~ "A reply that only repeats how an approval card ended notifies nobody"
  end

  # Email drafts: the body names the tool, apart from the channel tools that
  # run one a step, and the phone's and the computer chat's references say
  # where it is offered, a mail plugin or none, that it sends nothing, and
  # what every other reader reads.
  test "documents email drafts, where they are offered and that they send nothing" do
    body = File.read!(self_knowledge_path())
    reference = "mobile" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    companion = "companion" |> reference_path() |> File.read!() |> squash()

    assert body =~ "`email_draft`"
    refute body =~ ~r/Only ONE channel tool \([^)]*email_draft/
    refute body =~ "offered only on a turn from a phone app"

    # A mailbox is needed only to send: drafting is offered with none, and
    # the skill says only what the engine knows, that no mail plugin is
    # ready, never that Fermix cannot send.
    for text <- [squash(body), reference, companion] do
      refute text =~ "while Gmail or AgentMail is connected"
      assert text =~ "with no mail plugin ready"
      refute text =~ "cannot send"
    end

    for text <- [reference, companion] do
      assert text =~ "`email_draft`"
      assert text =~ "names `email_drafts` in its hello"
      assert text =~ "sends nothing"
      assert text =~ "in words"
      refute text =~ "the Mac, a phone app that names none"
    end
  end

  # M94: the phone-call reference's bounds and grants are read from the code,
  # so a changed limit or a newly grantable tool fails here until it follows.
  test "documents phone calls: who can be called, the bounds, the grants and the outcomes" do
    body = File.read!(self_knowledge_path())

    reference =
      "phone_calls" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    assert body =~ "`phone_call`"
    assert body =~ ~s{skill_view(name: "self-knowledge", file: "phone_calls")}

    assert {PhoneCallLimits.max_outstanding_calls(), PhoneCallLimits.max_attempts_per_day()} ==
             {1, 20}

    assert reference =~ "One call at a time, and at most twenty attempts in any 24 hours."

    # The two waits it states, as the bounds the worker reads.
    assert PhoneCallLimits.opening_wait_ms() == 2_000
    assert reference =~ "it greets them after a moment (about two seconds)"
    assert PhoneCallLimits.result_extraction_timeout_ms() == 60_000
    assert reference =~ "up to about a minute after the call ends"
    assert reference =~ "#{PhoneCallLimits.outcome_retention_days()} days"
    assert reference =~ "#{PhoneCallLimits.excerpt_retention_days()} days"

    for tool <- PhoneCallGrants.grantable(), do: assert(reference =~ "`#{tool}`")
    assert reference =~ "only `web_search` and `place_search` can be granted to a call today"

    for fact <- [
          "**Phone calls** section in a settings pane of its own",
          "Never a private individual",
          "toll-free",
          "the US territories",
          "the number takes no incoming calls",
          "the owner has five minutes to confirm it",
          "without leaving a message",
          "The assistant is instructed never to pay",
          "**needs owner**",
          "**unknown**",
          "**verified**",
          "**read**",
          "may or may not have been placed",
          "**termination is unconfirmed**",
          "the owner's own restart of Fermix",
          "An app's restart is refused the same way when the app asks for it with `lifecycle.prepare_restart`",
          "when Fermix looked the number up itself",
          "changes no outcome",
          "each side's last words",
          "for any reason (the model reading it failed",
          "The person called usually speaks first",
          "nothing is said after the goodbyes",
          "the tokens they reported",
          "Unreadable"
        ] do
      assert reference =~ fact
    end

    # Every word the Status row can read, in the engine's own labels.
    for state <- ManagementPhoneCalls.summary_states() do
      label = state |> String.replace("_", " ") |> String.capitalize()
      assert label in ManagementPhoneCalls.sentences(), state
      assert reference =~ label, state
    end

    # The recovery verbs it names are the settings command's own.
    for verb <- [["phone-calls", "recovery"], ["phone-calls", "confirm-ended", "CALL_ID"]] do
      assert reference =~ "`fermix settings #{Enum.join(verb, " ")}`"
      refute match?({:usage, _why}, SettingsArgs.parse(verb)), inspect(verb)
    end
  end

  # M108: the engines, the setting that chooses one and what a Grok call
  # does differently are read from the certified profiles and their
  # transports, so a new engine, model, host or bound fails here until the
  # reference follows.
  test "documents the phone-call engines: the setting, what each needs and what differs" do
    body = File.read!(self_knowledge_path())
    config = File.read!(config_reference_path())

    reference =
      "phone_calls" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    assert body =~ "with GPT-Live (the default) or Grok, the owner's choice"

    for profile <- CarrierProfile.all() do
      assert reference =~ "`#{profile.voice_engine}` (#{profile.engine_name})"
      assert reference =~ "`#{profile.model}`"
      assert config =~ "`#{profile.voice_engine}`, #{profile.engine_name}"
    end

    assert CarrierProfile.default().engine_name == "GPT-Live"
    assert reference =~ "is the default: a home that never chose calls with it"

    # Every place a call dials that a proxy cannot carry, each engine's.
    hosts = [
      URI.parse(PhoneCallSideband.ws_base_url()).host,
      URI.parse(XAIRealtimeClient.ws_base_url()).host,
      CarrierProfile.signalling_address().host,
      GrokCallTransport.stun_address().host
    ]

    for host <- hosts, do: assert(reference =~ "`#{host}`")

    assert :phone_helper_missing in PhoneCallReadiness.reasons()
    assert reference =~ "the phone helper (Grok only: every release build carries it"
    assert reference =~ "`mix fermix.sip_helper`"
    refute reference =~ "no released build carries"
    refute body =~ "no released build carries yet"
    refute reference =~ "No real call has been placed on Grok yet."

    finish =
      Enum.map_join(PhoneCallControls.finish_reasons(), ", ", fn reason ->
        reason |> Atom.to_string() |> String.replace("_", " ")
      end)

    assert reference =~ "(#{finish})"

    # The slot an unresolved call holds, by each profile's own bound, as the
    # report rounds it; Grok's is a placeholder and says so.
    {:ok, grok} = CarrierProfile.for_engine("xai_realtime")
    assert div(PhoneCallLimits.slot_hold_ms(grok) + 59_999, 60_000) == 15
    assert reference =~ "15 minutes from the dial, a placeholder"

    gpt_live_hold = PhoneCallLimits.slot_hold_ms(CarrierProfile.default())
    assert gpt_live_hold > 2 * 3_600_000 and gpt_live_hold < 3 * 3_600_000
    assert reference =~ "a little over two hours from the dial"
  end

  test "the events_reminders reference names every reminder platform and the derived order" do
    reference =
      "events_reminders" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    [_sentence, listed] =
      {:unsupported_delivery_platform, "x"}
      |> TemporalRegistry.describe_error()
      |> String.split("Configure one of: ")

    platforms = listed |> String.trim_trailing(".") |> String.split(", ")
    assert "imessage" in platforms

    {last, init} = platforms |> Enum.map(&platform_name/1) |> List.pop_at(-1)
    assert reference =~ Enum.join(init, ", ") <> " or " <> last

    derived =
      [configured_owners: Map.new(platforms, &{&1, "owner-1"})]
      |> OwnerInbox.derived_candidates()
      |> Enum.map_join(", then ", &platform_name(&1.platform))

    assert derived =~ "iMessage"
    assert reference =~ "(" <> derived <> ")"
  end

  # M76 §4.4: the native host socket is a file in the home like the other
  # sockets, and only the Mac app's engine serves it. Its name is read from the
  # listener, so a rename fails here until the body follows.
  test "the home's file list names the native host socket and who serves it" do
    socket = Path.basename(NativeHostServer.socket_path())

    [home_line] =
      self_knowledge_path()
      |> File.read!()
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "- `FERMIX_HOME` default"))

    assert home_line =~ "`#{socket}` (served only by the Mac app's engine"
  end

  # M76 §4.9, §4.10: whether a reminder can ring on this computer, said where
  # each install's owner looks: the Mac app's Permissions pane and its launch
  # on demand, what a standalone Mac and a system unit cannot do, and the
  # Linux desktop, which needs nothing in its app.
  test "says where a reminder can ring on this computer for each install" do
    read = fn name -> name |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ") end

    for {name, required} <- [
          {"macos_app", "**Notifications**"},
          {"macos_app", "held by Fermix and read by the app itself"},
          {"macos_app", "System Settings > Notifications > Fermix"},
          {"macos_app", "opens Fermix in the background to ring when it is not running"},
          {"service_unit", "cannot ring a reminder or timer on this Mac"},
          {"service_unit", "`fermix migrate-to-app`"},
          {"service_unit", "a `--system` unit has no session bus for the account"},
          {"linux_app", "desktop notification the daemon posts itself"},
          {"linux_app", "while a desktop session is running"}
        ] do
      assert read.(name) =~ required, "the #{name} reference does not say #{required}"
    end
  end

  # M34 §4 changes what a whole family of CLI verbs does on an app-managed
  # engine, so the always-loaded body — not only the reference — has to name the
  # mode, the surface the app drives it over, each hand-off, and the migration
  # verb. A body that only says "several verbs behave differently" cannot answer
  # "why did `fermix upgrade` open a window".
  test "documents app-managed macOS mode, its management surface, and migrate-to-app" do
    body = File.read!(self_knowledge_path())
    paragraph = app_managed_paragraph()

    assert paragraph != "", "self-knowledge never mentions the app-managed macOS engine"
    assert body =~ ~s(file: "macos_app")

    for required <- [
          "management protocol",
          "daemon.sock",
          "fermix://",
          "fermix migrate-to-app",
          "not-applicable",
          "Enable/Disable background service",
          "service install|uninstall",
          "exit non-zero"
        ] do
      assert paragraph =~ required, "app-managed self-knowledge does not mention #{required}"
    end
  end

  # The reference carries the per-verb detail. Assert the three verb families
  # M34 §4 splits the CLI into are each named there, plus the one promise every
  # path in that section makes.
  test "the macos_app reference names every app-managed verb family and the home promise" do
    reference = File.read!(macos_app_reference_path())

    for required <- [
          "fermix start",
          "fermix stop",
          "fermix service install",
          "fermix setup",
          "fermix upgrade",
          "fermix uninstall",
          "fermix status",
          "fermix doctor",
          "fermix logs",
          "fermix migrate-to-app",
          "brew install --cask"
        ] do
      assert reference =~ required, "macos_app reference does not mention #{required}"
    end

    assert reference =~ "never deletes a Fermix home" or
             reference =~ "ever deletes a Fermix home"
  end

  # Production Fermix on a Mac is the app, which ships no `fermix` command, so
  # an owner asking "how do I set up / update you?" must get the app's own
  # labels. Each label below is a control a correct answer cannot do without.
  # The refutation keeps the skill naming an app by its labels and id, never by a
  # package or binary name: the name first belonged to a withdrawn companion
  # package, and the Linux app's own package is called the desktop app's package.
  test "answers a Mac app owner with the app's own controls" do
    body = File.read!(self_knowledge_path())
    reference = File.read!(macos_app_reference_path())

    assert body =~ "Check for Updates…"

    for label <- [
          "Set up Fermix",
          "Open Login Items settings",
          "Connect your AI",
          "Verify and save",
          "Use as primary",
          "Restart Fermix…",
          "Check for Updates…",
          "Reload settings from disk"
        ] do
      assert reference =~ label, "macos_app reference does not name #{label}"
    end

    for text <- [body, reference, File.read!(service_unit_reference_path())] do
      refute text =~ "fermix-desktop"
    end
  end

  # Voice, computer use, the notetaker and the sandbox are settings panes on a
  # Mac, so "how do I turn it on?" needs the pane. The refutation names a
  # withdrawn artifact: the voice companion ships inside the Fermix app, not
  # as a separate FermixPet app.
  test "sends a Mac app owner to the pane for each desktop feature" do
    body = File.read!(self_knowledge_path())

    for pane <- [
          "Settings > Voice",
          "Settings > Computer",
          "Settings > Meetings",
          "Settings > Sandbox"
        ] do
      assert body =~ pane, "self-knowledge body does not name #{pane}"
    end

    for text <- [
          body,
          File.read!(reference_path("voice")),
          File.read!(reference_path("computer_use"))
        ] do
      refute text =~ "FermixPet"
    end
  end

  # The Linux helper reads controls through the accessibility bus on X11 and
  # Wayland, and drives GNOME Wayland's pixels through the desktop portal. The
  # self-reference says so, and never again that Linux is pixels only or that
  # Wayland input does not work.
  test "says what computer use offers on Linux" do
    body = File.read!(self_knowledge_path())
    reference = File.read!(reference_path("computer_use"))

    for text <- [body, reference] do
      refute text =~ "pixels only"
      refute text =~ "XTEST only"
      assert text =~ "desktop portal"
    end

    for required <- ["accessibility bus", "asks the person on first use", "controls only"] do
      assert reference =~ required, "the computer_use reference does not say #{required}"
    end
  end

  # A window binds on macOS and on Linux under X11, where the helper's own badge
  # stands in for the Mac panel; never on Wayland. The refusal for a window that
  # cannot be proven the one bound is real again, and the doctor bullet is not
  # filed under macOS.
  test "says where a window can be bound" do
    body = File.read!(self_knowledge_path())
    reference = File.read!(reference_path("computer_use"))
    [_before, window] = String.split(reference, "## Work inside one window", parts: 2)
    [window | _rest] = String.split(window, "\n## ", parts: 2)
    [_before, mac] = String.split(reference, "## Permissions and identity (macOS)", parts: 2)
    [mac | _rest] = String.split(mac, "\n## ", parts: 2)

    assert body =~ "Linux under X11, never Wayland"

    for required <- ["Linux under X11", "never on Wayland", "badge"] do
      assert window =~ required, "the window binding section does not say #{required}"
    end

    refute window =~ ~r/\A \(experimental, off by default, macOS\)/
    assert reference =~ "a window that cannot be proven to be the one bound"
    refute mac =~ "`fermix doctor`"
    assert reference =~ "`fermix doctor`'s `computer use` row"
  end

  # GPT-Live has no noise or echo settings, so "why does it hear my keyboard or
  # its own voice?" is answered by the Mac's voice processing and the daemon's
  # echo window, and a Linux client has to bring its own.
  test "documents where a call's noise and echo are handled" do
    reference = File.read!(reference_path("voice"))

    for required <- [
          "GPT-Live takes no noise, echo or voice-detection settings",
          "echo cancellation, noise suppression",
          "in the 2 s after it",
          "Headphones avoid echo",
          "A Linux client must cancel echo"
        ] do
      assert reference =~ required, "the voice reference does not say #{required}"
    end
  end

  # M87 Phase 2: "can you see what I'm holding up?" on a phone call is answered
  # by the agent from the camera's newest frame, never by the voice, and the
  # owner can turn the sharing off.
  test "documents a phone call's camera" do
    reference = File.read!(reference_path("voice"))

    for required <- [
          "`camera_share`",
          "The voice itself sees nothing",
          "newest picture",
          "no picture is kept"
        ] do
      assert reference =~ required, "the voice reference does not say #{required}"
    end

    refute reference =~ "No camera yet"
  end

  # M117 Stage 2: a call from the Mac shows the agent its camera or its screen
  # on GPT-Live and Grok alike, so "can you see my screen?" on a task-engine
  # call is not answered with "this engine cannot watch the screen".
  test "documents a Mac call's camera and screen on both task engines" do
    reference = File.read!(reference_path("voice"))

    for required <- ["**Share your screen**", "one at a time", "No move changes"] do
      assert reference =~ required, "the voice reference does not say #{required}"
    end

    for stale <- [
          "this engine cannot watch the screen",
          "under Grok it is off",
          "Share the Mac's screen"
        ] do
      refute reference =~ stale, "the voice reference still says #{stale}"
    end
  end

  # M119: a call from the Mac offers window control, so "can you work in that
  # window?" is answered with the picker, where it is offered and what ends
  # it, every reason the app can show being one the reference explains.
  test "documents window control in a call from the Mac" do
    voice = File.read!(reference_path("voice"))
    computer_use = File.read!(reference_path("computer_use"))
    [_before, section] = String.split(computer_use, "## Window control in a voice call", parts: 2)

    for reason <- WindowControl.reasons() do
      assert voice =~ "`#{reason}`", "the voice reference does not explain #{reason}"
    end

    for required <- ["**Window control from the Mac**", "**End window control**", "at most 40"] do
      assert voice =~ required, "the voice reference does not say #{required}"
    end

    assert voice =~ "no window control"
    assert section =~ ~s(file: "voice"), "the computer_use section does not point at voice"
    assert section =~ "not `strict`"
    assert File.read!(self_knowledge_path()) =~ "window control"
  end

  # M119 S2b: while a call controls a window, a task it hands over is a
  # change in that window, read by Fermix itself, and anything else waits,
  # so "why didn't you send the file while you had my window?" has an answer.
  # S6b: a planner model the owner chose may read what Fermix could not; it
  # is None by default, which the reference says.
  test "says what a task does while a call controls a window" do
    voice = File.read!(reference_path("voice"))
    computer_use = File.read!(reference_path("computer_use"))
    [_before, picker] = String.split(voice, "**Window control from the Mac**", parts: 2)
    [picker | _rest] = String.split(picker, "\n- ", parts: 2)
    [_before, section] = String.split(computer_use, "## Window control in a voice call", parts: 2)

    refute voice =~ "runs as any other task does, not confined to that window"

    # The planner model list is no longer empty, so no self-knowledge text may
    # tell the owner that none can be chosen.
    for {name, text} <- [
          {"SKILL.md", File.read!(self_knowledge_path())},
          {"voice", voice},
          {"computer_use", computer_use}
        ] do
      refute text =~ ~r/none (is )?offered yet|none has passed yet/i,
             "the #{name} self-knowledge still says no planner model is offered"
    end

    for required <- [
          "checkbox",
          "section",
          "read by Fermix itself",
          "**Planner model**",
          "until window control ends"
        ] do
      assert picker =~ required, "the voice reference's window control does not say #{required}"
    end

    assert picker =~ "cancelled", "the voice reference does not say what ends a window task"
    assert section =~ "read by Fermix itself"

    for required <- [
          "**Planner model**",
          "None by default",
          "at most once per task",
          "Fermix's planner benchmark"
        ] do
      assert section =~ required, "the computer_use reference does not say #{required}"
    end

    assert File.read!(self_knowledge_path()) =~ "only that window's"
  end

  # After the first provider, the primary moves only by an explicit action; a
  # self-reference that says saving a provider promotes it sends an owner to
  # the wrong control.
  test "names the explicit action that changes the primary provider" do
    body = File.read!(self_knowledge_path())
    reference = File.read!(providers_reference_path())

    for text <- [body, reference] do
      assert text =~ "Use as primary"
      assert text =~ "Set primary"
    end
  end

  # No repository serves the packages, so the family commands `fermix upgrade`
  # prints find nothing. An agent asked "how do I update you?" on a packaged
  # host must not stop at `apt upgrade`. The desktop app's own package carries
  # the engine and replaces the engine-only one, so on its host the app updates
  # both and the installer is not the answer.
  test "documents the Linux package installer, and that running it again is the update" do
    paragraph = service_paragraph()
    reference = File.read!(service_unit_reference_path())

    assert paragraph =~ "curl -fsSL https://fermix.ai/install | sh"
    assert paragraph =~ "fermix restart"
    assert paragraph =~ "until a repository is published"
    assert paragraph =~ "the desktop app's own package is updated by the app instead"

    for required <- [
          "curl -fsSL https://fermix.ai/install | sh",
          "sha256",
          "cosign",
          "`apt`, `dnf` or `zypper`",
          "--standalone",
          "not a repository",
          "Until a repository is published, those lines find nothing",
          "fermix restart",
          "the desktop app's own package: the app's **Check for Updates…**",
          "A host with the Fermix desktop app's own package is the exception"
        ] do
      assert reference =~ required, "service_unit reference does not mention #{required}"
    end
  end

  # "How do I connect Telegram?" needs the values, where each comes from, where
  # it is entered and what to send first; the always-loaded body keeps the
  # roster, the owner rule and one loader, and the reference carries the rest.
  # Each required string is a vendor step or a Fermix key a correct answer
  # cannot do without, not a phrasing.
  test "documents how to connect each chat channel, from its values to the first message" do
    paragraph = channels_paragraph()
    reference = channel_setup_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    assert paragraph != "", "self-knowledge never lists the chat channels"
    assert paragraph =~ ~s(file: "channel_setup")
    assert paragraph =~ "owner_user_id"

    for required <- [
          # Telegram
          "@BotFather",
          "/newbot",
          "@userinfobot",
          "/start",
          # Discord
          "Message Content Intent",
          "Interactions Endpoint URL",
          "Copy User ID",
          # Slack
          "xoxb-",
          "Signing Secret",
          "/webhook/slack",
          "app_mention",
          "message.im",
          # WhatsApp
          "/webhook/whatsapp",
          "Verify and save",
          "Phone number ID",
          # Signal
          "signal-cli",
          # Where the values go and who may talk
          "Settings > Channels",
          "Restart to apply",
          "Apply & restart",
          "--telegram-owner-user-id",
          "owner_user_id",
          "allowed_user_ids",
          "allowed_sender_ids",
          "command_allowlist",
          "/whoami"
        ] do
      assert reference =~ required, "channel_setup reference does not mention #{required}"
    end
  end

  # M97 §6.4: once the home runs on a server, a Mac's Messages carry its
  # iMessage. "Can you still text me?" and "what if the Mac sleeps?" are
  # answered only if the reference names the carrier, the away state and the
  # policy that stays on the Mac. Each string is a key, a readiness key or a
  # section name, not a phrasing.
  test "documents iMessage through a Mac: the bridge, away, and the policy kept on the Mac" do
    computers = "computers" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    setup = channel_setup_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    for required <- [
          "## iMessage through a Mac",
          "`imessage`",
          "one Messages bridge",
          "**away**",
          "`policy.set`",
          "500",
          "20 MiB",
          "channel:imessage:away",
          "channel:imessage:carrier",
          "channel:imessage:conflict",
          "[fermix_channels.imessage]"
        ] do
      assert computers =~ required, "computers reference does not mention #{required}"
    end

    assert setup =~ "*iMessage through a Mac*"
    refute setup =~ "There is no remote-Mac mode"
    refute computers =~ "screen and Messages of a computer are listed but not used"
  end

  # iMessage is the one channel whose setup is macOS permissions rather than
  # platform credentials, and the one that refuses Linux outright, so "how do I
  # connect iMessage?" and "why is it silent?" are answered only if the grants,
  # the recipient confirmation and the probe fields are named. Each string is a
  # pane, a key, a probe field or a doctor row, not a phrasing.
  test "documents iMessage: its permissions, the recipient confirmation and the Mac-only rule" do
    paragraph = channels_paragraph()
    reference = channel_setup_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    presentation = "channel_presentation" |> reference_path() |> File.read!()

    for required <- ["iMessage", "Fermix Messages", "Full Disk Access", "Automation"] do
      assert paragraph =~ required, "the Channels paragraph does not mention #{required}"
    end

    for required <- [
          "## iMessage",
          "Fermix Messages",
          "Full Disk Access",
          "Messages data",
          "Messages automation",
          "Awaiting confirmation",
          "Confirm…",
          "separate Apple ID",
          "Sign Messages in with a separate Apple ID for Fermix",
          "[fermix_channels.imessage]",
          "allowed_sender_ids",
          "full_disk_access",
          "user_session",
          "signed_in",
          "policy_matches_config",
          "imessage_helper",
          "imessage_permissions",
          "Linux"
        ] do
      assert reference =~ required, "channel_setup reference does not mention #{required}"
    end

    # The account is derived by the helper, never chosen: no surface names a
    # posture setting any more.
    for gone <- ["--imessage-posture", "posture =", "own_account"] do
      refute reference =~ gone, "channel_setup reference still names #{gone}"
      refute paragraph =~ gone, "the Channels paragraph still names #{gone}"
    end

    assert presentation =~ "iMessage"
  end

  # Website sign-in (M84) is Mac-only and pane-only, and "can you log in for
  # me?" is answered only if the agent knows where the owner adds a login and
  # that it never asks for a password. Each string is a pane, a code, an
  # argument or a boundary word, not a phrasing.
  test "documents website sign-in: where logins are added, where it works, and no passwords" do
    body = File.read!(self_knowledge_path())
    reference = "browser" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    for required <- ["Settings > Browser > Website logins", "after the owner approves"] do
      assert body =~ required, "the Web line does not mention #{required}"
    end

    for required <- [
          "## Signing in to websites",
          "Settings > Browser > Website logins",
          ~s(`kind: "sign_in"`),
          "`username_ref`",
          "`password_ref`",
          "keychain",
          "only in the Fermix app's own browser pane",
          "`sign_in_pane_only`",
          "`sign_in_no_login`",
          "a subdomain of it",
          "the approval names both",
          "never asks for the password in the chat",
          "`sign_in_store_unavailable`",
          "Linux",
          "`submit: true`"
        ] do
      assert reference =~ required, "browser reference does not mention #{required}"
    end

    refute reference =~ "it does not submit the form"
  end

  # An Always On server is set up with the regular installer's --always-on,
  # which runs the release's own server script; no other address serves it.
  test "documents the Always On server command as the regular installer's --always-on" do
    home = "home" |> reference_path() |> File.read!() |> squash()
    service = service_unit_reference_path() |> File.read!() |> squash()

    assert home =~ "`curl -fsSL https://fermix.ai/install | sudo sh -s -- --always-on`"

    assert home =~
             "`curl -fsSL https://fermix.ai/install | sudo sh -s -- --always-on --version X`"

    assert service =~ "`--always-on`"

    for text <- [home, service] do
      refute text =~ ~r{fermix\.ai/always-on}
    end
  end

  # M75 L20: an Always On server keeps the bodies of its traces about a day,
  # said in one wording (`window/0`) wherever the docs give it, and the owner is
  # told plainly what lives on the server, for how long, and that its hosting
  # provider can read the disk. The body fields come from `Trace.body_keys/0`,
  # so a body added there and not named here fails. Each string is a file, a
  # field, a bound or a boundary word, not a phrasing.
  test "documents what an Always On server keeps, for how long, and who can read it" do
    body = File.read!(self_knowledge_path())
    observability = "observability" |> reference_path() |> File.read!() |> squash()
    home = "home" |> reference_path() |> File.read!() |> squash()

    assert body =~ "on an Always On server the prompts, replies and tool bodies #{window()}"

    fields = Enum.map(Trace.body_keys(), &"`#{&1}`")

    for required <-
          ["`<type>.bodies.jsonl`", window(), "14 days", "no Fermix app"] ++
            fields do
      assert observability =~ required, "observability reference does not mention #{required}"
    end

    for required <- [
          "What lives on the server, and for how long",
          "`memory.db`",
          "the secret files",
          "browser profile",
          "kept #{window()} on a server",
          "14 days and at most 1 GiB",
          "no disk encryption",
          "can technically read the server's disk",
          "two-factor sign-in",
          "snapshots to the recovery key"
        ] do
      assert home =~ required, "home reference does not mention #{required}"
    end

    refute home =~ "the owner encrypts the disk"
  end

  defp squash(text), do: String.replace(text, ~r/\s+/, " ")

  defp window, do: "about a day (through the previous UTC day)"

  # Every build has cues, off until the owner turns them on, so the owner must
  # be told the switch and sent to the surfaces that really configure it:
  # settings for sources and mandates (the setup page's Cues tab, its Approve
  # button, the Mac app's Cues pane, and `fermix settings` without a browser),
  # the Tailscale command that puts a webhook on Funnel, and chat for watchers,
  # and told where a proposal can be answered (a chat, the Fermix app's card,
  # the Linux app). Each string is a key, a command, a tool, a control or a
  # boundary word, not a phrasing. No sentence may still say a release lacks them.
  test "documents cues: the off-by-default switch, the boundaries and every surface" do
    body = File.read!(self_knowledge_path())
    paragraph = cues_paragraph()
    # The reference is hard-wrapped in places; a phrase may span a line break.
    reference = "cues" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    assert body =~ ~s(file: "cues")

    for required <- [
          "[fermix_core.cues] enabled = true",
          "off by default",
          "Signal",
          "Cues pane",
          "keywords to listen for",
          "Screen",
          "Keyword match",
          "Decision model"
        ] do
      assert paragraph =~ required, "the Cues paragraph does not mention #{required}"
    end

    # Under Decision model every item is checked by meaning, so the keywords are
    # not what an item must contain to be judged.
    refute paragraph =~ "must contain to be judged"

    for required <- [
          "[fermix_core.cues] enabled = true",
          "Off by default",
          "restart",
          "At a time",
          "On a date",
          "Signal",
          "local_push",
          "/cues/v1/<ref>",
          "Authorization: Bearer",
          "github",
          "application/json",
          "Generate URL",
          "fermix settings secret set cue_source:",
          "tailscale funnel --bg --set-path=",
          "tailscale funnel --https=443",
          "New token",
          "manage_watcher",
          "list_cues",
          "cue_history",
          "filter_model",
          "[fermix_core.cues] screen",
          "Keyword match",
          "Decision model",
          "listen_for",
          "needs_update",
          "drop_key",
          "stream_counts",
          "unmatched",
          "daily_cap",
          "drop",
          "pass",
          "task_notes",
          "[fermix_core.cues.mandates.<name>]",
          "approve",
          "auto",
          "pin_args",
          "validator",
          "Approve",
          "/confirm",
          "/deny",
          "mandates_enabled",
          "Cues tab",
          "Cues pane",
          "Copy URL",
          "Confirm",
          "Linux app",
          "Only the owner can change cues",
          # Follow-ups (M60_WATCHER_CODING_RUNS.md): the field, its verbs, the
          # boundary with the task, readiness, asking first and Always allow
          # with how it is taken back, the switch and cards.
          "follow_up",
          "stop_follow_up",
          "run_follow_up",
          "coding_agent",
          "Fermix hands the follow-up nothing from the item",
          "held",
          "Ask first",
          "Always allow",
          "always_allow: false",
          "Ask first again",
          "/always",
          "Let watchers act",
          "runs when watcher <name> passes an item",
          "Run \"<name>\"?",
          "Run <tool> for <watcher>?"
        ] do
      assert reference =~ required, "cues self-knowledge does not mention #{required}"
    end

    jobs = "jobs" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    for required <- [
          "kind `watcher`",
          "runs when watcher <name> passes an item",
          "file: \"cues\""
        ] do
      assert jobs =~ required, "jobs self-knowledge does not mention #{required}"
    end

    # The Linux app's Chat draws a task's proposal as a card answered in place.
    assert reference =~ "The Linux app's Chat shows it as a card with **Deny** and **Confirm**"

    for gone <- [
          "Development builds only",
          "development daemon",
          "no published release",
          "The Linux app shows no proposal card"
        ] do
      refute paragraph =~ gone, "the Cues paragraph still says #{gone}"
      refute reference =~ gone, "cues self-knowledge still says #{gone}"
    end

    # The self-reference carries no version numbers (AGENTS.md); an address such
    # as 127.0.0.1 is not one.
    refute reference =~ ~r/(?<![\d.])v?\d+\.\d+\.\d+(?![\d.])/
  end

  # M106 §8, D3, D9, D12 (stage S6): where Fermix reaches the owner, and the
  # heal's message and card in the Fermix app, as the agent reads them.
  test "the owner's inbox puts the app first while a phone is paired, and the app shows a card" do
    jobs = "jobs" |> reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    setup = channel_setup_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")
    mobile = mobile_reference_path() |> File.read!() |> String.replace(~r/\s+/, " ")

    for reference <- [jobs, setup] do
      assert reference =~ "the Fermix app while a phone is paired"
      assert reference =~ "or on an Always On server with a computer linked to it"
    end

    assert jobs =~ "In the Fermix app the message is a row in the chat"
    assert jobs =~ "sent again whenever the app reconnects, after a restart too"
    refute jobs =~ "The Fermix apps do not show a proposal's card yet."
    assert setup =~ "A watcher's proposal never goes to the app's chat"
    assert mobile =~ "goes to the Mac and the phones alike"
  end

  defp cues_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n## ")
    |> Enum.filter(&String.starts_with?(&1, "Cues & watchers"))
    |> Enum.join("\n")
  end

  defp channels_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n\n")
    |> Enum.filter(&String.starts_with?(&1, "Channels:"))
    |> Enum.join("\n\n")
  end

  defp channel_setup_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/channel_setup.md", __DIR__)
  end

  defp service_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "- Service:"))
    |> Enum.join("\n")
  end

  defp config_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/config.md", __DIR__)
  end

  defp providers_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/providers.md", __DIR__)
  end

  defp service_unit_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/service_unit.md", __DIR__)
  end

  defp install_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n\n")
    |> Enum.filter(&String.contains?(&1, "installs three ways"))
    |> Enum.join("\n\n")
  end

  # A reminder platform's name as people write it; a new one fails loud here.
  defp platform_name(platform) do
    Map.fetch!(
      %{
        "telegram" => "Telegram",
        "slack" => "Slack",
        "discord" => "Discord",
        "signal" => "Signal",
        "whatsapp" => "WhatsApp",
        "imessage" => "iMessage",
        "computer" => "this computer"
      },
      platform
    )
  end

  defp app_managed_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n\n")
    |> Enum.flat_map(&String.split(&1, "\n"))
    |> Enum.filter(&String.contains?(&1, "Fermix.app-managed"))
    |> Enum.join("\n")
  end

  defp macos_app_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/macos_app.md", __DIR__)
  end

  defp mobile_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n\n")
    |> Enum.filter(&String.contains?(&1, "Mobile companion"))
    |> Enum.join("\n\n")
  end

  defp acp_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n\n")
    |> Enum.filter(&String.contains?(&1, "ACP"))
    |> Enum.join("\n\n")
  end

  defp self_knowledge_path,
    do: Path.expand("../../../priv/skills/self_knowledge/SKILL.md", __DIR__)

  defp companion_paragraph do
    self_knowledge_path()
    |> File.read!()
    |> String.split("\n\n")
    |> Enum.filter(&String.contains?(&1, "Companion chat socket"))
    |> Enum.join("\n\n")
  end

  defp companion_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/companion.md", __DIR__)
  end

  defp mobile_reference_path do
    Path.expand("../../../priv/skills/self_knowledge/references/mobile.md", __DIR__)
  end

  defp reference_path(name) do
    Path.expand("../../../priv/skills/self_knowledge/references/#{name}.md", __DIR__)
  end

  test "interactive Code and delegated coding have separate guidance and machine permissions" do
    body = File.read!(self_knowledge_path())
    assert body =~ ~s(file: "code_sessions")
    assert body =~ "coding_brief"
    sessions = File.read!(reference_path("code_sessions"))
    assert sessions =~ "Allow coding from chat and jobs"
    assert sessions =~ "## Project status"
    assert sessions =~ "coding_brief"
    refute body <> sessions =~ "ummaries can"
    refute sessions =~ "Share project summaries"
    assert body =~ "Code sessions on one computer can message each other"
    for tool <- ~w(list_sessions message_session), do: assert(sessions =~ tool)
    assert sessions =~ "Steer"

    # The setting the recaps replaced is named nowhere.
    for name <- ~w(config coding_harness),
        do: refute(File.read!(reference_path(name)) =~ "code_briefs")
  end

  test "documents the switch for what Claude Code asks in a terminal" do
    [_before, rest] =
      String.split(File.read!(reference_path("code_sessions")), "## Approvals Claude Code asks")

    [section | _after] = String.split(rest, "\n## ")
    # The row by the name its owner reads, which the config reference has too.
    %{"label" => label} = TerminalRequests.row("Mac", terminal_requests: {:error, :not_running})

    for required <- [
          label,
          "off until the owner turns it on",
          "installs one small plugin into Claude Code",
          "**Allow once** and **Deny**",
          "the plan it wants to start",
          "a question it asks",
          "**Approve plan**",
          "where Claude Code itself suggests a rule",
          "has not confirmed the answer yet",
          "Codex in a terminal is not covered",
          "not yet for a terminal on a linked computer",
          "install the package `curl`"
        ],
        do: assert(section =~ required)

    assert File.read!(config_reference_path()) =~ label
    assert File.read!(self_knowledge_path()) =~ label
  end

  # The row of the harness's settings and the section on `machine.toml` each
  # name the keys that are one computer's own.
  test "names each harness key that is this computer's own, twice" do
    config = File.read!(config_reference_path())

    for key <- HarnessConfig.machine_keys() do
      named = config |> String.split("`#{key}`") |> length()
      assert named >= 3, "config self-knowledge does not name #{key} in both places"
    end
  end

  test "stays decomposed: main body has headroom, references are bounded, pointers resolve" do
    core = Path.expand("../../../priv/skills", __DIR__)
    refs_dir = Path.join([core, "self_knowledge", "references"])

    local =
      Path.join(
        System.tmp_dir!(),
        "fermix-self-knowledge-shape-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(local)
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(local) end)

    registry =
      start_supervised!(
        {SkillRegistry,
         name: :"self_knowledge_shape_#{System.unique_integer([:positive])}",
         skills_dir: local,
         core_dir: core,
         plugin_skill_dirs: [],
         seed_defaults: false},
        id: :"self_knowledge_shape_child_#{System.unique_integer([:positive])}"
      )

    assert {:ok, definition} = SkillRegistry.load(registry, "self-knowledge")
    body = definition.system_prompt

    # The on-demand skill_view ceiling is 65_536; keep real headroom so the next
    # edit has room instead of squeaking under the limit.
    assert byte_size(body) < 60_000

    # Every reference is itself individually under the same on-demand ceiling.
    ref_files = refs_dir |> Path.join("*.md") |> Path.wildcard()
    assert ref_files != []

    for ref <- ref_files do
      assert byte_size(File.read!(ref)) < 65_536, "reference too large: #{ref}"
    end

    # Every `file:` pointer named in the main body resolves to a real reference.
    # The lookbehind is load-bearing: `profile: "selected_tab"` ends in `file:`
    # and is an ordinary thing to write in the body, so without it an argument
    # name reads as a dangling pointer.
    pointers =
      ~r/(?<![a-z_])file:\s*"([a-z0-9_]+)"/
      |> Regex.scan(body)
      |> Enum.map(fn [_, name] -> name end)
      |> Enum.uniq()

    assert pointers != []

    for name <- pointers do
      assert File.exists?(Path.join(refs_dir, name <> ".md")),
             "dangling reference pointer in main body: #{name}"
    end

    # Each externalized feature keeps a stub + loader in the main body.
    for name <- ~w(coding_harness companion computer_use mobile plugins voice) do
      assert body =~ ~s(file: "#{name}"), "missing stub loader for #{name}"
    end

    # The other half of that invariant, derived from the live reference
    # directory rather than a hand-maintained list: a reference the body never
    # offers is unreachable detail, and decomposing a section without leaving a
    # loader behind is exactly how it goes missing.
    for ref <- ref_files do
      name = Path.basename(ref, ".md")
      assert name in pointers, "reference with no loader in the main body: #{name}"
    end
  end
end
