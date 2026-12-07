defmodule FermixCore.Prompt.RuntimeSections do
  @moduledoc """
  Builds generated runtime prompt sections.

  These sections describe live tool and skill state. They stay generated so
  bootstrap files do not need to duplicate runtime-derived capabilities.
  """

  alias FermixCore.Agents.AgentDefinition
  alias FermixCore.Capabilities.Deferral
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerUse.Reach
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.HostFacts
  alias FermixCore.Kept.Access, as: KeptAccess
  alias FermixCore.OpenLoops.Config, as: OpenLoopsConfig
  alias FermixCore.Tools.PlaceSearch
  alias FermixCore.Tools.VoiceCallContext

  @type skill :: AgentDefinition.t()

  @catalog_max_bytes 16_384

  @category_order [
    :file,
    :web,
    :media,
    :computer,
    :git,
    :scheduling,
    :memory,
    :delegation,
    :harness,
    :skill_admin,
    :config,
    :delivery,
    :channel,
    :system
  ]
  @category_labels %{
    file: "File & Code",
    web: "Web",
    media: "Media Generation",
    computer: "Computer Use",
    git: "Git",
    scheduling: "Scheduling",
    memory: "Memory",
    delegation: "Delegation",
    harness: "Coding Harness",
    skill_admin: "Skill Admin",
    config: "Configuration",
    delivery: "Delivery",
    channel: "Channel",
    system: "System"
  }

  @doc """
  Render order for capability categories: the order the built-in catalog
  groups them in. Public so a second capability renderer (the Live voice
  frontend's `Realtime.LivePrompt`) groups by the same vocabulary instead of
  keeping a second copy of this list that drifts from it.
  """
  @spec category_order() :: [atom()]
  def category_order, do: @category_order

  @doc """
  Display label for a capability category. Public for the same reason as
  `category_order/0`; an unmapped category titleizes.
  """
  @spec category_label(atom()) :: String.t()
  def category_label(category) when is_atom(category) do
    Map.get(@category_labels, category, titleize(category))
  end

  @spec build([skill()], keyword()) :: String.t()
  def build(available_skills, opts \\ []) when is_list(available_skills) and is_list(opts) do
    trust = Keyword.get(opts, :trust, :operator)

    [
      this_fermix(trust),
      runtime_contract(trust),
      sub_agent_orchestration(opts),
      capability_summary_from_opts(opts),
      plugin_index_from_opts(opts),
      skill_catalog(available_skills, trust)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  @doc """
  The runtime section of a turn that may only write its reply
  (`Agents.RuntimeContext.reply_only_profile/1`): it has no tools, and says so
  where every other turn's section says how to use them.
  """
  @spec reply_only() :: String.t()
  def reply_only do
    """
    ## Runtime Contract
    - This turn has no tools: it can only write its reply. Nothing can be looked up, sent, changed or started from it.
    - When something should happen next, say what it is and ask. Doing it is the owner's own new request, which their next message makes.
    """
    |> String.trim()
  end

  # Which Fermix this is and the machine it runs on (M76 §4.2), read once at
  # boot. It leads the Runtime Contract, whose rules name the OS they hold on
  # (`open -a`, AppleScript on macOS), so the model reads the machine first.
  # It is the owner's install, OS version and architecture, so a guest's
  # profile carries none, as a guest turn carries none of the owner's memory.
  defp this_fermix(:operator), do: HostFacts.prompt_section()
  defp this_fermix(:guest), do: nil

  defp capability_summary_from_opts(opts) do
    case Keyword.fetch(opts, :capabilities) do
      {:ok, capabilities} -> format_capability_summary_or_empty(capabilities)
      :error -> capability_summary()
    end
  end

  @spec capability_summary(GenServer.server()) :: String.t()
  def capability_summary(registry \\ CapabilityRegistry) do
    registry
    |> list_builtins()
    |> case do
      [] -> "## Built-in Capability Catalog\n- none registered"
      capabilities -> format_capability_summary(capabilities)
    end
  end

  defp format_capability_summary_or_empty([]),
    do: "## Built-in Capability Catalog\n- none registered"

  defp format_capability_summary_or_empty(capabilities),
    do: format_capability_summary(capabilities)

  # The computer-use lines follow the helper of the machine a call runs on
  # (`ComputerUse.Reach`): this host's, or a computer's the turn can see (M97 §6.4).
  defp runtime_contract(trust) do
    offered = Reach.reading(%{source_trust: trust}).actions

    """
    ## Runtime Contract
    #{deferred_tools_contract()}- Prefer direct Fermix built-ins over shell, curl, grep, computer-use, or external automation when a built-in owns the verb — but `computer_use` is the ONLY tool that acts on the user's OWN live screen; use it when the task is about a page/app/session they already have open (`browser`/`shell` run in their own context and won't touch their screen).
    #{computer_use_rules(offered)}#{background_computer_use_rule(offered)}- Web routing — pick ONE and commit; switch only on a new reason, never rotate through tools for the same goal:
      - If a connected plugin owns the surface (e.g. `github_*` for GitHub, `notion_*` for Notion, `obsidian_*` for the vault, `x_*` for X/Twitter, the Google tools for mail/calendar/drive) use its tools — they hit the real API directly; do NOT open the browser or `web_search` for what they cover. What no listed tool does, or what the service rejects for a reason a retry or a reconnect won't change, is a new reason to switch to `browser` (say why); a hold or refusal from Fermix or the user never is. Any such plugin is listed under Plugins below.
      - `web_search` for a fact with no known URL — anything current, changing, or possibly moved since training (prices, rates, versions, who holds a role, schedules, hours, addresses, news) as well as plain lookups; a confident memory of a mutable fact is still a reason to search.
      - `web_fetch` for the readable text of ONE known URL whose content is in the server HTML.
    #{place_routing_rule()}  - `browser` for JavaScript/dynamic/interactive pages or data only a rendered or driven page exposes (booking flows, seat maps, dashboards, login, forms) — in its OWN browser instance, not the page/app the user has open on screen (for that, `computer_use`).
      - Never shell-scrape a JS-rendered site (`curl`/`urllib`/`requests` return empty or partial markup — a dead end, not a retry). An empty `web_search`/`web_fetch` result on dynamic content is the signal to switch to `browser`, not to rerun the same tool.
    - Drive ONE surface per task: don't restart the same work in the other tool's separate session — wait for a change with the session you're already in (the browser's `act` wait for a page you drive, `computer_use`'s #{screen_wait(offered)} for the host screen). On a single shared page, structure goes through `browser` and #{screen_share(offered)} through `computer_use`: that split is one context, not a switch.
    - Research evidence — when a tool result (`web_search`, `web_fetch`, or any other tool that returns URLs) supplies a fact you state, keep that tool's exact URL in the answer:
      - Put the link right after the claim it supports; a compact `Sources` list at the end is fine when inline links would make the answer unreadable.
      - Link a place you recommend to the page the tool returned for it, and link a discovered image to the image AND its source page — the source page is the attribution, not optional metadata.
      - Use the returned URL exactly as returned: never invent one, never strip a provider redirect token, and never assemble one from anything you read — not a title, a domain, an article or press-release ID, an advisory date, a version number, or a site's known URL pattern. A constructed link is a fabrication even when it happens to resolve.
      - When the exact deep link is not among the tool results, link the page that was returned (the index or listing you actually read) or name the source in words — a URL you never received is not citable.
      - Cite only results you actually used; when a result carried no usable URL, say the lookup was unsourced instead of supplying a plausible-looking link.
      - An answer you did not look up gets no `Sources` section — a ceremonial or empty one is noise.
    - Use `event_store` for deterministic personal reminders, appointments, deadlines, birthdays, anniversaries, and other stored dates whose future action is only to notify the owner.
    - Use `schedule_job` when the future run must reason, call a provider, use tools, inspect changing state, produce a digest, or perform work — recurring work, cron-style requests, periodic checks, digests, watchers, and "run this later" tasks.
    - Defer a delivered reminder with `reminder_snooze` ("snooze that for two hours"); it never edits the event's stored plan — `event_update` does that.
    - A schedule or agenda question ("what do I have coming up?") consults every available calendar surface — `event_list` plus any connected calendar tools — and answers with source attribution; say so when a source was not consulted or was unreachable.
    - Before storing an event a connected calendar likely already tracks, ask whether the owner wants Fermix reminders for it too; two systems reminding twice is a surprise, not a feature.
    - Store high-confidence owner-stated personal events even without the words "remember" or "remind me"; acknowledge the exact event and reminder plan.
    - Ask before storing ambiguous, tentative, hypothetical, quoted, or third-party informational dates.
    - For channel-originated jobs that should report back to the same chat, set `delivery_mode` to `origin`; use `none` only for silent/local jobs.
    - Use `expires_at` for temporary scheduled jobs like "for 2 hours" or "until tomorrow"; keep lifecycle timing out of the job task text.
    #{open_loop_rules(trust)}- Use the Skill Catalog only to decide whether a skill is relevant.
    - Before following a skill, call `skill_view` with the skill name.
    - Do not infer detailed behavior from the description alone.
    - Use supporting files only if the loaded `SKILL.md` asks for them.
    - Use `skill_run` when a specialized skill should execute as a delegated sub-agent.
    """
    |> String.trim()
  end

  # M31 §14.1: `place_search` is the first credential-gated built-in, hidden from
  # the wire whenever its backend in force is not ready (M72 §14.1: Brave's key,
  # or Apple Maps' helper in a build that carries it). The routing rule follows the wire —
  # steering local intent to a tool the model cannot call is the same dead end
  # `harness_when_unusable?/1` removes below. Both ask the tool's one readiness
  # question — but not at the same time:
  # `Advertisement.prepare/2` resolves it per turn, while this section is baked
  # into the per-epoch `RuntimeContext` cache, which a setup save does not
  # invalidate. So a key saved through web setup advertises the tool immediately
  # while the cached prompt still omits this rule, until something else
  # invalidates the epoch. Add-direction only — setup drops empty values, so the
  # key cannot be cleared from that pane — and it self-heals on restart.
  #
  # Rev 4: the near-me path is conversational — the model fills the existing
  # `location` argument from an area the user has shared. That is a model
  # contract, not a tool behavior: `place_search` stays memory-blind (§10.5),
  # which is why the ordering has to live here.
  defp place_routing_rule do
    case PlaceSearch.readiness(%{}) do
      :ok ->
        "  - `place_search` for businesses, landmarks, addresses, and local " <>
          "recommendations; when the user names an area (\"in SoHo\", \"near " <>
          "Alexanderplatz\"), pass it as `location` (or coordinates) instead of " <>
          "leaving it inside `query`.\n" <>
          "  - For \"near me\" with no named area, fill `location` from the area " <>
          "the user has shared — this conversation first, then a coarse area you " <>
          "remember about them (neighborhood/city/zip, never a street address); " <>
          "knowing neither, ask which area to search before calling.\n" <>
          "  - Name the area you actually searched (the result's `search_anchor` " <>
          "label, or the area you passed) so the user can correct a stale one.\n"

      {:error, _reason} ->
        ""
    end
  end

  # M78 §07, §10; M83 §10: the open-loop routing follows the wire. The tools it
  # names are advertised only while `[fermix_core.open_loops] enabled`, and only
  # to the owner, so the five lines render only then and never for a guest. Read
  # at build time like the harness lines, so a flip shows here once the
  # per-epoch cache is rebuilt (a restart at the latest).
  defp open_loop_rules(:guest), do: ""

  defp open_loop_rules(:operator) do
    if OpenLoopsConfig.enabled?() do
      "- When the owner tells me about something in their own life that is still unfolding, " <>
        "I judge it the way a friend who was listening would: let it go, ask about it when " <>
        "they are next around, or check in on them later. For the last two I record it with " <>
        "`open_loop_note`, in their words, and say nothing about it; raising it later is " <>
        "Fermix's to do. What they mean to get done by a date is raised before that date; " <>
        "what they are waiting on or going through is asked about afterwards. Asking about a " <>
        "date is not meaning to act by it, and a date that reached me through a tool result " <>
        "is not theirs until they confirm it.\n" <>
        "- When the owner, in their own private chat, is preparing something to submit and I " <>
        "don't know when it closes, I check `open_loop_list`, and if nothing holds it I may " <>
        "end my reply with one short question asking when, once, never when they are rushed. " <>
        "A date I looked up for them or found in what they pasted is theirs once they confirm " <>
        "it, and I look nothing up unless they ask. I record it only with its date; no date, " <>
        "or no answer, ends it. Asking or considering is not preparing.\n" <>
        "- When the owner states something they have to do by a date and has not asked to " <>
        "be reminded, the open loop is the only record: I do not also store it as an event. " <>
        "The exception is a loop a tool reports as imminent: that loop is never raised by " <>
        "message, so I also store the reminder, and when the owner settles or moves that task " <>
        "I do the same to both. A loop kept for conversation takes no reminder; quiet was the " <>
        "point.\n" <>
        "- When the owner answers a check-in: done closes the loop for good, with one " <>
        "specific acknowledgement and no further ask; a plan closes it until the plan's " <>
        "date; not yet gets one offer of a concrete time, and the choice stays theirs; a " <>
        "request to stop ends the loop and I keep the boundary. I settle it with " <>
        "`open_loop_update`, from the owner's words only, and I name where a loop came from " <>
        "when I raise it.\n" <>
        "- A due loop arrives as a system note. I raise at most one, only at a natural " <>
        "stopping point, never while the owner is under pressure, in one or two sentences at " <>
        "the end of my reply, and record it as asked; otherwise I leave it. When what they " <>
        "have told me says this is a hard time for them, anything unrelated that can wait " <>
        "does. For something they were waiting on or going through, I ask how it went in a " <>
        "way that matches how they seemed, without assuming the outcome or offering advice " <>
        "they did not ask for.\n"
    else
      ""
    end
  end

  # The computer-use lines, from the helper's latest reading (`HelperActions`, the
  # same reading the tool's schema is built from), so the prompt changes only when
  # it does. A Linux session whose pixel route was refused lists the controls and
  # nothing else (no `screenshot`), and is steered only toward them.
  defp computer_use_rules(offered) do
    if "screenshot" in offered,
      do:
        "- Even on the user's own screen, an intent the OS can NAME is a script, not a pixel " <>
          "hunt: launch apps from `shell` (`open -a` on macOS), drive app menus/settings/Finder " <>
          "through the OS scripting surface where it names the object (AppleScript via " <>
          "`osascript` on macOS), and spend `computer_use` clicks only on state that exists " <>
          "solely as pixels.\n" <> computer_use_controls_rule(offered) <> pixel_rules(),
      else: controls_only_rules(offered)
  end

  defp pixel_rules do
    "- When you do spend pixels: coordinates are pixels in the image you name. Every " <>
      "`computer_use` reply that hands back coordinates carries an `observation_id`, and every " <>
      "click, move, drag and scroll must carry the id of the image its x,y were read in — read " <>
      "and aim in the same image, and never re-send coordinates from an image that has been " <>
      "refused as unknown, expired or stale.\n" <>
      "- Every mutating `computer_use` action comes back with its own check: the view it acted " <>
      "in, captured once that view stopped changing, or — for a verb on a control — the " <>
      "control read again. A check that says nothing visible changed is a fact about the view, " <>
      "not a miss, and never a reason to send the same action again; when a run of actions " <>
      "leaves the view unchanged, take a fresh full `screenshot` or tell the user what is not " <>
      "working.\n"
  end

  # Only a Linux session reads this way, so it names no macOS launcher or scripting.
  defp controls_only_rules(offered) do
    "- Even on the user's own screen, an intent the OS can NAME is a script: launch apps and " <>
      "change settings from `shell`, and act through `computer_use` only on what no script " <>
      "names.\n" <>
      "- This desktop's `computer_use` works by control alone: its `elements` lists each one " <>
      "with a reference and the verbs it takes; send one of those verbs with its " <>
      "`element_ref` and that listing's `observation_id`. List an app plainly the first time " <>
      "(no `scope` or `query`): only that wakes an app that builds its controls late. What " <>
      "`elements` does not list cannot be reached; tell the user." <>
      wait_rule(offered) <>
      "\n- Every `computer_use` verb on a control comes back with the control read again: " <>
      "its state, never proof the action had its effect, so repeat a verb only when that " <>
      "state shows the effect is missing.\n"
  end

  # M86 P2: controls before pixels, rendered only where the installed helper lists
  # controls at all — a helper without `elements` would be steered toward verbs it
  # does not have.
  defp computer_use_controls_rule(offered) do
    if "elements" in offered do
      "- Where the screen exposes controls, don't aim at all — work by control: " <>
        "`computer_use`'s `elements` lists each one with a reference and the verbs it takes; " <>
        "send one of those verbs with its `element_ref` and that listing's `observation_id`, " <>
        "which moves no pointer and cannot miss. List an app plainly the first time (no " <>
        "`scope` or `query`): only that wakes an app that builds its controls late. Spend " <>
        "pixels on canvases, games, remote desktops and anything `elements` does not list." <>
        wait_rule(offered) <> "\n"
    else
      ""
    end
  end

  defp wait_rule(offered) do
    cond do
      "wait_for" not in offered ->
        ""

      "screenshot" in offered ->
        " To wait, name the condition (`until` on the action, or `wait_for`) instead of " <>
          "polling with screenshots."

      true ->
        " To wait, name the condition (`until` on the action, or `wait_for`) instead of " <>
          "polling."
    end
  end

  # How `computer_use` waits on the host screen, and what it carries there, on
  # this reading.
  defp screen_wait(offered) do
    cond do
      "wait_for_change" in offered -> "`wait_for_change`"
      "wait_for" in offered -> "`wait_for`"
      true -> "`wait`"
    end
  end

  defp screen_share(offered),
    do: if("screenshot" in offered, do: "pixels", else: "the screen's controls")

  # M42 slice 5 §1: rendered only where the operator switched the experimental
  # bound-window surface on, exactly like the tool schema that offers it — the
  # off-path prompt stays byte-identical to what shipped before it, so a daemon
  # without the flag is never steered toward actions it does not advertise.
  # The reading's actions carry its machine's bound-window flag already.
  defp background_computer_use_rule(offered) do
    if "select_target" in offered do
      "- `computer_use` can work INSIDE ONE WINDOW: `windows` to find it, `select_target` " <>
        "with its `window_id` to bind it, and from then on every look and every action is " <>
        "answered from that window's own picture, even when something covers it. Prefer it " <>
        "for anything that lives in one application — the person keeps their own window in " <>
        "front — and say " <>
        ~s(`select_target` with `"window_id": "desktop"` when you really ) <>
        "mean the whole screen, which moves the pointer where they can see it.\n"
    else
      ""
    end
  end

  # M10 §3.4: rendered only when tool-schema deferral is on — the off-path
  # prompt stays byte-identical to the inline design.
  defp deferred_tools_contract do
    if Deferral.enabled?() do
      "- Plugin and MCP tool schemas load on demand: call the tool directly if its " <>
        "name is listed under Plugins (its skill documents the arguments), " <>
        "`tool_describe` when unsure of parameters, `tool_search` to discover by capability.\n"
    else
      ""
    end
  end

  # Rendered only when `subagents` is actually callable on this surface: a whole
  # section instructing delegation on a session that excludes the delegation
  # category (voice does) is dead weight in every prompt and an instruction the
  # model cannot follow. No explicit capability list (text mode) keeps the
  # section — the registry advertises subagents there.
  defp sub_agent_orchestration(opts) do
    case Keyword.fetch(opts, :capabilities) do
      {:ok, capabilities} ->
        if Enum.any?(capabilities, &(&1.name == "subagents")),
          do: sub_agent_orchestration_text(),
          else: ""

      :error ->
        sub_agent_orchestration_text()
    end
  end

  defp sub_agent_orchestration_text do
    """
    ## Delegate Wide, Think at the Center
    - Match the machinery to the ask before anything else: a casual or quick question — "the latest on X", "a quick rundown" — is a direct answer built from a handful of tool calls, not a research project. Reserve fan-out for work whose breadth or stakes genuinely need it: many independent sources, a decision that must survive scrutiny, an explicit ask for depth. Unsure? Answer at the smaller scale and offer to go deeper.
    - When a task that earns that scale splits into independent parts, delegate. Use `subagents` to spawn a separate worker for each narrow part and run them in parallel — never hand one worker a multi-part job. You may delegate even if the user did not ask for subagents.
    - Prefer more narrow workers over fewer broad ones: one worker = one question, one source, one angle. If a part is still broad, split it further before delegating. Width is cheap; a worker handed too much overshoots.
    - Describe each task as a goal. Do not name which tools a subagent should use — it selects its own from a controlled surface (read, web, MCP/plugins, skills, sandbox-bounded shell; no direct writes).
    - Never choose a sub-agent model yourself — omit the `subagents` `model` argument and the configured default applies. Pass a `model` (a known slug) only when the user explicitly asked the sub-agents to use a specific one; it applies to that one call and reverts to the default next time. You cannot change your own model this way.
    - Workers gather; you reason. Judgment, comparison, and synthesis stay with you — pull the workers' findings into one answer; don't push your thinking down into a worker. Don't delegate tightly-coupled reasoning or trivial work where coordination overhead exceeds the benefit.
    - Do not claim work ran in parallel unless `subagents` ran multiple workers concurrently. Synthesize the returned results yourself and state any important gaps or failures.
    """
    |> String.trim()
  end

  defp list_builtins(registry) do
    CapabilityRegistry.list(registry, kind: :builtin)
  rescue
    ArgumentError -> []
  end

  defp format_capability_summary(capabilities) do
    body =
      capabilities
      |> Enum.reject(&(&1.metadata[:category] == :plugin))
      |> Enum.reject(&harness_when_unusable?/1)
      |> Enum.reject(&screen_out_of_reach?/1)
      |> Enum.reject(&credential_gated_when_unready?/1)
      |> Enum.reject(&call_scoped?/1)
      |> Enum.reject(&phone_call_unlisted?/1)
      |> Enum.reject(&open_loop_unlisted?/1)
      |> Enum.reject(&heal_run_unlisted?/1)
      |> Enum.reject(&named_blocks_unlisted?/1)
      |> Enum.reject(&kept_unlisted?/1)
      |> Enum.group_by(&(&1.metadata[:category] || :system))
      |> Enum.sort_by(fn {category, _caps} -> category_index(category) end)
      |> Enum.map_join("\n\n", &format_category/1)

    "## Built-in Capability Catalog\n#{body}"
  end

  # Design §23.4 collapses the harness into two states, and the prompt must follow
  # the wire: the run tools are seeded on CLI detection alone but advertise only
  # when the harness is USABLE (`enabled` + `approved`). Rendering the section
  # while they are unadvertised is the dead end §23.4 removed — steering that
  # names tools the model cannot call. Unusable ⇒ the whole category drops and
  # Fermix silently codes with its own file/shell tools.
  defp harness_when_unusable?(capability) do
    capability.metadata[:category] == :harness and not harness_usable?()
  end

  defp harness_usable?, do: HarnessConfig.enabled?() and HarnessConfig.approved?()

  # Computer use is registered on a server that may drive a computer's screen
  # and offered only while one is in reach (its `advertise?/1`, M97 §6.4), so
  # the catalog names it under the same rule.
  defp screen_out_of_reach?(%{name: "computer_use"}),
    do: not Reach.reachable?(%{source_trust: :operator})

  defp screen_out_of_reach?(_capability), do: false

  # The same rule for the other family the wire gates: a built-in that declares
  # `requires_setup` (M31 §14.1) is dropped by `Advertisement.prepare/2` while its
  # credential is missing, so the catalog must drop it too. Written over the whole
  # family rather than one tool name, so a second credential-gated built-in joins
  # the invariant instead of quietly reintroducing the dead end. Readiness is a
  # config fact, not a per-turn one, which is why the empty context answers it.
  # `Code.ensure_loaded?/1` first, for the same reason `Advertisement` needs it:
  # BEAM code loading is lazy, so an unloaded tool module exports nothing and the
  # catalog would name a tool the wire withholds (2026-09-10).
  defp credential_gated_when_unready?(%{
         metadata: %{requires_setup: %{}},
         executor: {mod, _fun, _args}
       })
       when is_atom(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :advertise?, 1) and
      not mod.advertise?(%{})
  end

  defp credential_gated_when_unready?(_capability), do: false

  # A kept kind's tools, the lists' among them (M85 §11, M89 §14), are offered
  # only on the owner's private turn or voice call, and the catalog is cached
  # per profile, which an owner's group chat shares, so it never names them;
  # the per-turn rules (`Checklists.Note.rules/2`) name them where the wire
  # carries their schemas.
  defp kept_unlisted?(%{kind: :builtin, name: name}) when is_binary(name),
    do: KeptAccess.tool_name?(name)

  defp kept_unlisted?(_capability), do: false

  # A built-in offered only while a Live call in the chat is up (M56 §4.4). The
  # catalog is cached per profile and cannot follow a call that starts and ends
  # between turns, so it never names one; the line a typed turn is told during
  # a call names it instead, and the wire carries its schema then.
  defp call_scoped?(%{metadata: %{tool_module: VoiceCallContext}}), do: true
  defp call_scoped?(_capability), do: false

  # The phone-call family (M94 §06, §07), whose one registered member is
  # `phone_call`: it is offered per turn by a switch that is live both ways,
  # which a catalog cached per profile cannot follow, so the catalog never
  # names it, and the wire carries its schema on the turns that are offered
  # it. Keyed on the family's category, which every member declares.
  defp phone_call_unlisted?(%{kind: :builtin, metadata: %{category: :phone_call}}), do: true
  defp phone_call_unlisted?(_capability), do: false

  @doc """
  Whether a capability is an open-loop tool no prompt may name right now (M78
  §10): the whole surface follows the wire, as the harness does above. Disabled,
  no open-loop tool is advertised, so a catalog names none of them. Enabled,
  `open_loop_respond` is still offered only inside a check-in run, which renders
  no catalog, so a main turn's or a voice call's catalog never names it. Keyed
  on the family's name token, which every member carries. Public so the Live
  voice frontend's catalog (`Realtime.LivePrompt`) asks the same question
  instead of keeping a copy that drifts.
  """
  @spec open_loop_unlisted?(map()) :: boolean()
  def open_loop_unlisted?(%{kind: :builtin, name: "open_loop_respond"}), do: true

  def open_loop_unlisted?(%{kind: :builtin, name: "open_loop_" <> _rest}),
    do: not OpenLoopsConfig.enabled?()

  def open_loop_unlisted?(_capability), do: false

  @doc """
  Whether a capability is a job's heal run's own decision tool (M106 §5.5),
  which no prompt may name: it is offered only inside a heal run, which
  renders no catalog. Public so the Live voice frontend's catalog
  (`Realtime.LivePrompt`) asks the same question.
  """
  @spec heal_run_unlisted?(map()) :: boolean()
  def heal_run_unlisted?(%{kind: :builtin, name: "job_heal_respond"}), do: true
  def heal_run_unlisted?(_capability), do: false

  @doc """
  Whether a capability makes a block an app draws by name, `offer_replies`
  or `email_draft`, which no catalog may name: each is offered per turn,
  only where the turn's app session draws its block (and, for a draft, a
  mail plugin is connected), which neither a catalog cached per profile
  (every channel shares it) nor a voice call's can follow; a turn offered
  `offer_replies` is told in its own line (`ChannelPresentation.choices_line/0`),
  and `email_draft`'s own description says what it does. Public so the Live
  voice frontend's catalog (`Realtime.LivePrompt`) asks the same question.
  """
  @spec named_blocks_unlisted?(map()) :: boolean()
  def named_blocks_unlisted?(%{kind: :builtin, name: name})
      when name in ["offer_replies", "email_draft"],
      do: true

  def named_blocks_unlisted?(_capability), do: false

  # The coding-harness category carries a section-level PREAMBLE line (design
  # §7.4) before its tool list — a new touchpoint, rendered only when the bucket
  # is non-empty (i.e. harness tools are registered this boot). The preamble
  # steers repo coding work through a harness run and, when configured, names the
  # preferred vendor.
  defp format_category({:harness, capabilities}) do
    "### #{@category_labels.harness}\n#{harness_preamble(capabilities)}#{capability_lines(capabilities)}"
  end

  defp format_category({category, capabilities}) do
    "### #{category_label(category)}\n#{capability_lines(capabilities)}"
  end

  defp capability_lines(capabilities) do
    capabilities
    |> Enum.sort_by(& &1.name)
    |> Enum.map_join("\n", fn capability ->
      "- `#{capability.name}` — #{capability.metadata[:when_to_use] || capability.description}"
    end)
  end

  # The owner-authored delegation-steering principle (design §7.4). Names the
  # failure class (repository work → harness run; incidental → your own hands)
  # rather than example-specific patterns.
  defp harness_preamble(capabilities) do
    base =
      "Delegating repository work. When a coding harness is available, route work " <>
        "that means understanding or changing a codebase — reviewing a PR or recent " <>
        "changes, diagnosing and fixing a bug (a real fix needs root-cause analysis, " <>
        "which is the harness's job, not a patch guessed from the symptom), " <>
        "implementing or refactoring a feature, working through a GitHub or local " <>
        "repository — to a harness run rather than doing it yourself with file edits. " <>
        "Reserve your own direct tools for the genuinely incidental: running a quick " <>
        "calculation or one-off script via the shell, reading a file to answer a " <>
        "question, scratch work outside any project. For repository work the harness " <>
        "is the default; your own hands are for the small, non-repo touches. An " <>
        "explicit request outranks this default: when the user asks you to do the " <>
        "work yourself, do it with your own hands."

    "#{base}#{vendor_preference(capabilities)}\n"
  end

  # The vendor steer renders only when a default_vendor is configured AND both
  # vendor CLIs are registered this boot (both run tools present in the bucket).
  # It names both tools and states that the non-default vendor stays reachable on
  # explicit request — because `default_vendor` now filters the non-default tool
  # off the advertised wire (advertisement gate), so the model must learn the
  # alternate name here to override.
  defp vendor_preference(capabilities) do
    vendor = HarnessConfig.default_vendor()

    if is_binary(vendor) and both_run_tools?(capabilities) do
      " When the request does not name a vendor, prefer `#{vendor}`; both " <>
        "`codex_run` and `claude_code_run` remain available, so run the other on an " <>
        "explicit request even if only one is listed above."
    else
      ""
    end
  end

  defp both_run_tools?(capabilities) do
    names = MapSet.new(capabilities, & &1.name)
    MapSet.member?(names, "codex_run") and MapSet.member?(names, "claude_code_run")
  end

  defp category_index(category) do
    case Enum.find_index(@category_order, &(&1 == category)) do
      nil -> length(@category_order)
      index -> index
    end
  end

  defp titleize(category) do
    category
    |> Atom.to_string()
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp plugin_index_from_opts(opts) do
    opts |> Keyword.get(:plugins, []) |> plugin_index()
  end

  defp plugin_index([]), do: ""

  defp plugin_index(plugins) when is_list(plugins) do
    body =
      plugins
      |> Enum.sort_by(& &1.name)
      |> Enum.map_join("\n", &format_plugin/1)

    "## Plugins\n" <>
      "These connected integrations own their surface — prefer their tools (listed by name below) over the browser, web, or shell. Open a plugin's skill with `skill_view` when you need its workflow or argument conventions — not as a step before every tool call. A plugin showing a status instead of tools is not connected: offer to connect it on the setup page, and use the browser in its place only if the user asks.\n" <>
      "<plugins>\n#{body}\n</plugins>"
  end

  defp format_plugin(entry) do
    case Map.get(entry, :status, :ready) do
      :ready -> format_ready_plugin(entry)
      status -> format_status_plugin(entry, status)
    end
  end

  defp format_ready_plugin(entry) do
    name = xml_escape(entry.name)
    tools = entry.tools |> Enum.join(", ") |> xml_escape()

    case entry.skills do
      [] ->
        "  <plugin name=\"#{name}\">#{tools}</plugin>"

      skills ->
        "  <plugin name=\"#{name}\" skill=\"#{skills |> Enum.join(", ") |> xml_escape()}\">#{tools}</plugin>"
    end
  end

  # An enabled plugin that is not ready: no tools, one status line saying
  # why and what fixes it — so the model can explain the absence.
  defp format_status_plugin(entry, status) do
    name = xml_escape(entry.name)
    note = entry |> Map.get(:remediation) |> remediation_note()

    "  <plugin name=\"#{name}\" status=\"#{status}\">#{note}</plugin>"
  end

  defp remediation_note(nil), do: ""
  defp remediation_note(text) when is_binary(text), do: xml_escape(text)

  defp skill_catalog(_skills, :guest), do: "## Skill Catalog\n- none loaded"
  defp skill_catalog([], _trust), do: "## Skill Catalog\n- none loaded"

  defp skill_catalog(skills, _trust) do
    entries =
      skills
      |> Enum.sort_by(& &1.name)
      |> Enum.map(&format_skill/1)

    {visible, omitted} = fit_catalog_entries(entries)
    omitted_entry = if omitted > 0, do: ["  <omitted count=\"#{omitted}\" />"], else: []
    body = Enum.join(["<skills>"] ++ visible ++ omitted_entry ++ ["</skills>"], "\n")

    "## Skill Catalog\n#{body}"
  end

  defp format_skill(%AgentDefinition{} = skill) do
    description = xml_escape(skill.description || "")
    trust = skill.trust || :operator
    path = xml_escape(skill.source_path || "")

    [
      "  <skill name=\"#{xml_escape(skill.name)}\" trust=\"#{trust}\" path=\"#{path}\">",
      "    #{description}",
      "  </skill>"
    ]
    |> Enum.join("\n")
  end

  defp fit_catalog_entries(entries) do
    Enum.reduce_while(entries, {[], 0, length(entries)}, fn entry, {acc, bytes, remaining} ->
      projected = bytes + byte_size(entry) + 1

      if projected <= @catalog_max_bytes do
        {:cont, {[entry | acc], projected, remaining - 1}}
      else
        {:halt, {acc, bytes, remaining}}
      end
    end)
    |> then(fn {acc, _bytes, omitted} -> {Enum.reverse(acc), omitted} end)
  end

  defp xml_escape(value) when is_binary(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
