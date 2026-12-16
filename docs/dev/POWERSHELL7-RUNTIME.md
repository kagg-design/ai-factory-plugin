# PowerShell 7 runtime

Factory requires PowerShell 7.6 or newer (`pwsh` / `pwsh.exe`). Windows PowerShell
is no longer a runtime or test dependency. Every entrypoint checks its minimum
version before running. Installations are validated on PowerShell 7.6.

The Bash launcher has no legacy-host fallback. Native CLI commands, worker and
orchestrator hooks, scheduler children, repair jobs, task installers and tests use
PowerShell 7. Internal native calls resolve the executable from the current
`PSHOME`; doctor reports the active runtime. Existing Windows PowerShell sessions
are not converted or killed; use a PowerShell 7 terminal for subsequent commands.

JSON dates are explicitly read as strings, preserving ISO precision and offsets.
Writers use explicit HTML escaping, retaining the established persisted hash
representation. Integration verification accepts the previously written PS7
default-escaping form as well, checks every original plan constraint, and returns
the saved identity so existing approvals remain bound to the same plan. State,
approval, ownership and pause records are not rewritten to implement the upgrade.

Reparse-point checks inspect hidden items with `Get-Item -Force`; hidden ancestry
does not bypass the reparse check and is not treated as a missing directory.

Before installation, snapshot private project configuration, task ledgers and
archives, session identities, ROCK memory/sources/events and repair metadata in
private maintenance storage. Quiesce new repair dispatch through native policy
configuration, allow an active bounded attempt to finish, and preserve its files.
Update only Factory-owned scheduled actions and preserve their enabled state.
Restart a native scheduler only through its scoped stop/start commands, retaining
Factory activity, pause state, worker sessions, task IDs and approvals.

Repairs superseded by this installed change are closed with
`factory incident supersede ID --file RECEIPT`. A receipt specifies the installed
commit, a reason and its tracked regression script. The native controller checks
the clean installed revision, runs the test, preserves prior errors/results and
records the supersession. It refuses a running or uncertain interrupted attempt.
No live queue JSON is hand-edited. Restore the reviewed repair policy afterwards.

Test executables are built from PowerShell 7 with the installed Windows .NET
Framework C# compiler. `Add-Type` is used only for libraries, not executable
output. No older PowerShell is launched to build or run fixtures.

Validation includes `tests/powershell7-runtime.tests.ps1`, the manifest contract,
all focused suites and the runtime harness. Tests use disposable runtime and skill
homes. Preview lifetime assertions check the recorded process identity and exit
state, rather than a PID that Windows can reuse. Historical task reports and validation notes retain their original host
names as evidence; they are not current invocation instructions.

References: [JSON date parsing](https://learn.microsoft.com/powershell/module/microsoft.powershell.utility/convertfrom-json#-datekind),
[Add-Type output types](https://learn.microsoft.com/powershell/module/microsoft.powershell.utility/add-type#-outputtype).
