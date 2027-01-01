# Install the console on your own machine

This guide sets up the [local console](CONSOLE.md) on your own Windows
laptop and opens it from your own phone. Follow it top to bottom; it needs no
one else's help and no administrator rights. Run every command here from a
normal PowerShell window, never an elevated one.

One console runs per machine. It shows every factory
on this machine (what `factory status --json --all` finds), and nothing from
anyone else's machine. It listens on `127.0.0.1` only, and the data never
leaves the machine: the phone reaches it through your own Tailscale account.

## What you need

- **Windows** with your own Windows account. No elevation is needed.
- **PowerShell 7.6 or newer**: `pwsh --version`.
- **Factory**: a clone of this repository or the extracted runtime ZIP, with
  the folder that holds `factory.ps1` on `PATH` (see "Install and configure"
  in the [README](../../README.md)).
- **Node.js 20.11 or newer**: `node --version`. If `node` is not on `PATH`,
  set `CLAUDE_FACTORY_NODE` to its full path. The console runs from the
  shipped `console/dist` and Node's built-in modules: setup runs no
  `npm install` and needs no network.
- **For the phone**: Tailscale on the laptop and on the phone, both signed in
  to the **same** Tailscale account, with HTTPS certificates enabled once for
  your tailnet. Steps 1 to 3 of [CONSOLE-PHONE.md](CONSOLE-PHONE.md#set-up)
  cover this. Keep the Tailscale Windows service running: the console checks
  that each phone request arrives through it.

## Install with one command

```powershell
factory console setup
```

It does, in this order:

1. checks that it runs on Windows and not elevated, that Node is new enough,
   that the shipped console files are there, that the port is free and, when
   it is to start the console, that the console folder can keep `console.json`
   readable by your account only. If one check fails, it says which and
   changes nothing;
2. registers the logon task through `factory console install`, or replaces
   it when the folder or the port changed; a matching task is kept. The task
   starts the console when you sign in, with your limited token;
3. starts the console, or restarts it (see [Update](#update) for when);
   otherwise it leaves it running;
4. prints the status and the next phone steps.

It never runs `tailscale serve` or `tailscale funnel`, never prints the path
secret, and touches only your own console folder (`<runtime home>\console`,
see [CONSOLE.md](CONSOLE.md#files)). `--port N` picks another port; later runs
keep it, even over `CLAUDE_FACTORY_CONSOLE_PORT`. `--json` prints the result
as one document. Never run setup elevated: it refuses, because the console
would then run with the administrator token.

Then open `http://127.0.0.1:47800/` on the laptop. With no factory yet, the
list is empty; factories appear as you set them up with `factory init`.

The blue factory icon appears in the Windows notification area, sometimes
under hidden icons. Double-click to open the overview. **Pair and open browser**
opens the pairing page in your default browser. From the inbox, click
**Factory console** to return to the overview. Look for **Paired** beside
**My factories**. If another browser profile shows **Read-only**, run
`factory console pair` in your own PowerShell window and paste the new link
into that profile's address bar within two minutes. Each link works once.
Pair again after a console restart. **Start** runs in the background
and becomes a red **Stop** while the factory runs; a green dot and **Running**
beside its title say the same.
Only **Open terminal** needs Windows Terminal with `wt.exe` on PATH.

Star the projects you want and choose **Start favorites**, which starts the
ones that are not running. To have one of
them open automatically, also select **Start at sign-in** on its card.
Updating the checkout alone does not register a logon task. See
[Starting factories and opening chats](CONSOLE.md#starting-factories-and-opening-chats).

## Set up phone access

Run these commands **in your own terminal, not through an AI agent** or any
tool that records its output: `set`, `command` and `rotate` print the path
secret as part of the serve command. If that has happened, run
`factory console tailscale rotate` yourself, then the steps below again.

1. Tell the console who you are, with your Tailscale login and this laptop's
   name on the tailnet. Step 1 of [CONSOLE-PHONE.md](CONSOLE-PHONE.md#set-up)
   shows where to find the `ts.net` name, and step 4 the login:

   ```powershell
   factory console tailscale set you@example.test laptop.tail1234.ts.net
   ```

2. Apply it: `factory console setup` again restarts the console.
3. Print the serve command and run it once:

   ```powershell
   factory console tailscale command
   ```

   It prints `tailscale serve --bg --https=443 http://127.0.0.1:47800/<secret>`.
   Run that line as printed. Never use `tailscale funnel` for the console: it
   refuses every phone request while Funnel is on or its state is unknown.

## Check that it works

- On the laptop, `http://127.0.0.1:47800/` shows the console.
- `factory console status` shows `Funnel: off` and `Phone access: ready`.
- On the phone, with Tailscale on, `https://<machine>.<tailnet>.ts.net/`
  shows the console.
- Others are refused: a device signed in to another Tailscale account gets
  `Request refused (tailscale-login)`, and a request on the laptop that copies
  the Tailscale headers gets 403. The commands are in
  [CONSOLE-PHONE.md](CONSOLE-PHONE.md#check-that-others-are-refused).

## Pair the inbox

The inbox shows questions, GO and MY CALL read-only until you pair. To answer
from the laptop, run `factory console pair` (or `factory console pair --open`)
and open the printed one-time link in the browser. To answer from the phone,
run `factory console pair --phone` and open its link on the phone. Run both
in your own terminal, not through an AI agent: an agent shell is refused.
What pairing protects and how to unpair are in
[CONSOLE.md](CONSOLE.md#writes-and-pairing) and
[CONSOLE-PHONE.md](CONSOLE-PHONE.md#answers-from-the-phone).

## Update

Update the factory (`git pull` in the clone, or extract the new runtime ZIP;
if it lands in a new folder, put that folder on `PATH`), then run the same
command again:

```powershell
factory console setup
```

It keeps `tailscale.json` with its path secret and the port, and keeps the
logon task unless the folder or the port changed. It restarts the console
only when one of these holds, and prints which:

- it runs from another folder;
- it runs on another port;
- `tailscale.json` changed or was removed;
- it does not answer;
- it was not started by setup;
- the console files changed: `console/server`, `console/dist`, `scripts/`
  or `MANIFEST.json`.

With nothing changed, `console.json` and the running console stay as they
are. The serve command stays valid; only after a port change run
`factory console tailscale command`, in your own terminal, and the new serve
command.

To replace the path secret, in your own terminal:
`factory console tailscale rotate`, then `factory console setup`, then
`factory console tailscale command` and the new serve command. The old one
stops working.

## Uninstall

```powershell
factory console uninstall
```

```powershell
factory console stop
```

```powershell
factory console tailscale clear
```

The last one removes `tailscale.json` and prints
`tailscale serve --https=443 off`: run that to stop serving the console on
your tailnet. Factories keep working; none of them needs the console.

`setup.json` and `console.log` stay in your console folder
(`<runtime home>\console`, see [CONSOLE.md](CONSOLE.md#files)). After the
console has stopped, delete them by hand if you want nothing left behind;
a later setup starts afresh without them.

## Troubleshooting

| Symptom | What to do |
| --- | --- |
| Setup says Node.js is required | Install Node.js 20.11 or newer, or set `CLAUDE_FACTORY_NODE` to its full path, and run setup again. |
| Setup says the console files are missing | The clone or ZIP is incomplete. Use a complete one; setup does not build the interface. |
| `Note: 'factory' on PATH is not this folder` | Another copy of the factory comes first on `PATH`. Put this folder there instead. |
| Setup says it must not run elevated | Open a normal PowerShell window and run it there. |
| `Warning: The logon task ... could not be updated: Access is denied` | The task was registered from an elevated session. The console still started. Run `factory console install --port N` once from an elevated PowerShell (that command only, never setup), or delete the task in Task Scheduler and run setup again. See [CONSOLE.md](CONSOLE.md#autostart). |
| Setup says the port is in use | `factory console setup --port N`, then, in your own terminal, `factory console tailscale command` and the new serve command. |
| `Phone access: refused (serve-state-unknown)`, any code | First check that the Tailscale Windows service is running: start the Tailscale app, or the Tailscale service in Windows Services. Then see the table in [CONSOLE-PHONE.md](CONSOLE-PHONE.md#troubleshooting). |
| Any other `Phone access: refused (...)` or `Request refused (...)` | See the table in [CONSOLE-PHONE.md](CONSOLE-PHONE.md#troubleshooting). |
| The console does not start at logon | `factory console status` shows whether autostart is installed; run `factory console setup` again. |
