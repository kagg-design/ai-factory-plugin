# Console on your phone through Tailscale

The [local console](CONSOLE.md) listens on `127.0.0.1` only. To open it from
your own phone, `tailscale serve` publishes it over HTTPS on your own tailnet,
and the console accepts a proxied request only from you: the Tailscale login
you set as the owner, through `tailscale serve`, never through Funnel.

Each person uses their own Tailscale account on their own laptop and phone.
Nothing here opens a port to the internet or changes DNS.

## Set up

1. **Install Tailscale on the laptop** (Windows) from the Tailscale download
   page and sign in with your own account. In the tray menu, check that the
   laptop is connected, and note its name on the tailnet:
   `tailscale status --json --peers=false` shows it as `Self.DNSName`, for
   example `laptop.tail1234.ts.net` (without the final dot).
2. **Install Tailscale on the phone** (App Store or Google Play) and sign in
   with the **same** account. Turn the VPN on in the app.
3. **Enable HTTPS** for your tailnet once, if it is off: the admin console's
   DNS page, "HTTPS Certificates". `tailscale serve` asks for it when needed.
4. **Tell the console who you are**, with your Tailscale login (the app shows
   it under your account; a GitHub sign-in looks like `name@github`):

   ```powershell
   factory console tailscale set you@example.test laptop.tail1234.ts.net
   ```

   It writes `tailscale.json` next to `console.json`, readable by your
   Windows account only, with a new random path secret, and prints the serve
   command. If the console is running, restart it:
   `factory console stop`, then `factory console start`.
5. **Run the printed command** on the laptop, once:

   ```powershell
   tailscale serve --bg --https=443 http://127.0.0.1:47800/<secret>
   ```

   `--bg` keeps the configuration across restarts of Tailscale and of the
   laptop. `factory console tailscale command` prints it again. Never run
   `tailscale funnel` for this port: the console refuses every proxied request
   while Funnel is on.
6. **Check the state**: `factory console status` shows

   ```text
   Tailscale: owner you@example.test, https://<machine>.<tailnet>.ts.net/
   Funnel: off
   Phone access: ready
   ```

   The console reads the Tailscale state at start and then once a minute.
7. **Open `https://<machine>.<tailnet>.ts.net/` on the phone.** Add it to the
   home screen if you like.

## Check that others are refused

- From a device signed in to another Tailscale account that can reach the
  laptop (for example after sharing the laptop with that account), open the
  same address: the console answers `Request refused (tailscale-login)`.
- On the laptop, a request that copies the headers is refused too:

  ```powershell
  Invoke-WebRequest -Uri http://127.0.0.1:47800/api/health -Headers @{ 'Tailscale-User-Login' = 'you@example.test' } -SkipHttpErrorCheck | Select-Object StatusCode, Content
  ```

  It answers 403 `(proxy-proof)`; with the secret in the path it answers 403
  `(proxy-process)` or another reason, because the connection does not come
  from the Tailscale service.
- Opening the ts.net address in a browser on the laptop itself is refused
  `(self-origin)`: use `http://127.0.0.1:47800/` there.

## Open an orchestrator

The overview lists running factories first. A dot with **Running**,
**Paused** or **Stopped** beside each title shows the state, also before
pairing. After pairing, **Wake and open chat** resumes
the saved Claude session on the computer and opens its verified session link
in the browser. The process must be running to open the link, and Remote
Control still needs a working connection. **Connect Codex** reports the shared
server connection so you can continue in Codex. Both actions leave the queue
and its pause untouched. Factory, scheduler, terminal and sign-in controls stay on the
computer. See [launcher controls](CONSOLE.md#starting-factories-and-opening-chats).

## Commands

| Command | Effect |
| --- | --- |
| `factory console tailscale` | The configuration and, while the console runs, its live state. |
| `factory console tailscale set <owner-login> <host>` | Sets the owner and the ts.net name; keeps the secret if there is one. |
| `factory console tailscale command` | Prints the serve command. |
| `factory console tailscale rotate` | Replaces the secret. Restart the console and run the new serve command; the old one stops working. |
| `factory console pair --phone` | Prints a one-time link that pairs your phone for answers, GO and reject ([Answers from the phone](#answers-from-the-phone)). |
| `factory console tailscale clear` | Removes `tailscale.json` and prints `tailscale serve --https=443 off`. |

`set`, `rotate` and `command` print the path secret as part of the serve
command. Run them in your own terminal, not through an AI agent or another
tool that records its output: an agent's transcript would keep the secret.
If that has happened, run `factory console tailscale rotate` yourself and the
new serve command.

The console never runs `tailscale serve` or `tailscale funnel` itself; it only
reads `tailscale serve status --json`, `tailscale status --json --peers=false`
and `sc.exe queryex Tailscale`. `CLAUDE_FACTORY_TAILSCALE` names another
`tailscale.exe`.

## How a request is checked

`tailscale serve` adds `Tailscale-User-Login`, `Tailscale-User-Name` and
`Tailscale-User-Profile-Pic` for the person who made the request and removes
those headers from incoming requests; Funnel traffic carries none of them
(Tailscale documentation, kb/1312, "Identity headers"). Any program on the
laptop can send the same headers to `127.0.0.1`, so the header alone proves
nothing. `console/server/tailscale.js` accepts a proxied request only when:

1. the path starts with the secret from `tailscale.json`, which the serve
   command put in front of every path; it is removed before routing;
2. there is no `Tailscale-Funnel-Request` header, and the last Tailscale state
   (at most three minutes old) is known, serves the console's port, has no
   Funnel and no raw TCP forward to it, and names this laptop as the
   configured host. An unknown state refuses;
3. `Tailscale-User-Login` equals the owner exactly after trimming spaces
   (case-sensitive), `Host` is the configured ts.net name, and `Origin` and
   `Sec-Fetch-Site`, when present, name it;
4. `X-Forwarded-For` is one address that is not loopback and not one of the
   laptop's own tailnet addresses;
5. the TCP connection belongs to the Tailscale service process (`tailscaled`,
   running as LocalSystem): `netstat -ano -p TCP` must list exactly one PID
   for the connection, and `sc.exe queryex Tailscale`, run in the same lookup,
   must name the same PID. Both are read after the connection was accepted,
   so the PID of a Tailscale service that has since restarted proves nothing.
   The lookup runs once per new connection, only after the checks above
   passed, and one at a time for the whole console; later requests on the same
   connection reuse a success. A refusal closes the connection. If the owner
   or the service PID cannot be determined, the request is refused.

Direct requests from the laptop to `http://127.0.0.1:<port>/` work exactly as
without phone access. A proxied request has the same rights as a local one and
never more: it reads what the laptop reads, writes only from a paired phone
(below), and only a local request can stop the console or ask for a pairing
code.

## Answers from the phone

Answers, GO and reject from the phone need the phone's own pairing, as on the
laptop. Until then the phone shows the inbox read-only.

1. On the laptop, in your own PowerShell terminal (not in a Claude Code,
   worker or orchestrator shell, which is refused), run:

   ```powershell
   factory console pair --phone
   ```

   It prints `https://<machine>.<tailnet>.ts.net/#/pair?code=<code>`: no path
   secret, since `tailscale serve` adds it. The link works once, within 10
   minutes, and only on your phone through `tailscale serve`; the laptop's
   browser cannot spend it, nor can the phone spend a laptop link.
2. Open the link on the phone with Tailscale on. The page pairs and opens the
   inbox. The cookie is `HttpOnly; SameSite=Strict; Secure`, and the phone's
   browser keeps the write token in its `localStorage` for the ts.net address
   until you clear that site's data on the phone or the console refuses it.
   To clear it: in iOS Safari, Settings, Apps, Safari, Advanced, Website Data,
   then swipe left on the ts.net address and delete it (on older iOS,
   Settings, Safari, Advanced, Website Data); in Android Chrome, open the
   console page, tap the icon left of the address, then Cookies and site data
   (or Site settings) and Delete data. Menu names vary by version.
3. A console restart unpairs the phone too; run step 1 again. A pairing also
   ends after 72 hours without a write or reload and after 14 days.
4. **A lost or stolen phone.** On the laptop run `factory console stop` and
   `factory console start`: the restart unpairs every browser, the lost phone's
   included. Then remove the phone from your tailnet in the Tailscale admin
   console (Machines, the phone, Remove), so it cannot reach the laptop at all.
   `factory console tailscale rotate` and the printed serve command, followed by
   another restart, also replace the path secret the phone knew.

The phone never starts a pairing: a request through `tailscale serve` that
asks for a code is refused even with the right token, and the console has no
other way to issue one. Every write from the phone needs the paired cookie,
its write token, the `https://<machine>.<tailnet>.ts.net` Origin and a JSON
body, on top of the checks above. The rules of the pairing itself are in
[CONSOLE.md](CONSOLE.md#writes-and-pairing).

## Limits

- **Other Windows accounts on the laptop.** Tailscale's local API gives every
  Windows user it lets connect read and write access, so another account can
  read the serve configuration and the secret. Check 5 stops it from sending a
  request as you, unless it is an administrator. Such an account may still be
  able to have the Tailscale service open the connection for it (the local
  API's `dial` function, used by `tailscale nc`), so check 5 then passes for
  its request. For reads it gains nothing, because every local account already
  reads the console through `127.0.0.1`. For writes the Tailscale proof is not
  what protects you: the phone's write token is. Such a request carries no
  paired cookie and no write token, which only your phone received, from a
  link that only your own terminal printed. It cannot answer, GO or reject only
  as long as it also cannot read `console.json`: the per-start token there asks
  the console for a pairing code. The console writes `console.json` readable by
  your account only and refuses to start when that cannot be applied or
  verified, so this depends on that permission and on the console home
  (`CLAUDE_FACTORY_CONSOLE_HOME`, or `console` in the runtime home) staying
  private to your account; an administrator can read it anyway. On a laptop
  with one Windows account none of this applies.
- **Tagged devices** get no identity headers from Tailscale, so the console
  refuses them.
- **Funnel turned on between two reads** of the state is still refused:
  Funnel requests carry no login and do carry `Tailscale-Funnel-Request`.

## Troubleshooting

| Refusal or status | Meaning |
| --- | --- |
| `Phone access: off (restart the console ...)` | `tailscale.json` changed after the console started. |
| `refused (serve-state-unknown)`, `Funnel: unknown` | The console could not run or read `tailscale`, the service is stopped, or the state is older than three minutes. The code after it names the step: `tailscale-serve-status`, `tailscale-status`, `service-query`, `service-stopped`, `serve-config` or `self-status`; `console.log` has the full error. |
| `refused (configuration): tailscale-json` | The console could not read `tailscale.json` at start; `console.log` says why. |
| `refused (funnel)` | Funnel is on for the console: `tailscale funnel --https=443 off`. |
| `refused (not-served)` | The serve command has not been run, or was reset. |
| `refused (tailnet-host)` | The host in `tailscale.json` is not this laptop's ts.net name. |
| `(proxy-proof)` | A request with Tailscale headers but without the current secret: run the printed serve command again after `rotate`. |
| `(proxy-process)` | The connection was not opened by the running Tailscale service, or its owner could not be read. |
| `(tailscale-login)`, `(tailscale-login-missing)` | Another account, a tagged device, or a sign-in other than the owner. |
| The phone's inbox says `Read-only until this browser is paired` | Run `factory console pair --phone` in your own PowerShell on the laptop and open the link on the phone within 10 minutes ([Answers from the phone](#answers-from-the-phone)). |
| `The pairing link is used, expired, unknown or meant for another device` | Each link works once, and a `--phone` link only on the phone, a plain `pair` link only on the laptop. Run the right command again. |
