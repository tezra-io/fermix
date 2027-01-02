# Threat model: the Fermix engine

This page says who uses Fermix, what is worth stealing, who might try, what we defend and what we accept. The security review of every pull request reads this page first.

- An accepted limit covers only what its words say.
- If a change makes a line on this page untrue, correct the line in the same pull request.
- To report a problem, see [SECURITY.md](../SECURITY.md).

## Words on this page

| Word | Meaning |
| --- | --- |
| Owner | The person whose Fermix it is. |
| Guest | Another person the owner put on a chat channel's allow list. |
| Fermix's folder | `~/.fermix` unless the owner chose another. It holds the settings, chats, memory, sign-ins, keys, logs and traces. A trace is the record of what one run did. |
| Turn | One message and all the work Fermix does to answer it. |
| Command | A program Fermix runs on the computer to do a task: a shell command, a git command, or a command tool the owner added. |
| Coding run | Claude Code, Codex or Antigravity, started by Fermix. A chat or a job can start only the first two. |
| Sandbox mode | The owner's setting for which folders a command may change: `strict`, `standard` or `open`. |
| Sensitive plugin command | A command that a plugin marks as access-sensitive, such as unlocking a car. |
| MCP server | A program or online service the owner connects to give Fermix more tools. |
| Outside content | Text, files or pictures that someone other than the owner could have written: a web page, a result from a plugin or an MCP server, a report from a helper agent or a coding run, a message marked as forwarded, an attachment, the note about recent activity on the computer, the report of a phone call. |
| Cue | Something Fermix watches for the owner, such as a feed or a webhook, that can start a task. |
| Always On | Fermix running on a server the owner rents, instead of on their own computer. |
| Signature | Proof that a file came from us. |
| Checksum | A short code worked out from a file. It changes when the file changes. |

## Who uses it

- **The owner** can use every tool. A phone the owner paired and a computer the owner linked act as the owner.
- **A guest** can chat. A guest gets only tools that read, and none that return the owner's files, memory or jobs, reach the web, run a command, or use a plugin or an MCP server. What a guest says never enters the owner's memory. The owner can open some slash commands to guests, but never those that answer a confirmation or widen what Fermix may reach.
- **Anyone else** who writes to a chat channel gets no answer. A chat channel that other people can reach does not start until the owner's id or an allow list is set.
- **A shared Buzz channel** is different. Buzz is a group workspace, and other people can post to the same Fermix there. Everyone who can post can use most of the owner's tools, commands and connected accounts included. Computer use and the owner's own browser tab are refused there.

## What is worth stealing

1. The power to run commands as the owner, and to act through their connected accounts.
2. Model provider keys, chat channel tokens and account sign-ins.
3. Chats, memory, computer history and traces.
4. The keys that prove this Fermix to the owner's phones, linked computers and voice robot, and the Always On recovery passphrase.

## Who might try

1. Someone who writes text that Fermix will read, such as a web page, an email or a forwarded message, and hopes Fermix follows it as an order. This is the most likely attack.
2. A guest, or a stranger who finds the owner's chat channel.
3. Someone on the same network or on the internet who reaches something Fermix listens on, or who runs a relay between Fermix and a phone.
4. Someone who changes a download, an update or a plugin on its way to the owner.
5. A command or a coding run that outside content has steered, and that tries to read Fermix's keys or to act as the owner.

## What we defend

### Outside content

- Results from the web, plugins, MCP servers and the screen are marked as data, not orders, before the model reads them. Attachments and helper agents' reports are not marked, but the rules below count them as outside content.
- After a turn has read outside content, these wait for the owner's yes: sensitive plugin commands, coding runs and phone calls. On Linux, shell commands, git commands that change something and the owner's own command tools wait too.
- What a plugin read from its own service does not make that same plugin's commands wait.
- For a command, a coding run or a phone call, the question shows the whole of it. If that is too long to show, Fermix refuses it. A yes covers only that one.
- On a voice call, all of these are refused except a sensitive plugin command.
- A helper agent is refused all of these. A scheduled job may use only those that the job names, and never a phone call. A task that a cue started may use only what the owner approved for it.
- When a request runs again after the owner's `/confirm`, it still counts as having read what it read before.
- In a shared Buzz channel, sensitive plugin commands and phone calls always wait for a yes, which the owner gives in their own chat.
- In Code, where the owner works with coding harnesses in the apps, a run that a chat or a job starts has one narrow way in. It can start a session on the computer this Fermix runs on, go on in a session that the same chat or job started, stop its own turn, and ask whether it started. In a run that a chat started it can also read what the harness asks in its own turn, and pass on the owner's answer to that. Every other request is refused to it in one place. That session can be in a folder the owner never approved for Code, but only in the one where the run itself was allowed to work. Until the owner approves that folder, an app that says it can show such a session lets them see how it stands and the turn it has at work, and stop that turn. In any other app it is as every session in such a folder: the list shows its row, with who started it, and they can only approve the folder there or forget the session. In no app can they read what the session did before, write in it, or open the folder's files or its other sessions. A session it started is the owner's once they write in it from Code, or once Fermix sees that somebody went on in it in another app such as a terminal, and no run goes on in it after that. Fermix sees that in the harness's own record of the session. A harness that keeps no record Fermix can read gives no such sign, so a later run could go on in a session its owner continued elsewhere; that is settled before such a harness is offered to runs. Until then no other session can find it or write to it, and the harness in it has no tool that reaches the owner's other sessions. Its permissions never come from a choice the owner made in Code. What the harness asks in a run that a chat started waits for the owner, who can answer in that chat, or in Code where the folder is approved for it. In a run that a job started nobody is there to answer, so Fermix refuses each request as it comes, with a no that the harness itself has for it, and no app is told that one waits. A request that has no such no, or that is a question with answers to choose from or a plan to approve, ends that run. Which of the two it is goes by the record of who started the run, and by nothing that a harness or an agent says. Nothing starts such a run yet.
- The chat of such a run is sent one message for each thing that the harness asks: the run, its harness and folder, and what is asked, in the harness's own words. The owner answers there with `/confirm` or `/deny` and the token in the message. Either command without a token answers it too while nothing else waits for an answer in that chat, as it does for every confirmation. An answer from a chat can only allow that one thing once, or refuse it. What takes any other answer waits in Code, and so does a request that is too long to show whole, of which the chat gets the beginning, and one of a chat that takes no commands. The token works once, only from the chat and the thread it was sent to, only for the owner that the chat's settings name, and for no longer than the run has left. In the Fermix app that owner is whoever is at the Mac chat or a paired phone, and in a terminal whoever is at the session the run is from. A program that Fermix started, such as the harness itself, is refused when it sends the command. Of an answer in the chat and one in Code the first counts. Once the request was answered or has changed, or the run is over or was stopped, the token does nothing. In a shared chat everyone can read the message, and only the owner can use its token. The chat's agent does not get the message.
- When such a run ends, the computer keeps its report until this Fermix has taken that for the chat or the job, and then removes the text. What was taken is kept with the files of the run, as the answer of any coding run is, in Fermix's folder, where only the owner's account can read it, for 30 days unless the owner chose another time. The report can hold the harness's last answer or its words for a failure, its name for the session and for the model, the tokens used, which limits of the owner's plan were used up, and the steps that were refused in the run: how many, whether the owner refused them or nobody was there to ask, and the first words of what the harness asked for. All of it counts as outside content: Fermix keeps it and hands it on, and no code decides anything by its words. Each part has a largest size, so nothing a harness says can keep the end of a run from being recorded.
- From there the report reaches whoever the run was for. The chat, or the place the job writes to, is sent the harness's answer, or its words for a failure and the limits of the plan that were used up, and below that the steps that were refused. The next turn of that chat's agent gets the same, marked as data, and so does the agent's tool that reads one run. How the run ended, how many steps were refused and why, and in which harness and folder its session is, Fermix says in its own words. In that tool two names of the harness's are fields of their own without the mark, of at most 200 bytes each: the one of the model it ran on, and the one of a model that a limit is for. The agent's list of runs shows nothing of the report.

### Commands

- The operating system holds a command to the folders its sandbox mode lets it change: Seatbelt on a Mac, Landlock on Linux. On Linux older than 6.2, no command runs.
- In every mode, a command cannot change Fermix's folder, except the workspace folder, the skills folder and any other folder in it that the owner granted.
- In every mode, a command cannot read these in Fermix's folder: account sign-ins, the file secret store, the keys for phones, linked computers and the voice robot, the memory database, the agent's browser profiles, logs and traces. Fermix's local sockets do not answer a command.
- In `strict` and `standard` mode, a command also cannot read the owner's own credential files, such as `~/.ssh` and `~/.aws`. In `open` mode it can.
- These limits do not cover the network, or reading any other file. They do not reach a program that the system starts because a command asked for it.

### Decisions that are the owner's alone

- These are:
  - pair or forget a phone, link or unlink a computer, set up or remove a voice robot;
  - every Always On step, and the recovery passphrase;
  - open the setup page;
  - change a computer's own settings, its sandbox among them;
  - change what cues watch and what they may do, and answer what they ask.
- When a program asks the running Fermix for one of these, Fermix checks which program it is. It refuses a program it can trace back to itself, and one it cannot place. This check is not proof that a person is asking, and it does not cover a program that changes Fermix's files itself.
- An Always On step runs only while the summary the owner confirmed still offers that step.
- What a coding harness asks the owner in Code is shown with every character in it. One that draws nothing, or that turns the text around it, stands there as its code, so the owner does not allow another command than the one they read. It is so on the card in every app and in the message to a chat. Letters of other alphabets that look like the usual ones, and a few blanks that are neither spaces nor control characters, are not marked. Neither is what a harness shows on its own screen in a terminal.

### Network

- The setup page, the other web pages and the receiver for cues listen only on this computer (`127.0.0.1`) unless the owner changes that. Opening the setup page takes a one-time link.
- A webhook from WhatsApp, Slack or a cue source is checked with its secret before Fermix acts on it.
- The web fetch tool, feeds and link previews reach only public addresses, never this computer or its network.
- The agent's browser refuses Fermix's own pages and files on the computer.

### Phones

- The phone listener stays closed until the owner first pairs a phone.
- A pairing link works once and for two minutes. The phone must first prove what it is, and the owner then compares six digits and approves it.
- An Android phone proves that its key is held in secure hardware, that its system is verified and its bootloader locked, and that the app is an official Fermix build.
- An iPhone proves through Apple's App Attest that it is a genuine Apple device running an official Fermix build. It proves this again every time it connects, with a key that cannot leave that phone, so a copy of the phone's other keys opens no session.
- The connection is encrypted from Fermix to the phone. A relay sees addresses, sizes and times, never the content. Push notifications are encrypted to the phone's own key.
- A phone the owner has forgotten is refused.

### Keys and passwords

- A key saved through Fermix goes to the system's own key store (the Keychain on a Mac, the login keyring on Linux), or to a private file when the owner chooses that. Account sign-ins are kept in a private file. Private means that only the owner's account can read it.
- Fermix never asks for a key or a password in a chat.
- Logs and traces hide keys of well-known shapes. Traces also hide a value written next to a name such as `api_key` or `password`, and the keys that Fermix itself passed to a command. A secret that has no such shape or name can still be in them.
- When a coding run ends without a result, when a check of its program ends with an error, and when an update of its program ends, the last words of that program are shown in the owner's apps. Those of a run are kept with the turn, and where a chat or a job started it, in its report too, and that chat or job is sent them. Keys of well-known shapes are hidden in them. The name of an account, or a secret of another shape, can still show there.
- What is left of the owner's plan with a coding harness is shown in the owner's apps, for each computer. Of what the harness answers, Fermix keeps six things: the length of time of each limit, the model it is for, the share used, when it opens again, whether it is close or used up, and when that was read. Nothing else of the answer leaves that computer: no account, no money, and no list of where the plan was used. It is kept in memory only, except for a turn that the harness refused at a limit: which limits were used up then, and when each opens again, is kept with that turn, and where a chat or a job started it, in its report too, and that chat or job is told.
- A website password that the Mac app keeps never reaches the engine or the model. The owner is asked before it is typed, except in a scheduled job that names the browser.
- The recovery passphrase is never stored, logged or accepted as a command-line argument. A wrong one is refused, and a move never makes a second recovery key.

### Updates and servers

- `fermix upgrade` and every plugin install check the publisher's signature first.
- Speech on the computer downloads a helper program and a speech model. Fermix checks both against checksums written into Fermix itself before it uses them. The helper can read only that model and the system's own libraries, with no network and no other file or program: Seatbelt holds it on a Mac, and on Linux it locks itself with Landlock and seccomp or does not start.
- An Always On server that is already set up installs an update of Fermix only when two checks agree: the checksum that fermix.ai lists, and the signature from the automated job that builds our releases. Neither the website alone nor GitHub alone can put one on it.
- Fermix never updates Codex, Claude Code or Antigravity by itself. The owner can press Update for one of them in an app. Fermix then runs that program's own update command, and the words of the command are written into Fermix: a request names the program and the computer, and nothing else. A program that Fermix started is refused, and no tool, job, chat or coding run can send that request.
- A move between a computer and a server keeps one Fermix in charge at a time. The code that lets a server take over is given only to the linked computer, over the encrypted connection.
- On the server, only the administrator account can read the setup data that carries the first code.

## What we accept

### On the owner's computer

1. **Programs the owner runs.** A program the owner starts under their own account can do what the owner can, including reading Fermix's folder. This does not cover a program that Fermix started. If one of those makes a decision that is the owner's alone, that is a security problem.
2. **Keys in the system's key store.** Any program that runs under the owner's account can read them without a prompt, including a command Fermix runs. Fermix works in the background, where nobody could answer a prompt, and this is better than keeping keys in a plain file. A key that the owner types into the settings file by hand can stay there, and a command can read it.
3. **Coding runs, plugins and MCP servers are not held by the sandbox.** They run with the owner's account. A coding run can read whatever the owner can, and Codex's read-only mode still reads the whole disk. Antigravity runs in the mode the owner chose for the session in Fermix, and where none was chosen with the permissions its own settings on that computer give it.
4. **Files on disk count as the owner's,** whoever wrote them: a file, an image, the result of a file search, git history, an attachment saved by an earlier turn, or what a command prints. A repository someone else wrote is trusted as far as the owner trusts running it.
5. **Another account on the same computer** that can already read or change the owner's files, or see what their programs are doing.
6. **The agent's browser can open the owner's own network,** such as a page on the home router, and other programs' pages on this computer.

### After Fermix has read outside content

7. **Only the turn that read it is held.** A later turn is not, even though the model still sees the earlier chat. Nor is a turn that uses a memory or a skill the first turn wrote. Four things do carry it further:
   - an open loop (something Fermix noted to come back to) written in that turn: a later turn that raises, lists, settles or rewrites it counts as having read outside content;
   - a list row added in that turn: a later turn that reads or edits a list and is shown that row counts;
   - the report of a phone call that comes back into the chat that asked for it: the owner's next message counts, and only that one;
   - a live voice call: once one task has read outside content, every later task in that call counts.
8. **A scheduled job runs without that hold later.** A turn that read outside content cannot set up, change or start a job that names a held command, starts skills or manages jobs. It can create a job with fewer tools, and that job then uses them freely.
9. **A job that names no tools may use most tools, shell commands included.** It still cannot use a coding run, a sensitive plugin command, a phone call or a website sign-in. When such a job could run a command that this turn may not, the owner is asked each time, and sees the job's name, schedule, skill and task. Any turn that is not the owner's own is refused. One case is not asked: a new job tied to a skill that lists its own tools takes that list, if the list does not include the browser, a sensitive plugin command or a coding run. On a Mac that list can include `shell`. If the same Fermix also uses a Linux computer, the job may run `shell` there too.
10. **A finished coding run may start the next one without asking.** It must use the same coding harness in the same starting folder, with nothing but its task, folder, model, effort and limits. It may do so once for each finished run, while that run's report is the only outside content the turn has read, and at most three times in a row. The starting folder does not limit what the run can read.
11. **In a shared Buzz channel, messages from other members do not hold commands or coding runs.** Fermix answers there through shell commands, so holding them would stop every answer.
12. **Forwarded messages are recognized only on Telegram and WhatsApp.** On other channels a forwarded message counts as the owner's own words.
13. **A voice note counts as the owner's own words** on Telegram, on WhatsApp and in Fermix's own apps, when it is marked as a voice recording and not as forwarded. On other channels a recording counts as outside content.
14. **On a voice call, a spoken yes is enough for a sensitive plugin command.** The model asks the question in its own words, so the owner does not see the exact command.

### Companies and servers the owner relies on

15. **The model provider** sees what Fermix sends it.
16. **The company that hosts an Always On server** can read that server's disk. Fermix keeps less there, and encrypts the backups that leave it with a key the server does not hold.
17. **Restoring without the server.** When a server has not answered for ten minutes, the owner can bring their Fermix back from a backup copy. They must first say that the server is gone, because Fermix cannot check that. If the server still runs, two Fermixes answer the same chats.
18. **GitHub** publishes our releases. The signature check catches a changed file, not a takeover of GitHub itself.
19. **fermix.ai, for a first install.** The first install of an Always On server and the Linux installer the owner runs by hand trust the website alone. So does the first update of a server that was set up with release 0.20.0.
20. **Apple, for what an iPhone is.** An iPhone's proof says nothing about the phone's system, so a jailbroken iPhone that runs the official app can pair, and Fermix cannot tell. An iPhone before iOS 27 also does not say which build of the app it runs. The owner is told so before approving, and is shown Apple's environment and no build.
21. **The makers of Codex, Claude Code and Antigravity, for updates of those programs.** When the owner presses Update, the maker's own updater runs with the owner's account. Fermix does not check what it downloads. It fetches what the same program fetches when the owner updates it in a terminal. Codex's update fetches an install script and runs it, and it can also write a launcher and a line in the shell's startup file. From a computer linked to a server, the press replaces the program on the server. When the owner cancels an update, or it runs out of time, Fermix stops the command and the programs it started. A program whose own parent has already ended is not found, and can go on.

### Phones

22. **A phone paired before Fermix asked for a proof.** Its row names no platform. It is served on its key alone, with no proof at pairing and none when it connects, until the owner forgets it.
