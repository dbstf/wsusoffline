# WSUS Offline Update – Community Edition

Downloads Microsoft updates once, then installs them on machines without
Windows Update access, locally or across a fleet over the network.

This fork adds Windows 11 26H2 (build 26300) support and a set of remote
deployment tools, including a browser-based fleet console.

All commands below are for `cmd.exe` on Windows. The PowerShell tools need
Windows PowerShell 5.1, which every supported Windows version includes.

### Paths in this document

| Placeholder | Means |
|---|---|
| `<repo>` | Where you cloned this repository. |
| `<release>` | The release tree built from it (see below), e.g. `<repo>\..\wsusofflineCEnew`. |

Paths without a placeholder, such as `cmd\RemoteWebConsole.cmd`, are relative
to the folder the section says to work in.

## 1. Build a release

The repository is the source tree. You run things from a *release tree*: a
copy with the AutoIt front ends (`UpdateGenerator.exe`,
`client\UpdateInstaller.exe`) compiled. The AutoIt compiler ships in `bin\`,
so nothing extra is needed.

### Unzipped release (normal use)

```bat
cd /d <repo>
MakeReleaseUnzipped.cmd new
```

This builds a ready-to-use tree beside the repository, in its parent folder:
`<repo>\..\wsusofflineCE<VersionNumber>`, so `<repo>\..\wsusofflineCEnew`
here. With no version it goes to `<repo>\..\wsusoffline-release`. That tree
is `<release>` in the rest of this document.

Running it again replaces the old tree **and its downloads**. To keep what you
already downloaded, add `/keepdownloads`:

```bat
MakeReleaseUnzipped.cmd new /keepdownloads
```

`/keepdownloads` moves the payload under `client\`, the download state in
`static\sdd` and `log\` over into the new tree. Everything the release ships
itself is still replaced, so the scripts are always the new ones.

### Zipped release (for distribution)

Needs 7-Zip installed in its default location (`%ProgramFiles%\7-Zip\7z.exe`).

```bat
cd /d <repo>
MakeRelease.cmd 1.0
```

This writes `%TEMP%\wsusofflineCE1.0.zip` plus `%TEMP%\wsusofflineCE1.0_hashes.txt`
(MD5/SHA-1/SHA-256). Extract the zip anywhere; the extracted `wsusoffline`
folder is then your `<release>`.

### Other build scripts

| Script | What it does |
|---|---|
| `PrepareReleaseTree.cmd <dir>` | Copies the tree into an existing `<dir>` (skipping `exclude\ExcludeList-ReleaseTree.txt`) and compiles the AutoIt scripts there. Both release scripts use it. |
| `CompileAutoItScripts.cmd` | Compiles `UpdateGenerator.au3` and `client\UpdateInstaller.au3` in the current directory. |
| `deploy-local.cmd <VersionNumber>` | Personal helper: runs `MakeRelease.cmd` and extracts the zip to a path set at the top of the script. Edit `DEST`/`EXTRACTTO` before using it. |

## 2. Download updates

Run this **from the release's `cmd` folder**. The scripts use `..\` paths, so
they only work from there.

```bat
cd /d <release>\cmd
DownloadUpdates.cmd w100-x64 glb /includedotnet /includewddefs /verify
```

- `w100-x64` covers Windows 10 and 11 x64, including 26H2. `o2k16` covers
  Office 2016.
- All options: `/excludestatics /excludewinglb /includedotnet /seconly
  /includewddefs /nocleanup /verify /skiptz /skipdownload /skipdynamic
  /proxy http://[user:pass@]server:port /wsus http://server /wsusonly
  /wsusbyproxy`.
- If you prefer a GUI, `<release>\UpdateGenerator.exe` does the same.

Downloads go to `<release>\client\`. The log is `<release>\log\download.log`.

### Copy or burn the payload (optional)

From `<release>\cmd`, where `<OutputPath>` is any folder or drive you choose:

```bat
CopyToTarget.cmd w100-x64 glb <OutputPath> /includedotnet /includewddefs
CreateISOImage.cmd w100-x64 enu /includedotnet /includewddefs
```

### Split onto several discs (optional)

To burn the whole release tree, downloads included, onto several DVDs or
Blu-rays, tick **Split release with updates into zip archives of max. … MB** in
`UpdateGenerator.exe`, or from `<release>\cmd`:

```bat
CreateSplitArchives.cmd <OutputPath> 24000
```

This writes `<release name>-part1of2.zip`, `-part2of2.zip`, … plus a
`-README.txt` into `<OutputPath>` (default in the GUI: `<release>\..\wsus-discs`).
Burn one zip per disc. Each one is a complete zip of its own; extract them all
into the same folder to get the release tree back.

- Sizes are in MB of 1,000,000 bytes. 24000 fits a 25 GB Blu-ray, 46000 a
  50 GB one, 4400 a DVD, 8000 a dual-layer DVD.
- Files are stored uncompressed (updates are compressed already), and no file
  is ever split, so a single file larger than the limit is an error.
- `iso\*.iso` and the output folder itself are left out. Previous parts of the
  same name in `<OutputPath>` are replaced.
- Archives over 4 GB need a UDF disc file system, which Blu-ray burning tools
  use anyway.
- With **Only prepare ISO / USB** ticked, the GUI splits what is already
  downloaded without downloading again.

## 3. Install updates

### On the machine itself

Copy or share `<release>\client` to the machine, then run
`client\UpdateInstaller.exe` (GUI) or, elevated, `client\cmd\DoUpdate.cmd`.

### On remote machines – web console

The web console is a page in your browser for managing a list of client
machines: check, scan, install, clean up and restart them, and follow each run
live.

#### What you need

On the machine running the console:

- A release tree with updates downloaded (sections 1 and 2). The console
  refuses to start without `<release>\client\cmd\DoUpdate.cmd`, and scans need
  `<release>\client\wsus\wsusscn2.cab`, which `DownloadUpdates.cmd` fetches.
- Administrator rights. The `.cmd` launcher asks for them itself.
- Windows PowerShell 5.1 and any web browser. Nothing else is installed.
- Port 8643 free on localhost (or pick another with `-Port`).
- Network access to the clients over SMB (port 445) and RPC.

On each client:

- The admin share (`C$`) reachable and remote scheduled tasks allowed. Both
  are the default on domain-joined machines. WinRM is **not** needed.
- An account that is an administrator on the client. Your own domain account
  is used unless you save a user and password for that client in the console.
- For workgroup (non-domain) clients, a local administrator saved in the
  console, and `LocalAccountTokenFilterPolicy` set to `1` on the client so
  that account gets admin rights over the network:

  ```bat
  reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System /v LocalAccountTokenFilterPolicy /t REG_DWORD /d 1 /f
  ```

- Free space on the client's `C:` for the payload, which is staged to
  `C:\temp\wsusoffline` by default (`-StagingRoot`) and removed afterwards.

If WMI is blocked by a client's firewall, the console enables the Windows
Management Instrumentation firewall rules on it itself and retries.

#### Starting it

Double-click `<release>\cmd\RemoteWebConsole.cmd`, or run:

```bat
<release>\cmd\RemoteWebConsole.cmd
```

1. Click **Yes** at the administrator prompt.
2. A console window opens and prints the console address, the payload size
   and the number of saved clients. Keep it open: it is the web server.
3. Your default browser opens **http://localhost:8643/**. If it does not, open
   that address yourself.

Press Ctrl+C in that window, or close it, to stop the console. Runs still in
progress keep going on the clients; the next run there reports
AlreadyRunning until they finish.

The page is only served on `localhost`, so open it on the machine running the
console. Every request carries a key generated at startup, so other web sites
in the same browser cannot use it.

#### Options

Pass them to the launcher, e.g. `RemoteWebConsole.cmd -Port 9000 -Throttle 4`:

| Option | Default | Meaning |
|---|---|---|
| `-Port` | `8643` | Port to serve the page on. |
| `-Throttle` | `8` | How many clients to work on at once. |
| `-StagingRoot` | `C:\temp` | Folder on each client to stage into. Local, absolute, no spaces. |
| `-TimeoutMinutes` | `180` | Per-client install timeout. Scans use a third of it, at least 10 minutes. |
| `-RestartDelaySeconds` | `60` | Warning given to signed-in users before Restart reboots a client. |
| `-NoBrowser` | | Do not open the browser. |

#### Where it keeps its data

The client list, the last 500 results and a copy of every collected log are
stored in your profile, in `%APPDATA%\WsusOfflineRemote\`, not in the release.
They carry over to every new build. Saved passwords are DPAPI-encrypted, so only
your Windows account on this machine can read them back. An elevated prompt
opened with a *different* administrator account has its own profile and
therefore its own, separate list.

On first start, `<release>\cmd\remote-targets.txt` is imported if it exists.
The format is in `<release>\cmd\remote-targets.sample.txt`.

#### Using it

Each client's **Next step** says what is going on or what to do next, with a
button that does it. It changes as things happen; earlier results are under
**Details** and in the activity list.

The toolbar does the same for several clients at once, in the order you normally
use it:

1. **Add client** by name or IP address. A user name without a domain
   (`admin`) is taken as a local account on that client; use `DOMAIN\user` or
   `user@domain` for a domain account.
2. **Check**: is it up, reachable, does it have the space, is a run already
   going on it. Changes nothing.
3. **Scan**: stages the payload and reports the updates the client needs, and
   which of those are missing from your download. Installs nothing.
4. **Install**: installs the updates, using the options in
   `<release>\client\UpdateInstaller.ini`.
5. **Clean up**: removes a payload left staged on the client.

No client is ever restarted unless you click **Restart**. **Refresh all**
re-checks every client, and clients that were rolled back since their last run
are flagged.

#### After a restart

Most installs need one or more restarts before they are finished. With
**Continue after restart** ticked (the default) when you click Install, the
console follows the client through them:

1. An Install that ends in RebootRequired or RecallRequired leaves the client
   on **Waiting for restart**. The console looks at it once a minute.
2. Restart it with the **Restart** button, or let its user do it. The console
   notices the new boot either way and gives the client a minute or two to settle.
3. It checks that the updates took, then runs the next Install by itself.
4. When nothing is left to install, it runs a Scan as the final check.

**Next step** says what to do about the result. The result itself, with each KB,
is under **Details**:

| Result | Meaning |
|---|---|
| Installed correctly | The feature upgrade reached its build and every update is accounted for. |
| Not fully confirmed | Nothing is known to be wrong, but Windows does not list some updates (common for superseded ones), another restart is pending, or the final scan did not finish. |
| Did not install | The build did not change, an update failed, or the client still needs an update that is in the download. |

- **Stop waiting** (or **Cancel**) calls it off.
- Waiting clients are saved. If you close the console, it picks them up when you
  next open it, and continues any that were restarted in the meantime.
- Noticing a restart needs WMI. A client whose WMI cannot be read stays on
  Waiting for restart; click Install again yourself after restarting it.
- It stops, and says so, after 6 installs that all ask for another restart, when
  the client refuses the logon twice, or when the client looks rolled back.

The command line and the desktop console do not do this; run them again after
the restart.

#### Troubleshooting

| Symptom | Fix |
|---|---|
| `Client tree not found` and the window closes | Run section 2 first, in the same release tree. |
| `Could not listen on http://localhost:8643/` | The console is already open, or something else uses the port. Use `-Port`. |
| Browser shows "can't connect" | The console window has closed. Start it again and read its error. |
| Client shows **NoAdminShare** | Save an administrator user and password for it; for a workgroup client also set `LocalAccountTokenFilterPolicy` (above). |
| Client shows **AuthFailed** | The saved user name or password is wrong. Edit the client and enter them again. |
| Your client list is empty after an update | You started it as a different administrator account; see *Where it keeps its data*. |

Hover over a client's status, or open its details, for the exact error and fix.

### On remote machines – command line

From `<release>\cmd`, in an elevated PowerShell:

```powershell
.\Invoke-RemoteUpdate.ps1 -ComputerName SRV01,10.0.0.42 -IncludeLocalHost
.\Invoke-RemoteUpdate.ps1 -TargetFile .\remote-targets.txt -ScanOnly
.\Invoke-RemoteUpdate.ps1 -TargetFile .\remote-targets.txt -Throttle 4 -WhatIf
```

The script stages `client\` to `C:\temp\wsusoffline` on each target, runs
`DoUpdate.cmd` (or `ScanOnly.cmd` with `-ScanOnly`) as SYSTEM, collects the
log to `<release>\log\remote\`, and cleans up. Clients need the same access as
for the web console. While it runs it serves a progress page on
`http://localhost:8642/`. Install options come from
`<release>\client\UpdateInstaller.ini`. Run it with no targets and it opens
the web console instead; `-NoWeb` turns that off.

Other switches: `-Credential`, `-TimeoutMinutes`, `-KeepPayload`,
`-PayloadFilter`, `-StagingRoot`, `-WebPort`.

### Other front ends

| Script (in `<release>\cmd`) | What it does |
|---|---|
| `Show-RemoteUpdateGui.ps1` | WPF desktop version of the fleet console. |
| `Show-RemoteProgress.ps1 [-Port 8642] [-NoBrowser]` | Serves the live progress page without starting a run, for watching runs started elsewhere. Needs no admin rights. |

## 4. Tests

The remote deployment tools have a test suite. It needs no admin rights,
network or target machine:

```bat
cd /d <repo>
powershell -NoProfile -File cmd\tests\Invoke-WouTests.ps1
```

Add `-SkipSlow` to skip the slowest suite. See
[cmd/tests/README.md](cmd/tests/README.md) for details.

## Notes for contributors

- The `.cmd` files must keep **CRLF** line endings. Editing them with a tool
  that writes LF (`sed -i`, for example) breaks `DownloadUpdates.cmd` without
  any error message.
- See `doc\` for the FAQ, history and license.
