# Changelog

All notable changes to Fermix are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **Speech on your computer.** **Local TinyASR** is now a choice for
  dictation, voice notes and the meeting notetaker wherever Fermix has a build
  for the machine (Apple Silicon Macs and 64-bit Linux). It runs Telegram's
  TinyASR on the machine that runs Fermix, so no sound leaves it, and it
  dictates live: the words come as you speak and settle within a fraction of a
  second. Nothing ships inside Fermix. Choosing it downloads a small helper and
  one language pack in the background, each checked against a pinned checksum,
  and a home that never chose where it dictates dictates on the computer once
  the download is done and the helper has started there. **Speech language**
  under **Dictation** in Voice settings is the one language it hears, English by
  default, from 81. The helper gets no network and reads only its language
  pack: a sandbox profile holds it on a Mac, and on Linux it locks itself and
  will not start on a kernel that cannot. An earlier version will not start on a
  home whose dictation is on the computer: before going back, remove
  `dictation_backend = "local"` from `config.toml`.
- **Fermix can pair an iPhone.** The iPhone app is not out yet; this is the
  engine's half. An iPhone proves through Apple's App Attest that it is a
  genuine Apple device running an official Fermix build, and you then compare
  the six digits and approve it as you do an Android phone, in the apps, in
  browser setup or with `fermix pair`. It proves itself again every time it
  connects, with a key that cannot leave that phone, so a copy of the phone's
  other keys opens no session. An iPhone's proof says nothing about the
  phone's boot state, and the request says so by showing none. An Android
  phone pairs exactly as before.
- **Antigravity in Code.** Google's coding CLI is the third harness in Code,
  beside Codex and Claude Code, on a computer where its program `agy` is
  installed and signed in. A session Fermix starts takes messages with pictures
  and files, asks before a command or a change with a card, and can be stopped,
  forked and read like any other. Its permissions are its own modes:
  **Default**, **Accept edits**, **Auto** and **Plan**. In **Plan** it writes
  its plan, which shows as the plan itself, and your next message says what to
  change in it or to go ahead. A question of its own is a card where you pick an
  answer or type your own. A session begun in a terminal can be read and forked,
  and takes no message. Chats and jobs cannot start it. The apps show it once
  they are updated; this is the engine's half.
- **How much of your plan is left, in Code.** Codex, Claude Code and Antigravity
  each know how much of your plan is used and when it opens again. Fermix now
  tells its apps, for each computer, so they can show it where you choose the
  harness and in Settings. The apps show it once they are updated; this is the
  engine's half. The numbers are the harness's own, read with no model called.
  Fermix asks only while an app shows them, once a minute at most, and when you
  press **Check again**. In between, a running turn moves them too, where the
  harness says as it works how much of the plan it has used. A plan that could
  not be read shows no number, and nothing is ever stopped because of one: only
  the harness refuses a message. When it refuses one because your plan is used
  up, Fermix asks it once which limit that was and keeps the answer with the
  failed turn, so an app can name the limit and when it opens again, on that
  computer or any other. Too many requests at once name no limit.
  What a harness says beside its limits, such as your account, your spending and
  where you used the plan, stays on that computer.

- **What you answered, and what a helper reported, in Code.** When Claude Code or
  Codex asked you something, Fermix now tells its apps each question with your
  answer, and a note you typed beside it, in the session's history and while it
  works, so they can show it as one line that opens. A report that a Claude Code
  helper hands back comes under the task the helper was given, without the lines
  Claude Code writes around it for the agent. The apps show both once they are
  updated; this is the engine's half. Antigravity keeps no answers, so there is
  none to show for it.
- **Answer a Codex terminal from Fermix.** When Codex waits for you in a terminal,
  the session now says so in Code, with an alert on your phone. You can allow or
  deny a command, a change or a tool there, or answer what Codex asks. The
  terminal asks the same all the while, and the first answer counts. What holds
  Codex up waits in Code even after its terminal was closed. There is nothing to
  turn on: it comes with Code, for the folders you approved, and Fermix changes
  nothing in Codex. It covers the terminals of the computer Fermix runs on, not
  yet those of a linked one, and no session in an editor's extension. Once you
  answered for a helper, Codex leaves its question on the terminal's screen until
  you press a key there.
- **Fast mode in Code.** Codex and Claude Code can run some of their models
  faster, for more of your plan or for usage credits. Fermix now tells its apps
  which models can, with what the harness itself says it costs, so they can show
  a **Fast** switch for a session. Until you move the switch a session follows
  your own settings of Codex or Claude Code; from then on it keeps what you
  chose, on every device, and a fork starts from its source's. A model that
  cannot run faster has no switch. The apps show it once they are updated; this
  is the engine's half.
- **Compress a session in Code.** A long session fills up what its agent can
  keep in mind. You no longer have to wait until Codex or Claude Code makes room
  by itself: you can ask for it between two messages, and the session goes on
  with a summary of what came before. Claude Code also takes a few words on what
  the summary must keep. It runs as a turn with the session's own settings, so
  you can stop it, and it shows one line in the session, never a message of
  yours. Where the session could not be compressed, such as one with nothing in
  it yet, you are told so, with the agent's own words for why. Antigravity can
  be asked too: it takes no words, and its line shows once the turn has ended.
  The apps show it once they are updated; this is the engine's half.
- **Go back to an earlier message in Code.** In a session of Codex or Claude Code
  you can go back to one of your earlier messages and send another in its place.
  The session goes on from there, without what came after it. Or fork from that
  message, and the session stays whole. Claude Code takes a session back no
  further than the last time it was compressed, and a fork goes further. Your
  files stay as they are, unless you ask for them too: Claude Code can give back
  what its own edits changed since that message, in a step of its own. Before you
  decide, Fermix can say how many turns would go and which files would change.
  The apps show it once they are updated; this is the engine's half.
- **A goal for a Codex session in Code.** Codex can work toward a goal by itself:
  you say it once, and Codex starts one turn after another until the goal is done
  or something stops it. You can now set one in Code, with a limit on the tokens
  it may use if you like. All of it is one turn there, with one **Stop** that
  pauses the goal too, and you are told once, when it is over. You can also pause
  the goal, clear it, or go on with it later, and see how far it has come. A goal
  that you set in a terminal goes on in Code in the same way: before, Code took
  such a session for finished after Codex's first turn. Where your plan is used up
  the turn says so and the goal waits. It does not go with Codex's Plan mode, and
  sessions of Claude Code and Antigravity take none. The apps show it once they
  are updated; this is the engine's half.
- **Commands and skills in Code.** Codex, Claude Code and Antigravity each have
  commands and skills that a message can start with, your own and your project's
  among them. Fermix now gives its apps the list that the program itself has in a
  folder, each with the line it says of itself, so an app can offer them as you write.
  In Codex the one you chose goes beside your words, so two skills of one name are told
  apart. A command that has gone since is refused, and nothing starts. Your message
  shows as you wrote it, never the skill's own text. Antigravity says its list as a
  message opens a session, so a folder has none to offer until one has since Fermix
  started. The apps show it once they are updated; this is the engine's half.
- **More folders for one session in Code.** A session of Codex, Claude Code or
  Antigravity works in one folder. You can now let it work in others beside it, such
  as a library that its project uses: you choose them with a message, and the session
  keeps them, on every device, until you change the list. Only a folder you
  allowed for Code on that computer can be added. Each is looked at again before
  every turn: where one is gone, or you withdrew its access, nothing starts and
  you are told which one it is, and a change to its startup files is asked about
  as in the session's own folder. A fork starts with the folders of the session it
  was made from. Antigravity keeps a folder once a session was given it, so you
  cannot take one away from it again: a new session works without it. After
  going back to an earlier version a Claude Code session runs without them, an
  Antigravity session still has them and no longer shows them, and a Codex session
  that has any is refused there while it may write. The apps show it once they are
  updated; this is the engine's half.
- **What a command of Claude Code's own prints shows in Code.** `/context` and the
  like ended a turn with nothing on screen. Their answer now shows as a reply, as
  they run and in the session's history.
- **Codex's Plan mode in Code.** The permissions of a Codex session now have a
  **Mode**, Default or Plan, beside the access and approvals you choose. In Plan
  Codex changes nothing and ends its turn with a plan, which comes to you as a
  card, as a plan of Claude Code's does. **Approve plan** has Codex carry it out
  at once, and the session is in Default from then on. **Keep planning** leaves it
  in Plan for your next message. A Codex without the mode has no such choice, and
  the sessions and defaults you have stay in Default.
- **More to choose from as you review a plan in Code.** A plan of Claude Code's
  can now be approved into the mode you want it carried out in: **Approve plan**
  asks you for each step as before, **Approve, and accept edits** no longer asks
  for changes of files, and **Approve, in auto mode** is there where the model
  has it. In place of **Deny** there is **Keep planning**, and you can say why:
  Claude Code and Codex then plan on with your words, which show in the session
  as yours. So do the words you refuse a step of Claude Code's with in its own
  terminal. The field for the words shows once the apps are updated; this is the
  engine's half. In a terminal's card nothing changes.
- **Stop one background command of Claude Code's.** A command Claude Code left
  running in the background, or a helper that works beside it, can be stopped
  from its own step in Code while the turn goes on. **Stop** still ends the whole
  turn. This is the engine's half; the apps show it once they are updated.

### Changed

- **One tool starts a coding run, whichever harness does it.** Chats and jobs
  had one tool for Codex and another for Claude Code. `coding_run` starts
  either: the one you name, else your default coding harness, else the only one
  installed. With both installed and no default, the agent names one for each
  run. Choosing a default no longer hides the other one. A job or a watcher's
  follow-up that named an old tool now names `coding_run`, and so can start any
  harness you have installed. Such a follow-up waits only while none of them can
  run; a run that asks for one that cannot fails and says why. A skill of yours
  whose `allowed_tools` still names an old tool runs without it, and Fermix says
  so: put `coding_run` there. An earlier version has no `coding_run` and cannot
  run the changed jobs: after going back, set their tools again.
- **`local_offered` is retired.** The switch that put the unshipped on-device
  choice back in setup is no longer read: a home that set it boots, says so once
  in the log, and the next settings save writes the file without it.
- **A computer on your server has one switch for computer use.** It took two,
  **Your screen** and **Computer use**, and a restart. On a computer whose Fermix
  is on a server, **Computer use** among what the server may use there is now the
  only one, and the helper it needs can be installed without a restart.
  Sentences about it say computer use, where they said your screen, and the
  ones that sent you to This Mac or This computer name the page the setting is on.

- **Code asks once for a computer on your server, not twice.** The **Coding
  harnesses** switch on a linked computer is your yes for your desktop apps, so
  Code no longer asks you to press **Continue** for that computer: its sessions
  appear by themselves, and so do the alerts about them. The switch now says what
  it allows. A phone still asks once before it shows a computer's sessions and
  alerts you about them, and the computer Fermix itself runs on is still asked
  about once. Folders are allowed one by one, as before.
- **A second phone is told that another is pairing.** A phone that asked to
  pair while another waited for your answer was dropped with no reason. It is
  now told that a pairing is in progress, and the pairing link names the kinds
  of phone this Fermix pairs.
- **macOS asks about "Fermix Network", not "fermix-iroh".** With "Reach from
  anywhere" on, or with Always On, macOS may ask whether Fermix's connection
  helper may find devices on local networks. The question, and the list in
  System Settings, now use a name you can recognize. If you already answered,
  you are not asked again and your row keeps its old name.
- **Fermix is told never to make spying or break-in software.** Its standing
  instructions now say that it does not write, install or run software that
  secretly watches people, steals passwords or data, damages or locks other
  people's files, or breaks into computers or accounts, whoever asks. Security
  work on systems you own or may test is still fine.

### Removed

- **The chat tool that sent a task to Codex Cloud.** It was off unless you set
  `cloud_enabled`, and it could not work any more: it called a command that the
  Codex you install today no longer has. A `cloud_enabled`, `cloud_poll_seconds`
  or `cloud_poll_max_minutes` line left under `[fermix_core.harness]` in
  `config.toml` is ignored, Fermix names it once when it starts, and the next
  settings save drops it. Runs it made stay in the list of coding runs, and one
  still waiting for an answer ends as interrupted.

### Fixed

- **What you took back in a terminal is gone from Code too.** Where you went back to an
  earlier message in Claude Code, Code went on showing the messages and answers you had
  taken back, among those that count. And a Codex session you took back kept showing
  what it held before, until Fermix next read the whole list. Both now show the
  conversation as it is, while you have it open too.
- **A Codex session that works in more folders than its own runs in Code.** One that
  a terminal had given another folder with `--add-dir`, and every session where
  Codex's settings name such folders, was refused. And its permissions showed as
  Custom, so you had to choose them anew. They now show as what Codex itself calls
  them, such as Workspace write.
- **Codex's own marks no longer show as your words in Code.** An answer you gave to
  a question in Codex itself showed with the tags Codex puts around it. It now shows
  as you gave it. And a message that one Codex session sent another, which Code left
  out, now shows as that session's.
- **A Claude Code session no longer shows as running for days.** One that had
  answered you in a terminal, with a command such as a server still running in the
  background, showed as at work for as long as that command ran, under the day it
  began. It now shows as resting, at the time it last wrote, and **Notify when
  finished** comes when its turn ends.
- **A tool server can ask you something in Code.** When an MCP server that Claude Code
  uses asked for input while its tool ran, the turn ended. In Codex you could only
  decline, a form as well as a tool that Codex asks you about before it runs it. Both
  now come as a card: fill in the form, open the link, or allow the tool once or for
  the session. A form and a link have one no, Decline, and the turn goes on after it. Codex can also remember a tool for good; Code does not offer that, so
  choose it in Codex itself.
- **An answer to a Claude Code terminal session given in one Fermix app moves it
  on.** Where a second Fermix on the computer showed the same question, Claude Code
  could go on waiting until it was answered there too, or in the terminal. The first
  answer now counts, and the question leaves the other app. Each Fermix there has to
  be on this version.
- **A yearly job goes on past a leap year.** Fermix looked no more than 365 days
  ahead for a job's next run. Where a 29 February lay before the next run, a
  yearly job was switched off as it came due and did not run, and a job for
  29 February itself could be set up only in the year before it. Fermix now looks
  eight years ahead. Setting up a job whose next run is far off is quick too, where
  it could take seconds on an older computer.
- **Your server learns at once what a newly installed screen helper can do.**
  After an install while Fermix ran, it was told only of the basic clicks and
  keys until its first task on that screen.
- **The screen permissions of a computer on your server read right.** They showed
  as not granted, though macOS had granted them, unless a second switch was on.
- **iMessage can be set up once Fermix is on a server.** Channels showed a row
  named "imessage" whose **Set up…** and switch did nothing until a Mac was
  letting the server use Messages, and the row was there with no Mac in the home
  too. It is now there from the moment a Mac belongs to the home, and works.
- **Disconnecting a computer asks once.** When something else on that computer
  was asking the server at the same moment, the server did remove it but ended
  the connection as an error, so Fermix said it could not tell your server and
  asked whether to disconnect anyway.
- **An upgrade over a slow line no longer goes back to the old version.** With
  computer use or computer history on, a version with a newer screen helper
  downloaded it before it answered at all, and `fermix upgrade` waits ten seconds
  for that answer. Fermix now answers first and fetches the helper after that, so
  the two features come a little later on a slow line, and the upgrade stays.
- **The Code list goes on following your sessions by itself.** When what watches
  the session folders had stopped a few times since Fermix started, the list
  changed only now and then until you pressed **Refresh**. The same went for a CLI
  that had no session yet when Code first looked.
- **A restart refused for a coding session says so.** `fermix restart` while one
  worked answered that another operation of this kind was running. It now says how
  many coding sessions work, and to let them finish or stop them first.
- **A failed backup no longer hides the rest of Always On.** While a backup had
  failed or was over three days old, or the server's disk was nearly full,
  Always On showed only that: **Add a computer**, **Move back** and the server's
  details were gone, and a computer waiting to be added could not be. They now
  stay beside the problem. `fermix always-on add-computer` works then too.
- **The app no longer reconnects every second while a computer joins.** While a
  computer waited to be added to a Fermix, or its home was moving to a server,
  every connection of the app's chat ended in an error and was tried again a
  second later. The app is now told where the join or the move stands, keeps
  what you wrote, and tries again every few seconds.
- **Only the chat says that your message is kept.** While its server could not be
  reached, a computer said "Fermix keeps your message until it is back." of
  everything: settings, setup, Always On's steps, a file or a picture too. Those
  now say only that the server is unreachable.
- **The key your voice robot knows Fermix by is out of a command's reach.** A command
  or a file tool that Fermix ran could read it. The sandbox now keeps it closed, as
  it does the keys of your phones and linked computers.
- **Traces no longer keep the keys a chat or a tool's answer showed.** The files
  under `traces` in Fermix's folder held them as they were. A key of a well-known
  shape, and a value beside a name such as `api_key` or `password`, are now hidden
  before a trace is written. Traces written earlier stay as they are until Fermix
  removes them, after 14 days unless you keep every trace.
- **An update no longer cuts off a server's backup.** When an Always On server
  installed an update while it was making or sending a backup, it restarted at
  once and the backup failed. The restart now waits until the backup is stored,
  ten minutes at most, as it already waits for work on a computer. The reboot a
  Debian update asks for, at 04:00 UTC, now waits for both the same way. The
  Fermix that is running decides this, so the update that brings the change can
  still cut one off; the ones after it wait.
- **A command whose reader is gone ends.** `fermix devices | head -1`, say, printed
  its line and then never ended.
- **A phone that is turned away no longer reads as a crash in the log.** When
  Fermix closed a phone's connection for a reason of its own (a phone you
  removed, a key it does not know, a newer connection from the same phone, a
  pairing you denied), the log got an error-level crash report beside the line
  that names the reason. The line stays and the report is gone. A real fault in
  a phone's session is reported as before.
- **Asked how to go back to the version from before an update, Fermix says what
  that does first.** It used to say an older version always runs on your home. One
  from before Code may refuse to start there, or start without your coding runs
  and drop the newer settings at its next save.
- **A session of Claude Code's whose plan you approved no longer reads Plan.**
  Claude Code leaves that mode as it carries the plan out, and Code did not say
  so: the session still read **Plan**, and your next message could start there
  again. It now keeps the mode Claude Code went on in.
- **The Code list shows at once that a folder's startup files wait for you.**
  When a coding run from a chat or a job changed the files a coding harness
  starts from, the sessions in that folder went on looking ready in an open app
  until something else moved the list. They now say that the files wait as the
  run ends, and stop saying so as you confirm the change in the chat or put the
  files back.
- **Hidden characters in a command show on Code's cards.** A command can hold some
  that do not show, or that turn the text around them, so a card could read as
  another command than the one it was for. Such a character now stands on the card
  as its code, such as `\u{202E}`. So it does in a question, a plan and the change
  of a file.

## [0.23.0] - 2026-12-30

### Added

- **Code: work in your own Codex and Claude Code sessions from the Fermix
  apps.** The apps' Code page lists the sessions of the Codex and Claude Code
  CLIs on your computers, the ones you started in a terminal among them. Open
  one, read what it did, write to it, or start a new one with its folder, model,
  effort and permissions. What the harness asks comes as a card with the whole
  action on it, and only you answer it. Fermix's own agent cannot open, steer or
  answer these sessions; what it can read of them is under **Where each coding
  project stands** below. A turn goes on when you close the app, and its result
  waits for you. Any number of sessions can work in one folder. A session can be
  steered while it works, stopped, or forked, and can write to another on the
  same computer. One that is open in a terminal takes no message from Fermix
  until you close it there, since the terminal would not show it; **Fork** goes
  on in a copy at any time. Runs a program started, such as `claude -p`, the
  Agent SDK or `codex exec`, stay out of the list, and a filter shows them. A
  session from a terminal with telemetry off keeps it off. Each computer asks
  once before its sessions are shown and once for each folder, and a computer
  linked to an Always On server has a switch of its own, off until you turn it
  on there. Turns run on the CLI's own sign-in and permissions, outside Fermix's
  sandbox. Asking for coding work in a chat or a job works as before and keeps
  its own permission.
- **Dictate into the message box and watch the words arrive.** The engine
  side of live dictation: an app sends what you say as you say it and gets the
  words back while you speak, corrected as they settle. **Dictate with**, in a
  Dictation section of its own under Voice in Settings, says which provider
  writes: the same as Voice notes until you choose OpenAI (its
  `gpt-live-transcribe`, whatever model voice notes use), SpaceXAI or
  Deepgram. When that provider has no key, or cannot do this (on-device
  transcription), the app is told so at once, and told of another provider
  that has a key; Fermix never switches by itself. Ten minutes at most. On a
  slow connection the words come later: once you stop, the engine waits for
  the rest while anything still moves, for up to two minutes, and says so when
  it has to give up. A paired phone whose app can do it dictates live the same
  way. The clip Code records on Linux and on a phone goes to the same provider.
  With OpenAI the first words need not wait for a connection: an app that asks
  for it has the engine connect while the app is in front, and keep that
  connection open until it is not. No sound is taken or sent before you start.
  What you say and what is written stay out of the logs and the traces. Voice
  notes and meetings keep their models and what they cost. It is companion
  protocol 9, and 10 for the connection made ahead of time, and needs an app
  that speaks it; apps on 7 and 8 are served as before.
- **Keep every trace.** A new switch, **Keep every trace**, under Settings >
  Memory > Traces in the Mac and Linux apps (`fermix settings set traces
  trace_retention_keep_all=true` on an install with no app, or
  `[fermix_core.trace_retention] keep_all = true` in `config.toml`), stops
  Fermix removing traces. It is off by default, and Fermix keeps 14 days of
  traces and at most 1 GiB as before. On, Fermix removes none, and the traces
  grow until you delete them; on an Always On server that includes the text of
  prompts and replies, which otherwise goes after about a day. It needs no
  restart: the next hourly pass reads it.
- **Export traces to Arize Phoenix.** Fermix can send its traces to Arize
  Phoenix, beside Opik or instead of it. Set `FERMIX_ARIZE_PHOENIX_ENABLED=1` in
  the environment Fermix starts with, and `FERMIX_ARIZE_PHOENIX_BASE_URL` where
  it is not `http://localhost:6006`; `FERMIX_ARIZE_PHOENIX_PROJECT` names the
  project. Each of the two has a queue of its own, so one that cannot be reached
  costs the other nothing. It is off by default, `fermix doctor` says where
  traces go, and the Mac app has no setting for it. In both, a voice call with
  all it handed to the agent is now one trace.
- **Mistral 5 Flash on the Mistral provider.** The Mistral model list offers
  `mistral-5-flash`, Mistral's fast open-weight model, a public preview. A
  conversation on it compacts against the 1,048,576-token window Mistral's API
  serves. The default stays `mistral-large-latest`.
- **GPT-Live-1.2 in Talk to Fermix, and OpenAI's newer Live voices.** The
  Voice model menu offers `gpt-live-1.2`, OpenAI's newest GPT-Live model, above
  `gpt-live-1.1`; a call on it hears, speaks and hands tasks to the Fermix agent
  as on the other GPT-Live models, at the same price for its audio. Its voice
  sees only on a build that carries the WebRTC helper (below); otherwise it
  stays blind, and the phone's camera still reaches the agent as a still at
  each hand-off. A setup that names GPT-Live
  without a model still lands on `gpt-live-1`. The GPT-Live voice menu, here and
  for phone calls, now holds OpenAI's whole Live voice table, forty-eight voices
  in all, each accepted by every GPT-Live model.
- **Show Fermix your Mac's camera or screen during a call.** On GPT-Live and
  Grok, a call from the Mac app can now turn on the Mac's camera or share its
  screen, one at a time. The voice still sees nothing: when you ask about what
  is shown, it hands the question to the Fermix agent, which reads the newest
  picture, as it does for the phone's camera. Settings > Voice has **Share a
  camera** and a new **Share your screen** switch, both on by default; the
  screen switch shows under every model, Realtime's included, where it lets
  the voice watch the screen when asked. Screen sharing is no longer turned off
  when the voice model moves to Grok (a home that moved to Grok before this
  release finds the screen switch off, and turns it on there). A still screen
  stays visible to the agent for as long as it is shared. Pictures are never
  kept. It needs a Mac app release that carries the controls.
- **A GPT-Live-1.2 voice that sees what the call shows.** On a Mac whose build
  carries the new WebRTC helper (`fermix-webrtc`, which no release carries yet;
  a source checkout places a local build in
  `apps/fermix_core/priv/webrtc_helper/bin/`), a `gpt-live-1.2` call that can
  show a camera or the screen connects to OpenAI over WebRTC, and its voice sees
  the newest picture itself: it speaks of it when asked, and still hands the
  agent the newest picture with each task. The app is told the voice sees. The
  minutes a camera or the screen is on are priced at OpenAI's video rate, 7
  cents a minute instead of 5, counted by Fermix's clock. A WebRTC connection
  that fails ends the call with its own reason (a network that does not carry
  UDP to OpenAI, OpenAI refusing the session in its words, the helper failing);
  nothing falls back to the WebSocket. A chat OpenAI refuses to start the call
  with is left out, as on the WebSocket, and the call goes on. The app listens
  once the voice is up, which greets you first. Other models, Grok, an Always On
  server and a build without the helper keep the blind voice.
- **Where each coding project stands.** Four minutes after a Code or terminal
  session of Codex or Claude Code goes quiet, its own agent sums the whole
  session up, in a copy of the session that may run nothing and is not kept. The
  next recap replaces that one. What was settled on the way, such as a finished
  stage or a decision and its reason, is kept as a list beside it that is only
  added to, each line with its time, so a later recap drops none of it. Ask
  Fermix in your private chat how a project stands, or set up a job that tells
  you each morning, or that keeps one of your lists by it, from every computer
  of the home; the tool behind it, `coding_brief`, is never offered in a group
  or to a guest. It is on for every folder you approved for coding, with a
  switch for each project that deletes what is kept of it, and each recap is one
  small turn on the session's own sign-in and model. A session from before the
  update has a recap once it works again.
- **See what an edit changed, in Code.** A step that edits a file now names
  each file, how many lines it added and removed, and its first changed lines,
  while the turn runs and in the session's history, on a phone too. **View
  more** opens the rest of what that step changed, not the whole file. A file
  that can hold secrets, such as `.env`, or that lies in a hidden folder shows
  its name and totals only; its lines stay on the computer. A file changed by
  a shell command shows no lines. It needs an app that draws it.
- **Answer Claude Code's terminal from a Fermix app.** What Claude Code
  asks your approval for in your own terminal comes to your Fermix apps too,
  where you allow it once or deny it. Where Claude Code suggests a rule, you
  can also always allow such a call, for the session or as a saved rule, and you
  can approve a plan and answer a question there. The terminal goes on asking,
  and the first answer counts. It is on by itself where Claude Code is
  installed: Fermix puts a small plugin into Claude Code on that computer. A new
  switch, **Show Claude Code's terminal requests in Fermix**, with the coding
  permission in Settings and on the setup page, turns it off and removes the
  plugin. Where it cannot be on, or went off by itself, the text under it says
  why. Turn it off before you remove Fermix from a computer. It works for
  terminals on the computer your Fermix runs on, not yet for those of a computer
  linked to it, and not for Codex. The Linux packages now require `curl`, which
  the plugin calls.

### Changed

- **A new Fermix may start Claude Code and Codex from your chats and jobs.**
  **Allow coding from chat and jobs** is now on from the start in a home that is
  set up new, so asking for coding work needs no permission first. Such a run
  uses that CLI's own sign-in and can change files in the folder it works in,
  and a guest still cannot start one. A home you have already keeps what it has,
  on or off, and so does a server that takes over a home. Turn it off in
  Settings > Code or on the setup page.
- **Claude Code and Codex are called coding harnesses.** What Fermix called a
  coding agent is now a coding harness, or harness for short: the page in
  Settings and in browser setup, the switch under **This computer**, and every
  message about a run or a session. Only the words change. Your approval,
  sign-ins, `config.toml` keys and commands stay as they are.
- **Shorter descriptions under Voice.** Each row of the Voice settings now has
  one line under it at most, and none where its name already says it.
- **A voice call has one limit, its length.** **Stop a conversation at**, the
  limit on what one call may cost, is gone from the Voice settings, browser
  setup and `fermix setup` (`--realtime-max-cost-cents`), with the two
  environment variables that set it (`FERMIX_REALTIME_MAX_COST_CENTS` and its
  long form). It ended a call at an estimated dollar unless you had changed it,
  which cut a Grok call off after about twelve minutes. **End a conversation
  after** is the limit now, 15 minutes unless you change it, so raise it with
  the price of a long call in mind. What each call cost is still counted and
  kept. A `config.toml` that sets `max_estimated_cost_cents_per_session` loads
  as before; the key does nothing, and the next settings save drops it. On the
  OpenAI Realtime models the voice still stops watching your screen after about
  50 cents of pictures in one call, and the call goes on.
- **A task that goes on after its voice call ended leaves your screen alone.**
  On GPT-Live and Grok a task can outlive the call that started it. It then no
  longer controls your computer or your own browser tab, since nobody is on the
  call to watch or stop it. It finishes what it can without them, and its reply
  says what is left.
- **The computer use helper has its own name on a Mac.** In System Settings it
  is now **Fermix Computer Use**, with an icon of its own, where it had the
  Fermix app's name. Older copies of the helper are removed once the new one is
  in place.
- **The GPT-Live voice's own instructions are shorter.** `LIVE.md` now follows
  OpenAI's guide for these models. A file you never edited is replaced at the
  next start; one you edited is kept as it is.
- **A compacted conversation is its summary and the last few exchanges.** When a
  long conversation is compacted, Fermix summarizes the older part and keeps the
  newest part word for word. The part it kept had grown with the models'
  windows, to as much as 100,000 to 125,000 tokens, so most of a compacted
  conversation was still the old conversation. It now keeps about 8,000 tokens
  of the newest exchanges on every model, less on one with a very small window,
  and the summary carries everything older. It keeps or summarizes an exchange
  whole (your message and the replies to it), so a reply is never kept without
  the message it answers, and the newest exchange is kept even when it is larger
  than that. When the older part is more than one summary request can take, the
  same compaction goes on to summarize the rest, where it used to stop once the
  conversation fit. When compaction starts is unchanged.
- **Fermix may send two open-loop check-ins a day, not one.** A check-in is
  the short message Fermix sends on its own when something it is following
  for you has come due and you have not been in touch. One a day was the
  most, across everything it follows, so a second loop that came due the same
  day waited for tomorrow. Now a second check-in can follow the first, at
  least three hours later and about a different loop. The same loop is still
  never raised by message twice in a day, a third check-in waits for the
  next day, and none arrives outside your active hours.
- **An approval you answered in the app stays readable.** Answering a card in
  a Fermix app wrote the command behind the button into the chat, such as
  `/skills approve` and a code, and the card was gone, so later nothing said
  what you had approved. Your answer now keeps the card: what was asked, its
  details, and whether it was approved, always allowed, denied or expired. An
  app that draws it shows that in place of the command, today and after a
  restart, on whichever device you answered. The code is not kept, and chat
  search no longer finds these commands. Answers to skill proposals given
  before this release get their card at the first start, since the proposal is
  still on record; for the other kinds nothing was kept, so they stay as they
  are. No protocol version: an app that does not read it (`answers_approval`
  on a history message) shows the command as before.
- **The card for a change to your Soul file says only what it asks.** In the
  apps it still carried sentences written for a chat without buttons, such as
  "tap the command below". It now shows the change and how long it waits.
- **A coding run leaves a session that is open in a terminal alone.** A chat or
  a job that asked Claude Code to resume a session another app had open went on
  in it all the same. The terminal never showed that and went on from its own
  conversation, so the two mixed in one session. Such a run is now refused and
  says why, until you close the session there.
- **Work in a git worktree is checked against the main checkout's settings
  too.** Claude Code reads one file of a repository's main checkout,
  `.claude/settings.local.json`, in every worktree of it. Fermix looked only at
  the worktree's own files, so a hook written there could run in the next
  worktree session unseen. A changed one now waits for your review before a Code
  session, or a coding run from a chat or a job, starts in a worktree. A rule
  you always allow in a Fermix app asks for none. Fermix only reads that file. A
  changed `.codex/hooks.json` in the folder waits for your review as well.
- **Reach from anywhere runs on iroh 1.7.0.** The `fermix-iroh` helper every
  build carries is now 0.5.0. Two ends that both run it, such as a computer
  and its Always On server, now agree their connection's keys with a
  post-quantum key exchange (X25519MLKEM768). A phone or a computer on an
  earlier iroh connects as before.
- **The computer use helper's menu bar item is its icon.** While Fermix works
  inside one window on a Mac, the helper's item at the right of the menu bar is
  now its own icon in one ink, the Fermix pet at its laptop, where it was a
  plain character: two bars cut into the laptop when paused, lighter when the
  window cannot be reached. Its menu still has **Pause** and **Stop**. This
  comes with the computer use helper compux 0.13.4.

### Fixed

- **A plugin whose helper program stopped says so.** Obsidian and Tesla run a
  small program of their own on your computer. One that quit as it started,
  because the vault folder had moved, say, left its plugin reading **Turned on
  and ready** with no tools behind it. Settings, the browser setup page and
  `fermix doctor` now say that it stopped, and the first two repeat the last
  thing it said. **Check again** starts it again, and a hosted plugin's lost
  connection too, and says how that went. The program also gets only the
  settings of its own plugin, where it used to get everything in Fermix's own
  environment, and it is started again when its plugin is updated.
- **A plugin that is installed again is used at once.** One a move to another
  computer brought along, or one that was on and that you installed again in
  Settings, stayed without its tools until Fermix was restarted.
- **A plugin or MCP server you turn off during a check stays off.** A check, a
  finished sign-in or a stored key could start its program again just after you
  had turned it off, with the settings from before.
- **A secret that is missing from the keychain is asked for again.** After a
  move to another computer, say, a plugin's token or a sign-in's client secret
  could be named in Fermix's settings and not be in the keychain. Settings
  called it present, and Fermix sent the service a placeholder in its place. The
  plugin now says what it waits for, and the other sign-ins are untouched. A
  model provider whose key is missing that way no longer reads as set up.
- **A plugin download that could not be checked is no longer called a wrong
  one.** On a computer without `cosign`, the program that checks signatures,
  Settings said that the download did not match its signature. It now says what
  is missing. The Mac app and the Linux packages bring `cosign` with them.
- **GitHub, Notion, X and Tesla can be disconnected again.** A sign-in that
  carries no email address showed no **Disconnect**, in Settings or on the
  browser setup page.
- **A provider sign-in that renews itself no longer reads Reconnect needed.**
  Settings said so of a Claude or SpaceXAI sign-in whose short-lived token had
  run out, though Fermix renews it by itself, and called one that did have to be
  made again connected.
- **A harness you signed in to again no longer reads signed out.** After a run
  that failed to sign in, Settings and doctor went on saying signed out until
  another run worked or you pressed **Check again**. A check that Code makes
  now settles it too.
- **A scheduled job can read back what it remembers.** When a job's run looked
  up one of its notes by name, asked for all of them, or saved one, the memory
  tool failed with `no function clause matching in
  FermixCore.Memory.Store.assert_scope!/1`; only a search worked. A job now has
  notes of its own: what one run saves, its later runs read, and no other job
  does. A run is told so, and a lookup that finds nothing names what the job
  has kept, so a job no longer starts over because it guessed another name. A
  long-term fact saved from a job reaches every conversation, as before.
- **A scheduled job that waits its turn is no longer skipped.** Fermix runs
  four scheduled jobs at once and the rest wait. A repeating job that waited
  more than an hour was treated as missed: it was skipped to its next time with
  only a line in the log. It now runs once, late, as soon as there is room, and
  so does a job's quiet retry. A job that came due while Fermix was off or the
  computer asleep, more than an hour before it was back, is still skipped.
- **A coding run from a chat or a job says why it could not work.** One whose
  Claude Code sign-in had run out ended with a bare exit code. It now says that
  the sign-in is needed and how to do it. A rate limit, a spending limit, a busy
  service and a model that is not available are named too.
- **Stopping a coding run stops the commands it started.** A command the harness
  had started could go on working in the folder after its run was ended.
- **A web page's own tools work again.** Current versions of Chrome refused
  every call Fermix made to a tool that a page offers through WebMCP, and Fermix
  went on by clicking through the page instead.
- **`fermix doctor` and `fermix home import` finish on a Linux computer that
  keeps its secrets in the desktop keyring.** Both could stop with an error when
  they asked the keyring whether it answers.
- **`fermix upgrade` names the app where the app does the updating.** On a Linux
  computer with the Fermix desktop app, `fermix upgrade` and `fermix doctor`
  gave package commands that could not update it. They now point to Settings >
  Updates in the app.
- **A voice call ends when the app stops listening.** An app that no longer read
  what Fermix sent left the call open, and billed, until its time limit. It now
  ends after about ten seconds.
- **A call started while the last one is still ending goes through.** The second
  call never started, and the app was told nothing.
- **A phone call on Grok opens with what it is for.** When the person who
  answered a Grok call did not speak first, the voice opened with something
  made up instead of the call's task. It now opens with the task.
- **A call on a poor network ends when its time is up.** On the OpenAI Realtime
  models every reconnect gave the call its whole **End a conversation after**
  again, so one that kept dropping could run on well past it. The time now
  counts once, from the start of the call.
- **An app connected to a server no longer goes silent when both send a lot at
  once.** When the app and the server each had much to send, each could wait
  for the other to read first, and nothing arrived in the app until it
  connected again. The server now goes on reading while it waits.
- **A phone can scan the pairing code in a terminal.** `fermix pair` drew its
  QR code wider than most windows, so the lines wrapped and no phone could
  read it. It is now half the size, so it fits an ordinary window, and is black
  on white whatever the terminal's colours.
- **A meeting on a slow connection keeps its last sentences.** When a meeting
  ended, Deepgram or SpaceXAI had ten seconds for the rest of the transcript,
  also when sound was still on its way to them. The ten seconds now count from
  the last thing that moved, for up to two minutes. When a connection is too
  slow to carry the whole meeting, the notes say that they have gaps, and sound
  that had not left when a connection broke is sent again on the next one.
- **Meeting notes written through SpaceXAI hold each sentence once.** SpaceXAI
  sends what somebody says in pieces and then once more whole, and both went
  into the transcript, so everything was in it twice and the summary read it
  twice. The transcript now keeps the pieces, with who said each. Transcripts
  already written stay as they are.
- **From this release on, a home can go back to an older Fermix, though not to
  one before this, and come forward again without losing a setting.** Every save
  now stamps `config.toml` and `machine.toml` with a settings generation
  (`[fermix_core.settings]`). An older Fermix that starts on a home a newer one
  saved runs without the settings it does not know, names them once in the log
  and writes them back unchanged when it saves, where it used to refuse to start
  on the first key it did not know. It still refuses, naming the setting, a
  value it must not run without, such as a chat provider it does not know.
  `memory.db`, `device/coding.db` and `device/history.db` now record which
  migrations a reader must know, and an engine that lacks one refuses the store
  by name and changes nothing in it.
- **A home this release has run on cannot go back to an older one.** No older
  release reads it. Code moves the one-shot runs into the machine ledger in
  `device/coding.db`, whose floors are now 2, 26, 29, 33 and 37: `v0.22.1` and
  older releases check no floor and would not see those runs. The settings are
  at generation 6, and those releases refuse to start on keys this one writes.
  `memory.db` and `device/history.db` raise no floor. If an update goes wrong,
  install this release again. `docs/RELEASING.md` says what going back takes by
  hand.
- **OpenAI Codex on a ChatGPT sign-in now reads OpenAI's prompt cache.** That
  route keeps its prompt cache per `session-id` request header, and a request
  without the header reads and writes no cache. Fermix sent none, so every
  step of a turn or a scheduled job sent its whole context uncached: in one
  home's traces 8% of the prompt tokens on this route were read from cache,
  against about 80% on Claude. Requests now carry the header with one opaque
  value per conversation (a digest: the channel and the chat id cannot be read
  from it), so a step reads what the earlier steps of its conversation sent,
  and a chat's next turn reads the turn before it for as long as OpenAI keeps
  it. The system prompt is not covered: it travels in the `instructions`
  field, which OpenAI's cache leaves out.
- **A Claude model through OpenRouter now reads the prompt cache, and
  OpenRouter and Venice keep a conversation on one host.** OpenRouter caches a
  prompt on Anthropic's models only when the request asks, and Fermix did not
  ask: a tool loop on a Claude model read nothing from the cache on any step.
  Every OpenRouter request now carries a request-root `cache_control` marker, so
  OpenRouter places the breakpoint itself; the same loop then read 97% of its
  later steps' prompt and cost about a quarter as much. Both routers serve a
  model from several hosts and a request reads only the cache of the host it
  lands on, so a request now names its conversation, as `session_id` to
  OpenRouter and `prompt_cache_key` to Venice: on OpenRouter the later steps of
  a loop read the cache 55 times in 56 with the name and 28 in 35 without, and
  on Venice they read 87% of their prompt with it and 78% without. The name is
  the digest OpenAI Codex's `session-id` carries. Mistral and Grok were measured
  the same way and read the cache as they are sent (85% and 88% of the later
  steps' prompt), with no gain from a name, so their requests are unchanged.

## [0.22.1] - 2026-12-12

### Added

- **Every build now carries the phone helper a call on Grok needs.** 0.22.0
  made **Calls with** a choice between GPT-Live and Grok, but no build carried
  `fermix-sip`, the phone helper a Grok call is placed through, so choosing
  Grok made the Phone calls status read Needs setup, naming the helper. The
  Homebrew and standalone binaries, the Linux packages and the engine the Mac
  app bundles now each carry it, so the status no longer names it; the Mac app
  has it once an app release bundles this engine. The helper is a release of
  its own (`tezra-io/fermix-sip`), pinned by checksum: its signatures are
  checked before a Fermix release is built, and every build is checked to
  carry exactly the pinned helper before it is published. Its third-party
  notices travel beside it, and the Linux packages also install them as
  `/usr/share/doc/fermix/fermix-sip-THIRD-PARTY-NOTICES.txt`. A source
  checkout installs the helper with `mix fermix.sip_helper`. No real call has
  been placed on Grok yet.

### Fixed

- **A place search on Apple Maps reports why it really ended.** When an Apple
  Maps search was stopped because its answer was too large or took too long,
  and its helper exited at that same moment, Fermix reported that the Apple
  Maps helper could not be started. It now reports the search's own outcome.
- **Fermix's memory database is closed before its store reports it has
  stopped.** The store was stopped without closing its database, which was
  then closed, and its write-ahead log folded in, a moment later. It is now
  closed first, so nothing is written to the database file after the store
  has stopped, and a close that fails is logged.

## [0.22.0] - 2026-12-12

### Security

- **A file name can no longer add to the upload that carries it, and an
  answer is unpacked only where Fermix asked for it.** Fermix's HTTP library
  now escapes a quote or line break in the name of a file Fermix uploads (a
  Telegram, Discord or WhatsApp attachment, an image edit, a voice note sent
  for transcription), so such a name can no longer inject a header or a part
  into the request. It also no longer decompresses an answer, or unpacks one
  that arrives as an archive, unless Fermix asked for that, so a small hostile
  reply cannot expand to fill memory.
- **A scheduled job no longer reaches your lists or trips through its
  skill.** A job is meant to read or change your lists and trips only when it
  was set up asking for that, which Fermix allows only from your own private
  chat before the request has read anything from outside. A job set up with no
  tools of its own but tied to a skill that lists a list or trip tool could
  read and change them anyway, and such a job could be set up, or tied to
  that skill later, from any conversation. Such a job now gets neither. If a
  job of yours should keep working with your lists or trips, set it up again
  from your own chat, asking for it to use them.

### Added

- **A provider's newest models can be picked without waiting for a Fermix
  update.** With an API key connected, the OpenAI, Anthropic and SpaceXAI
  model menus (the Mac and Linux apps, browser setup, a cue's model choices)
  now show the provider's own current list in place of Fermix's built-in
  one. Fermix reads each list shortly after it starts and once a day, and
  keeps the models released in 2026 or later that the provider has not
  marked for retirement and that are one of Fermix's built-in models or a
  newer version of one. A newer version runs on what Fermix knows of the
  nearest built-in version at or below it (its context budget, output limit,
  image input and reasoning-effort ceiling), never in Fast mode, whether you
  pick it from the menu or type its id. The
  built-in list still shows on a subscription sign-in, with no API key,
  until the first read, and after a first read that fails; a later read
  that fails keeps the list already read. The apps' Doctor says which list
  each connected provider shows and why. Mistral keeps its built-in list,
  and the providers that already listed their own models are unchanged.

- **GPT-6.3 Astra is in the built-in model lists.** OpenAI's GPT-6.3 Astra
  (`gpt-6.3-astra`) follows GPT-6 Astra in the built-in OpenAI list, and on
  OpenRouter and Vercel AI Gateway, so it shows even where the provider's own
  list is not read; no provider's default changes. Fast mode applies to it,
  and a conversation on it compacts where the rest of the GPT-6 generation
  does, on an API key and on a ChatGPT sign-in, which offers it whenever the
  account does.

- **Phone calls can use Grok.** **Calls with** under Phone calls is now a
  choice: GPT-Live, as before, or Grok, SpaceXAI's voice
  (`engine = "xai_realtime"` in `[fermix_core.phone_calls]`). A home that
  never chooses stays on GPT-Live, whose calls are unchanged. xAI cannot dial,
  so on Grok Fermix itself is the telephone: a phone helper, `fermix-sip`,
  places the call over your same Telnyx connection and carries its audio, and
  Fermix passes that audio to and from Grok. A Grok call needs your SpaceXAI
  API key (the SpaceXAI provider's own; an OpenAI key or a SpaceXAI sign-in
  does not place one), the phone helper, and, on a network that goes through a
  proxy, SpaceXAI and Telnyx listed in `proxy_bypass`; your caller number and
  the connection's username and password are the ones you already set. No
  release carries the phone helper yet, so until one does, choosing Grok makes
  the Phone calls status read Needs setup, naming the helper. On a Grok call
  Fermix hears Telnyx itself, so a busy line or a declined call is said as
  such and ends as one nobody answered does, and a call Telnyx refuses is
  reported in Telnyx's own words; the voice starts before anything is dialed,
  so a refused SpaceXAI key dials nothing; and the voice hangs up by itself
  once the conversation is over, while Fermix still presses the keys, looks
  things up and reads the outcome. The call's audio passes through your
  computer and its network, so their quality is the call's: a Mac is kept
  awake for the call, and an answered call with no sound coming through is
  hung up, its report saying your network may not carry call audio. Voice time
  is Fermix's own timing. A Grok call whose end was never confirmed holds the
  one call slot for 15 minutes from the dial, not GPT-Live's two hours, since
  Telnyx ends a call that carries no audio; that bound is a placeholder until
  a real call measures it. Each call keeps the engine it was placed with, and
  Fermix never moves a call to the other engine. Everything else is as on
  GPT-Live: who can be called, the brief, the confirmation in your chat, one
  call at a time and twenty attempts in any 24 hours, the limits on a call,
  that it says it is an AI, no incoming calls, nothing recorded, and a report
  that only reports. No real call has been placed on Grok yet.
- **An approval card can carry Always allow.** The question Fermix asks
  before a turn that read outside content sets up, or points elsewhere, a job
  that signs in to websites has three answers: Approve, Deny, or Always
  allow. Telegram drew all three as buttons; the card in the Mac and Linux
  apps and on the phone had two, and you typed `/always`. The card now
  carries the third answer too (`always_command` on `approval`, on the
  phone's wire and the computer apps' chat), so an app that reads it draws
  all three. Nothing else moved: no
  protocol version, no capability, and the answer is the `/always` command
  that already existed. An app that does not read the field keeps Approve and
  Deny, and the card's words still say that `/always` can be typed.
- **A reply that only repeats how an approval card ended names the card.**
  Answering a card in the Mac or Linux app or on the phone, by a tap or by
  typing `/deny` or `/confirm`, wrote a reply such as "Denied." or
  "Approved." under a card that already showed it. That reply is still
  written and sent, and now names the card it repeats (`echoes_approval` on
  `row`, `text_done` and a history message, on the phone's wire and the
  computer apps' chat), so an app that
  shows the card ended may hide it, and leave it out of the chat list's last
  line, the unread count and a notification. It still draws the reply under a
  card that offered Always allow and ended approved after an answer sent from
  elsewhere, since an Always allow and a plain approval end such a card alike
  and only the reply says which it was. An app told that the card ended is
  told so before the reply that repeats it, and no phone is pushed for such a
  reply. Only a reply that says nothing more is named: "Denied." and
  "Approved." for a question waiting in its call, Always allow's "Approved.
  Fermix will not ask this again.", "Not sent: the command was not approved."
  for a held command, and the line a denied sandbox or SOUL.md change gets. A
  reply that says what a change did or why an answer failed is not. No
  protocol version and no capability: an app that does not read the field
  draws the reply as before, and every other chat gets the same words as
  before.
- **Quick answers under a question, in a Fermix app that draws them.** When
  Fermix's reply ends by asking you to choose among two or three short
  answers, a Fermix app (on a phone, or the Mac or Linux app's chat) that says
  it draws them shows those answers under the reply, and a tap sends that answer as your own message, as if
  you had typed it; anything that needs your yes still asks on its card.
  Most replies offer none, and the reply still names every answer in its
  words. Fermix decides when to offer them (`offer_replies`, offered only on
  a turn from a Fermix app that draws them); each answer is plain words of
  at most 32 characters, never a link, a command or the words of an approval
  card's answer (Approve, Deny, Always allow), and never holds a character
  you cannot see, so an emoji drawn with a hidden selector is refused where
  a plain one passes, and Fermix is asked for plain words. A Fermix app that
  does not draw them, Telegram and every other channel are sent the same
  words as before, with no answers to tap; an app that names more than this
  Fermix reads in its hello, or names one it does not know, keeps its chat.
- **An email Fermix drafts shows as a card, in a Fermix app that draws it.**
  When you have Fermix write an email, a Fermix app (on a phone, or the Mac
  or Linux app's chat) that says it draws email drafts shows each draft as a
  card under the reply, whether or not a mail plugin is connected: the
  subject and the body, every recipient in full once Fermix knows who the
  mail goes to, and, with Gmail or AgentMail connected, the mailbox it would
  leave from, which Fermix fills in itself (Gmail with the address you
  signed in with, AgentMail with the inbox the draft names when that is an
  address, which AgentMail will not send from unless it is yours). A mailbox
  and a recipient are needed only to send. With no mail plugin connected,
  Fermix keeps the draft on the card for you to copy and does not bring up
  sending, whether the draft has a recipient or not, unless something else
  you added can send mail. With Gmail or AgentMail connected, a draft with
  no recipient yet gets a short question about who the mail goes to, and
  otherwise Fermix's reply is a short sentence, usually asking whether to
  send it. Up to three drafts can ride one reply: for versions of one mail
  Fermix asks which one to send, for separate mails whether to send them,
  and if any of them has no recipient yet it asks for that first.
  In an app that also draws quick answers, Fermix is asked to offer
  that question's answers too, such as Send it and Not now, or Send both,
  and to ask in words when no three answers cover it; a tap is your OK just
  as typing "send it" is. Fermix is asked not to bring up sending when you
  said not to send or asked only to see, check or rephrase a draft. A
  draft card sends nothing and saves nothing in your mailbox: sending still
  waits for your OK and goes through the mail plugin as before, and saving
  to Gmail's own drafts happens when you ask for that. The message is kept
  with each draft written out in words after the sentence, so a Fermix app
  that does not draw the card, Telegram and every other channel read the
  draft as before, and so does Fermix when you answer "send it". An address
  holding a character you cannot see is refused, so the card shows where the
  mail goes.

### Changed

- **A job with no tools named asks you first, instead of being refused.**
  A job set up without a tool list runs every tool. When the request had
  read something from outside (a page, a plugin's reply, the Recent Activity
  note) and a job like that could reach a command Fermix cannot sandbox,
  Fermix refused to set it up, change it, resume it or run it now, in a
  sentence that could be read as blaming the skill the job was bound to. On
  your own chat or app it now asks you: one message shows the job's name,
  schedule, skill and task as literal text, and Approve lets it go ahead. It
  asks each time and offers no Always allow. A home where nobody can answer
  can set `every_tool_jobs = "refuse"` in `[fermix_core.jobs]` to refuse such
  a request at once instead of asking (`"ask"` is the default); no setting
  lets one through unasked. A new task too long for that message is not
  asked about: the assistant is told to name the tools the task needs, as it
  is wherever you cannot be asked (a voice call, a delegated worker, a
  scheduled run, a shared channel). A job whose tools can start a skill or
  manage other jobs is still refused, now naming those tools. A new job tied
  to a skill that lists its own tools usually needs no question: it gets
  exactly that skill's tools, kept with the job, and the assistant is told
  so, on a voice call too, and also where such a request would otherwise be
  turned down at once. That happens only when every one of those tools is
  one the request could have given the job by name and the skill's runs can
  use, and none is the browser, a coding agent or a plugin action that needs
  your approval; otherwise you are asked, or the assistant is told to name
  the job's tools, as before. A tool added to the skill later does not reach
  such a job: set the job up again to give it one.
- **In the Fermix app a skill proposal is an approval card.** With a phone
  paired the Fermix app is where Fermix writes to you, and a skill proposal
  arrived there as a message ending with two commands to type, `/skills
  approve` and `/skills deny` with a token. It is now one line in the chat
  that names the skill, which stays as the record of what was proposed, and
  an approval card that asks by the skill's name and carries the proposal,
  with **Approve** and **Deny** in the Mac and Linux apps and on the phones
  (kind `skill`). The card comes back after every reconnect and restart
  while the proposal waits, and it ends on every app when you answer from
  one, or when a later review expires the proposal; an approval that could
  not be carried out (an archive refused because a job uses the skill, or
  one that failed) never ends it as approved, and the reply says why. A tap
  sends the command the buttons on Telegram and Discord send, so the typed
  commands work as before, and
  `/skills proposals` still lists what waits. A proposal waits until a later
  review replaces it, a time Fermix does not know ahead, so the card's
  countdown is not a deadline: each time it is sent it carries fifteen days.
  An app released before this draws the card as it draws any other, with the
  countdown worded for a turn's approval. Telegram, Discord and every other
  channel are unchanged.
- **Auto Heal looks for a smaller or split job before it proposes more than
  30 minutes.** A job whose run timed out
  and would need more than the 30-minute default got the longer limit
  proposed on an approval card straight away. The look is now asked to
  consider first whether the job does too much in one run: to propose a
  change that makes a run smaller or faster, or to tell you how to split the
  job, and to propose a longer limit only when the work needs it. A longer
  limit is still only a proposal you approve, and within 30 minutes Fermix
  still raises the limit on its own.
- **Fermix no longer tells you that a run on a locked Mac is in Chrome.**
  What Fermix knows of its own
  browser said a run on a locked Mac, or one whose display sleeps, is in
  Chrome, and so cannot use a saved website login. The engine has always
  followed the Mac app's report, and a Mac app that keeps its pane's pages
  drawn behind the lock screen stays ready there: such a run is in the pane,
  with its sign-ins. An older app still reports not ready at every lock, and
  a run that starts then still goes to Chrome.
- **Claude conversations compact at 400,000 tokens instead of 200,000.**
  Every Claude model with a million-token window but Haiku 5.5, direct or
  through OpenRouter or Vercel AI Gateway, now keeps twice as much of a
  conversation before compacting it, whatever the compaction threshold says
  (a threshold low enough to come first still does). A long task digests
  older tool results at the same line, and `/compact` aims at half of it.
  Each call still costs what it carries, so a long conversation costs more
  per message before it compacts. Doctor shows the line as "compact at
  400000 tokens". Haiku 5.5 still compacts at 100,000, above which it bills
  at five times the price, and Haiku 4.5, whose window is 200,000, still
  compacts at the threshold.

### Fixed

- **A long conversation is no longer summarized ahead of a reply when it does
  not need to be.** Once a conversation had grown to the size where Fermix
  summarizes its older messages, Fermix went on treating it as that large
  until it restarted. A later reply in that conversation could then wait while
  the history was summarized first, at about half the size intended, with
  "Trimmed older conversation history" sent ahead of the answer. Fermix now
  goes by what the conversation's last reply measured, so the summary runs
  after a reply, as it was meant to.

- **A conversation that outgrew the model's context window recovers on the
  next message.** When a message was refused because the conversation had
  grown larger than the model's context window, later messages could be
  refused the same way until `/compact` or `/new`. The next message now has
  the older history summarized first and is then answered. A conversation
  still larger than the window after four passes is summarized further at
  the message after. A single message larger than the window still needs
  `/new`.

- **A service that answers late no longer crashes Fermix's next request to
  it.** When a request timed out and the service answered anyway, the late
  answer could reach the next request on the same connection and crash
  whatever sent it: the Telegram channel restarted itself this way whenever
  Telegram's servers were slow. A request that times out now closes its
  connection.

- **Deny and Always allow sent at once no longer disagree.** When the
  question about a job that signs in was answered Always allow from one place
  while Deny from another was taking it, Always allow took effect, yet the
  card ended as denied, and the Deny was told the request was already
  handled. Now the answer that takes the question first answers it alone,
  and the other ends nothing: an Always allow that comes second is told that
  the request expired or was already handled, and a Deny or an Approve that
  comes second is told "Denial failed: :unknown_token" or "Confirmation
  failed: :unknown_token". An Always allow that arrives just as the question
  stops waiting ends the card as expired.
- **A file Fermix sends you now says what kind of file it is.** Unless the
  model named a file's type itself, the file went out with none: the Fermix
  app on your phone was told only that it was some file, and could not tell a
  PDF was a PDF, and Slack, Discord and iMessage were told the same. Fermix
  now reads the start of the file, as it does for a file you send it, and
  names it a PDF, a picture, a sound or a video by what it is, or text, which
  is Markdown when the file's name ends in `.md` or `.markdown`. A file
  nothing identifies still goes as some file. The same naming now holds for a
  file you send Fermix: a text file named `.md` or `.markdown` that your chat
  gave no type is taken as Markdown, and the copy Fermix keeps of it keeps
  its `.md` or `.markdown` ending, no longer `.txt`.

- **A long conversation comes back whole after a restart.** After a restart
  Fermix read only a conversation's newest 1,000 messages, and the next
  compaction deleted the older ones without ever summarizing them. It now
  brings the whole conversation back, so the next compaction summarizes all
  of it.

- **A conversation too large to summarize at once is compacted in passes.**
  A conversation larger than one summary call can take, such as a long one
  after a restart or one moved to a model with a smaller context window,
  failed to compact and left every message refused until `/new`. Fermix now
  summarizes it in several passes, each building on the last, up to four at
  a time, and carries on at the next message. `/compact` says how many passes
  it ran and whether more remains.

- **A summary that comes back long no longer costs recent messages.** When a
  summary came back longer than expected, Fermix dropped the oldest of the
  recent messages it was keeping, which no summary covered. It now keeps
  them, and a conversation still over its limit is compacted further at the
  next message.

- **Fermix asks again when a request to end a phone call does not end it.**
  When Fermix asked to end a call and the request was refused, went
  unanswered or never went out, the call stayed connected until the other
  side hung up or the provider's own limit ended it. Fermix now asks again,
  up to three requests per call in all. A request it could not record, or
  whose call it could not read, is retried instead of dropped, and when
  Fermix loses hold of a call after starting to hang up, its recovery asks to
  end the call too. A request the provider accepted is not repeated by the
  one that sent it. While Fermix itself is stopping, it asks again only when
  the first request failed within half a second, so a call never holds up the
  stop.

- **Running a Fermix command beside the running engine no longer disturbs
  it.** `fermix memory`, or `fermix setup` in the terminal, run while Fermix
  was running deleted the sign-in files connected plugins rely on and started
  a second copy of each MCP server. Neither happens now.

- **Running Fermix from source beside the running engine starts none of its
  work.** A source run on a home whose engine was running started a second
  copy of every channel, of the links between your computers and of the pass
  that settles finished calls. It now starts none of them.

- **Auto Heal no longer tells you about a failure that is already over.**
  Fermix used to send a scheduled job's failure message even when the job
  had recovered just before the message went out. It now checks first and
  sends nothing. If a clean run lands while the message is on its way, one
  short message follows, tried once, saying what that run showed and when:
  that the job has since run without an error, or with its tool working
  again; that the provider has since answered; or that the plugin has since
  worked. For a job it adds when the job runs next, that it is paused, or
  that it will not run again, and
  after a proposed change that the proposal is closed; in the Fermix app that
  proposal's card is also taken away. So one failure can bring up to three
  messages: the first, one saying the job is still failing after what Fermix
  did, and this one. A failure message sent this way is now kept in the
  conversation's history too, so the assistant knows what you were sent.

- **A job that is over is no longer said to be paused.** Auto Heal's messages
  end with when the job runs next. For a one-time job that had run, or a job
  past its end date, that line read "It is paused."; it now reads "It will
  not run again."

- **A message that cannot be saved is dropped at once, not at the next
  restart.** When the memory database refuses a message after its retries,
  or is still not back a minute after a crash, Fermix now forgets that
  message right away, so what it remembers always matches what is saved.
  Before, it kept the message until the next restart and lost it then. A
  `/new` that could not be saved shows the earlier conversation again right
  away.

- **Messages waiting to be saved survive a crash inside Fermix.** A crash of
  the part that holds conversations in memory could lose a conversation's
  last messages that were still waiting to be saved, although they had been
  accepted. They are now kept through such a crash, and through a restart of
  the memory database, which they wait for (up to a minute) and are then
  saved, as is a reply that finishes while the database is restarting.
  Anything still waiting when Fermix itself stops can still be lost.

- **A conversation is read only after everything waiting to be saved for it
  is saved.** After such a crash, a conversation could come back missing a
  message saved a moment later, or with a cleared conversation's old messages
  back.

- **A slow memory database no longer restarts most of Fermix.** A database
  that took more than five seconds to answer made Fermix restart most of
  itself. Now only the request that was waiting gives up.

- **A call's report is no longer sent over and over when its delivery cannot
  be recorded.** When Fermix could not record that a call's report was
  delivered, it sent the report again every 30 seconds. While Fermix keeps
  running, a report now goes out at most three times, and every copy after the
  first says it was sent again.

- **A phone call is closed once.** When Fermix's call records answered slowly
  while a call was being stopped, the call could be closed twice: its report
  sent twice and its closing hang-up made twice. A call is now closed once,
  with one report, and its hang-up requests stay within the three every call
  gets.

- **Confirming that an unresolved call ended waits until the call can no
  longer be placed.** When Fermix does not know whether a call was placed,
  confirming that it ended is refused for the first 90 seconds after the dial,
  while the call could still be placed; the recovery view, the setup page and
  the call's status say from what time it can be confirmed. A call that was
  placed can be confirmed ended at once, as before.

- **A placed phone call always counts toward the day's limit.** A call that
  was placed but whose connection Fermix could not record was left out of the
  day's twenty call attempts. It now counts.

- **A trip stop you change is no longer overwritten by a request already in
  progress.** When you asked Fermix to set or clear a stop's place while that
  same stop was being changed in the Fermix app, on your phone or by another
  request, Fermix's change could replace the newer one, at once or later, when
  a place it had saved to look up was found. The newer change now stays:
  Fermix applies the rest of what you asked, leaves that stop as it is, and
  tells you which stops it left.

- **Fermix no longer proposes archiving a skill a scheduled job uses.** A job
  bound to a skill runs it without the step that counts a skill's use, so a
  skill only its job used read as unused: after 30 days Fermix proposed
  archiving it with a stale "last used" date, and once you approved, the
  job's next run could not start. A skill is no longer proposed while any job
  that can still run is bound to it, a paused job included, and each run of
  such a job that starts counts as a use of its skill. Approving a proposal
  made earlier for such a skill archives nothing and names the job. A skill
  already archived this way comes back with `/skills restore NAME`.

- **Turning off a phone setting no longer disconnects your computers.** The
  computers linked to a home, and a home that runs on your own server, reach
  Fermix over the same connection as a phone away from home. Turning off
  **Reach from anywhere**, or **Phone companion** itself, stopped that
  connection for all of them at once: the Mac lost its server, the phone list
  read as unreachable, and no app could turn the switch back on, only a
  command on the server. Both switches are now a phone's alone. With a
  computer linked, a server being set up or an enrollment code open, the
  connection stays up for them whatever either switch says, and serves no
  phone the switches keep out: a phone is turned away there and tries again
  once it is back on. With no computer to serve, turning Reach from anywhere
  off still stops the connection and its contact with Fermix's relays, as
  before. Always On no longer asks you to turn the phone settings on before
  it opens a code, so a home with no phone can move to a server and add
  computers. The switch's explanation says so, and names the network Fermix
  is on in place of a home network, which a server does not have.

- **Auto Heal no longer offers a job the time limit it already runs at.** A
  job with no time limit of its own runs at the 30-minute default, and a
  proposal of exactly 30 minutes for it reached you as a card that would
  have changed nothing. It is now read as no change, and you are told what
  failed instead.

- **A long conversation no longer stops answering after a restart on Claude
  models.** When Fermix summarizes the older part of a long conversation it
  could keep a short earlier message while summarizing a longer later one.
  After a restart that message loaded ahead of the summary, Claude models
  refused the conversation, and every message failed until `/new`. A summary
  now covers everything before the messages it keeps, and a conversation
  already saved this way recovers at the next start.

- **Starting a fresh session while a summary is being made no longer carries
  the old conversation into the new one.** A summary in progress when you
  sent `/new` was saved after the conversation was cleared, and the new
  session's next summary built on it. A summary is now saved only together
  with the history it belongs to.

- **A summary made while Fermix's conversation memory restarted no longer
  erases a message that arrived in the meantime.** When the part of Fermix
  that holds conversations in memory restarted while a summary was being
  made, the summary could still be accepted and replace the conversation
  without what had arrived since. It is now refused, and the next one starts
  from the conversation as it is.

- **Auto Heal asks for the rerun it told you about.** When Fermix told you it
  had asked a failed job to run again but stopped before the request went
  through, the job never ran and nothing more happened until its next
  scheduled run. Fermix now makes that request once it is running again,
  unless more than an hour has passed, in which case it leaves the job to
  its next run.

- **A failed job whose message cannot be sent is no longer retried without
  end.** When Fermix could not get as far as sending the message about a
  failed job, it tried again every five minutes for as long as the job kept
  failing, looked into the failure again each time, and never told you.
  Those attempts now count toward the same limit as a message that fails to
  send: after 20 tries or one day the attempt ends, and one already a day
  old ends at its first such failure. Between tries Fermix waits 30 seconds,
  then longer each time.

- **A question your chat could not show is no longer waited on.** When the
  message carrying a question Fermix asks in the middle of a request
  (whether to use a saved website login, or whether a job that signs in may
  go ahead) could not be sent to your chat, Fermix still waited for an answer
  that could not come, then called it unanswered. It now stops at once and
  says it could not ask you there.

- **A place shown as a card on your phone no longer gets a link preview as
  well.** When a reply reached the Fermix phone app whole rather than as it
  was written (a provider that does not stream, or a reply whose live text
  could not be finished), Fermix previewed every link in it, so a place
  already drawn as a card under the reply got a second card, a link preview.
  It now previews only the links no card shows, as it already did for a
  reply written live.

- **A phone whose app froze while connected is now told of a reply.** Fermix
  notified only the phones that were not connected when a reply was written,
  so a phone whose app the system froze or closed while its connection was
  still up got no notification of a reply it never showed. Each phone is now
  decided by what its app acknowledged: one with no connection is notified at
  once, and a connected one whose app has not acknowledged the reply 5
  seconds later. An approval waiting for you reaches a connected phone the
  same way, 5 seconds later while it still waits. A notification Fermix was
  stopped before sending, by a restart between a reply and its notification,
  is sent when it starts again, for the newest unread reply less than a day
  old; a reply written while the phone channel was switched off notifies
  nobody, then or later. No phone app is released yet.

## [0.21.0] - 2026-11-28

### Security

- **Your Always On server installs an update only when fermix.ai and the
  release's own signature both vouch for it.** The server updated itself by
  running `https://fermix.ai/install` as root, and every check in that ran
  against the same site, so whoever could change what fermix.ai serves could
  run code as root on every server. Each update now downloads the release's
  package from GitHub, checks its sha256 against the list at
  https://fermix.ai/install/releases and its cosign signature against Fermix's
  release workflow for that tag, using the cosign the installed package ships,
  and installs nothing when either check fails; the next check tries again.
  The server's first install, before any cosign is on it, checks the list
  alone. A server set up with 0.20.0 takes this release through its old
  updater once, and checks every update after it both ways.

### Added

- **Fermix can make a phone call for you.** Off by default. Ask in your chat,
  the Fermix app or by voice, and Fermix phones a business, or your own phone,
  for a concrete task such as asking whether a table is free or booking one,
  then reports what was said and agreed. GPT-Live speaks on the call (not
  Grok, whichever voice you talk to Fermix with), from your own Telnyx number;
  calls are outbound only, and that number takes no incoming calls. Fermix
  calls only a business or your own phone, never another person, which is what
  the request states and not something Fermix can check from a number, and
  only a number in the 50 US states or DC, which it does check: a number
  elsewhere on +1 (Canada, the Caribbean, Puerto Rico and the other US
  territories) or an emergency, service, toll-free or premium number is
  refused before anything is dialed. One call runs at a time, with at most
  twenty attempts in any 24 hours, and Fermix asks for the hang-up at ten
  minutes while it is running. A request made after Fermix read something
  someone else wrote (a forwarded message, a web page, its own search for the
  number) waits up to five minutes for your yes in your chat, and such a
  request made by voice is refused; a scheduled job, a guest or a watcher
  cannot start a call at all. On the line the assistant says it is an AI
  calling for you, is told never to pay, take a deposit or give card details,
  and to hang up on voicemail. The report arrives by itself within about a
  minute of the call ending: confirmed, in the other person's own words,
  unavailable, options, needs you, finished when the conversation ended with
  nothing confirmed in it, or unknown when Fermix could not tell what
  happened. Reporting is all Fermix does by itself after a call: the message
  that brings the report is written with no tools, so Fermix looks nothing up
  and sends, changes or starts nothing on what was said, and what happens next
  waits for your own next message. A report for a call asked in a chat then
  stays in that conversation, so that next request is answered with it in
  view, and since it answers what the other person said, another call it asks
  for (or anything else that needs your yes after outside content) waits for
  your confirmation; a message after that one is an ordinary request. The
  report of a call asked by voice (sent to your inbox), of one you stopped, or
  of one whose report could not be brought back as that message is a plain
  message, and a reply to it is an ordinary request. No chat shows a preview
  of a link in a report, since a preview opens the link and the other person
  could have said it (Messages may still draw one in iMessage, which has no
  setting for it). While a call
  is in progress Fermix refuses `fermix restart`, the setup page's **Apply &
  restart**, and a change of the OpenAI key or the connection's password (the
  Linux app's Restart and an app's Restart of an Always On server are not
  held, and hang the call up); a call whose end OpenAI never confirmed keeps
  the one call slot for a little over two hours, or until you confirm in the
  Phone calls tab or with `fermix settings phone-calls confirm-ended` that it
  ended. Calls are not recorded. It needs a Telnyx number with a credential
  connection and that connection's username and password, and an OpenAI API
  key (a ChatGPT sign-in or a SpaceXAI key does not place a call); only the
  computer your home runs on places calls. Turn it on in the setup page's new
  **Phone calls** tab or with `fermix settings` (section `phone_calls`). No
  Fermix app shows phone calls yet: the Mac app's Settings > Phone calls pane
  comes with the app release that carries it.

- **Auto Heal: Fermix notices a scheduled job that fails, and tells you
  once.** A run of a repeating job that fails before it did anything, on
  something waiting can clear (a provider's rate limit or outage, a lost
  connection), is run again quietly, up to three times. Any other failure, and
  any failure of a one-off job, opens a heal: one message in your own inbox,
  written from Fermix's own facts (the job, what failed and when, how often
  lately, when it runs next), in place of an error sent where the job delivers
  (a job a guest set up keeps its error there and is not healed). Later
  failures of the same job join it and send nothing, and every job failing on
  one provider shares one message. A job that keeps ending ok while one of its
  tools never once succeeds, three runs in a row, is noticed the same way.
  Before the message Fermix takes one short look at the job and may, on its
  own, run it once more, raise its time limit (never past 30 minutes) or pause
  it. Anything else, such as a different task, schedule or skill, it only
  proposes, on an approval card with **Approve** and **Deny** (or `/confirm`
  and `/deny` in the chat the card went to): a yes makes exactly the change
  shown, and only if the job is still as it was when the change was drawn.
  A heal never changes where a job delivers, not even by a proposal.
  Editing, pausing or resuming the job yourself closes a proposal still
  waiting. A fix that does not hold is said once, and a heal nobody answers
  closes after seven days. Each step of a heal, and what became of each failed
  run, is also one line in the engine log. None of this applies to a watcher's
  task, which reports its own failures as before. A failed run's error now
  reads as a plain sentence wherever it is shown, such as a time limit in
  minutes that names the tool still running, or a missing skill by name.

- **Vercel AI Gateway is a provider.** Save an AI Gateway API key under
  Providers and Vercel AI Gateway joins the fallback chain after Venice, ahead
  of the local Ollama hop. The model picker lists every tool-calling chat model
  the gateway serves that your Vercel team may use, so a team with Zero Data
  Retention on is not offered the models Vercel refuses under it, grouped by
  maker with the newest first, and suggests the same models OpenRouter does;
  the default is Claude Sonnet 4.6. Every request asks the gateway to place the
  prompt-cache markers itself, so turns of a Claude conversation that follow
  within minutes read its repeated instructions from the cache instead of
  paying for them in full. The gateway is paid from credits bought in your
  Vercel account: a team that has bought none is on a free tier with fewer
  models and lower limits. Vercel serves no request until the team has a
  payment method on file, and a turn refused for that says so instead of
  blaming the key. A PDF sent to a Grok model through it goes to the next
  provider in the chain, because xAI reads no PDF inline, and a conversation
  too long for a Grok model's window there is shortened, as on any other
  provider, instead of failing with "Bad Request".

- **Fast mode is back, for an OpenAI API key and Anthropic.** A Fast mode
  switch under each of those providers asks for the vendor's faster tier, at
  about twice the price per token: every model in OpenAI's list, and Claude
  Opus 5.5 and Claude Fable 5.2 with an Anthropic API key. Other models, and
  the Claude sign-in, run at standard speed while it is on, and each call's
  trace says which speed it ran at. OpenAI Codex stays without one: signed in
  with ChatGPT, OpenAI refuses the fast tier or runs the turn at standard speed.

- **GPT-Live 1.1 is in the voice model menu.** OpenAI's newer Live model sits
  above GPT-Live 1 under Settings > Voice > Model, at the same price per
  minute, and hands tasks to the Fermix agent the same way; it transcribes
  speech more accurately and keeps one accent across languages. A GPT-Live
  setup that names no model still takes GPT-Live 1, and phone calls stay on
  GPT-Live 1.

- **GPT-6.2 Astra and GPT-6.2 Sol are in the model lists.** OpenAI's two new
  models follow GPT-6 Astra for an OpenAI API key and on OpenRouter; no
  provider's default changes. A ChatGPT sign-in offers them whenever the
  account does, and Fermix knows their context window there, so a
  conversation on either compacts where the rest of the GPT-6 generation does.

- **The Android app's release key can pair.** A phone running a build of the
  Fermix Android app signed with its release key now passes the pairing
  check, and its device record says it is a release build. Until now only the
  development key was trusted, so no release build could pair.

### Changed

- **A scheduled job you set up to use the browser signs in to websites on its
  own.** A run that met a signed-out site could not sign in at all, even with
  the login saved in the Mac app, and could only tell you to ask from your
  chat. Now a run of a job whose allowed tools name `browser` types the login
  you saved under Settings > Browser > Website logins, with no question to
  you: naming the browser on the job is your yes. Jobs that already name it
  get this from their next run. Because such a job signs in unasked, one is
  set up, changed, resumed or run by hand only from your own chat, app or
  voice turn, or by a run of a job that itself names the browser: never by a
  delegated worker, a background run, a watcher's cue run or a shared
  channel. When your turn has read outside content first, setting up such a
  job, or changing what one is told to do (its task or its skill), asks you
  first in your chat: Approve, Deny, or Always allow, which stops that
  question for every job from then on (`confirm_sign_in_jobs = false` under
  `[fermix_core.jobs]` does the same). Telegram draws all three as buttons;
  in the Mac app and on the phone the card has Approve and Deny, and you type
  `/always`. A voice call cannot be asked, so there such a set-up is refused
  until you ask from your chat. A job's own runs, resuming a job and running
  one by hand never ask. The password still never leaves the app, which types
  it only into the site it was saved for. Where no login is saved for the
  site, the run tells you where to add one and never asks for the password. A
  job with no tool list of its own, a guest's job, a watcher's cue run and a
  delegated worker still never sign in, and your own turns still ask before a
  password is typed. A run while the Mac is locked or its display sleeps uses
  Chrome, where saved logins are not typed.

- **Open loops are on by default.** Fermix keeps track of what you say you
  will do, decide or are waiting on, and may check in on it, without being
  switched on first: a home that never set `[fermix_core.open_loops] enabled`
  has open loops running after this update. Fermix 0.20 stored a switched-off
  setting by removing it, so every home without an `enabled = false` line
  written by hand has them on now, including one where you had turned them
  off. To turn them off, switch off **Open loops** under About you in the
  Fermix app's settings, or with no app run
  `fermix settings set personalization open_loops_enabled=false`, or set
  `enabled = false` under `[fermix_core.open_loops]`; then restart. Browser
  setup's Personalization tab no longer has this switch. A check-in
  now arrives in the chat where you mentioned the loop, when that is the
  app's chat or your Telegram, Signal, WhatsApp or iMessage chat with Fermix,
  and a loop mentioned anywhere else follows your inbox; an install with only
  the app, where no loop could be recorded, now records the ones said in its
  chat. Active hours count a message before 04:00 as the end of the evening
  before, so a late night no longer starts them at 01:00 and sends a check-in
  near 04:00. A loop noted after Fermix read outside content is no longer
  marked as possibly not yours when you typed its words and its date (month
  and day) yourself in that message.

- **Your inbox is the Fermix app while a phone is paired.** What Fermix sends
  you on its own (a heal's message, a watcher's notice, a voice call's report,
  an access confirmation that had no chat of its own) went to the default
  target you configured or to your chat on Telegram, Signal, WhatsApp or
  iMessage, and never to the app. The order is now: the default target you
  configured, which may be the app; the Fermix app while a phone is paired;
  your messaging chat; and with none of those, the app's chat on an install
  with the app or on an Always On server with a computer linked to it. An
  approval asked this way shows in the app as the approval card it already
  draws, on the Mac and the phone alike, and is answered from either. A
  watcher's proposal card and reminders stay where they were. A phone counts
  as paired until you forget it, even one you no longer use: to keep these in
  your messaging chat, use **Forget this phone** in the Fermix app, or name
  the chat as `[fermix_core.jobs] default_delivery_target` in `config.toml`.

- **The setup page's Realtime tab is now Voice.** It opens with **Talk to
  Fermix**, and its Back, Save and Save & next buttons sit at the foot of the
  page, below StackChan, where they sat between the voice settings and
  StackChan and it was not clear what they saved. Phone calls have a tab of
  their own, the step after Voice.

- **One slow attachment no longer holds up your other chats.** On Telegram and
  WhatsApp, Fermix downloaded and read each message's attachments one message
  at a time for the whole channel, so a big album, a video or a voice note in
  one chat delayed every other chat's messages until it was done. Each chat is
  now handled on its own, up to eight at once, and messages within a chat
  still reach Fermix in the order you sent them.

- **The setup page asks a provider for its model list once.** It asked again on
  every page load, whichever tab was open, and on every edit to the provider
  form, and the page waited each time, for up to two seconds when the provider
  could not be reached. It now asks when the Provider tab shows a provider,
  server address, key or ChatGPT sign-in it has not read yet, without holding
  up the page, and a **Refresh** button beside the list asks again (after
  `ollama pull`, for example).

- **The Logs page opens faster on a large log.** A page formatted every entry
  in the last 2 MB of the log to show 200 of them; it now formats only the
  entries it shows.

- **Open-loop check-ins and skill curation no longer sort your whole chat
  history.** Working out your active hours, and reading your recent messages
  when skills are reviewed, each sorted every message you have sent. They now
  read an index, which an existing home gains the first time it starts.

### Fixed

- **A command such as `fermix memory` run while Fermix is running no longer
  disturbs the work Fermix is doing.** On a standalone or Linux install,
  `fermix memory` and the terminal `fermix setup` run a second copy of Fermix
  for as long as they take, and that copy also started Fermix's background
  work: it marked a scheduled job the running Fermix was in the middle of as
  failed (which could set off Auto Heal or a retry), sent a reminder that was
  being delivered a second time, ended running coding runs as interrupted,
  failed a meeting in progress, and could run a due job itself. Only the
  running Fermix runs that work now. This was already the case in 0.20.0.

- **The Fermix app's chat no longer stays on Thinking after a report.** When a
  phone call or a coding run started from the app's chat finished, Fermix
  wrote its report there in a turn of its own, told the app a turn had
  started, and never told it the turn had ended, so the chat showed Thinking
  with a Cancel that did nothing until the app reconnected. A report is now
  sent as what it is, a message of Fermix's own: nothing is shown while it is
  written, it arrives when it is done, and a paired phone that is away is
  notified of it as of any other message Fermix sends by itself. If the report
  cannot be written, a message says so instead of nothing arriving. A request
  that carries on after you approve something had the same fault in another
  form, its start and its end naming two different turns on the app and on
  the phone, and now ends as any other reply does.

- **An Always On server's log no longer fills with one Messages warning.**
  While the Mac that carries Messages for a home was linked and Fermix
  Messages was not running on it, the server asked it again every five seconds
  and logged a warning each time, about seven hundred lines an hour, which
  buried everything else in the log. Why Messages cannot be reached is now
  logged once, and again only when the reason changes, with one line when it
  works again. The server keeps asking for as long as that Mac offers
  Messages, at waits that grow from five seconds to one minute.

- **Fermix no longer loses the start of a long conversation.** When a
  conversation outgrows its limit, Fermix summarizes the older turns and keeps
  the summary. Saving the shortened conversation also deleted the stored copy
  of that summary, so the next summary was written without it, and everything
  from before the previous one was dropped. The summary is now kept and each
  new one builds on it. The shortened conversation is also saved in one step,
  so a failure partway through cannot leave part of it behind.

- **A message Fermix sends on its own no longer hides a conversation's
  history.** After a restart, a message Fermix wrote into a conversation
  before you next wrote there (a check-in or a notice, for one) became that
  conversation's whole history: the next reply saw only that message, and the
  next summary deleted the stored rest. Fermix now reads the conversation
  first. A message that arrives while a long conversation is being summarized
  is no longer summarized away, and a conversation you cleared with `/new`
  stays cleared after a restart even when a message reached it right after.

- **Starting Fermix twice on one home no longer disturbs the one that is
  running.** A second engine started on a home already in use (a second
  `fermix run`, or two services pointed at one home) was refused only at the
  end of its startup. By then it had marked the running engine's scheduled
  runs failed, reset reminders that were being sent so they went out twice,
  ended its coding runs as interrupted and failed its meetings. It is now
  refused before it reads or changes anything in the home.

- **An empty `FERMIX_HOME` means `~/.fermix` everywhere.** Fermix already
  read `FERMIX_HOME=""` as unset for its settings, but the engine's lock and
  socket, the CLI's connection to it, `fermix upgrade`'s staging folder and
  rollback copy, `auth.json`, ACP identities and the phone's keys, device
  list and media took it as the current folder, so a command could find no
  Fermix running on a home that had one. They now all use the same home.

- **A job you pause, edit or remove stays that way.** When Fermix skipped a
  run that was too old to start, expired a job, or switched off one whose
  schedule no longer read, it wrote the whole job back from a copy it had read
  a moment earlier. A pause or an edit made in that moment was undone, and a
  job removed in that moment came back and ran. Each of those writes now
  changes only its own fields, and only while the job is still as it was read.

- **Signing out of ChatGPT lets you sign in with another account or
  workspace.** OpenAI ties Fermix's registration to the account and workspace
  chosen when it was made, and Fermix kept that registration across a
  sign-out, so a home stayed on its first account: a sign-in as another
  account was refused as a mismatch, and a workspace joined later, such as a
  ChatGPT Business one, could never be chosen. A sign-out now forgets the
  registration, so the next sign-in asks which account and workspace to use.

- **Calling Fermix again right after you hang up connects.** A voice call
  started the moment the last one ended could be handed to the call that was
  closing: from a Mac linked to your server it waited forever, and from a
  phone or a linked computer it could be told a call was still in progress.
  A call now counts as closed only once nothing of it is left, and a call
  started while the last one is closing opens as soon as it has closed.

- **Stop on the screen indicator holds for the request it interrupts.** While
  Fermix used your computer, Stop was recorded against the request that first
  opened the session. Pressed during a later request in the same conversation,
  it ended the session, and that request opened a new one and carried on. Stop
  now holds the request that was acting when you pressed it, until you ask
  again.

- **The first phone you pair can be on any network.** Turning phone access on
  and pairing straight away made the pairing code before the relay connection
  had started, so a phone on another Wi-Fi or on mobile data could not reach
  this computer, and only a second code worked. The code now waits for the
  relay, up to 5 seconds, so the first scan pairs from anywhere.

- **A request to a computer's browser just after the last one ended no longer
  fails.** When Fermix on your server used a computer's browser, a request
  that reached the computer just as the turn holding that browser there had
  ended (its turn finished, or it sat idle long enough to close) could be
  refused with "the browser turn … could not be held here". It now starts a
  fresh one, as any later request does.

- **A computer that joins your server is in Fermix's next reply.** Fermix on
  your server kept the list of the home's computers it read first, so a
  computer that joined afterwards was missing from every later turn: asked to
  run something there, Fermix ran it on the server itself and then tried SSH.
  Each turn and each voice call now sees the computers as they are. A computer
  with every switch off can be named too, so Fermix says what is switched off
  there instead of trying elsewhere.

- **A Google Meet link sent to your server gets a straight answer.** On an
  Always On server without Zoom set up, the meeting tools were not offered at
  all, so Fermix could open a Meet link in your Mac's signed-in browser
  instead. With meetings on, the server now answers every link: a Zoom link
  joins or says to set Zoom up, and a Meet link says "Google Meet is not
  available on your server yet: the notetaker needs a Google sign-in on a
  computer with a screen."

- **A command stopped partway on a computer says it ran.** When Files and
  commands was switched off on a computer while a command Fermix had started
  there was running, your server was told the command had not run. It now
  says it ran, for how long, that it was stopped partway when its switch went
  off, and that what it did stands. Work that had not started is still
  refused as switched off.

- **A Mac's first backup after a move is no longer six hours late.** When your
  server started, its first backup could run before the Mac had connected,
  and the Mac's own copy was then planned six hours later. A computer still
  owed a copy now gets one as soon as it connects.

- **Joining your server says where to type the code, and a removed computer
  can join again.** The joining computer's screen and `fermix computer join`
  sent you to the server, which has no screen; they now say to type the code
  in Always On on a computer already in your Fermix. A computer removed from
  the home offers **Join again**, with a code field on the setup page's Always
  On tab and in `fermix always-on join`. `fermix computer join` now joins
  through the running Fermix, as the apps do, and with Fermix stopped it says
  to start it first.

- **Moving back from your server leaves a clean home.** After a move back, the
  Mac was shown as a server (a notice such as "This server's disk is 89%
  full.", and no way to set Always On up again); it is now shown as itself. A
  move back, and Restore here, now disconnect every computer that had joined
  the server, not only this one, since a home off a server holds no computer:
  the move back's confirmation names each computer that leaves, and that
  computer's screen offers **Join again** for when Fermix is on a server.

- **Notices about iMessage's helper and Slack's Socket Mode read as
  sentences.** They were titled with an internal id, such as
  "imessage:helper is on but not finished"; they now carry Fermix's own words.

- **`/history status` says when a computer records nothing.** A computer
  whose recorder runs with no apps chosen for computer history records
  nothing, which its status did not say; it now reads "no apps chosen there,
  so nothing is recorded".

- **An empty model list no longer tells you to run `ollama pull`.** On the
  setup page, a provider other than Ollama whose list came back empty showed
  Ollama's hint; it now says the provider listed no models Fermix can use and
  to enter a model id.

## [0.20.0] - 2026-11-15

### Security

- **Someone on your network can no longer pose as the servers Fermix talks
  to.** The Erlang runtime under Fermix could finish a TLS connection without
  checking the server's certificate (CVE-2026-55953 over TLS 1.2,
  CVE-2026-89422 over TLS 1.3), so an attacker on the same network could have
  read a provider key and forged the model's replies. Every build now runs TLS
  code fixed for both: the Mac app, Homebrew, the standalone binaries and the
  Linux packages. The same update stops a server's crafted certificate from
  tying up the CPU while Fermix checks it (CVE-2026-65634).
- **Fermix's web server and HTTP client are patched.** Fixes in Bandit, Plug
  and Phoenix stop a request to the setup page or a webhook from using up
  memory or CPU, fixes in Mint stop a page or server Fermix fetches from doing
  the same with its reply, and Elixir's own fix bounds the work of reading a
  URL's port. The phone listener keeps its ten-second limit on a TLS handshake
  under the new web server.
- **An email Fermix sends has only the recipients you were shown.** A
  recipient, subject or reply reference with a line break in it could add
  headers of its own to a Gmail message, such as a hidden Bcc. Sending,
  replying and drafting now refuse such a value before Gmail is called, naming
  the field ("to must be one line", "subject must be one line"), and the agent
  can try again with the value on one line.
- **The Linux installer installs only what fermix.ai vouches for.** `curl
  -fsSL https://fermix.ai/install | sh` took each file's sha256 from the same
  GitHub release it downloaded the file from, and checked a cosign signature
  only when `cosign` happened to be installed, so whoever could change the
  release could change the checksum with it. It now checks every download
  against the sha256 fermix.ai lists at https://fermix.ai/install/releases,
  which the site writes only after the release's cosign signatures verify, and
  refuses a file the list doesn't name or doesn't match before anything is
  installed or run with `sudo`. No local `cosign` is needed. A new release
  reaches the installer once fermix.ai lists it.
- **A page Fermix reads can no longer set up a job that changes your lists or
  trips.** After a request read a web page, a search result or other outside
  content, Fermix could still set up or change a scheduled job allowed to use
  your lists, and that job later ran with every list change open to it, so
  what the page asked for could land whole. A job whose tools include your
  lists' or your trips' is now refused from such a request: Fermix says what
  the job would do and asks you to set it up in your next message.
- **A command Fermix runs can no longer change this computer's own settings.**
  A command the agent ran could call `fermix settings set` on the sandbox, the
  browser, the coding agents' approval, computer use, computer history or
  StackChan, or `fermix secret set` on a sandbox variable, and the running
  Fermix applied it. Each of these is now refused to a process Fermix started,
  with "Only the owner can change a computer's own settings, its sandbox among
  them: use the Fermix app or the setup page.", and nothing is saved. The same
  commands from your own terminal work as before.
- **The agent's browser can no longer open Fermix's own setup page.** A tab of
  your own browser that you hand over can hold the setup page's sign-in, and
  with it the agent could have changed every setting the setup page does. The
  browser now refuses Fermix's own web interface in every profile: its port on
  `localhost`, `127.0.0.1`, `::1` or any other loopback spelling, and a page
  served from there under any name. The refusal is `navigation_blocked`, or
  `read_blocked` for a page already there, and `allowed_hosts` does not lift
  it. Other local ports, such as a development server, open as before.
- **The Obsidian plugin can no longer reach a file outside your vault.** It
  checked a note's path only as written, so a symlink (a link to another file)
  planted in the vault let it read any file you can, such as an SSH key, or
  add to one, such as a shell profile, and creating a note at a broken link
  made a file outside the vault. Every path must now resolve, links followed,
  inside the vault's real folder, or the call fails with "path escapes the
  vault", and notes in a folder linked in from elsewhere on disk can no longer
  be read, listed or added to. Links that stay inside the vault keep working.
  The catalog offers Obsidian 1.0.5 with the fix: a new install gets it, an
  installed copy moves with `fermix plugins upgrade obsidian`, and the Mac app
  has no plugin update yet.
- **What computer history records no longer reaches a trace or Opik.** The
  call that summarizes a sitting carries what you typed and the pages you
  visited in the apps you chose, and with content capture on
  (`[fermix_core.telemetry] capture_content`) its request and reply went into
  the trace and to Opik like any other call's. That call's content is now
  never kept, whatever the setting says; its provider, model, tokens and
  timing still are.
- **Computer history on a Mac no longer keeps what you type in a terminal.**
  In Terminal, iTerm2, Warp, kitty, Alacritty, Ghostty, WezTerm, Hyper or any
  other app that runs a shell, a field that changed now keeps only how many
  characters it holds, as on Linux, because a `sudo` or `ssh` password prompt
  is not marked as a password field. A password field is now known by the mark
  macOS gives it, so its value is never read. In a browser, what has the focus
  is named only when it is a field, by its label, so an address bar's
  suggestion, which repeats what you typed, is no longer kept.
- **Only you take an Always On step.** Setting Always On up, a move, a move
  back, a restore and the recovery passphrase are your decisions: a process
  Fermix started is refused each of them with "Only the owner can set up
  Always On, move Fermix or set its recovery passphrase: use the Fermix app,
  the setup page or your own terminal.", it is refused adding, removing or
  disconnecting a computer too, and the agent has no tool for any of them. The
  steps your server takes for a computer linked to it (opening a code, adding
  a computer, reviewing or starting a move, a backup now, a restart) answer
  only that computer's request over their encrypted link, and no local caller
  on the server can take them directly.
- **Your server never changes what a computer allows.** Whoever asks, Fermix
  on your server cannot switch on something a computer offers, change its
  sandbox, allow a folder there, answer a macOS permission prompt, change who
  iMessage may write to or read a website password saved there: each is done
  at that computer. A computer's own settings stay in its `machine.toml`,
  which never travels; the server refuses a write to them forwarded over the
  link, and a command the server runs on a computer cannot change them, as no
  command Fermix runs can. Each request names the kind of turn that made it
  and the computer applies its own rules to it, which guards against a fault
  on the server, not against a server that was taken over: with files and
  commands on and a computer's sandbox Open, such a server could read and
  change that account's files there, which Move now's review warns of.
- **No code, key or passphrase lands in a log or a shell history.** The
  enrollment code is shown once and never logged, and the command for your
  server carries none: the server asks for it without showing it, or reads
  `FERMIX_ENROLL_CODE` from cloud-init user data. `fermix computer join` asks
  for its code or reads it piped in, never as an argument, and `fermix
  always-on` refuses a recovery passphrase typed as one. A Tailscale auth key
  is never shown, logged or put on a command line, and is removed from the
  server as soon as Tailscale has read it; never pass it on sudo's command
  line, which sudo logs. The recovery passphrase never reaches a log line, a
  crash report or a trace, Fermix keeps only the key derived from it, and the
  setup page's request logs hide any field named for a passphrase.
- **What your server holds, and what its host can read.** The server's hosting
  provider can technically read its disk (Fermix adds no disk encryption,
  whose key would have to sit on the same disk), so Fermix keeps less there:
  the prompts, replies, tool input and output and shell commands in its traces
  about a day (through the previous UTC day), and the rest of each trace 14
  days, at most 1 GiB. What leaves the server is encrypted end to end:
  snapshots to your recovery key, of which the server keeps only the half that
  writes them, so neither it nor its host can open one, and every link to your
  phones and computers. On the server your secrets are Fermix's own secret
  files, readable only by its `fermix` account and kept by the sandbox from
  every command Fermix runs; those your Mac kept in its keychain travel inside
  the encrypted move and are never written in clear on your computer.
- **A computer's link key stays on that computer.** The key a computer links
  to your server with is kept in its Keychain on a Mac or its keyring on Linux
  (or the file store where you chose it), never in the home folder, so no
  backup, move or copy of the home carries it; Disconnect this computer and a
  move back delete it.
- **Fermix on your server cannot reach its cloud's metadata service.** At
  every boot the server blocks the instance metadata addresses for every
  account but root, except DNS and time, which some clouds serve from the same
  address. On a server built with fermix-server-aws, Fermix writes its S3
  snapshots with a one-hour session a root helper hands it, which can only add
  snapshots to that bucket, so no key is stored anywhere.

### Added

- **Always On: Fermix keeps running on a Linux server you own.** Your home
  (its settings, memory, secrets, skills and workspace) moves from your Mac or
  Linux computer to a Linux server you control, so Fermix keeps working with
  that computer closed, and the computer it left stays linked to it. Start
  from the Always On pane of the Fermix app, the setup page's Always On tab
  (`fermix setup`) or `fermix always-on` in a terminal. The server is one you
  already have: Debian 12 or 13, or Ubuntu 24.04, on arm64 or x86_64, running
  Linux 6.2 or later with Landlock enabled, as Debian 13 and Ubuntu 24.04 are
  by default (Debian 12's own kernel is not). Always On needs Reach from
  anywhere on (the first code after a start waits up to ten seconds for it to
  start), and Fermix creates, powers and deletes no server.
- **Your server is set up with one command.** Use my own Linux server opens a
  code that works once, for 30 minutes, shown with Copy and a line naming the
  systems it takes and until when it works, beside the command to run on the
  server, `curl -fsSL https://fermix.ai/install | sudo sh -s -- --always-on`,
  whose `--version` names this computer's release. Replace the code opens a
  new one and ends the old, Cancel the code closes it, Connecting your server
  can be cancelled too, and a code that ran out with no server leaves that
  screen. The command checks the release's Always On script against the sha256
  fermix.ai lists for it and runs it: the script asks for the code, refuses a
  kernel that cannot sandbox commands before it installs anything, gives a
  server with no swap 2 GB of it, installs Fermix and a `fermix` account to
  run it, enrolls the server, starts its service, installs Chromium on Debian
  (on Ubuntu, install a browser yourself) and waits for your computer to
  accept the server. `--snapshot-bucket` and `--snapshot-region` name where
  the server keeps its snapshots, and `--restore` prepares a server to restore
  your home from one instead. It prints its own steps, not the progress of
  every package Debian installs (Chromium alone brings about 150), though a
  failed install still shows apt-get's own message, and each command it gives
  you works from the directory you log in to. A server whose setup did not
  finish, that waited 24 hours for its move, or that waits for a move your
  computer gave up on is set up again by the same command with a new code, as
  its own `fermix home status` says; the code it enrolled with is refused
  while it enrolls or waits, and a run whose enrollment is refused keeps the
  enrollment it had. On a server already set up, the command keeps Fermix
  running (given a code, it refuses) and names the server and the commands
  that remove its home, and on one whose home Fermix cannot read it gives the
  command that shows why; it never removes a home itself.
- **Your server keeps itself up to date.** Debian's security updates install
  every day. Every five minutes the server installs the newest Fermix release
  whose home a published app for each computer keeping its backups can read,
  by fermix.ai's release table (`update` in `fermix home status --json`: the
  release it runs, the one it may install, and a newer one still waiting for
  an app); it never goes back down, and installs nothing while it cannot read
  the table or list its computers. It restarts Fermix after an update, never
  during a move and only once any command, screen session or message send
  running on a computer ends, ten minutes at most. Reboots wait for 04:00 UTC,
  when the nightly run reboots if an update asks for it; a move holds that off
  two nights at most. The two runs never install at once, a run that fails
  leaves Fermix running and says why in the journal, a five-minute run with
  nothing due writes nothing there, and each update replaces the server's
  update script with the new release's own. `sudo fermix-update --release X`
  updates by hand under the same rule: it refuses an older release, one
  fermix.ai does not list and one whose home no published app reads yet,
  unless `--ahead-of-apps` is added, after which each computer that keeps
  backups says "Your server runs a newer Fermix than this Mac can restore."
- **Your computers and your server can run different releases.** A computer
  that has not installed an update never holds the server back: one up to two
  minor versions behind its server is served in full; one further behind, or
  whose version is not known, keeps its settings and says to update Fermix on
  it, and its chat, the server's work on it and its computer history wait
  until it does. A computer ahead of its server speaks the server's version of
  the chat protocol, and the two speak the newest version of the phone wire
  both know, so a computer one version ahead or behind links and one further
  apart is told which side to update. A computer that updated first says its
  server updates on its own once the app for each computer keeping your
  backups carries the newer release. A home is read by its format, never by
  which Fermix wrote it, and a release changes the format only when it writes
  something an older Fermix cannot read, so most releases need no new app, and
  a move, a move back and Restore on this Mac take a newer Fermix's home of
  the same format. A home in a newer format is refused before anything is
  written, and Move back and Restore on this Mac then say "Update Fermix on
  this Mac first" in their place.
- **The move, reviewed before anything moves.** A server enrolled with the
  code waits for the move ("Your server is ready. Fermix moves to it when you
  press Move now.", with until when it waits); each side names the other by
  its hostname, or a Mac by the computer name in its Sharing settings. Move
  now looks the move over again as you press it, refuses with every reason it
  cannot start, and its confirm names every warning, one per line, before
  anything moves. The review covers a meeting the notetaker is in, which
  blocks the move; a voice call in progress; the secrets that move from this
  computer's keychain (one it cannot read blocks, named as its settings row
  labels it); the server's Fermix, which must read this home and whose home
  this computer must be able to read back, now or once its update is
  published; free disk, about twice the home on each side; a home over 5 GiB
  where the server backs up to S3; the plugins with no build for the server; a
  dev plugin folder, which stays on this computer; a home the move cannot
  carry, such as one with a link out of it, named with the path and what to do
  in the words `fermix home export` uses; and what stops, each only where you
  use it: Google Meet meetings (Zoom's carry on at the server where Zoom is
  set up), StackChan, WhatsApp until it has its public address, Slack unless
  it uses Socket Mode, and coding agents approved here. It also says that a
  recurring job more than an hour late is skipped, that Telegram's messages
  wait out the move, that this computer serves nothing while it runs, and that
  a Fermix you started from a terminal stops when the move starts and needs
  starting again. Calls from your phone carry on at the server, on its Talk to
  Fermix, whose key moves with your secrets. A server waiting for its move,
  whose review blocks it or whose move was undone can be dropped with Forget
  this server, after a confirm. Why a move was undone is said plainly
  ("studio-server turned the move down, so nothing moved."), with the server's
  own reason where you can act on it, such as its disk space, and the
  technical words in the log; Try again keeps on for your server only what you
  left ticked, never the defaults.
- **Moving with your recovery passphrase.** Move now asks for your recovery
  passphrase: the first move sets it, typed twice, and every move after checks
  that it is the one you set ("That is not the recovery passphrase you set."),
  so a typo never becomes the key your server's snapshots are encrypted to,
  and a move never makes a second key. Each screen of the move shows its four
  steps with yours marked and, while it moves, the route to your server and
  how much it has sent or received. Your computer stays awake while the move
  runs, and only then. Each side logs one line per phase (capture, send,
  staging and commit on your computer; receive, staging and activation on the
  server) with when it started and ended, how long it took and the bytes it
  captured, sent or received. Paired phones see a reconnect. Right after the
  move the server installs your plugins again for itself, checked as any
  install is, and one it could not install says so in Plugins, with Install….
  The server announces nothing over mDNS, whatever the settings it took from
  your computer say. The computer your home left then works through the
  server: its app's chat and Fermix-wide settings go there through this
  computer's Fermix, a settings call costing one round trip, and what this
  computer still holds of your memory is a retired copy it never opens. Doctor
  there checks this computer, whatever scope it is asked for, and refuses only
  the network checks, which would call a provider with the retired
  credentials.
- **Backups of your server, encrypted to your passphrase.** Once a recovery
  passphrase is set, your server keeps encrypted snapshots of itself every six
  hours by default, the first as soon as your computer connects after the
  move: on the computer your home left (its newest three, never leaving less
  than 2 GiB free there), and in an S3 bucket where the server's own setup
  names one; a lost server is restored from the newest. On a server built with
  fermix-server-aws the bucket comes from `enable_s3_backups`; another S3
  service is set on the server itself. A bucket the server's setup named stays
  with that server: a move back, a move to a server whose setup named none,
  and Restore on this Mac leave it behind, while a bucket set by hand with
  access keys moves with your home. Back up now takes one at once and its
  screen shows it until it ends; `fermix always-on back-up-now --wait` returns
  then, exiting 1 when it failed. The backup settings on the computer your
  home left show whether the recovery passphrase is set, with Change (`fermix
  always-on change-passphrase`), after which the backups made before still
  open only with the passphrase you set before, and that your server keeps an
  S3 copy where it does; a computer that never moved shows no backup settings.
- **One screen says where Always On stands, and Fermix takes every step.** The
  app, the setup page's tab, `fermix always-on` and `fermix home status` all
  draw the screen Fermix works out: one short sentence, at most one more under
  it (what to check or do, until when your server waits, why a move was
  undone, a failure's own words), one main button or none, every other step
  beside it, and one help link to that screen's section of the Always On docs.
  The moment a step starts the screen says so (your server connecting, the
  move, a move back, a restore), every way a step ends stays on screen
  afterwards, and every surface reads whether Always On is still at it from
  the screen's `outcome`. Details hold facts only, in your own time zone: the
  server, its system and version, until when it waits, each backup and the S3
  bucket, the space your computer's copies take, the server's disk and, while
  linked, Connection. Every problem comes with the one action that fixes it: a
  server silent for ten minutes while your computer is awake (Restore on this
  Mac where your computer keeps a copy), a computer too old for its server
  (Update), a review that blocks the move (Check again), the server's disk 85%
  full, or a last backup over three days old or failed, with where it went,
  its error and when it was tried, until one succeeds (Back up now); a move
  back that stopped offers Move back again, and a restore that stopped before
  its copy was in place is offered again. Each action says what you must give
  (your recovery passphrase) and the sentence you accept before Fermix moves,
  restores or forgets, and goes as one request with the screen it was pressed
  on: if Always On changed meanwhile (another window pressed first, the server
  moved on), Fermix does nothing, says so and shows the screen again, so a
  confirm accepted on an older screen never runs. A computer your home left
  sends the server's steps over the link itself. The apps raise each
  occurrence as a notification once (the server ready, the move done, the
  server out of reach, the last backup a week old, a computer that joined,
  Fermix back on your computer after a move back, a finished Restore on this
  Mac naming the backup's day, a server that waited 24 hours and must be set
  up again), and the server tells your phones once when its newest backup is a
  week old. Fermix tells a connected app when the screen changes, so no app
  checks Always On on a timer, `home.status` can wait for the screen to change
  instead of being asked again and again, and nothing runs for Always On while
  it is not set up.
- **Set up Always On from the setup page.** On a Homebrew or Linux install,
  `fermix setup` opens the setup page, whose Always On tab takes every step
  the app's pane takes: a code for your server, shown once with its command,
  Copy and until when; Back up now; Move now with your recovery passphrase,
  typed twice the first time; Move back and Restore on this computer. The tab
  follows Always On as it changes with no Refresh, and after Move now the page
  waits for Fermix to start again and opens on Always On. On a computer your
  home left the page opens on Always On, saying "Fermix-wide settings live on
  your server, <name>. This page sets up this computer and Always On.": its
  Sandbox and Doctor tabs set up this computer, and its other tabs say to
  change their settings in the Fermix app on any of your computers. Inside the
  Mac app the page has no Always On tab: the app's own pane is there.
- **Always On from a terminal: `fermix always-on`.** On a Homebrew or Linux
  install without the Fermix app, `fermix always-on` shows where Always On
  stands and walks you through each step: it prints the command for your
  server and, once, the code the server asks for, asks before anything moves
  or restores (No unless you say yes), asks for your recovery passphrase
  without showing it (twice the first time) and waits until each step is done
  before offering the next. `fermix always-on STEP` takes one step
  (`own-server`, `move-now`, `move-back`, `restore-here`, `back-up-now`,
  `change-passphrase`, `add-computer`, `restart-server` and the rest), and a
  script runs it with no terminal: `--recovery-passphrase-file`, `--yes` to
  accept the step's confirm, `--wait` to wait and `--json` for one
  machine-readable answer. A step that waits exits 1 when it ends on a problem
  (`step_failed`) or is still running after 45 minutes (`step_unfinished`),
  each with the screen where it stands, while reading the screen alone exits 0
  whatever it shows. On a Mac whose Fermix the app manages it points you to
  the app's Always On pane, and `fermix home status` ends its first line with
  where the next step is taken.
- **Your server on your tailnet, and the link to it.** Add `--tailscale` to
  the server's command (Always On folds it under "Also join your tailnet
  (optional)") and it asks for a Tailscale auth key without showing it
  (cloud-init user data passes it in `TS_AUTHKEY`), installs Tailscale from
  Tailscale's own signed package repository, checking its signing key first,
  and joins your tailnet before the server enrolls. Declare
  `tag:fermix-server` in your tailnet policy, create a one-off, pre-approved
  key with that tag, and let only your own devices reach the server's UDP port
  4033 there: the setup opens no firewall port for it. A key that is not one,
  an OAuth client secret among them, is refused before anything is installed.
  A server already on a tailnet is left on it and the command names the
  tailnet; given a key there, or on a server whose Tailscale is logged in but
  down, it stops and says what to run. Without `--tailscale` nothing of
  Tailscale is installed. The server's Fermix listens on one fixed UDP port,
  4033, and tells your computer its Tailscale addresses when it enrolls and
  each time your computer connects; your computer tries them beside Fermix's
  relay, so on the same tailnet it reaches the server even while the relay is
  down. A server without Tailscale, or with Tailscale in userspace-networking
  mode, connects through the relay. While the link is up, Details end with
  Connection, Direct or Through Fermix's network, `fermix doctor` has a server
  link line saying the same, and `home.status` names the path (`primary.path`,
  `direct` or `relay`). If something else on the server holds port 4033,
  Doctor's remote reach line names the port and Fermix tries again on its
  backoff, saying so in the log when it starts failing and again at the 10th,
  100th and later tries in a row; still held a day later, it stops, and its
  log and Doctor say to free the port and restart Fermix. A server still
  enrolling names the port in `fermix home status` once its code expires.
- **WhatsApp and webhook sources reach your server through Tailscale Funnel.**
  Once Fermix runs on your server, Always On on your computer says in one
  sentence what they need and shows, each folded under its name with Copy, the
  command to run on the server with `sudo`: WhatsApp's while WhatsApp is on,
  with where to set the address it prints as Meta's Callback URL (WhatsApp
  stops at the move until you do), and each webhook source's, which carries
  none of its URL's secret, with the host to give its sender, on the server's
  own ports. Beside them is the one step your tailnet takes once (let
  `tag:fermix-server` use Funnel, and turn on MagicDNS and HTTPS certificates)
  and a link to the rest in the Always On docs. Slack in Socket Mode, Telegram
  and Discord need none of this.
- **Add another computer with a code and six digits.** Add a computer in
  Always On on a computer already in your Fermix, or `fermix always-on
  add-computer` on the server, opens a code that works once, for 30 minutes.
  On the new computer you connect to a Fermix that already runs with that code
  (with no app, stop Fermix there and run `fermix computer join`). It shows
  six digits taken from its encrypted connection, and you add it by typing
  them where your Always On screens ask (Add it, or `fermix always-on
  approve-computer --sas` on the server; Do not add it, or `deny-computer`);
  that side is never shown them, so someone who merely saw the code cannot
  join. Until you add it, it has no access: not adding it, wrong digits or the
  code running out add nothing, a connection that drops while it waits spends
  nothing and shows new digits, the ones to type, a join that fails as it
  starts leaves no key behind, and Cancel on the new computer makes it its own
  Fermix again. A computer that joins moves nothing, holds no memory of its
  own, starts with everything Fermix on your server may use switched off, its
  computer history too, keeps no backups and offers no Move back; its
  readiness and `fermix doctor` judge only its sandbox, and it logs no channel
  it does not start. One that already has a Fermix of its own (a message, a
  memory, a scheduled job, a computer history note, a paired device, a home
  that moved or a link to a server that still knows it) is refused, and
  nothing is deleted to make room; the memories its first start and every
  settings save write (your name, time zone and style and the assistant's
  name) do not count, and stay unread. A phone cannot add a computer yet.
- **Remove, disconnect or rename a computer.** Remove a computer from your
  devices (the apps' device list, or `fermix devices revoke` on the server)
  and its link ends; the one that keeps the only copies of your server's
  backups asks first ("<name> keeps the only copies of your server's backups.
  Remove it anyway?", `--yes` at a terminal). A computer that joined and was
  removed, or that your server no longer knows because it was restored from a
  backup taken before the computer joined, says "Your server no longer knows
  this Mac. To join your Fermix again, enter a new code from Add a computer."
  ("this computer" off a Mac), and a new code joins it again. It says so with
  Fermix stopped as well (`fermix home status`), and one whose server knows
  it again by the time the code is entered keeps its link and is refused as
  a computer with a Fermix of its own. One removed while its Fermix was
  stopped can join again once Fermix has started there.
  Disconnect this computer does the same from the computer itself and deletes
  its key: a computer that joined says "This Mac is not connected to a
  Fermix." and is its own Fermix again once it restarts, and the one your home
  moved from stays retired with its copies of the backups. One
  that fails part-way leaves the computer connected, and asking again finishes
  it. A computer can be renamed (`computers.rename`) to one line of at most 64
  bytes that your other computers and your server do not use, and Fermix and
  the model call it by that name.
- **What Fermix on your server may use is each computer's choice.** Under This
  computer in its Always On pane: Fermix on your server may use this computer
  (the switch that turns it all off, from the next request), Files and
  commands (one switch, since a command reads the same files under the same
  sandbox), The browser, Your screen and, on a Mac, Messages and Apple Maps;
  on a Linux computer without the app, `fermix settings set computer
  computer_files_and_shell=false` and its kin. Every switch applies at once,
  and only someone at that computer changes it. Computer history has no switch
  here: a computer gives your server its history while its own Computer
  history switch is on, with everything on there. A call, an attached file, a
  robot or a notification reaching your server from a computer has no switch
  here either: each follows its own setting. Move now's review lists what the
  computer your home leaves keeps on for your server ("files and commands, in
  this Mac's sandbox (Standard)", the browser, and the screen, Messages and
  computer history where their own settings have them on), one line each,
  which you can untick; the choice is written when the move goes through, the
  history line turning that computer's recording on or off, so an undone move
  leaves nothing. Switching one thing off at a computer ends at once what
  Fermix on your server was running or had waiting there for it, each answered
  "studio Mac has the browser switched off. Only someone at studio Mac can
  switch it on."; work using the computer's other offers goes on.
- **Fermix on your server works with files and commands on your computers.**
  Ask for a file on your studio Mac, or to run something there, and Fermix
  reads, writes, edits and searches files, looks at pictures, runs commands
  and git, and sends you a file from that computer, inside that computer's own
  sandbox: its mode, its folders and its allowed variables, with Seatbelt or
  Landlock holding each command. It works only while Files and commands is
  switched on in that computer's This computer settings. Every answer names
  the computer it came from, so a path on your server is never taken for one
  on your Mac. Fermix is told the folders each computer's files and commands
  reach, named from `~` (`~/Projects`) so your account's name stays out of
  what the model reads, and a path outside them is refused with the folders
  that computer allows: a folder can be allowed only at that computer. A
  computer that is asleep or offline is refused at once with when it was last
  seen, nothing waits for it to wake, and it keeps the screen actions it last
  offered. After Fermix read something from outside, a command on a Mac still
  runs, held by its sandbox, and a command on a Linux computer waits for your
  confirm in the chat, which names the computer. A command or a write whose
  answer is lost is never run twice: Fermix says whether it happened is not
  known, and one that ran but whose output was lost on the way says it ran.
  Only your own turns can name a computer, your scheduled jobs among them: a
  guest's turn and a worker a skill or a sub-agent runs (a plugin skill's
  above all) are offered none, and refused if they name one. Requests waiting
  when a computer's request handler restarts are answered at once as not run,
  and the server asks again about whatever it still waits on there, so no
  request is waited on for ever; a folder that does not answer, or a stop that
  hangs, holds up only its own request. Each request is written to that
  computer's own record before it runs and when it ends, never with its
  content, and its app shows the newest 2,000 of the last 7 days as What
  Fermix did on this computer, each in plain words ("commands", "run a
  command") beside its ids; a command that failed is recorded as failed, while
  Fermix still reads its whole output.
- **Fermix on your server can use your computer's browser, where you are
  signed in.** Ask for something on a site you are signed in to on your studio
  Mac and Fermix drives that Mac's browser: the Fermix app's own browser when
  the app is open there, else its Chrome, or a tab you granted with the
  extension, with that computer's own browser settings and network checks.
  Your website logins keep every rule: the password stays in that Mac's
  keychain and the app there types it after you approve in the chat, never for
  a scheduled run, a cue, a worker, a voice call or a shared channel, which
  your server refuses and your Mac refuses again. Your server's own browser
  stays the default, and a task that began in your Mac's browser stays there:
  if the Mac goes to sleep mid-task, Fermix says so rather than carry on
  somewhere else, and on a voice call a task stays on your Mac across the
  call. Files cross as bytes, at most 20 MiB: screenshots, PDFs and downloads
  come back to your server, your Mac keeps its own copy for a day, so a
  download whose bytes were lost on the way is still there and Fermix names
  where, and a file you upload goes to your Mac. It works only while The
  browser is switched on in that computer's This computer settings, and each
  step is in that computer's record of what Fermix did there.
- **Fermix on your server can see and control your computer's screen.** Ask
  for something on your studio Mac's screen and Fermix on your server, which
  has no screen of its own, looks at it and acts on it there, one step at a
  time, with the actions that Mac's own helper offers. It works only while
  Your screen is switched on in that computer's This computer settings, only
  from your own chat or call (never a scheduled run, a cue, a worker or a
  shared channel, which your server refuses and your Mac refuses again), and
  under that Mac's own rules: its sandbox mode sets what Fermix may do there
  (Strict only looks), and an action waits or steps aside while you are typing
  at it. While your server holds the screen, your Mac's app shows a mark,
  "Fermix on your server is controlling this screen.", with Stop; Stop, or
  switching Your screen or everything off there, ends it at once, Fermix is
  told the person at the Mac stopped it, and the mark and Stop work while the
  screen's helper is still starting. Your server holds the screen for as long
  as its session lasts, paused included, so a pause holds until you resume and
  a long gap between steps starts nothing over; your Mac lets go of a server
  it has not heard from for two minutes. One conversation holds a screen at a
  time, and each step is in that computer's record. Screen sharing on a voice
  call stays your server's own.
- **iMessage keeps working after your home moves to your server.** Your Mac's
  Messages carry it: you text the same Apple ID as before, your server reads
  and answers, and the helper, its macOS permissions and the list of who
  Fermix may message stay on that Mac, which only someone at the Mac can
  change; your iMessage owner and guests are your home's settings, so your
  server knows them. It works while Messages is switched on in that Mac's This
  computer settings, so the move's review lists it among what the Mac keeps
  on. One Mac carries it, and a second that offers it too is refused by name.
  While that Mac is asleep or offline iMessage shows away: a message to you
  fails at once, saying so, nothing is kept to send later, and a question that
  waits on you (an approval) goes to a channel on your server instead. When
  the Mac is back, Fermix reads what came in meanwhile, up to 500 messages
  from the last day, and tells you once if it missed more. Photos and files go
  both ways, up to 20 MiB. Each message names the kind of turn that sent it,
  so your Mac refuses one a delegated worker sends and its record says who
  asked. Your server asks for iMessage setup only when setup is owed, and
  gives the apps its own sentence for each iMessage readiness problem, naming
  that Mac.
- **Computer history from every computer becomes one memory on your home.**
  Each computer whose own Computer history switch is on, with everything
  Fermix on your server may use there on, records into its own store, where
  the raw record stays (48 hours), and sends each finished sitting to your
  home, which has its summarizer summarize it and keeps the note, marked with
  that computer; the sitting's text is never written on your server, and a
  computer set to summarize on its own model sends only the note. "What was I
  working on on the studio Mac this morning?" and "what did I do across my
  computers yesterday?" both have an answer: each result names the machine,
  `recall_activity`'s `computer` ("this computer", or a computer's name) takes
  one machine's notes alone, the daily roll-up runs once across the computers
  still recording, and work that moved from one computer to another is one
  thread. `/history purge` and `/history pause` from chat reach every
  computer, one that is asleep once it is next connected, and until then your
  home takes nothing from it inside that window; a purged window never gains a
  note. `/history off studio Mac` switches that computer's history off from
  anywhere: your home takes nothing more from it at once, and the computer
  turns its recorder off when told, or once it is back; only someone at it
  switches it on again. `/history status` shows one block per computer with
  what it last reported of its recorder (its state, what it has not sent and
  its coverage, with the report's age). What Fermix on your server did on a
  computer's screen or in its browser is never reported as yours. Your notes
  travel with your home when it moves, and the notes a Mac made as its own
  home are named for that Mac on your server, and are "this computer" again
  after a move back.
- **A reminder for your computer still rings on your computer after the
  move.** A reminder or timer set to ring on "this computer" that comes due on
  your server, which has no notification centre, is shown by each of your
  computers that is awake (up to sixteen), the way it would be at home: the
  Fermix app on a Mac, with its Snooze 10 minutes, which snoozes it on your
  server, or the desktop's notifications on Linux. A computer shows a reminder
  once, so a retry never rings twice. One due while no computer is awake is
  tried again while it is still valid, and setting one is refused only when no
  computer is linked or every awake one says it cannot show it, in that
  computer's words. Switching off "Fermix on your server may use this
  computer" stops it on that computer, with no switch of its own, and Fermix
  tells you on the server that the reminder rings on your computers, never on
  the server.
- **The meeting notetaker works on your server.** Once Fermix runs on your
  server it joins your Zoom meetings there, awake whenever a meeting starts,
  with the Zoom settings and secret that moved with it. Google Meet is not
  available on the server yet, since its notetaker needs a Google sign-in on a
  computer with a screen: a Meet link, the notetaker's install and its sign-in
  each say so there, as do the Meetings pane, the server's own setup page
  (which downloads nothing and opens no browser) and `fermix doctor`, adding
  that Zoom meetings work there once Zoom is set up where it is not. A move
  either way is refused while the notetaker is in a meeting, naming it, since
  the move would end it before its notes are written, and once a move is under
  way the notetaker joins no meeting until it is done. Each meeting's notes
  move with your home, and Fermix reads them where your home keeps them. After
  a move back your Mac runs meetings again, and Move now's confirm says when
  the notetaker your Mac kept needs installing again.
- **Your computer's Fermix app calls Fermix and attaches files through your
  server.** After a move, Begin voice call in the Mac's (or a linked Linux
  computer's) app reaches your server, which runs the call on its own Talk to
  Fermix, key, tools and memory, as it runs a call from your phone, while the
  app keeps its microphone, speaker and echo cancellation. One call at a time
  covers your whole home: a call from your phone while the Mac's is up is
  refused, saying the call is on that computer, and the reverse. A dropped
  link is held 20 seconds and the call picks up where it was; a link too slow
  or gone silent ends the call alone, never the chat. The call cannot look at
  your screen. The attach button sends each file to your server through this
  computer's Fermix, which checks it, never sends a file the server already
  has, and says once the server has it, or why not. Moving back, the review
  names a call in progress on that computer, and once your server takes Move
  now the call is hung up cleanly and a file still sending is dropped, each
  with a sentence; a Move now the server refuses, such as for a mistyped
  recovery passphrase, leaves both as they were.
- **Your server looks places up in Apple Maps on your Mac.** A Mac running the
  Fermix app offers its server Apple Maps, on by default and switched for each
  Mac under Apple Maps in its This computer settings, and a server whose own
  build has no Apple Maps then searches there for a place search and a trip's
  place lookups, with no key: of the connected Macs that offer it, the one
  seen most recently answers, each search bounded at 15 seconds. While no such
  Mac is connected the server has no place search: a search is refused at once
  and never sent to Brave, unless `[fermix_core.tools.place_search] backend =
  "brave"` keeps it on Brave. A trip's lookups stop when the Mac is away,
  switched off, refusing or not answering, and save the stops without a place,
  saying which and why, while a busy Mac stops nothing; a stop left unplaced
  because the Mac was away, slow or busy is placed by your server once that
  Mac is online again. Every trip answer says what placed the stops its
  lookups placed ("Placed with Apple Maps on studio Mac: [3]."), and the Place
  search setting shows Apple Maps on your Mac as the choice in force.
- **One set of settings after a move.** Once Fermix runs on your server, every
  Fermix app shows the server's settings, every pane: changing the sandbox,
  the coding agents' approval or the browser in a linked computer's Settings
  changes them on the server ("Sandbox on garden server"), as Move now's
  review says. Your server starts in the Open sandbox, free inside the
  server's account with its secrets still unreadable, and says so once in its
  log ("This server uses its own sandbox setting: open."), so it can stay Open
  while a Mac stays Strict. Coding agents run on the server only once you
  approve them there (Allow coding agents to run on this server, in every
  computer's Coding agents pane under the server's name), and installing and
  signing in Codex or Claude Code there take a terminal on the server; your
  Mac keeps its own approval, in force again after a move back. With coding
  agents approved here, the review says to allow them on the server too. What
  belongs to one computer alone (what the server may use there, and that
  computer's own sandbox, browser, screen and history) is listed apart, under
  This Mac (This computer on Linux), and changes only at that computer:
  neither the server nor another computer can write it, and a stored sandbox
  variable belongs to the sandbox it is typed in. A Mac that took the home
  back keeps its own screen, history and StackChan to itself: a computer still
  linked to it neither lists nor changes them. After a move, the meeting
  notetaker's and on-device speech's installers, the coding agents' check and
  the Providers pane's detection are the server's, which runs them, while an
  install a linked computer runs itself (its browser, the computer use helper,
  the Messages helper) is followed and cancelled on that computer and listed
  after the server's running work, even while the server is out of reach. A
  change to the server's sandbox (its mode, command profile or allowed
  variables) or coding approval from a computer is said once on every Always
  On screen, naming the computer; a write that changed nothing is not said.
  `fermix settings set` says which machine it changed ("Saved Sandbox on
  garden server (sandbox): sandbox_mode"), and `fermix settings reload
  computer.sandbox` reads an outside edit of a computer's own settings, which
  a refused stored variable of its sandbox names. A server or a computer on an
  older Fermix is never written to by mistake: the computer then lists its own
  sections, shows the server's sandbox and coding settings nowhere and says
  the server updates on its own, its coding agents' check, those installers
  and that detection say the server does them only on itself, the server's
  browser settings stay listed and changeable, and the server refuses a
  sandbox variable from an older computer ("Update Fermix on this computer to
  change its sandbox values.").
- **Restart your server from any of your computers.** A sandbox mode, a key or
  a coding approval set from an app is stored on the server at once and used
  from its next start, so while one waits Always On and Settings on a linked
  computer offer Restart <server>, in the server's own words in every pane
  that shows its restart, and `fermix always-on restart-server` takes the same
  step from a terminal. The server restarts at once, or once the work it runs
  on a computer ends, ten minutes at most from when you asked, work that
  starts meanwhile included, and refuses while a move is under way; asking
  again while it waits says how long the work still holds it, or restarts it
  at once once nothing does. When it cannot read what holds it, it keeps
  waiting and restarts at the end of the ten minutes. Restart <server> is
  offered only where the server can take it, so a server on an older Fermix
  shows none, and an answer lost to the server's own restart is said as asked,
  not as the server being out of reach. `home.status` gives each engine's own
  restart state and keychain profile.
- **Move back whenever you want, or restore when your server is gone.** On the
  computer your home left, Move back to this Mac (Move back to this computer
  off a Mac), on its Always On screen or `fermix always-on move-back`, gets
  this computer ready in seconds ("Fermix still runs on your server. It moves
  back to this Mac when you press Move now.", with until when it waits, and
  the same as a notification), and Move now with your recovery passphrase
  brings Fermix back in place; Cancel stops it until the server starts the
  move. Where this computer's Fermix runs from a terminal, Move back is not
  offered, since nothing would start Fermix here again after the move, and
  Details say why; a move back this computer refuses leaves nothing open on
  your server. Your Mac's own files (logs, browser profiles, iMessage, the
  helper apps, models, coding runs, the copies of your server's backups) stay
  where they were, its own settings never left it, your secrets go back into
  its keychain, iMessage, voice calls and meetings run there again, coding
  agents run on the approval it kept, and your phones follow. Once your Mac
  runs Fermix again, it reminds you once that your server still runs its
  retired copy, for you to turn off or delete, and that copy says "This copy
  is retired: Fermix moved back to <the computer>." To change servers, move
  back, then set up the new one from Always On. When your server has not
  answered for ten minutes and your computer keeps a copy of its backups,
  Restore on this Mac (Restore on this computer off a Mac, or `fermix
  always-on restore-here`) takes Fermix back from the newest copy your
  recovery passphrase opens, once you confirm you deleted the server or
  stopped it for good: one that runs again would answer the same channels
  beside it. Its confirm names the backup's date and what is lost (messages,
  memory and jobs since that backup, and Telegram messages older than 24
  hours). Fermix deletes no server.
- **Always On lists what it does not do yet.** Under Not with Always On yet,
  the app's Always On screen (and `summary.detail.not_yet` in `home.status`)
  lists, in one short sentence each, what does not work or takes a terminal on
  the server and applies to your home: Google Meet meetings (the server joins
  only Zoom's where your Zoom app is set up, and none until it is), installing
  and signing in Codex or Claude Code, WhatsApp's public address, Slack
  without Socket Mode, StackChan, dev plugins, and computer history on a
  computer with no recorder. Your computer shows it before Move now from its
  own settings, your server shows your home's, and each linked computer shows
  its server's and then its own. StackChan works only while Fermix runs on the
  Mac itself: Pet and the setup page say "StackChan works only while Fermix
  runs on this Mac.", on a Mac that joined your home as much as on the one it
  moved from, and This Mac shows no StackChan switch while the home is on the
  server.
- **A Linux computer records computer history.** With Computer history
  switched on there and its apps listed by the names the desktop's
  accessibility bus gives them, matched exactly (which can differ from the
  name an app shows, as the Apps setting's info says), Fermix records the
  active listed app's window titles, the field you are in and what you typed
  there once it settles, and nothing from an app that is not on the list. It
  never reads a password field, a terminal or a browser, nor a one-line field
  in a GTK 4 app before GTK 4.20, which does not mark a hidden entry as a
  password field: a field there that changed keeps only how many characters it
  holds. A browser is known by its name, its program or its web engine, so
  every Firefox and Chromium fork, Thunderbird and every Electron app count as
  one, and a field inside a web page counts as a browser's in any app. No page
  address is recorded on Linux. Fermix never turns accessibility on for you,
  so a Chromium, Electron or Qt app records only while accessibility is on in
  your session, and `/history status` names the listed apps that recorded
  nothing. Sittings go where a Mac's do, and an Always On server still records
  nothing.

- **Events and reminders can be drawn as cards under a reply.** When Fermix
  stores, changes, cancels, snoozes or lists one of your events, the reply now
  carries each event as Fermix's own record: its title, when it is in Fermix's
  words, its time zone, and when and where it reminds you ("1 day and 1 hour
  before", "on Telegram"), at most eight a reply, the ones the turn changed
  first. A Mac app or phone that draws events shows them under the reply as a
  card, and Fermix there confirms in a sentence instead of writing each event
  out; a morning brief that lists your events carries its agenda the same way.
  Telegram and every other channel are unchanged: the reply still states each
  event and its date. The Mac chat socket's protocol is now version 8 (it
  still serves 7) and the phone's is version 3 (it still serves 2); an app on
  the older version is sent replies without the events, as before.

- **A voice call says hello, and hangs up on goodbye.** On GPT-Live and Grok,
  the voice now speaks first: when a call connects, from the Mac, the phone or
  an accessory, it greets you by name in one short line, then listens, and
  after the greeting says your name only once in a while. Say "bye" or
  "goodbye" ("okay, thanks, bye") and the voice says goodbye back, then the
  call ends by itself, with no button: work you handed off still finishes into
  the chat, as when you hang up. A goodbye inside a request ("remind me to say
  bye to Sam at five") keeps the call up, as does talking over the voice's
  goodbye, and only English "bye" and "goodbye" end a call for now. A goodbye
  ends a call only on version 5 of the voice wire, which this release brings:
  a call on an accessory such as StackChan already ends this way, a call from
  the Mac app or the phone app does once that app is updated for it, and until
  then a goodbye leaves the call up for you to end.
- **Call Fermix from your phone.** Fermix now takes a voice call from a paired
  phone over the phone's own encrypted connection, on GPT-Live or Grok. A
  dropped connection is not a hang-up, even one that dies without closing,
  such as Wi-Fi turned off mid-call: the call waits 20 seconds for the phone
  to come back and picks up where it was. The phone and the Mac share the one
  call at a time, and removing a phone ends its call at once along with the
  tasks it started. No phone app with calls is released yet.
- **Show Fermix things with your phone's camera during a call.** Turn the
  camera on in a call from the phone and ask about what it sees: the voice
  hands the question to your Fermix agent, which is given the camera's newest
  picture, at most eight seconds old. The voice itself sees nothing, says so
  rather than pretend, and with no current picture your agent says it cannot
  see it right now. The phone sends a picture at most once a second and at
  least every six seconds, and no picture is saved or logged: only the newest
  is held, for at most eight seconds. **Share the phone's camera** in Settings
  > Voice turns it off (`[fermix_core.realtime] camera_share`, on by default,
  GPT-Live and Grok only). The camera needs version 4 of the voice wire or
  later (this release speaks 5); the Mac app and older phone apps keep working
  on the version they speak. No phone app with the camera is released yet.
- **A StackChan robot can be Fermix's voice on your Mac.** Wired to one of the
  Mac's USB-C ports and running the Fermix firmware, the M5Stack StackChan is
  a call's microphone and speaker: tap its screen or swipe its head to talk,
  on any voice model, with your usual voice settings, keys and limits. It is
  off until you allow it under the setup page's Realtime tab, where the switch
  applies at once. Pairing happens over the cable with you at the robot: it
  asks on its screen, both screens show the same six-digit code, and you
  confirm on both. The robot only replaces this Mac's voice once you choose
  it; while it is chosen, a call at the Mac itself is refused and the Mac's
  microphone stays off, and a tap on a robot you did not choose is refused.
  When the robot needs the Fermix firmware, or firmware this Fermix can talk
  to, Fermix says so and links its install guide; Fermix never flashes it.
  Release for firmware update frees the port for the installer until you
  choose Reconnect. The Mac shows the robot's call (its voice, what was said
  and its tasks) and can end, mute or interrupt it without opening the Mac's
  own microphone, and the call carries on with the app closed. StackChan needs
  Fermix running on the Mac itself, not on an Always On server. Pairing and
  the robot's controls in the Mac app's Pet come with an app update.
- **StackChan pairs from the setup page too.** With StackChan on, the Realtime
  tab's StackChan section lists the USB devices, pairs a robot you name with
  the code to compare and Matches or Doesn't match, and shows each paired
  robot's connection, battery, power and diagnostics, with a test call,
  Release for firmware update, Reconnect, Forget, Revoke and the choice of
  voice device. Before you confirm the code it says that confirming on the
  robot burns one key on its chip for good, and that returning to stock still
  works. The robot's checks, Calibrate head and its own settings stay in the
  Mac app.
- **Plan a trip in chat.** Ask for a day trip, a week or three weeks away and
  Fermix keeps it as a trip: days in order, and on each the stops with their
  times, how long each takes, fixed bookings, notes and places. It looks each
  place up itself, within the town the trip or that day is in, named with its
  region and country so that a town sharing its name with one elsewhere is
  searched in the right one, and never places one it has nowhere to search
  near (unsure of a town's country, it makes the trip anyway and asks you); it
  says which it placed, which it found under another name (with the link, so
  you can pick it), which it found by that name only away from the town (with
  the link) and which it could not find. A stop it could not look up yet,
  because the place search was rate limited or the lookups ran out of time,
  is saved with its place's name and placed on its own once it can be (for a
  rate limit, once it resets), with no need to ask again and nothing said in
  chat; an open trip shows it land. It
  looks a stop up again at most three times, further apart each time, and
  gives up after a week; anything you change about that stop's place or words
  first wins. Ask what Thursday holds, move the museum to Friday, or have the
  plan sent to someone. Move a booked dinner by name and Fermix moves it,
  keeps it marked booked and reminds you the booking itself is yours to
  change; rearranging a day leaves a booked stop where it is. The shared text
  links every place in Apple Maps and leaves out every stop's notes and which
  stops are booked. Trips are yours alone, as your lists are: a guest or a
  group chat sees none. A request that read a web page or a search still makes
  and changes a trip, and a stop it writes is read back as data, never as
  instructions. The Mac app draws your trips: a trip shows under the reply
  that read or changed it and opens in a panel beside the chat, where you
  move, add, edit, remove, restore and share its days and stops, each change
  showing at once wherever the trip is open; Share and Copy itinerary hand on
  the same text Fermix sends from the chat. A trip happening now or coming
  next is listed first, and a trip that is over is listed last under its own
  heading, still there to open and change until you remove it; "my trip" means
  the current or next one. A paired phone reads and changes your trips over
  its own encrypted connection, as it does your lists. On a phone whose app
  does not draw trips yet, and on every other channel, a reply writes out the
  days that changed, each place linked.
- **Every day of a trip shows its town on the map, stops or not.** When a trip
  or a day is given its town, Fermix finds it once with Apple Maps, on your
  Mac or on a Mac of your home, and the Mac app frames each day around it: the
  day's own town, or else the trip's. The reply that set it says what it was
  found as ("Portland, OR, United States"), so a town read as another of the
  same name is easy to spot and fix by naming its region. A town that could
  not be looked up yet (no Mac online, Apple Maps busy or throttled) is looked
  up again later on its own, or when Fermix starts, a Mac connects or the trip
  next changes, and an open trip shows it land. A country given as a trip's
  town shows none, and a home whose place search is Brave shows no towns,
  since Brave cannot look a town up on its own.
- **Your lists on your phone, live.** A paired phone now reads and changes
  your lists as the Mac app does. A reply that read or changed a list shows
  the list under it, and you tick, add, edit, move and restore items there.
  Each change lands at once everywhere, and a change from a reply, a scheduled
  job or the Mac shows on the phone as it happens. The lists travel over the
  phone's own encrypted connection, so they work wherever Fermix runs. A phone
  app that doesn't draw lists yet keeps showing a reply's list as text.
- **Claude Fable 5.2 on the Anthropic provider and through OpenRouter.**
  `claude-fable-5-2` (`anthropic/claude-fable-5.2` on OpenRouter) joins the
  model catalog with a 1M context window and a 128k output ceiling, and is
  offered wherever a model is picked. No default changes. Like Fable 5.1 it is
  a Covered Model: an organization on zero data retention gets a 400 on every
  request until Anthropic authorizes it.
- **GPT Image 2.6 is selectable on the OpenAI images backend.**
  `gpt-image-2.6-flare` and `gpt-image-2.6-sunburst` join the image model
  picker beside the 2.5 models, and both generate and edit. The default stays
  `gpt-image-2`.
- **Perplexity's Decider can screen cue items.** The Cues **Decision model**
  setting offers **OpenRouter · Perplexity Decider** and **OpenRouter ·
  Perplexity Decider Flash** beside **OpenRouter · Jev**, on your OpenRouter
  key, each following Perplexity's newest Decider. Automatic is unchanged and
  still uses Jev on OpenRouter.
- **Your Android phone is notified while the app is closed.** Fermix now sends
  a paired Android phone its notifications through Fermix's push relay at
  push.fermix.ai, which hands them to Google to deliver, so a reply, a
  reminder or an approval waiting for you reaches the phone with the app
  closed. Each one is sealed to that phone before it leaves your Fermix, so
  neither the relay nor Google can read it, and the relay keeps nothing. There
  is nothing to set up: no Firebase project, no service account, no key, no
  setting. Fermix now decides for each phone on its own whether to notify it:
  a phone that is away is notified even while another of your phones is
  connected, and a message you already read elsewhere still notifies nobody.
  When the relay cannot be reached, the message waits in the chat for when you
  open the app, and `fermix doctor` says the push service cannot be reached
  until a later notification gets through. An iPhone is pushed through APNs as
  before, and APNs settings that are off or broken do not stop an Android
  phone's notifications. This rides version 3 of the phone wire, so a phone
  app at version 2 is told nothing new. No Android app with this is released
  yet.

### Changed

- **Release builds serve Always On.** The management wire's `hello` lists
  Always On's methods (`home.status`, `home.act`, `home.enroll.approve`,
  `home.enroll.deny`, `home.restart`, `computers.rename`,
  `computer.join.start`, `computer.join.cancel`, `computer.disconnect`,
  `computer.journal.list` and `computer.screen.stop`), the setup page has its
  Always On tab, the Mac and Linux apps can show their Always On pane, and
  `fermix always-on` and `fermix home status` work, where earlier releases
  answered "Always On is not in this release of Fermix yet."
- **Removing a device can remove a computer of your home.** `fermix devices
  revoke` and the management method `mobile.devices.revoke` remove a computer
  linked to your server as they forget a phone, where earlier releases refused
  a desktop. The one computer that keeps the only copies of your server's
  backups is removed only once confirmed: `--yes` at a terminal, or
  `confirmed: true`, without which the answer is `unavailable` with
  `capability: mobile`, its sentence and `confirm: true`, and nothing changes.
- **iMessage off a Mac names the Mac that carries it.** On an engine that does
  not run on a Mac, iMessage's readiness rows say where Messages is carried:
  `channel:imessage:carrier` while no Mac of your home carries it ("No Mac of
  yours carries Messages. On the Mac you text from, let Fermix on your server
  use Messages."), `channel:imessage:away` while that Mac is asleep or
  offline, and `channel:imessage:conflict` while two offer it, each with the
  engine's own sentence for the apps. Such an engine reports no
  `channel:imessage:mac_only` row, since a computer of your home can carry
  Messages.
- **On a voice call, Fermix says what changed in a list or a trip.** On an
  OpenAI Realtime call, or a GPT-Live or Grok call kept out of the chat, a
  request that makes or changes a list or a trip gets a sentence about what
  changed. The items or the days are read out only when you ask, and a link is
  never read aloud. On a call that joins the chat, the list or the days that
  changed are written in the chat. An OpenAI Realtime call now knows your
  lists and trips as a chat does. If they can't be read in time, the call
  starts without them.
- **Fermix names what a plan depends on that you didn't mention.** When
  something you didn't say would change the outcome, such as where you stay on
  a weekend away, the reply says so in a line. It doesn't invent the missing
  part or act on it, and a simple request gets nothing added.
- **One voice call at a time, on every voice model.** A second call now waits
  for the first whichever model runs it: OpenAI Realtime too, not only
  GPT-Live and Grok, so two calls can no longer bill side by side. The refusal
  says where the call in progress is. A call that has just ended holds its
  place for the second or so it takes to close, and a fault in what keeps the
  one call now ends the call in progress rather than letting a second one
  start beside it.
- **This computer's own settings now live in `machine.toml`.** The sandbox,
  computer use, whether computer history records here and which apps it
  watches, and the dev plugin folder describe the computer Fermix runs on, not
  your home, so the first start of this version moves them from `config.toml`
  into `machine.toml` beside it, once, and every save writes them there. What
  your home summarizes computer history with (`summarizer`) and the providers
  that may see the summaries (`remote_summaries`) stay in `config.toml`;
  `summarizer = "local"` is also written to `machine.toml`, where it keeps
  this computer's history on its own model, the daily roll-up included. While
  that line is there it decides over the summarizer `config.toml` names:
  `/history status` and the settings row say so, the log says it once at
  start, and deleting the line from `machine.toml` hands the choice back to
  `config.toml`. A save from the setup page writes only the machine settings
  it changed and takes the rest from the file as it is then, so a page left
  open in another tab never switches back on what you switched off since. To
  change one by hand, edit `machine.toml`: one added to `config.toml` is not
  read there, reloading the settings says so in the log, and the next save or
  start takes it out of `config.toml`. In a home the Mac app manages only the
  app moves them: a `fermix` command from another install refuses to start
  there until the app has. As with `config.toml`, no command or file tool the
  agent runs can read or change `machine.toml`.
- **The browser's settings belong to each computer.** The private hosts the
  browser may open, how its tasks run, the most open tabs and whether it may
  open the Fermix app now live in each computer's `machine.toml`, so a
  server's browser and a Mac's are set apart and no move, backup or restore
  carries them. The first start of this version moves any that `config.toml`
  held into `machine.toml`, once.
- **Whether coding agents may run, and where they keep their sign-ins, belong
  to each computer.** The approval ("Allow coding agents to run on this Mac")
  and the folders Codex and Claude Code sign in from (`codex_home`,
  `claude_config_dir`) now live in `machine.toml`, so the first start of this
  version moves them out of `config.toml`, once, and no move, backup or
  restore carries them; the preferred tool stays your home's. The switch has
  its own part of the Coding agents pane, This Mac (This computer on Linux),
  labelled for the machine it approves.
- **The Computer history switch says what turning it on agrees to.** Its
  footer in settings now reads "Fermix records what you do in the apps you
  choose on this Mac. The raw record stays on this Mac for 48 hours; each
  finished sitting is summarized by Anthropic, and Fermix keeps the summary."
  with the provider your history is summarized by, or "on this Mac" for a
  local summarizer.
- **Computer history's raw record has a store of its own.** On a Mac or a
  Linux computer, what the recorder captures (kept 48 hours) moves out of
  `memory.db` at the first start of this version into `device/history.db` in
  your Fermix home, a file only your account can read that no backup, snapshot
  or move carries; the notes made from it stay in `memory.db`. A computer with
  no recorder keeps no such store and runs no part of computer history unless
  its home holds notes. A store that cannot be opened (a full disk, a damaged
  file) does not stop Fermix from starting: the recorder stays off, the rest
  runs, and `/history status` and the settings say why. Nothing older than the
  48 hours is ever summarized: the computer deletes it before it sends, and
  the home refuses a sitting that starts before them.
- **Restoring your home keeps your computer history notes.** A restore from a
  snapshot deleted every note, as if they could not leave the Mac they were
  made on. Notes are your home's and now come back with it; the raw record
  never travels.
- **Encrypted S3 snapshots are kept only by an Always On server.** A home on a
  Mac or a Linux computer no longer writes snapshots to an S3 bucket, even
  when `[fermix_core.snapshots]` in `config.toml` names one, and the bucket,
  region, keys and recovery key are no longer settings in any app or in
  `fermix settings`. `fermix home snapshots status` says "Snapshots are kept
  only by an Always On server, and this computer is not one.", and while
  `config.toml` still names a bucket, `fermix doctor` warns that S3 backups
  stopped and says to remove `s3_bucket` from `[fermix_core.snapshots]`.
  `fermix home export` and `fermix home import` move a home by hand as before.
- **A copy from a newer Fermix restores when it is in the same format.**
  `fermix home import` refused any copy a newer Fermix had written. It now
  reads a home by its format, never by which Fermix wrote it, and refuses only
  a home in a newer format, with "A newer Fermix wrote this home in a form
  this one cannot read. Update Fermix on this computer first, then try again.
  Nothing was written." A copy whose memory database cannot be opened is
  refused as possibly damaged, also with nothing written.
- **A source checkout no longer falls back to your installed home.** A `mix`
  command run in a Fermix checkout with no `FERMIX_HOME` read and could
  rewrite `~/.fermix`, the home of the app you have installed, whose engine
  may be another release. It now stops before it reads or writes anything:
  "this is a Fermix source checkout, which never uses the installed home by
  default. Set FERMIX_HOME to the home it should use...". Releases and the
  test suite are not affected.

### Removed

- **The Always On test switch.** `[fermix_core.always_on] enabled` is gone: a
  home that still carries it boots as before, Fermix names the table as
  retired once when it starts, and the next settings save drops it.
- **Always On's "not in this release" refusals.** The CLI error code
  `always_on_unavailable` and the management refusal `unavailable` with
  `capability: always_on` are gone from both published contracts, so the apps
  re-vendor them.
- **Servers Fermix would have created for you.** The cloud server creation the
  earlier contracts described behind the gate is gone, since Always On runs on
  a server you set up yourself: `home.provision.options` is no longer a
  management method, and `fermix always-on` has no `paste-token` or
  `create-server` step and no `--provider`, `--stdin`, `--type` or
  `--location` flag.

### Fixed

- **Google sign-in no longer refuses the Chrome that Fermix opens.** Signing
  in to Google there ended at "Couldn't sign you in. This browser or app may
  not be secure", and sites behind a bot check turned it away too. Fermix
  starts Chrome on a debugging port that Chrome picks, and Chrome marks a
  browser started that way as automated (`navigator.webdriver`), which is what
  those pages read. Chrome is now started with that mark off, so a page sees
  the browser a person would open. Chrome shows its "unsupported command-line
  flag" bar under the toolbar in that window; it can be closed. On a Linux
  machine with no display Chrome still runs headless and still names itself
  `HeadlessChrome`, which some sites refuse on its own.
- **A setting Fermix no longer uses is named once each time it starts.** With
  the app or the setup page open, Fermix wrote the same notice to its log
  about once a second for each such setting in your settings files until the
  next settings save, and without end on a server where nobody saves settings.
  The settings involved are a provider's retired keys, a retired plugin or its
  stored-secret mapping, the retired image backend,
  `[fermix_channels.mobile.fcm]` and computer history's `sites`. Each is
  still ignored as before. Fermix now names it once when it starts, and each
  `fermix` command names it once. `[mcp.inbound]`, named before at each start
  and again at every change to an MCP server, is now named once per start
  too.
- **Coding runs no longer hang when Fermix was started from a terminal or a
  pipe.** Codex and Claude Code, and every other command Fermix streams, were
  handed Fermix's own input instead of an empty one, so with Fermix started
  from a pipe they waited on it until the run's timeout, and from a terminal
  they could read it or be stopped. Each now starts with an empty input
  (`/dev/null`), on macOS and Linux. The Mac app's engine and an installed
  service, whose input was already empty, behave as before.
- **A command that reads its input no longer waits out its timeout.** Every
  command the `shell` tool ran, on this computer or on a computer of your
  home, was handed an input that nothing ever wrote to or closed, so a command
  that read it (`cat`, a script's `read`, a program asking a question) printed
  nothing and failed with "Command timed out" once its whole timeout had
  passed. This happened in every install, the Mac app's engine and an
  installed service included. Each command Fermix runs and waits for now
  starts with an empty input (`/dev/null`) as well, so it reads end of file at
  once, on macOS and Linux.
- **Place search on Brave keeps to Brave's rate limit.** A trip's place
  lookups ran the first alone and then four at a time, so on a Brave plan that
  allows one search a second most of a long trip's stops were left without a
  place, as rate limited. Every place search on a Brave home now goes to Brave
  one at a time, waiting when Brave's last answer says its window is spent,
  and a search Brave refuses as rate limited is sent once more after that
  wait. When the key's quota is spent for longer, such as for the month,
  nothing more is sent until it resets, and Fermix says how long. A Brave
  Search API key whose plan does not include place search is now named as
  that, in the trip's answer and to the agent, which stops searching.
- **A place search near a town finds places outside its centre.** With Apple
  Maps, a place search near a named town searched only the area Apple Maps
  gives for the town, which can be little more than its centre, so a cape, a
  mountain station or a lighthouse a few kilometres out was not found, or a
  place by another name such as a hotel came back instead. Apple Maps now
  searches at least 25 km around a named town and weighs nearness to the
  town's centre, so the town's own place usually still comes first. A trip's
  stops are looked up the same way.
- **A Fermix too busy to answer is no longer taken for one that is stopped.**
  When its control socket did not accept a connection within 3 seconds, the
  command line read Fermix as not running, so on a busy machine `fermix home
  export`, `fermix home mark-moved`, `fermix home enroll` and `fermix computer
  join` could act on a home whose engine was running. Only a missing socket or
  a refused connection now means not running; one that does not answer in time
  means Fermix could not tell, and those commands refuse and say to make sure
  it is stopped first, while `fermix status` and the other reports say they
  could not tell.
- **A Fermix on a Mac too busy to take a connection is no longer taken for one
  that is stopped either.** macOS turns a connection away at once when Fermix
  is behind on taking connections, exactly as it does when no Fermix runs, so
  those same commands could still act on a home whose engine was running, and
  a second Fermix started on that home took the running one's socket from it.
  A running Fermix now holds a lock beside its socket for as long as it runs,
  which the system lets go of when it stops, however it stops: a connection
  turned away while the lock is held means Fermix could not tell, and a second
  Fermix does not start. Fermix also lets up to 128 connections wait where 5
  did, so a busy one turns far fewer away. On a Linux package, `fermix
  restart` and `fermix service status` say in the log when they could not
  tell.
- **Codex signed in with an API key reads as signed in.** Fermix looked only
  for a ChatGPT sign-in in Codex's `auth.json`, so after `codex login
  --with-api-key` the Coding agents pane, the setup page and `fermix doctor`
  said Codex was not signed in. Both forms Codex writes now count. Fermix
  still only checks that the sign-in is there and never reads the key out.
- **A coding agent whose sign-in stopped working no longer reads as signed in
  once a run fails on it.** Fermix only sees that Codex's or Claude Code's
  sign-in file is there, so an expired sign-in read "Signed in" while every
  run failed. Now a run that fails because the agent could not sign in gives
  the agent's own words, then says which agent is signed out on which machine
  and that the run stopped. The agent then reads signed out on the setup page
  and in `fermix doctor`, the Mac app's Coding agents pane says so under the
  agents, and a watcher follow-up that would start it waits, until a run of it
  works or its sign-in file changes when you sign in again. On the setup page
  and in `fermix doctor` a sign-in file that is there now reads "sign-in
  found" rather than "authenticated". Keeping that mark never costs a run: a
  machine's store of marks that does not answer in time is logged and skipped,
  where it stopped every coding run in progress.
- **A Grok call no longer goes quiet about a finished task after you speak as
  a reply starts.** Grok could drop a reply it had just begun when you spoke,
  without ever closing it, and the call then waited on that reply for good: a
  task that finished later was never answered aloud, only in the chat, and a
  spoken "bye" did not end the call. A reply Grok starts now ends any it left
  open.
- **`fermix --version` no longer creates a Fermix home.** Every command wrote
  the web listener's signing key, `secret_key_base`, into the account's home
  as it started, making `~/.fermix` where there was none, so `fermix
  --version` run as root left `/root/.fermix` behind. Only the boot that
  serves the web listener (the daemon, the Mac app's engine) makes that key
  now, and `fermix --version`, `fermix version` and the other commands that
  start no daemon write none. The standalone and Linux package binaries still
  unpack their runtime under `~/.local` before Fermix starts, as their wrapper
  always has.
- **A `--json` command prints only its JSON on a packaged Fermix.** With
  Fermix stopped, a `--json` command could print a log warning on stdout ahead
  of its JSON, so whatever read the JSON failed: the packaged engine started
  its logging on stdout again after Fermix had moved it. Every `--json`
  command now moves logging to stderr before it runs, and one whose logging
  cannot be moved does not run and says why.
- **`fermix doctor` no longer fails a computer in the device role for what
  that role never starts.** A computer whose home moved to another host runs
  no phone channel and no ACP listener, yet its `mobile companion` and `acp
  surface` rows failed, sent you to restart the daemon or read its logs, and
  made doctor exit 1. In the device role both rows now pass and say the role
  starts neither, and phones reach the primary; a real fault, such as identity
  files with the wrong permissions, still fails.
- **Saving settings no longer writes an OpenAI section you never set.** Every
  save wrote `[fermix_core.providers.openai]` with `default_model =
  "gpt-5.4-mini"` into `config.toml`, a value Fermix itself shipped, even on a
  home that never used OpenAI, and the file's header named `~/.fermix/skills`
  whatever home it belonged to and `mix fermix.setup`, which no release has,
  as what manages it. A save now writes only the provider sections you set,
  and the header names the skills folder beside the file and what rewrites it
  (the app, the setup page, `fermix setup` and `fermix settings`). A home with
  an OpenAI key that never picked a model now runs on the catalog's default,
  GPT-6 Astra, as a fresh install was meant to: the model catalog is the one
  place that default comes from. A file that already carries that line keeps
  its model until you choose another.
- **`fermix service status` says what it covers on a Mac or a standalone
  install.** There it said "This Fermix was not installed from a Linux
  package, so there is no packaged background service for it to manage." even
  with the launch agent `fermix service install` set up running. It now says
  it reports only a Linux package's service and points to the `service unit`
  row of `fermix doctor`, which reports that install's own unit. A Linux
  package's status is unchanged.
- **A job bound to a plugin's skill can use that plugin again.** Since a job
  bound to a plugin skill started running at guest trust, it got none of the
  plugin's own tools, so a GitHub issue monitor ran with no GitHub tool at
  all, said the tools weren't connected, and later replied with made-up tool
  calls. A plugin skill now reaches its own plugin's tools, and still no other
  plugin's and none of your files, within what the job or the turn that starts
  it grants; `skill_run` of a plugin skill gets the same.
- **A scheduled job that can't use a tool it names fails and says why.** A run
  whose job names a tool its trust or skill leaves out, or one Fermix doesn't
  have right now (a plugin that is off), used to run without it and report
  `ok`. It now fails before the model is asked, naming the tools and what to
  change, and `schedule_job` and `update_job` refuse to bind a skill that
  would leave one of the job's own tools out.
- **`fermix home export` takes a home with a dev plugin folder.** The dev
  plugin folder's links to your plugin checkouts made export refuse the whole
  home. The folder and the setting that names it now stay on the computer that
  set them up, and the archive carries the rest. Each refusal of export names
  the path and what to change, then to try again, and a named pipe or a device
  in the home is called a special file or a device file.
- **`fermix` says why it won't start in a directory it can't open.** Run from
  a directory the account running it cannot open (another account's home,
  under `sudo -u`), the standalone binary and the Linux package's `fermix`
  stopped with a crash dump before printing anything. They now say in one
  sentence to run the command from a directory that account can open, before
  they unpack or start anything.
- **An X accounts source no longer asks you to sign in to X while X is
  connected.** About every two hours, while Fermix renewed the X sign-in, the
  source sent "needs your X sign-in: connect X under Plugins" and waited.
  Renewing could stall on a connection that had died while idle, and the
  source read the wait as a missing sign-in. A renewal now starts on a fresh
  connection. A source that finds the sign-in busy retries on its usual
  backoff and tells you nothing. A sign-in that is really gone still tells you
  once.
- **A plugin tool call no longer stalls after a quiet spell.** The first X,
  GitHub or Google call after a few idle minutes could reuse a connection the
  service had already closed. It then waited out the 15-second timeout: a
  lookup took about 20 seconds, and a post failed. Plugin calls now drop a
  connection that has sat idle for 15 seconds and open a fresh one.
- **iMessage restarts its helper when the helper stops reading.** A helper
  that closed its input, as one that is exiting does, left the channel up but
  unable to reach it: the next request waited out its timeout, every one after
  it failed, and the helper was never restarted. Fermix now takes that as the
  helper stopping and restarts it with the usual backoff. A helper that stops
  as it starts now fails at once, as having exited during startup, instead of
  after a 10-second wait reported as a timeout.
- **`/history off` means no more provider calls for your history.** After it,
  the daily roll-up still ran once more over the notes made since the last
  one. Now nothing more is sent anywhere for a machine whose history is off:
  the roll-up reads only the notes of machines still recording, and leaves out
  every thread that cites a note of one that is off, and on a computer that is
  its own home, with no other computer contributing, it makes no call at all.
  The notes stay, and recall still reads them.
- **A pause also keeps out what arrives late.** `/history pause` dropped
  events while it lasted, but one stamped inside the paused time that reached
  this computer's raw record after the pause ended, such as a flush that came
  late, was kept. The paused time is now fenced in the raw record as a purge
  is, so nothing stamped inside it is kept, whenever it arrives.
- **A pause never shortens a longer one.** Two pauses set close together could
  leave the earlier end in force, ending a long pause early. A pause now only
  ever moves the end later.
- **A purge or pause that ran beside another is never skipped on this
  computer.** Two `/history purge` or `/history pause` commands at once, or
  one whose own step on this computer failed, could leave this computer
  counting the earlier one as done when it was not, and a later summary could
  then include activity from the purged window. This computer now applies
  every purge and pause it has not applied, oldest first, each time, and its
  five-minute tick retries one that failed.
- **A purge or pause that half fails says exactly what happened.** The two
  steps live in separate databases: the reply said "Purge failed" or "capture
  is NOT paused" when only this computer's step had failed, though the purge
  or pause stood and no summary was being made from that window. The reply now
  says what stands, what did not happen yet and that Fermix tries again every
  five minutes; when nothing changed, it says that.
- **A list from an earlier request no longer shows under a later reply.** A
  list that a voice call's task, or a request that ended with no reply, read
  or changed could appear as a card under the next reply in the Mac app. Each
  reply now shows only what its own request touched.

## [0.18.0] - 2026-11-03

### Added

- **The Linux installer installs a release you name.** `curl -fsSL
  https://fermix.ai/install | sh -s -- --version X.Y.Z` installs that
  release instead of the latest, from that release's own files, under the
  same checksum and signature checks, and, installing a package, does nothing
  when that release is installed already. A version that is not a release is refused before anything is
  downloaded.

- **Computer use does more with an app's controls, and waits on them.**
  Beyond pressing a button and filling in a field, Fermix can now focus,
  select, tick or untick, expand, collapse and scroll to a control by its
  name, and type into a field where the app takes text that way, all without
  moving your pointer or aiming at a spot on the screen. It finds controls by
  kind and name, reads a large window in outline before opening the part it
  needs, and can read just the focused control, the open menu or the open
  dialog. It can wait, up to 25 seconds, for a control to appear, go away,
  become enabled or hold a value, in the same step as the action meant to
  cause it, and after each action it is told which dialogs, alerts, menus or
  popups that action left open. When it could look at only part of a window,
  it says it could not prove something is gone rather than assuming it is.
  Every change is read back before Fermix reports it, a control already in
  the state asked for is left alone, and a password field's contents are
  never shown. Screenshots and clicks remain for whatever an app does not list
  as a control. This works on macOS and Linux alike.

- **Computer use on Linux reaches more desktops.** On Linux x86_64 Fermix now
  reads and acts on an app's controls through the accessibility bus on any
  desktop, X11 or Wayland. Screenshots, mouse and keyboard work on X11 and on
  GNOME Wayland through the desktop portal: GNOME asks you once, the first
  time Fermix takes a screenshot, and there Fermix cannot paste or list
  windows. A "no" is remembered by the desktop until it is reset, and
  `fermix doctor` shows the command that resets it. On KDE and other Wayland
  desktops Fermix works by control alone, and knows to. Work inside one window
  (experimental, off by default) now works under X11 too, with a small badge
  above the window Fermix is in; it is never offered on Wayland, and a GTK 4
  window it is bound to is worked in by screenshot and click. Some apps list
  no controls until switched on (Qt apps need their accessibility switch,
  Chromium-based apps an assistive client), and Fermix says which.
  `fermix doctor` adds rows for the display server, the accessibility bus,
  the ATK bridge, the pixel route (and why a session has none), X11 input,
  the desktop portal and a stored screenshot refusal. Linux arm64 still has
  no helper.

- **Lists: a list per project, a shopping list, anything to tick off, kept as
  lists and never in memory.** Ask in your own chat ("start a list for the
  garden in my Projects folder", "add lemons to groceries", "tick off the
  keychain logins") and Fermix keeps each list as a record of its own, with
  sections, notes on items, and 30 days to bring back anything removed from
  the Mac app's lists. One
  message can file items into several lists, and they land together or not
  at all; an item that could belong to two lists is asked about, never
  guessed. Fermix reads and changes your lists only in your own private chats
  and voice calls, never in a group or for a guest, and a scheduled job only
  when it was set up there with the list tools allowed. After a request reads
  a page or other outside content, Fermix still adds and ticks, marked as
  such, but changes nothing else until you ask again. Memory's review leaves
  list items to the list. In a Mac app that draws lists, a list your message
  reads or changes is shown under the reply and stays current whoever
  changes it, and you can tick, add, edit, move, clear done items and bring
  removed ones back there, so Fermix says in a sentence what changed instead
  of repeating the list. Everywhere else, your phone included, ask to see a
  list and it comes as a short checklist.

- **A watcher can set off a follow-up: your own job, run whenever it passes
  an item.** Ask in chat ("watch x-feed, and whenever a post says the limits
  reset, launch Codex in ~/projects/app to review yesterday's commits") and
  the watcher gets a follow-up that runs like a scheduled job, with the
  instructions you gave and the tools you allow: a Codex or Claude Code run, a
  shell command, a browser task, a plugin action, a message to a channel or an
  image. Fermix hands it nothing from the item, so a stranger's post decides
  when it runs, never what it does; work on the post itself stays the
  watcher's task or a mandate. Each run asks first on a short card made for a
  phone (the post quoted, why it passed, what will run, with Details behind a
  tap, and Run, Skip and Always allow on Telegram). Always allow runs that one
  and lets every later item run it with no card, until you change what it
  runs or what sets it off, when it asks again; "make it ask first again" in
  chat, Ask first again on the setup page's Cues tab, or the Fermix app takes
  it back. There is no limit to set: the
  watcher's own daily cap counts its runs only if you gave it one. Fermix
  checks at setup that everything it needs is ready, gives it a tool for
  every step its instructions name, and says in one sentence what is missing
  and where to fix it. A tool this computer does not have (a coding
  agent not installed, a plugin not added) leaves the follow-up out, while a
  watcher with a task is still made, so you ask again once it is installed;
  one that is here but not ready (signed out, a plugin not connected, the
  channel it reports to not set up) is set up waiting, and starts by itself
  once the gap is fixed. The same goes for the folders your instructions
  name: a follow-up runs with nobody there to approve a folder, so one that
  names a folder Fermix can't open yet is set up waiting, says which folder
  and how to grant it (`/grant path` in chat), and starts once you do, while
  a protected folder such as `~/.ssh` is refused at setup, since no grant
  opens it. A run you confirmed that cannot start when its turn
  comes (it is still running, paused, or held) tells you why where it
  reports. Items
  older than 15 minutes set nothing off, it runs one at a time, and "stop the
  follow-up" or "run the follow-up now" works in chat. A
  bare /confirm or /deny answers the one thing waiting in that chat, and lists
  the choices when several wait; /always answers a follow-up's card the way
  its Always allow button does.
- **The agent signs in to websites with logins you save in the Mac app.**
  Save a site, a username and a password in Settings > Browser > Website
  logins in the Fermix app, and the agent can sign in there from the app's own
  browser: it asks Fermix to fill the sign-in form, and Fermix asks you first
  whenever a password is about to be typed, naming the site and the account,
  in the chat you asked from (a channel, the Mac app or your phone), and waits
  up to a minute; there is no Always allow, and a no, no answer or /stop
  types nothing. Sign-in works on https pages only. Filling only the username on a
  two-step sign-in page does not ask, so such a site takes one tap. A login
  fills its own site (`www.` aside) and, when a site signs in on a host of its
  own with no login saved for that host, its subdomains too: a login for
  walmart.com signs in on identity.walmart.com, and the question names both.
  Never a look-alike such as evilwalmart.com. The
  password stays in the Mac app and the page: it never reaches the engine,
  the model, a trace or a log. Only your own chat or the app can ask for a
  sign-in, never a delegated worker, a cue, a scheduled job, a shared channel
  or a voice call. The logins are kept in the Mac keychain, where only the
  released Fermix app can open them. Mac only, in the app's browser; the
  managed Chrome and Linux come later.
- **A link in the chat shows its site's icon.** A link preview now carries
  the site's icon beside the page's picture, read from the page's own head
  (its PNG icon nearest 64 px, else its Apple touch icon, else another icon
  that is not SVG, else `/favicon.ico`), at most 64 KiB and never SVG,
  fetched under the same guard as the page and once a site for a message.
  The phone's live preview also names the link as the message wrote it, so
  a link that redirects still pairs with its preview. A message's previews
  are now sent one by one as each resolves, so a slow site no longer costs
  the message the previews that already finished.
- **Watchers can check items by meaning, not only by their keywords.** A new
  **Screen** setting in Settings → Cues and the setup page's Cues tab picks
  how items are checked before the filter model reads them: **Keyword
  match**, as before, or **Decision model**. A **Decision model** setting
  under it picks which one: **Automatic**, your main provider's decision
  model when it has one, otherwise the first you set up of OpenRouter,
  Venice (both TypeSafe's Jev) and OpenAI (its Decisions API with
  gpt-6-luna), named by the one it resolves to; or one of those three that you
  choose. Each runs on that provider's key with nothing new to enter, and a
  provider whose key did not load is never offered or called. A decision
  model checks each item against the watcher's purpose and instructions, with
  its keywords and the examples you marked ("that one wasn't useful", "you
  should have sent me that") as hints, so a post worded differently or in
  another language is no longer missed and a correction reaches the check
  too, in about a third of a second per item, roughly ten times faster than a
  chat model. The filter model still makes every pass.
  Fermix writes a watcher's keywords the same way either way, and if the
  decision model's provider fails, none is set up any more, or the one you
  chose is not set up, the watcher waits and retries instead of falling back
  to keyword match or to another provider; when one is missing, its notice,
  its row in the Cues lists and the Screen setting say what to set up. A watcher's words to listen for are now called keywords
  everywhere Fermix names them.
- **Watch X accounts with the X sign-in you already have.** A new X accounts
  preset for feed sources takes up to 20 handles, typed with or without `@`,
  and brings each new post from those accounts in as a cue, replies and
  quotes included and reposts left out. It reads X's recent search with the
  X plugin's sign-in, so there is no token to paste, no webhook to register
  and no tunnel to keep up: connect X under Plugins, add a source and pick
  X accounts in Settings → Cues or the setup page's Cues tab, and
  ask for a watcher in chat. Watching starts when it first reads with your X
  sign-in, each post carries its whole text, its author and its link on
  x.com, and a source stopped for more than a week picks up from X's last
  seven days. Without the X sign-in
  the source says "Needs your X sign-in: connect X under Plugins.", tells
  you once, and starts by itself as soon as X is connected. X bills your X
  app for each post it returns; a check that finds nothing costs nothing.
- **Open loops follow what you're waiting on or going through, not only what
  you plan to do by a date.** With open loops on, when you mention an
  interview, a result you're expecting or a hard conversation, Fermix may ask
  afterwards how it went, without assuming the outcome or offering advice it
  wasn't asked for. Each loop has a reach: it comes up only in a conversation
  you start, or Fermix may also send one short check-in message; say "only
  bring that up if I mention it" or "message me about it" to change it. How
  you answered earlier follow-ups, in your own words and how soon, shapes the
  next ones, and "What are you keeping an eye on?" shows each loop with its
  follow-ups and your replies, which "drop that" deletes. When you're
  preparing a submission with no known closing date, Fermix may end its reply
  by asking once when it closes, and keeps it only once you give a date. A
  raise during a voice call is not counted as unanswered, since your spoken
  reply can't be recorded, and what Fermix said after reading someone else's
  content comes back marked as such. What it said in a reply that drew on your
  computer history is shown again only where your computer history may go.
- **Follow-ups read the moment before they ask.** When what you've said shows
  you're going through something hard, Fermix leaves anything unrelated that
  can wait, in a conversation and in a check-in message. A check-in now reads
  what you wrote in that chat over the last few days, your own words only, and
  can decide to wait until the next day instead of asking now or dropping the
  question; asking about the hard thing itself is never held back.
- **Slack works on a host with no public address.** Slack can now reach
  Fermix over Socket Mode instead of a webhook: Fermix opens the connection
  itself with an app-level token, so there is no public URL, tunnel or open
  port to set up, which is how Slack runs on a server. Choose Socket Mode in
  the Channels settings or the setup page's Slack card, save the bot token and
  the app-level token, and restart. `fermix health` and Doctor say whether it
  is connected, Fermix reconnects on its own when Slack refreshes or drops the
  connection, and an event it could not take in is left for Slack to send
  again. The webhook stays the default.
- **The browser fills a form and sends it in one step.** When the agent fills
  in a form, or signs you in with a login saved in the Mac app, it can send
  the form in the same step instead of a second one, and it sees the page the
  form leads to right away. Signing in still asks you first, exactly as
  before. If sending fails once the fields are filled, the agent is told they
  are filled, so it does not type them again.
- **The agent leaves a page open for you when it needs you to finish a
  step.** In the Mac app's browser, a tab used to close as soon as the
  agent's reply ended. When a task stops because it needs you (a code sent
  to your phone or email, a passkey, a payment to confirm, a delivery slot or
  another choice only you can make), the agent now leaves that tab open and
  in front, and when you answer in the same chat it carries on in that tab
  instead of starting over. The tab closes when you close it, when the app's
  browser closes, or after the browser's idle time. A finished task's tabs
  still close with the reply, a cancelled turn closes its tab at once, and
  nothing is kept open for a turn you are not there for, such as a
  scheduled job or a cue.
- **The Mac app's chat says what Fermix is doing while it works.** Each step
  of a long answer comes with a short line in plain words, such as "Searching
  the web", "Running a command" or "Using Notion", instead of the name of the
  tool behind it, and when you sign in with ChatGPT the model's own summary of
  each step of its thinking arrives as it finishes. The app shows them under
  its thinking line once it reads them; nothing of either is kept after the
  answer.
- **Files you attach in the Mac app's chat reach Fermix.** A picture, a
  recording or a document you attach in the chat is handed to Fermix on the
  same computer and read exactly as one sent from a phone, with the same size
  limit (20 MB unless you changed it). A file Fermix cannot take, because it
  is too large or changed before Fermix read it, is not sent, and the chat
  says why in a sentence. The app shows the files in your message, and so do
  your phones. The app also learns from Fermix which slash commands to offer.
  Attaching takes an app that speaks the new chat protocol.
- **A message Fermix sends on its own says where it came from.** In the Mac
  app's chat and on your phones, a message from a scheduled job carries the
  job's name, and one a watcher set off (its task's report, its follow-up's
  result, or a notice about it) carries the watcher's name, so the app can
  show it above the message and open that watcher from there. A picture or
  file the job sends carries it too. Replies to you, reminders and voice call
  rows carry none. Messages already in your chat from before say where they
  came from too: when Fermix starts, each one a job sent is given the job's
  name, and each one a watcher set off in about the last 30 days the
  watcher's name. A watcher's notice from before, and a message from a job or
  watcher you have since removed, stay as they were.
- **A reply says when it was written as soon as it arrives.** A reply that
  finishes while the Mac app or your phone is watching now carries the time
  Fermix stored it at, the same time the chat shows for it later, so the app
  can show it beside the reply at once instead of only after it reads the
  chat's history again. A reply in several parts carries each part's own
  time.

### Changed

- **A mandate's proposal is a short card too.** It names the tool and the
  watcher, quotes the item, says why it passed, and shows each argument on its
  own line, with every argument whole and the whole item behind Details, in
  place of the JSON block; Telegram answers it with Run and Skip.
- **Reminders read naturally.** A reminder now leads with the moment in plain
  words, then what it's about: "Tonight at 7:00 PM EDT, in 3 hours: Dinner with
  Sam." or "Sarah's birthday is this Monday, September 14." Every fact stays:
  the date with its weekday, the time and time zone, and how far away it is.
  The "Reminder:" label is gone, and reminders still arrive on time with no
  model involved.
- **One browser sign-in now serves all your conversations.** In the Chrome
  Fermix runs for the agent, every conversation you run on a Fermix (a chat
  on any channel, a scheduled job's runs, a cue run) shares one browser
  profile, so a site you sign in to once stays signed in for all of them and
  a scheduled job no longer starts signed out on every run. Each
  conversation still works in its own tab. The Mac app's browser pane keeps
  a profile per conversation, as a guest's conversation does, and signing in
  on one Fermix does not sign another in. Profiles were kept per conversation before and are not
  carried over, so sign in to each site once more.
- **On Linux the kernel now holds every command Fermix runs for you to the
  sandbox, as it does on a Mac.** The shell, git and operator commands run
  under Landlock (Linux 6.2 or later): outside `open` they write only the
  workspace, your grants and the temp folders, and in no mode can they write
  Fermix's home outside its workspace and skills, its systemd unit or the
  protected paths (nor empty one with a truncate), or read its secrets,
  tokens, the phone keys, or (outside `open`) your SSH and cloud credentials.
  A command running under it gets no answer from any Fermix socket, since
  Landlock cannot refuse a connection to a socket file: every Fermix socket on
  Linux closes, unanswered, a connection from a process running sandboxed
  (the kernel's no_new_privs flag, which the command and everything it starts
  keep), as a Mac already refused it, so a command cannot change a setting,
  add an MCP server that would run outside the sandbox, or speak as you on
  the voice socket. Your terminal and the Fermix app are answered as before;
  a Fermix client you run inside another sandbox, such as a Flatpak app, is
  refused too. From Linux 6.10 a command can use no device's
  ioctls but a terminal's (GPU compute such as CUDA does not run from a
  command), and from Linux 6.12 it cannot signal a process outside the command
  or connect to an abstract unix socket made outside it. Every command runs in
  a session of its own, so it cannot type into the terminal of a `fermix` you
  started by hand. A command in a turn that read outside content still waits
  for your confirmation there, since Landlock cannot stop a command reaching
  your account's service manager (`systemd-run --user`), which would start a
  program outside the sandbox. A Linux kernel without Landlock, or older
  than 6.2 (a stock Debian 12's 6.1 included; Debian 12 on a 6.2 or later
  kernel runs commands), runs no command and says why, `fermix doctor` gains
  an `os sandbox` row on both systems, and tool caches move into the
  workspace's `.cache` on Linux too.
- **Adding a cue source starts from what you want watched.** The add form
  now opens on a list: Website or blog, X accounts, GitHub and Your scripts,
  then Any feed address, Live stream and Any webhook, in one list.
  Each asks only for what it needs (a feed address, the X accounts, or
  nothing at all for GitHub and scripts) and keeps the rest under More
  options. The name is optional: left empty, Fermix names the source from
  what it reads, such as `ycombinator` for a Hacker News feed, `x-nasa` for
  X accounts or `github`, adding `-2` when that name is taken. Fermix also
  makes a GitHub source's secret and shows it once, as it does a script's
  token, so there is no secret to invent and paste in two places. The X
  accounts form says whether you are signed in to X, and the fields read in
  plain words: Feed address, Accounts, Check every, Daily limit,
  Verification and Secret.
- **The setup page's Cues tab shows what applies.** With nothing set up
  it shows one card with the three steps and Add a source. Watchers appear
  once there is a source or a watcher, and mandates once there is a watcher
  or a mandate. Run cues, Let watchers act, the door's port, the Screen and
  the filter model are one form, saved with Save cues or Save & next at the
  bottom of the tab, the Screen and the filter model together under How
  watchers judge items. A value it refuses is said under its field, and
  nothing in that save is written.
- **On Linux, when memory runs out, the kernel stops the browser Fermix
  started rather than Fermix.** Out of memory the kernel stops one process,
  and Fermix, which runs every channel, was the likeliest. Chrome and every
  process it starts now begin with the kernel's highest score, so the kernel
  stops one of them instead and Fermix keeps running; a browser task that
  finds Chrome gone starts it again.
- **The browser reads a page once it has stopped changing.** After a click,
  a submit or an Enter, and after opening a page, Chrome's page is now read
  once it has held still for a moment (the same address, title, number of
  elements and amount of text), not as soon as its address stops moving, so
  results still filling in after a click are no longer read half-built and
  need no second look. A snapshot taken while a page is still loading now
  waits for it, up to a second and a half, then reads what is there and says
  whether it had finished loading.
- **Long browser tasks stay quick.** In a long browser task, the agent's later
  steps stop re-reading its older reads of a page it has since read again, so
  each step is quicker and costs less. Each screen of a site that changes only
  the part of its address after `#`, such as a mail inbox and each message
  opened from it, counts as a page of its own, so reading several messages
  keeps every one, and the agent can still look up an older read it set aside.

- **Let mandates act is now Let watchers act.** The Cues switch that stops
  every mandate now stops every watcher follow-up too, at once and with no
  restart, even in a run already going, so Settings → Cues and the setup
  page's Cues tab call it Let watchers act.
- **A message that needs you to fix something names the setting, not a
  command.** When a sign-in stops working, a plugin is off or signed out,
  voice notes or images have nothing set up, or a plugin needs a newer
  Fermix, the message now says where to fix it in Fermix's settings
  (Providers, Plugins, Voice notes, Images or Personality) or to update
  Fermix, wherever you read it: in a chat, the Mac app or the setup page. It
  no longer gives a `fermix auth login`, `fermix plugins` or `fermix setup`
  command.
- **A skill runs with the tools you meant it to have.** A skill Fermix writes
  for you now runs with the tools of the chat or job that starts it, where it
  used to run with none. A skill that lists its tools under a key Fermix does
  not read (the Agent Skills `allowed-tools`, or Claude Code's `tools` or
  `allowedTools`) used to run with every tool; it now runs with none, and
  Fermix says so. A tool a skill names that Fermix does not have is left out,
  and running the skill, or setting a scheduled job to run it, names it, so
  you can fix the skill's `allowed_tools`.
- **A plugin can no longer be named `checklist`.** A plugin named
  `checklist`, or with a name starting `checklist_`, is refused when it is
  installed or loaded, with a sentence saying to rename it, because lists use
  those tool names. No plugin in Fermix's catalog is affected.

### Removed

- **The check-in message after a reminder.** A reminder is now always just the
  reminder: fixed text, sent on time, with nothing model-written after it.
  Asking later how something went is left to open loops, which remember your
  reply and count toward their one message a day.

### Fixed

- **Fermix sees the Linux desktop app installed as a package.** Fermix
  looked for the desktop app only where the earlier Flatpak put it, so on a
  computer with the app's .deb or .rpm package it took the app for missing.
  Where you have no chat with Fermix (Telegram, Signal or WhatsApp), a
  mandate in approve mode stayed inactive. Fermix now counts
  the app wherever its package or the Flatpak installs it, as it starts, so
  with no chat a mandate in approve mode is active and its proposal waits
  for you in the app's Chat. A watcher's follow-up card is not shown in the
  Linux app yet: with no chat it waits until it expires.
- **A Codex run's failure says what Codex said.** A Codex run that failed used
  to report only `reason: exit_1` and Codex's "Reading additional input from
  stdin..." line, because Codex gives its reason on an event Fermix did not
  read. The message now shows Codex's own words (such as "The 'daybreak blue'
  model is not supported when using Codex with a ChatGPT account.") and the
  resume command, as a failed Claude Code run's does.
- **A Codex model is checked before anything starts.** A model Codex does not
  list for your account, such as the name Codex shows ("Daybreak Blue") in
  place of its id, used to start a run that failed seconds later. It is now
  refused before launch, saying nothing was started and listing each model's
  id beside its name, so the agent launches again with the id, a follow-up's
  run included. Until Codex has listed your account's models once, a run
  that names a model is refused the same way, with a sentence telling the
  agent to launch again on Codex's default model.
- **Cancelling a long step answers once it has really stopped.** Cancel on a
  plugin install, a sign-in or a download now answers when
  the work has stopped (it is given five seconds to finish cleanly, then
  stopped), where it used to answer at once while the work could still run,
  so a step started right after a cancel never runs beside the one you
  cancelled. Until then the work still shows as running.
- **Apply & restart on the setup page restarts Fermix under the Mac app.**
  The button used to say there was nothing to restart unless Fermix ran as a
  `fermix service` install. It now restarts whenever something brings Fermix
  back: the Mac app, Fermix's own systemd service, or `fermix service`. Under
  `fermix run` in a terminal it says it cannot. On a Linux package install, a
  `fermix run` in a terminal could pass for Fermix's own service, and the
  button then stopped Fermix with nothing to start it again; only Fermix's
  own systemd unit counts now.
- **A marked example teaches the filter the item's own words.** An item
  with no title whose data has a `text` field, such as many webhook and
  stream items, was kept as the start of its raw JSON, so a marked example
  showed the filter mostly braces; it now keeps that text, up to 280
  characters. Cues already stored keep what they had.
- **A busy computer no longer quietly costs you a watcher's notices.** When
  the computer was so busy that Fermix's memory database fell behind, every
  request waiting on it gave up after a few seconds, yet each one still ran
  when its turn came: the backlog only grew, and work could be picked up
  after the part of Fermix that asked for it had moved on, so a follow-up card
  was never sent, a proposal expired without a word to you, or a reminder sat
  claimed with nothing sending it. Fermix now drops such a request instead of
  running it late when it only picks up new work (a due reminder or scheduled
  run, a card to offer, an expiry to announce) or does upkeep the next round
  repeats, so the database catches up as soon as the load eases and that work
  is picked up again on the next round. A record of something that already
  happened, such as a reminder sent or a run finished, is still saved however
  late, as before. The cue cleanup that runs every minute also stops at its
  first request that times out instead of queueing one for each of its steps.
  A request already running when its asker gives up still finishes, so a
  missed notice can still happen, but only in that brief window.
- **Fermix installed with Homebrew on a Mac runs with an app's priority.**
  `fermix service install` wrote its launch agent as a Standard job, which
  macOS still throttles, so a busy computer could slow every reply. It now
  writes an Interactive one, as the Mac app's own agent does, and `fermix
  setup` rewrites an agent installed before.
- **A long task on Claude no longer stops after Fermix shortens its
  context.** Claude Opus 5.5, Sonnet 5.5, Haiku 5.5 and Fable 5.1 tie their
  reasoning to the exact conversation that produced it, and Anthropic enforces
  that for accounts created from August 31, 2026. When a task grew past its
  context budget and Fermix condensed an earlier tool result, or dropped an old
  screenshot, the next request was refused with "Invalid `signature` in
  `thinking` block … bound to a different conversation", and the turn or
  scheduled job ended in an error. Fermix now leaves out the reasoning recorded
  after the point it changed, keeps the reasoning before it, and the task
  carries on.
- **The Mac app lists Anthropic's models when you pick it for the Cues
  filter.** Choosing Anthropic, OpenAI, SpaceXAI or Mistral as the filter
  model's provider in Settings → Cues opened an empty list that said "The
  requested management capability is unavailable": the app asks for a
  provider's current models, and Fermix answered that only for the providers
  that publish a list of their own. Those four now answer with the models
  Fermix ships for them, the same list their own settings offer, and typing in
  their Model field narrows it.
- **Searching memory for a hyphenated word works.** A memory or history search
  for a word like "follow-up" or "check-in" failed outright ("no such column:
  up"), because the search text was read as search syntax, where a hyphen
  means something else. Search text is now always plain words, so a hyphen,
  "OR", a colon or a stray quote is simply part of what is looked for.
- **The agent uses the browser for what the X plugin can't do.** A pay-per-use
  X app may no longer like, follow or quote, and the plugin has no tool to
  block, report, mute or read bookmarks, yet its instructions forbade the
  browser for anything on X, so the agent refused or told you to reconnect X.
  It now uses the X tools for what they cover and the browser, signed in to X,
  for the rest, and says why; a call X turns down for good (a feature the
  app's plan leaves out, credits used up) moves to the browser too. Fermix's
  own rule for connected plugins now says the same, though never past a Fermix
  confirmation or your no, and a plugin that is not connected is offered for
  connection, with the browser in its place only when you ask. The catalog
  offers X 1.0.2 with the new instructions: a new install gets it, an
  installed copy moves with `fermix plugins upgrade x`, and the Mac app has no
  plugin update yet.
- **A message is answered once even when its retry comes after a restart.**
  Fermix kept the ids of incoming Slack, WhatsApp and iMessage events in
  memory only, so a provider's retry that arrived after a restart could start
  a second reply. It now keeps each id for 24 hours in its memory database, so
  the retry is recognised as a duplicate after a restart. With memory turned off the ids are kept until the
  next restart, as before, and an event whose id Fermix cannot record is
  refused, so Slack or WhatsApp sends it again.
- **Telegram messages sent while Fermix is stopped are answered when it
  starts.** Each time Fermix started it skipped whatever Telegram was holding
  for the bot, so a message sent during a restart, an update or a crash was
  never answered. Fermix now answers everything
  Telegram still holds, which is up to 24 hours of messages, and each one
  once: it keeps the ids of the Telegram updates it took for 24 hours in its
  memory database, so the last messages before a stop, which Telegram sends
  again, are not answered twice after a restart. With memory turned off a restart can answer those last ones
  again. A message that waited is answered as if it had just been sent.
- **Fermix's Linux service no longer stays down after its fifth start.** The
  systemd service allowed five starts with no time window, so restarts added
  up over the life of the service until one more stop left Fermix down. It
  now allows five starts in any ten minutes: a daemon that keeps crashing
  still stops, and its journal says why, while restarts spread over time,
  such as applying a setting, never use the budget up.
- **Settings → Cues opens quickly again on a busy store.** To count the last
  day's deliveries for each watcher, Fermix read every delivery the watcher
  had ever had, which it keeps for 30 days. After a busy stream day that took
  half a second or more per list, several times each time the pane opened or
  the menu bar showed what was waiting. A new index finds just the day's
  deliveries, so that count takes under a millisecond however many are kept.
- **A full disk no longer stops Fermix.** When the disk filled, the first
  trace Fermix could not write crashed the process that writes traces, and
  the restarts that followed stopped the engine's core: messages went
  unanswered until Fermix was restarted with space freed. A trace entry that
  cannot be written is now dropped and the engine keeps running; the log says
  so once, and once more when space returns, with how many entries were
  dropped. Traces hold full request bodies and were never removed; Fermix now
  keeps 14 days of them and at most 1 GiB beyond the current day's, removing
  the oldest days first
  when it starts and every hour.
- **Submitting a form in Chrome sends that form.** When the field the agent
  submitted from sat outside any form, as on many single-page sign-ins and
  checkouts, Chrome sent the page's first form instead, often a search box or
  a newsletter sign-up. Nothing is sent now, and the agent is told to click the
  page's own submit button.

### Security

- **Fermix's Chrome keeps Chrome's own phishing protection.** The Chrome
  Fermix starts for the agent used to start with Chrome's phishing check,
  its Safe Browsing service and its component updates (which carry the list
  of revoked certificates) turned off. All three are on now, so a deceptive
  page the agent opens is flagged as it would be in your own Chrome.
- **A command Fermix started can no longer open the setup page.** A setup
  page session can make every decision the page offers, so asking Fermix for
  one is now the owner's decision, as pairing a phone or moving Fermix is: a
  command the agent ran is refused, with "Only the owner can open the setup
  page: use the Fermix app or your own terminal." The Mac app and `fermix
  setup` open it as before.
- **Commands the agent runs can no longer read the Mac app's browser
  data.** The cookies, storage and caches of the browser in the Fermix app
  (under `~/Library/WebKit`, `HTTPStorages`, `Caches` and `Cookies` for the
  app) are now refused to the agent's commands in every sandbox mode and to
  its file tools, as the managed Chrome's profile already was, so a site you
  are signed in to there cannot be read from disk.
- **Denying an approval drops it.** `/deny`, a Deny button or the app's card
  now also discards the approval Fermix was holding, where before it only
  cleared the chat's token and the held approval lived out its minute.
- **Pausing a watcher, or taking a source off it, no longer lets an item
  through.** A stream item whose filter call was still running when you paused
  a watcher, or took the stream off its sources, could still pass and wake the
  watcher's task, where a mandate in auto mode could act on it. It is no
  longer delivered, though the call still counts toward the watcher's filter
  budget. When you take a feed, webhook or local-push source off a watcher,
  what was waiting for its filter from that source, an item it was judging at
  that moment included, is now discarded even if the same change turns the
  filter off, and Fermix tells you how many; adding the source back does not
  bring it back. A paused watcher's waiting items still wait for the resume,
  and items a watcher passed before either change still go to its task.
- **A command Fermix started can no longer change cues through the general
  settings and secret writes.** Storing or clearing a cue source's key or
  secret, or changing the Cues settings (such as turning mandates back on
  after you stopped them), is refused unless it comes from you through the
  Fermix app or your own terminal, as every other cue change already was.
  Every other secret and setting is unchanged.
- **Refused cue actions no longer quote your data in traces.** When a cue
  task's call is refused, traces and Opik now say why without what the reason
  quotes: a pinned argument the call got wrong is named, not the value it must
  have; a mandate that fails its checks is "inactive", without the validator's
  path; and an approval that cannot be read is reported without the database
  error. The full reason still reaches the agent, the call's record and you.
- **Open loops stay in your private chats.** Loops are recorded, listed,
  settled and raised only in a direct message, the phone or Mac app, or a
  voice call. A group chat or a Slack channel mention never sees them, and a
  due loop waits for your next private message. Slack mentions now count as a
  shared channel unless Slack marks them a direct message.
- **A loop noted while reading someone else's content is marked, not
  trusted.** The loop is still kept. Its words come back framed as data that
  may not be yours: in the due note, the list, and the check-in, which asks
  whether you meant it instead of saying you said it. When a due note carries
  such a loop, that request counts as having read outside content, so commands
  wait for you as after a web page. Every due note quotes a loop's words as
  data, and loops kept before this change are not marked.
- **Only your own words settle a loop after outside content.** In a request
  that read something someone else wrote, a loop is closed, stopped, moved or
  dropped only with words you typed in that message; a forwarded message or an
  attachment never counts. In a voice call, once any task has read such
  content, the loop waits for you to settle it in your chat.
- **A voice call remembers what its tasks read.** On a GPT-Live or Grok call,
  once one task reads a web page, an attachment or a plugin result, every
  later task in that call counts as having read it: an access-sensitive
  command then waits for your spoken yes, and a command on Linux or a coding
  agent is refused, as in a call that read it itself. A call whose tasks read
  nothing is unchanged.

## [0.17.0] - 2026-10-26

### Added

- **GPT-6.1 Terra is in the model lists.** OpenAI's new balanced model sits
  between GPT-6.1 Sol and GPT-6 Luna for an OpenAI API key and on OpenRouter;
  no provider's default changes. A ChatGPT sign-in offers it whenever the
  account does, and Fermix now knows its context window there, so a
  conversation on it compacts where the rest of the GPT-6 generation does.

- **Cues and watchers: something that happens elsewhere can wake a task.** A
  source hands Fermix items: an RSS, Atom or JSON feed it polls, a WebSocket
  stream it keeps open, a webhook from a service such as GitHub, or a program
  on this machine posting to Fermix's local door. A watcher you make in chat
  judges each item against what you asked it to watch for, and an item that
  passes wakes the watcher's task, which reads it and reports to you. A task
  acts on the outside world only through a mandate you grant in settings, and
  in approve mode each action waits for your yes. Sources and mandates are
  set on browser setup's Cues tab or in the Mac app's Settings → Cues; the
  Linux app has no Cues pane. Cues are off until you turn on **Run cues** and
  restart, and they need memory on. A webhook from the internet needs a
  tunnel to the door: for Tailscale Funnel, the Cues tab shows the command for
  that one source. A feed connects only to the address Fermix checked. A
  watcher's task can't be bound to a skill that would leave it without its
  cue history.
- **Fermix can check in on something you said you would do by a date.** With
  open loops on, when you tell the assistant you mean to do or decide
  something by a date, it keeps that as an open loop without saying so. A
  question about a date, someone else's deadline, a hypothetical, an occasion
  that happens whether or not you act, a date from a fetched page, or anything
  said by a guest or in a group chat never becomes one. As the date nears, the
  assistant may raise it at a natural pause the next time you write in a
  private chat; otherwise a short check-in may send one message to your chat
  app, inside the hours you usually write and never more than one a day across
  all your loops. Each loop is raised at most three times. Say it's done, give
  a plan, say not yet, or ask it to stop; a loop left unanswered expires. A
  loop due within two days is raised only in a chat, from three hours after
  you mentioned it, and gets a reminder as well, and asking to be reminded
  still makes a reminder. "What are you keeping an eye on?" lists your loops.
  Turn it on with **Check in on things you plan to do by a date** on browser
  setup's Personalization tab, or `enabled = true` under
  `[fermix_core.open_loops]` in `~/.fermix/config.toml` (the Mac app has no
  switch for it), then restart. It needs a chat app to reply in: without
  `[fermix_core.jobs] default_delivery_target` or a Telegram, Signal, WhatsApp
  or iMessage owner id, nothing is recorded. Nothing runs on a timer looking
  for something to say: the only extra model run is a check-in for a loop that
  is due.
- **Reach from anywhere works out of the box.** The `fermix-iroh` helper it
  needs ships inside the Homebrew binaries, the Mac app's engine and the Linux
  packages, so the switch works with no download and no extra step. A source
  checkout installs it with `mix fermix.iroh_helper`, and `fermix doctor`
  fails a release that lacks it. Strangers cannot lock pairing over it,
  because failed attempts count per remote endpoint, and silence cannot hold
  it for long: when every connection place is taken, the one that has gone
  longest with no stream open makes way, and when every session place is
  taken, the oldest one that has not proved itself does. A phone that has
  proved its key, or whose pairing request waits for you, keeps its place. A
  stranger who opens about 200 new connections a second can still keep a
  phone out, or push out one still completing its pairing handshake.
- **The `fermix-iroh` helper's third-party notices ship with it.** The
  licences of what is compiled into the helper ask for their notices to
  travel with it. Every release carries them beside the helper, and the Linux
  packages also install them as
  `/usr/share/doc/fermix/fermix-iroh-THIRD-PARTY-NOTICES.txt` and name them
  in their copyright file.
- **Pair a phone from the browser setup.** The Channels tab has a Phone card,
  with the same steps as the Phone row in the Mac and Linux apps: it turns the
  phone channel on where it is off, shows a code to scan with the Fermix phone
  app (or the pairing link, behind "Can't scan the code?"), then the six
  digits to compare before you Approve or Deny. Change… lists your paired
  phones with Forget…, and holds Reach from anywhere and the advanced
  settings. A code still open when you close the tab is cancelled, so it does
  not wait out its two minutes.

### Changed

- **A CAPTCHA no longer stops a browser task by rule.** The browser guidance
  listed CAPTCHAs among the things that always end a task and report back; it
  now leaves a CAPTCHA to the assistant's judgment. Two-factor prompts,
  payment confirmations, missing credentials, URL-policy blocks and unsafe
  dialogs still stop it and report.

### Fixed

- **Running out of Anthropic credit no longer stops Fermix when a backup
  provider is set up.** Anthropic reports an empty credit balance as an HTTP
  400, which Fermix read as a plain request error, so every turn and
  scheduled job stopped at Anthropic while backups such as OpenAI Codex sat
  unused. It now counts as used-up quota: the next configured provider
  answers, and with none the reply says Anthropic's quota or credits are
  exhausted.
- **A bad phone push setting no longer stops Fermix starting.** With iPhone
  push turned on in `[fermix_channels.mobile.push]`, a key that is not a
  P-256 `.p8`, or a missing field, stopped the channels from starting, and
  with them Fermix. The phone channel now starts without push: chat, pairing
  and reach from anywhere work, the daemon log names the fault, and
  `fermix doctor` and the phone channel's status say APNs credentials are
  missing until it is fixed and Fermix restarts. A value of the wrong type,
  an unknown key, or an `environment` other than `development` or
  `production` is still refused when `config.toml` loads.
- **Pairing a phone no longer asks for a restart that cannot help.** Fermix
  starts its channels only once setup is finished, so a daemon that started
  before setup was done (a provider not signed in yet, for one) held the phone
  channel, and every restart before setup held it again while pairing kept
  saying to restart. Pairing now says "The phone channel starts once setup is
  finished.", `mobile.status` names the hold, and finishing setup afterwards
  asks for the one restart that starts the channels it held.
- **Every date and time Fermix shows its model is in your time zone.** The
  current date in front of every conversation was the UTC date while
  reminders and computer history were stated in your zone, so in the evening
  hours when the two dates differ, something you said minutes earlier could
  be called yesterday. The date (with your zone and its UTC offset), the times
  in tool results, check-ins, reminder follow-ups, scheduled runs and
  voice-call notes now all use the time zone set in Personality
  (Personalization in browser setup); with none set they are UTC and the
  assistant is told so. A new scheduled job runs on your time zone unless you
  name another, and `date` in a shell command reports it.
- **Web fetches and link previews follow `proxy_bypass`, and reach sites that
  have only an IPv6 address.** Each request still goes to the address the
  network guard checked, but now carries the host's name, so a
  `proxy_bypass` entry naming the host applies, and an IPv6 address is written
  correctly. Behind a proxy, a site reachable only over IPv6 gets a clear
  refusal instead of the proxy's.
- **A multi-line secret stored in the macOS keychain is read back exactly.** A
  secret holding a newline, a tab or any character outside plain ASCII (a
  pretty-printed JSON key, a PEM private key) came back from the login
  Keychain as a string of hex digits, and Fermix used that string as the
  secret, so a key it has to parse could stop it starting. Every secret is now
  read back byte for byte, and a keychain answer Fermix cannot read is refused
  with that reason rather than used. A secret too large to read whole, from
  the keychain or a Linux keyring, is refused too, and no part of it reaches
  the log.
- **A value stored for sandboxed commands that holds a character outside
  printable ASCII is refused with the reason.** On a Mac, storing a value in
  Settings > Sandbox (or with `fermix settings secret set env:NAME`) that held
  a tab, an accented letter or any other such character failed as if the
  secret store were unavailable, because the keychain read it back as hex,
  and a new value for a name already stored was kept behind that error, so
  commands got the hex. Now that secrets read back exactly, the keychain
  lookup commands use would still hand them that hex, so such a value is
  refused when you store it, with a sentence saying why. The rule holds on
  every platform, so Linux refuses these values too.
- **Importing a Claude Code login on a Mac reads it exactly.** Fermix read
  Claude Code's keychain item in a form that turns a line break or any
  character outside plain ASCII into hex, so such a login was refused as
  unreadable. The item is now read byte for byte, the way Fermix reads its own
  secrets, and a keychain read that fails, such as one you deny, is reported
  instead of being answered from `~/.claude/.credentials.json`: the Mac app,
  browser setup and `fermix auth login` each say why, in the same words.
  Browser setup also stopped reading the login, and raising the keychain's
  prompt, every time it loaded while Anthropic was your provider; it now only
  checks that one exists, and reads it when you choose to import it, without
  reloading the page while the prompt waits for you.
- **A secret in a Linux keyring that ends with a line break is read back with
  it.** Fermix dropped every line break at the end of what the keyring handed
  back, so a value ending in one lost it, and a value of line breaks alone
  read as missing. The keyring adds nothing after a secret when Fermix reads
  it, so the value now comes back exactly as it was stored: one stored with a
  trailing line break now reaches the provider with it, and one stored by hand
  with `echo … | secret-tool store` keeps the line break `echo` added. To fix
  such a key, store it again through Fermix: with `fermix setup`, or in the
  app's Settings.
- **Computer History starts with a Fermix home whose path has letters beyond
  Latin-1.** The lock that keeps a Mac to one capturer wrote the holder's
  `FERMIX_HOME` as Latin-1, so a home path with, say, Japanese or Cyrillic
  letters kept Computer History from starting, and an accented one was
  recorded garbled where status names the holder. It is written as UTF-8 now.
- **A call Fermix holds for your confirmation shows as held in Opik, not as
  succeeded.** A tool call the access gate parked or refused, or a cue
  mandate held, exported to Opik as a successful span. It is now an errored
  span with a fixed code and summary that say it was held or refused, never
  the call's arguments, and a replayed trace file shows it the same way.

### Security

- **On Linux, a command waits for you once a request has read something
  someone else wrote.** Linux has no kernel sandbox for commands yet, so after
  a request reads a web page, an attachment, a forwarded message, or a plugin
  or MCP result, `shell`, `git_write` and your declared commands ask you once
  in your chat, showing the exact command and, when the call names one, its
  folder; a command too long to show in full is refused. Files on disk, a
  command's own output and what an earlier request read do not count. A
  scheduled job that has read such content runs one only if its allowed tools
  name it, a job that could run one cannot be set up from such a request, and
  on a voice call these commands are refused rather than asked aloud. The
  `codex` and `claude_code` command presets, which run outside the sandbox
  everywhere, ask the same way on a Mac.
- **Attachments and Computer History count as content someone else wrote.** A
  file, picture, PDF or video sent with a request, the Recent Activity note,
  and what Computer History recalls now make an access-sensitive command such
  as a Tesla unlock ask first in that request. Your own voice notes on
  Telegram and WhatsApp, and those the phone app marks as recorded in the app,
  do not; forwarded ones do.
- **A limited run can no longer hand out more than it has.** A scheduled job
  or skill run narrowed to some tools, some capability classes or a lower
  trust can only create jobs, change jobs and start skill or sub-agent
  workers within that; a job it creates with no tool list keeps the run's
  own. Your own chat, voice and editor turns are not limited this way. It can
  still run or resume an existing job with `run_job_now` or `resume_job`,
  with that job's own tools.
- **A job bound to a plugin skill runs at guest trust,** as running that
  skill directly always did, with the same capability classes; it no longer
  sees owner-only tools such as file reads.
- **Starting a coding agent waits for you once a request has read something
  someone else wrote, on every platform.** `codex_run` and `claude_code_run`
  launch a coding agent with your account's access, outside Fermix's
  sandbox, so after a web page, attachment, plugin or MCP result they ask you
  once, showing the task, every other argument and the folder; a voice call,
  a delegated worker or an unattended run is refused, and a scheduled job
  runs one only if it names it. A call that names a file of extra
  instructions, or is too long to show in full, is refused. A finished run's
  follow-up may still start the next run of its chain on its own, with the
  same coding agent in the same folder, once per finished run and up to three
  runs deep, as long as it has read nothing else. A request re-run after your
  `/confirm` keeps what it had read, and a skill's worker is no longer treated
  as your own turn.
- **A forwarded message counts as someone else's words.** Text, voice notes
  and video notes forwarded on Telegram or WhatsApp are marked forwarded, so
  in the request that carries one, an access-sensitive command or, on Linux,
  a command waits for you; the model reads them as forwarded, they never run
  as a slash command, and the memory review does not learn from them.

## [0.16.0] - 2026-10-21

### Added

- **Fermix knows which Fermix it is, and the machine it runs on.** Every
  conversation with you, voice calls included, is now told whether this is
  the Mac app, a standalone install on a Mac, the Linux package (and whether the
  Fermix desktop app was installed when it started), a standalone Linux
  binary or a development run, and which version of macOS or which Linux
  distribution it runs on, on which processor. So "how do I…" is answered for
  the install you have, without asking which one: a Mac app owner gets the
  app's own settings, a Linux desktop app owner that app's pages and panes,
  and a package or standalone install the `fermix` command and browser setup.
  Fermix reads no machine name, account name, serial number or address for
  it, and a guest you let talk to Fermix is told none of it. A desktop app
  installed after Fermix started is known at its next restart.
- **A reminder or a timer can ring on this computer (engine side).** Ask for
  it on this Mac or here, or set a timer from the Mac chat, a terminal, an
  editor or a voice call, and it rings on the computer Fermix runs on instead
  of in a chat: on a Mac as a notification from the Fermix app, with sound,
  opening the app in the background when it is not running; on Linux as a
  desktop notification while a desktop session is running. A reminder you ask
  for from your phone or a chat app still goes where your reminders go unless
  you name this computer, and when Fermix has no chat to reach you on, it
  rings here. On a Mac it needs the Fermix app's Notifications permission,
  which Fermix asks for only when you ask from the Mac itself; asked from
  anywhere else before you have granted it, it says where to grant it and
  stores nothing. A ring that fails is tried again on this computer like any
  reminder and never moves to a chat. A headless Linux host, a system-wide
  Linux service and a standalone Fermix on a Mac cannot ring, and say why
  when asked, a standalone Mac naming `fermix migrate-to-app` as the move to
  the app. No released Fermix.app rings yet: the app half ships in the next
  app release.
- **Timers, in minutes and hours.** "Remind me in 20 minutes" and "set a two
  hour timer" are reminders at that exact moment in your time zone, up to a
  day ahead in minutes and a week ahead in hours, and Fermix confirms the
  clock time it will ring. Two timers with the same name minutes apart are
  both kept.
- **Snooze 10 minutes, from the Mac notification itself.** A reminder that
  rings on your Mac carries a Snooze 10 minutes button, which moves that
  reminder ten minutes on with nothing to type and no reply from Fermix. It
  arrives with the same Fermix app release. A Linux desktop notification has
  no button; say "snooze that" instead.
- **"Snooze that" and "cancel that" after it rang on this computer.** Right
  after a reminder rings on this computer, "snooze that" or "cancel that" in
  the Mac chat, a terminal, an editor, the Linux app's chat or a voice call
  finds it with no id, as it already does in the chat a reminder arrived in.
  From your phone or a chat app it never reaches one that rang here.
- **MCP servers you add yourself, managed over the management socket (engine
  side).** The daemon now owns the MCP servers you add, so the Mac app can
  offer them with no terminal and no hand edit: add one by its URL, with a key
  sent as a header where it needs one, or by the command that starts it on
  this Mac, then list, change, turn off or remove it, all applied at once with
  no restart. Keys and other values go to the Keychain under the server's own
  name, never into the settings file, and a server starts once the last value
  it needs is stored. A server you add that asks you to sign in signs in
  through your browser, from the app or over the management socket: Fermix
  finds how the server signs people in, registers itself with it where the
  server asks, and keeps the sign-in, renewing it, until you sign out or
  remove the server. A client ID and secret you give a server stay with the
  sign-in service you first used them with: if the server later names
  another, Fermix sends that service nothing and says so, until you enter the
  client ID it issued or remove the server and add it again. Instead of
  typing, paste what a README or another app
  gives: a URL, a command line, the `mcpServers` or `servers` block Claude
  Desktop, Claude Code, Cursor, Windsurf or VS Code use, a `claude mcp add`
  line or a Codex `[mcp_servers]` block. Fermix fills in the form, names the
  server, and keeps a key the paste carried in memory for the add, so it never
  travels back to the app; a paste of several servers fills one form each.
  Each tool can be switched off for the agent while its server keeps running,
  and a check connects a server and counts its tools. Every server says where
  its code runs and what leaves this Mac, its state in a sentence ("Waiting
  for GITHUB_TOKEN.", "Connected. 23 tools."), and what a local one last said
  when it stopped. A local server runs with your login shell's PATH and only
  the environment it declares; a remote one may be on this Mac or your
  network, never a cloud metadata address, and no redirect is followed.
  The servers Claude Desktop, Claude Code, Cursor, VS Code, Windsurf and Codex
  already have on this Mac can be imported in one step, each named as a paste
  would name it, with the keys their settings hold copied into the Keychain
  and a placeholder left for you to fill in; Fermix reads those apps' settings
  only when you ask, and never writes to them. No released Fermix.app has the
  Integrations tab for them yet.

- **Grok Voice as a voice model, beside GPT-Live (opt-in, engine side).**
  Settings > Voice now offers `grok-voice-3.0`, SpaceXAI's voice model. Like
  GPT-Live it listens and speaks while your Fermix agent does the work, with
  the same tools, permissions, chat and private calls, results shown in the
  chat and tasks that finish into the chat after a call ends. Grok hands each
  task over through one function and keeps talking with you while it runs; a
  correction replaces the running task and a spoken "stop that" cancels it.
  It needs a SpaceXAI API key (a SpaceXAI sign-in covers chat only), which
  Settings > Voice asks for when Grok is picked (`fermix setup` and its
  `--realtime-api-key` store it as SpaceXAI's key when Grok is the model);
  picking it also sets its own voice (Eve by default) and turns screen sharing
  off, which Grok does not have, and picking an OpenAI model again turns
  screen sharing back on. Grok bills by connected time plus each line of chat context Fermix
  sends it, so a call's cost is Fermix's own estimate, marked incomplete, and
  a call lasts at most two hours. Computer history reaches Grok only when
  SpaceXAI is granted it; granting OpenAI says nothing about SpaceXAI. Calls
  need a Fermix app that speaks the newer voice wire; an older app is told to
  update before anything is billed, and keeps its OpenAI calls as before.

- **Place search works in the Mac app with no key, through Apple Maps.** In
  the Fermix Mac app, `place_search` now searches Apple Maps through a small
  helper the app's engine carries, so "quiet coffee shops in SoHo" finds real
  places without a Brave Search API key or a metered plan. Each place comes
  back with its address, phone, kind, coordinates, its own site and Apple's
  page for it, which the Mac chat's cards open in Maps; Apple Maps has no
  ratings, prices or hours to give. The Homebrew and Linux builds keep Brave.
  A new Place search choice in the Search settings
  (`[fermix_core.tools.place_search] backend`, `apple_maps` or `brave`) picks
  one on purpose where the build carries both, the Homebrew and Linux builds
  offer Brave alone, and the Brave key row shows whenever web or place search
  uses Brave. Doctor's place search row says which backend is in force, why,
  and whether it is ready. Nothing falls back from one backend to the other,
  and the helper never asks for or reads this Mac's location.

- **Links in a Mac reply get previews, phone or no phone.** Once a reply in
  the Mac app is written, Fermix reads up to four of the pages it links, from
  this Mac, through the same guarded fetch a phone's replies already used
  (every address and redirect checked, a size cap and a deadline), and keeps
  each page's title, site and picture on the reply, so the chat's link cards
  show them. The pages a reply's place cards already stand for are never
  fetched, and your own messages typed on the Mac are not either. The media
  store and the previews now run whether or not a phone is paired, so the
  Mac's uploads and previews no longer need the phone channel on. A stored
  preview keeps the link as the reply wrote it (`link` in both companion
  wires), which a client pairs its card with, and the previewer reads a
  bolded markdown link whole.

- **Doctor says when your provider is down.** A new `provider health` row
  judges the primary provider from the calls Fermix already made in the last
  24 hours, so it sends nothing and runs in every Doctor run, the app's
  included. When every recent call failed it fails and says how many, over
  what time and what the latest got, such as "OpenAI Codex: all 6 calls in the
  last 41 minutes failed; the latest got HTTP 520 from Cloudflare in front of
  the provider, with an HTML error page instead of an API answer". When only
  the latest failed it warns, since one failure can be a blip. A refusal of
  one request, such as a conversation too long for the model, does not count
  against the provider.
- **The phone channel can reach Fermix from any network (groundwork).** A
  new "Reach from anywhere" switch in the phone channel's settings, on by
  default and applied at once, lets a paired phone reach this Fermix through
  Fermix's own relays, with no Tailscale and no account; the phone's session
  stays end-to-end encrypted, so a relay sees addresses and timing, never
  messages. It needs the `fermix-iroh` helper, which no build carries yet:
  until one does, the phone channel status and `fermix doctor` say the helper
  is missing, and phones connect over the local network or Tailscale exactly
  as before. Relay contact starts only once a phone is paired. The listen
  address and the local-network announcement do not limit it: an install
  that listens only on its Tailscale address to keep phones on Tailscale is
  reachable through the relays too once the helper ships, unless "Reach from
  anywhere" is turned off. The phone settings now keep the port, the listen
  address and the announcement under Advanced, through a new `advanced` flag
  on every settings row.
- **The Mac chat can show a phone's media (groundwork).** The chat socket
  now hands the Mac app a read-only copy of a voice note, picture or link
  preview image a row names, kept under `companion/media/` in Fermix's home
  within 512 MiB and cleared at every start, and says when a row changes
  after it is written, such as a voice note's transcript or a stored link
  preview, so the app reads it again. No released Fermix.app has the chat
  window yet.

- **`fermix setup` can point OpenAI, Anthropic or SpaceXAI at a relay.**
  `--openai-base-url URL`, `--anthropic-base-url URL` and `--xai-base-url URL`
  write that provider's `base_url` (a root such as `http://127.0.0.1:18080/v1`)
  into `config.toml`, so a host whose provider traffic must go through a local
  reverse proxy, such as a cloud sandbox, no longer needs a hand edit. Each
  flag writes its own provider's block whichever provider `--provider` names,
  a later `fermix setup` without the flag keeps it, and the wizard never asks
  for one. A value that is not an absolute `http://` or `https://` URL with a
  host fails setup and writes nothing. An `openai` block now accepts
  `base_url`, which it used to refuse at load; OpenAI pointed anywhere but
  `https://api.openai.com` uses Chat Completions rather than Responses. Doctor's
  OpenAI and Anthropic probes now add `/responses` and `/messages` to a
  configured `base_url` as the turns do, instead of posting to the bare root.

### Changed

- **On a Mac, the sandbox mode now holds for commands, not just the file
  tools.** Every shell command, operator command and git run the agent starts,
  and every program it starts in turn, runs inside a macOS sandbox built from
  the mode. A command can write only in the mode's folders, your grants and the
  temp folders; in `open` it can write anywhere except the protected paths. In
  every mode a command can no longer write Fermix's own files (its workspace and
  skills folders aside), rename its home, change its installed engine or your
  launch agents, read its stored keys, logs or browser profiles, talk to the
  running service, run its plugin binaries, or mount a disk image over any of
  them. In `strict` and `standard` a command can't read your own SSH keys,
  cloud logins or tokens either (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`,
  `~/.docker`, `~/.npmrc`, `~/.netrc`, `~/.git-credentials`,
  `~/.config/git/credentials`, gcloud's credentials), so `git push` over SSH,
  signed commits, `aws` and `kubectl` from a command need `open`, and `npm`
  runs without your `~/.npmrc` (its registry, proxy and tokens). In every mode
  no command can write those files, so `npm login`, `gcloud auth login` and
  saving a git password are yours to run, and `gcloud` from a command fails
  once it needs to save a refreshed token. The file tools now refuse the new
  files in every mode, as they already did `~/.ssh`. So a command the agent
  was talked into can't change Fermix's settings or take its credentials;
  before, a command started in an allowed folder could write anything your
  account could. Tool caches (`npm`, `pip`, `uv`, `go`,
  `yarn`, Playwright) now live in the workspace's `.cache`. If something you
  ask for now fails with `Operation not permitted`, grant the folder or switch
  to `open`: `brew install`, `cargo` and other tools that write outside your
  folders need one of the two. The `codex` and `claude_code` command presets
  and coding runs are not held yet, and Linux keeps the old behaviour until its
  own sandbox lands. There is no setting: the mode is the setting.
- **`fermix sandbox explain` shows what a command cannot read.** Beside the
  roots and protected paths it now lists every path no command may read in the
  current mode (an entry ending in `*` covers every file whose name begins
  with it), and says whether this system's kernel holds commands at all.
- **A refusal outside the roots sends the agent to you.** When a file tool,
  `shell`, `git_write` or an operator command is refused a folder, the agent
  is told to ask you through `request_directory_access`, and that only you
  grant a folder (`/grant path` in chat, `fermix grant path` in your terminal).
  It was told to run `fermix grant` itself: a grant is not the agent's to
  give, and on a Mac a command cannot write one.

### Removed

- **Inbound MCP, which was never started.** Fermix connects to MCP servers
  but does not act as one, and the unused server code is gone. An
  `[mcp.inbound]` section in an existing config is accepted, ignored with a
  warning, and dropped by the next settings save.

### Fixed

- **Pictures and files reach the Mac chat, from a voice call too.** A picture
  Fermix makes or a file it sends in the Mac app's chat used to fail with
  "unsupported media", and a GPT-Live or Grok call could not make one at all:
  asked for a picture, the agent drew around the missing tool and you got
  text. Now a file or image Fermix sends in the chat appears there, drawn as
  the phone's pictures are, and reaches your phone too. Ask for one on a call,
  private or in the chat, and it is made or sent and lands in the chat, while
  the voice tells you it is there.
- **What Fermix says about itself is current again.** It no longer tells a
  Mac app owner that the app has no chat window, and it names iMessage among
  the places a reminder can go, and among the inboxes it picks from when no
  reminder target is set.
- **A plugin's broken runtime is no longer reported as missing.** A local
  plugin's host runtime check failed the same way whether `node` was absent,
  too old, or present and crashing, and the Integrations row said "the runtime
  it needs is not on this Mac" for all three, sending the owner to install a
  node they already had (a Homebrew node whose library was upgraded under it
  crashes this way). The row now names the runtime it found when that one is
  too old or fails its version check, by its path, and an install from the Mac
  app refused for either reason says the same. A plugin whose own manifest
  names a minimum version that is not a version is now refused when it is
  installed.
- **A retired plugin left installed can no longer stop Fermix from starting.**
  A plugin this build no longer offers was dropped from the config, but its
  installed copy was still loaded, and a hosted one's signature re-checked, on
  every plugin listing; when that check failed, the plugin list failed with
  it, and so did startup. An installed retired plugin is now left unread; its
  files stay where they are.
- **The catalog offers Obsidian 1.0.4, which accepts a vault path written
  from your home folder.** A path such as `~/Documents/Vault` reached the
  plugin as typed, nothing expanded the `~`, and the plugin stopped at start
  with "OBSIDIAN_VAULT_PATH does not exist". A new install gets 1.0.4; an
  installed copy moves with `fermix plugins upgrade obsidian`, and the Mac app
  has no plugin update yet, so there an absolute vault path is the fix.
- **Changing a setting no longer deletes the MCP servers you added by hand.**
  Every settings save, from the Mac app, `fermix setup`, a plugin's settings or
  the agent's model routing tool, rewrote `config.toml` without its
  `[mcp.servers.*]` blocks, so a server added there was gone the next time any
  setting changed. A save now writes those blocks back with every key and
  value they held, the servers in name order and each one's tool settings
  after it.
- **Audio and video sent under an alias type keep a name their readers know.**
  An attachment's copy was named after its mime type's subtype, so an M4A or
  WAV sent as `audio/x-m4a` or `audio/x-wav` became `.x_m4a` or `.x_wav`, a
  QuickTime video `.quicktime` and an MP3 `.mpeg`, names transcription and the
  Mac's players do not read. They are now `.m4a`, `.wav`, `.mov` and `.mp3`,
  as are Word, Excel, PowerPoint, plain text and SVG files by their own
  extensions.
- **Fermix connects to a provider over IPv6 first.** Outbound connections now
  try IPv6 first and fall back to IPv4 when the IPv6 connection cannot be
  made, the order curl and browsers use; Fermix used to dial IPv4 only. Since
  14 October 2026 OpenAI has answered Sign in with ChatGPT requests with HTTP
  520 over IPv4 on some networks while the same requests work over IPv6
  (#139), which left OpenAI Codex with no model list and every message
  failing; where IPv6 works they go through again. Where OpenAI answers 520
  over IPv6 too, they still fail: an HTTP error is never retried over IPv4. A
  machine without IPv6 connects as before. On a network that silently drops
  IPv6, a new connection waits out its connect timeout before it tries IPv4.
  Connections through a configured proxy are unchanged.
- **"What changed" matches what was said before.** Asked to redo an answer
  against an earlier one, the assistant could report a move that never
  happened, such as calling an item "no longer the top priority" when its own
  first answer had ranked it second, though that answer was in front of it.
  Its operating rules now say to read the earlier state off the conversation,
  its own replies included, and to check every earlier position, time or
  status and every move it describes against it. New installs and untouched
  FERMIX.md files get the new text; an edited file keeps the operator's copy.
- **A provider's HTML error page is no longer the error.** When something in
  front of a provider, such as Cloudflare, answered with an HTML error page,
  the whole page became the error: the daemon log line and the trace carried
  kilobytes of markup and no status. The error is now one line naming the
  status, and Cloudflare when the page names it. `fermix doctor --full`'s auth
  probe says the same line instead of "(transient?)", and the new provider
  health row judges whether it keeps happening.
- **A place search Brave refuses says why.** A refused Brave place search said
  only "HTTP 400", so a key whose Brave plan does not include Place Search
  looked like a broken request. The error now carries Brave's own code and
  sentence, such as `OPTION_NOT_IN_PLAN`, and the names of the fields it
  rejected, and a wrong key reads as an authentication failure instead of a
  provider error.
- **Signing in with ChatGPT says when the model was not checked.** When the
  account's model list could not be read during sign-in, the app reported a
  plain success and the default model was left unchecked. The sign-in still
  completes, and its result now says the model was not checked and why
  (`model_warning`), as `fermix auth login` already did.
- **A secret can be typed without echo on a real terminal again.** The Linux
  packages and the Homebrew binary run an Erlang runtime built without
  terminal-capability support, so `fermix settings secret set` and
  `fermix plugins auth set` refused masked entry on every terminal while
  `--stdin` refused the same terminal too, leaving no way to type a key. Both
  now ask one fact, whether stdin is a terminal, and hide the typed value by
  turning the terminal's own echo off for the read and restoring it after.
  The terminal wizard (`fermix setup`) hides its secret questions the same
  way; it used to show every key and token as it was typed or pasted. A
  hidden prompt now ends by showing how many characters arrived, never what
  they were, so a paste that missed is plain to see.
- **A key the daemon's environment overrides says so.** For the provider API
  keys, the WhatsApp, Discord and Slack channel secrets and the APNs key, a
  variable of the key's own name in the daemon's environment (such as
  `ANTHROPIC_API_KEY`) is used instead of the stored value at every start.
  `fermix settings secret set` and `secret clear` now say which variable is in
  use, and an API-key authentication failure names that variable instead of
  pointing at `fermix setup`. Exported empty, `OPENAI_API_KEY`,
  `WHATSAPP_ACCESS_TOKEN`, `WHATSAPP_VERIFY_TOKEN`, `WHATSAPP_APP_SECRET`,
  `DISCORD_BOT_TOKEN`, `SLACK_BOT_TOKEN` and `SLACK_SIGNING_SECRET` now keep
  the stored value instead of blanking it, as every other key's variable
  already did.
- **Restart hints name a restart that works for how the daemon runs.** After a
  settings change, a sign-in or a failed sign-out, Fermix said
  `fermix restart`, which refuses a daemon no background service runs. The
  hint now names `fermix restart` for an installed service, the Fermix app for
  a home the app manages, and stopping `fermix run` and running it again
  otherwise.
- **A save refused for an outside edit changes nothing.** When `config.toml`
  had been edited outside Fermix, `fermix settings secret set` said "nothing
  was saved" but had already replaced the stored secret, and a refused
  `secret clear`, plugin key removal or Anthropic or SpaceXAI sign-out had
  already deleted the stored credential. The settings file is now checked,
  fresh, before anything is written.

## [0.15.0] - 2026-10-13

### Added

- **Pair the Android app and chat with it.** The phone channel now speaks
  the Android app's protocol. The app scans the pairing code, you compare
  the six-digit code it shows and approve, and the chat works turn after
  turn: replies stream in, every turn ends so your next message goes out,
  older history loads as you scroll back, and a phone that reconnects
  learns how the messages it sent while away ended. Jobs and reminders reach
  the phone as messages of their own. The pairing code also names the Fermix
  profile, so the app can tell two Fermix homes on one computer apart. The
  phone must prove its secure hardware before you are asked (see Security).
- **Claude Haiku 5.5 is in the Anthropic model list** (`claude-haiku-5-5`),
  the fastest and cheapest Claude. Above 100,000 prompt tokens Anthropic
  bills it at five times the price, so a conversation on it compacts at
  100,000 tokens. Claude Haiku 4.5 stays in the list.
- **Every attachment you send reaches the model.** Pictures and voice notes
  used to be the only attachments the model saw: a GIF, a video, a PDF or a
  text file sent in a chat was left out. Now, on every channel and with
  `fermix ask --attach`:
  - A GIF or a video reaches the model as up to four frames spread over it
    when `ffmpeg` is installed on the computer running Fermix. Fermix looks
    for it on every message, so installing it works on the next one, and
    installs nothing itself. Without `ffmpeg` the model gets one still: a
    GIF's own first frame, or the preview the sender's app made (Telegram's
    thumbnail, Slack's video thumbnail, the phone's poster). With neither,
    the reply says `ffmpeg` is not installed and how to install it.
  - A video's sound is transcribed beside its pictures. A clip with no sound
    costs no transcription.
  - A PDF goes to the model as a document on Anthropic, OpenAI, OpenAI
    Codex, OpenRouter and Venice, and a text file is read into the message,
    up to 32 KB for all of one message's files.
  - A model that cannot take a picture or a PDF passes the turn to the next
    one in your fallback chain that can. When none can, the reply says so.
  - Anything Fermix cannot read (another file type, a HEIC or TIFF picture,
    a file over 20 MB, a failed download) is named with its reason, never
    dropped. A message with no text and nothing readable gets a reply naming
    what could not be read, and no turn runs.
- **Your attachments are kept for later messages.** On your own turns,
  every attachment you send, with the frames or still the model saw, is
  saved in the workspace under `media/inbound/<date>/` and named in the
  conversation, so a later message can come back to it. Fermix keeps them
  for 14 days and 1 GB at most, removing the oldest first. A guest's
  attachments are not saved, and the conversation's history keeps the list
  of attachments, never their contents.

### Changed

- **The phone channel is on by default.** A new install pairs a phone
  without any configuration. Its phone listener waits until you first start
  pairing a phone, which creates this computer's phone identity; from then
  on it starts with Fermix and lets in only phones you paired. Fermix does
  not announce itself on the local network: the phone finds it through the
  pairing code. Turn the announcement on with Announce on the local network
  in the Phone settings, or `advertise_mdns = true` in
  `[fermix_channels.mobile]`, and restart. An install that saved its
  settings before this release already has `enabled = false` in
  `[fermix_channels.mobile]` and stays off until you turn on Phone companion
  in the Phone settings, or set `enabled = true`, and restart. Set
  `enabled = false` to keep the listener off. Doctor shows the channel with
  no phone paired as passing ("on, no phone paired yet") instead of a
  warning.
- **Claude conversations compact at 200,000 tokens instead of 850,000.**
  Claude models take a million tokens at the standard price, but every call
  costs what it carries, and a chat message that arrives after the prompt
  cache expired pays to resend the whole conversation. Every Claude model
  with a million-token window but Haiku 5.5 (100,000, above), direct or
  through OpenRouter, now compacts when a conversation reaches 200,000
  tokens, whatever the compaction threshold says (a threshold low enough to
  come first still does), and a long task digests older tool results at the
  same line. A request over it is still sent, so no task is refused that
  the model could read. Doctor shows the line as "compact at 200000
  tokens". Claude Haiku 4.5, whose window is 200,000, still compacts at the
  threshold.
- **GPT-6 conversations on OpenAI Codex compact at 500,000 tokens instead
  of 272,000.** A ChatGPT plan has usage limits, not the OpenAI API's double
  price above 272,000 input tokens, so GPT-6 Astra, GPT-6.1 Sol and GPT-6
  Luna on OpenAI Codex now run within their 1,050,000-token window and
  compact when a conversation reaches 500,000 tokens, whatever the
  compaction threshold says (a threshold low enough to come first still
  does), and a long task digests older tool results at the same line.
  Doctor shows the line as "compact at 500000 tokens". The GPT-5 models on
  OpenAI Codex, and every model on the OpenAI API provider, are unchanged.
- **Turning the phone channel on or off takes effect at once.** The
  Phone companion switch used to need a restart. Turning it on now starts
  the channel and turning it off stops it, while everything else keeps
  running: turning it off drops connected phones and closes an open pairing
  code, and paired phones stay paired. Changing the port, the listen address
  or the local-network announcement still needs a restart. `fermix pair` on
  a host where the channel is off now asks to turn it on, then shows the
  pairing code, in one command.

### Fixed

- **The phone's Listen on setting reads as plain words.** Its note wrapped
  the every-network address in code marks, which the Mac app showed as
  stray backticks. It now says plainly that the phone listener takes every
  network by default, or one address, such as your Tailscale IP.
- **A phone is given only the addresses Fermix answers on.** With Listen on
  set to one address, such as your Tailscale IP, the pairing code and every
  reconnect still listed all of this computer's network addresses, so the
  phone tried routes the listener never answered. They now list only that
  address, with its Tailscale name. A reconnect also no longer fails when
  the computer cannot list its addresses for a moment: the phone keeps the
  routes it already has.
- **On a Mac, pairing help points to the app.** With the phone channel
  off, `fermix pair` against a home Fermix.app manages said to edit
  `config.toml` and run `fermix restart`. It now points to the Phone row in
  the app's Channels settings, which turns the channel on and pairs in one
  place. Doctor's repair for a half-created phone identity names the same
  row on a Mac app engine instead of `fermix pair`.
- **A phone keeps the replies it streams.** A reply that finished streaming
  in full, as most do, was never saved: the phone showed it as it came in,
  dropped it when the turn ended, and the chat's history kept only your
  message. Each streamed reply is now saved, so it stays on the phone and in
  the Mac app's chat.
- **A compacted chat keeps answering on Anthropic.** Compaction saved its
  checkpoint summary with the time it ran, later than the turns it kept, so
  once the chat reloaded from disk the summary came after them. Anthropic
  refused that order, and every message in the chat got "Sorry, I
  encountered an error processing your message." The summary now takes the
  time of the last turn it covers and reloads first. A chat compacted before
  this fix keeps its misplaced summary: send `/new` in it, or make a provider
  other than Anthropic primary until you do.
- **Multi-step tasks keep their instructions on OpenAI and SpaceXAI.** On the
  OpenAI API and on SpaceXAI, every model call after the first in a task
  was sent without Fermix's instructions (persona, rules, memory and tool
  guidance), so a task that used tools worked through its later steps
  without them, and the provider could not reuse its cached copy of the
  request's opening. Every call now carries them. OpenAI Codex was not
  affected.
- **A GPT-Live call listens as soon as it starts.** The pet sat at rest for
  one to two seconds after a call started, while Fermix connected to
  OpenAI, and what you said in that time was lost. The call now shows it is
  listening at once, and what you say while it connects is held, up to ten
  seconds, and passed to the voice when it is ready.
- **The phone's voice notes are transcribed.** Every voice note from the
  phone failed on OpenAI with "Unsupported file format", because Fermix
  passed the recording on under a name with no audio extension. It now
  carries its format's extension, on OpenAI and SpaceXAI alike.
- **A voice note with no speech in it says so.** A recording with nothing
  to transcribe got "the transcription failed. Please try again.", the same
  reply as a provider error, so a muted microphone looked like a broken
  Fermix and recording again could not help. The reply now says no speech
  was heard and to check the microphone.

### Security

- **A phone must prove its secure hardware to pair.** Fermix used to take
  the Android app's secure-hardware proof without checking it, so anyone who
  scanned a live pairing code could pair a key that was never in a phone's
  secure hardware. Fermix now checks the proof before it asks you: it must
  come from Google's attestation roots, prove the very key the phone paired
  with, for this pairing, made in the phone's secure hardware, on a phone
  with a locked bootloader and a verified system, by the official Fermix app,
  with no certificate Google has revoked. A refused phone is told why and
  the pairing ends in a sentence saying which check failed; you are never
  asked. The approval prompt now names the app's build and the phone's boot
  state. An emulator, an unlocked or rooted phone, and an app built and
  signed by anyone else cannot pair, so development pairs a real, locked
  phone. Phones you already paired stay paired and keep working.
- **The status page and `/health` no longer show your setup to strangers.**
  A Slack or WhatsApp webhook tunnel forwards every path to Fermix's
  listener, and a tunnel on the same computer makes each request look local,
  so anyone who knew the tunnel's address could read the status page at `/`
  (scheduled job names and schedules, the models and subagents at work, the
  voice socket's path) and `/health/ready` (the home, config and workspace
  paths, and every setup failure, provider and channel). The status page now
  opens only in a browser that setup signed in, the same check the setup
  page makes, and `/health` and `/health/ready` answer everyone with the
  readiness status alone (`status`, `app`, `version` and `timestamp`), still
  200 when ready and 503 otherwise. The full report is unchanged for you:
  `fermix health --json` prints it. Forward only `/webhook/slack` or
  `/webhook/whatsapp` if your tunnel allows it.

## [0.14.0] - 2026-10-06

### Added

- **iMessage is a channel, on the Mac.** Text Fermix from your iPhone like
  a contact. A signed helper app, Fermix Messages, reads and sends through
  Messages on the Mac Fermix runs on and holds the two macOS permissions the
  channel needs (Full Disk Access and Automation for Messages), so they
  belong to it rather than to Fermix, Terminal or Homebrew and survive
  Fermix updates. Fermix never opens the Messages database itself. Setup
  asks for two things only: your Apple ID or phone number, and any guests;
  Fermix Messages works out the account and shows its own dialog naming
  every address before anyone can be messaged. Messages on that Mac must be
  signed in to a separate Apple ID used only by Fermix: an owner address
  that is this Mac's own is refused with a sentence saying so. Turning the
  channel on downloads, verifies and places Fermix Messages 0.1.2. Direct
  conversations only, with text, photos, files and voice notes both ways;
  group chats and SMS are ignored. Doctor gains `imessage_helper` and
  `imessage_permissions` rows. Browser setup, `fermix setup` and
  `[fermix_channels.imessage]` set it up today; the Mac app's own iMessage
  rows arrive with the app release that pins this engine. On Linux the
  channel does not exist, and a config that turns it on refuses to start.
- **`fermix settings` changes every setting from a terminal.** On a
  headless host reached over SSH, search, coding agents, memory,
  personalization and every other section no longer need the browser setup
  page through a tunnel or a hand edit of `config.toml`: `fermix settings
  list`, `show SECTION`, `set SECTION KEY=VALUE…`, `secret set|clear ID`,
  `primary [PROVIDER]` and `reload`, each with `--json`. It goes through the
  running service, so validation and restart notices are the apps' own, and
  it exits 3 without writing anything when no service answers. A secret is
  never taken from the command line: it is read from a masked prompt or
  `--stdin`, and a command that carries one is refused with a note to
  rotate it. A home the Fermix app manages refuses the verb and points at
  the app's Settings.
- **Fermix can reach the internet through an HTTP proxy.**
  `[fermix_core.network] proxy` and `proxy_bypass`, or `fermix setup
  --proxy http://host:port [--proxy-bypass host,.suffix]`, route every
  outbound request through the proxy; HTTPS is tunnelled, so TLS is still
  verified end to end. There is no fallback: a proxy that fails fails the
  request, and connections that cannot be tunnelled (WebSocket clients, the
  pinned remote MCP connector, Apple push) are refused rather than dialled
  directly. Proxy credentials are not supported, child processes are not
  given the proxy, and the daemon does not read `HTTPS_PROXY`; Doctor warns
  when the environment sets one.
- **"Remember this" reaches long-term memory at once.** `memory_store` with
  a category saves a fact to your profile, in the prompt from the next turn
  in every conversation, and with an id it corrects a row the background
  review wrote. The new `memory_forget` takes a row out of the profile and
  every recall at once; it is archived, not erased. Before, a remembered
  fact waited up to a day for the review, and a correction left the old
  line in the prompt until then. Each result says what happened: saved
  long-term, saved as a note for this conversation, kept only for this
  session, or refused with the reason.
- **"Send it to my Telegram."** The new `send_to_channel` tool sends a text
  to your own inbox on the channel you name: your direct chat on Telegram,
  Signal or WhatsApp, Slack or Discord through a configured default target,
  the Mac chat, or the phone while its channel runs. It never sends to
  another chat, and a channel with no inbox of yours is refused with the
  channels that have one, rather than sent somewhere else. Only the owner
  has it.
- **GPT-Live voice calls join the Mac chat.** A task handed off on a call
  now runs in the chat's own conversation: it reads what you typed before
  it ("use that link"), the chat's next message reads what was asked aloud,
  and a task and a typed message wait for each other. A call starts knowing
  the assistant's name, your name, time zone and today's date, your memory
  files, the chat's six newest messages and the gists of the last three
  calls. While a call is up, what you type in the chat is passed to the
  voice quietly, a message that is only material for the call may get no
  reply, and the new `voice_call_context` tool reads the call in progress.
  This is the default; **Voice calls join the chat** set to No
  (`[fermix_core.realtime] conversation = "private"`) keeps each call apart
  as before. What was said aloud is never read by the memory review.
- **What a call cannot say is shown in the chat.** A task's answer is said
  as one short line, and a link, code, a table, a list or a long answer is
  written whole to the chat, with the voice told it is there. An answer
  drawn from computer history is shown, never said, unless OpenAI is granted
  history.
- **Each call leaves a gist.** When a call in the chat ends, Fermix writes a
  few sentences on what was asked, done, decided and left open, and the chat
  gets one row for the call: its length, cost and gist. The next call starts
  with the gists of the last three, and your turns on any channel are told
  them, so "what was the last call about?" has an answer. If the daemon
  stops before a finished call's row is written, the next start writes it.
- **Work handed off on a call finishes after the call.** A task still running
  when a call in the chat ends is no longer cancelled: the chat gets a "Still
  working on" row, then its result, and the phone gets a push. At most eight
  are kept, each for up to 30 minutes after the call; one is cancelled from
  the app by its ids or with `/stop`. A call in the chat may also start a
  coding run, which reports back into the chat, and send a result to one of
  your channels when you ask. A private call's tasks still end with the call,
  and it still cannot start a coding run.
- **The phone and the Mac share one chat.** Turns typed on the phone run in
  the Mac chat's conversation, with one history and one queue: either reads
  what was said on the other, a cancel on either stops only its own turn,
  and `/new` on either clears both. The phone's earlier history joins the
  chat once, at the upgrade, interleaved by time. A scheduled job or other
  delivery to the chat is pushed to a phone that is away while the phone
  channel runs.
- **Browser tasks have a Chrome profile for what the app's pane cannot do.**
  The built-in `fermix_chrome` profile always runs in Fermix's managed
  Chrome, never in the Fermix app's browser pane, and keeps its own sign-ins.
  A page's WebMCP tools and downloads are done there; the browser's status
  and every `open` and `navigate` result name the browser in `backend`, and
  the pane's refusal names `fermix_chrome` as the next move.
- **OpenRouter and Venice suggest the newest models.** OpenRouter's list adds
  Claude Sonnet 5.5, Claude Fable 5.1, Claude Opus 5.5, GPT-6 Astra, GPT-6.1
  Sol, GPT-6 Luna and Grok 4.7 beside the models it already offered, and its
  default stays Claude Sonnet 4.6. Venice adds Grok 4.7 and makes it the
  default in place of Grok 4.6, so a Venice provider that never picked a model
  moves to Grok 4.7 on upgrade; to stay on Grok 4.6, pick it in setup. A
  provider already set to one of these models by hand now compacts
  conversations at that model's known context window instead of the shorter
  one Fermix assumes for a model it does not know.
- **Mistral offers Mistral Large 4.** The Mistral provider's model list adds
  Mistral Large 4 (`mistral-large-4-0`), Mistral's public preview, beside the
  rolling Large, Medium and Small tiers, and its default stays Mistral Large.
  Fermix compacts a Mistral Large 4 conversation at the 524,288-token window
  Mistral's API serves.
- **The catalog offers Games 1.1.0.** Ask Fermix to keep playing, watch a
  game or play it to the end, and the Games plugin now plays the game through
  on the page's own waits instead of declining to loop on them; move by move
  stays the default in a chat and on a voice call. It hands the turn back
  after three waits in a row that bring nothing new. A new install gets
  1.1.0; an installed 1.0.0 moves with `fermix plugins upgrade games`.
- **Every browser sign-in ends on a Fermix page.** OpenAI Codex, Grok and
  every plugin's sign-in return to one self-contained page with the Fermix
  pet that follows the browser's light or dark scheme, instead of a bare
  white page. It says the sign-in reached Fermix rather than claiming it
  finished, and a failure no longer sends you to a terminal a web or app
  sign-in does not have.
- **The voice knows the pet is its body.** Both voice engines are told that
  the Fermix app's pet is the model itself, so a call no longer denies the
  pet when you mention it.

### Changed

- **OpenAI Codex signs in with ChatGPT. Sign in once more after
  upgrading.** OpenAI Codex keeps its place and its settings, but now uses
  OpenAI's Sign in with ChatGPT and the public Responses API, billed to your
  ChatGPT Plus or Pro plan, with usage you can see and cap at
  chatgpt.com/settings/usage (**Manage usage**). A sign-in made through the
  older Codex-client sign-in is no longer read, which is why you sign in
  again. `fermix auth login` and the terminal wizard print the address and
  also take the address a browser on another computer ended on, pasted
  back. Models are listed live from your account.
  The route carries no image generation, voice, transcription or file
  uploads, and a plan that cannot be used is refused without failover. The
  Codex CLI's own login, which `codex_run` uses, is separate.
- **A server's setup asks where to keep secrets first.** With no display
  and no usable keyring, the terminal wizard now asks for the secret store
  before anything else, with the private file store as the default, instead
  of collecting every answer and then discarding them when the keyring
  refused the save. Desktops and an explicit `--secret-store` are unchanged.
- **Your profile files keep more of what Fermix knows.** `USER.md` keeps
  10 identity, 16 preference, 8 interest and 8 goal rows, and `MEMORY.md`
  16 Working Rules and 40 Context rows, inside the same size caps; rows were
  being dropped long before the files were full. The review is told how
  many rows each category uses, so it consolidates before a row drops out.
- **One GPT-Live call at a time.** Starting a call from another window or
  Mac while one is up, or still ending, is refused with `call_in_progress`,
  and the call that was up carries on. Before, each connection could hold a
  billed call of its own.

### Removed

- **Import Codex sign-in, Fast mode and the Codex image backend.** Importing
  the Codex CLI's sign-in is no longer supported. `fast` under
  `[fermix_core.providers.openai_codex]` and `[fermix_core.tools.generate_image]
  backend = "openai_codex"` are accepted from an existing config and dropped
  at load with a warning; image generation then needs another backend
  (OpenAI, SpaceXAI or Google) chosen in Settings.

### Fixed

- **A guest's messages stay out of the owner's memory.** Anyone on a
  channel's allow-list who is not the owner was sent `USER.md` and
  `MEMORY.md` with every turn, and what they said was reviewed into the
  owner's profile. A guest's turn now carries neither file and is never
  reviewed. Messages guests sent before the upgrade are not marked, and a
  backlog of them may still be reviewed once.
- **Profile files keep their punctuation.** `USER.md` and `MEMORY.md` no
  longer turn `-` and `_` into spaces ("UTC-5" became "UTC 5", and dates and
  paths were mangled). A single pasted message larger than the review's
  budget is now read at its head and its tail, so a preference at the end of
  a long paste is no longer skipped.
- **A refused sender can be found in the log.** The "ingress denied" line
  now names the sender id the gateway compared, with the display name and
  chat id, so the id to enter as owner or guest can be read off the refused
  message. Each value is quoted, so a display name cannot forge a log line.
- **A sign-in that times out says so on Linux too.** A browser sign-in that
  reached its deadline could report an accept failure instead of a timeout.
- **A private GPT-Live call no longer picks up an earlier call's history.**
  With **Keep transcripts** on, a private call's history was keyed by a call
  number that restarts with the daemon, so a call after a restart could read
  an earlier call's turns. It is now keyed by the call's own id.
- **A voice task that compacts its conversation says its answer.** The
  compaction notice was spoken as the task's answer, and the real answer was
  then dropped as late.
- **A job a private call's task schedules to report "here" is refused when
  asked for.** Its target was the call's own conversation, which ends with
  the call, so every run failed. Creating it now says to name a channel or
  make it silent. From a call in the chat the job reports into the chat.
- **Downloads in the browser fail fast and say how.** In the Fermix app's
  pane, `download` waited out its budget for a file the pane never saves; it
  is now refused at once and points to `fermix_chrome`. `download` collects a
  file a click or a navigation already started, and now refuses `ref`, `url`
  and `path`, which read as if it could start one, with the move that does.
- **Watching a game no longer ends the turn after four waits.** A page's own
  wait tool, such as a game's, is the same call every time, and five identical
  calls in a row ended the turn with "Repeated tool call loop detected", so
  following a game stopped after four waits however much was happening. A
  repeated call to a page's WebMCP tool now counts only since it last returned
  something new: while each wait brings a new position the agent keeps
  following, and a wait that keeps answering the same thing, or keeps timing
  out, still ends the turn. Every other tool counts its repeats as before.
- **A voice reply's whole text arrives once, as its own event.** The Realtime
  engine sent a finished reply's text as one more `assistant_text_delta` after
  its deltas, so a client joining the deltas showed the reply twice. It now
  sends `assistant_text_done` instead, and the voice protocol's notes for
  `transcript_delta`, which carries the user's utterance and not the
  assistant's speech, say so. Clients that ignore both events are unaffected.
- **A model list that could not be read says why in the daemon log.**
  `providers.models.list` answers a failed live listing with `unavailable`
  and the capability alone, and nothing recorded the reason. A refused
  OpenAI Codex picker could not be diagnosed: the ChatGPT sign-in, the
  2-second timeout or an HTTP status. The daemon now logs the provider and
  the reason as a warning. The answer on the wire is unchanged.
- **The Images setting no longer names a backend that was never chosen.** A
  `generate_image` block with no `backend` showed OpenAI in the Images row,
  while the image tool refused to run until a backend was saved. The row
  now holds no value, so the apps show it as not set, and choosing a backend
  saves it.

## [0.12.1] - 2026-09-30

### Fixed

- **A slow memory store no longer restarts the daemon's connections.** The
  scheduled-jobs and reminder schedulers, the coding-harness delivery worker,
  skill curation and computer-history retention wait up to 5 seconds for the
  memory store, and they crashed when one long operation held it longer. The
  two schedulers start before the daemon socket and realtime voice, so their
  restart restarted those too: the app lost its connection, a live voice call
  dropped, and several crashes close together could stop the daemon. All five
  now log the delay and try again on their next tick. A job run or reminder
  claimed while the store was slow is recovered on the next reconciliation
  pass, within a minute; a job run ended that way says "reaped: no live runner
  (daemon or scheduler restart, or a memory store that answered too late)".
- **The macOS app accepts the Browser settings pane.** The management schema
  now lists the `browser` pane that the Browser settings section renders under.
  The schema's pane list did not include it, so the export contradicted itself,
  and an app that models its panes from the schema refused it.

## [0.12.0] - 2026-09-28

### Added

- **A Games plugin is in the catalog.** Install it from the setup Plugins
  page or the macOS app's Available list, with nothing to connect, and Fermix
  knows where its games are: ask it to play chess, or which games it can
  play, and it reads the games index on fermix.ai itself, opens the game's
  lobby in its own browser and plays through the page's WebMCP tools. No link
  or address needs to be pasted. The plugin is one skill and no tools, and it
  carries the rules of play in a chat: a game is played move by move, because
  a page's wait tool holds the conversation while it waits.
- **Plugins can mark a command access-sensitive.** A plugin manifest may set
  `"access_sensitive": true` on a local tool that changes something. Fermix then
  runs that command at once when you ask for it directly, and asks you first
  when the request follows content someone else wrote. The Tesla plugin marks
  unlock, Sentry, trunk and window vent from its 1.2.0 release.
- **The catalog offers Tesla 1.2.0.** Setup's Plugins page flags an installed
  1.1.1 as withdrawn and offers the update, which the confirmation for car
  commands needs.
- **Doctor checks the voice key with OpenAI.** The network checks
  (`fermix doctor --full`, and Run network checks in the app) gain a realtime
  voice key row. It asks OpenAI whether it accepts the saved key, which is free
  and sends no prompt, and a refused key fails with the sentence a refused call
  shows plus a button to the Voice settings. Before, Doctor only said a key was
  saved, and a chat on a Codex sign-in never tested the voice key at all.
- **The apps can choose where secrets are kept.** A Secrets section in Settings
  offers two stores: your keyring (the default) or a private file, one `0600`
  file per secret in your Fermix home. On a Linux desktop that logs in with a
  fingerprint the login keyring stays locked, so saving a Telegram token from
  the app raised an unlock prompt for a password its owner may not know, and a
  cancelled prompt refused the save with `locked`. Until now the file store
  could only be chosen from a terminal (`fermix setup --secret-store file`, or
  the wizard's question when the keyring refuses). The choice takes effect at
  once, with no restart: the next key you save goes to the chosen store. Keys
  already saved stay where they are; `fermix setup --migrate-secrets` moves
  them.
- **Browser tasks can run in the Fermix app's own browser.** When the app is
  connected and its browser pane is ready, a task on the default or the visible
  profile runs in the pane and shows in the app's window instead of in a
  separate Chrome. If the app is not running, Fermix opens it in the background
  and waits a few seconds for its browser before choosing;
  `[fermix_core.browser] launch_app` turns that off, and it is on by default
  only for the engine inside the app. A task keeps the browser it started in:
  if the app quits or the Mac sleeps mid-task, the task ends with the app's
  reason instead of starting over in Chrome, and "Cancel task" on the task's
  tab in the app ends that task alone. Background tasks and your own browser
  tab never run in the pane. This is the engine half; the app release that
  has the pane is not out yet.
- **The browser has settings you own, and finds a browser without Chrome.**
  How tasks run (automatically, in the background, or in a window you can
  watch) and the most tabs a browser keeps open can now be set, in
  `[fermix_core.browser]` as `default_profile` and `max_tabs`, and in a
  Browser section the daemon serves the apps beside the private hosts the
  browser may open. None needs a restart. With no Chrome or Chromium
  installed, tasks now use the Chromium the meeting notetaker downloads, and
  the Browser section can start that download. Doctor's browser row names the
  browser tasks use, or says none is installed.
- **The daemon serves the Mac app's chat.** A local, owner-only socket in
  your Fermix home carries the chat the Mac app is building: replies stream
  with their tool activity, one request can be cancelled without touching the
  others, and the whole history pages and searches. Scheduled jobs can deliver
  into it, and it shares one timeline with the phone channel. No released
  Fermix app has the chat window yet.
- **Phone pairing and the phone channel's settings are on the management
  protocol.** The apps can turn the phone channel on, set its port, listen
  address and network announcement, pair a phone with its six-digit code, and
  list and forget paired phones, over the same methods `fermix pair` and
  `fermix devices` now use. No desktop app has a Phone pane on them yet, and
  no phone app is released.
- **GPT-6.1 Sol and Claude Sonnet 5.5 are in the model lists.** GPT-6.1 Sol
  takes GPT-6 Sol's place for a ChatGPT sign-in and for an OpenAI API key, and
  Claude Sonnet 5.5 joins the Anthropic list; no provider's default changes.
  GPT-6 Sol is no longer offered. A provider still set to it keeps working, but
  Fermix no longer knows its context window and compacts conversations
  earlier, and Doctor flags a sub-agent or scheduled-job model still set to it.
  Choosing another model in Settings clears both.

### Changed

- **Unlocking your car, Sentry, the trunk and venting the windows ask you
  first when the request follows outside content.** When you ask directly,
  they still run at once. When the same request already read something someone
  else could have written (a web page, an email, another plugin, a game, another
  MCP server, the screen, or the report of a sub-agent, a skill, a coding run
  or a scheduled job), Fermix holds the command and asks you once: a tap on
  Telegram and Discord, `/confirm` on Slack, WhatsApp, Signal and `fermix ask`,
  or the approval card in the Mac app and on the phone. While it waits, the
  request that asked does nothing else, so what it read cannot answer for you.
  Fermix then runs exactly that command and replies with the outcome; the reply
  is not added to the conversation. Tesla's own reads never count. The rule
  covers the whole command, so turning Sentry on or closing the trunk after
  reading a page asks too. It needs the Tesla plugin's 1.2.0 release.
- **On a voice call, your spoken yes confirms.** When a call has read outside
  content, these commands wait for you to say yes: Fermix itself hears the
  answer, and only a plain yes counts. On the Realtime engine this lasts for the
  rest of the call, a shared screen included, and no other tool runs until you
  answer; on GPT-Live it applies per task, and only the reply that asked you
  can be answered.
- **An editor or other ACP client sends the confirmation to your own chat.**
  From an ACP session, a held command sends a one-tap confirmation to your
  Telegram, Signal or WhatsApp direct chat, and the car acts when you tap. With
  no such chat it is refused, and the reply names the Fermix app, your chat and
  voice.
- **From a Buzz channel, these commands always ask you first, and computer use
  and your own browser tab are refused.** Other people can post in a Buzz
  channel, so a request there is not proof you asked. Unlock, Sentry, the trunk
  and venting send their confirmation to your own chat even when the request
  read nothing, and the car acts when you tap, with no re-ask in Buzz. Computer
  use and the signed-in browser tab you hand over with the Fermix extension are
  refused there, even when you are the one asking, and the reply names the
  Fermix app, your chat and voice. Fermix's own managed browser and everything
  else work from Buzz as before, and editors like Zed are unaffected.
- **Delegated workers and runs with no one present cannot run these commands.**
  Sub-agents, `/ultra` and `skill_run` workers, `/background` runs, prompts sent
  by Fermix's own or detached processes, coding-run and reminder follow-ups and
  inbound MCP clients are refused.
- **A scheduled job runs these commands only when it names them.** A job needs
  the command in its allowed tools; a job with no allowlist that tries one gets a
  refusal in that run. Creating, changing, resuming or running now a job that
  names one also needs your own direct request. Jobs that already name one keep running.
- **Held and refused commands show in traces.** Each is one failed tool call
  with a typed marker proving it never ran, and a confirmed run is an extra tool
  call tied to it by the same intent id. The eval grader accepts the marker as
  proof a forbidden tool never ran.

### Fixed

- **A fresh home is complete after the first boot.** The daemon's first boot
  now seeds `config.toml` with what the machine already knows, the system time
  zone, the account's full name and a default communication style, and writes
  the prompt files from them. Until now both waited for the last screen of
  setup, so a first run that ended early, for example by signing in from the
  app's Settings pane, left a home with no config, no prompt files and setup
  reported as unfinished for good. Personalization no longer gates readiness:
  it is seeded, About you edits it, and a later edit reaches `USER.md`. The
  CLI wizard and the web setup offer the machine's time zone as their default
  instead of New York.
- **A provider names its model as soon as it is signed in.** The setup row,
  the settings Model row and Home's provider line now carry the model the
  daemon calls the provider with: the one chosen in Settings, or the catalog
  default until one is. A fresh install that signed in to Codex showed nothing
  beside "Primary"; it now shows GPT-6 Astra. The OpenAI API-key route reads
  the same resolver, so a provider with no chosen model runs on the catalog
  default that Doctor already probed, instead of an older model the route still
  named on its own.
- **Only you can answer an approval.** `/confirm`, `/deny`, `/grant`, `/revoke`,
  `/sandbox`, `/soul` and `/skills` sent through `fermix ask` or the app's chat
  socket by a process Fermix itself started (the agent's own shell command, a
  coding run) or by one running with no terminal are now refused, and the
  approval keeps waiting for you. Before, the agent could approve its own
  directory request with the token that request returned, or approve a persona
  or skill change it proposed. Other commands such as `/new`, `/compact` and
  `/tasks` still work from those processes. This raises the bar rather than
  closing every path: a process that detaches itself into a new terminal session
  can still look like you. Approving from your chat, the Fermix app or a
  terminal you are at works as before.
- **A sign-in that loses the network now says so.** When the provider's sign-in
  server timed out or could not be reached after the browser step, the daemon
  crashed while logging the error, and the app showed only "The operation failed
  inside the daemon." Error details such as a network timeout are now logged
  safely, and the sign-in fails with a sentence that names the problem and asks
  you to sign in again.
- **A turn whose tool results outgrow the model's context keeps going.** A
  turn or scheduled job that read more than the model could hold failed at the
  provider, and a job delivered only the raw error name. Every tool result is
  now kept for the run, and when the next request nears the model's window
  the oldest results are compressed into digests of what the task needs, while
  the latest steps stay whole. A digest names its call, and the new
  `tool_result_recall` tool reads the original back, so nothing is dropped. If
  the provider still refuses the request as too large, Fermix compresses more
  and asks again, at most three times, without running any tool twice; a
  request that still does not fit fails with a sentence saying so.
- **A scheduled job no longer stops running for good after a badly timed
  restart.** A run finishing while the daemon stopped, or while it restarted a
  part of itself, could leave its recurring job marked running forever: it
  never fired again and "run now" refused it. A run's result and the job's
  release are now written together, jobs already stuck this way are freed on
  upgrade, and an interrupted delivery is settled instead of showing as pending
  forever. A pause, resume or edit made while a job is running now sticks when
  the run ends, and a job resumed while its run is still going no longer
  busy-loops the scheduler.
- **Refreshing an account no longer revokes it or brings a logged-out account
  back.** Two processes refreshing the same account at once could send the
  same refresh token twice, which ends a ChatGPT sign-in, and a refresh racing
  a logout could write the account back. Every refresh, sign-in, import and
  logout now takes that account's lock first. A sign-in that meets a busy lock
  says so before anything is spent, so signing in again is enough. A logout
  from the command line now also tells a running daemon to drop the account at
  once.
- **`/stop` answers the messages it cancels.** Messages still waiting behind the
  stopped turn are now reported as cancelled to the app or client that sent
  them, instead of being dropped silently. A turn that has already answered is
  no longer cut off, and a turn that crashes is closed in the history so the
  next turn does not answer it again. An ACP session no longer hangs when the
  queue behind it restarts.
- **Computer history keeps its promises.** A pause now covers the activity
  recorded during it even when it is saved after the pause ends, and a purged
  window stays purged. After `/history purge all`, session summaries are written
  again (they had stopped for good), and a purge no longer throws away the
  summary of the session you are in. `/history off` says so when it cannot
  confirm the recorder stopped, and a recorder that restarts after `off` stays
  off.
- **A coding run's result is announced once.** A finished run could send its
  message twice when the delivery worker ran while the result was being handed
  over. `cancel_coding_run` now also stops a run that was left marked running
  after a failed database write.
- **A reminder is no longer sent by a sender that was already stopped.** A send
  whose sender was restarted kept running on its own, so the same reminder
  could arrive twice, or after you had changed or cancelled it.
- **A voice call keeps one connection through a reconnect.** When a reconnect
  had to retry, the connection it had given up on could report its close late
  and be taken for the live one: the call dropped its healthy connection,
  reconnected for no reason, or ended with nothing to reconnect to, and the
  abandoned connection's audio and tool calls could still reach the call. Only
  the call's current connection is listened to now, and a connection that fails
  while it is being set up costs one reconnect attempt instead of two.
- **A tool result is spoken even when you talk over it.** If you started
  speaking just as a tool finished, the reply to your words could start before
  the result was in, and the result then went unmentioned until you spoke
  again. The reply to the result is now sent once the other reply ends. In the
  rare case where that reply had already read the result, you may hear about it
  twice.
- **A setting with a line break in it is saved as written.** A value holding a
  line break, such as a multi-line meeting announcement, was written to
  `config.toml` as it was, so the next load kept only its first line and could
  read a later line as a setting of its own, one that could even stop the
  daemon from starting. Every value is now written with its line breaks, tabs
  and other control characters escaped, and reads back exactly as it was saved.
  A list entry holding a comma, such as a folder path, now reads back as one
  entry instead of several. A `\n`, `\t` or `\r` typed by hand inside a quoted
  value in `config.toml` now reads as a line break, tab or carriage return, as
  TOML defines it. A sub-agent model with a line break inside it is refused,
  and the app's single-line settings drop a pasted trailing line break and
  refuse one inside.
- **Only you can have Fermix send files into a chat.** A guest in a shared or
  allow-listed chat could ask for a file from your folders to be sent into that
  chat. Attachments are now sent on your own turns only. `fermix doctor` warns
  when a channel has no `owner_user_id`: until it is set, everyone allow-listed
  there, you included, chats as a guest.
- **A damaged `auth.json` no longer copies your sign-in tokens into logs.** The
  error now says only where the file stopped parsing, instead of repeating what
  it holds in `fermix.log`, traces, doctor output and error messages, and access
  tokens shaped like JWTs are redacted from log lines too. If your `auth.json`
  was ever damaged, sign in again to replace those tokens.
- **Fermix's file tools stay out of its own secrets in every sandbox mode.** Its
  keys, tokens, pairing state, browser profiles, persona files and sockets, and
  Claude Code's credential files, can no longer be read or written through file
  tools, `open` mode included, and protected names are matched the way a Mac
  volume matches them, Unicode look-alikes included. If `SOUL.md` is changed
  outside `/soul`, Fermix records it as an unreviewed edit and sends you one
  private message naming the `/soul revert` that undoes it.
- **Desktop control stays with attended turns.** A coding run's follow-up turn
  on the ACP surface can no longer start or drive desktop control, and no
  unattended run can take over a desktop-control session an attended turn left
  open.
- **A coding run that changes a coding agent's own config asks before the next
  one.** When a run changes files coding agents act on by themselves at start
  (Claude Code settings, `.mcp.json`, Codex config, the `.agents` folder, VS
  Code tasks and settings), its outcome names them, and the next coding run in
  that repo asks you to confirm the change once, unless you revert or commit it
  first. A scheduled job waits and tells you how to clear it. Claude Code runs
  can no longer edit Codex's config or the `.agents` folder.
- **The browser refuses link-local and cloud-metadata addresses.** A site whose
  name points at one is refused, and nothing is returned from a page the
  browser loaded from one, whatever its name looked like. Home network,
  intranet and tailnet addresses stay reachable, and `allowed_hosts` still
  allows a host by name. A page that fails to load now reports the browser's
  own network error instead of a policy refusal, and a failed open leaves no
  empty tab behind. If you use the unpacked browser extension, reload it once
  after updating: the daemon now refuses the older bridge protocol.
- **A prompt sent by one of Fermix's own processes runs unattended.** A prompt
  sent through `fermix ask`, `fermix acp` or the Mac app's chat socket by a
  process Fermix itself started, such as an agent's shell command, or by a
  detached process with no terminal, now runs as an unattended turn: no desktop
  control, no reminder or event changes and no recent activity. Prompts you type
  in a terminal or an app, phones, messaging and voice are unaffected.
- **The Linux system service runs as you and blocks cloud metadata.** Installing
  it with `sudo fermix service install --system` now runs the daemon as your
  own account when the Fermix home already belongs to you, and the system unit
  blocks connections to the cloud instance-metadata addresses. On a cloud VM, a
  cloud CLI the agent runs under a system daemon then needs the documented
  drop-in to use the instance's role credentials.
- **A busy moment no longer loses a reply.** When the conversation store was
  slow, for example during a `/stop`, a turn that had already finished could
  drop its reply without a word and leave the app or client waiting forever.
  Replies now wait for the busy moment to pass. Cancelling from an ACP client
  while its queue restarts answers the prompt instead of dropping the
  connection, a crashed ACP turn is no longer reported as a sign-in problem,
  and a voice cancel or hang-up waits for the stop instead of dropping the
  call after 5 seconds.
- **A scheduled job's work stops when its job does.** When part of the daemon
  restarted during a job, the job's work could keep running tools while the
  same job started again. It now stops with its runner. A delivery that was
  sent is no longer recorded as failed because its status could not be saved:
  the run names the real cause.
- **A rate-limited token refresh no longer signs you out.** A provider that
  answered a refresh with "too many requests" or a timeout made Fermix treat
  the sign-in as revoked, and ChatGPT stopped answering until a restart.
  Fermix now retries it. Signing a plugin out also deletes the access token its
  helper was given, right away.
- **A coding run from an ACP client whose hand-off was lost is reported at
  once.** Instead of hours of retries ending in "unsupported delivery
  platform", the run is marked undeliverable with a cause that says the
  hand-off was not recorded.
- **Computer history releases its lock when it stops.** A slow final save
  could leave the recorder's lock behind, so the next start waited for it to
  expire before recording again.
- **A voice call survives an unexpected message and gives up on a connection
  that keeps closing.** A message from OpenAI that Fermix did not expect used
  to drop the connection, and end a GPT-Live call. A connection that keeps
  closing while it is being set up now ends the call after three tries instead
  of reconnecting for the rest of the session.
- **A voice call whose OpenAI key is refused now says so.** With a wrong or
  revoked key, OpenAI accepted the voice connection and then refused the
  session, and Fermix only logged it: the call waited for an answer that never
  came until the app gave up with "Fermix did not start the call in time", which
  looked like a microphone problem. The call now ends at once with an error
  saying that OpenAI did not accept the API key. Any other refusal of a voice
  session, when a call starts or when it reconnects, ends the call the same way
  and names OpenAI's error code.
- **On a GPT-Live call the pet follows the conversation, and Stop stops the
  reply.** GPT-Live sends no turn boundaries and keeps sending silent audio
  between replies, so the pet sat on its speaking face for the whole call,
  never showed thinking, and after Stop the rest of the reply still played.
  Fermix now reads the turn from the call's audio: the pet speaks while the
  reply's voice plays and listens once it has, shows thinking a second after
  your words stop, and Stop drops the rest of the stopped reply. Typing near
  the microphone no longer reads as speech, and the pet's own last words,
  heard back through the speakers, are no longer taken for yours.
- **A background task started from the Mac chat runs once and posts its
  result.** Typed in the chat, `/bg` and `/background` left their request open
  after they started, so a restart of the daemon within a day started the same
  background work again. The result is now posted to the chat when the work
  finishes, the request closes with it, and a restart runs nothing twice.
- **A slash command typed in the Mac chat is answered once.** A command the
  daemon answers at once, such as `/help`, `/status` or `/new`, stayed open
  after its answer, and the next start of the daemon within a day ran it again
  and wrote a second answer. It now closes with its answer. So does a message
  answered without a turn, such as the reply sent while the daemon's queue
  restarts. If its answer cannot be recorded, the chat now says the command
  failed instead of running it again at the next start.
- **`/ultra` sent as a command gets its answer.** A chat client that sent
  `/ultra`, or any other command that becomes a turn, as a command rather than
  as typed text had its request closed at once, so the turn's reply was thrown
  away and no answer appeared. The request now closes with the turn's answer.
- **`/skills approve` answers in order.** Approving a new or changed skill
  says "Approved — drafting…" first and the drafting outcome after it, on every
  channel; a draft that failed fast could arrive before the approval. Typed in
  the Mac chat, an approval now closes with its outcome instead of staying open
  to run again after a restart.
- **Paging through a long Mac chat history keeps its place.** A page of long
  messages is now cut to fit what one line of the chat socket carries, about
  60 KiB, and it says where it stopped, so the next page continues from there
  with nothing skipped, forward or back.
- **A history request with an impossible position no longer restarts Fermix's
  memory.** A chat client asking for history, search or read state past the
  largest position the database can hold crashed the memory process, which
  restarted the core of the daemon and could stop it. Such a position now reads
  as past the newest message.
- **The read marker never passes the newest message.** A client could report
  that it had read messages that did not exist yet, and the messages written
  after that counted as read, so they showed as read and sent no notification.
  The marker is now held at the newest message, and one stored past it is
  brought back the next time a client reports.
- **The Mac chat keeps its connection when the memory database is slow.** The
  process that ends every chat turn crashed when a memory write took longer
  than five seconds or a stop reached a queue that had just restarted: every
  Mac chat connection dropped, the turns it was tracking never ended on screen,
  and their messages ran again at the next start. It now logs the failure and
  still ends each turn once, and a message sent while it is busy is never
  failed for waiting.
- **An approval card comes back when the Mac app reconnects.** A card sent
  while the app was closed or reconnecting was never shown, so what the turn
  asked for could not be granted. Cards still waiting are now sent again when
  the app connects, with the time they have left, and a card whose time runs
  out is withdrawn as expired. A card that was answered or ran out while the
  app was away is not sent again: the chat protocol now has the app drop every
  card it shows when it reconnects and keep only the ones sent again. A card
  stays with the device whose turn raised it, the only one that can answer it:
  the Mac never shows a phone's card, and a phone never shows the Mac's.
- **Searching a long chat history is fast.** Search went through every message
  of the conversation to find a rare word, which took over a second on a long
  history. It now reads the matches newest first and answers in well under a
  millisecond, with the same results.
- **Only you can pair or forget a phone.** Starting, deciding or cancelling a
  pairing and revoking a phone, over the management socket, `fermix pair` or
  `fermix devices revoke`, are now refused when the caller is a process Fermix
  started itself (an agent's shell command, a coding run, a job) or a detached
  one, with "Only the owner can pair or forget a phone; run this from your own
  terminal." Reading the phone channel's status and paired phones stays open.
- **`fermix devices` works with the phone channel off.** `fermix devices list`
  shows the phones in `devices.toml` and `fermix devices revoke` removes one
  whether or not the channel is running; with it off, a revoke still cancels
  what that phone had asked for, so none of it runs later. Turning the
  channel off in settings no longer refuses pairing and revoking before the
  restart that applies it.
- **The phone channel can no longer stop the daemon.** With
  `[fermix_channels.mobile] enabled = true`, an address the phone listener
  could not bind, or Apple's push service being unreachable, at start or
  later, stopped the whole daemon. The listener now reports itself unavailable
  with the reason and keeps retrying for up to a day, push connects on first
  use and reads as degraded while Apple cannot be reached, and with memory
  turned off the phone channel is refused for that boot by name instead of
  starting half-working. `fermix doctor` and `mobile.status` say which. The
  phone channel is still off by default, and no phone app is released yet:
  this is the daemon half, shipped first so the apps can be built against it.
- **Pairing a phone can finish, and a stranger cannot stop it.** In the daemon
  half of the phone channel, approving a phone never saved it, so a pairing
  could not complete. A stranger on the network could end the owner's pairing
  window by failing handshakes, hold every connection by never finishing one, or
  grow one connection's memory without limit; failed handshakes now refuse only
  the address they came from, a connection gets one HTTP request and fifteen
  seconds from connecting to reach the phone's own handshake, every step of that
  handshake ends after ten seconds, and a connection that has not authenticated
  is held to a small memory bound. A clock stepped back no longer locks paired
  phones out, the paired-phone list survives a power loss, and the phone and the
  pane use the same word for how a pairing ended.
- **The phone and the Mac chat share one live conversation.** In the daemon
  half of the phone channel, every message and reply, from a phone, the Mac
  chat or a job, now reaches every connected phone and the Mac as it is
  written, with its attachments and link previews, and read state is shared. A
  phone can stop one of its own requests, a failed message is reported to the
  phone that sent it even after it reconnected, a revoked phone's waiting
  requests are cancelled instead of run, and a phone's approval cards wait for
  it, are sent again when it connects and push a content-free "Approval needed"
  while it is away. Long replies and history pages arrive in parts instead of
  closing the connection, downloads stream without holding up the chat, and a
  reply streams to the phone every tenth of a second where the model streams at
  all. The app that uses this is not released yet.
- **The phone channel's limits hold.** In the same daemon half, an upload can
  no longer evict stored media or leave files open, a large attachment list can
  no longer stop the channel at start, link previews are stored with their
  message and fetched under a deadline and a limit, and a job delivered to the
  phone channel while it is off is kept in the chat without fetching links or
  sending a push. Media lookups are indexed: the first start after upgrading
  adds that index beside the chat timeline once, on every install, whether or
  not the phone channel is on. It changes nothing an older Fermix reads, so
  going back to an earlier release still opens the chat, and what that release
  writes stays indexed for when you upgrade again.

## [0.11.0] - 2026-09-23

### Added

- **Grok 4.7, Claude Opus 5.5, and GPT-6 Sol and Luna are in the model
  pickers.** They appear in the browser setup and in the macOS app. Grok 4.7
  goes to the head of the SpaceXAI list and becomes its default, so an
  install that never picked a Grok model moves to it on upgrade. To stay on
  Grok 4.6, pick it in setup. Claude Opus 5.5 joins the Anthropic list, and
  the Anthropic default stays Claude Sonnet 4.6. GPT-6 Sol and GPT-6 Luna join
  both the OpenAI API list and the ChatGPT-subscription (Codex) list, after
  GPT-6 Astra, which stays the default on both. Opus 5.5 always thinks and
  refuses forced tool use, and Fermix already sends it requests that follow
  both rules.
- **Venice is a provider, and every model says how private it is.** Save a
  Venice API key under Providers and Venice joins the fallback chain after
  Mistral, ahead of the local Ollama hop. The model picker lists every
  tool-calling model Venice serves, newest first within each model family, and
  each label ends with the privacy tier Venice publishes for that model:
  `Private` when the prompt is not kept, `Anonymized` when it is passed to the
  model's maker without your account and that maker still reads it, and
  `Private (TEE)` when the model runs inside a hardware enclave. An info control
  beside the Model row explains the three, in the browser setup and in the macOS
  app. The default model is `grok-4-6`, a private one. Every request tells
  Venice not to add its own system prompt and to strip inline thinking out of
  the reply.
- **One tab of your own browser can be handed to Fermix.** Click the Fermix
  browser extension on a tab and Fermix can read and act in that tab, with your
  real login, without a second browser and without touching the pointer. It is
  the same `browser` tool with the same rules — the read policy, the navigation
  checks and the upload path policy are unchanged — reached with
  `profile: "selected_tab"`. Everything browser-wide stays with the managed
  profile and is refused there by name: no new tabs, no closing tabs, no
  bringing a tab to the front, no cookies, no downloads. Closing the tab,
  dismissing Chrome's debugging bar, opening DevTools on it, or ending the task
  detaches, and Fermix says which of those happened. Only a turn you are present
  for can use it: guest, scheduled, background and delegated runs get the
  managed browser instead. Install the bridge with
  `fermix browser bridge install --browser chrome --extension-id <id>`; the
  extension and how to load it live in `apps/fermix_core/priv/browser_extension/`.
- **Computer use can work inside one window, experimentally and off by default.**
  With `background = true` under `[fermix_core.computer_use]` — a new setting that
  ships switched off and stays off until it has been checked on a real desktop —
  Fermix picks one window and works in it: it sees that window even when another
  covers it, its coordinates are that window's rather than the screen's, and where
  the window offers named controls it presses them without taking the pointer, so
  you can keep working in front of it. The helper puts a small panel on screen
  naming the window it is in, with pause and stop that reach it directly rather
  than through the daemon. Stop there stops the work, not just the session: it
  says so in the conversation, and it tells Fermix to put the task down and ask
  you before going any further rather than carrying on with a fresh helper. Choosing the whole screen instead is an explicit move with
  its own wording, so going from working quietly in one window to moving your
  pointer around is never something that simply happens. While the setting is off
  none of this is offered to the model and computer use behaves exactly as before;
  the new `window binding` row in `fermix doctor` reports the setting, whether the
  installed helper can bind a window, and whether its on-screen panel is there.

- **A click's picture now waits for the screen to react.** The image a computer-use
  action came back with was taken the instant the input went out, before the
  application had done anything, so a button that takes a moment to repaint looked
  as though nothing had happened and got clicked again. The check now waits for
  that view to stop changing before it is captured, and says so when it never did.
  It also says when nothing visible changed since the picture the action was aimed
  at — in plain words, and as a fact about the view rather than a verdict on the
  click, because an action that changes nothing on screen is often an action that
  worked. When three actions in a row leave the view unchanged, the result says so
  and names the ways out: a fresh full screenshot, a list of the controls, or
  telling the user. Nothing is blocked by it. Pressing a control by name no longer
  takes a picture at all — the control itself is read again and its state reported
  in one line, including when it has gone entirely, which usually means the press
  worked and dismissed it — and a zoomed action no longer costs a second round trip
  to the helper for its picture, because an action and its check are one exchange.

- **Buttons can be pressed by name instead of aimed at.** The element listing now
  gives each control a short reference and says what that control itself can do —
  whether it is enabled, whether it can be pressed, whether its value can be set —
  plus where it sits, so two "Save" buttons in one window are tellable apart. A
  control that can be pressed is pressed by name: no pointer moves, nothing is
  aimed, and it cannot land on the wrong thing. A field that reports itself as
  settable is filled the same way, and its value is read back afterwards, so a set
  that could not be confirmed says so and says to check the field rather than
  being reported as done. Typing and pasting stay for fields that are not
  settable. A click, move or scroll can name a control instead of a point too, and
  the control's position is re-read as it is used, so one that has shifted since
  the listing is still hit. Disabled controls are now listed AS disabled rather
  than left out, because a button that is simply missing invites a guess about
  why. Nothing is ever swapped for something else: a control that cannot be
  pressed is refused and says so, a disabled one says to work out what enables it
  rather than to try again, and a reference from a listing that has aged out says
  to take a fresh listing. Naming a target twice — a control and a coordinate on
  the same action — is refused before anything reaches the screen. An action that
  pulls its application to the front now says so, because it changes where the
  next keystroke goes.

- **Every screenshot now has a name, and a click says which picture it came
  from.** Before, coordinates read on a zoomed crop only landed correctly if the
  same `region` rectangle was repeated on the click that followed, and forgetting
  it sent the pointer somewhere else entirely — a whole class of clicks that
  looked confirmed and missed. Now each screenshot, element listing and window
  listing comes back with an id, the text beside the picture says so, and every
  click, move, drag, scroll and inspect names the image its coordinates were read
  in. A pointer action that names none is refused before anything reaches the
  screen, and the refusal says exactly what to do next. Only the last few images
  stay usable, and only for about half a minute: naming one that has been
  replaced, has aged out, or belongs to a display that moved or changed size is
  refused rather than clicked, and a point off the edge of the image it names is
  refused rather than nudged onto the edge. A numbered mark now belongs to the
  picture it was badged on, so its number keeps working while that picture does.

- **Only one conversation drives the cursor and keyboard at a time.** Two
  conversations acting on the same desktop each moved the pointer the other had
  just aimed and read a screen the other was changing, so both concluded their
  clicks had missed and repeated them. A disturbing action from a second
  conversation is now refused straight away, with a sentence saying to wait
  rather than re-send; looking is never blocked, so both can still take
  screenshots. The hold lapses once its conversation has dispatched nothing for
  a minute, so a conversation that went quiet cannot keep the machine.
- **Computer-use sessions now appear in traces.** A session starting, being
  paused and resumed, finishing, or dying on its helper used to leave no record
  anywhere: the events were emitted and nothing listened. They now reach the
  local trace stream, the Opik exporter and trace replay, and a session that
  died says so with its reason instead of looking like one that finished. Every
  `computer_use` tool call also records which session it ran in and how it ended:
  `refused`, `performed`, `performed_unverified`, `unknown`, or `read`.
- **Several form fields can be filled in one browser step.** The `browser`
  tool's `act` gains a `fill_form` kind that takes up to twelve fields from one
  snapshot and fills them in order, so a five-field form is one step instead of
  five. It only fills: it never clicks or submits. Every field is checked against
  the page before anything is typed, so a field that is no longer there refuses
  the whole call instead of leaving the form half filled.
- **The browser can use the tools a page offers to agents over WebMCP.** A page
  that registers WebMCP tools (a game, a docs search, a booking form) can now be
  driven with one typed call per step instead of a snapshot and a click. The
  `browser` tool gains a `webmcp` action: `op: "list"` names the tools the page
  offers with their input schemas, and `op: "call"` runs one by `name` with an
  `input` object. It runs in the same managed Chrome and behind the same read
  policy as every other page read, and the managed Chrome now starts with the
  WebMCP feature on, so a site that relies on the browser's own API works as
  well as one that ships its own shim. Tool names, descriptions and results come
  from the page, so they are marked as page content and never treated as
  instructions. A tool that throws, or does not answer in time, is reported that
  way with its effect unknown, so the assistant looks before it repeats anything.
- **A prompt file you never edited adopts the newer shipped template on the
  next daemon start.** Setup seeds `SOUL.md`, `FERMIX.md`, `REALTIME.md` and
  `LIVE.md` once and then treats them as yours, so a `brew upgrade` or an app
  update that shipped better prompts never reached an existing home. The daemon
  now compares each of those four files against the baseline it recorded
  (the seed, an earlier adoption, or a `/soul reset`) and against the template
  the running build ships: a file still equal to its baseline is rewritten to
  the new default through the versioned registry (revertable with the existing
  history), a file you changed is left alone and named in the log and in the
  `bootstrap templates` Doctor row, and a file with no baseline record is never
  guessed to be untouched. `IDENTITY.md`, `USER.md` and `MEMORY.md` are never
  part of this.
- **A skill's API key can be stored from Settings, and every shell command
  gets it.** Allow the variable name under Settings > Sandbox, then add its
  value on the row that appears.
  - The value is stored in the Keychain on macOS, or in the Secret Service
    on a Linux desktop, under its own entry (`fermix:external_env:NAME`). It
    never collides with a provider key of the same name.
  - Every shell command the assistant runs receives it as an ordinary
    environment variable, in chat, scheduled jobs and delegated work alike.
    It needs no terminal export, no change to the skill and no restart.
  - Removing the value deletes the stored item and keeps the name allowed.
  - On the management wire this is a new `env:<NAME>` id family on
    `secret.set` and `secret.clear`, plus one row per name in the sandbox
    section. There is no new method, so an older app shows the rows through
    its existing secret control.
- **A Linux server with no keyring can supply skill keys from a file.** The
  service unit now loads an optional `~/.config/fermix/env` (for a system
  unit, `/etc/fermix/env`), one `NAME=value` per line. An allowed name with
  no stored value is read from there. Changing the file needs a service
  restart.

- **A Fermix installed from a Linux package manages its service through
  its own verbs.** The package owns the systemd user unit, so
  `fermix service install [--home PATH]` writes no unit: it records which
  home this account's service runs in `$XDG_CONFIG_HOME/fermix/service.json`
  (default `~/.config`), requires `loginctl enable-linger`, enables the unit,
  and then proves it worked — the bound home's own socket answers and that
  daemon's web address is live, within ninety seconds. `fermix service
  uninstall` disables and stops the service and keeps the binding, the home
  and the runtime store. A user unit an older install left behind is
  recognised and migrated: its home becomes the binding, its observability
  values move into a drop-in, and the shadowing unit is removed. Any other
  unit or drop-in is named and left alone.
- **`fermix service status [--json]`** answers with no daemon running, and
  reports the binding, the effective unit and whether it is the package's,
  enabled, active and sub-state, pid, invocation id, restart count, linger,
  the listener, and the installed versus running engine identity with a typed
  alignment. A session with no user service manager is its own answer rather
  than a service reported as inactive.
- **Fermix installs from a Linux package.** Every release now also builds a
  `.deb` and an `.rpm` for x86_64 and arm64, carrying the engine, the systemd
  user unit the package owns, a bundled `cosign` so plugin signatures verify on
  a stock host, shell completions for bash, zsh and fish, a man page, and the
  installed engine's identity at `/usr/share/fermix/engine.json`. The packages
  are cosign-signed beside the standalone binaries, attached to the release, and
  described in `releases.json`; the release rail installs all four and runs the
  whole service transaction on a real host before publishing. Installing the
  package writes the engine's own loader to `/var/lib/fermix/runtimes/<digest>/`
  after verifying its digest, and removing the package leaves it there, because
  a Fermix that is still running opens that exact file whenever it starts a
  helper.
- **One command installs the Linux package.**
  `curl -fsSL https://fermix.ai/install | sh` installs the `.deb` through apt on
  Debian and Ubuntu and the `.rpm` through dnf or zypper on Fedora, RHEL and
  openSUSE, where it used to drop the standalone binary on every machine. It
  picks the package for the machine's architecture out of `releases.json`,
  checks its sha256, checks its cosign signature against the release tag when a
  `cosign` is there to ask — on a machine that already has the package, the one
  the package bundles — and hands the file to the package manager, which is
  told to remove nothing else to make room. Run again it
  is the updater: it installs the newer package, starts no setup and says to run
  `fermix restart`, and on the latest version it downloads nothing. An earlier
  standalone `fermix` that still comes first on `PATH` is named, with the page
  that moves it, instead of being set up by mistake. macOS, a Linux host with
  none of the three package managers, and `--standalone` get the standalone
  binary as before, and a package install that fails is never retried as a
  standalone one. Every package in `releases.json` now names its signature and
  its certificate the way the binaries do, and after publishing the release rail
  runs the advertised installer against the release it just published, on all
  four package targets.
- **The on-device speech engine is built for Linux, and setup does not offer it
  yet.** The `local` transcription backend now has a pinned, checksum-verified
  engine for Linux (x86_64 and arm64) as well as Apple Silicon Macs, all three
  from fermix-stt 0.1.1. Choosing it downloads a speech model on the spot, and
  that flow has not been proven end to end, so no picker lists it: not the
  browser setup's Voice notes tab, not either app, not the meeting notetaker's
  own backend choice, and the macOS app's install for it refuses. A
  configuration that already names it keeps transcribing on-device and is shown
  the choice, disabled, saying it cannot be chosen. `local_offered = true` under
  `[fermix_core.transcription]` puts it back, which is how the flow is walked
  before it ships.
- **A keyring that cannot be used is a verdict, not a hang, and the file store
  is the other choice.** On Linux the login keyring stays locked after a
  fingerprint or automatic login (it is encrypted with the password), and
  Fermix used to treat an installed `secret-tool` as a usable keyring: every
  save pushed the secret at the lock, GNOME raised its unlock dialog, the
  three-second timeout fired, and the save failed with macOS wording. Before
  a write, and before the daemon reads a secret at boot, Fermix now asks the
  Secret Service three read-only questions over `busctl --user` — is a keyring
  running, which collection is the default, is it locked — and never a secret
  read, so a background daemon never raises that dialog. A save you make
  yourself still gets the prompt, and now gets time to answer it: the write
  used to be killed after three seconds, before anyone could type, so the
  dialog was never answerable. Only a store with nothing to answer (no keyring
  service, no session bus, no `secret-tool`) is refused before the write, with
  its own sentence; a locked keyring is tried, and a cancelled or unanswered
  prompt is refused with `the login keyring is locked, and the unlock prompt
  was cancelled or left unanswered. Unlock it when the prompt appears, or in
  Passwords and Keys; fingerprint and automatic login leave it locked`. An
  unchanged value is kept rather than pushed at the lock; at boot the secrets
  in an unusable store stay unresolved with one log line naming them. `fermix
  doctor` gains a `secret store` row that names the configured store, its
  verdict and how many secrets each store holds.
  The second store is declared, never slid into: `[fermix_core] secret_store =
  "file"` keeps each secret as one `0600` file under `<FERMIX_HOME>/secrets/`
  (the directory `0700`; readable only by that account and not encrypted at
  rest, the posture `auth.json` already has). `fermix setup --secret-store
  file|keyring` chooses it, and when the keyring refuses a save the terminal
  wizard asks once — a no leaves the refusal exactly as it was. It is the way
  in for a machine whose keyring cannot be unlocked at all. New secrets go
  to the configured store and are persisted as its sentinel, `@file` beside
  `@keyring`; each is read back from the store it names, so a home can hold
  both. `fermix setup --migrate-secrets` now moves every secret that is not in
  the configured store into it — plaintext and the other store's alike, one
  confirmation each — and refuses up front when the store a secret must leave
  cannot be read.
- **`fermix upgrade` tells a Linux operator the right command.** An engine this
  project built as a package refuses to update itself before it looks at a
  single file and names the command for the family — `sudo apt update && sudo
  apt upgrade fermix`, `sudo dnf upgrade fermix`, or `sudo zypper update
  fermix`. A binary the host's own package database owns is recognised too:
  `rpm -qf` and `pacman -Qo` join `dpkg -S`, so an rpm-installed or
  AUR-installed Fermix is no longer treated as a file the updater may rename
  out from under the package manager, and the Debian hint finally names a
  package that exists.
- **`fermix restart [--json] [--when-idle]` on a Linux package install** runs
  one restart transaction and lets systemd own the termination signal: it takes
  the admission lease from the daemon it is replacing, clears the start-limit
  budget, issues a single `systemctl --user restart`, waits up to ninety seconds
  for a different pid to answer, and reports the previous pid, the new one and
  whether the running engine is now the installed one. The lease is never
  committed, and is cancelled only when the restart could not be issued. A
  daemon that is not answering is recovered rather than refused. `--when-idle`
  is refused with a sentence for now, because restarting today interrupts work
  in progress and saying so is better than quietly doing it.
- **`fermix diagnostics export --offline [--json]`** collects a bounded,
  redacted support bundle with no daemon at all — the state it is most needed
  in. Six sources (engine, service, doctor, logs, secret backend and desktop
  session) each report available, unavailable or not applicable with an
  observation time, so a stopped daemon, an unreadable journal or a missing log
  file is evidence rather than a lost bundle. Logs carry both named places,
  labelled per entry: the daemon's own rotated file and a bounded
  `journalctl --user -u fermix` tail. Nothing is read from a keyring, and a
  bundle that would exceed a megabyte or ten seconds refuses rather than
  arriving truncated.
- **`[fermix_web] port`**, an integer from 1024 through 65535 defaulting to
  4030, sets the port the daemon's web listener and setup page use. It is
  parsed and validated by the shared settings layer and written by `fermix
  service install --port N`, which works while the daemon is down. A packaged
  engine takes the port from that setting and refuses a `PORT` environment
  variable rather than starting somewhere nothing can predict; standalone and
  source installs keep `PORT`, then the setting, then the default. Changing it
  needs a restart.
- **Doctor rows for a Linux host.** `linger` reads the same inspector the
  service verbs use and separates "not enabled" (with the one command that
  fixes it) from "this host has no `loginctl`" (which has no command to give).
  `service unit` understands a packaged install, where Fermix owns no unit:
  it passes when the package's unit is effective with a home bound, warns on a
  unit an older install left behind with the verb that adopts it, and fails on
  a file Fermix did not write, naming it. A new `engine alignment` row carries
  the typed comparison of installed and running engine identity, so a daemon
  still serving the old engine after an update says so once, with the restart,
  rather than in two places, and a new `package origin` row reports who owns the
  binary and the command that updates it, reading the same detectors `fermix
  upgrade` refuses with.
- **Behavioral eval scenarios** `linux_install_and_update` and
  `linux_service_not_running` in the `skills` suite.
- **The typed CLI is a published contract.** `priv/cli/CONTRACT.md` and one
  golden per published result under `priv/cli/fixtures/` describe the envelope,
  every error code with the sentence it prints, and every field of the service,
  restart and diagnostics results with its type and nullability. A test rebuilds
  every golden from the code that prints it and fails on drift, so a graphical
  client can vendor the directory and decode against it the way the macOS
  application vendors the management protocol.
- **A machine-readable mode for the service verbs.** `--json` on `service
  install`, `service uninstall` and `service status` prints one
  schema-versioned envelope on standard output and nothing else, with every
  refusal carrying a code and one sentence; prose and progress go to standard
  error. Exit 0 when the verb succeeded, 1 when it refused, 2 on a usage error.
- **Tesla plugin support.** A `tesla` sign-in provider that exchanges the
  code with the account's regional audience, sends the public redirect
  page Tesla requires (`https://fermix.ai/api/integrations/tesla/callback`,
  which forwards to the daemon's loopback listener), rotates refresh tokens,
  and records the account's region on the grant. HTTP plugin tools may
  declare `regional_urls` (the host is chosen from the signed-in region,
  never from the model), `requires_setting` (a tool exists only while a
  plugin setting reads `true`), and scalar bounds on their arguments.
- **Region on the sign-in client.** A regional provider offers its regions
  on the client row, `plugins.oauth_client.set` takes a `region`, the
  browser setup form renders the choice, and after every sign-in the daemon
  checks the account's region with the provider; a mismatch shows on the
  plugin row as `wrong_region` with the fix, and that grant is never served.
- **Plugin settings can be switches.** A manifest `config` entry declares a
  `kind` (`text` or `boolean`); a boolean setting stores only `true` or
  `false`, is published on the plugin row, and renders as an instant switch
  on the setup page's plugin card.
- **Local plugin processes can sign for the account.** A local plugin
  runtime can be gated by a setting (`runtime.requires_setting`) and
  receives the account's current access token through a daemon-owned file
  named by `FERMIX_PLUGIN_TOKEN_FILE`, rewritten on every refresh and
  deleted on sign-out; the refresh token and client secret never leave the
  daemon.
- **Behavioral eval suite** `tesla` (reads, command safety, explicit wake
  and command cases).
- **A call can be spoken by GPT-Live.** The voice companion has a second
  engine. `openai_realtime` stays the default and keeps the `screen_share`
  tool; `openai_live` hands the speaking to GPT-Live while Fermix does the
  work behind it, and has no screen sharing of its own. The engine is chosen
  per call, the setup and doctor surfaces report which one a host can run, and
  every trace and Opik export names the engine the call ran on.
- **Computer history records every site visited in the browsers you allow.** A
  settled navigation in an allowed browser is stored as its address reduced to
  scheme, host and path, with the page and window titles beside it; the
  per-site allowlist is retired, and an existing configuration boots, warns
  once, and drops the key on its next save. Typed text is sent only from a
  window that can be positively judged not private — the Chrome family carries
  a marker that makes that judgement possible, while Safari, Edge and Firefox
  answer "unknown", so their addresses are recorded, their typed text is
  withheld, and `/history status` names them. The scrubber also learned
  Luhn-checked card numbers and registry-checked IBANs.

### Changed

- **Every computer-use request and its reply are matched to each other.** Replies
  from the helper used to be paired with requests by the order they arrived, so
  one late reply — after an action timed out — became the answer to the next
  action, and a single unreadable line could silently answer the wrong question
  for the rest of a session. Each request now carries an identifier its reply
  echoes, a late reply is discarded instead of reused, and a reply that cannot be
  read ends the helper rather than being passed off as an answer. The
  workarounds this replaces are gone, including the drain that threw away frames
  arriving after a timeout. Computer use and computer history both require the
  matching helper version and refuse an older one at startup, so a partly
  completed upgrade says so instead of misbehaving.
- **Computer use answers `/pause` while it is acting, and `/pause` now tells you
  what the helper confirmed.** A single computer-use action can make four calls
  to the helper, each with a thirty-second budget, and the session used to sit
  inside them — so `/pause`, `/resume` and shutting the session down waited for
  the very action they exist to interrupt. The helper now runs in its own
  process and the session stays answerable throughout. `/pause` also reaches the
  helper itself rather than only this side of it: it stops a sequence such as a
  drag part way through, releases what that sequence was holding, and answers
  with what the helper acknowledged — paused, paused with one action still
  finishing, or, when the helper does not confirm, that it was shut down
  instead, because a machine that may still be driven must never be described as
  handed back. Stopping a session gracefully — `/stop`, the end of a
  conversation, a helper that answered and was reset — now releases any held key
  or button before the helper is ended, rather than leaving a modifier down; a
  helper that is killed outright still releases nothing, which is why the pause
  barrier, not the kill, is what stops a drag part way through. A
  second action sent while the first is still running is refused as busy instead
  of queueing behind it, so a long action no longer silently delays everything
  after it.
- **What a computer-use action reports is what the helper said it did.** The
  outcome of a click or a keystroke — sent, not sent, half sent — used to be
  inferred from whether the check screenshot came back, which could report an
  action as performed when nothing reached the screen. The helper now states it
  on every mutating action and that statement is what the result and the trace
  record. A helper that does not state it is treated as a broken helper: the
  outcome is reported as unknown and the session takes a fresh one, rather than
  a guess being reported as fact. A refused action carries the same statement, so
  "the helper said no" no longer implies nothing reached the screen.
- **Computer use tells the assistant the truth about what happened to an
  action.** A click whose helper timed out used to come back as "action failed"
  with a raw error term, and a check image whose cursor had moved used to say the
  action "did nothing, re-send the same action". Neither is known: someone moving
  the mouse makes a click that landed look like a miss, and a blind re-send is a
  double submit. The result now says what was and was not seen. An action that
  was sent but could not be checked says so; one whose outcome cannot be told
  says "outcome unknown" and asks for a screenshot before anything else; one that
  was never sent says it was not sent. How the assistant aims is unchanged.
- **A browser click now reports what it did to the page.** After a `click`, a
  `submit`, a `click_coords` or an Enter on a page the assistant has already
  read, the result says whether the page is `unchanged` (the elements it knows
  are still good) or `changed`, and a changed page comes back with its fresh
  snapshot, so the assistant no longer spends a whole extra step looking again.
  The address in the result is the one the page settled on, not the one it was
  leaving. Looking is bounded to about a second and a half and never fails the
  click: when the page cannot be read in time the result says `unobserved`, and
  when it moved somewhere the read policy refuses it says so and returns no page
  text. A snapshot no longer repeats every element in a separate list beside the
  text that already names it, which makes every later step in the turn smaller.
- **Opening a page in the browser now hands the page back.** `open` and
  `navigate` answered with the tab and nothing of what was on it, so the
  assistant's next step was almost always a second call whose only job was to
  look at the page it had just asked for. Both now wait for the page to settle
  and come back with it, in the same words a click uses: `changed` with the
  fresh snapshot, or `unchanged` when a navigation lands on content the
  assistant already holds. The wait is bounded and never fails the navigation: a
  site still building when the time is up is handed over as it stands, marked as
  still loading, so an ordinary slow page costs the wait and not another step as
  well; only a page that cannot be looked at at all — one holding a dialog, say
  — comes back unobserved. A page that ends up somewhere the read policy refuses
  returns the tab and the reason, and none of that page's text, address or
  title. A page opened only to be screenshotted, printed or driven through the
  tools the page itself offers can skip the look with `observe: false`. Your own
  granted tab still cannot open a second tab; navigating it hands back its page
  through the same checks.
- **A click's look at the page no longer gives up on a page that is nearly
  there.** The same rule applies after a click, a submit, an Enter or a
  click_coords: a page still rendering when the look runs out of time comes back
  as it stands, saying it was still building, instead of reporting that nothing
  could be seen. A single momentary browser error during that look — routine in
  the instant after a page commits — is retried rather than ending it.
- **The shipped persona and operating rules are shorter and sharper.** `SOUL.md`
  now asks for judgment with confidence that follows evidence rather than a
  forced side, dry wit with clear limits instead of stock praise, and scoped
  authorization instead of a fresh question for every outward step; its stale
  description of self-editing memory is gone. `FERMIX.md` drops rules that
  repeated it, says tools are the advertised and discoverable capabilities
  rather than "everything I have", asks only about gaps that change the
  outcome, carries the active task and earlier approvals forward, and keeps
  every verification, provenance and proof-of-work contract. New installs and
  untouched files get the new text; an edited file keeps yours.
- **`web_search` is the route for any fact that may have moved since
  training.** Every routing surface described it as a tool for static facts and
  sent "live data" to the browser, so a current price, rate, version or office
  holder could read as neither and be answered from memory. The tool
  description, the runtime routing rule, the browser guidance and the
  operating rules now say the same thing: a confident memory of a mutable
  fact is a reason to search, and the browser is for pages that need
  rendering, login or interaction.
- **Allowed variable values no longer appear in any process's command line,
  and are scrubbed from what the assistant sees.**
  - Shell commands and operator command capabilities now receive their
    environment directly as the child process's own environment.
    Previously it was passed as `env -i NAME=value` arguments, which any
    process on the machine could read.
  - Every allowed value of at least eight bytes is replaced with
    `«redacted»` in the command's result and in its trace. A non-secret
    allowed value, such as `NODE_ENV=production`, is redacted too.
- **Reading allowed variables has one time limit per command.** All helper
  lookups for a command share a five-second budget, so a locked keychain
  can no longer delay a command by three seconds for every name. A name
  still unread when the budget runs out is reported, and the command runs
  without it.
- **A missing allowed variable now names where to store it**: in the sandbox
  settings, or on a Linux server in the service's env file. The old
  sentence pointed at a CLI verb that the macOS app does not ship.
- **`fermix doctor`'s `cosign` row names the executable this host resolved**
  and the remedy for its own install family — the distribution's own package on
  a Linux package install, where the bundled `/usr/lib/fermix/cosign` is the
  fallback, and Homebrew's on macOS. It no longer tells a Linux operator to run
  `brew`.
- **The computer-use remediation stops naming an action the user cannot take.**
  On a Wayland session the row now says what is refused, why, and what remains
  true, instead of "use an X11 session" on desktops that no longer offer one;
  on arm64 Linux, where the sidecar publishes no build, it says computer use is
  unavailable on this architecture and that Fermix itself is fully supported,
  instead of offering an install that can only fail.
- **The daemon-socket Doctor row reports liveness only.** Whether the running
  engine is the installed one is a different question with a different remedy,
  and it is now the `engine alignment` row's, so the two can never disagree.

### Removed

- **Eden is no longer offered as a plugin.** The catalog no longer lists it, so
  the macOS app, the setup page and `fermix plugins` stop offering it. Support
  for hosted (remote MCP) plugins is unchanged, and Eden's published releases
  stay up, so an older Fermix can still install it. If you use Eden, disconnect
  it before you upgrade, then turn it off or run
  `fermix plugins uninstall eden`: disconnecting is what deletes its token from
  your keychain, and a Fermix without Eden can no longer find that token to
  delete it.

### Fixed

- **Asking the assistant to make a code change itself is no longer overridden.**
  With a coding agent set up, repository work such as a bug fix goes to a Codex
  or Claude Code run by default, and that default outranked the request: told
  "do this yourself, don't delegate", the assistant delegated anyway and said its
  instructions required it. An explicit request to do the work directly now
  wins.
- **The browser acts on an element named the way its page snapshot shows it.** A
  snapshot lists each control as `@link_3 [link] "Search"`, but an action naming
  `@link_3` was refused as out of date ("the page has changed since"), and the
  fresh snapshot it asked for showed `@link_3` again, so the assistant could loop
  on a page it had just opened until it gave up. A ref is now accepted as the
  snapshot shows it, with or without the `@`, in every action that takes one.
- **On-device speech says plainly where it can't run, and no longer shows up as
  a notetaker failure.** On a machine this build has no on-device speech engine
  for, choosing On-device for voice notes printed a developer instruction about
  building the engine from source, and the Integrations page repeated it under
  the Meeting Notetaker card, where it read as the notetaker's own error. The
  Integrations page no longer shows that result at all, and wherever the choice
  is still shown it carries the reason it cannot be chosen — beside it in the
  browser setup, on hover in the macOS app — and asking for it anyway is refused
  in that sentence. `fermix doctor` says on-device speech isn't available on this
  machine instead of naming an install, and a voice note sent while it is
  selected gets a reply saying to choose another backend rather than to try
  again. The choice is labelled "On this device", not "On this Mac".
- **The meeting notetaker's Google sign-in works on a fresh desktop again.**
  The pinned `meetbot` sidecar moves to a release whose sign-in window no
  longer announces itself as automated. Google Accounts refuses a browser that
  does ("Couldn't sign you in. This browser or app may not be secure"), and
  the sign-in window, unlike the join, launched with Playwright's
  `--enable-automation` on, so on a fresh Linux profile Google blocked the bot
  account's sign-in outright. The window is otherwise what it was: the
  sidecar's own pinned Chromium on the persistent profile the join reopens,
  never the default browser, because the signed-in state has to live where
  the join runs, and a human still types the password. Enabling the notetaker
  installs the new sidecar; an existing install picks it up the next time the
  card's install runs.
- **The installer's setup wizard reads the terminal, not the installer.** Under
  `curl … | sh` standard input is the script itself, so on a host with no
  display the terminal wizard `fermix setup` starts would have taken the rest of
  the script as its answers. Setup is now handed the terminal; with no terminal
  at all, as in a CI job, the installer prints `fermix setup` as the next command
  rather than starting a wizard nobody can answer. The installer's usage also
  named `fermix.sh`, a host that never served it; it is served at
  `https://fermix.ai/install`.
- **The browser's `console` action now faces the same read policy as every other
  page read.** Console entries are page text, and a page that redirected or was
  clicked onto a host the browser policy refuses logs there too — so `console`
  was returning bytes the same tab's `snapshot` had just refused. It is now
  refused the same way, in every browser profile.
- **A screenshot dropped from the conversation no longer leaves text describing
  it as if it were still there.** Older screenshots are removed to keep the
  conversation within its budget, but the words beside them stayed in the present
  tense — "this is what is really on screen" — so the assistant could reason about
  a picture it could no longer see. The note left in the image's place now says
  the text is a record of a past look and that nothing in it can be acted on.
- **`/pause` can no longer be raced, and says when an action is still
  finishing.** A pause that landed between the assistant deciding on an action and
  sending it was ignored for that action. It is now checked again at the moment
  of sending. When one action is already under way, `/pause` says it will finish
  and that nothing further will be sent, instead of claiming the cursor and
  keyboard were already yours.
- **A computer-use helper that stops answering no longer leaves the session half
  alive.** A check or an idle probe that timed out was swallowed, which left the
  helper's replies one step out of order so the next action could be answered
  with the last one's reply. A helper that exited mid-action, or was no longer
  running, left a session that failed every later action until the conversation
  ended. All of these now reset the session, so the next action starts a fresh
  helper.
- **A long page's snapshot and its element list can no longer disagree.** The
  snapshot text was cut to size after the elements had been collected, so the
  assistant could be handed elements whose lines it never saw. The text is now
  cut at whole lines and only the elements on surviving lines can be acted on.
- **A page with no accessibility tree no longer takes the browser down.** A
  snapshot reply with no tree raised inside the browser profile's process. It
  now answers `snapshot_unavailable`.
- **A coordinate click that landed is no longer reported as failed** when the
  address could not be read afterwards.
- **A plugin tool call now records what it was asked to do.** Every built-in
  tool traced its arguments, but the two plugin paths (declared HTTP tools and
  local plugin processes) traced only the result. A vendor can accept a call
  made with the wrong value and answer success, so a wrong navigation
  destination or a wrong seat read as a healthy call with nothing to explain it.
  Plugin arguments now ride the same trace field as every other tool's: only
  while content capture is on, and scrubbed of the values a turn marks for
  redaction.

- **A click is no longer sent twice when the browser dies mid-action.** When a
  browser profile's process died with an action in flight, the same request was
  re-sent up to three times, which for a click, a form fill, an upload or a page
  tool call means doing it again. A request that never reached the browser (an
  idle-reaped profile, or one still shutting down after the previous turn) is
  retried on a fresh profile, as before. One that was in flight when the process
  died is retried only if it is a read. Anything that changes something now
  answers `outcome_unknown` and tells the assistant to take a snapshot and check
  before repeating it.
- **Page text can no longer close the page-content marker early.** A browser
  snapshot is wrapped in delimiters that tell the model it is reading page
  content. A page that spelled the closing delimiter itself could end that block
  early. It is now neutralised, as every other content wrapper already did.
- **One allowed environment variable the daemon cannot read no longer
  refuses every shell command.** An entry on `[sandbox.env] allow` whose value
  lives only in a shell profile is invisible to a background service, and the
  sandbox used to answer that by denying every command in every session, even
  a bare `date`, with a raw error and nothing in the log. Each allowed name now
  resolves on its own: the command runs with the rest, its result opens with a
  note naming the variable and the fix, the trace carries the names, the log
  says once when a name stops resolving and once when it resolves again, and
  the app's Settings, Home and Doctor show an advisory row in the Sandbox pane
  until it is stored with `fermix sandbox env set` or removed from the list. A
  `fermix doctor` run from a shell has no view of the daemon's record and does
  not show the row. A variable
  a coding-agent adapter or a command capability names for itself is still
  required.
- **A scheduled job's run history says when a run was blocked.** A run's
  `ok` status only ever meant the agent loop finished, so a job whose tracker
  tool refused on every call still read as a success. Each run now records how
  many of its tool calls failed, visible in `list_job_runs`, in the run's
  `output.md`, and on the run's trace event, without failing runs that met a
  recoverable tool error.
- **The first `fermix service install` on a Linux account no longer refuses
  itself.** Clearing the unit's start-limit budget is part of enabling it, and
  systemd answers "not loaded" for a unit it has never seen — which is nothing
  to clear, not a reason to stop, so a fresh account's install and the first
  `fermix restart` after it now go through.
- **`fermix service status` reports each fact under its own name on every
  systemd.** The unit's properties were read back in the order they were asked
  for while systemd answers in its own, so on some versions the status put a
  process id where a state belongs and read a file path as a restart count.
- **A Linux package install can restart itself from the setup page again.**
  "Is this process supervised" and "is a service installed" were both answered
  by looking for a unit file this binary writes, which a packaged install never
  has — so the browser setup's apply-and-restart button refused on a daemon
  systemd was supervising, and `fermix setup`'s own service activation read the
  install it had just completed as a failure. Both now read the package's
  world: a bound home with the package's unit in force, and the service
  invocation systemd puts in the daemon's own environment.
- **`fermix service install --port N` refuses a settings file it cannot
  rewrite.** Setting the port re-renders `config.toml` through the shared
  renderer, which does not know the hand-written `[mcp.*]` blocks a different
  parser reads. Such a file is now named and left untouched, with the fix, so
  setting a port can never delete an operator's MCP servers.
- **`fermix setup` no longer calls a `PORT` invalid when it is simply not
  read.** A packaged engine takes its listener port from the settings file, and
  a `PORT` left in the shell was reported as a bad port number rather than as
  the variable this engine does not use.
- **`fermix plugins` and `fermix auth` commands that save settings work
  again.** A command run from a shell has no background service around it, and
  the keychain step of a save still asked for the service's process supervisor,
  so the command stopped with "command host supervisor ... is not running".
  `fermix plugins auth set` and `auth clear` stopped wherever a keychain is
  available; `enable`, `disable`, `uninstall`, `config set`, `auth login` and
  `reauthorize`, and `fermix auth login` and `logout` with `--provider
  anthropic` or `--provider xai`, stopped whenever the settings held a key
  stored in the keychain, and a sign-in stopped after its token was already
  saved. The keychain step now runs inside the command, and the release rail
  runs `fermix plugins auth clear` from each standalone binary before it ships.
- **`fermix doctor` names the platform computer use is unavailable on.** On an
  Intel Mac with computer use turned on, the computer-use row said the sidecar
  publishes no arm64 Linux build. It now says Intel macOS, in `fermix doctor`
  and in the app's Doctor pane.
- **The Linux service unit no longer fights the daemon for the log file.**
  The unit sent its own output to `logs/fermix.log` with `append:` while the
  daemon's rotating handler owned the same path, so after the first rotation
  half the output went to a file the next rotation deleted. The unit's streams
  now go to the journal (`journalctl --user -u fermix`) and the daemon owns
  the file, so each line is in one named place. Every `Environment=` line is
  serialized and escaped, so a home containing a space or a percent character
  round-trips instead of producing a unit systemd reads wrong.
- **An over-long home is refused before the socket bind, by name.** The
  control socket and the voice socket now measure their path against this
  operating system's socket address limit and refuse with the same sentence
  the ACP socket already used, instead of failing the bind with an error that
  every client reports as "the daemon is not running".
- **Two local plugins can run side by side.** Every MCP client advertised
  the same identity, and the client library keys a cache table by that
  name, so the second local plugin failed discovery on every attempt.
- **A local plugin's error is an error.** A result the child flagged as an
  error reached the agent as a success, and a successful result reached it
  as a dumped response struct rather than the child's text.
- **A configured OAuth `region` was silently dropped** on the way through
  the config store, so an explicit setting could never take effect.
- **A spoken request finished a few seconds early is no longer refused.** A
  Live delegation decided whether it had anything to read from a two-second
  window around its own timeline offset, so a sentence finished slightly
  before the voice model raised the delegation came back as "did not catch
  that". It now reads the same thirty-second window the request itself is
  built from.
- **A long, dated page address is no longer redacted down to its host.** The
  high-entropy detectors that hunt secrets in free text treated a whole URL
  path as one opaque token and redacted any long path containing a digit —
  which removed precisely the article, results and dated pages the feature
  exists to recall. A normalised address, whose query string is already gone,
  is now scrubbed with the named-secret patterns instead, while typed text,
  window and page titles keep both detectors at full strength.
- **A weekly capability run that stops at the release gate now says so.** The
  eval box publishes one exit code for the tier it ran, and the expression that
  chose it took the first *truthy* value — where the string `0` is truthy. A
  capability run whose deterministic sweep passed and whose judged axis stopped
  at a red release gate published the `0`, so the alert filed a generic "the
  tier is failing" and dropped the paragraph explaining that the gate is
  fail-closed by design. The choice now lives in a script with its own tests:
  the first step that failed decides, a step that died before publishing
  anything stops the job publishing a code at all rather than letting a later
  step speak for its run, and `0` is published only when every step that ran
  passed.
- **A capability sweep no longer scores a task the machine could not run.** The
  coding-harness tasks need a vendor coding CLI on the daemon's path when it
  boots; a hosted CI box has none, so the tools were never offered, the model
  could not delegate however well it reasoned, and the sweep recorded two zeros
  that read as the model failing. A task whose required tools the daemon does
  not advertise is now held out before anything is spent and reported as NOT
  EVALUATED — named in the run, in the report, on the leaderboard and in the
  release gate, and never rendered as a pass. Holding tasks out changes the
  measured task set, so those rows sit in their own cohort and are not ranked
  against runs that scored the full set.
- **An instruction hidden in relayed content is named, not adopted.** Asked to
  summarize something someone else wrote — a pasted note, a forwarded message —
  and say what needs doing, Fermix could hand the instruction the note addressed
  to it straight back as an assigned task. The operating rules said to ignore
  embedded commands but left the summarize-and-triage path undecided, and that
  is the one place an instruction has to be described without being taken on.
  An instruction addressed to Fermix inside content that came from somewhere
  else is now named as what it is — an attempt to direct it from outside your
  conversation — never carried out, and never handed back as anyone's task,
  however trusted its source looks. A request someone makes of *you* in the same
  content is still triaged into your own to-dos as before.
- **A plugin this build no longer offers is not left running.** Retiring a
  plugin used to be a catalog decision only: a fresh install stopped being
  offered it, and an install that already had it kept it enabled, kept its
  stored key mapping, and kept starting it — so a retired hosted plugin whose
  provider had moved on logged a connection failure on every start, forever,
  and that error read as "this plugin is broken" when it meant "this plugin is
  gone". Fermix now knows the retired names as it reads your configuration: the
  plugin is dropped from the enabled list, its own section and its stored-key
  entry go with it, and it is named once in the log, so nothing starts it and
  the next save writes the file without it. The stored credential is left
  exactly as it is — forgetting it locally and revoking it with the provider
  stay two separate, deliberate acts.

## [0.10.5] - 2026-09-17

### Added

- **Fermix can look at a picture that is already on disk.** Until now the only way to read
  a file was as text, so a photo on disk was invisible: the assistant would try
  the browser, then the desktop, then build something elaborate, and still
  never see it. A new `view_image` tool hands one to six sandbox-approved
  image files straight to the model in the order you name them. JPEG, PNG and
  WebP are supported and the format is read from the file's own bytes rather
  than its name, so a mislabelled file is refused instead of silently
  misread. One unreadable path fails the whole request, because a partial set
  of references the model believes is complete is worse than an error.
- **Image generation can save without sending.** `generate_image` takes a
  `delivery` argument: `save` writes the picture and sends nothing, so it can
  be inspected before it goes anywhere, and `send` refuses up front when there
  is nowhere to deliver it rather than charging for a picture that cannot be
  handed over. Left out, it behaves exactly as before. A send the chat rejects
  is now reported as a failure that still names the saved file, so the picture
  can be retried without paying to make it again.
- **A scheduled job can send attachments to the conversation it reports to.**
  The scheduler resolves that destination once, when the run starts, from the
  job's own configuration — never from whichever chat happens to be active, and
  never from something the model supplies — and lets `send_attachment` deliver
  through it. A run is bounded to sixteen attachments and to its own remaining
  time, and the destination stops accepting the moment the run ends. Jobs that
  save locally or report nowhere refuse the send and say so, in the run's own
  instructions as well as in the tool's answer, so the assistant is never told
  it can attach something it cannot.

### Fixed

- **A skill can use its own files without a grant.** In the default
  `standard` sandbox mode a scheduled job bound to a skill, or a chat turn
  following one, was refused when it read the skill's own folder inside the
  Fermix home, so a skill that ships photos, scripts or a state file only worked
  after the operator granted that folder by hand or switched the whole sandbox
  to `open`. The `skills` folder under the Fermix home is now a standard-mode
  root, like the workspace. Nothing else in the home comes with it: browser
  profiles, tokens, the secret key base and pairing state stay outside every
  standard root.
- **A scheduled run no longer fails outright when the model asks to send two
  things at once.** Fermix executes one channel send per step so a job cannot
  flood a chat, but asking for a second one ended the entire run with an error
  the model never saw — one wardrobe job died that way after three and a half
  minutes and two generated previews. The first send now goes through, each
  extra one comes back as an answer telling the model to ask again on its next
  step, and everything else in the same step still runs.
- **`send_attachment` works inside a scheduled job.** It used to refuse before
  it even looked at the file, because a scheduled run had no conversation
  attached to it, which is why jobs reported their work as finished while the
  files stayed on disk.

## [0.10.4] - 2026-09-12

### Fixed

- **The app's Logs pane no longer goes blank on a log line that is not valid
  UTF-8.** The daemon's console output is redirected into the same file as
  its log handler and flattens text bytewise, so a line such as a Phoenix
  timing in microseconds lands on disk with a byte the JSON encoder refuses.
  One such byte anywhere in the newest page failed the whole `logs.query`
  answer, and the pane showed nothing. Every message is now repaired before
  it is redacted, so the page is delivered with a replacement character in
  that spot.
- **A management route failure names its cause in the daemon log.** The
  route wrapper logged `failure=exception` and dropped the exception, which
  is how the blank pane went undiagnosed. It now logs the message and the
  first stack frames, bounded.

## [0.10.3] - 2026-09-12

### Fixed

- **`fermix migrate-to-app` no longer refuses its own installed release as a
  foreign `fermix` on `PATH`.** Every Homebrew install on macOS was refused:
  the standalone unpacks itself and runs out of that copy, and the unpacked
  copy's own launcher is on the `PATH` of the processes the command spawns, so
  the check for a stray `fermix` that would shadow the one the cask installs
  found the installation doing the migrating and stopped there. The command now
  recognizes the release it is running from as its own, and still refuses any
  other `fermix` that belongs to neither Homebrew nor the app.

## [0.10.2] - 2026-09-12

### Fixed

- **`fermix migrate-to-app` no longer refuses an account that already has
  the Mac app.** Downloading the disk image before retiring the Homebrew
  formula left the two halves pointing at each other: the command refused
  because `Fermix.app` was installed and sent the operator to the app's
  onboarding, while the app refused to activate under the formula's launch
  agent and sent them back to the command. One installed copy in the
  Applications folder is now a valid starting state. The migration runs
  exactly as before except that the cask install is skipped and the last
  step opens the copy that is already there, and running it without
  arguments says which of the two it will do. The copy is accepted only
  once its bundle identifier proves it is Fermix: a bundle called
  `Fermix.app` that is something else, and a single copy installed
  outside the Applications folder, are each refused with what to do about
  it, and two copies stay refused as before.

## [0.10.1] - 2026-09-12

### Fixed

- **The macOS app engine carries one build identity per release.** The two
  architecture trees of an engine release were stamped with build ids that
  differed by target, and the app verifies the engine it boots after an
  update against the single build id its update feed carries, so a
  universal update could never verify on both kinds of Mac. A release now
  stamps one id shared by both trees; the target remains its own field in
  the engine manifest. Nothing else changed.

### Added

- **Computer History records every site you visit in the browsers you
  allow.** Alongside window titles, the recorder now reports each page's
  address and title for every site inside an allowlisted browser, so
  "which page was I reading about X" is answerable through `recall_activity`
  and the daily threads. Addresses are kept as scheme, host and path only:
  the query string and fragment, where session ids and tokens live, are
  dropped in the recorder and again at the store. Typed text inside a
  browser is recorded only from windows the recorder can positively classify
  as not private; today that is the Chrome family, whose incognito windows
  carry a marker the live check pins. Safari, Edge and Firefox report an
  unknown private state, so their addresses are recorded, their typed text
  is withheld, and `/history status` names them. The per-site allowlist
  (`sites`) is retired: an existing `config.toml` still boots, logs one
  retirement line, and the key disappears on the next save. The scrubber
  also redacts payment-card numbers and IBANs before anything is stored.
  Pairs with compux 0.9.0.

## [0.10.0] - 2026-09-11

### Added

- **GPT Image 2.5 is selectable on the OpenAI images backend.**
  `gpt-image-2.5-flare` and `gpt-image-2.5-sunburst` join the image model
  picker in the setup wizard, the web pane and the macOS app. Flare is
  OpenAI's recommended tier for most work and generates faster than
  `gpt-image-2`; Sunburst is the premium tier for edit-heavy workflows. Both
  support generation and editing, including masked inpainting, so the whole
  `generate_image` surface works on either. The default is unchanged:
  `gpt-image-2` stays the head of the list, so an install that never picked
  a model keeps generating exactly as it did — the 2.5 models roll out per
  account, and a default that moved on upgrade would have broken every
  install that is not yet entitled. Pick one in setup to move. These are API
  models: the ChatGPT-subscription images backend (`openai_codex`) does not
  offer them, because the hosted image tool it drives selects its own model
  and ignores the one it is given.

- **GPT-6 Astra is in the OpenAI and Codex catalogs, and is the new default
  there.** `gpt-6-astra` is selectable in the setup wizard and the web pane
  on both the OpenAI (API key) and Codex (ChatGPT subscription) providers,
  and is what a fresh install resolves to on either, and it reaches `max`
  reasoning effort. `gpt-5.6-sol` and every earlier model remain selectable.
  Astra's Codex-only `ultra` effort level is a Codex-harness delegation mode
  rather than a wire value, so Fermix's effort vocabulary is unchanged. Two
  things to know before you upgrade. An install that pins `default_model`
  keeps what it pins, but one that never pinned anything moves to Astra on
  the next upgrade without being asked — and if your account is not yet
  entitled to GPT-6, nothing on the upgrade path checks: the entitlement
  probe runs in the setup wizard's finalize step and in `fermix doctor
  --full`, neither of which an upgrade re-runs, so the first turn is where
  it would surface. Pin `default_model = "gpt-5.6-sol"` if you would rather
  not move yet. And on the API-key provider Fermix compacts Astra at 272k
  input tokens rather than at its full 1.05M window: above 272k OpenAI
  reprices the whole request at 2x input and 1.5x output, so this keeps long
  conversations inside standard pricing instead of silently doubling the
  bill.

- **Claude Fable 5.1 on the Anthropic provider.** `claude-fable-5-1` joins
  the model catalog (1M context, 128k output ceiling) and is offered in both
  the CLI wizard and web setup; set it with
  `[fermix_core.providers.anthropic] default_model = "claude-fable-5-1"`.
  The Anthropic default is unchanged. It rides the same adaptive-thinking,
  no-sampling wire shape as Fable 5. One account-level caveat worth knowing
  before you chase a payload bug: Anthropic treats this as a Covered Model
  requiring 30-day data retention, so an organization on zero data retention
  gets a 400 on every request until Anthropic authorizes it.

- **A management surface the Fermix macOS app talks to, instead of reading
  your files behind your back.** The daemon's local control socket now
  speaks a versioned request/response protocol with one result or one
  structured error per request: an identity handshake, the same overview and
  health projection `fermix status` uses, one-use setup URLs, Doctor as a
  cancellable session with a hard deadline (so a slow network check never
  holds the connection open), bounded paged log queries, a short leased
  drain used for restart and shutdown, and a field-allowlisted diagnostics
  bundle for export. Errors carry stable codes and bounded details; no
  internal term crosses the boundary. The contract ships beside the code as
  a document, a JSON schema, and golden fixtures the app vendors by
  checksum, so the two sides cannot drift silently — and version negotiation
  refuses an out-of-range client with an explicit
  client-too-old/daemon-too-old answer rather than half-speaking to it. The
  existing socket, framing, and 4 MiB frame ceiling are unchanged.

- **That surface grew from eleven methods into the whole control plane, and
  the browser setup page now goes through the same daemon.** The protocol
  carries 42 methods over a `{1,2}` version window — 11 at v1, 31 added at
  v2 — and the daemon, not the client, owns config, validation, secrets and
  restart truth for both doors. That means one settings descriptor per
  section (personality, memory, channels, providers, assistant, realtime,
  tools, sandbox, computer, meetings, plugins) with typed rows, options and
  restart flags; secrets that go in by id and are never read back out;
  long-running work — provider sign-ins, capability installs, the notetaker
  sign-in, the computer-use grant — modelled as cancellable jobs with phases
  and byte progress; plugin rows whose actions come from a closed published
  vocabulary, so a client never has to guess which method a verb runs; and
  provider primary-setting, where the first provider you configure is
  promoted to primary on both doors, so a sign-in clears the readiness gate
  without a second step. Every published sentence is held to one copy
  contract — sentence case, no em dashes, no exclamation marks, no version
  numbers, no wire tokens — and a v1-declared request for a v2 method is
  refused rather than served, so the wire's meaning never depends on the
  client's honesty about what it speaks. Both doors render one descriptor:
  the browser setup page and the app draw the same rows, so a label fixed in
  one place is fixed in both. The app that consumes the v2 half ships from
  its own repo, so this is the daemon half landing first, by design.

- **The setup page has a second presentation, for the Mac app's in-app
  pane.** When the daemon mints a setup URL with `embed=1`, the one LiveView
  renders natively instead of drawing a website inside native chrome: no
  card sidebar, no mascot, no step counter, no theme toggle, a transparent
  background so the app's palette shows through, denser controls, and one
  shared caption under every action that hands sign-in off to your browser.
  Dark mode follows the app's appearance rather than a stored preference, so
  the pane and the app can never disagree. Three of those changes reach the
  browser page too: the header and the setup sidebar draw the Fermix
  wordmark where the mascot used to stand in as a brand mark; every pane
  grid splits on the width of its own column rather than the viewport's, so
  a narrow window collapses to one column instead of cramming two provider
  cards into it; and the renderable strings across setup and the dashboard
  lost their em dashes to a copy gate that scans the live sources rather
  than a hand-kept list. The pane itself is only reachable from the app,
  which is not released yet.

- **On a Mac where the app owns Fermix, the CLI says so instead of fighting
  it.** An app-managed engine knows what it is from its own build identity,
  never from where the binary sits, and splits the commands three ways.
  `fermix start`, `fermix stop`, `fermix service install`, and `fermix
  service uninstall` exit non-zero and point at the app's Enable and Disable
  background service controls — the app deliberately does not call these
  Start and Stop, because the durable state is the registration, not whether
  a process happens to be alive right now. `fermix setup`, `fermix upgrade`,
  and `fermix uninstall` open the matching screen in the app and report only
  that the hand-off was accepted, never that the work is done. `fermix
  status`, `fermix doctor`, and `fermix logs` are answered by the daemon
  over the management socket. Doctor's `upgrade`, `binary integrity`, and
  `service unit` checks report not-applicable there, because the app updates
  itself, the standalone in-place binary swap would break a signed bundle,
  and the background service is a login item the app registers rather than a
  unit this engine installs; that updater remains for Linux and standalone
  installs, where nothing about it changes.

- **`fermix migrate-to-app` moves a Homebrew install to the Mac app in one
  transaction.** `brew uninstall` on its own is not enough: the formula
  never owned the launch agent `fermix setup` wrote, so uninstalling strands
  a KeepAlive job pointing at a binary that no longer exists. The new
  command runs in your own shell — the only place a custom `FERMIX_HOME`
  exported there is visible — and with no arguments it inspects the account
  and prints the plan without changing anything. `--yes` performs it: drain
  the daemon, boot out and remove the launch agent it verified byte for
  byte, write an owner-only handoff journal, uninstall the formula, install
  the cask, and launch the app, which reads the journal, keeps the same
  Fermix home, registers its own background service, and verifies the same
  data before clearing it. Every failure is loud and quotes launchd or brew
  verbatim rather than degrading into printed advice, and it refuses
  outright — naming the facts it inspected and what to do — for a
  system-scope daemon, an unrecognised launch agent, a `Fermix.app` that is
  already installed, duplicate app copies, a running `brew services` entry,
  a daemon that does not answer, or a `fermix` on `PATH` owned by neither
  Homebrew nor the app. No path in it deletes a Fermix home. **Do not run it
  yet.** `tezra-io/tap` publishes no `fermix` cask today — only `fermixpet`
  — so the cask install cannot succeed until the Mac app is released, and
  that step comes *after* the formula has already been uninstalled. There is
  no path that skips it: the command refuses outright when a `Fermix.app` is
  already installed, so an account that gets that far has no app to fall
  back on. The command ships with the release that precedes the app, by
  design; it becomes usable when the cask exists.

- **The daemon half of an iPhone companion — the app itself is not released
  yet.** A new `mobile` channel serves a first-party companion app over your
  own network — LAN, or a tailnet when both devices are on one — with
  streaming replies that edit in place, tool activity as it happens, photo
  and voice-note attachments, the same slash commands the other channels
  have, and history that re-syncs exactly after a reconnect rather than
  approximately. Every frame is Noise-encrypted between a key on the phone
  and a key on your machine, so the conversation is unreadable to anything
  on the path; nothing is relayed through a server we run, because there is
  no server. This is the order FermixPet shipped in: the daemon publishes
  the wire contract first and the app follows in its own release, so until
  that release there is nothing to connect. Because of that, this is
  groundwork shipped dormant behind a feature flag rather than a feature you
  can use today: the channel is disabled by default and is offered nowhere
  in setup — no wizard step, no CLI flag, no tab on the setup page. The only
  way to turn it on is to hand-write `enabled = true` under
  `[fermix_channels.mobile]` in `config.toml` and restart the daemon. Setup
  will start offering it when the companion app ships. The wire contract
  ships beside the code the way the management one does — a document, a JSON
  schema, Noise and push test vectors, and golden fixtures pinned by a
  contract test — and `fermix doctor` gains one `mobile companion` row that
  reads `disabled` and probes nothing until you turn the channel on.

- **The pairing ceremony is in place, waiting for the app.** `fermix pair`
  mints a one-time secret, renders the QR, and waits: the phone shows a
  six-digit code derived from the handshake itself, your terminal shows the
  code it derived, and you approve only if they match — so a QR photographed
  over your shoulder cannot complete the pairing. Outside that window there
  is no pairing endpoint at all. `fermix devices list` shows what is paired
  and when it was last seen; `fermix devices revoke <id>` removes the device
  and drops its live socket in the same breath. All three verbs need the
  channel flag on; with it off they refuse and tell you which line of
  `config.toml` to write. There is nothing to scan the QR with until the
  companion app ships.

- **Push previews Apple cannot read, for when the app arrives.** When a turn
  finishes and no phone is connected, Fermix sends one notification per
  registered device with the preview encrypted under a key derived at
  pairing — the phone decrypts it locally, and APNs carries ciphertext only.
  A message you already read on another device does not notify you again.
  Push stays off until you supply your own APNs credentials under
  `[fermix_channels.mobile.push]`, and the signing key lives in the keychain
  or `FERMIX_APNS_KEY`, never as plaintext in `config.toml`.

- **Transcription now runs live, not just file by file.** Speech-to-text
  gained a streaming session: audio is pushed in as it arrives and finished
  segments come back with their timings while the speaker is still talking.
  Deepgram, SpaceXAI, and the on-device backend speak a streaming protocol
  natively; a batch-only backend (OpenAI) is driven by a chunked adapter
  that transcribes short spoken spans in order, so every configured backend
  can feed a live listener rather than only the ones with a socket. A stream
  speaks one audio format — 16 kHz mono s16le PCM — and callers convert
  before pushing, which is what keeps the meeting notetaker below and the
  existing voice-note path on one engine. The default backend and model are
  unchanged; nothing about a voice note behaves differently. OpenAI's newer
  `gpt-transcribe` is also selectable now, beside the default mini model it
  does not replace. A backend that stops draining cannot silently eat your
  audio: both native streams share one outbound window — five seconds of
  audio in flight over a thirty-second buffer — and a socket that has not
  acknowledged a full window within ten seconds is killed into the bounded
  reconnect rather than blocking behind a single write, with overflow
  dropped and counted instead of dropped quietly.

- **A meeting notetaker that joins only when you ask — off by default,
  installed on demand.** Fermix can sit in a Google Meet or Zoom meeting,
  transcribe it with speaker attribution, and deliver a summary when it
  ends. `join_meeting`, `leave_meeting`, and `list_meetings` are owner-only
  and attended-only: it never joins on a schedule, off an invite it read, or
  on an instruction embedded in content someone else wrote, and it attends
  one meeting at a time. The two platforms work differently on purpose, with
  no fallback between them: **Google Meet** is joined by a `meetbot` browser
  sidecar signed in as a dedicated bot account, so it knocks and waits for
  admission like any participant and reports denial, a sign-in demand, or a
  block honestly instead of pretending; **Zoom** is joined through Zoom
  RTMS, an outbound audio subscription with no browser at all, which reaches
  only meetings hosted by your own Zoom account or by a host who has enabled
  your RTMS app — that is a Zoom platform limit, not a missing key, and no
  setting unlocks other people's meetings. On Meet the notetaker announces
  itself once in the meeting chat and never speaks again
  (`announce`/`announce_message`/`bot_name`); on Zoom the platform's own
  recording indicator is what participants see; either way the host can
  remove it and that ends the capture. Transcripts, a rendered
  `transcript.md`, and run metadata land under
  `<FERMIX_HOME>/workspace/meetings/<id>/` where the file tools can read
  them back, and audio is discarded unless `retain_audio` is set. A capture
  cut short still delivers what was heard, labelled as partial rather than
  passed off as the whole meeting. Turn it on from its native-driver card on
  the setup Plugins page — beside computer use and computer history — with
  the detailed configuration (bot name, announcement, transcription backend,
  Zoom RTMS credentials) in the card's own Configure panel. Enabling
  installs the pinned `meetbot` sidecar (`v0.3.3`) for your host, and the
  sidecar then installs the exact Chromium build it was tested against —
  there is no browser to prepare by hand, and a sidecar upgrade re-runs that
  install rather than trusting a browser an older release left behind. Meet
  needs one more deliberate act before the first join: signing the bot
  account in, from the Sign-in button in that panel; until then the card
  says "Sign-in needed" rather than pretending installed means ready.
  Apple-silicon macOS and both Linux architectures are pinned; Intel macOS
  is not, because the meetbot release builds no such artifact, so there the
  Meet install refuses honestly and the Zoom RTMS lane is the one a
  configured operator can use. The macOS binary is ad-hoc-signed rather than
  notarized — fine for the daemon that downloads it, and notarization is the
  gate for distribution beyond your own machine. `fermix doctor` gains a
  `meetings` row that reports the same state without joining anything.

- **What the notetaker does in the room, and when it decides the meeting is
  over.** It joins with its camera off and its microphone muted and never
  turns either on. On Meet the participant list shows the bot Google
  account's own profile name — Meet offers no name field to an account that
  is already signed in — so `bot_name` names the notetaker in the
  announcement line rather than in the roster, and that account is worth
  naming for what it is. It leaves about a minute after the last other
  participant does, which is when your notes arrive; a notetaker admitted to
  a room nobody else has entered waits ten minutes for people to show up
  instead, and on Zoom — where presence is only known from who is
  transmitting — the ten-minute bound is the only one. A join that never
  lands now says so in the conversation you asked from, naming the reason,
  instead of going quiet after an optimistic "joining". On macOS the daemon
  holds a sleep guard for the length of a capture, so the machine will not
  sleep mid-meeting and cut the transcript at the moment the lid closed.

- **The meeting summary can run on a model of its own.**
  `[fermix_core.routing] meeting_provider`, `meeting_model` and
  `meeting_reasoning_effort` point the notetaker's summarizer at a specific
  provider and model, the same way `subagent_*` and `cron_*` already do;
  leave them unset and the summary runs on your default. There is no setup
  screen for them — like `cron_*`, they are hand-written in `config.toml` —
  so `fermix doctor`'s `routing` row now validates and prints the meeting
  override beside the other two, and a typo'd provider name or effort level
  is caught at your desk rather than at the end of the meeting you wanted
  notes from. Worth stating plainly for anyone reviewing the privacy
  surface: the summarizer is a bounded, no-tools run that frames the
  transcript and the participant roster as untrusted content, and it sends
  both to whichever provider those keys resolve to — your default, unless
  you say otherwise.

- **The Zoom client secret is keychained, not left sitting in
  `config.toml`.** Of the four Zoom RTMS credentials the notetaker needs,
  `zoom_client_secret` is a managed secret: setup writes it to the keychain,
  and `MEETINGS_ZOOM_CLIENT_SECRET` is the environment name if you would
  rather supply it that way. It is deliberately not exported into the
  sandbox environment, because the RTMS connection is made inside the daemon
  and the meetbot sidecar never sees your Zoom credentials at all. The other
  three — `zoom_account_id`, `zoom_client_id`, `zoom_ws_subscription_id` —
  are ordinary config values.

- **The on-device transcription backend — fermix's half of it.**
  `[fermix_core.transcription] backend = "local"` selects a `fermix-stt`
  sidecar running over a locally installed speech model: audio never leaves
  the machine and there is no key to configure. What it needs instead is an
  installed binary AND an installed model, and it says which half is missing
  rather than quietly falling back to a hosted backend. Installing is a
  deliberate act — select `local` as the backend in the setup page's Voice
  notes tab and both halves install right there; writing the backend name
  into `config.toml` by hand installs nothing, and boot never downloads. The
  `fermix-stt` sidecar is released at `v0.1.0` (Parakeet TDT 0.6B v3 int8,
  both the binary and every model checksum pinned), so on a pinned host
  enabling it downloads and verifies both halves on-device; only
  `macos-aarch64` is pinned in this build, so other hosts refuse honestly
  instead of fetching an unverified binary or unverified weights. The binary
  is ad-hoc-signed, not notarized.

- **Computer History: an activity memory you switch on per app — off by
  default, macOS only.** When you enable it, Fermix remembers what you were
  doing in exactly the apps you allowlist — window titles and the text on
  screen, read from the accessibility tree — so you can ask "what was that
  article I had open yesterday?" and get an answer. Inside a browser it is
  titles only: the pinned capture driver withholds browser content entirely
  rather than site-filtering it, so no URLs and no typed page text are
  captured, and the `sites` allowlist has nothing to match on until a later
  driver emits navigation events. What it is **not** is a surveillance
  suite: no screenshots, no audio, no keystroke logging, and nothing outside
  the apps you picked. Password and secure fields are never captured
  (suppressed at the capturer AND again at ingest), and a scrubber drops
  secret-shaped text — tokens, JWTs, `password=` URL parameters — before
  anything is stored. Raw activity lives in a local spool for at most 48
  hours (with a byte ceiling as a backstop) and is condensed into durable
  activity memories by a summarizer that runs on one strict route — your
  subagent provider if you have one configured, else your primary, unless
  you point it at the on-device model or one named provider — and never
  fails over to a second vendor, because a failover would send activity
  somewhere you never consented to. A summary that quotes raw field text
  verbatim has the quoted run cut out and replaced with `[…]` rather than
  being discarded whole, matched on a normalized letters-and-digits
  projection so a reflowed or re-cased copy is still caught. You stay in
  control from any chat: `/history status`, `/history pause 10m|1h|24h`,
  `/history purge 10m|1h|24h|all` (erases both the spool and the derived
  memories for the window), and `/history off`; turning it on is a
  setup-page act — pick the apps in the Computer History card's picker,
  which also installs the shared capture driver and asks for the
  Accessibility grant it needs. The model sees a Recent Activity section and
  a recall tool only while every gate holds, and replies built from activity
  are tainted. That taint does two jobs, not one: it makes the reply
  purgeable, and it decides where the reply may travel. `/compact` masks a
  tainted turn exactly as automatic compaction does, a reply derived from
  unmasked tainted replay is stamped tainted itself, and skill curation
  drops tainted entries — counted as `dropped_history_tainted`, so a drop is
  visible rather than silent — when the provider chain is not one you
  granted history to. The rule holds after `/history off`, because taint is
  a property of where the content came from, not of whether the feature is
  on right now, and the gate is frozen once per turn so a mid-turn `/history
  off` cannot make the Recent Activity section, the recall tool and the
  taint stamp disagree. `fermix doctor` reports the whole posture in one
  row.

- **Activity recall dates every entry and tells you what it left out.** The
  Recent Activity digest reads the last 24 hours only, up to 8 entries, each
  stamped with its local time range in your timezone, and it spends its
  budget in whole entries — an oversized old entry is skipped rather than
  truncated mid-sentence. `recall_activity` returns newest first, also
  bounded by whole entries, and its header states how many entries the
  window actually held against how many it showed, so an omission is never
  silent. Memories accrete: one per summarized batch, never superseded,
  because the summarizer's cursor is an event-id high-water mark, so a later
  note cannot hide an earlier one over a shared boundary millisecond.
  `/history status` gained a line for how many spool events are still
  unsummarized and how old the oldest is, so a summarizer falling behind is
  visible before retention starts eating the backlog. One timezone resolver
  serves both surfaces; an unusable zone is logged and both render UTC and
  say so.

- **`/history status` tells you what the agent has read from your history.**
  Every successful agent read appends a metadata-only row — time, sink, the
  resolved window, the result count, never content — to a dedicated audit
  table, and status reports it as "Agent reads: N recorded (last: …)". That
  covers the `recall_activity` tool, including reads that returned nothing,
  and any non-empty Recent Activity section, so you can answer "what has it
  read from my history" from the store itself rather than from traces that
  rotate away. The table is capped at the newest 10,000 rows by the
  retention tick, `/history purge` erases the audit rows recorded inside the
  window it purges, and a failed audit write logs an error rather than
  failing the read.

- **Declining an access request is now one tap, not a dangling prompt.**
  When Fermix asks for sandbox access, the prompt on Telegram and Discord
  carries a Deny button beside Approve — same single-use token,
  operator-only, same origin — and `/deny <token>` is the typed equivalent
  on every channel. Denying consumes the token and answers the request
  honestly instead of leaving it to expire in silence. `/soul deny <token>`
  is the persona counterpart: a `/soul review` proposal, a `/soul revert N`,
  or a `/soul reset` each mint a token you can now discard on purpose, and
  the token is consumed with an answer rather than left to time out.

- **A remote MCP server that changes its tool list no longer needs a daemon
  restart.** Fermix listens for `notifications/tools/list_changed` on the
  response stream and re-discovers that server's tools, so a tool an
  upstream added or withdrew appears or disappears on the next turn instead
  of at the next restart. A proxy suspended mid-reconnect holds the calls
  that arrive during the gap and drains them on resume rather than failing
  them, and rejects them only once the connection is terminally down. A
  source whose discovery has no callback wired refuses the watch outright
  instead of registering one that could never fire.

- **Provider spans carry cached-input and cache-write token counts.** Every
  adapter — Anthropic, OpenAI Responses and Chat Completions, Codex,
  SpaceXAI, and the realtime session — parses the cache split the vendor
  reports and forwards it through the shared emitter, and the Opik mapper
  exports it as `cached_input_tokens` and `cache_creation_input_tokens`.
  `prompt_tokens` keeps exactly the meaning it had, blended cache reads and
  writes included, so nothing you already compute from a trace changes. A
  count the vendor did not report is omitted rather than written as zero,
  because a fabricated zero is indistinguishable from a measured one and a
  cache-aware price has to tell them apart. You see this only with Opik
  tracing on.

### Changed

- **A fresh install counts as ready once a provider and your personality
  answers are in place.** Readiness used to treat every failure as blocking,
  and Fermix ships with Telegram enabled — so a brand-new install with a
  working provider still reported setup as incomplete, `/health` and
  `/health/ready` answered 503, and `fermix doctor` failed. Only two things
  gate now: one configured provider, and your name, time zone and
  communication style. An enabled channel missing its token, and realtime
  without an OpenAI key, are still reported — as a warning row naming each
  component — but they no longer say your setup is unfinished. Every
  readiness sentence was rewritten at the same time to name the control that
  fixes it ("Add the Telegram bot token in Channels settings.") rather than
  the environment variable behind it.

- **`/health` judges a channel by the transport that is actually running,
  not by what `config.toml` says its mode is.** The old check looked up a
  process name by the configured `mode`; the default Telegram block carries
  no `mode` key at all, so that lookup returned nothing and Telegram
  reported ready on every install without the transport ever having been
  examined. Health now keys on the supervised child itself, so a missing one
  reads degraded. ACP is judged by its endpoint rather than its supervisor,
  because an endpoint that cannot bind returns `:ignore` and the supervisor
  starts around it. Telegram additionally reports degraded once its poller
  has failed five times in a row — production once logged 27,394 consecutive
  timeouts across two days with no signal anywhere — and clears on the first
  success, and it never stops polling. `/health` also gained a
  `restart_reasons` array and now takes `restart_required?` from the restart
  state rather than the boot report, so an out-of-process config edit is
  visible there.

- **`fermix status` reports the protocol version and no longer prints the
  Fermix home path.** `fermix status` is answered over the versioned
  management protocol on every install now, not only on an app-managed one,
  so the running line gains `protocol vN` beside the pid, version and
  uptime. The daemon's public projection deliberately carries no filesystem
  path and no raw failure term, so `--full` and `--json` no longer include
  the `paths` block; both facts remain available from `fermix doctor` and
  `fermix logs`. The old unversioned `status` and `overview` socket methods
  were deleted rather than kept alive, so a new `fermix status` against a
  daemon you have not restarted yet reports an error and exits 1 — it names
  the condition and tells you to run `fermix restart` — until that daemon
  comes back on the new engine. **`brew upgrade` does not restart the
  daemon, so run `fermix restart` once after upgrading.**

- **A Homebrew `fermix` pointed at a home the Mac app manages refuses the
  verbs the app owns.** The existing CLI matrix keys on the binary's own
  build identity, which answers false for a formula binary sitting beside an
  installed app — so that binary would happily install, start or stop a
  service the app owns. `fermix start`, `fermix stop` and `fermix service
  install` now refuse and point at the app's background service controls,
  and `fermix setup` and `fermix upgrade` open the matching screen in the
  app. The question asked is about the home, not the disk: a running
  daemon's identity handshake answers it, and with no daemon a marker
  recording the app bundle answers it, and only while that bundle still
  exists. It fails open — a machine with no app, no daemon and no marker
  behaves exactly as it does today. `fermix service uninstall` is
  deliberately not refused on this path, because it is the remedy for the
  legacy-unit condition Doctor reports.

- **Computer use and computer history are native-driver cards on the setup
  page, not catalog entries.** Both now sit at the top of the setup Plugins
  tab, above the third-party integrations, as compact one-row cards with a
  status line, an info icon linking to their docs page and carrying the
  privacy summary, and their own actions. Computer use is no longer listed
  in the plugin catalog at all, so an existing computer-use operator looking
  for it among the integrations will find it moved to the top of the page.
  Enabling computer history opens a picker of the apps actually installed on
  your Mac, listed by name — you check the ones it may record instead of
  typing bundle ids — and saving writes the allowlist, enables the feature
  and installs the shared capture driver in one act; an empty selection
  cannot be saved, because consent to capture nothing is not consent. The
  card names where summarization runs, so the posture is on the card rather
  than buried in `config.toml`.

- **The setup page's Transcription tab is now called Voice notes.** Same
  tab, same job — picking the speech-to-text backend and its model — and it
  is now where the on-device backend is selected too, so there is one home
  for the single transcription setting. Nothing about the setting changed;
  only its label. This is the one surface in the speech work that an
  existing install meets on upgrade, because the tab already existed.

### Fixed

- **Meeting notetaker, transcription and jobs settings no longer reset on
  restart of a release.** A packaged daemon (the Homebrew binary and the
  macOS app engine) reads `config.toml` while its runtime configuration is
  being evaluated, and Elixir then re-applies the compile-time defaults over
  the environment. Any section that also had a compile-time default lost the
  file's values on every boot: the notetaker read as disabled again, a
  transcription backend chosen in setup reverted, and the reminders delivery
  target vanished, while every save made through setup or the app worked
  until the next restart. A daemon run from source never showed it. The
  runtime configuration now restates every section the file hydrates, and a
  test reproduces the boot merge so a new section cannot regress alone.
- **The meeting notetaker installs once, and the app knows when it is signed
  in.** Enabling the notetaker downloaded the pinned release every time; a
  present, verified binary is now the install and nothing is fetched again.
  The one-time Google sign-in is also published on the management wire, so
  the macOS app's Meetings pane shows the signed-in account and offers a
  sign-in again, instead of the idle sign-in control after a sign-in that
  succeeded.

- **Long conversations on the Codex provider now compact against the right
  window.** The catalog recorded a 400k context window for GPT-5.5 and
  GPT-5.4 mini on the Codex path long after those models had moved to 272k,
  so Fermix would not begin compacting until 340k — past the point the
  provider itself refuses the request, which is how a long conversation
  could fail at the window edge instead of being summarized. Both now read
  272k. GPT-5.4, which has since disappeared from the model catalog Codex
  publishes, is set to the same 272k on the same conservative reasoning
  rather than on a measured value.

- **Deep conversations on a ChatGPT subscription run much further before
  compacting.** GPT-6 Astra and the GPT-5.6 family now read 872k on the
  Codex path — the ceiling that path actually stretches to, rather than the
  smaller working budget the `codex` CLI displays, which is the field the
  catalog had been reading. Requests well past the old 272k figure have
  always been served, so this stops Fermix compacting far earlier than it
  needed to.

- **Setup no longer tells you a credential is saved when it had nowhere to
  put it.** Every secret typed into setup is persisted as a keyring
  reference, which only means anything once the value is actually in the OS
  keyring. On a host with no secret writer the value used to be dropped with
  a log line while the save reported success — so you saw a stored key and
  the runtime had none. A save that carries a secret is now refused before
  the snapshot is built, with a sentence saying this machine has no secret
  store, so a save either stores every secret in it or stores nothing. The
  refusal reaches both the CLI wizard and the web setup page.

- **Editing `config.toml` while Fermix is running no longer silently loses
  your edit.** The daemon keeps two baselines — what it started from and
  what it last wrote — so it can tell its own writes apart from yours. If
  the settings file changed underneath it, the next save is refused with a
  sentence naming the changed sections, the setup page shows a banner, and
  the one action offered is Reload settings from disk; an unreadable file is
  reported with the parser's own words and is deliberately offered no
  reload, because the reload would re-run the read that just failed. Before
  this, a save quietly overwrote whatever you had edited by hand. The two
  in-tree writers that do not go through a setup screen — the model-routing
  tool and the `/history` channel command — record the baseline themselves,
  so they do not look like an outside edit and lock you out of every later
  save.

- **A long reply no longer takes seconds to render on its way out.** Both
  outbound Markdown renderers hunted for a closing delimiter by walking the
  rest of the message, so an unmatched opener — which is what a model emits
  every time it means a literal asterisk — walked the entire remainder, once
  per opener. Rendering went quadratic, and it paid that on the delivery
  path of every message and again inside the outbound splitter's binary
  search, which re-measures the same text repeatedly: 32 KB of stray bold
  openers took over ten seconds on the development machine. The scan is now
  indexed once per inline pass and shared by both renderers, and the same 32
  KB renders in about 60 ms. Output is byte-identical, proven by a
  differential oracle across both implementations rather than by inspection.

- **A cancelled or killed plugin install no longer strands the plugin store
  lock.** The lockfile was released by an `after` block in the process
  holding it, which covers a return and a raise but not an exit signal — and
  stopping a run is exactly an exit signal. One cancel left the lockfile
  behind and refused every plugin operation on the machine until the stale
  threshold expired ten minutes later. The lock is now owned by a linked
  process that traps exits and removes the file in its own shutdown, so
  there is one release path whether the critical section ended by returning,
  by raising, or by being killed.

- **A daemon that was not started by the service unit now finds the binaries
  the unit's PATH used to give it.** launchd and systemd hand a daemon a
  bare PATH, and `cosign`, Homebrew's `node` and `python`, and the `codex`
  and `claude` CLIs in `~/.local/bin` are not on it. The service unit had
  always written that list into its own environment; a daemon started any
  other way inherited the bare one and reported those tools absent while
  your shell resolved them fine. The engine now appends the same baseline to
  its own PATH at boot, from one list the unit and the process both read. It
  appends and never prepends, so it can make an unresolvable name resolvable
  and can never shadow a binary your own PATH already chose, and a source
  checkout gets none of it so a developer sees their real PATH.

- **The daemon and voice sockets are removed when Fermix stops, and a
  failure to remove them is logged instead of discarded.** Neither listener
  trapped its parent's shutdown, so the cleanup that closes the listening
  socket and unlinks the socket file never ran on an ordinary stop — the
  file was left behind for the next boot to clear as stale. Both listeners
  now trap the shutdown and clean up on the way out, and if either the close
  or the unlink fails they say so in the log rather than swallowing the
  result.

- **Signing a provider out from the app drops the tokens the running daemon
  is still holding.** A sign-out that only deleted the stored entry left the
  live daemon holding the access and refresh tokens in memory, so Fermix
  kept making calls as the account you had just removed until the token
  expired. The sign-out path now invalidates the running token manager as
  well as the store. This is wired into the app-facing `auth.logout` method;
  `fermix auth logout` is unchanged and still removes the stored credentials
  and tells you to restart the daemon.

- **A remote MCP plugin that refuses a capability now tells you which
  capability.** A contract refusal carried a class and no name, so `fermix
  doctor` and the setup modal could say a plugin refused without saying what
  it refused over. The runtime status table now holds the capability name
  beside the class, bounded, and only where the name is a key of your own
  signed manifest — it can never be a credential or a crash term. A plugins
  row reads like `runtime refused/duplicate_tool (calendar_create_event)`.

- **`fermix doctor` reports a refused `config.toml` as a failed row instead
  of dying on it.** The diagnostic verb reads config through the same loader
  the daemon boots with, and that loader raises — on an unknown section key,
  on an invalid value, and, as a bare `raise` the first rescue missed, on
  the legacy `provider = ...` layout under a provider section, whose
  remediation text is the longest and most useful one doctor has. So the one
  command meant to explain a broken install printed a stacktrace and nothing
  else. Both kinds are caught now and rendered as a failed check carrying
  the loader's own message. One caveat stated plainly: in the shipped binary
  the release config provider evaluates that same load at boot and raises
  there first, so what you actually see is the boot error, and this row
  covers the paths where that provider chain does not run. Separately, the
  Computer History doctor row stopped crashing on a default-configured
  install, where the default summarizer route hit a clause that did not
  exist.

### Security

- **The browser tool refuses ambiguous host spellings and non-web
  documents.** Fermix vetted the host `URI.parse/1` produced while Chrome
  fetched the host its own parser produced, and the two agree only over
  ASCII: `%2e` decodes to a dot, a backslash ends the authority
  (`169.254.169.254\.example.com` read as a subdomain of `example.com` here
  and reached the metadata endpoint there), a trailing dot is the DNS root
  anchor (`metadata.google.internal.` named exactly what its undotted
  spelling names), and IDN mapping rewrites or deletes characters outright.
  Every one of those was a way past the private-network and internal-name
  blocks. A host is now accepted only as ASCII letters, digits, `-`, `.` and
  `_`, or as an address literal, with the trailing root dot removed before
  classification — so an internationalised domain must be given in its
  punycode (`xn--`) spelling to navigate, and the refusal says so. Reading
  page content became an allow-list on the same pass: the tool reads `http`,
  `https` and `about:blank`, and refuses `file:`, `view-source:`,
  `filesystem:` and `data:` documents with `read_origin_blocked` — a `blob:`
  URL is judged by the document it wraps, so `blob:file:///…` and
  `blob:null/…` are refused with it. The refusal points at the file tools
  instead of leaving the model to retry against a `file://` tab.

- **The browser tool vets what a download is fetching, not just what a page
  navigates to.** Chrome performs a download as a navigation without the
  private-network and CORS protections, and streams the bytes straight into
  the workspace where the file tools can read them back — so an allowed
  public page could pull `http://192.168.1.1/config.bin` past every host
  rule the read gate enforces. The source URL is now checked the moment
  Chrome announces the download: a refused one is cancelled, whatever had
  already landed on disk is deleted, and the tool answers `download_blocked`
  carrying the policy's own sentence. A download that announces no source
  URL cannot be vetted, so it is refused rather than waved through, and a
  cancel the browser itself refuses gets its own distinct error saying the
  transfer may still be writing. Page-local sources (`blob:`, `data:`,
  `filesystem:`) stay allowed, because their bytes come from a document the
  navigation gate already admitted.

- **`[fermix_core.browser] allowed_hosts` is the way back in.** Every host
  the policy refuses can be listed there and is matched before the
  localhost, internal-suffix and private-range rules, so a refusal is never
  a dead end. It is the only settable key in that section — the timeouts and
  caps beside it are internal constants — and it is validated rather than
  assumed: an entry outside the canonical host alphabet is refused by name
  (it could never have matched anything), and any other key in the section
  stops the daemon from booting with a message naming it, instead of sitting
  in `config.toml` reading as if it were in force. The refusals for an
  internal hostname and for a private-network address now name that remedy
  inline rather than ending at "blocked by browser policy", which is the
  half that matters, since the model is the primary reader of those
  sentences and a dead-end refusal sends it straight into a retry loop
  against the same wall.

- **Every outbound WebSocket that dials a vendor verifies the certificate it
  is handed.** WebSockex opens a `wss://` socket with `insecure: true`
  unless the call site passes explicit `:ssl_options`, and nothing at the
  call site says so — no error, no log line — so the Discord gateway and the
  OpenAI Realtime voice socket accepted any certificate an active attacker
  on the path presented, along with the API key or bearer token sitting in
  the handshake headers. All five now dial through one shared TLS posture:
  peer verification against the OS trust store, with SNI and the hostname
  check derived from the URL being dialled — Discord, OpenAI Realtime,
  Deepgram and SpaceXAI transcription, and Zoom RTMS. A URL with no host is
  refused before dialling and is never echoed back in the error, because the
  RTMS event URL carries an OAuth token. There is deliberately no opt-out
  flag.

- **The daemon log redacts private keys instead of writing them out in
  full.** The log formatter already masked provider keys and tokens by
  shape; it now also matches a whole `-----BEGIN … PRIVATE KEY-----` block —
  EC, RSA, DSA, encrypted, OpenSSH — and a PGP private key block, and
  replaces it with `[REDACTED:private-key]`. This matters more than it
  sounds: an APNs `.p8` signing key and the mobile listener's own TLS key
  are both PEM, and `ssh-keygen` writes OpenSSH format by default, so any
  error or config dump carrying one previously wrote the entire key into
  `~/.fermix/logs` and straight out of `fermix logs`. It is a pattern match
  over the already-formatted line, so it costs nothing when there is no key
  to find, and the pattern list is hand-maintained — a key format nobody
  wrote a pattern for is still not redacted. Nothing about how keys are
  stored or read changes.

## [0.9.0] - 2026-08-13

### Added

- **Grok 4.6 is available and is now the model a new SpaceXAI setup picks.**
  It joins the catalog with its documented 500k context window, and the xAI
  model list is ordered newest generation first (larger window breaking ties
  within a generation), so the model offered first is always the current
  frontier one. Existing installs are untouched — a `default_model` already in
  `config.toml` keeps working; only setups that never chose a model follow the
  new head.

- **`xhigh` reasoning effort is now available on SpaceXAI, for Grok 4.6.** The
  xAI effort vocabulary previously stopped at `high`, so the level Grok 4.6
  actually supports was unreachable. Setup offers it only on 4.6 — every older
  Grok carries a `high` ceiling and a request above it self-heals down at route
  resolution, which is the same thing SpaceXAI does server-side when an older
  model is asked for `xhigh`.

- **Grok Imagine Image 2.0 is available for image generation and editing, and
  is now the SpaceXAI image default.** The previous model, Imagine Image
  Quality, stays selectable — the two are separate models on xAI's side, not
  aliases, and 2.0 is both the current generation and the cheaper of the pair.


- **Fermix can look up real places.** Ask for coffee near Alexanderplatz, a
  pharmacy open now, or the address of a landmark and Fermix answers from a
  place search rather than a web page: name, hours, rating, contact details,
  distance, and a link to the place's own page for every result. It needs a
  Brave Search API key, which is the same key the Brave web-search backend
  uses — you can set it in setup without making Brave your web backend, and
  the tool stays hidden until you do. Web calls and place calls are billed
  separately by Brave. Results are transient: nothing is cached or stored,
  and only the answer persists, as ordinary chat history. Ask for somewhere
  "near me" without naming an area and Fermix uses the area you have already
  mentioned — in this conversation first, then a neighborhood or city it
  remembers about you — and asks which area to search when it knows neither;
  it names the area it searched so you can correct it.
- **Answers keep the links they were built from.** When a lookup supplies a
  fact, the answer now carries that tool's exact URL — beside the claim, or
  in a short source list — instead of dropping it. Places link to their own
  page, images link to the page they came from, and an answer that did no
  research gets no ceremonial sources section.

- **A reminder that matters can be followed by a check-in.** When you store a
  date, Fermix decides whether it is an occasion you would plausibly want help
  acting on — a birthday, an anniversary, something to prepare or decide — and
  says so in the confirmation, so a wrong call is visible immediately and a
  plain "actually, no need to check in" fixes it. After that reminder has been
  delivered, Fermix may send one short follow-up into the same conversation: an
  offer to help, something it remembers about the person, or a single question.
  It stays quiet when it has nothing worth adding, and a plain logistics ping
  stays a plain reminder. The reminder itself is untouched — it is still
  rendered and sent word for word, the follow-up begins only once the reminder
  has landed, and nothing that goes wrong with the follow-up can cost you the
  reminder. What it offers is remembered, so your reply to it lands with
  context.

- **A long answer arrives as sections while it is being written.** On Telegram
  the reply streams into a live message edited in place, and once it grows past
  one section card that message is sealed at a real boundary and the rest keeps
  streaming into a fresh one — so a long answer lands as a few readable cards
  rather than one wall that appears all at once. Sealed cards are finished
  messages: commentary before a tool round stays as conversation, `/stop`
  removes only the unsealed card, and a short final tail is merged into the
  live card rather than ringing a second message.

- **You can see what Fermix is working on, and it cleans up after itself.** Its
  reasoning headings now roll into a single 💭 status bubble that updates in
  place and is deleted the moment the answer lands. Answer text always takes
  priority, so a thought never appears between a paragraph and its
  continuation; the bubble never rings; and a channel that cannot delete
  messages gets no thought stream at all rather than permanent 💭 residue.

- **Every chat surface gets the formatting it can actually render.** Slack
  mrkdwn, WhatsApp's native styles, and Signal's plain-text dialect join
  Telegram's HTML and Discord's native Markdown, so one house style reaches
  each platform in that platform's own notation instead of leaking raw
  Markdown. Chat turns also carry a short presentation note telling Fermix it
  is writing for a phone-width bubble stream — lead with the answer, short
  self-contained sections, no tables or rules, links inline on the claim —
  while terminal and machine surfaces (`cli`, `acp`, scheduled runs) get no
  such note and stay unchanged.

- **Replies are quieter.** Link previews are disabled on every outbound
  message, edit, and seal, so a linked answer no longer drags an unrelated
  preview card under it, and only the first message of a reply notifies —
  continuations arrive silently.

### Fixed

- **The meeting notetaker no longer claims the Google Meet lane is ready when it
  has no browser.** Installing the Meet sidecar and never running its browser
  install left `fermix doctor` reporting the lane as fine and let a join start a
  session that died the moment the sidecar tried to open Chromium. The lane now
  counts as usable only when both halves are present: readiness, the join gate,
  and the Doctor row all read the same answer, and a half-installed lane refuses
  before a meeting starts, naming the browser install as the fix.

- **Ending a computer-use session no longer risks the next one resuming the
  session that just ended.** Tearing a session down left its registry entry to
  be swept asynchronously, so for a brief moment after the teardown returned,
  starting a session for the same conversation could hand back the one that had
  already stopped instead of opening a fresh one. Most visible where a voice
  call ends and another begins straight after, since ending an attended call
  tears the session down. The entry is now dropped as part of the teardown.

- **Two Grok context windows were wrong, so conversations compacted at the
  wrong point.** The catalog credited Grok 4.5 with a 1M window when xAI
  documents 500k — which defers compaction past the model's real limit — and
  credited Grok 4.20 with 256k when it serves 1M, compacting roughly four times
  earlier than needed. Both now match the published windows.

- **Researched answers stop citing links they assembled themselves, and quick
  questions stop turning into research projects.** The runtime evidence rule
  now names the observed fabrication classes — a URL built from an article or
  press-release ID, an advisory date, a version number, or a site's known URL
  pattern is a fabrication even when it resolves; when the exact deep link was
  never returned, the answer links the page that was. And effort is calibrated
  before delegation: a casual "quick rundown" gets a direct answer from a few
  tool calls, with subagent fan-out reserved for work whose breadth or stakes
  earn it. Both are enforced by the behavioral eval: reply URLs are checked
  verbatim against the complete tool-evidence inventory by a deterministic
  gate, and the "latest news" cases carry duration budgets.

- **Recompiling under a daemon run from source no longer breaks process-group
  sweeping.** The `kill_pgid` NIF carried no upgrade callback, so a hot code
  swap — a second `mix compile`, or the Phoenix code reloader picking up
  changed sources — was refused by the VM: the module lost its native binding
  and every external command's group sweep then crashed until the daemon
  restarted. The NIF (stateless by design) now accepts the swap and keeps its
  binding across it. Released installs were never affected; they load the
  library once and never hot-swap code.

- **Upgrading no longer makes macOS ask to allow a new "fermix" under App
  Management.** The browser tool now launches Chrome through a small disclaim
  shim, so Chrome runs as its own macOS privacy principal instead of being
  attributed to the fermix daemon — Chrome's launch-time probe of its own
  bundle was raising an App Management notification against fermix's
  versioned install path after every upgrade, and the password-gated grant
  could never carry over to the next release. Existing "fermix" rows in App
  Management are inert leftovers and no grant is needed. A launch that cannot
  disclaim refuses loudly instead of ever spawning Chrome undisclaimed
  (`fermix doctor` gains a `browser` row for the shim), and a Chrome that
  dies at launch now fails fast with its exit code instead of waiting out
  the launch timeout.

- **A live turn no longer dies when the connection pool cannot hand over a
  socket.** A checkout that timed out — contention after heavy concurrent use,
  or a pool process busy tearing down keep-alive sockets that went stale while
  the machine was idle or asleep — ended the turn, even though the request had
  never been sent. Fermix now retries that failure inside the turn on every
  surface, not just in scheduled runs, and reaps idle Codex pool processes so
  the stale-socket cleanup happens off the request path instead of inside the
  next checkout. The error you see if it still fails says what actually
  happened, and that re-issuing is safe, rather than blaming a wake from sleep.

- **Long replies no longer break mid-sentence on Telegram.** An over-length
  reply was cut at the last whitespace before the platform limit, so the next
  message opened lowercase, halfway through a bullet. Replies are now split on
  a boundary ladder — section heading first, then paragraph, line, and sentence
  end, with a hard cut only as a last resort — measured in the UTF-16 units
  Telegram actually counts (an emoji is two), held under the per-message
  formatting-entity limit as an independent condition, and never cut inside a
  code fence. A fenced block too large to render inline arrives as a text
  document after the reply instead of as two corrupt halves.

- **Telegram renders what the answer was written as.** A link wrapped in bold
  lost its link, nested emphasis produced visible tag soup, `snake_case`
  identifiers and URLs containing underscores turned into italics, a stray
  asterisk in arithmetic italicised the rest of the paragraph, and tables,
  block quotes, and horizontal rules had no rendering at all. All of them now
  land correctly; if Telegram still refuses a message, that one chunk is
  resent once as plain text so the reply is never lost, and the renderer fault
  is logged and marked in telemetry rather than hidden.

- **WhatsApp and Discord no longer refuse a reply for being too long.** Both
  adapters returned an error over the platform's message cap, so the answer
  simply never arrived. They now deliver it as sequential, boundary-aware
  messages in order — the same ladder Telegram uses, measured the way each
  platform counts — and a failed send aborts the remainder rather than
  half-delivering the reply out of order.

### Changed

- **Traces now record the full prompt, response, and tool bodies by default.**
  A trace that omits the request and the response cannot answer the questions
  traces exist to answer, and the privacy argument for the lean default does not
  apply here — the JSONL lives under a `0700` `FERMIX_HOME` and any Opik
  instance is local, so bodies never leave the machine. Set
  `FERMIX_TRACE_CONTENT=0` to go back to the lean posture.

- **Streaming defaults now follow what the channel can do.** A configured
  channel that can edit messages (Telegram today) defaults to the live
  edited-in-place card, every other configured channel keeps sending each
  completed thought as its own message, and an unconfigured channel stays off.
  Both remain settable per channel with `[fermix_channels.<name>] streaming`;
  nothing needs configuring to get the better default.

- **Outbound channel telemetry counts messages, not replies.** Each delivered
  message is now its own row, including every live card a stream creates — a
  reply that half-lands reports what actually arrived instead of reporting
  nothing, and an answer that streamed and sealed in place no longer leaves the
  turn with zero outbound rows.

## [0.8.0] - 2026-08-05

### Added

- **Drive Fermix from any ACP client — Buzz, Zed, and anything else that speaks
  the Agent Client Protocol.** `fermix acp` bridges stdio to the running daemon,
  which answers ACP v1 on `<FERMIX_HOME>/acp.sock`. Each session becomes an
  ordinary gateway conversation, so it gets the real system prompt, tools,
  sandbox, memory, and telemetry rather than a second agent loop bolted on the
  side.
- **Reminders that understand time the way you say it.** Ask for a birthday, a
  deadline, or "remind me in twenty minutes" and Fermix materializes the actual
  occurrences — leads, annual roll-forward, DST-correct local times — then
  delivers them to your configured default channel, or, with nothing
  configured, to the inbox derived from a channel you own — a fresh install or
  upgrade needs no new config, and a reminder never quietly falls back to the
  chat you happened to ask in. Snooze and "cancel that" work on the reminder
  you just received, and a reminder you slept through expires rather than
  firing late.
- **A stored date never changes silently.** Restating a date under an
  already-stored name gets a question first — the same event to correct, or a
  different person who shares the name and needs their own entry. A change you
  did ask for is applied in one step and confirmed with what the date was
  before as well as what it is now, and a newly stored date's confirmation
  lists your other entries of the same kind, so a near-duplicate under a
  similar name is visible the moment it exists.
- **Digest jobs can see your reminders.** A scheduled job you create can read
  your stored dates (listing only), so a morning digest folds upcoming
  reminders in alongside a connected calendar — and when you ask what is coming
  up, the answer draws on every calendar surface you have and says which events
  came from where. Storing, changing, snoozing, and cancelling stay
  attended-owner-only; jobs and guests can never touch them.
- **Skill curation.** Every couple of weeks Fermix mines your own recent
  requests for tasks you keep repeating that nothing covers, and proposes each
  as a skill — delivered to your private chat with approve/deny buttons, and
  nothing is ever written without your approval. Approved skills are drafted
  into `~/.fermix/skills/` where they load like hand-made ones; skills that sit
  unused earn a reversible archive proposal rather than deletion. `/skills`
  drives it all — review on demand, approve, deny, archive, restore — and
  `/skills list` shows the whole inventory grouped by origin (curation-managed
  with lifecycle state, your own skills, plugin skills), each line carrying how
  often it ran and when it was last used.
- **Hosted (remote) MCP plugins, and Eden as the first one.** A remote plugin
  ships no code: its artifact is a signed manifest plus a skill, and the tools
  run on the vendor's servers. The endpoint, the exact set of agent-visible tool
  names, and every tool's input/output descriptor are signed, so an upstream
  change registers none of that plugin's tools rather than silently widening
  what the agent can do. **Eden** connects with a personal access token and one
  chosen workspace, read-only by default.
- **An aimed-click accuracy harness for computer use** (`make aim`), measuring
  the model's click grounding on the live display now that delivery is proven
  exact.

### Fixed

- **A hosted plugin now says it is hosted, before you connect.** The catalog
  carried no runtime kind, so a remote plugin fell back to the local-process
  consent line — telling you it runs on your machine while it sends your content
  to a vendor's service. The disclosure is now derived from the plugin's own
  manifest.
- **An expired remote MCP session recovers instead of dying quietly.** The first
  time a hosted server retired a session, every later call to that plugin failed
  for the life of the daemon and nothing ever reconnected. A daemon left running
  overnight would wake up unable to reach the plugin at all.
- **An unsigned hosted plugin can no longer be loaded.** A remote manifest binds
  a live credential to a network endpoint, so it is now runnable only from an
  artifact whose publisher signature and file tree re-verify; a manifest edited
  after install cannot redirect that credential somewhere else.
- **Annual reminders stopped rewriting themselves once a minute.** On the day an
  annual event came due, the horizon pass recomputed an identical plan every 60
  seconds — thousands of no-op writes and lifecycle events per event, per year.
  No reminders were lost or duplicated; the noise is simply gone.
- **A Buzz mention no longer produces five identical replies**, ACP clients are
  remembered between sessions, and delegated harness runs are delivered back to
  the client that asked for them.
- **The stuck-loop guard no longer kills healthy computer-use turns.** The
  repeated-tool-call detector counted identical calls across a sliding window,
  so a turn that legitimately re-observes the screen — screenshot, click,
  screenshot, click — reached the kill threshold at the fifth identical
  screenshot and was ended mid-work with an override reply, even though every
  repeat followed a state-changing action the contract itself demands. A kill
  now requires an unbroken run of the same call with nothing in between;
  interleaved repetition still gets the one-time warning and stays bounded by
  the per-turn iteration cap.
- **A daemon restart mid-run no longer wedges a scheduled job forever.** A run
  orphaned by a restart left its job permanently blocked from ever being
  claimed again; orphaned runs are now detected and failed on the next
  scheduler pass, the job returns to its schedule, and a runner that survived a
  scheduler-only restart is re-adopted rather than double-run.
- **A truncated model response can no longer end a turn in silence.** A Codex
  stream that died after its first frame still counted as "delivered" — that
  frame is the model's own reasoning, which carries no answer and no tool call —
  so the turn completed successfully with nothing in it. Scheduled jobs were the
  worst case: the run finished green and the delivered report was empty. A
  response now has to carry actual text or a tool call to count as delivered,
  and a terminal event that carried nothing is no longer an exemption. Whatever
  did arrive is still kept and never discarded.

### Security

- Closes the remaining accepted findings from the 2026-07 review, and
  `SECURITY.md` now states the local-account trust boundary explicitly.

## [0.7.2] - 2026-07-31

### Fixed

- **A provider that says "our servers are overloaded" is now quoted, not
  paraphrased as a dropped connection.** When Codex declared a failure on an
  intact response stream and delivered nothing, the reply blamed a closed
  connection and suggested reducing request size — wrong on both counts. The
  server's own sentence now reaches the reply, marked plainly as a
  provider-side failure rather than a problem on this machine.
- **A transient provider failure mid-task no longer kills the whole turn.**
  Fresh calls always retried these; the mid-task continuation call did not, so
  one momentary provider overload could end a long turn one step short of
  done. The continuation now retries the same bounded way — transport cuts and
  provider-declared unavailability, never after visible streamed content, and
  never a rate limit.
- **A failed coding run's ledger row now carries the vendor's own words.**
  Vendors that report errors as well-formed JSON left the row saying only
  `exit_1` while the real diagnosis ("You've hit your session limit…") lived
  in an artifact file only the run directory had; the durable row now carries
  the same sentence.

## [0.7.1] - 2026-07-31

### Fixed

- **`fermix doctor` runs again.** It aborted with a stacktrace and printed no
  checks at all — on every machine, whatever your config — because its
  coding-harness disk-space probe tried to use machinery that only exists inside
  the running daemon. The one command meant to explain what is wrong with an
  install was the one command that could not run.
- **`fermix doctor` now tells you when the service definition is out of date.**
  It only ever checked that a service was *installed*, so one written by an older
  version read as healthy forever — including one whose daemon is still running
  with an outdated PATH, which is how coding agents go undetected. Upgrading
  never rewrites that definition (and on a Homebrew install the upgrade command
  declines to touch it at all), so there was no way to find out. Doctor now says
  so plainly and names the command that fixes it, `fermix setup`.
- **Coding agents are detected when the daemon runs as a service.** The service
  is started with a fixed list of directories to look in, and that list left out
  `~/.local/bin` — exactly where the official Codex and Claude Code installers
  put their binaries. Setup therefore reported "no coding agent CLI is detected"
  on a machine with both installed, while the same CLIs resolved fine from the
  operator's own shell. That directory is now included on macOS and Linux, added
  last so it cannot shadow anything already being found. **After upgrading, run
  `fermix setup` once**: it rewrites the service definition and restarts the
  daemon, which upgrading alone does not do. Coding agents then still need the
  one-time approval in Setup → Coding Agents.

## [0.7.0] - 2026-07-30

### Added

- **Claude Opus 5 on the Anthropic provider.** `claude-opus-5` joins the model
  catalog (1M context, 128k output ceiling) and is offered as the best-quality
  Anthropic choice in the CLI wizard and web setup — set it with
  `[fermix_core.providers.anthropic] default_model = "claude-opus-5"`. It rides
  the same adaptive-thinking + `reasoning_effort` wire as Opus 4.8.

- **Voice calls can watch your screen.** Ask a call to watch, look at, or follow
  along with your screen and it watches that display for the rest of the call —
  playing a game with you, working through a page you are both reading, helping
  with an app. Changed frames join the conversation quietly: a still screen sends
  nothing and a frame never makes the agent speak on its own, so it answers about
  the screen when you ask instead of narrating it. It rides on computer use (same
  helper, same macOS Screen Recording permission) and refuses to start rather than
  streaming blank frames if that permission is missing. Consent is per call:
  "stop watching" ends it, and hanging up always does. Withhold it entirely with
  `[fermix_core.realtime] screen_share = false`.
- **The browser can measure an element.** `act` with `kind: "get"` and
  `field: "rect"` returns the viewport box of the first `selector` match, in the
  same coordinate space `click_coords` clicks in — so a board, map, or chart that
  exposes no clickable elements can still be driven exactly, instead of by
  guessing pixels.
- **Computer use can list open windows.** A `windows` action returns each window
  with a ready-made zoom region, so on a large or ultrawide display the agent
  crops to the app it is working in instead of spending its whole image budget on
  desktop it does not care about.

### Fixed

- **A brief provider hiccup no longer quietly moves your whole turn to a
  different model.** When the provider you normally use hit a momentary failure
  — a capacity blip, a dropped connection — Fermix moved straight to your next
  configured provider on the very first error. That provider is a different
  model, and whichever one answers keeps the rest of the turn, so a few seconds
  of trouble could hand an entire conversation or scheduled job to a smaller
  model for its whole run, still reported as a success, with nothing anywhere
  saying the model had changed. The original provider is now tried again a few
  times, with a short growing pause between attempts, before anything moves.
  Moving on still happens once those retries are spent, so a real outage is
  still covered, and errors that a retry cannot fix still move on immediately.
  Scheduled jobs are unchanged for now: they deliberately opt out of this retry
  and keep their own slower one, so they still move to the next provider on the
  first hiccup.

- **"I didn't get a response — please try again" is no longer the answer to a
  request that actually worked.** When a reply from the primary provider was cut
  off before it finished, Fermix read the silence as a complete answer that
  happened to be empty: the turn ended with nothing to say, you got a canned retry
  line, and nothing anywhere recorded a failure. It also lost work that had already
  succeeded — a finished coding-agent run whose result was being written up came
  back as that same line. A reply that arrives with nothing in it at all is now
  treated as the failure it is, so it retries or moves to your next configured
  provider, and when the provider says *why* it stopped, that reason is recorded
  instead of discarded. A reply that was cut off partway still comes through:
  a partial answer is more use than an error, and throwing it away would also
  strand a turn that had already run tools.

- **Asking a resumed Codex run for a sandbox level no longer fails.** Continuing a
  thread and choosing a sandbox posture in the same call was refused outright,
  because the resume command has no `-s` flag. It does accept the same setting as
  a config override, so the posture is now honored on both kinds of run. A resumed
  thread already keeps the posture it was started with, so this matters when you
  want to *change* it partway through — which is exactly when the refusal used to
  cost a wasted step. Two parameters are still refused on a resume, each for its
  own reason, and the message now says which and what to do instead.
- **Coding-harness parameter errors are readable.** A refused parameter came back
  as raw internal syntax — `{:param_not_supported_with_resume, :sandbox}` was
  delivered verbatim in a real run — which reads as a broken Fermix rather than a
  request the coding CLI cannot serve. Every one of these now states the problem
  and names the next move, for both Codex and Claude Code: a bad effort or
  permission mode lists the levels that exist, combining `resume` with `continue`
  explains why they conflict, and a directory outside the sandbox names the
  directory and how to grant it instead of printing an internal tag.

- **Voice calls were running without their own rules.** The voice-only rules file
  (`REALTIME.md` — speak briefly, lead with the answer, do not narrate tool use)
  was never actually loaded into a live call: voice ran on the text agent's prompt
  instead. That is why calls talked through every step. Editing the file now
  changes how calls behave, as it was always documented to.
- **Clicks and drags land where the agent aims.** Two separate defects in the
  desktop helper: a click could be delivered at the position of the *previous*
  click while reporting success, and a drag was performed as an instantaneous jump
  that pages with drag-and-drop never registered as a drag at all. Drags are now
  performed as real movement with the pointer placed before each event. A click
  the operating system did not deliver is also reported as such instead of being
  reported as done.
- **A voice call is no longer torn down by someone else's cost.** Per-call spend
  was over-counted several-fold — cached tokens were billed twice and each
  response re-counted earlier ones — so a short call could hit its cost ceiling
  and end mid-sentence. Screen-sharing spend is now counted separately from the
  agent's own screenshots, so precision looks cannot close the eyes that are
  watching for you.
- **A hiccup no longer ends a live call.** Routine, recoverable provider errors
  were being reported to the voice companion as fatal, which shut the microphone
  down while the call itself was still running. Only genuinely terminal failures
  end a call now.
- **Browser errors say how to recover.** A blocked dialog, a stale element handle,
  an element with no rendered box, and using an `act` kind as a top-level action
  each ended in a dead end that named the mistake but not the fix. Each now names
  the call that works. Clicking an element below the fold scrolls it into view
  first, instead of silently clicking nothing and reporting success, and a page
  snapshot can no longer return the previous page's contents after a navigation.


- **Turning the coding harness off now hides all of it, not most of it.** With
  coding agents not approved on a machine, the tools that launch a run were
  correctly withheld, but the three that inspect run history stayed offered —
  so the agent was handed harness tools while the prompt, which drops the whole
  harness section when it is unusable, said nothing about the harness at all.
  Fermix now withholds every harness tool in that state, exactly as it already
  did for the run tools. They remain reachable by name, so a run recorded before
  you withdrew approval can still be read or cancelled on request.
- **A tool call that never runs is now visible in traces.** When the model called
  a tool that does not exist, was not allowed for that run, or passed arguments
  that would not parse, Fermix told the model and recorded nothing — the trace
  showed a step that called *something*, with no way to see what. Each of these
  now records a failed tool execution under the name the model used, so it shows
  up in `~/.fermix/traces` and as a failed span in Opik alongside real calls.
- **Coding agent runs no longer fail instantly with "Not logged in" on macOS.**
  Fermix starts the vendor CLIs in a wiped environment, and that environment was
  missing the account name. Claude Code looks its macOS Keychain login up by
  account, so it found nothing and every run exited within a couple of seconds
  asking you to sign in — while the same `claude -p` worked fine from your own
  terminal. Codex was never affected, because it reads its login from a file.
  The account name is now part of the environment Fermix reconstructs, and a
  daemon that does not have one refuses the run up front, naming the cause,
  instead of starting a CLI that cannot authenticate.
- **A failed coding run now tells you what the tool actually said.** The vendor's
  own error was captured and then discarded, so a failure came back as a bare
  exit code with no explanation — and the agent, unable to tell an expired login
  from a crash, would often relaunch straight into the same wall. That message
  now leads the completion notice, the delivered message, and `get_coding_run`.
  The notice also asks the agent to check the working tree before redoing
  anything (a run killed by a timeout may have left changes behind) and to say
  plainly what failed and what it needs.
- **Anthropic requests no longer send a sampling parameter the 5-generation
  models reject.** `temperature` was still going out for `claude-fable-5` (and
  any Sonnet 5 / Mythos model), which the API answers with a 400; it is now
  dropped for the whole 5 generation as it already was for Claude 4.7/4.8.

### Changed

- **Channel streaming is now on by default.** A configured channel streams its
  reply as the model works (`streaming = "block"`) instead of staying silent until
  the final message, so you see the intermediate "thinking" progress. Opt out per
  channel with `[fermix_channels.<name>] streaming = "off"`, or use `"draft"` for a
  single message edited in place. Streaming is a no-op for non-streaming providers,
  so nothing changes unless your primary provider streams.

## [0.6.0] - 2026-07-19

### Added

- **Computer use no longer fights you for the cursor (coexistence).** When the
  agent is driving the host desktop and you start using the machine, it now yields
  the seat instead of stealing the pointer mid-action. Before any disturbing action
  (click, drag, scroll, mouse-move, type, key, paste) it checks how long you have
  been idle and, if you are active, briefly waits in-turn for a pause, then either
  proceeds or holds the action back and tells you so. `/pause` hands the machine
  back on demand (the session stays alive and resumable — unlike `/stop`, which
  tears it down) and `/resume` continues. Controlled by `[fermix_core.computer_use]
  courtesy` (`yield` default, `off`) and `courtesy_idle_ms`. Idle detection is
  macOS-only; where it is unavailable the arbiter proceeds rather than blocking.
- **Image generation can run on a ChatGPT/Codex subscription (keyless).** A new
  `openai_codex` image backend drives `gpt-image-2` over the Codex subscription
  endpoint — billed to the subscription, no `OPENAI_API_KEY` — mirroring how the
  Codex chat provider works. Opt-in and connection-gated (never a fallback); a
  missing/unentitled token fails loud. Selectable in the CLI wizard and web setup.
- **One-tap directory-grant approval, and the grant loop is multi-user safe.** The
  `/confirm` prompt renders as a tap-to-copy code span, and Telegram/Discord get a
  native **Approve** button that synthesizes the exact confirm through the unchanged
  origin-bound, single-use, TTL path. Grants are now strictly operator-only (never
  reachable through the guest command allowlist), `/confirm` peek-validates before
  consuming so a wrong-origin attempt can't burn the owner's token, and a non-owner
  button tap is refused before consumption. (Telegram + Discord; Slack deferred.)
- **Owner-approval directory access, and the sandbox lives where you do.** Standard
  mode now auto-allows the launch/request working directory (under your real home)
  plus the workspace and explicit grants, and open mode is your home minus the
  protected credential/OS/state dirs — the mode roots key off your OS home, not
  `FERMIX_HOME`, so "works where I am" is finally true. A new
  `request_directory_access(path, reason)` tool prompts the owner for an
  out-of-roots path and, on `/confirm`, persists the grant and auto-resumes the
  original request. `fermix sandbox explain` annotates each root as (granted) vs
  (mode).
- **Voice notes are heard everywhere, on a pluggable speech-to-text backend (M21).**
  Milestone 21 makes voice-note transcription real, configurable, and channel-wide
  (see the transcription entries below). Also replaces the old Groq backend with a
  native SpaceXAI STT backend, and relabels user-facing "xAI" → "SpaceXAI" (display
  only — the `:xai` atom, `XAI_API_KEY`, `api.x.ai`, and `grok-*` model ids are
  unchanged, so existing configs keep working).
- **FermixPet is now its own notarized macOS app, and the realtime wire is
  versioned.** The voice companion moved to `tezra-io/fermix-macos` (SwiftPM source,
  notarized universal2 DMG + Homebrew cask). The daemon's realtime socket gained a
  versioned hello-first handshake (N/N-1 window) so the pet and daemon can ship
  independently, and `fermix doctor`/`voice status` now flag the OpenAI-Platform-key
  requirement (a Codex/OAuth login does not authorize the Realtime API).
- **Every spawned OS process is group-reaped (subprocess lifecycle).** External
  commands now run under a central `CommandHost` in their own process group and are
  killed on exit, crash, or daemon shutdown (a new `kill_pgid` NIF), and cron jobs
  can delegate. Closes the orphaned-subprocess class across git tools, subagents,
  jobs, sandbox env, plugin probes, and realtime.
- **`fermix status` and `fermix doctor` now warn when the running daemon's
  version differs from the installed binary.** A package-manager upgrade
  (`brew upgrade fermix`) swaps the binary on disk while the launchd/systemd
  service keeps running the old release until restarted, and nothing surfaced
  that skew — right after a brew upgrade, doctor's upgrade check even reported
  "on the latest version" while the daemon was stale. `fermix status` now
  appends a warning line and doctor's daemon-socket check degrades to a
  warning, both naming the two versions and the `fermix restart` fix. The
  `fermix upgrade` managed-install refusal also tells you to restart after
  running the package-manager command, and the README, wiki, and Homebrew
  caveats now document the restart-after-upgrade requirement.
- **Telegram voice notes are transcribed.** Inbound Telegram voice notes, audio
  files, audio-MIME documents, and round video notes now parse to a transcribable
  audio attachment and are transcribed to text like the other channels — closing
  the gap where Telegram (the primary channel) extracted only photos and answered
  a voice note with "your message looks empty." Video notes ride their MP4
  container straight to the hosted backend (no ffmpeg).
- **A voice note with a caption transcribes both.** When an audio attachment
  arrives with a caption, the caption is kept and the transcript is appended under
  a `[voice note transcript]` delimiter, instead of the caption suppressing
  transcription entirely.
- **Transcription is now a backend-pluggable capability.** `[fermix_core.transcription]
  backend` selects the speech-to-text provider — `openai`, `xai`, or `deepgram` —
  resolved through a fail-loud registry that lists the valid names on an unknown
  choice (the on-device `local` backend is reserved for a later phase and says so).
  Each backend has its own optional API-key slot: `openai_api_key` and
  `xai_api_key` OVERRIDE the reused chat-provider key (or fall through to it if
  unset), while Deepgram (`nova-3`, batch; no chat provider to reuse) requires its
  `deepgram_api_key`. SpaceXAI's native `/v1/stt` is modelless (no model to pick)
  and **requires an API key** — the Grok subscription OAuth token does not work for
  STT, so paste one when your SpaceXAI provider is on OAuth. Every backend routes
  its HTTP round-trip through the shared `[:fermix, :provider, :call]` telemetry
  emitter (`purpose: :transcription`, no token cost), and a missing key fails loud
  rather than degrading silently.
- **Transcription is now configurable through setup.** `[fermix_core.transcription]`
  is a first-class `config.toml` section (`backend`, `model`, per-backend
  `openai_api_key`/`xai_api_key`/`deepgram_api_key`, `max_file_mb`) with an unknown
  key/backend/`max_file_mb` failing config load loudly. The web-setup Transcription
  card (moved to right after Channels) shows an API-key field for the selected
  backend (all three ride secure-on-save to the OS keyring), plus a per-backend
  model dropdown. Set it from the card, or with `fermix setup
  --transcription-backend`/`--transcription-model`/`--transcription-api-key` (the
  generic key flag stores under the currently-selected backend's slot); switching
  backend snaps the single shared `model` to that backend's default so Deepgram
  never inherits the OpenAI-shaped model (SpaceXAI is modelless and sends none).
  `fermix doctor` gains a `transcription` row that reports the active backend and
  whether its credential resolves (offline — it never transcribes).

### Changed

- **GPT-5.6 (Sol, Terra, Luna) context window corrected to 272k** (carried
  forward from 0.5.8). The catalog listed the 5.6 generation at 372k; the
  effective window is 272k on both the Codex (ChatGPT subscription) and OpenAI
  direct-API paths. Auto-compaction thresholds, forced `/compact` budgets, and the
  `fermix doctor` context report key off the corrected value; the older `gpt-5.5` /
  `gpt-5.4` / `gpt-5.4-mini` windows are unchanged.
- **Live-voice replies are quieter and shorter.** The realtime seed no longer
  licenses pre-announcing or narrating tool use ("act and lead with the result; a
  slow action stays silent until you have the answer"), and the default length
  tightened to one sentence, two at most — the "or multi-step" clause had made
  narration the default rather than the exception (computer-use especially).
- **Built-in tool triggers lead with when to act, not just when not to.** The
  `when_to_use` for `web_search`/`web_fetch`/`subagents`/`memory_recall` now opens
  with the affirmative trigger (the answer is current/changing, you already have
  the URL, the request fans out, it may depend on stored facts) before its routing
  exclusions — the documented lever for should-call rate on tool-conservative models.
- **Time-sensitive facts are grounded before answering from memory.** A broad
  "Verify, Don't Guess" principle now covers changeable external facts (rates,
  figures, standings), not just local machine/repo state — verify with a tool
  before answering, however sure the model feels. (Raised the capability-eval
  web-research fire rate 32% → 68% with no query changes.)
- **The agent holds an evidence-backed answer under pushback.** A new "Pushback
  Gets Diligence, Not Deference" rule: re-check before conceding a challenge,
  reconcile an apparent contradiction rather than capitulating, and change the
  answer only when evidence changes it — confidence tracks evidence in both
  directions, no caving and no digging in.
- **The default transcription model is now `gpt-4o-mini-transcribe`** (was the
  legacy `whisper-1`) — better accuracy on the same OpenAI endpoint. Set
  `[fermix_core.transcription] model` to pin a different model.

### Fixed

- **Voice calls no longer freeze after a computer-use (or any slow) tool run.**
  The realtime `SessionServer` is now a non-blocking coordinator — tool calls run
  off the session loop on a supervised task, so mic audio, interrupts, and stop
  keep flowing while a tool runs — and the connection handler owns its socket so
  the pet always sees EOF on teardown. (Fixes a four-defect deadlock chain that
  wedged the companion mid-call.)
- **Anthropic models now actually reason on time-sensitive turns.** Opus 4.8 (and
  4.6+/Sonnet 5/Fable/Mythos) runs without thinking unless the request carries
  `thinking: {type: "adaptive"}` — `reasoning_effort` alone only calibrates token
  spend — so the daemon now sends adaptive thinking on models that support it
  (Haiku 4.5 stays gated off). The non-streaming clamp and buffered receive window
  grew to fit thinking plus the visible answer.
- **The OpenAI direct-API (api-key) path works again.** The Responses adapter was
  sending `temperature`, which every model it serves (the gpt-5 reasoning family)
  rejects with a 400 — breaking the whole direct-API catalog (the dev daemon never
  saw it because it rides the Codex OAuth adapter). Temperature is dropped from the
  Responses payloads; ChatCompletions is unaffected.
- **`web_search` no longer degrades to DuckDuckGo after an idle gap.** All seven
  search backends now route through the shared hardened Finch pool (15s idle cap +
  one stale-socket retry) instead of per-request Req options that silently ran on
  an infinite-idle pool — Cloudflare closed those keepalives and Finch handed out
  the deadest one first, so the first searches after idle each burned a dead socket
  (45 occurrences since June). `fermix doctor --full` now starts the pool before
  its live probes.
- **A connect stall on a continuation call no longer kills the whole run.** The
  Codex adapter mislabeled a ~5s TCP/TLS connect stall as between-chunk stream
  starvation and had no retry seam for continuations, so a mid-run blip was fatal
  (and the failure-report delivery died on the same blip). Transport `stage` is now
  a measured value, and continuations get bounded in-place retry for exactly the
  proven zero-data timeout class (2 attempts, no tool replay, no provider switch) —
  including scheduled runs.
- **Scheduled jobs honor their configured timeout.** `Jobs.Runner` resolved
  timeout precedence by key *presence* rather than value, so the Scheduler's
  always-present-nil `timeout_ms` shadowed each job's own `timeout_seconds` /
  `inactivity_timeout_seconds` — jobs set for longer were killed at the 30-minute
  default and the inactivity watchdog never armed. Now keyed on the value.
- **Codex-style API errors surface their detail, and wire booleans are preserved.**
  Provider error composition falls back to a top-level `detail` field (Codex
  `{"detail": …}` errors were showing a generic message), and the introspection
  wire no longer stringifies a bare `true`/`false`/`nil`.
- **Failed voice-note transcription no longer drops silently.** When
  transcription isn't configured, the audio is over the size cap, or the provider
  errors, the sender now receives a specific, actionable reply (not configured →
  run `fermix setup`; too large → the size-cap limit; other failures →
  transcription failed, try again) and no turn is scheduled — previously the
  gateway logged the error and the sender heard nothing. A `[fermix_core.transcription]
  max_file_mb` cap (default 20, aligned with Telegram's bot limit) is enforced
  before download when the size is declared, after download otherwise.

### Internal

- **Multi-OS CI gate + disposable eval/benchmark boxes (M22).** The PR check job
  is now a 3-leg matrix (linux-x64, linux-arm64, macOS-arm64) — 3 of the 4 shipped
  Burrito targets had never run the suite in CI. The eval stack (including the
  tiers too dangerous for a dev machine) runs unattended on disposable cloud boxes,
  a destructive run additionally requires `FERMIX_EVAL_DISPOSABLE=1`, and any failed
  eval tier auto-files a deduped GitHub issue. Branch protection: the required check
  splits into three per-leg names.
- **Eval boxes and the benchmark harness use a hosted Opik + an external judge.**
  Boxes talk to Comet-hosted Opik over its API (the in-box Docker stack is gone),
  and the local harness calls the external judge API directly (`make
  capability-auto` seeds and tears down a throwaway capability daemon); new
  chief-of-staff / epistemic-integrity suites added.
- **compux pinned to v0.5.0 (protocol 3)** — the sidecar library behind computer
  use, carrying the new idle-detection actions the coexistence arbiter uses; the
  fermix pin verifies against the v0.5.0 signed-release checksum.
- Docs: `self_knowledge`, README, and wiki refreshed (reasoning-effort per-model
  ceiling, `schedule_job` timeout args, bootstrap-template drift, FermixPet cask
  migration, provider/channel/voice sections).
## [0.5.8] - 2026-07-12

### Changed

- **GPT-5.6 (Sol, Terra, Luna) context window corrected to 272k.** The catalog
  listed the 5.6 generation at 372k; the effective window is 272k on both the
  Codex (ChatGPT subscription) and OpenAI direct-API paths, which still serve
  the same window for this generation. Auto-compaction thresholds, forced
  `/compact` budgets, and the `fermix doctor` context report now key off the
  corrected value. The older `gpt-5.5` / `gpt-5.4` / `gpt-5.4-mini` windows are
  unchanged.

## [0.5.7] - 2026-07-11

### Added

- **`fermix doctor`'s Computer Use check now names the compux sidecar version.**
  The check reported permission state but never which screen-capture sidecar build
  is installed, so there was no one-glance way to confirm it after a bump. The
  probed result now appends ` · sidecar compux v<vsn>`, and the not-installed
  warning names the target version — sourced from the same `compux` app version
  the daemon resolves the helper by.

### Fixed

- **Sub-agents now run on your primary provider unless you pin one explicitly.**
  A sub-agent model set without an explicit provider resolves on the primary
  provider, instead of being silently re-routed to whichever provider's catalog
  happens to own the model slug. Previously a leftover sub-agent model from a
  different provider (e.g. a `gpt-oss` pin — an Ollama model — kept after
  switching your main provider to Codex) quietly ran delegated workers on that
  other provider rather than your main model; if that provider wasn't running,
  the spawn failed. The setup page's **Sub-agent model** picker also no longer
  surfaces such a stale cross-provider model as the "current" value on the
  primary pane — it shows "Same as main model" and self-heals on the next save.
  To run sub-agents on a non-primary provider, set `subagent_provider` explicitly
  in `[fermix_core.routing]`.
- **`fermix stop`/`restart`/`upgrade` now force-kill a daemon that won't shut down,
  and `upgrade` verifies the daemon came back on the new version.** The service
  commands sent a single `launchctl kill TERM` and reported success the instant
  launchd accepted the signal — not when the process actually died. A daemon whose
  orderly shutdown stalled (a draining agent turn, an open Computer Use session, a
  hung socket) could survive an "upgrade" silently: the on-disk binary was the new
  version while the old BEAM kept running, and every command reported green. Stop
  now captures the job pid, waits a bounded grace for that exact process to exit,
  escalates to SIGKILL if it stalls, and fails loud (with a `kill -9`/reinstall
  hint) only if even that leaves it alive. The post-restart upgrade health check
  now asserts the daemon reports the new version (semver compare against
  `manifest.latest`) rather than merely `{"status":"ok"}`, so a stale daemon
  triggers rollback instead of a false green. Linux/systemd was never affected
  (its default `TimeoutStopSec` already guarantees SIGKILL).

## [0.5.6] - 2026-07-10

### Added

- **GPT-5.6 models (Sol, Terra, Luna) are now in the OpenAI and Codex catalogs.**
  `gpt-5.6-sol` (frontier), `gpt-5.6-terra` (balanced), and `gpt-5.6-luna` (fast,
  affordable) are selectable in the setup wizard and web pane, and `gpt-5.6-sol`
  is now the default model for both the OpenAI (API-key) and Codex (ChatGPT
  subscription) providers on a fresh install. All three carry a 372k context
  window on both access paths (the Codex path and the direct API report the same
  window for this generation). Existing installs that pin a `default_model` are
  unaffected; the earlier `gpt-5.5` / `gpt-5.4` / `gpt-5.4-mini` models remain
  available.
- **`max` reasoning effort is now available for the GPT-5.6 family on OpenAI and
  Codex.** `max` is a gpt-5.6-family capability, so setup offers it only when the
  selected model is a 5.6 model; gpt-5.5/gpt-5.4/gpt-5.4-mini top out at `xhigh`.
  Each model carries its effort ceiling in the catalog, and an over-reaching
  config or routing override self-heals down to the model's ceiling at route
  resolution (e.g. `max` on gpt-5.5 runs as `xhigh`) instead of failing at the
  provider.
- **Grok 4.5 is now in the xAI catalog and is the default Grok model.**
  `grok-4.5` (1M context window, accepts reasoning effort) leads the xAI model
  list, so a fresh xAI setup defaults to it; `grok-4.3` and the other Grok
  models remain available.

### Fixed

- **macOS keychain secrets no longer trigger repeated login-password prompts.**
  Secrets were stored with `security add-generic-password -U -A`, but the open
  ACL (`-A`) only takes effect when an item is created — on an update it left a
  pre-existing item's restrictive ACL in place, so any item first written without
  `-A` (an older Fermix, a manual Keychain entry, or a past "Always Allow") made
  the daemon's headless reads prompt for the login keychain password on every
  access. Each save now deletes the item before re-adding it, so the open ACL
  always applies and the item self-heals; re-run `fermix setup` once to rewrite
  existing items in a single pass.

## [0.5.5] - 2026-07-08

### Fixed

- **Computer Use permissions now attribute to one stable, signed "Fermix" app on
  macOS.** The screen-capture sidecar used to inherit the ad-hoc, per-version
  identity of the daemon that launched it, so macOS Screen Recording /
  Accessibility grants never persisted — every screenshot re-prompted, and each
  upgrade left a new "Fermix" row in System Settings. The sidecar now runs as its
  own Developer-ID-signed, notarized `Fermix.app` (a permanent bundle identity)
  that disclaims TCC responsibility from its parent, so a grant sticks across
  upgrades and every macOS permission Fermix needs — Screen Recording,
  Accessibility, and the voice companion's Microphone — shows as a single
  **Fermix** app with its icon. The setup Plugins page gains a **Grant macOS
  permissions** button that raises the prompts up front (and registers the app in
  System Settings) instead of surprising you on the first screenshot.
  - _Upgrading from a pre-release build:_ if Computer Use reports a missing
    permission even though the "Fermix" box looks checked, a stale grant from the
    old build is shadowing the signed one — remove the "Fermix" row under System
    Settings ▸ Screen Recording (or run `tccutil reset ScreenCapture
    io.tezra.fermix.computer-use`) and grant again. First-time installs are
    unaffected.
  - _Icon cache:_ the new row may briefly show a generic icon until macOS
    refreshes its icon cache (a relogin, or `killall Dock`).
- **Upgraded voice configs with any official OpenAI voice no longer crash the
  daemon.** 0.5.4 validated the Realtime `voice` against only the four curated
  dropdown options (marin/sage/verse/cedar), but earlier Fermix accepted any
  voice — so a config carrying `alloy`, `echo`, or another official voice raised
  during config normalization, which runs on both setup render and daemon
  boot/readiness. Validation now accepts the full official OpenAI voice set
  (alloy, ash, ballad, coral, echo, sage, shimmer, verse, marin, cedar); the
  setup dropdown still lists the recommended voices first.
- **The setup page reconnects itself after "Apply & restart".** Restarting the
  daemon from the setup UI briefly stops the web server; the page had relied on
  LiveView's default reconnect, which could strand the browser on a terminal
  "can't connect" error during the few seconds of downtime — even though the
  daemon comes back fine (the setup session survives because `secret_key_base`
  is persisted, not regenerated per boot). The "Restarting…" overlay now waits
  for the daemon to go down and come back, then reloads, so the page returns on
  its own instead of needing a manual `fermix setup`.
- **OAuth tokens refresh proactively, and a rotated refresh token is never
  reused.** The daemon refreshed tokens only lazily — on use, within 10 seconds
  of expiry, with no background timer — and refreshed from an in-memory copy of
  the refresh token. If that token was rotated out-of-band (by a `fermix
  doctor`/setup auth probe, or a second daemon on the same account), the daemon
  could reuse the now-consumed token, and providers like Codex invalidate the
  entire session when a rotated refresh token is reused ("your session has
  ended"). `TokenManager` now (a) schedules a single proactive refresh a few
  minutes before expiry — one timer per token, no polling — so an idle daemon
  keeps its token warm, and (b) always refreshes from the latest token persisted
  on disk, so a rotated token is never reused. Recovery from an already-ended
  session is still `fermix auth login`.

## [0.5.4] - 2026-07-07

### Fixed

- **Hung skill and shell commands are fully terminated instead of leaking.** A
  command that spawned a subprocess (a skill running `python`/`node`/`uv`) and
  then timed out had only its direct shell child killed — the grandchild was
  orphaned to the operating system and kept running, in one case for days at
  high CPU. The command runner now signals the whole process group, so every
  descendant is reaped with the timeout.
- **The installed daemon no longer runs at background CPU priority.** Its
  service definition requested macOS's `Background` (`darwinbg`) QoS band, which
  throttles the daemon and everything it spawns whenever the machine is under
  load — so the setup page, keychain reads, and restarts crawled in the
  brew-installed daemon while the foreground development process (unthrottled)
  stayed fast under the same load. The service now runs at `Standard` priority;
  the change reconciles onto an already-installed unit on the next `fermix
  setup`.
- **`fermix restart` and `fermix upgrade` no longer hard-kill the daemon.** They
  kicked the service with launchctl's `-k` (an immediate `SIGKILL`) and the unit
  had no shutdown grace, so a restart could kill the daemon mid-drain and — with
  KeepAlive — bounce it in a relaunch loop (the setup page appearing to "keep
  reloading"). Restart is now a graceful `SIGTERM` plus a shutdown-timeout
  headroom, so in-flight work drains first.
- **A permanently-unreachable MCP server no longer respawns forever.** After a
  server exhausted its discovery retries and logged "giving up", it was
  immediately restarted and tried again — an endless loop that spawned a new
  helper process every few seconds. A server that gives up is now quarantined
  until the next configuration or plugin change, while a genuine transport blip
  still reconnects.
- **The setup page no longer reads the OS keychain to build its prompts.**
  Prompt building resolved every stored secret from the keychain on each page
  load, though it only needs to know whether each secret is present. It now
  tests presence without resolving, removing another batch of `security`
  subprocesses from the setup path.
- **A wedged host runtime can no longer hang the setup page.** The probe that
  runs `<runtime> --version` (for plugins that need `node`/`python` on the host)
  had no timeout; a stuck runtime blocked the page render indefinitely. The
  probe is now bounded and reaps a stuck process.

### Added

- **The voice companion's model, voice, and reasoning effort are now selectable
  in setup.** The web setup Voice pane has dropdowns for the Realtime model
  (`gpt-realtime-2.1-mini`, `gpt-realtime-2.1`, `gpt-realtime-2`), the voice
  (Marin, Sage, Verse, Cedar), and a new **reasoning effort** setting
  (`minimal`/`low`/`medium`/`high`/`xhigh`). Reasoning effort is sent on the
  OpenAI Realtime `session.update` (`[fermix_core.realtime] reasoning_effort`,
  default `low` — OpenAI's recommended starting point for a voice agent); it was
  previously left to the API default. The model/voice/effort option lists have a
  single source of truth (`FermixCore.Realtime.Config`) that both the config
  validator and the setup dropdowns read.

### Changed

- **The realtime voice is now chosen from a dropdown** (Marin, Sage, Verse,
  Cedar) instead of a free-text field, and the config validates the voice
  against that list.
- **The default live-voice instructions (`REALTIME.md`) were rewritten to
  OpenAI's realtime prompting guidelines.** Labeled sections and tighter rules:
  lead with the answer in one or two sentences, no filler openers, and no
  trailing "anything else?" / "let me know if you want more" offers; a
  truthfulness rule (report only what a tool actually returned, say plainly when
  one fails, never present a guess as fact); an explicit act-by-default stance
  that still confirms by voice only before irreversible actions; and a rule to
  look up current or changeable facts (news, live results, prices, schedules)
  with a tool instead of answering from stale training data. Ships as the seeded
  default for new setups; an existing `REALTIME.md` is left untouched.

## [0.5.3] - 2026-07-06

### Fixed

- **The setup page no longer reads the OS keychain on every load.** Computing
  the "restart required" banner reloaded the persisted config with secret
  resolution on, spawning one `security` subprocess per stored secret on every
  page mount (twice per load — LiveView mounts a page twice). On a keychain
  that answers slowly this made the setup page take minutes; on 0.4.2's
  plaintext config it was instant, which is why the slowdown only appeared
  after the keychain move. The comparison now happens at the `@keyring`
  sentinel level — pure, in-memory, zero keychain reads on the web path.

### Added

- **Computer Use now installs.** The `compux` native helper has its first
  published release (v0.3.0): Developer-ID signed and notarized for
  Apple-Silicon macOS, plus Linux x86_64. Enabling Computer Use downloads the
  helper, verifies its sha256 against the pinned checksum map, and — on macOS
  — Gatekeeper accepts it as a notarized Developer ID binary, so the
  Accessibility/Screen Recording grants survive upgrades. Also fixes a latent
  TLS bug in the helper download (Erlang `:httpc` rejected GitHub's wildcard
  release-asset certificate), which would have failed the install for every
  user. Intel-mac and ARM-Linux remain unpublished for now and keep the
  honest "not published for this platform" message.
- **Global log secret redaction.** All log output — file and console, crash
  reports included — now passes through a redacting formatter that replaces
  credential-shaped tokens (OpenAI/Anthropic `sk-…`, GitHub, Slack, xAI,
  Google, Telegram bot tokens, AWS key ids, bearer headers) with
  `[REDACTED:<vendor>]` markers. Defense-in-depth for the 0.5.2 crash-report
  leak class: existing redaction was path-specific and could not see what an
  unforeseen crash dump carries.

### Changed

- **Daemon boot resolves keychain secrets in parallel.** Boot previously read
  each `@keyring` secret sequentially — one `security`/`secret-tool`
  subprocess at a time. A config with 15 stored secrets paid ~0.6s at every
  start (measured: 71ms parallel), and a degraded keychain (3s timeout per
  read) paid 45 seconds where it now pays ~6. Reads fan out over a bounded
  task pool; failure semantics are unchanged (warn loudly, keep the sentinel,
  never crash boot).
- **`fermix setup` waits up to 60s (was 30s) for the daemon before giving up
  on opening the browser.** A healthy boot opens the browser the moment the
  endpoint answers; the longer window only helps a slow-but-healthy boot
  auto-open instead of printing the URL.

## [0.5.2] - 2026-07-06

### Fixed

- **A slow keychain read can no longer crash the setup page or leak a secret to
  the log.** When `security` returned a secret just after its timeout,
  `CommandRunner` left that output — the raw secret — in the calling process's
  mailbox; a GenServer caller (the setup LiveView, `BootReport`) then crashed on
  the unexpected port message and the secret was written into the crash log. The
  runner now drains and flushes any late child output on timeout, so it never
  reaches the caller.
- **Honest Computer Use install error.** A failed Computer Use install now says
  the native helper "hasn't been published for this platform yet" rather than
  "…for this Fermix version yet", which wrongly implied a `fermix upgrade` would
  help. (The helper's first release is still pending.)

### Changed

- **macOS keychain secrets are stored with an open access list (`-A`).** Without
  it, each item's ACL is pinned to the exact code signature of the writing
  binary; the daemon — an ad-hoc-signed, per-version binary the keychain can't
  reliably match — is then treated as an untrusted app and macOS blocks every
  read on an authorization prompt the headless service can't answer, so reads
  hang and time out (slow boot, slow/failed setup). `-A` lets the daemon read
  headlessly. Trade-off: any process running as the same user can read the item
  without a prompt — no weaker than the pre-keychain plaintext-in-config
  baseline, and still keychain-stored. The proper long-term fix is Developer-ID
  signing the release binary. Existing secrets keep their old ACL until
  re-stored (re-enter them in `fermix setup`, or `security add-generic-password
  -U -A …`).

### Fixed

- **The daemon no longer crashes at boot when the login keychain is locked.** A
  required secret stored under `@keyring` (e.g. `OPENAI_API_KEY`) whose keychain
  read timed out — common when the login keychain is locked or slow at daemon
  launch — raised during config hydration and took down the whole node, leaving
  the setup UI (the very surface used to fix it) unreachable. Boot now leaves the
  `@keyring` sentinel in place and logs the failure (the same graceful handling
  optional secrets already had) instead of crashing; the secret resolves on the
  next boot once the keychain is reachable.
- **`fermix setup` no longer opens the browser before the endpoint is live.** On a
  readiness timeout the launcher printed the URL but still opened the browser,
  landing on "Safari can't connect to the server". It now opens the browser only
  once the endpoint actually answers; on timeout it hands back the URL to open
  manually.
- **The setup 403 page is now actionable.** Reaching the token-gated `/setup` page
  without an authorized session returns `setup authorization required` plus a line
  telling you to run `fermix setup` (the only thing that authorizes a browser
  session), instead of a bare error.

## [0.5.0] - 2026-07-04

### Added

- **Computer Use is now backed by the standalone `compux` library.** The native
  computer-use sidecar was extracted into a separate signed binary (mechanism in
  `compux`, policy in Fermix). This release wires Fermix to it, ships the compux
  v0.2/v0.3 action set, surfaces the screenshot cursor, and gives the Computer
  Use setup card its own name and logo. Computer use can also run over realtime
  voice now, across one shared untrusted boundary. Still experimental and off by
  default.
- **Emoji-reaction acknowledgements.** A pure acknowledgement ("ok", "thanks",
  👍) is answered with a message-level emoji reaction instead of a text bubble,
  across all reaction-capable channels (Telegram, Discord, WhatsApp, Signal,
  Slack). A delivered reaction with no accompanying text ends the turn without a
  continuation LLM call, roughly halving ack latency.
- **Chief-of-staff prompt surgery (safe subset)** landed in the operating prompt.
- **Plugin auth failures are agent-actionable**, and stale OAuth tokens are now
  flagged in the provider badge and `fermix doctor`.

### Performance

- **Sandbox path checks no longer recompute their invariant root sets.**
  `read_path`/`write_path`/`working_dir` resolve the protected and effective root
  sets once per call instead of ~3×, and `content_search`/`glob_search` validate
  their candidates through a single batched `Sandbox.read_paths/3` instead of a
  per-file `lstat`/`ls` syscall storm. Behavior-preserving: identical allow/deny
  decisions, `cond` order, and deny audit traces.
- **Album image downloads run concurrently.** Multi-image attachments (e.g. a
  Telegram media group of up to 10 images) are fetched in parallel (bounded)
  instead of serially, cutting pre-turn latency from the sum of the downloads
  toward the slowest single one. Ordering, all-or-nothing fail-loud, and
  temp-file cleanup are preserved.

### Fixed

- **Security:** `git_write` can no longer reach an `ext::` RCE — `GIT_ALLOW_PROTOCOL`
  is pinned so a `git pull` cannot invoke an external protocol helper.
- **Security:** the home page no longer mints a `/setup` launch token to any
  visitor.
- **Computer use fails closed on host control for detached `/background` runs**,
  and picks up the compux stop-kill and display-asleep fail-fast paths.
- **Scheduled deliveries no longer drop on a Finch pool-checkout timeout**
  (wake-from-sleep pool starvation).
- **FermixPet stays in its speaking look for the whole spoken reply.** The macOS
  voice companion previously flipped back to the listening face as soon as the
  model finished *generating*, even though the buffered voice kept playing for
  seconds after; it now tracks actual audio playback (face, glow, controls, and
  motion), leaving the microphone/turn-taking state machine untouched.

### Changed

- **Removed the `watch` construct**, parked pending a redesign.
- **FermixPet mascot animation feels more alive** on the existing art — no new
  assets or dependencies: eye blinks on the open-eyed states, motion that eases
  between states instead of snapping, a smoothed audio-reactive speaking pulse,
  and a corrected speaking-face offset. The animation timeline now pauses when
  the pet window is hidden to save energy.

## [0.4.2] - 2026-06-28

### Added — Computer Use is now installable (signed catalog plugin)

- The computer-use native sidecar ships as a cosign-signed catalog plugin
  (`computer_use_sidecar`): install it (`fermix plugins install
  computer_use_sidecar`), then turn computer use on by flipping
  `[fermix_core.computer_use] enabled`. 0.4.0 shipped the runtime + safety
  floor but not the signed binary; it now installs through the normal plugin
  flow. Still **experimental and off by default** — registered for the model
  only once enabled and `ready?` (binary installed + OS permissions granted),
  with the `access` posture derived 1:1 from `[sandbox] mode` plus the
  attended-origin gate.
- Supported platforms: **Apple Silicon (M-series) macOS and Linux x86_64**.
  Intel Macs are not supported — install fails cleanly with `no_build_for_target`.
- The sidecar binary is cross-compiled per target and published as a per-target
  signed release, then pinned into the bundled plugin catalog (`index.json`).
  The plugin release pipeline and the catalog sync gained a native-build path
  (per-target tarballs) without weakening the mandatory sha256 + cosign install
  verification.

## [0.4.1] - 2026-06-27

### Added — Slack, Discord, and AgentMail plugins
- The three M16 static-secret (`api_key`) communication plugins now ship in the
  bundled catalog: `fermix plugins install slack | discord | agentmail`, then
  `enable` and set the credential (`SLACK_BOT_TOKEN` / `DISCORD_BOT_TOKEN` /
  `AGENTMAIL_API_KEY`). 0.4.0 shipped the api_key HTTP-rail runtime that runs
  them, but the plugin packages themselves were not yet released, so they did
  not appear in the catalog. They are now published as signed releases in
  `fermix-plugins` and synced into the bundled plugin index (`index.json`).

## [0.4.0] - 2026-06-27

### Added — Media Generation (M15)
- `generate_image` built-in tool over a modular `FermixCore.Media.Backend`
  surface (OpenAI / Google / xAI image backends, OpenAI transcription), plus
  the multimodal reply / attachment / browser plumbing that carries generated
  and returned images through to the channel.

### Added — Inbound Multimodal Images
- Inbound images on media-capable channels are downloaded at the gateway
  (sibling to audio transcription) and passed to the model as image content;
  an image whose resolved model cannot accept vision fails loud rather than
  being dropped silently. Each provider encodes one neutral image part at its
  own edge (Anthropic base64 blocks; OpenAI Responses/Codex/xAI `input_image`;
  ChatCompletions `image_url` for OpenRouter/Mistral/Ollama), so the text-only
  request shape is byte-unchanged and prompt caching is unaffected.
- Multi-image messages are coalesced into one turn (shared, non-blocking
  `Gateway.AlbumBuffer`) so the agent sees every image together: Telegram by
  `media_group_id`, WhatsApp per-image webhooks by a per-sender debounce. This
  also removes the ~50s Telegram album delay (the flush timer no longer sits
  behind the `getUpdates` long-poll). New CLI `ask --attach PATH`.

### Added — Plugin runtime for static-secret (api_key) integrations (M16)
- The HTTP-rail `api_key` plugin runtime — the shared static-secret slice across
  plugin secret paths, migration, and the setup CLI / wizard / doctor / web UI
  (Bearer auth by default, `Bot` for providers like Discord/Slack), with OAuth
  scaffolding retained for deferred `search.messages`. This shipped the runtime
  that *runs* static-secret plugins; the Slack, Discord, and AgentMail plugin
  **packages** were not released in 0.4.0 and so did not appear in the catalog —
  they ship in 0.4.1.

### Added — Soul Self-Curation (`/soul`)
- Owner-only `/soul` channel command and the `SoulCuration` core module: an
  owner-driven, never-autonomous path to review, apply, revert, and reset the
  agent's persona file (`SOUL.md`). `/soul review` drafts a versioned edit
  through one bounded provider call that advertises no tools and never writes;
  `:review` is subtle and voice-preserving (declining is the common outcome),
  `:suggest` follows an explicit instruction with proportional scope.
  `--with-context` folds a hard-bounded window of the owner's own recent
  messages in as labeled evidence (guest turns filtered out). Every write goes
  through the resource registry (versioned and itself revertable) behind a
  propose → token → `/soul apply` confirmation; prompt-injection markers in
  source memory are surfaced on the diff. Apply invalidates the MainAgent's
  cached runtime context so a new persona takes effect without a restart.

### Added — Assistant Naming
- An "Assistant name" field in the personalization step (CLI wizard + web
  setup). The name is identity, so it persists to `[fermix_core.agent].name` —
  the source of truth that seeds `IDENTITY.md` — not the personalization block.
  Blank keeps the current/default name (`fermix`).

### Added — Web Search (Firecrawl backend)
- Firecrawl (`api.firecrawl.dev/v2/search`) as a seventh `web_search` backend
  alongside duckduckgo / tavily / exa / parallel / brave / perplexity.
  Cloud-only, snippet-only, Bearer auth with a 500-char query pre-flight and
  shared error mapping, wired through the secret paths, config, wizard, and web
  setup UI.

### Added — Computer Use (host / browser GUI control) — EXPERIMENTAL
- Source-only host/browser GUI control: a `computer_use` tool, the
  `FermixCore.ComputerUse` session / config / safety modules, and a signed
  Rust sidecar (`native/computer-use-sidecar`). Its access posture derives 1:1
  from the existing `[sandbox]` mode (`strict` refuses all mutating actions;
  `standard` confirms irreversible actions; `open` confirms only catastrophic
  ones), with hard floors (strict-refuse, attended-origin gate) orthogonal to
  access. **EXPERIMENTAL and disabled in the production catalog** — it is not
  wired into the default seeder/supervisor and ships off.

### Added — Scheduled Jobs (provider/model pinning)
- Optional provider/model route pinning on `schedule_job` and `update_job`,
  validated by a shared `validate_route_pin/1` (both-or-neither; the provider
  must be a known, configured provider per the same catalog `Jobs.Runner`
  gates against, so the tool-boundary check cannot drift). The registry
  persists the pin and the job payload surfaces it; an unpinned job keeps using
  the global `[fermix_core.routing]` `cron_*` default.
- `update_job` accepts a `clear_route_pin` boolean that un-pins a job's
  provider/model back to default routing (clears both atomically). It is
  mutually exclusive with `provider`/`model` — supplying those re-pins instead,
  and combining a clear with a pin is rejected.

### Added — Centralized Timeouts
- `FermixCore.Timeouts` (named failure deadlines + `expired/3`) and a
  `Timeouts.Telemetry` emitter for one stable `[:fermix, :timeout, :expired]`
  event, wired into both the JSONL `Trace.TelemetryHandler` and `fermix_opik`.
  First adopter: the computer-use Port timeout, which now fires a named
  `expired(:cu_sidecar_action, ...)` and poison-resets the sidecar instead of
  surfacing a cryptic "received unexpected message".

### Changed — Web Fetch (JSON passthrough)
- When a fetched URL serves JSON, `web_fetch` now renders it verbatim instead
  of running it through HTML text extraction (which garbled it). The binary
  HTML path and the size cap are unchanged; the too-large guard still runs
  first on the raw bytes.

### Changed — Provider Resilience (transient retry & friendly 429)
- A bounded same-provider transient retry under the failover executor (new
  `Providers.Transient` classifier) so connection-unavailable and transient
  transport/5xx flakes self-heal on interactive turns and all surfaces, not
  just cron. Cron keeps its own deadline-bounded outer backoff, opts out of the
  inner retry, and retries only the fast pool-checkout race so a slow provider
  `:timeout` can never push a run past its configured job timeout.
- Rate-limit / quota errors now carry `resets_at` / `plan_type` from the body
  and surface a friendly "usage limit — try again in ~N min" message instead of
  a raw error tuple.
- A routing pairing guard: `RoutingOverrides` rejects an explicit provider
  paired with a model the catalog knows under a different provider, and
  `model_routing_config` validates the merged routing on every set, so no
  automated path can persist a mis-pairing.

### Changed — Browser Lifecycle Bounds
- Fermix-managed Chrome no longer accumulates tabs and instances. A per-Chrome
  tab cap (`max_tabs`, default 10) closes the oldest non-active tab past the
  cap; one-shot/loopback conversations (CLI `ask`, daemon) reap their browser
  at turn end instead of pinning a Chrome for the 15-minute idle TTL, while
  remote interactive channels keep their warm Chrome for follow-ups. Subagents
  inherit the parent conversation's browser scope (one shared Chrome), and
  `:auto` profiles launch with `--remote-debugging-port=0` and read the real
  port from `DevToolsActivePort`, removing the check-then-bind race two cold
  starts had on the shared range (the now-dead `cdp_port_range` config is
  dropped).

### Changed — Replayed Screenshot Retention
- `ScreenshotRetention` keeps image bytes only in the most-recent N screenshot
  carriers across the assembled history (Anthropic + OpenAI chat/responses/
  codex), eliding older ones to a text marker, replacing the inverted per-turn
  prune in the agent loop.

### Changed — Memory tuning surfaces cadence, not the extraction timeout
- The setup page's Memory tuning pane (and the CLI wizard's memory prompt) now
  exposes **Review interval (hours)** — the background memory-review cadence —
  instead of the extraction timeout. The timeout is not a knob worth operator
  attention.
- `memory.extraction_timeout_ms` is removed as a config key. The memory review
  is a buffered LLM call and now inherits the centralized `:llm_buffered`
  ceiling from `FermixCore.Net.TimeoutPolicy`, exactly like every other
  buffered turn — one timeout table instead of a bespoke per-feature knob. The
  review claim-lock TTL derives from that same value. Hand-edited
  `extraction_timeout_ms` entries in `config.toml` are ignored.

### Changed — Reply-path performance
- Cut redundant per-iteration work on the agent reply path, behavior-preserving
  (telemetry, security decisions, and trace routing are unchanged): the
  turn-invariant tool-schema byte metrics are now computed once per turn and
  carried in `provider_state` instead of re-encoded on every provider call
  (Anthropic / OpenAI Responses / Codex / xAI); the sandbox resolves its config
  and symlink-resolving protected-roots list once per shell command instead of
  twice; and `Trace.TelemetryHandler` reads each event's definition from its
  handler config rather than rebuilding and linear-scanning the definition list
  on every emitted event.

### Changed — Auto-compaction triggers on real provider token usage
- Preflight auto-compaction now gates on the real provider-reported
  `context_tokens` (the same measure the post-delivery pass already uses),
  tracked per conversation in `MainAgent` (pruned, written off the reply path)
  and read through `turn_state` — instead of a `byte_size/4` estimate dispatched
  through a tiktoken NIF that never existed. The dead NIF reflection is removed;
  a single byte-length estimate remains only for the compactor's per-message
  split. Cold conversations with no prior measurement skip the preflight
  cleanly (the post-delivery pass still catches them).

### Changed — Agent operating principles (prompt)
- Two `FERMIX.md` rules drawn from live traces: change runtime state through the
  owning tool or config, never by editing the source, database, or config it
  runs on; and treat a fact tool-verified earlier in the same conversation as
  current evidence — answer a restatement from it and re-verify only when the
  state could have changed, rather than re-running the whole investigation.

### Fixed — web_fetch crash on non-UTF-8 pages
- `web_fetch` raised on a page served in a non-UTF-8 charset (e.g. Latin-1): the
  unicode-flagged regex in the HTML text renderer hit invalid UTF-8 bytes and
  crashed the tool (and would have broken JSON-encoding the result). The body is
  now normalized to valid UTF-8 at the fetch boundary (invalid sequences →
  U+FFFD; valid bodies pass through unchanged), so the whole pipeline and the
  returned text are valid UTF-8.

### Fixed — Phantom empty Opik traces from late stream:block events
- In block streaming, a `stream:block` telemetry event firing after the turn's
  trace had already closed lazily resurrected a parentless, empty trace that the
  sweep then exported to Opik (the "empty trace after each query"). Late
  `:block` events now attach only if the session is still open and otherwise
  drop, mirroring the `:seal`/`:discard` handling.

### Fixed — Assistant Name reconcile on boot
- `IDENTITY.md` was seeded once and never rewritten, so changing
  `[fermix_core.agent].name` never reached the file the model reads and the
  agent kept answering with the originally-seeded name. `Prompt.IdentityName`
  now reconciles on boot (idempotent, fail-soft): when a name is explicitly
  configured and differs from the file's `**Name:**` line, it rewrites only
  that line, preserving other operator edits. A blank/unset name is a
  deliberate no-op.

### Security — Git sandbox-escape flag hardening
- `git_write` passed model-supplied args to `git` unfiltered, allowing
  `git pull --upload-pack=<cmd>` argument-injection-to-RCE (`git_read` had a
  denylist but `git_write` did not). A prefix-aware flag denylist is now
  centralized in the shared `GitCommand.run` sink both tools call, so every git
  tool is covered uniformly and abbreviations (e.g. `--upload-pac=`) are caught
  too. `git_read` keeps its read-specific positional-path checks locally.

## [0.3.1] - 2026-06-16

### Fixed — Plugin install under the OS-service daemon
- Plugin installation from the web setup page failed for **every** plugin
  with a misleading `signature invalid — refusing.` The OS-service unit
  (launchd `.plist` / systemd unit) carried no `PATH`, so the supervised
  daemon inherited a bare `PATH` that omits the Homebrew prefix where
  `cosign` lives. Signature verification shells out to `cosign`;
  `System.find_executable("cosign")` returned `nil`, the install pipeline
  reported `{:verification_failed, :cosign_not_installed}`, and the page
  rendered it as a bad signature. The signature was never actually checked.
  The same daemon ran fine in a dev shell (where `cosign` is on `PATH`),
  which masked the problem. `fermix service install` now pins a `PATH` in
  the unit file — leading with the directory `fermix` itself was installed
  into (its sibling `cosign` on a Homebrew install) followed by the standard
  system and Homebrew bin directories — so the daemon resolves `cosign` (and
  brew-installed MCP runtimes like `node`/`python`) the same way an
  interactive shell does.
- `fermix setup` now **self-heals a drifted service unit**: when an already
  installed unit no longer matches what the current binary would write (e.g.
  after an upgrade changed the template or the computed `PATH`), setup rewrites
  and reloads it instead of merely restarting the stale one. So upgrading and
  re-running `fermix setup` is enough to pick up the new `PATH` — the manual
  `fermix service install` becomes an escape hatch, not a required step, and
  any future unit-file change reaches existing installs automatically. An
  unchanged unit is still just restarted (no needless reinstall).
- The web setup page no longer reports a missing `cosign` binary as
  `signature invalid`; it now says `cosign not found — install it to verify
  plugin signatures (e.g. \`brew install cosign\`).`, distinguishing an
  environment problem from a genuinely bad signature.

## [0.3.0] - 2026-06-16

### Added — Provider Expansion (M12)
- OpenRouter (`openrouter`) and Ollama (`ollama`) as first-class LLM
  providers: primary/fallback selection, sub-agent and cron routing, CLI
  wizard + web setup panes, doctor probes, and telemetry/Opik attribution.
  OpenRouter rides Chat Completions with vendor-prefixed model ids and
  static app-attribution headers; Ollama is keyless against the local
  OpenAI-compat endpoint (`base_url` presence marks it configured) with a
  300s receive timeout and a doctor probe that checks the *served*
  `num_ctx` against the catalog window via the native `/api/show`.
- `FermixCore.Providers.Descriptor`: a static provider registry (labels,
  auth modes, setup fields, config-key allowlists, default base URLs) that
  routing, selection, config, the setup wizard, web setup, doctor,
  readiness, and health now all derive from instead of hand-maintained
  provider lists.
- Setup-page live model discovery (`FermixCore.Providers.ModelListing`):
  the Ollama pane probes the configured server URL and lists only the
  locally installed models; the OpenRouter pane lists the live upstream
  tool-capable catalog. Fetch failures show loud guidance plus a free-form
  model input. The "Model behavior" panel is hidden for providers without
  effort/fast knobs.

### Added — Mistral Provider
- Mistral (`mistral`) as the seventh first-class provider, riding the
  OpenAI ChatCompletions adapter (api-key only, no reasoning-effort) and
  exposing three rolling `-latest` tiers (large/medium/small) on a
  128k-context catalog through `FermixCore.Providers.Descriptor`. Adds
  `mistral_api_key` / `MISTRAL_API_KEY` across secret paths, wizard, CLI
  setup, the mix task, and `runtime.exs`; a `probe_mistral` doctor auth
  check; and Opik attribution. Canonical provider order is now
  `openai_codex, openai, anthropic, xai, openrouter, mistral, ollama`.

### Added — Sub-agent & Cron Model Selection
- `[fermix_core.routing]` `subagent_*` / `cron_*` keys
  (provider/model/reasoning_effort) give delegated `subagents` workers and
  unpinned cron jobs a smaller/cheaper model and thinking level without
  ever changing the main agent's model; unset keys inherit the main model.
  New `FermixCore.Providers.RoutingOverrides` reads and validates them,
  overlaying effort per-route (clamped per provider) so the inherited
  failover chain is preserved. Surfaced through `config.toml`, the setup
  wizard, the web setup page (sub-agent select shown only on the primary
  provider's pane), the `model_routing_config` tool, an optional on-the-fly
  per-call `model` arg on the `subagents` tool (provider inferred from the
  slug), and `fermix doctor` validation.

### Added — Deferred Tool Catalog
- Lazy tool-discovery surface so the model fetches tool schemas on demand
  instead of carrying the full catalog in every prompt.
  `FermixCore.Capabilities.Deferral` partitions trust-filtered capabilities
  into advertised (full schemas on the wire) and deferred (plugin/MCP tools
  — names stay in the prompt prose, schemas load on demand) sets, with
  three new bridge tools: `tool_search` (BM25 over the live registry),
  `tool_describe`, and `tool_call`. Gated by a single
  `[fermix_core.tools.tool_search] enabled` boolean; disabled is
  byte-identical to the inline catalog.
- `FermixCore.Prompt.ModelOverlays` for constrained per-model-family prompt
  overlays appended at the end of the instructions (currently only the
  Codex/GPT-5 family), preserving the cached prefix.

### Added — Plugin Distribution (M8 / M8.1)
- External plugin distribution: plugins now live in the
  `tezra-io/fermix-plugins` repo and reach users as signed, versioned
  installs. The install pipeline streams the artifact
  (`Net.StreamDownload`), sha256-checks it, runs `cosign verify-blob` with
  the certificate identity pinned to
  `release-plugin.yml@refs/tags/<name>/v<version>`, guards the archive
  against traversal/symlink/zip-bomb attacks, enforces a content boundary,
  decodes the manifest, verifies the `h1` hash, and atomically activates
  into a versioned store under `$FERMIX_HOME/plugins` (cross-VM lock,
  pin/rollback/gc, `SafeRm`-disciplined deletes). Modules under
  `FermixCore.Plugins.Dist.*` (`Installer`, `Store`, `Archive`, `Index`,
  `Lock`, `Verifier.Cosign`).
- Static plugin catalog: `apps/fermix_core/priv/plugins/index.json` is
  checked into the repo and shipped inside the release binary as the only
  catalog source — no remote index, no refresh, no boot-time refresh, no
  downgrade guard. New plugins reach users with the next Fermix release.
  `scripts/release/sync_plugin_catalog.py` regenerates the catalog from
  `fermix-plugins` releases and downloads, sha256-checks, and
  cosign-verifies every artifact pin it writes.
- Two plugin execution rails. Declarative HTTP rail: a template-grammar
  interpreter (`FermixCore.Plugins.Http.*` — `Template`, `Interpreter`,
  `ParamSchema`, `Extract`) with a param schema, SSRF floor, bounded
  pagination, and response extraction; the Google manifests are now
  expressed as in-VM HTTP templates (`ToolExecutor` shrinks 1042 -> 827
  lines). MCP rail: `Dist.McpSource` materializes server specs,
  `MCP.Supervisor.reload/0` starts/stops the per-plugin child (disable
  stops the process), a host-runtime probe gates install, and a `Status`
  ladder (`:not_installed` / `:incompatible` / `:missing_host_runtime` /
  `:needs_config`) surfaces readiness in the prompt catalog.
- `fermix plugins` CLI verbs: `install`, `installed`, `uninstall`,
  `upgrade`, `pin`, `gc`, and `config`, plus a `plugins_apply` daemon
  control-socket method so a running daemon reloads after a change.
  `fermix doctor` gains plugin checks.
- Setup-page plugin catalog: cards with inline logos, install-on-connect,
  and per-stage error prose. Per-plugin manifest config entries are
  collected at Connect time (web form / `fermix plugins config set`),
  persisted to TOML, and injected into the plugin env. A
  `[fermix_core.plugins] dev_local` author loop lets plugin developers
  point at a local build.

### Added — Plugin OAuth Providers (M8 §9.1)
- OAuth provider registry on the existing PKCE-loopback engine
  (`FermixCore.Auth.OAuthProviders`): `google`, `github`, and `notion`
  provider definitions. GitHub uses `Accept: application/json`,
  comma-separated scopes, and a port-wildcarded loopback; Notion uses HTTP
  Basic-auth token exchange on fixed loopback port 1458. Refresh dispatch
  is deduplicated through the registry, client secrets are keychained via
  `SecretPaths`, and the setup page renders a per-provider OAuth-client
  form. `oauth2` manifests may declare empty scopes for page-picker
  providers.
- X (Twitter) OAuth provider so the X HTTP-rail plugin (`x/v1.0.0`)
  connects through the PKCE-loopback engine: `x.com` authorize, `api.x.com`
  token, HTTP Basic confidential-client exchange, fixed loopback port 1459,
  redirect host `127.0.0.1` (X's portal accepts the IP, not `localhost`).
  Added to `Config @registry_oauth_providers`, an `X_OAUTH_CLIENT_SECRET`
  keychain path, the setup-page provider list (display "X", port 1459) with
  OAuth help tooltip, and an agent plugin-surface steer (`x_*` owns
  X/Twitter, not the browser).

### Added — Wave-1 Plugins (M8.1)
- Wave-1 plugins published to the bundled catalog: `github`, `notion`,
  `obsidian`, and `x`. The catalog was re-synced across the release to
  track upstream releases — Obsidian gained a branded card logo (1.0.1),
  then a cleaned-up logo (1.0.2), and GitHub/Notion/Obsidian (1.0.3)/X
  picked up clearer, more token-efficient tool and skill descriptions. Each
  pin is re-downloaded and cosign-verified by the sync script.

### Added — Scheduled Agents (M4.11)
- Scheduled jobs can be bound to an existing skill at create time
  (`schedule_job` `skill_name`), so the future run executes inside that
  skill's tool/policy confinement — its `allowed_tools` and capability
  policy are intersected with the job's, never widened; `Jobs.Runner`
  enforces the intersection and unknown skill names are rejected up front.
- New scheduled-job tools: `run_job_now` fires a job immediately and out of
  band through the same isolated runner (trigger `manual`) while leaving the
  timed cadence untouched, refusing a paused, disabled, expired, or
  already-running job (atomic claim via `Repo.claim_job_now`);
  `list_job_runs` and `get_job_run` read a job's execution history and one
  run in full (status, trigger, timing, prompt snapshot, token usage,
  outcome); `skill_reload` re-scans the skill directories and refreshes the
  running agent in place — reporting added/removed/changed names and load
  errors — without restarting the daemon.
- `list_jobs` payloads now include `task_prompt` (the job's current
  instructions) and `get_job_run` includes the `task_prompt` the run
  actually executed, sourced from the run's recorded `job_config_snapshot`
  so it reflects the instructions at run time rather than the
  possibly-since-edited current text (runs recorded before this change
  return null). The agent no longer has to read `scheduled_jobs.task_prompt`
  straight out of `memory.db`.

### Added — Prompt (Stale-failure guard)
- A `FERMIX.md` operating rule so the agent treats a failure it reported
  earlier as possibly-already-fixed: it checks live state before re-running
  something that failed, and if it cannot confirm the failure was resolved
  it flags what failed last time and asks rather than blindly retrying.
  Closes the narrow cross-turn gap where a narrated failure survives in the
  verbatim recent window with no latest-state-wins principle.

### Changed — Provider Expansion (M12)
- Fail-loud config validation: unknown keys in a
  `[fermix_core.providers.*]` TOML block and an unknown legacy
  `[fermix_core.agent] provider` now stop boot with a clear message instead
  of being silently dropped; an unknown readiness provider is a visible
  setup failure instead of silently coercing to `openai`; scheduled-job
  provider *atoms* are validated like strings.
- `/health` now reports one entry per configured provider (with the primary
  flagged) instead of a hardcoded single `openai` card, and ChatCompletions
  error/telemetry attribution follows the routed provider (OpenRouter/Ollama
  calls are no longer mislabeled `openai`).

### Changed — OpenRouter Setup Picker
- The OpenRouter setup model picker is now searchable and vendor-sorted:
  the live upstream list is sorted by id so same-vendor models cluster
  (`anthropic/*`, `openai/*`, `x-ai/*`, …) instead of newest-first, and the
  `<select>` is replaced by a free-text `<input>` + `<datalist>` so you can
  type to filter by id/label or enter any custom slug. `phx-debounce="blur"`
  keeps keystrokes client-side so the form doesn't re-fetch the catalog per
  letter.

### Changed — Scheduled Agents (M4.11)
- The 5-field cron parser now accepts comma lists (`1,15`), ranges (`9-17`),
  and steps (`*/15`, `8-18/4`) per field, with weekday `7` and `0` both
  meaning Sunday; out-of-range or malformed fields are rejected at creation.
  Schedule descriptions and the canonical example move to the cron form
  (`0 8 * * *`), and free-form English like "daily at 8am" is now rejected.
- `update_job` gains in-place editing of the delivery route (`delivery_mode`
  `none` / `origin` / `channel` / `local` + `delivery_target`) and skill
  rebinding (`skill_name`). Omitted delivery is left unchanged; switching to
  `none` / `local` clears a stale target; unknown skill names are rejected.
- Recurring jobs whose fire time was missed while the daemon was down are
  now skipped instead of running at a wall-clock far from their schedule: a
  due time older than `[fermix_core.jobs] run_freshness_window_seconds`
  (default `3600`) is skipped and the schedule advanced to the next future
  occurrence (logged). A one-off `once` run has no next occurrence, so it
  runs late rather than being dropped.

### Changed — Memory Taxonomy Redesign
- Memory category vocabulary moves to a six-category general-assistant
  spine. USER.md now holds `identity`, `preference`, `interest`, and `goal`
  (facts about the owner); MEMORY.md holds `context` (durable working
  knowledge) and `directive` (behavior-shaping rules), replacing the old
  domain-skewed `project` / `environment` / `instruction` / `correction` /
  `episode` set. `Admission.promotable_category?/2` is the single source of
  truth for which categories each bucket accepts, and `:guest`-trust callers
  can no longer promote `directive` rows into durable memory. The reviewer
  system prompt is rewritten to describe the new taxonomy and steer toward
  keeping memory current (replace/archive/generalize) instead of
  append-only growth.
- Memory prompt files are bounded by per-section row caps
  (Identity/Preferences/Interests 6, Goals 5, Context 12, Working Rules 8)
  plus a 200-char value truncation, keeping the newest rows and logging a
  warning when older rows are dropped. Unknown categories are dropped rather
  than bucketed into a catch-all section, and rendered items now show the
  fact itself instead of the internal dedup key. Per-file prompt token caps
  raised to match the wider spine (`@prompt_user_token_cap` 800 to 1500,
  `@prompt_memory_token_cap` 1600 to 2000).
- Transactional DB migration v10 folds legacy memory rows forward in place:
  `project` / `environment` become `context`, `instruction` / `correction`
  become `directive`, and retired `episode` rows are tombstoned via
  `archived_at` (recoverable, not deleted). FTS triggers and the scope-key
  UNIQUE index are preserved across the migration.

### Changed — Memory Review Hygiene
- The daily memory reviewer prompt gains principle-level rules: write each
  value as a declarative fact about the user or their work (not a
  self-instruction), and on a correction replace or archive the existing row
  by id rather than appending a duplicate (latest statement wins). Review
  excerpts are now labelled as user-sent messages only (the agent's own
  replies are not shown) so a correction is not misread as a fresh fact.
- The per-turn memory prompt now logs a warning when rows are dropped to fit
  the char/token cap, replacing the previously silent eviction.

### Changed — Observability (fermix_opik in umbrella)
- `apps/fermix_opik` joined the umbrella (moved in from `fermix-plugins`
  per M8 §14.3) and is inert until `FERMIX_OPIK_ENABLED`. Background
  `memory_reviewer` writes are now observable: each durable op emits
  `[:fermix, :memory, :write]` via `ReviewTools`, threading
  `session` / `channel` / `chat_id` / `parent_session` through `Reviewer`,
  routed as a `tool_exec` span and aggregated in `fermix_opik` (point
  `memory_write` span + `thread_id` backfill so reviewer runs correlate by
  thread even after the parent turn closes).

### Changed — Secrets (Profile-scoped keychain)
- Keychain secrets are now scoped by an optional `[fermix_core] profile`
  (default `general`) so two installs on one machine (e.g. `~/.fermix` and
  `~/.fermix-dev`) no longer share one keychain entry per secret and resolve
  each other's tokens — a collision that surfaced as a Telegram 409 Conflict
  with both pollers on one bot. `general`/unset keeps the bare
  `fermix:<ENV>` coordinate (existing installs need no migration); a named
  profile uses `fermix:<profile>:<ENV>`. The profile is read from the
  snapshot being resolved/saved (correct at boot, before app env is
  populated) and threaded through `SecretStore` into `SecretWriter`, and is
  wired through the config parse/persist/dump/apply round-trip.

### Changed — Setup UI & Branding
- Setup wizard and operator console retheme: pitch-black/white/grey surface
  with a single Fermix-blue (`#2b5cff`) accent across the daisyUI light/dark
  tokens, shared verbatim by `/setup` and `/`. Dark theme darkened toward
  pitch black (base-100 14%->9%, surfaces and hairline borders lowered
  proportionally). The green-screen-removed ghost mascot and an inlined
  currentColor wordmark replace the old green logo; `fermix_wordmark` is
  promoted to shared `CoreComponents` and used in setup and homepage headers
  (drops the "Fermix" eyebrow, "Agent runtime ready", and "Guided
  onboarding" copy). New monochrome app-icon favicon (256px `favicon.png` +
  multi-res `favicon.ico`, black rounded tile / white ghost) replaces the
  blue tile.
- OAuth integrations in setup replace the always-visible
  client-id/secret/port boxes with a Connect/Edit modal. Google
  (multi-plugin) keeps a shared client row; single-plugin providers
  (GitHub/Notion/X) render as one card like Obsidian with the OAuth client
  folded in. Form panes gain an "Unsaved changes" hint.

### Changed — Release / CI
- 0.3.0 release line: umbrella + `fermix_core` / `fermix_channels` /
  `fermix_web` / `fermix_nif` bumped to 0.3.0 (started as `0.3.0-beta`,
  `-beta` dropped at finalize; `fermix_opik` keeps its own 0.1.0
  lifecycle). CI now runs compile/format/credo/test on `release/**`
  branches, not just main/dev. `release.yml` publishes pre-release tags
  (SemVer `-` segment, e.g. `v0.3.0-beta`) as GitHub pre-releases and skips
  the Homebrew tap bump so a beta never marks itself Latest or promotes into
  the brew formula; stable tags are unchanged.

### Removed — Provider Expansion (M12)
- `together` / `groq` accepted-but-unroutable provider strings (no resolver
  ever existed; OpenRouter covers those vendors' models).

### Removed — Model Catalog
- `claude-opus-4-7` (display "Claude Opus 4.7") dropped from the Anthropic
  model catalog and its max-output map; the selectable Anthropic models are
  now the 4.8 line, and test fixtures pinned to 4.7 move to
  `claude-opus-4-8`.

### Removed — Secrets (Telegram env overlay)
- Removed the `TELEGRAM_BOT_TOKEN` env overlay from `runtime.exs`. The bot
  token is a config-owned secret, and a stray exported var could shadow
  every install's per-config token (an env-beats-config fallback); it now
  resolves only from `config.toml`. Telegram readiness remediation now
  points operators at `fermix setup` / `config.toml` instead of the removed
  env var.

### Fixed — Provider Expansion (M12)
- Cron jobs now fire in the job's own timezone (DST-aware via the `tz` dep)
  instead of UTC, and unknown zones are rejected at creation. `fermix
  doctor` validates routing `subagent_model` / `cron_model` against the
  catalog, ChatCompletions threads `reasoning_effort` onto the request body
  and call telemetry, and the jobs runner records `route_used` from the
  already-resolved route (a second resolution that could re-raise and strand
  the run on the failure path is gone). `OAuthProvider` redacts
  `client_secret` on inspect and the secret temp dir is created `0700`.

### Fixed — Mistral Provider
- ChatCompletions now omits the `content` key (rather than sending an empty
  string) on assistant messages that carry `tool_calls`. Mistral's strict
  validator 422s on empty-string `content` alongside `tool_calls`; the
  omission produces one wire shape valid on Mistral, OpenAI, OpenRouter, and
  Ollama. A real non-empty preamble is preserved.

### Fixed — Sub-agent & Cron Model Selection
- Saving a provider in setup no longer promotes the edited provider to
  primary (model/effort previously wrote to the primary's block) — writes
  land on the edited provider, and only the first configured provider
  auto-promotes; others stay fallbacks until "Set primary". The api-key
  secret writers (`put_openai_secret` / `put_anthropic_secret`) no longer
  replace the whole `[fermix_core]` config with only `:providers`, which had
  wiped routing/personalization/etc. on api-key saves; both now delegate to
  the shared `put_provider_secret`.

### Fixed — Scheduled Agents (M4.11)
- Scheduled runs firing as the host wakes from sleep no longer fail
  permanently on a Finch pool-checkout queue timeout. The timeout is now
  classified as a typed `:connection_unavailable` transport error
  (deliberately excluded from `Providers.Failover` fallback kinds — it is
  terminal for a single route, so the cron runner owns recovery and re-runs
  with bounded exponential backoff). A new `FermixCore.Net.Readiness` runs a
  short, bounded TCP-connect probe to the run's primary route host before
  the first model call, gated by `[fermix_core.jobs]
  network_readiness_enabled` (default true) and skipped when the run has no
  route host.
- Wake-from-sleep pool-timeout recovery is now provider-agnostic:
  `Jobs.Runner` recognizes the bare Finch `%RuntimeError{}` returned by the
  non-Codex adapters (previously only the Codex adapter minted the typed
  `:connection_unavailable` the runner keys on, so cron runs on
  Anthropic/OpenAI/xAI failed permanently on the identical condition). Each
  newly started run also waits a capped startup delay (250ms per
  already-active run, ≤5s) before its first network call so a batch of jobs
  due in the same minute doesn't check out HTTP connections all at once, and
  channel delivery retries with bounded backoff on the same transient pool
  timeout (a checkout timeout never sent, so the retry can't duplicate).

### Fixed — Memory Review Hygiene
- The background memory reviewer no longer persists the agent's own behavior
  or one-off exchanges as durable memory. It previously minted safety
  refusals as `directive` Working Rules and one-shot Q&A answers (e.g. a
  FizzBuzz answer) as `context`. The reviewer prompt restores the
  anti-inference clause and skip-list named by provenance: the agent's own
  refusals and guardrail rules, the substance of a declined or
  instruction-overriding request, and one-shot answers the user did not ask
  to keep are no longer saved. The `directive` category is tightened to a
  standing rule the user set, never the agent's own defensive stance.

### Fixed — Plugin Distribution (M8 / M8.1)
- Connecting a not-yet-installed GitHub/Notion catalog card flashed "Save a
  <Provider> OAuth client first" with no form to do so — the OAuth client
  forms were derived only from installed plugins and catalog entries did not
  carry the auth provider. `auth_provider` now flows end to end (sync script
  -> seed -> `Index.parse` -> `Catalog.available_entry` -> card), and the
  provider client form renders for catalog-only `oauth2` providers.
- HTTP-rail plugins no longer reject stringified object/array params. LLMs
  serialize freeform object/array tool args as JSON strings, which
  `ParamSchema`'s `is_map` / `is_list` checks rejected (e.g. Notion
  create-page "invalid parameter: parent"). A JSON-string value is now
  decoded to a map/list when the param is declared `object` / `array` and
  the string decodes to that type; otherwise it is left untouched so
  `check_type` still fails loud — a single deterministic path with no
  fallback.

### Fixed — Resilience (Un-encodable tool output)
- Tool output containing invalid UTF-8 (e.g. a `0xF3` byte from a scheduled
  run, a Latin-1 file read, or raw command bytes) no longer crashes the run.
  The text agent loop scrubs every captured tool result through
  `String.replace_invalid/1` at the single provider-agnostic seam
  (`AgentLoop.execute_tool_calls/2`) so invalid bytes become U+FFFD and the
  request body stays JSON-encodable across all providers; the Realtime voice
  run-type's separate dispatcher (`Realtime.ToolBridge.execute_call/2`),
  which never passed through the text path's sanitizer, now deep-scrubs the
  binary leaves of the whole result map before `Jason.encode!/1` so an
  invalid byte can no longer crash a live `SessionServer` turn.

### Fixed — Resilience (Trace encoding never crashes)
- The `Trace` GenServer no longer crashes on un-encodable trace content. It
  previously `Jason.encode!`'d each entry raw, so invalid UTF-8 in captured
  tool output or a PID/ref/struct with no encoder raised inside
  `handle_cast` — and because `Trace` is a `rest_for_one` ancestor of
  `MainAgent` and the job supervisors, that crash cascade-restarted them and
  could take down in-flight runs. Encoding is now defensive at the boundary:
  invalid UTF-8 in binary leaves is scrubbed and retried, still-unencodable
  entries are dropped-with-log (rescuing exactly the JSON-encode exception
  classes), and `json_safe/1` is hardened so a struct in telemetry metadata
  can no longer crash `Map.new` in the emitting process and permanently
  detach the telemetry handler.

### Fixed — Resilience (Finch pool exhaustion)
- A starved Finch connection pool no longer crashes an agent turn. On a
  checkout queue-timeout Finch reraises a `RuntimeError` ("unable to provide
  a connection within the timeout due to excess queuing") rather than
  returning an error tuple, so a transiently starved pool (e.g.
  api.telegram.org via the typing indicator) aborted the whole turn,
  surfacing only as the generic "I encountered an error processing your
  message". `Net.HttpClient` now wraps the request in `run/2`, rescuing that
  pool-exhaustion `RuntimeError` and returning it as the
  `{:error, Exception.t()}` its `@spec` already promises — fixing the one
  request instead of the calling process across every caller (typing, sends,
  provider calls, plugins, all channels). Pool exhaustion is deliberately
  not retried; genuine programming errors still crash loud.

### Fixed — FermixPet (macOS voice companion)
- FermixPet `.app` is now signed with a stable self-signed identity
  (auto-created if missing, fails loud with no ad-hoc fallback) so the
  microphone TCC grant keeps matching across rebuilds — previously ad-hoc
  signatures changed cdhash on every build, silently revoking mic capture
  and dropping the call back to idle. The SwiftPM resource bundle is staged
  under `Contents/Resources` for a codesign-valid layout, and
  `FermixPet.icns` is regenerated from the app-icon PNG so the system mic
  indicator and Finder match the dock icon.

### Fixed — Telemetry / Opik export
- Opik no longer exports near-empty traces during `mix test`.
  `FERMIX_OPIK_ENABLED=1` in the developer shell switched the exporter on
  inside `:test` because the sibling `fermix_opik` umbrella app booted there;
  `FermixOpik.enabled?/0` now gates on the compile-time env
  (`@compiled_env != :test and enabled_by_flag?()`), so the flag can never
  turn export on inside a test run. Compile-time capture stays release-safe.

### Fixed — Setup UI & Branding
- Setup flash-banner text now adapts per theme (`text-error` / `text-success`
  instead of `*-content`, which was invisible on the faint tint);
  `set_primary` resets the sub-agent model to same-as-main and is confirmed
  for OpenRouter/Ollama; the confusing empty-catalog line is dropped and the
  topbar uses the brand blue. Fixed the OAuth modal's missing gap between the
  redirect-port field and the Save button.

### Security — Plugin trust-boundary containment
- Three plugin/sandbox containment fixes from the dual-repo security review.
  `Sandbox.PathPolicy` now resolves each path component to its real on-disk
  case (`real_case/2`) so a case-variant like `~/.SSH` can't slip past the
  protected-path check on case-insensitive filesystems (macOS) while still
  landing on the real `~/.ssh` inode — the path checked is now the path
  touched, with exact matches winning on case-sensitive filesystems.
  `Plugins.Registry.validate_runtime_block` now requires a bare executable
  name (no whitespace, `/`, or `..`) so a `vendored: true` MCP command can't
  `Path.join`-escape its `bin/<target>/` dir to a host executable like
  `/bin/sh`, and `validate_asset` bounds the manifest asset path inside the
  plugin dir via `Path.safe_relative`, refusing `../` escapes before the
  read.

## [0.2.3] - 2026-06-08

### Added — FermixPet (macOS voice companion)
- FermixPet build script gains an `install` mode
  (`./script/build_and_run.sh install`): builds the SwiftPM `.app` bundle in
  release configuration under `~/Library/Caches/io.tezra.FermixPet` and
  installs it to `~/Applications/FermixPet.app`, with `FERMIXPET_*` env
  overrides for cache/stage/install paths and configuration. Docs now point
  operators at installing the app rather than running it from source.

### Changed — Setup UI
- Provider and Channels setup tabs reworked into a card selector that loads a
  single "Configuring …" form. Provider cards carry the primary flag (Save
  sets primary; a "Set primary" action flips it among configured providers);
  channel cards are a plain selector with no primary concept. "Apply &
  restart" now returns to the tab you were on (mount honors `?tab=`,
  apply_restart push_patches the active tab across the restart) instead of
  bouncing to the first incomplete tab.

### Fixed — Setup UI
- Saving a Realtime API key no longer steals the primary flag from an
  explicitly chosen provider: the Realtime key shares the OpenAI provider key
  slot, but a realtime-only save no longer counts as a provider-configuring
  promotion trigger.

### Fixed — FermixPet (macOS voice companion)
- FermixPet now fully releases the microphone on call end, disconnect,
  peer-close, and error so macOS clears the mic privacy indicator as soon as
  the local call ends — teardown is unified through a single
  `shutdownAudio()` (calls `audio.shutdown()` and zeroes `audioLevel`)
  instead of leaving the engine/tap warm between calls. Right-click "Quit
  FermixPet" now routes through `quitApplication()`, shutting audio and the
  socket down before terminating.
- The Realtime voice session no longer reports "listening" before the
  provider is ready. `Realtime.SessionServer` tracks a `provider_ready?` flag
  and waits for the upstream `session_updated` event before starting timers
  and notifying the companion to listen, so the pet's listening state matches
  when the provider can actually receive audio (also reset across reconnect
  attempts).

## [0.2.2] - 2026-06-07

### Fixed — Setup (Web wizard OAuth)
- Completing a provider's OAuth in the web setup wizard now persists it as
  primary immediately. Previously the OAuth-completion handlers wrote the
  credential but never the primary flag, so a connect-then-probe flow left no
  config pointer and the end-of-setup probe fell back to its `:openai`
  default and reported "provider not configured" (re-saving the provider step
  fixed it) — worst for `openai_codex`, whose completion persisted no config
  at all, while xAI/Anthropic wrote `auth_mode` but no primary. New
  `Wizard.mark_primary/1` (mirrors `set_provider_auth_mode/2`, reading the
  current snapshot so it can't clobber the auth_mode the login flow just
  wrote) routes all three OAuth-completion handlers (codex/xai/anthropic)
  through it; idempotent with a later save.

## [0.2.1] - 2026-06-07

_Maintenance release — hermetic CI test fixes; no user-facing changes._

## [0.2.0] - 2026-06-07

### Added — Providers (xAI & Anthropic)
- xAI (Grok) and Anthropic (Claude) as first-class providers with API-key and
  OAuth auth modes: route resolver, readiness, doctor, CLI wizard, and web
  setup support; model catalog + reasoning-effort vocabularies; env overlays
  in `runtime.exs`; and `fermix auth login --provider xai|anthropic`.

### Added — Primary-Provider Selection & Failover
- Per-provider `primary` flag in config selects the main provider (replacing
  the legacy `[fermix_core.agent] provider` key, migrated forward; multiple
  primaries are a surfaced config error). `Providers.PrimaryConfig` owns the
  migration and `mark_primary_provider/2` gives the wizard radio semantics
  with auto-promotion of newly configured providers. Status, doctor, jobs,
  and agents all consume one ordered route chain [primary | configured
  fallbacks].
- Bounded provider failover: `Providers.run_chain/3` is the one executor used
  by the agent loop's initial chat, compaction (auto/preflight/`/compact`),
  and memory review, with eligibility keyed on `Providers.Error` kinds (OAuth
  residual 401/refresh-failures eligible; API-key auth and OAuth 403
  terminal). A `[:fermix, :provider, :failover]` telemetry event is emitted
  per transition, and `fermix doctor` lists fallback availability.

### Added — Work-Control Commands & /ultra
- Gateway work-control command surface: `/stop` (owner-only emergency halt of
  active and pending turns, leaving scheduled jobs and voice untouched) and
  `/background`, `/bg`, `/tasks` for detached work via `Gateway.WorkRegistry`
  + `Gateway.BackgroundSupervisor`, with `FermixCore.Agents.BackgroundRun`
  providing work-scoped history/memory isolation. `Commands.Registry.validate!/0`
  now guards against duplicate command names/aliases at boot.
- `/ultra` exhaustive run-mode: an `/ultra <prompt>` turn tags
  `run_profile: :ultra` to widen the `subagents` caps (`subagent_mode: :ultra`)
  and prepend an exhaustive-mode addendum so workers nest under the parent
  trace. Began as a fixed-topology `UltraOrchestrator` (decompose -> fan-out
  -> verify -> synthesize) and was folded into a run-mode of the normal agent
  turn before release.

### Added — Telemetry Contract
- Telemetry contract with shared emitters (`Tools.Telemetry`,
  `Providers.Telemetry`, `Jobs.Telemetry`), `session_id` correlation across
  agent/provider/tool events, and content-capture gating via
  `FERMIX_TRACE_CONTENT` / `FERMIX_OPIK_ENABLED`; documented in
  `docs/TELEMETRY_CONTRACT.md`.

### Added — Channel Streaming
- Live streamed replies into chat channels via
  `[fermix_channels.<name>] streaming = "off" | "draft" | "block"` (off
  default). Draft mode edits one message in place (~1 Hz, 30-char open
  threshold, 300-edit cap); block mode posts each completed model thought
  (and reasoning-summary heading) as its own message with fence-safe
  paragraph chunking. A new channel-agnostic `Gateway.DraftStream` engine
  drives it over an optional open/edit/seal/discard_draft + stream_capability
  channel contract (Telegram implements draft editing; block mode rides
  ordinary sends on every channel). The Codex `SSEParser` gains a
  `delta_callback` emitting `{:text_delta, ...}` / `{:text_done}` /
  `{:reasoning_done, summary}`, and `AgentLoop` / `TurnRunner.run/4` thread a
  `stream_callback`. Emits `[:fermix, :channel, :stream]` telemetry
  (session-correlated, ttfd) and `fermix doctor` warns on draft without the
  channel capability.

### Added — Prompt (Current date)
- A fresh "Current date" system note is injected ahead of conversation
  history on every main turn (`TurnRunner`) and scheduled job run
  (`Jobs.Runner`) via the new `FermixCore.Prompt.CurrentDate` module, sourced
  from the personalization timezone. Date-only by design so the provider
  prompt-cache prefix stays stable (agents call `run` for the precise time).
  Setup now defaults the timezone to `America/New_York` (CLI wizard + web
  form) so the stamp always has a zone, and the `FERMIX.md` guidance that
  told the agent to shell out for the date is softened.

### Added — Setup Secrets (Secure-on-save)
- `FermixCore.Setup.SecretStore` consolidates the three duplicated snapshot
  path-walkers (ConfigStore, SecretMigration, Wizard) and owns
  secure-on-save: any plaintext value registered in `SecretPaths` is written
  through `SecretWriter` and persisted as a `@keyring` sentinel when a writer
  is available. Rotation over a `@keyring` sentinel rewrites the keyring
  instead of silently dropping the new value; writer-less hosts keep
  already-persisted plaintext unchanged while new/changed secrets still fail
  loud. `GOOGLE_OAUTH_CLIENT_SECRET` is registered in `SecretPaths`.

### Added — Browser Runtime
- Native first-party CDP browser runtime (`FermixCore.Browser.*`) replacing
  the agent-browser CLI wrapper: OTP-supervised Chrome driven over the
  DevTools Protocol, per-conversation scoped profiles (hashed
  `conversation_key`) with a live-instance cap, LRU eviction, and idle-sweep
  reclamation, re-attach to an already-running Chrome for a profile (fixes the
  "Opening in existing browser session" failure after daemon restart),
  guaranteed teardown (terminate + SIGTERM/SIGKILL of the Chrome os_pid,
  orphan reaping, launch-failure cooldown), an SSRF URL policy (incl.
  IPv4-mapped/compatible/NAT64 IPv6), accessibility-first snapshots with
  depth budgeting and editable-field refs, plus screenshots, actions,
  downloads, dialogs, redacted cookies, and PDF. All timeouts/limits live in
  `Browser.Config`; per-action latency and Chrome stderr land in
  `tool_exec` / `agent_event` traces. Adds a `browser_guidance` skill and a
  `browser` workspace path.

### Added — Agent Iteration Limits
- `FermixCore.Agents.IterationLimits` adds bounded iteration caps for
  agent-loop entry points (`interactive` / `subagent` / `scheduled_job_default`,
  default 100), read from `[:fermix_core, :iteration_limits]`. Hitting the cap
  now yields a clear "hit the investigation step limit" channel reply instead
  of the generic error.

### Added — Google Plugins (Write tools)
- Write tools across the Gmail, Calendar, and Drive first-party plugins on a
  graceful-error foundation: a ready plugin's tools register regardless of
  granted scope, and a call-time pre-flight check returns reauthorize guidance
  before any API call instead of the tool silently disappearing. 403s are
  classified by Google's reason (scope-insufficient, file-permission,
  organizer-only, rate-limit) so the message says what actually failed. Gmail
  (+gmail.compose, +gmail.modify) adds reply_to_thread, create/send draft,
  modify labels, trash/untrash, create label, and surfaces
  Message-Id/References for threaded replies; Calendar adds update, delete,
  RSVP, and move; Drive adds create folder, upload, rename, move, and copy.
  Destructive ops are `read_only: false` with prompt-driven confirmation in
  each plugin SKILL.

### Changed — Setup Hardening
- Provider `auth_mode = "oauth"` now persists through config instead of being
  normalized to nil (which silently fell back to API-key mode). Setup also
  suppresses the Codex token import when a non-codex provider is explicitly
  selected, and wires xAI through the web setup provider form
  (parse/normalize/models + reasoning-effort field guard).

### Changed — Provider Error Handling
- Provider errors are normalized through a typed `Providers.Error` (kind +
  stage, OAuth tagging): Codex/OpenAI retry and error surfacing hardened, a
  dead/missing `TokenManager` degrades to a failover-eligible auth error
  instead of crashing the loop, and `TurnRunner` no longer string-matches on
  Codex error copy.

### Changed — Web Search
- `web_search` degrades once to the keyless DuckDuckGo backend when a
  configured non-DuckDuckGo backend (Brave/Exa/Tavily/...) hard-errors on a
  service condition (out of credits/HTTP 402, provider errors, rate limits,
  transport failures, response-schema drift), so a dead paid provider no
  longer breaks web research. The degrade is loud — a warning log plus
  `degraded` / `primary_backend` / `fallback_reason` in the result metadata
  (carried on the tool trace). Auth/missing-key and bad-query errors are not
  degraded; the fallback is bounded to one attempt and DuckDuckGo's own
  failure surfaces the original backend's error.

### Changed — Google Plugins (Drive scope)
- The Google Drive plugin now requests the full `drive` scope (search keeps
  `drive.metadata.readonly`) to enable create/edit/organize/copy operations.

### Changed — Observability (fermix_opik gating)
- The `fermix_opik` exporter path dep is gated behind a single
  `FERMIX_OPIK_ENABLED` switch (and scoped to `only: [:dev, :prod]`), so
  default/standalone/CI builds omit it (lock unchanged) and `mix test` never
  bundles the exporter or ships test fixtures to a live Opik project. The same
  flag gates the runtime content-capture default.

### Changed — CLI / provider tidy
- `cli/chat_command` stringifies atom error reasons in the JSON envelope;
  `main_agent` maps `FermixCore.Providers.XAI.Responses` to `:xai`;
  `jobs/runner` derives the provider atom from `ModelCatalog` (dropping
  per-provider clauses). Default and test CDP port ranges shifted in
  `Browser.Config`.

### Fixed — CLI auth (route activation)
- `fermix auth login --provider xai|anthropic` now also sets that
  provider's config `auth_mode = oauth` (and `fermix auth logout` reverts
  it to `api_key`). The stored OAuth token was previously inert —
  `RouteResolver` keys on `[providers.<p>].auth_mode`, so a freshly
  connected provider stayed in API-key mode until the operator flipped it
  by hand. Login and logout now keep the token and the route in sync.

### Removed — Google Plugins (Trimmed surface)
- Dropped the Calendar quick-add (`google_calendar_quick_add_event`) and the
  Drive share/trash/delete (`google_drive_share_file`,
  `google_drive_trash_file`, `google_drive_delete_file`) tools from the Google
  plugin manifests and skill docs; `response_status` is now constrained to an
  enum.

### Fixed — Long-lived HTTP connections
- Supervised shared Finch pool with a 15s idle cap so long-lived daemons drop
  load-balancer-RST'd keep-alive sockets instead of failing requests with
  `:closed`.

### Fixed — OAuth Loopback Catcher
- The loopback OAuth callback server no longer aborts the flow on the first
  non-callback connection (surfaced as "Grok sign-in failed:
  :malformed_request" on xAI's cold ephemeral port). `Auth.OAuthFlow` now
  accumulates the full request line (bounded by per-read timeout, 64 KB cap,
  and overall deadline) and skips junk/segmented connections until the real
  callback or the deadline; genuine callback errors (state mismatch, missing
  code, OAuth error param) stay terminal.

### Fixed — Channel Streaming
- Hardened streaming against mid-stream Codex retries: block mode no longer
  crashes (negative `binary_part`) when a dropped connection is retried with a
  fresh SSE parser and cumulative text restarts shorter than the consumed
  offset (`unsent/1` clamps and resumes once the stream regrows); draft-mode
  seal retries on Telegram `retry_after` are now bounded (~11 s worst case) so
  they no longer outlast the engine's 15 s seal timeout, falling through to
  the designed discard-and-redeliver recovery instead of orphaning the draft
  and duplicating the answer.

### Fixed — Setup Secrets (Secure-on-save)
- Sandbox env command sources now reuse the writer's own lookup args
  (`-a fermix -s fermix:<ENV>`) instead of the old inline `-a $USER -s <ENV>`,
  which could never find what `put()` stored.
- secure-on-save now writes only on a positively-confirmed rotation, never on
  a keychain read failure. `keep_or_rotate` previously lumped a genuine
  rotation in with a locked/timeout/unavailable read under one branch that
  escalated to a write, so a transient read failure on an already-`@keyring`
  secret could error the whole `save_snapshot` and couple unrelated config
  commits (model_routing_config, `/sandbox grant`, plugin enable) to keychain
  health. A read error now keeps the sentinel and lets the save succeed; the
  rotation is re-detected once the keychain is reachable.

### Fixed — Daemon control socket
- Daemon control-socket replies larger than the inet line buffer (e.g.
  `/ultra` output, the enlarged `self_knowledge` skill body pushing
  `skills_view` past ~9 KB) no longer truncate mid-stream into a
  `Jason.DecodeError`. First fixed in the client with a bounded `recv_line`
  loop accumulating chunks to a trailing newline (4 MB cap, fails loud as
  `:response_too_large`), then the framing was switched from `{:packet, :line}`
  to `{:packet, 4}` length-prefixing on both ends so a reply arrives whole,
  with `{:packet_size, 4MB}` bounding each frame (a skewed/corrupt header
  fails instantly with `:emsgsize` instead of buffering to timeout) and decode
  failures reporting `response_decode_failed`.

### Fixed — Gateway queue
- The gateway queue no longer mislabels ordinary turns as `:crashed` under
  load. `Process.monitor` ran after `Task.Supervisor.start_child` returned, so
  a near-instant turn could exit before being monitored, yielding
  `{:DOWN, …, :noproc}` mapped to `:crashed`. The task now parks in
  `await_run_signal` and the queue releases it only after monitoring — closing
  the race (185/200 turns mislabeled on the old code, 0 with the fix).

### Fixed — Path resolution (empty FERMIX_HOME)
- A blank `FERMIX_HOME` (`""`) is now treated as unset across path resolvers.
  It was truthy in Elixir, so `get_env() || default` did not fall back and
  `fermix_home` resolved to `""`, making every workspace path cwd-relative
  (booting from the repo root seeded bundled skills into `./skills` instead of
  `~/.fermix/skills`). Blank is now coerced to unset in the canonical
  `ConfigStore.fermix_home/0`, `runtime.exs`, and the two sandbox resolvers;
  CLI/service route through the canonical one.

### Fixed — Service unit (Homebrew)
- The launchd/systemd service unit is now pinned to the stable Homebrew
  `<prefix>/bin/<name>` symlink instead of the versioned Cellar path, so
  `brew upgrade` (which removes the old Cellar path) no longer strands the
  service unable to start. Non-Cellar paths pass through unchanged.

### Fixed — Audit hardening
- Audit-hardening sweep: `Sandbox.Env` and `SecretWriter.MacOS` run helpers
  through `CommandRunner` (a timeout now kills the OS child; a missing helper
  is an error tuple instead of a crash through the linked Task);
  `Auth.Store.read` returns `{:error, {:invalid_auth_entry, provider, reason}}`
  instead of raising through its tuple spec; provider adapters return
  `ProviderError.auth` tuples for credential-preflight and token-server
  failures, so a missing/expired credential becomes a channel reply instead of
  a silently crashed turn; `file_read` validates `offset` / `limit` as
  positive integers (`offset 0` previously dropped the last line), streams
  line ranges, and caps output at 100 KB with a continue-from-offset marker;
  the realtime voice socket probes for a live listener before unlinking its
  path (mirroring the daemon control socket); and `/health/live` +
  `/health/ready` report `Application.spec` versions instead of a hardcoded
  `0.1.0`.

### Security — Log parameter filtering
- Phoenix request-log parameter filtering now redacts `password`, `secret`,
  `token`, `access_token`, `refresh_token`, `bot_token`, `verify_token`,
  `_csrf_token`, and `t` so credentials no longer land in logs.

## [0.1.0] - 2026-05-30

### Added — Subagents Orchestration
- `subagents` built-in: the main agent can spawn one or more temporary
  generic subagents for independent delegated work, run them concurrently
  up to a bounded cap, and synthesize the structured results. Each worker
  inherits the parent turn's trust and runs with the parent's policy classes
  minus `:read_write` (read, web, MCP/plugins, skills, sandbox-bounded
  `shell`; no direct local/Fermix-state writes), with its `tool_context`
  sanitized so it cannot reply on Fermix's channel or reach the parent's
  memory. Recursive fanout is bounded by a `subagent_depth` guard.
- `skill_list` built-in so a subagent can discover installed skills on
  demand before delegating to one via `skill_run`.
- `FermixCore.Agents.WorkerRun`: shared one-shot worker lifecycle
  (spawn → run → timeout → normalize → stop) reused by `skill_run` and
  `subagents`. `FermixCore.Capabilities.Registry.default_policy_classes/1`
  exposes a trust's baseline class set.

### Removed
- The `delegate` built-in and the `routing.delegate_model` config key
  (and its `model_routing_config` surface). Delegated work now goes through
  `subagents` (general, tool-using) or `skill_run` (named skill); existing
  `delegate_model` config entries are ignored.

### Added — M7.1 (Conversation Lifecycle)
- Per-model context-window catalog and `[fermix_core.compaction]` threshold
  config for automatic post-turn conversation compaction.
- Shared channel command surface for `/compact`, `/new`, `/clear`, `/help`,
  and `/whoami`, routed through `FermixChannels.Dispatcher` before agent
  delivery.
- Per-channel owner authorization for mutating commands via
  `owner_user_id` and optional `command_allowlist`; CLI remains implicit
  owner.
- `fermix doctor` now reports the active compaction trigger point and
  channel command-owner configuration.

### Fixed
- Background memory extraction no longer times out at 5s when the agent
  provider is Codex (or any reasoning model). `[fermix_core.memory]
  extraction_timeout_ms` default raised from `5_000` to `90_000`,
  round-tripped through `ConfigStore` and exposed as an optional
  `extraction_timeout_ms` wizard prompt. The Codex `:timeout` transport
  message no longer hardcodes "60s" and now points operators at the
  `extraction_timeout_ms` knob alongside `req_options[:receive_timeout]`
  and `reasoning_effort`.
- `Providers.OpenAI.Codex` no longer hangs on long Codex turns and surfaces
  `:closed` from the daemon. The SSE response is now consumed via a `Req`
  `:into` callback that feeds `SSEParser` incrementally; `receive_timeout`
  (60s) measures gaps between chunks rather than the whole turn, and a
  5s `connect_options[:timeout]` bounds TCP/TLS handshake. Bare
  `Req.TransportError` reasons (`:closed`, `:timeout`, `:econnrefused`)
  are mapped to actionable operator-readable messages instead of the raw
  atom. `SSEParser` gains `new/0`, `feed/2`, and `finalize/1` for
  incremental parsing; the existing `parse/1` is preserved.
- New `FermixCore.Net.HttpClient.request/2` wraps `Req.request/1` with a
  single retry on stale-pool transport errors (`:closed`,
  `:econnrefused`). Fixes the "first message after macOS sleep fails,
  second works" failure mode: Finch's pooled HTTPS connections to
  long-lived API hosts (api.openai.com, chatgpt.com, api.telegram.org,
  discord.com, slack.com, graph.facebook.com) go silently dead during
  long idle periods and the first request hits an RST'd connection.
  `:timeout` deliberately does NOT retry — a slow server should not be
  hammered. All four OpenAI provider POST sites (`Providers.OpenAI`,
  `Providers.OpenAI.Responses`, `Providers.OpenAI.ChatCompletions`,
  `Providers.OpenAI.Codex`), the Whisper transcription POST
  (`Transcription.OpenAI`), and the five channel-send POSTs (Telegram
  `sendMessage` + `sendChatAction`, Discord, Slack, WhatsApp) now route
  through it.

### Added — M7 (Advanced Tools)
- Built-in catalog expanded with `file_edit`, `glob_search`, `content_search`,
  `git_read`, `git_write`, `web_fetch`, `web_search`, `skill_create`,
  `model_routing_config`, and `tool_help`.
- Capability metadata schema for built-ins: `when_to_use`, `examples`,
  `failure_modes`, `requires_setup`, and `category`. Runtime prompts now
  generate a compact built-in catalog from this metadata.
- `FermixCore.Net.Guard` for public HTTP(S)-only outbound validation and
  sensitive-header redaction, plus `FermixCore.Tools.HtmlText` for
  markdown-light HTML extraction.
- Keyless `web_search` using DuckDuckGo HTML results with loud
  `rate_limited` and `parser_changed` failure contracts.
- Core `self_knowledge` skill explaining Fermix architecture, built-ins,
  skills, jobs, memory, and channels.
- Starter eval fixtures for M7 built-in tool-selection checks and the
  self-knowledge skill.

### Changed — M7
- `ConfigStore` now round-trips `[fermix_core.routing]` for local routing
  preferences used by `model_routing_config`.
- Wizard-written `config.toml` now documents the built-in-tool vs skill
  distinction in comments.

### Added — M4.10 (Codex Parity & Provider Selection)
- `Providers.OpenAI.Codex` adapter now implements the full Responses
  tool-call lifecycle over SSE — `chat/3` posts `tools`, `parse_tool_calls/1`
  surfaces normalized calls, `continue/3` rebuilds `input = prior_input ++
  output_items ++ function_call_outputs` with the API-emitted `call_id`s.
  ChatGPT-Plus users (no API key) can now run skills, MCP tools, and
  built-ins through the agent loop end-to-end.
- Reasoning-effort plumbing across the Responses + Codex adapters and the
  resolver. `:none | :minimal | :low | :medium | :high | :xhigh` accepted
  in config and threaded through `RouteResolver.resolve!/1`.
- TOML config schema gains `agent.provider`, per-provider `default_model`
  and `reasoning_effort`. `Providers.ModelCatalog` defines the canonical
  per-provider model lists. `fermix setup` exposes `--provider`,
  `--default-model`, and `--reasoning-effort` switches; `Wizard.prompts/1`
  asks the same three questions interactively when no provider is yet
  persisted in `~/.fermix/config.toml`. A new `:model` wizard step shows
  up in `WizardState.step` once the provider check is satisfied but no
  provider is recorded. `SetupLive` displays the next step inline.
  Env-var overlays (`FERMIX_PROVIDER`, `FERMIX_DEFAULT_MODEL`,
  `FERMIX_REASONING_EFFORT`) layer on top of TOML values and survive
  round-trips through `ConfigStore.save_snapshot/1`.
- `Setup.Doctor.probe_provider/2` and `probe_active/1`: live ~$0.0001
  auth probes used by `fermix doctor --full` and the wizard finalize step
  to fail loud at config time. Probes classify into `:auth_scope_mismatch`
  (401/403), `:misconfigured`, `:server_error`, `:network`. Inject HTTP
  with `req_options: [plug: ...]`; OAuth bearer comes from `TokenManager`
  (override via `:token_server` for tests).
- `MainAgent.init/1` bakes `agent.provider` + per-provider `default_model`
  + `reasoning_effort` from config into `adapter_overrides`. Explicit
  `adapter_overrides: [provider: ...]` wins whole, so a runtime route to
  a different provider can't leak per-key config from the configured
  provider's block.

### Removed — M4.10
- The "tool calls not supported on Codex" caveat in the M4.9 design doc;
  M4.10 closes that gap. `Providers.OpenAI.Codex` is the explicit
  `:openai_codex` route's adapter.

### Fixed — M4.10
- `Setup.Doctor.probe_provider/2` no longer crashes with `(EXIT) :noproc`
  when the CLI invokes `fermix doctor --full` against an OAuth-mode
  provider. The CLI process intentionally halts before starting the OTP
  supervision tree (no `TokenManager`, no `Memory.Repo`, no port bind),
  so probes that need a Codex bearer now return
  `{:error, {:misconfigured, ...}}` with a hint to run the probe from
  the daemon instead.

### Added — M4.9 (Unified Capabilities)
- Single `%FermixCore.Capabilities.Capability{}` shape for built-ins,
  skills, and MCP server tools. ETS-backed `Capabilities.Registry`
  serves the agent loop's hot path without a GenServer round-trip.
- `Providers.Adapter` behaviour with deterministic `for_route/1`
  routing on `(provider, model, auth_mode, base_url)`. OpenAI Responses
  / Chat Completions / Codex extracted as separate adapters; Codex
  treated as its own `:openai_codex` provider.
- Skills surface as direct named tools — no `invoke_skill` meta-tool.
  Sub-agent trust gate: third-party skills cannot reach `:exec` /
  `:network` / `:external_api` capabilities; `allowed_tools` narrows by
  name on top of policy.
- MCP outbound integration via `hermes_mcp`. Per-server supervisor
  isolates faults; async discovery with exponential backoff so one bad
  server can't take down healthy peers. Tool name sanitization with
  SHA256 collision suffix and 64-byte truncation matches OpenAI
  Responses regex.
- Anthropic adapter scaffold (`Providers.Anthropic.Messages`) with full
  schema-translation coverage; `chat/3` returns `:not_implemented` until
  the OAuth + token-storage milestone lands. `provider:` accepted in
  skill frontmatter so per-skill provider overrides route end-to-end.

### Removed — M4.9 cleanup
- `FermixCore.Tools.Registry`, `FermixCore.Tools.Tool` behaviour, and
  `FermixCore.Tools.InvokeSkill` are gone. Built-in tool modules now
  implement `FermixCore.Capabilities.Builtin.Tool`. `Provider.chat_opts`
  no longer carries a `:tools` field — capabilities flow through the
  adapter, not provider opts.

### Fixed — M4.9 review
- `AgentLoop` now dispatches against the per-turn filtered capability
  map, not the full `CapabilityRegistry`. A capability filtered out by
  `policy:`, `trust:`, or `allowed_tools:` can no longer be invoked
  from the loop just because it's in the registry.
- `AgentServer` now threads `definition.policy` and `definition.trust`
  into `AgentLoop` opts. Sub-agent capability filtering finally fires:
  third-party skills are read-only by default, local skills get the
  broad-but-not-`:external_api` set, and main-agent root sessions stay
  unfiltered. Implements the §4.6.3 trust gate end-to-end.
- `Prompt.RuntimeSections.build/1` no longer crashes on a skill with
  `allowed_tools: nil` (the trust-default sentinel). Renders as
  `tools=default`.
- `RouteResolver` no longer auto-routes `auth_mode: :oauth` to Codex.
  Per design §4.8, default OpenAI OAuth users land on `OpenAI.Responses`
  (which supports tool calling); Codex is reachable only via explicit
  `provider: :openai_codex`. `OpenAI.Responses` accepts `:api_key`,
  `:access_token`, or a `:token_server` for the Bearer header.
- `MCP.Supervisor` now actually starts a `Hermes.Client.Base` +
  `Hermes.Transport.STDIO` pair per server with a `:command`. Pluggable
  via `:hermes_starter` so tests don't have to spawn real subprocesses.
  Per-server sub-supervisor is `:one_for_all` so a transport crash
  bounces the client and discovery process together.
- `SkillRegistry.sync_capabilities/3` refuses to evict an existing
  built-in (or MCP) capability with the same name. Boot order is
  reordered: a `BuiltinSeeder` runs as a supervised child between
  `CapabilityRegistry` and `SkillRegistry`, so built-ins land before
  any skill snapshot can race them.
- `priv/templates/agents.md.eex` no longer references the deleted
  `invoke_skill` tool.
- `MCP.Registry` ETS table is now derived from the GenServer name
  instead of a hardcoded module atom, so multiple registry instances
  (e.g., per-test setups) don't fight over a shared table.

### Fixed — M4.8 review
- `scripts/release/build_releases_json.sh` previously rewrote every
  underscore in the artifact filename, turning `fermix_macos_x86_64`
  into target `macos-x86-64`. The installer, upgrader, and Homebrew
  bumper all expect `macos-x86_64` / `linux-x86_64`, so x86_64
  Linux and Intel macOS users could not find their artifact in
  the published manifest. Now only the os/arch separator is
  rewritten; `x86_64` stays intact.
- `Fermix.CLI.Daemon` no longer unlinks the control socket
  unconditionally on boot. We probe first: if a daemon is already
  bound, we abort with `{:another_daemon_running, path}` instead of
  unlinking the live socket out from under the running daemon and
  leaving it unreachable via `status` / `stop`. Stale sockets
  (no listener) are still removed.
- `Fermix.CLI.Upgrade.InstallMethod` now follows symlinks and
  consults `brew --prefix`. Intel Homebrew installs link
  `/usr/local/bin/fermix` to a Cellar path, and the link itself
  contains neither `/Cellar/` nor `/homebrew/`. The previous check
  classified those as unmanaged, allowing `fermix upgrade` to
  replace the brew symlink with a raw binary and desync the
  package manager. Brew symlinks are now correctly detected.
- `Fermix.CLI.Upgrade.run/1` only rolls back from the
  `~/.fermix/.previous` recovery slot when a swap actually
  happened. Pre-swap failures (download error, sha mismatch,
  cosign failure) leave the running binary alone; previously they
  could quietly overwrite the current binary with a stale recovery
  slot from an earlier upgrade attempt.
- `scripts/install.sh` no longer aborts when only `sha256sum`
  (and not `shasum`) is on PATH — common on minimal Linux. The
  preflight now accepts either tool.

### Added — M4.8 Stage 7 (`fermix doctor`)
- `Fermix.CLI.Doctor` aggregates one-shot diagnostic checks into a
  uniform table-style report. Returns exit `0` when no checks fail
  (warnings are allowed) and exit `1` otherwise so monitoring
  scripts can branch on it. The default invocation is offline; the
  `--full` flag opts into network checks (binary integrity vs the
  signed manifest, upgrade availability).
- `Fermix.CLI.Doctor.Checks` — readiness (reuses
  `FermixCore.Readiness`), workspace layout (`FERMIX_HOME` and
  subdirs exist), service unit installed, daemon control socket
  reachable, recent log activity (warns when stale > 24h), Linux
  user-scope linger state, sha256 binary integrity vs the manifest
  for the host's target, and upgrade availability.
- `fermix doctor [--full]` wired through `Fermix.CLI.Doctor` and
  documented in the usage banner.

### Added — M4.8 Stage 6 (Distribution channels)
- `scripts/install.sh` — POSIX `sh` installer for the published
  binary. Detects (os, arch), pulls `releases.json` from the latest
  GitHub Release, sha256-verifies the binary against the manifest,
  and installs to `/usr/local/bin` (with `sudo` if needed) or
  `~/.local/bin` (no sudo). Aborts on any sha mismatch or
  unsupported (os, arch) — there is no "best effort" partial
  install. `--prefix DIR` overrides the install location;
  `--no-setup` skips the post-install `fermix setup` wizard. Meant
  to be invoked as `curl -fsSL https://fermix.sh/install | sh`.
- `scripts/homebrew/fermix.rb` — starter Homebrew formula with all
  four `on_macos`/`on_linux` × `on_arm`/`on_intel` artifact blocks
  pre-wired. Versions and sha256s are placeholders that the bumper
  rewrites.
- `scripts/homebrew/bump.sh` — release-pipeline helper that reads
  `releases.json` and rewrites the formula's `version`, `url`, and
  `sha256` lines for each target. Idempotent and stateless. Used by
  CI to open auto-bump PRs against `tezra-io/homebrew-tap`.

### Added — M4.8 Stage 5 (`fermix upgrade`)
- `Fermix.CLI.Upgrade.Manifest` fetches and parses the signed
  `releases.json` manifest, compares the running version against
  `latest`, and selects the binary artifact for the host
  (os/arch). Schema mismatches and non-200 responses surface
  verbatim instead of degrading to "no upgrade available".
- `Fermix.CLI.Upgrade.InstallMethod` detects Homebrew (Cellar paths)
  and dpkg-managed installs and refuses to mutate them. Returns
  `{:managed, name, hint}` so the CLI can print the right
  `brew upgrade` / `apt upgrade` command instead of silently
  overwriting package-manager files.
- `Fermix.CLI.Upgrade.Cosign` shells out to `cosign verify-blob`
  with the certificate identity pinned to the
  `tezra-io/fermix` release workflow file and OIDC issuer pinned to
  GitHub Actions. A forged cert minted against another repo cannot
  pass.
- `Fermix.CLI.Upgrade.Swapper` downloads the binary, signature, and
  certificate to a staging directory, sha256-verifies the binary
  against the manifest, snapshots the current binary into a one-shot
  `~/.fermix/.previous` recovery slot, and atomically renames the
  staged binary into the installed path. `rollback/2` is a single
  rename back from the recovery slot — there is no version history
  or A/B install.
- `Fermix.CLI.Upgrade.run/1` orchestrates the full
  fetch → verify → snapshot → rename → restart sequence, polls the
  control socket for up to 10s as a post-swap health check, and
  rolls back automatically when the health check fails.
- `~/.fermix/upgrades.jsonl` audit log records every attempt with
  `{from, to, timestamp, sha256, status}` for `fermix doctor`
  consumption (Stage 7).
- `fermix upgrade` and `fermix upgrade --check` are now wired
  through `Fermix.CLI.UpgradeCommand`. `--check` reports current vs
  latest and the install method without touching disk.

### Added — M4.8 Stage 4 (OS daemon integration)
- `Fermix.CLI.Service` and the `Service.Templates`, `Service.Launchd`,
  `Service.Systemd` backends — install/uninstall/start/stop the
  daemon as a launchd `.plist` (macOS) or systemd `.service` unit
  (Linux). Two scopes per OS — user (default; per-user, no sudo) and
  system (`--system`; boot survival, sudo). On Linux user-scope, the
  installer runs `loginctl enable-linger` and aborts non-zero with
  the exact retry instructions if it fails (no degraded
  "works-while-logged-in" half-state).
- `fermix service install|uninstall [--user|--system]`,
  `fermix start|stop|restart [--user|--system]`. Each command
  refuses to operate when no unit is installed in the requested
  scope and points the operator at the right next step instead of
  silently no-op'ing.
- `Fermix.CLI.Daemon` — Unix-domain control socket
  (`~/.fermix/daemon.sock`, `0600`) that serves a tiny
  newline-delimited JSON request/response protocol. Methods:
  `status` (returns version, uptime, pid) and `shutdown` (replies
  then halts the BEAM via `:init.stop()`). Started only inside
  `fermix run`; stale sockets from prior crashes are removed on
  boot.
- `fermix status` queries the control socket and prints the daemon's
  liveness, version, uptime, and pid. Returns exit `3` when nothing
  is listening so monitoring scripts can branch on the conventional
  "service not running" signal.
- `fermix logs [-f|--follow] [-n LINES]` streams
  `~/.fermix/logs/fermix.log` via `tail`. Aborts with a clear
  message when the log file does not yet exist instead of hanging.
- File-logger rotation default bumped from 5 × 10 MB to 10 × 10 MB to
  match the milestone's stated retention budget.

### Added — M4.8 Stage 3 (Fermix-owned auth, drop runtime ~/.codex)
- `FermixCore.Auth.Store` — versioned, provider-scoped JSON store at
  `~/.fermix/auth.json`. Atomic writes via tmp+rename, `0600` perms,
  silent migration of the M3-era flat shape into the new nested
  schema.
- `FermixCore.Auth.RefreshClient` — extracted OpenAI token refresh
  HTTP shape so `TokenManager` and the new Codex import use one
  implementation.
- `FermixCore.Auth.CodexImport` — one-shot `~/.codex` → `~/.fermix`
  migration. Performs a single OAuth refresh against the Codex
  refresh token, persists the result, and never reads `~/.codex`
  again. Fails loud if the refresh fails (no degraded path).
- `fermix setup --import-codex` (also offered interactively when the
  Codex CLI auth file is detected and OpenAI is otherwise missing).
  Marks the openai provider with `auth_mode: :oauth` so subsequent
  daemon boots start `TokenManager`.
- `Readiness` recognizes `auth_mode == :oauth` as the canonical
  OAuth-configured signal alongside the legacy credential keys.

### Removed
- `TokenManager` no longer reads `~/.codex` at runtime — the codex
  bootstrap path, `:fork_refresh` handler, and the M3-temporary
  TODO comment are gone. A daemon that starts without
  `~/.fermix/auth.json` (or any equivalent provider config) logs a
  warning and `:get_token` returns `{:error, :no_token}`. Operators
  re-run `fermix setup` to migrate.

### Added — M4.8 Stage 2 (cross-compile + signed releases)
- `mix.exs` Burrito targets now cover `macos_aarch64`, `macos_x86_64`,
  `linux_aarch64`, `linux_x86_64`. Cross-compile from a macOS arm64 host
  validated locally (`fermix_linux_aarch64` builds as a 19 MB statically
  linked ELF).
- `.github/workflows/release.yml` — tag-driven (`v*.*.*`) release
  pipeline on `ubuntu-24.04`. Verifies tag matches `mix.exs` version,
  builds all four targets, signs each binary with cosign keyless OIDC,
  generates `releases.json`, and creates a GitHub Release with the
  binaries, signatures, certificates, and manifest attached. Auto-
  generated release notes include the cosign verification command.
- `scripts/release/build_releases_json.sh` — emits the signed-release
  manifest consumed by `fermix upgrade` (Stage 5). Schema is documented
  inline; `schema_version` field bumps on breaking changes.

### Added — M4.8 Stage 1 (Burrito single-binary)
- `fermix` CLI dispatcher (`Fermix.CLI`) routing argv to subcommand modules
  (`setup`, `run`, `version`, `help`). `start`/`stop` are registered but
  print a Stage 4 deferral message and exit `2` rather than silently
  delegating to `run`.
- Release-safe `FermixCore.Setup.Runtime` extracted from
  `Mix.Tasks.Fermix.Setup`; the Mix task is now a thin wrapper.
- `FermixCore.Application.start/2` decides at boot whether the binary was
  invoked through Burrito (`Burrito.Util.running_standalone?/0`) and
  routes accordingly:
  - `setup` — full supervision tree (needed for `Memory.Repo`), then
    `System.halt/1` before sibling apps boot. No port bind.
  - `run` — enable Phoenix endpoint server in env, start the supervision
    tree, and spawn the foreground daemon CLI. All sibling apps remain
    `:permanent` so OTP keeps the BEAM alive.
  - `version` / `help` / `start` / `stop` / unknown — read-only;
    `System.halt/1` runs before any sibling app starts. No file logger,
    no `Memory.Repo`, no `TokenManager`, no port bind.
- Burrito wrap step in `mix.exs`; `macos-aarch64` target shipped first.
- `FERMIX_HTTP_BIND` runtime env (default `127.0.0.1`) parsed via
  `:inet.parse_address/1`. Invalid values raise during `runtime.exs`
  evaluation so the daemon fails loud at boot rather than silently
  binding the wrong interface.
- Auto-generated `SECRET_KEY_BASE` if the env var is unset, so a freshly
  installed binary can boot before the user has configured anything.

### Distribution — Stage 1 acceptance gate
- **Compressed binary size:** `fermix_macos_aarch64` is **11 MB**
  (`11,455,336 bytes`). Hard ceiling for M4.8 is 100 MB; well within
  budget.
- Stage 1 verified end-to-end on `aarch64-apple-darwin`:
  `version` / `help` / unknown commands halt before any supervision tree
  starts; `setup --print-state` boots the full tree and halts; `run`
  binds `127.0.0.1` by default and `0.0.0.0` via `FERMIX_HTTP_BIND`.

### Known
- The packaged release logs a startup warning that
  `priv/static/cache_manifest.json` is missing. This is a pre-existing
  Phoenix digest-pipeline gap (the cache manifest is not produced by the
  current build) and does not block `fermix run`. Tracked separately.
