<div align="center">

# cal-gate

**Let AI agents use your Mac calendars and reminders, on your terms.**

A menu bar app where you choose which calendars agents may see, approve their changes, and undo them.

**macOS 14+** · **Apple silicon and Intel** · **Claude Code, Codex and any agent that can run a command**

[Download the latest release](https://github.com/sw-aka/cal-gate/releases/latest)

</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/approval-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/approval-light.png">
  <img alt="The cal-gate window. An agent's request to add an event waits in the list, with its details and the Approve and Deny buttons on the right." src="docs/screenshots/approval-light.png">
</picture>

- **Access for each calendar.** Hidden, Read only, Ask me first, or Change without asking. Every calendar and reminder list starts Hidden. The choice applies to all agents alike.
- **You approve changes.** See what an agent wants to do, with the old value next to each new one, edit it, leave out some of the changes, approve or deny. If the event changed after you looked, nothing is applied and you are asked again.
- **Undo.** Every change an agent makes is kept for 7 days with its before and after. Almost all can be undone.
- **Works with what you have.** iCloud, Google, Exchange and local calendars through the Calendar app, plus CalDAV servers directly.
- **No cloud service of its own.** No account, no analytics. What an agent reads does go to that agent, and usually to its AI provider.

> [!IMPORTANT]
> cal-gate controls only what goes through it. An agent that runs without a sandbox, or has its own calendar access, can go around it. Read [what it can and cannot stop](#what-it-can-and-cannot-stop).

## See it work

![A short recording: an agent's request arrives, its time is edited, it is approved, and it is then undone in the Change log.](docs/screenshots/demo.webp)

The pictures on this page show the real app with invented calendars.

## Install

1. Download `cal-gate-VERSION.zip` from the [latest release](https://github.com/sw-aka/cal-gate/releases/latest) and open it.
2. Move **cal-gate** to your Applications folder.
3. Open it. macOS refuses and may warn about malicious software. It does this because cal-gate is not notarized, which means that Apple has not checked it. Click **Done**, not **Move to Trash**.
4. Within an hour, go to **System Settings > Privacy & Security**, scroll down to the message about cal-gate and click **Open Anyway**. If the button is not there, open cal-gate again first.
5. macOS asks **Open "cal-gate"?** Click **Open Anyway** a second time, then enter the name and password of an administrator of this Mac.

You do this once. Updates install from inside the app. The wording differs a little between macOS versions; Apple describes the steps [in its Mac User Guide](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac).

<details>
<summary><strong>Verify your download</strong> (optional)</summary>

The release has a `.sha256` file next to the ZIP. Safari may unpack the ZIP and put it in the Trash: move it back first. In Terminal, go to the folder with both files and run these commands, with the number of your version in place of `VERSION`:

```sh
shasum -a 256 -c cal-gate-VERSION.zip.sha256
ditto -x -k cal-gate-VERSION.zip .
codesign --verify --deep --strict cal-gate.app
codesign -d --extract-certificates=cal-gate-certificate cal-gate.app
shasum -a 1 cal-gate-certificate0
```

The last line must match [`Config/signing-certificate.sha1`](Config/signing-certificate.sha1) in this repository (capital letters do not matter).

</details>

## Set it up

cal-gate opens on **Get started**, which takes you through four steps:

1. **Permission.** Allow access to Calendars and Reminders. You can allow only one of them. macOS asks for full access, because it has no read-only choice; what agents get is decided in the next step.
2. **Access.** Choose what agents may do with each calendar and list.
3. **Agents.** Install the `cal-gate` command and a skill for Claude Code, Codex or both.
4. **A test.** Send a request to a Practice calendar that exists only in memory, then edit, approve and undo it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/setup-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/setup-light.png">
  <img alt="The Get started page with its first steps: permission, access and agents." src="docs/screenshots/setup-light.png">
</picture>

Nothing is installed for agents until you confirm it. Each item is one file:

| Item | File |
|---|---|
| Command line tool | `~/.local/bin/cal-gate` |
| Skill for Claude Code | `~/.claude/skills/cal-gate/SKILL.md` |
| Skill for Codex | `~/.agents/skills/cal-gate/SKILL.md` |

**Remove** takes a file away again and puts back the one it replaced. A file that was changed after installation is left alone: delete it yourself. cal-gate does not edit your shell or agent settings.

Then start a new session with your agent and ask something like "What is on my calendar tomorrow?" or "Add lunch on Friday at 12:30". The agent may first ask whether it may run the `cal-gate` command. That question comes from the agent, not from cal-gate.

When a change waits for you, the menu bar icon shows the number of waiting requests. If you allowed notifications, you get one too. A request you do not answer expires after 24 hours, and nothing is changed. You can choose another time in Settings.

cal-gate is a command, not an MCP server: an app that cannot run commands on your Mac cannot use it. Agents cannot invite people to events.

## Choose what agents may do

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/access-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/access-light.png">
  <img alt="Calendars and Lists, with an access level chosen for each calendar and reminder list." src="docs/screenshots/access-light.png">
</picture>

| Access | What an agent can do |
|---|---|
| **Hidden** | Nothing. The calendar is not listed, and its events are reported as not found. |
| **Read only** | Read and search. |
| **Ask me first** | Also ask for changes. Each one waits for you. |
| **Change without asking** | Change things at once, without asking. Changes are still logged and can be undone. |

**These always ask you**, also with Change without asking:

- changing, moving or deleting an event with other attendees, because the server may write to those people;
- changing or deleting more than one event of a repeating series in one request;
- moving a repeating event to another calendar, which always moves all of it. A series with events you or an agent changed one by one can only be moved in Calendar.

When one change in a request has to ask, the whole request waits. Requests are judged one at a time: with Change without asking, an agent can still change or delete several events of a series by sending a separate request for each.

**These do not ask you:**

- reading and searching any calendar or list that is not Hidden. What an agent reads becomes part of its conversation;
- with Change without asking: adding events and reminders, also repeating ones, changing or deleting a single event or a reminder, and moving one between two such calendars or lists. If other people can see the calendar it moves to, they can then see the event.

A new access level counts from then on. An agent that was already waiting for your answer to a request still gets that answer after you hide the calendar.

## Undo a change

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/changes-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/changes-light.png">
  <img alt="The Change log with an edited event, showing its values before and after and the Undo button." src="docs/screenshots/changes-light.png">
</picture>

The **Change log** keeps each change for 7 days, or as long as you choose in Settings. If the event changed again in the meantime, cal-gate asks before undoing. On CalDAV calendars, a later change to one date of a repeating event can go unseen if the other app saved a wrong time of change or none. Before cal-gate saves an approved change or an undo, an instant remains in which another change can go unseen: for Apple calendars and reminders, because macOS has no "save only if unchanged", and for the rare CalDAV servers that give their files no version (ETag).

Some things cannot be restored completely. An event brought back after a delete is a new event, without its attendees or location alerts. A repeating series is brought back from its rule, without occurrences you had changed or removed one by one, and a series that was split stays split. cal-gate says so before undoing.

## CalDAV accounts

cal-gate can also connect to a CalDAV server itself, such as Nextcloud, Radicale or Fastmail. Events there can have tags, status, privacy, priority and color, which macOS does not offer to other apps. Add the server in **Settings > CalDAV accounts**. Use an app password if your server has them. When the password changes, choose **Update password** there; the calendars and their access stay as they are.

## What it can and cannot stop

cal-gate is the only door for agents that use the `cal-gate` command. Through it, an agent cannot read a hidden calendar, approve its own request or change its access.

Agents are not kept apart from each other: each one can see all waiting requests, except those for hidden calendars, and cancel them. The name shown with a request is the one the agent gave itself.

**An agent that runs without a sandbox has the same rights as you.** It could read cal-gate's files, including CalDAV passwords and the change log. It could change cal-gate's settings, control the app or click Approve. If your terminal has calendar access, it could skip cal-gate altogether. Against such an agent cal-gate prevents mistakes, not attacks.

To limit such an agent, run all of it in a sandbox that:

- allows connecting to one socket, `~/Library/Application Support/cal-gate/agent/agent.sock`;
- blocks reading and writing the rest of `~/Library/Application Support/cal-gate`;
- does not let the agent control other apps, or start programs outside the sandbox.

<details>
<summary><strong>Claude Code's sandbox</strong></summary>

Claude Code's sandbox for commands is off unless you turn it on. When it is on, it limits all commands Claude runs, not only cal-gate, and macOS blocks sockets that are not listed. In `~/.claude/settings.json`:

```json
{
  "sandbox": {
    "enabled": true,
    "allowUnsandboxedCommands": false,
    "failIfUnavailable": true,
    "network": {
      "allowUnixSockets": ["~/Library/Application Support/cal-gate/agent/agent.sock"]
    },
    "filesystem": {
      "denyRead": ["~/Library/Application Support/cal-gate"],
      "denyWrite": ["~/Library/Application Support/cal-gate"]
    }
  },
  "permissions": {
    "deny": [
      "Read(~/Library/Application Support/cal-gate/**)",
      "Edit(~/Library/Application Support/cal-gate/**)"
    ]
  }
}
```

Merge this into your existing settings; do not replace the file. The sandbox covers commands, and the `deny` rules cover Claude Code's own tools for reading and editing files. Hooks, local MCP servers, commands in `excludedCommands` and commands you type after `!` still run with your rights. Anthropic says that this sandbox is [not a security boundary](https://code.claude.com/docs/en/sandboxing): it prevents accidents. For more, run Claude Code itself in a sandbox, a container or a virtual machine.

</details>

<details>
<summary><strong>Codex's sandbox</strong></summary>

Codex's sandbox blocks cal-gate's socket, and its setting for allowing one socket [does not currently work on macOS](https://github.com/openai/codex/issues/25416). When Codex asks to run a `cal-gate` command outside its sandbox, approve that command only. If your Codex never asks, it cannot use cal-gate. Codex's standard sandbox can also read cal-gate's data folder, including CalDAV passwords, unless you deny that folder in a permission profile.

</details>

Calendar entries can also carry text written by other people, such as an invitation. An agent that reads one may follow instructions hidden in it, which is a good reason to use **Ask me first**.

## The command line

Your agent normally does this for you, but the command works in Terminal too:

```sh
cal-gate calendars
cal-gate events --from 2026-11-05 --to 2026-11-12
cal-gate search "dentist"
cal-gate create-event --calendar ID --title "Lunch" --start 2026-11-06T12:30 --end 2026-11-06T13:15
cal-gate pending
```

The first command shows the ID of each calendar that is not Hidden.

If Terminal does not find `cal-gate`, run this once and open a new window (for zsh, the macOS default):

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zprofile
```

One read covers at most four years. If a server does not answer, an event cannot be read or there are too many, the list says that it is incomplete.

Add `--json` for structured output. The [skill](skill/cal-gate/SKILL.md) lists every command, and exit codes for scripts.

## Use a second Mac (optional)

cal-gate on one Mac can approve requests and change settings for cal-gate on another. This goes over your own SSH login, with nothing in between.

<details>
<summary><strong>Set up the second Mac</strong></summary>

1. On the Mac with the calendars, turn on **Remote Login** in System Settings, and **Allow control from another Mac** in cal-gate's Settings.
2. On the other Mac, check that `ssh HOST` works in Terminal without asking for a password.
3. There, choose **Control another Mac** in cal-gate's Settings and enter the host.

The other Mac then shows only the requests of the Mac with the calendars. Agents on it have no calendar access until you choose **Use this Mac's calendars** in its Settings.

Anyone who can log in over SSH to your account on the Mac with the calendars can then approve requests. Keep that SSH key away from agents.

</details>

## Updates

cal-gate asks GitHub once a day whether there is a new version, and shows **Update to** with the version in its menu if there is. Nothing is downloaded until you agree. You can turn the check off, or check yourself, in **Settings > Updates**. Your settings and calendar access stay.

## Privacy

- cal-gate has no server and collects nothing.
- It connects only to GitHub for updates, to CalDAV servers you add, and over SSH to a second Mac if you set one up.
- Settings, requests and the change log are in `~/Library/Application Support/cal-gate`. CalDAV passwords are there too, in files only your user can read. They are not encrypted by cal-gate and not in the Keychain.

## Uninstall

1. In **Settings > Agents**, choose **Remove** for each installed item, and turn off **Launch at login**.
2. Quit cal-gate from its menu bar icon.
3. Optional: to also remove its preferences and permissions, run this in Terminal while the app is still there:

   ```sh
   defaults delete com.alldeploy.calgate
   tccutil reset Calendar com.alldeploy.calgate
   tccutil reset Reminders com.alldeploy.calgate
   ```

4. Move cal-gate to the Trash.
5. To delete its data, including CalDAV passwords, delete `~/Library/Application Support/cal-gate`. If you ever chose **Replace** for an agent file, look in its `agent-setup` folder first: earlier versions of your own files are kept there.

Your calendars are not affected.

## If something does not work

- **The agent says cal-gate is not running (exit code 7).** Open cal-gate. If it is open, the agent's sandbox blocks the socket: see [what it can and cannot stop](#what-it-can-and-cannot-stop).
- **The command is not found.** Use the full path, `~/.local/bin/cal-gate`, or [add its folder to your `PATH`](#the-command-line).
- **The agent finds no calendars.** They all start Hidden: choose another access for them in **Calendars & Lists**.
- **cal-gate itself shows no calendars.** In **System Settings > Privacy & Security**, cal-gate needs **Full Access** under **Calendars** and must be on under **Reminders**. Being allowed only to add events is not enough.

Found a security problem? [Report it privately](SECURITY.md).

## Build it yourself

Run `sh scripts/build-app.sh`. [RELEASING.md](RELEASING.md#build-it-yourself) explains what you need and how signed releases are made.

## License

cal-gate is free software under the **GNU Affero General Public License, version 3 only** (`AGPL-3.0-only`). See [LICENSE](LICENSE). It comes without any warranty. It includes [Sparkle](https://sparkle-project.org) for updates; its license is in [NOTICE](NOTICE).

cal-gate is an independent project, not made or endorsed by Apple, Anthropic or OpenAI.
