# Browser profiles: the managed browser, and the person's own tab

The `browser` tool drives Chromium over CDP. Which browser it drives is the
`profile` argument, and there are two kinds.

## The managed profile (the default)

`fermix`, `fermix_visible`, `fermix_headless` and `fermix_chrome` are Fermix's
own browser instances, in its own profile directory, with its own logins. This
is the default and the right answer for almost everything: it opens and closes
tabs, it redirects downloads into the workspace, it reads and clears cookies,
and nobody else is using it.

Whose profile a call uses follows who is asking. Every conversation of the
owner's on this Fermix shares one set of managed profiles: a chat on any
channel, a scheduled job's runs, a cue run and a delegated worker all use the
same browser, so a site signed in once stays signed in for all of them, and a
scheduled job no longer starts signed out on every run. A guest's conversation
keeps its own profiles, shared with neither the owner nor another
conversation, and so does a plugin skill, which runs at guest trust, in the
conversation it runs in. A call whose run carries no trust is refused with
`missing_trust`. Profiles belong to the device: a sign-in on one Fermix (the
Mac) does not sign another (a VM) in. Profiles used to be kept per
conversation and are not carried over: the owner signs in once more, a guest
conversation starts signed out once, and the old per-conversation folders
under the home's `browser/profiles/` stay on disk unused until deleted.

The owner's conversations share one browser but not its current tab. A call
that names no `target` acts on its own conversation's tab: the last one it
opened or focused that is still open. Each chat, each scheduled job run and
each cue run is a conversation of its own; a delegated worker works in its
parent's tab. A conversation with no tab of its own is never handed another's:
its `navigate` opens a new tab, and anything else answers `no_tab`, so `open`
the page first. `target` names any tab in the shared browser, `tabs` lists
them all and marks the caller's own (`this_conversation`), and the tab cap
counts every conversation's tabs. The owner's browser is not closed when a
one-shot `fermix ask` finishes; it closes after a period with no use.

Which of the first three a call without `profile` uses is `[fermix_core.browser]
default_profile`, the person's "how tasks run" choice: `fermix` (the shipped
default) runs in a window wherever there is a display and in the background on
a server without one, `fermix_headless` always runs in the background, and
`fermix_visible` always opens a window they can watch. Each profile keeps its own
logins, so a site signed in under one is signed out under the others. A call can
still name a profile for one task, such as `fermix_visible` when the person asks
to watch. `max_tabs` (default 10) is how many tabs a managed browser keeps open
before closing the oldest one a task is not using; it applies from the browser's
next start. `allowed_hosts` and `launch_app` (both below) are the section's
other keys; `default_profile` refuses `selected_tab` and any name no profile
carries.

`fermix_chrome` is not one of those choices, and Settings does not offer it: it
is the managed Chrome a task names for what only Chrome can do, which today is
a page's WebMCP tools and a download while the default profile runs in the
Fermix app's pane (below). Like `fermix`, it opens a window where there is a display, and it is
never routed to the pane. It keeps its own logins like every profile, so a
site signed in to in the pane is signed out there.

## Which browser the managed profiles launch

The launcher takes the first of these that exists: the profile's own
`executable_path`, then `CHROME_PATH`, then Chrome or Chromium on `PATH`
(`google-chrome-stable`, `google-chrome`, `chromium`, `chromium-browser`,
`chrome`), then Google Chrome, Chromium and Google Chrome Canary in
`/Applications`, and last Google Chrome for Testing from Playwright's cache: the
Chromium the meeting notetaker's `install-browser` step downloads, found as the
newest complete `chromium-<revision>` under `PLAYWRIGHT_BROWSERS_PATH`, or else
`~/Library/Caches/ms-playwright` on macOS and `~/.cache/ms-playwright` on Linux.
So a machine with no browser of its own runs tasks once that download has run.
With none of them a launch refuses `chrome_missing`. `fermix doctor`'s `browser`
row names the browser in force and its path ("Tasks use Google Chrome."), or
says "No Chrome or Chromium is installed."

## Two backends for `fermix` and `fermix_visible`, decided once

The default profile `fermix`, and `fermix_visible`, can each run on either of
two implementations of the same browser surface: the managed Chrome above,
driven over CDP, or the Fermix app's own browser pane, which the app hosts
and the engine drives over a local wire (`browser_host.sock`) and shows in its
own window for a `fermix_visible` task, and for a `fermix` task too unless an
explicit headless override says otherwise, the same as the managed Chrome
above. The pane is decided per conversation and Chrome per profile: a
conversation's browser use runs in its own pane task while one is live, else
in the owner's shared Chrome while that is live, and only with neither is it
decided afresh, for that conversation alone: the pane when the app's
browser host is connected and its last report says the pane is ready, the
managed Chrome otherwise. The engine never looks at the lock itself: it
follows the app's report. A current app stays ready while the Mac is locked or
its display sleeps, so a task that starts then runs in the pane, with its
sign-ins. An older app reports not ready at every lock and display sleep, and
a current one does from the first time it finds a task's page hidden under one
until it is restarted; a task that starts while the app says so runs on
Chrome. A pane task belongs to the conversation that
started it and ends with that conversation's turn, so one conversation's pane
task never ends, moves or fails another's, while every owner conversation that
lands on Chrome shares the one Chrome and its sign-ins. When
the app is not connected and `[fermix_core.browser] launch_app` allows it (on
by default for the engine inside the app), the engine opens the app in the
background once and waits a few seconds for its browser to connect and report
before deciding; if that launch never attaches (the person quits the app
before it connects, or it crashes), a short cooldown follows before the engine
tries opening it again, so a burst of tasks in that window all run on Chrome
rather than each opening the app in turn. The choice holds for as long as that
browser use lives. A Chrome task stays in Chrome when the pane appears, and a
pane task that loses its pane mid-task (the app quit, or it reported the pane
not ready under a locked screen or a sleeping display)
answers `host_lost` with the app's reason and ends there; tell the person, and
do not redo the task in another browser on your own. The person can also
cancel a pane task directly, from its own tab in the app ("Cancel task"):
that answers `cancelled` — the pane itself is fine, so say it was cancelled,
not that the browser went away. Every later browser call in the same turn
answers that same sentence too, rather than quietly starting a fresh task on
Chrome — the turn that saw the loss or the cancel stays that way, and no
other conversation is touched. The next browser use, in a fresh turn, is
routed afresh by the rule above. `fermix_headless`,
`fermix_chrome` and `selected_tab` are never routed to the pane.

The pane runs no WebMCP tools and saves no downloads: `webmcp` and `download`
there answer `unsupported_in_fermix_app`. On the app's current wire a
download's start carries no source address and there is no way to cancel one,
so the engine could vet it neither by where it comes from nor by its size, as
it vets Chrome's, and the app refuses every download a task's page starts.
`open`, `navigate` and `status` say which browser answered in `backend`
(`fermix_app` for the pane, `cdp` for Chrome), so when a page offers WebMCP
tools or a file is needed from it and the browser is the pane, the move is to
open the page with `profile: "fermix_chrome"` rather than to try in the pane.
That opens a second profile beside the pane task, it does not re-route it: the
pane task keeps its browser, and a pane lost mid-task still ends that task with
`host_lost`.

Limits of the managed browser:
- Live tabs are capped: each `open` past the cap closes the oldest tab other
  than the one it just opened, whichever conversation opened it, so a
  long-idle tab may be gone.
- Reads allow only `http`/`https`, `about:blank` and an allowed-origin `blob:`.
- A download is vetted at its source URL too: a refused one is cancelled, any
  partial file deleted, and the tool answers `download_blocked`.
- A URL host must be canonical ASCII (an IDN in its `xn--` form).
- Fermix's own web interface (the web listener's port on any loopback
  spelling, or a page served from there under any name) is never opened or
  read, in any profile, whatever `allowed_hosts` lists (`engine_origin`).
- `default_profile`, `max_tabs` (above), `allowed_hosts` and `launch_app` are
  `[fermix_core.browser]`'s four settable keys; `allowed_hosts` is the escape
  hatch for a refused host; timeouts and caps are internal.
- Operating rules (snapshots, `act`, the `page` field, `webmcp`): the `browser`
  tool description and the `browser-guidance` skill.

## Signing in to websites (the Fermix app's pane)

On a Mac the owner keeps the website logins the agent may use in the Fermix
app, under Settings > Browser > Website logins: one login per site, a site and
a username with a password the app keeps in the Mac's keychain, in a part only
the signed Fermix app can open. Fermix never shows a saved password, and
neither the engine nor the agent ever holds one: the app types it into the
page itself.

To sign in, the agent snapshots the login form and calls `act` with
`kind: "sign_in"`, the page's `site` and the form's `username_ref` and
`password_ref`. The engine asks the app which saved login fits the page, then,
before a password is typed, asks the owner in their chat to approve signing in
to that site as that username, and waits up to a minute for **Approve** or
`/confirm` while nothing else of the turn runs; `/deny`, no answer or a stopped
turn types nothing. A call that fills only the username (a site that asks for
it first) is not asked about. The result names the site, the username and the
fields filled. With `submit: true`, which `act` `kind: "fill_form"` takes too,
Fermix then submits the form in the same call, so the result is the page the
form led to, with the sign-in's receipt beside it as `fill`; the owner's
approval is the same either way, and a sign-in that fails submits nothing.
A submit sends only the form its field is in: from a field in no form it
sends nothing and fails, and the agent clicks the page's own submit button
instead.

It works only in the Fermix app's own browser pane on a Mac with the app open,
on an `https` page whose host is the saved site (a leading `www.` aside) or,
when no login is saved for that host itself, a subdomain of it: a login saved
for `example.com` also signs in on `accounts.example.com`, and the approval
names both. Never a look-alike such as `evilexample.com`. And only on the
owner's own attended turn from their chat or the app, or in a run of a
scheduled job of theirs whose `allowed_tools` names `browser`: never by voice,
from a shared channel, a delegated worker or a cue, and never in Chrome
(`fermix_chrome` included), the person's own tab or on Linux
(`sign_in_pane_only`). A job's run asks no one, since naming `browser` on the
job was the owner's yes; a job with no tool list of its own, and a guest's,
never signs in (`sign_in_not_allowed`). A run while the Mac is locked or its
display sleeps signs in as any other does while it is in the pane; one that
landed in Chrome cannot (`sign_in_pane_only`). When no login fits
the page's host (`sign_in_no_login`),
the agent tells the owner to add one in Settings > Browser > Website logins in
the Fermix app on their Mac, and never asks for the password in the chat. A
build of the app that cannot open its keychain group has no login store
(`sign_in_store_unavailable`), and an app too old to sign in
answers `sign_in_app_too_old`. After a sign-in the pane stays signed in, as
after the owner signs in there by hand. On an Always On server it is that
Mac's pane, by naming the Mac (below).

## A computer's browser (Always On)

On an Always On server the `browser` tool can run in the browser of one of
the owner's computers, where their own sign-ins are: name it in `computer`,
as `## Computers` lists it, when a task needs a site the owner is signed in
to there or a website login saved in that Mac's Fermix app. Without
`computer` a call runs in the server's own browser, which has none of them.

- **That computer's browser, as it is there.** Its own profiles and
  `[fermix_core.browser]` settings, its `allowed_hosts` and network checks;
  the Fermix app's pane on a Mac with the app open (`backend` `fermix_app`),
  else its Chrome (`cdp`); the tab the owner granted there
  (`profile: "selected_tab"`, only on a turn they are in, with the granted
  tab's narrower set of actions). Every result carries `computer`, and an
  error starts "On <name>:".
- **A task stays where it began.** Once a turn's browser ran on a computer,
  a call that names no computer carries on there; if that computer goes
  away mid-task the call is refused with when it was last seen, never run
  in the server's browser instead. Naming another computer moves on, in so
  many words. The pane task and its tabs and refs last the turn there and
  end with it, unless `handover` keeps them for the conversation's next
  turn, as here. On a voice call the turn is the call, so a task stays on
  its computer across the call's tool calls.
- **Website logins keep every rule.** The password stays in that Mac's
  keychain and its app types it, after the owner approves in the chat
  within a minute, or unasked in a run of a scheduled job of theirs whose
  `allowed_tools` names `browser`; never by voice, from a shared channel, a
  worker, a cue or an unattended turn: the server refuses those, and that
  computer refuses them again.
- **Files cross as bytes, at most 20 MiB.** A screenshot, a PDF or a
  download comes back and is kept in the server's own browser folder, and
  its `path` is that copy (a larger download stays on the computer and the
  call says so). The computer keeps its own copy for a day, so one whose
  bytes were lost on the way is still there, and the reply names its path. An upload's `path` is a file in the server's workspace;
  its bytes go to that computer for the page.
- **The computer decides.** Its **The browser** switch (This computer, on
  that computer) must be on; each request is in its journal ("What Fermix
  did on this computer") by action and host or site, never a page's
  content. A navigation, a click or a sign-in whose answer is lost is never
  repeated: the reply says whether it happened is not known
  (`outcome_unknown`). `computer_refused`, `computer_timed_out`,
  `computer_cancelled` and `computer_failed` say the rest.

## Launching Chrome on macOS

Chrome starts through a small `disclaim` exec shim, so it is its own macOS
privacy principal and Fermix needs no App Management permission. A "fermix" row
under System Settings > Privacy & Security > App Management is an inert
leftover, safe to ignore or turn off (`sudo tccutil reset SystemPolicyAppBundles`
would reset every app's grant, so it is rarely worth running). A launch that
cannot disclaim refuses (`shim_missing`, `disclaim_failed`) rather than start
Chrome undisclaimed; `fermix doctor`'s `browser` row reports the shim.

## Launching Chrome on Linux

Chrome starts through `/bin/sh`, which raises its own `oom_score_adj` to 1000
(the kernel's highest score) and then becomes Chrome, so every Chrome process
starts with it. When the machine runs out of memory the kernel stops a Chrome
process rather than the engine, which runs every channel; a task that finds
Chrome gone starts it again. A shell that cannot raise the score stops the
launch, and the launch error carries its sentence.

## Where a name points

Both profiles judge where a page actually comes from, not only how its host is
spelled. A hostname is looked up once per browser session, before a navigation
and before a page is read, and one that resolves to a link-local or
cloud-metadata address (169.254.0.0/16, fe80::/10, fd00:ec2::254) or the
unspecified address is refused: `navigation_blocked` before the browser goes
there, `read_blocked` for a page already there, such as a tab a page opened by
itself or a handed-over tab's page. A lookup that fails is left to the browser,
and a page that then does not load answers `navigation_failed`, naming the
browser's network error, never a refusal.
For a page Fermix watched load, the address the browser reports it loaded the
page from is judged the same way, so a name that pointed somewhere public when
it was checked and at the metadata endpoint when the browser fetched it still
returns nothing (`read_blocked`). LAN (RFC 1918), ULA and tailnet (100.64/10)
addresses stay reachable by name, and the recovery for a refused host is still
its `allowed_hosts` entry.

## `selected_tab`: the tab the person handed over

`profile: "selected_tab"` is **one tab of the person's own browser**, signed in
as them. They grant it by clicking the Fermix browser extension on that tab, and
they take it back by clicking again. Chrome shows its own "started debugging
this browser" bar while it is attached, and the extension badges the tab.

Use it only when the person asks for the tab they have open — a page they are
already signed in to, a session they are watching. For a new web task the
managed profile is the simpler workspace, and it does not borrow their browser.

What holds exactly as before: the read gate (a page whose live host the policy
refuses returns nothing, and it is re-asked on every settle poll), the
navigation checks, and the upload path confinement. It is the same CDP
backend with a different transport underneath, not a second implementation.
`navigate` is the one navigation a granted tab may make, and it
hands the page back the same way it does in the managed profile: through the
same settle, the same read gate on the address the page committed to, and the
same `page` field.

What a granted tab cannot do, because the grant is one tab and these are the
whole browser:

| Asked for | Answer |
|---|---|
| `open` (a new tab) | `unsupported_in_attached_tab` — navigate this tab, or use the managed profile |
| `close` | `unsupported_in_attached_tab` — the person closes their own tabs |
| `focus` | `unsupported_in_attached_tab` — the person switches to it if they want to watch |
| `cookies` | `unsupported_in_attached_tab` — cookies are browser-wide |
| `download` | `unsupported_in_attached_tab` — their browser downloads where it always does |

`tabs` reports the granted tab's url and title read LIVE, not what the page was
when the person clicked: on a page the read policy refuses it returns the tab id
and `page: "read_blocked"` and nothing of the page. `console` is a read of the
tab too — a page chooses what it logs — so it faces the same gate, in every
profile.

Commands are limited at the transport boundary to the `Page`, `Runtime`, `DOM`,
`Input` and `Accessibility` CDP domains, plus `Network.enable` so the read gate
learns which address served the page, and anything else is refused before it is
transmitted — so a browser-wide command, a cookie read among them, cannot leak
through this path by accident. Of the `Network` domain the extension relays only
a document's frame, url and serving address: no headers, no cookies.

### When there is no tab

With nothing granted, the tool answers `attached_tab_not_granted`: the right
move is to ask the person to click the Fermix extension on the tab they mean,
not to fall back to the managed profile and pretend it is the same page.

When a granted tab goes away the tool answers `attached_tab_detached` and the
message says which way it went: they clicked again, the tab closed, Chrome's
debugging bar was dismissed, DevTools took the debugger, or the extension
disconnected. That refusal is always delivered before anything else is bound —
a different tab granted in the meantime is never picked up silently, so the
answer after a detach is the detach, and only the step after that may claim a
fresh tab.

`browser_bridge_unavailable` means this process has no browser bridge at all (it
is a daemon surface); use the managed profile here.

### Who may use it

Attended owner turns only. A guest, a scheduled job, a detached background run,
a delegated subagent and a coding-run continuation are all refused with
`attached_tab_not_allowed` and told to use the managed profile. A turn from a
Buzz-wired ACP session is refused the same way before anything reaches the
tab, even when the owner is the one asking there: other people can post in a
Buzz channel, so its turn is not proof the owner is present, and the refusal
names where to ask instead (the Fermix app, their own chat, or voice). The
managed profile still works from Buzz, and an editor client like Zed, with no
Buzz relay, is unaffected. A voice task is refused the same way once its call
in the chat ended and handed it over to the chat: nobody is on the call to
watch the tab, so from then on it is refused with `attached_tab_not_allowed`
before anything reaches the tab, and the managed profile still works for it.
The grant is the owner's, not one conversation's: any attended owner
conversation can use the granted tab.

The grant is released when the profile stops or when the idle sweep reclaims
it; the extension detaches the debugger and clears the badge.

## Installing the extension and the bridge

Needs macOS or Linux, Chrome, Chromium, Brave or Edge, a running Fermix, and the
`fermix` command. The Mac app ships none: install the standalone binary and run
it against the app's home (export `FERMIX_HOME` if the app's home is not
`~/.fermix`). The extension is not in the Chrome Web Store:

1. Get the folder from https://github.com/tezra-io/fermix/tree/main/apps/fermix_core/priv/browser_extension
   (clone, or **Code** > **Download ZIP**) and keep it somewhere permanent: the
   extension ID derives from its location.
2. `chrome://extensions` > **Developer mode** on > **Load unpacked** > that
   folder; copy the ID the card shows.
3. `fermix browser bridge install --browser chrome|chromium|brave|edge --extension-id <id>`
   writes a launcher under `$FERMIX_HOME/bin/` and the browser's
   `NativeMessagingHosts` manifest, and prints both paths.
4. Reload the extension, then click it on the tab to hand over.

`fermix browser bridge status` shows what is installed, whether the launcher
still exists, and how many extensions are connected (zero until the extension is
clicked on a tab after the browser starts). `fermix browser bridge uninstall
--browser chrome` removes the pair. After updating Fermix, refresh the folder and
reload the extension: the daemon refuses an extension on an older bridge
protocol. After moving the folder or the `fermix` binary, run the install again
(a moved folder means a new ID).

`fermix browser-bridge` is the pump the browser starts through the launcher; it
is not run by hand. The channel is a `0600` socket at
`$FERMIX_HOME/browser_bridge.sock`: same user, same machine, no network port, no
pairing code. The host manifest's `allowed_origins` decides which extension may
connect, enforced by the browser and again by the pump.
