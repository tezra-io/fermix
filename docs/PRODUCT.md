# Product principles

These are the rules for what Fermix is and how it behaves. They apply to the engine and to the Mac, Linux, Android and iPhone apps. Read them before you design or build a feature.

**How to use this page**

- Each principle has a line for what it covers and a line for what it does not. Both lines are part of the rule. Never quote a principle without them.
- Security comes first. Where a principle and a repository's `docs/THREAT_MODEL.md` disagree, the threat model wins.
- If a feature cannot follow a principle, ask the maintainer before you build it.

**Words on this page**

- The **owner** is the person whose Fermix it is: they installed it and use it.
- The **maintainer** is the person who decides what goes into the Fermix project. `AGENTS.md` calls them the owner.
- A **harness** is a coding tool from another maker that Fermix runs, such as Claude Code, Codex or Antigravity.

## 1. Fermix runs on the owner's own computer or server

The owner's chats, memory and settings stay on a computer or server that the owner controls. There is no Fermix account to sign up for, and we do not hold their data.

- **Covers:** where we run a server that a feature needs, such as the relay that connects a phone, that server passes on encrypted data it cannot read.
- **Does not cover:** what the owner chooses to send out. The model provider they picked gets what it needs to answer, and a service they connect gets what Fermix sends it for them.

## 2. A feature that is on by default works with nothing to set up

It works after a new install and after an update, without a new setting to fill in.

- **Covers:** Fermix works a value out from what it already knows, instead of asking the owner for it.
- **Does not cover:** features that start switched off. Computer history, computer use, voice calls, meetings and phone calls, for example, stay off until the owner turns them on. Something only the owner can give, such as a sign-in or a system permission, is still asked for.

## 3. Add a setting only when you can name who would change it, and why

- **Covers:** limits, waiting times and sizes. These are fixed in the code.
- **Does not cover:** real choices. What Fermix may do, what it keeps and which provider gets the owner's words are the owner's to choose, so they stay settings.

## 4. If the owner can ask for it in a sentence, do not build a form for it

- **Covers:** work the owner asks Fermix to do. A code review, for example, is a typed message, not a page of fields.
- **Does not cover:** passwords and keys. They have their own fields, and Fermix never asks for them in a chat. Settings screens also stay, so the owner can see what is set and change it.

## 5. Connecting an account is the permission to use it

When the owner connects an account, Fermix may use what that connection offers. Do not add a second permission on top.

- **Covers:** the owner's own requests, for reading and for making changes.
- **Does not cover:** other people, and commands that a plugin marks as sensitive, such as unlocking a car. `docs/THREAT_MODEL.md` says who may use what, and which commands wait for the owner's yes.

## 6. Be curious, not creepy

Fermix may come back to something that matters to the owner. It does not look things up about everything they say, and it never makes them teach it.

- **Covers:** what Fermix does without being asked, such as following up on something the owner has to do or is waiting for.
- **Does not cover:** what the owner asks for. When they ask Fermix to look something up, it does.

## 7. When the app and the engine have different versions, only the new feature is missing

The app and the engine update separately, so one can be older than the other. Everything that worked before must still work.

- **Covers:** each new request between an app and the engine names the oldest version that supports it. The app says that an update is needed, instead of failing.
- **Does not cover:** going back to an older version. An older engine may not be able to open data that a newer one has changed. The release notes say what going back takes.

## 8. When something fails, say what failed

Show the message from the service or tool that failed, in its own words. If it gave none, name the step that failed. Never show only "something went wrong".

- **Covers:** what the owner reads in an app or a chat, and what Fermix writes to its logs.
- **Does not cover:** passwords and keys. Never show or log one, even when the message contains it.

## 9. The engine decides, and the apps show it

The engine holds the facts and makes the decisions. An app shows what the engine tells it and passes on what the owner does.

- **Covers:** lists and states. An app never keeps its own list of models or providers, and never works out by itself whether a task is done.
- **Does not cover:** what belongs to the device the app runs on: its windows, microphone, camera and notifications, and the website passwords the Mac app keeps.

## 10. A harness stays its maker's own tool

Fermix starts and shows each harness through its maker's own program and its own sign-in. Fermix does not copy one, and does not become a coding tool of the same kind.

- **Covers:** each harness keeps its own features. A feature that only one of them has is shown only for that one. On screen it is called a "harness", never an "agent".
- **Does not cover:** Fermix's own work on the owner's computer. Fermix still reads and changes files and runs commands with its own tools.

## 11. Fermix uses any app or website by general rules, never by a list of names

When Fermix works on the owner's screen or in a browser, do not write code for one named app or site.

- **Covers:** computer use and the browser.
- **Does not cover:** integrations. A Gmail plugin or a Telegram channel is made for one service on purpose. A list that the owner makes, such as the apps that computer history may record, is also fine.

## 12. In a Code session, Fermix does not refuse what the harness allows by itself

A new refusal or limit in a Code session needs the maintainer's yes.

- **Covers:** Code sessions, where the owner works in a harness through Fermix.
- **Does not cover:** limits the maintainer has already decided. For example, when Fermix wants to start a coding run after reading something another person could have written, it waits for the owner's yes. The rest of Fermix, such as its chat channels and its own tools, also keeps its own limits.
