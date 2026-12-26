# Security

## Report a problem privately

[Report it with GitHub's private form](https://github.com/sw-aka/cal-gate/security/advisories/new). The report is not public: at first only you and the maintainer can read it. You need a GitHub account.

Please do not open a public issue for it, and leave real calendar data, passwords and tokens out of the report.

Helpful to know:

- the versions of cal-gate and macOS;
- the steps that show the problem, and what an agent or another program gains by it;
- whether the agent runs in a sandbox.

## What counts

For example, an agent that uses only the `cal-gate` command, with or without a sandbox, and still can:

- read a hidden calendar or reminder list;
- change something without the approval it needs, or make you approve something other than what the window shows;
- change its own access or cal-gate's settings.

Also a way to:

- do any of this, or read a CalDAV password, from a sandbox set up as the README describes;
- approve requests or change settings from another Mac without your SSH login, or while **Allow control from another Mac** is off;
- read cal-gate's data as another user of the Mac;
- install an update that is not signed with cal-gate's update key.

An agent without a sandbox has the same rights as you and can go around cal-gate, for example by reading its files or clicking Approve. That is a known limit, not a security problem in the app: see [what it can and cannot stop](README.md#what-it-can-and-cannot-stop).

## Versions

Only the [latest release](https://github.com/sw-aka/cal-gate/releases/latest) gets security fixes.
