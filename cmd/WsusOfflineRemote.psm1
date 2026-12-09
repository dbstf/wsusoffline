<#
.SYNOPSIS
    Shared transport and reporting code for the WSUS Offline Update remote
    deployment tools.

.DESCRIPTION
    Invoke-RemoteUpdate.ps1 (command line) and Show-RemoteUpdateGui.ps1 (WPF
    front end) both drive the same three things: an SMB copy of the client tree
    to C:\temp\wsusoffline on a target, a scheduled task running as SYSTEM
    there, and the collection of what came back. That code lives here so there
    is exactly one implementation of it.

    Invoke-HostRun does the whole per-target sequence and is written to be
    callable from inside Start-Job. A job shares nothing with the session that
    started it, so it must Import-Module this file first:

        Start-Job -ScriptBlock {
            param($ModulePath, $HostName, ...)
            Import-Module $ModulePath -Force
            Invoke-HostRun -TargetHost $HostName -Mode Install ...
        } -ArgumentList (Join-Path $PSScriptRoot 'WsusOfflineRemote.psm1'), ...

    Nothing here reboots, shuts down or logs on to a target. Invoke-HostRun
    never emits /autoreboot, /shutdown, /showlog or /monitoron, so the
    WOUTempAdmin autologon account that PrepareRecall.cmd would otherwise create
    is never created. A target that needs a restart is reported as
    RebootRequired or RecallRequired and left alone.

    Remove-WouStaging and Stop-WouRun are the two operations the GUI needs and
    the command line does not: removing a payload that -KeepPayload deliberately
    left behind, and ending a run the operator has cancelled. Stop-WouRun ends
    the scheduled task, not the machine - the promise above still holds.
#>
#Requires -Version 5.1

$ErrorActionPreference = 'Stop'

# Module-wide constants. Get-WouRemoteConfig hands these to callers that want to
# show them (the CLI banner, the GUI status bar) so the strings are not
# duplicated there.
$script:WouConfig = @{
    InstallTaskName = 'WOUOfflineUpdate'
    ScanTaskName    = 'WOUOfflineScan'
    WmiTaskName     = 'WOUOpenWmi'
    RestartTaskName = 'WOURestart'
    PayloadDir      = 'wsusoffline'
    WrapperName     = 'RunRemoteUpdate.cmd'
    ResultName      = 'result.txt'
    PollSeconds     = 15
    ScanDir         = 'scan'
}

function Get-WouRemoteConfig {
    <#
        A copy, so a caller cannot reach in and change the module's own values.
    #>
    return $script:WouConfig.Clone()
}

# ---------------------------------------------------------------- helpers --

function Get-Root {
    # This module lives in <root>\cmd, the same place the scripts do, so the
    # parent of $PSScriptRoot is the repository root either way.
    Split-Path -Parent $PSScriptRoot
}

function Get-ClientDir {
    <#
        Answers "where is the payload", for the two layouts that exist in
        practice:

            <root>\cmd\*.ps1  +  <root>\client\   a full WSUS Offline tree
            <media>\cmd\*.ps1 where <media> IS    what CopyToTarget.cmd
            the client tree                       produces

        The second matters because it is usually all that reaches an offline
        site: the media carries the client tree and nothing else, which is
        exactly where remote deployment is wanted and where assuming a
        repository beside it would fail. It is recognised by the client's own
        scripts sitting beside this module rather than under a client\ folder.

        When neither matches, the repository answer is returned unchanged so
        that the callers' "client tree not found at ..." message still names
        the path an operator would expect.
    #>
    param([string] $Root = (Get-Root))

    $nested = Join-Path $Root 'client'
    if (Test-Path -LiteralPath (Join-Path $nested 'cmd\DoUpdate.cmd')) { return $nested }
    if (Test-Path -LiteralPath (Join-Path $Root   'cmd\DoUpdate.cmd')) { return $Root }
    return $nested
}

function Read-IniFile {
    # Mirrors the reader in New-DownloadReport.ps1.
    param([string] $File)
    $ini = @{}
    if (-not (Test-Path -LiteralPath $File)) { return $ini }
    $section = ''
    foreach ($line in (Get-Content -LiteralPath $File)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith(';')) { continue }
        if ($t -match '^\[(.+)\]$') {
            $section = $Matches[1]
            continue
        }
        if ($t -match '^([^=]+)=(.*)$') {
            $ini["$section\$($Matches[1].Trim())"] = $Matches[2].Trim()
        }
    }
    return $ini
}

function Test-IniFlag {
    param([hashtable] $Ini, [string] $Section, [string] $Key, [string] $Default)
    $value = $Ini["$Section\$Key"]
    if ($null -eq $value -or $value -eq '') { $value = $Default }
    return ($value -eq 'Enabled')
}

function Get-UpdateFlags {
    <#
        Builds the DoUpdate.cmd command line from UpdateInstaller.ini using the
        same keys, defaults and order as UpdateInstaller.au3 does when the Start
        button is pressed.

        /autoreboot, /shutdown, /showlog and /monitoron are never emitted - see
        the .DESCRIPTION at the top of this module.

        -ScanOnly narrows the result to the four switches ScanOnly.cmd accepts.
        That is not cosmetic: ScanOnly.cmd rejects install switches with exit
        code 1 rather than ignoring them, so handing it the install flag list
        would fail the scan outright.
    #>
    [CmdletBinding()]
    param(
        [string] $IniPath,
        [string] $ClientDir,
        [switch] $ScanOnly
    )

    $ini = Read-IniFile $IniPath

    $map = @(
        @{ Section = 'Installation'; Key = 'upgradebuilds';    Default = 'Enabled'  }
        @{ Section = 'Installation'; Key = 'updatercerts';     Default = 'Enabled'  }
        @{ Section = 'Installation'; Key = 'instdotnet35';     Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'instdotnet4';      Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'instwmf';          Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'updatedotnet5';    Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'updatecpp';        Default = 'Enabled'  }
        @{ Section = 'Installation'; Key = 'skipieinst';       Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'skipdefs';         Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'skipdynamic';      Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'all';              Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'excludestatics';   Default = 'Disabled' }
        @{ Section = 'Installation'; Key = 'seconly';          Default = 'Disabled' }
        @{ Section = 'Control';      Key = 'verify';           Default = 'Enabled'  }
        @{ Section = 'Messaging';    Key = 'showdismprogress'; Default = 'Disabled' }
    )

    # The listing-relevant subset, matching ScanOnly.cmd's :EvalParams.
    # /ignoreblacklist is accepted there too but has no ini key, so it is only
    # ever passed explicitly.
    $scanKeys = @('all', 'excludestatics', 'seconly', 'verify')

    $flags = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $map) {
        if ($ScanOnly -and $entry.Key -notin $scanKeys) { continue }
        if (-not (Test-IniFlag $ini $entry.Section $entry.Key $entry.Default)) { continue }

        # hashdeep has nothing to check against without the md tree - the same
        # test HashFilesPresent() makes in UpdateInstaller.au3.
        if ($entry.Key -eq 'verify' -and -not (Test-Path -LiteralPath (Join-Path $ClientDir 'md'))) {
            Write-Warning "Dropping /verify: '$ClientDir\md' not found, so there are no hashes to verify against."
            continue
        }
        $flags.Add("/$($entry.Key)")
    }
    return ($flags -join ' ')
}

function Resolve-TargetList {
    [CmdletBinding()]
    param([string[]] $Names, [string] $File)

    $all = New-Object System.Collections.Generic.List[string]
    if ($Names) { foreach ($n in $Names) { if ($n.Trim()) { $all.Add($n.Trim()) } } }
    if ($File) {
        if (-not (Test-Path -LiteralPath $File)) { throw "Target file not found: $File" }
        foreach ($line in (Get-Content -LiteralPath $File)) {
            $t = $line.Trim()
            if ($t -eq '' -or $t.StartsWith('#')) { continue }
            $all.Add($t)
        }
    }

    # Drop anything naming this machine. The local box is handled by
    # -IncludeLocalHost, which runs in place instead of staging over the admin
    # share (you cannot robocopy a tree over itself).
    $self = New-Object System.Collections.Generic.List[string]
    foreach ($n in @($env:COMPUTERNAME, 'localhost', '127.0.0.1', '::1', '.')) { $self.Add($n) }
    try { $self.Add([System.Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName) } catch { }

    $out = New-Object System.Collections.Generic.List[string]
    foreach ($name in $all) {
        if ($self -contains $name) {
            Write-Warning "Skipping '$name': that is this machine. Use -IncludeLocalHost to patch it."
            continue
        }
        if ($out -notcontains $name) { $out.Add($name) }
    }
    return $out.ToArray()
}

function Format-Duration {
    param($Span)
    if ($null -eq $Span) { return '-' }
    # [int] rounds, so cast via Floor or 31m12s formats as 01:31:12.
    return ('{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds)
}

function Get-NewLogLines {
    <#
        DoUpdate.cmd appends to wsusofflineupdate.log rather than replacing it,
        so only the lines added past $SkipLines belong to this run.
    #>
    param([string] $LogPath, [int] $SkipLines)
    if (-not (Test-Path -LiteralPath $LogPath)) { return @() }
    return @(Get-Content -LiteralPath $LogPath | Select-Object -Skip $SkipLines)
}

function Measure-LogLines {
    param([string] $LogPath)
    if (-not (Test-Path -LiteralPath $LogPath)) { return 0 }
    return (Get-Content -LiteralPath $LogPath | Measure-Object -Line).Lines
}

function Get-StatusFromExitCode {
    <#
        Install mode follows the contract at the end of DoUpdate.cmd: 3011 means
        another pass is needed after a reboot, 3010 means a reboot is pending,
        anything non-zero is a failure.

        Scan mode follows ScanOnly.cmd's own codes, which are deliberately small
        and specific so a caller can say why rather than just "failed".
    #>
    param(
        $ExitCode,
        [ValidateSet('Install', 'Scan')]
        [string] $Mode = 'Install'
    )
    if ($null -eq $ExitCode) { return 'Timeout' }

    if ($Mode -eq 'Scan') {
        switch ([int]$ExitCode) {
            0       { return 'Scanned' }
            2       { return 'NotAdmin' }
            3       { return 'Unsupported' }
            4       { return 'NoCatalog' }
            default { return 'Failed' }
        }
    }

    switch ([int]$ExitCode) {
        0       { return 'Complete' }
        3010    { return 'RebootRequired' }
        3011    { return 'RecallRequired' }
        default { return 'Failed' }
    }
}

function Get-ExitCodeDetail {
    <#
        The human-readable half of Get-StatusFromExitCode, kept separate so the
        status vocabulary stays machine-readable.
    #>
    param(
        $ExitCode,
        [ValidateSet('Install', 'Scan')]
        [string] $Mode = 'Install'
    )
    if ($null -eq $ExitCode) { return $null }

    if ($Mode -eq 'Scan') {
        switch ([int]$ExitCode) {
            0       { return $null }
            1       { return 'ScanOnly.cmd reported an error; see the collected scan log.' }
            2       { return 'The task did not run with administrative privileges.' }
            3       { return 'Unsupported operating system, architecture or language.' }
            4       { return 'The payload has no wsus\wsusscn2.cab, so there was nothing to scan against.' }
            5       { return 'The target has no usable TEMP directory.' }
            default { return "ScanOnly.cmd exited $ExitCode." }
        }
    }

    # 3010 and 3011 are successes that are not finished, and they are the two
    # codes an operator has to act on, so they say what the action is rather
    # than leaving the status name to carry it alone.
    switch ([int]$ExitCode) {
        0       { return $null }
        3010    { return 'A restart is pending. Reboot the target, then run this again to install what is left.' }
        3011    { return 'Updates installed, more are pending. Reboot the target, then run this again.' }
        default { return "DoUpdate.cmd exited $ExitCode." }
    }
}

function Test-WouAdminShare {
    # Private. Answers "could we read this admin share, and if not, why".
    #
    # Test-Path returns $false for "the firewall dropped us", "that machine is
    # switched off" and "your password is wrong" alike - three failures with
    # three completely different fixes, which is the whole point of a preflight.
    # .NET keeps the underlying Win32 code in the exception's HResult, and for a
    # code in the 0x8007xxxx range the low word is that Win32 error. That is
    # locale-independent, unlike the message text, which matters for a project
    # that ships to German-language sites.
    param([string] $Path)

    $out = [pscustomobject]@{ Ok = $false; Win32 = 0; Message = '' }
    try {
        [void] [System.IO.Directory]::GetDirectories($Path)
        $out.Ok = $true
    } catch {
        # PowerShell wraps a .NET method call's exception in a
        # MethodInvocationException, so unwrap to the real one first.
        $ex = $_.Exception
        while ($null -ne $ex.InnerException) { $ex = $ex.InnerException }
        $out.Message = "$($ex.Message)".Trim()
        # 0xFFFF0000 and 0x80070000 as signed Int32, which is how .NET stores
        # HResult. Anything outside that facility gets -1 rather than a number
        # masked out of an unrelated bit pattern.
        $out.Win32 = if (($ex.HResult -band -65536) -eq -2147024896) {
            $ex.HResult -band 0xFFFF
        } else {
            -1
        }
    }
    return $out
}

function Test-WouTarget {
    <#
    .SYNOPSIS
        Answers "is this machine online, connectable, and free to work on".

    .DESCRIPTION
        This is the preflight Invoke-HostRun performs, promoted to a first-class
        call because the GUI's reachability columns are exactly this answer. It
        is read-only: nothing is created, copied or started on the target.

        The admin share is tested before ICMP on purpose - plenty of hardened
        hosts drop ping while SMB still answers, so pinging first would write
        them off wrongly. ICMP is only consulted to tell "switched off" apart
        from "up, but the admin share is unavailable".

        OsBuild (build and revision, e.g. 26100.4061), LastBootUpTime and
        UpdateLogBytes (the size of %SystemRoot%\wsusofflineupdate.log) are
        what a front end compares against an earlier reading to notice a machine
        rolled back to a snapshot or restored since its last run.

        WMI/DCOM is often blocked where SMB works, so FreeGB, OsCaption, OsBuild
        and LastBootUpTime are advisory: they come back $null rather than failing
        the host. When the target's firewall is what blocks WMI, its WMI rules
        are enabled through a one-off SYSTEM task and the reading is retried;
        WmiOpened says that happened. If WMI still cannot be read, Note says
        why, and Fix holds the command or setting to change on the target, for
        a front end to show alongside it.

        A failed admin-share test reports the Win32 error behind it in
        AdminShareError, and Note names the fix that error implies - a refused
        logon, a firewall that is dropping TCP 445 and a machine that is switched
        off are three different problems and must not read alike.

        Busy means "no running WSUS Offline task was found", not "the machine is
        idle" - the scheduled-task query can fail on a host that is otherwise
        perfectly connectable. Note carries the reason the host is not usable
        and nothing else, so a populated Note always means reachability or WMI.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,
        [string] $StagingRoot = 'C:\temp',
        $Credential
    )

    $qualifier = Split-Path -Path $StagingRoot -Qualifier
    $share     = $qualifier.TrimEnd(':') + '$'

    $info = [pscustomobject]@{
        ComputerName   = $ComputerName
        Reachable      = $false
        AdminShare     = $false
        AdminShareError = 0
        FreeGB         = $null
        OsCaption      = $null
        OsVersion      = $null
        OsBuild        = $null
        LastBootUpTime = $null
        UpdateLogBytes = $null
        Busy           = $false
        BusyTask       = $null
        Note           = $null
        Fix            = $null
        WmiOpened      = $false
        CheckedAt      = Get-Date
    }

    if ($null -ne $Credential -and $Credential -isnot [System.Management.Automation.PSCredential]) {
        $Credential = New-Object System.Management.Automation.PSCredential(
            $Credential.UserName, $Credential.Password)
    }

    $mapped = $false
    try {
        if ($null -ne $Credential) {
            $net = Invoke-WouNetUse @('use', "\\$ComputerName\$share",
                                      "/user:$($Credential.UserName)",
                                      $Credential.GetNetworkCredential().Password)
            if ($net.Code -eq 0) { $mapped = $true }
        }

        $probe = Test-WouAdminShare "\\$ComputerName\$share"
        $info.AdminShare      = $probe.Ok
        $info.AdminShareError = $probe.Win32
        if ($info.AdminShare) {
            $info.Reachable = $true
        } else {
            try { $info.Reachable = Test-Connection -ComputerName $ComputerName -Count 2 -Quiet } catch { }

            # Name the fix, not just the symptom. Saying "check the admin share
            # and the firewall" to someone whose firewall is open and whose
            # password is wrong costs them the afternoon.
            $info.Note = switch ($probe.Win32) {
                # ACCESS_DENIED, INVALID_PASSWORD, LOGON_FAILURE,
                # ACCOUNT_RESTRICTION, ACCOUNT_DISABLED, LOGON_TYPE_NOT_GRANTED.
                { $_ -in 5, 86, 1326, 1327, 1331, 1385 } {
                    "\\$ComputerName\$share answered but refused the logon (error $_). Pass -Credential naming a local administrator of that machine. A workgroup target also needs LocalAccountTokenFilterPolicy=1, or its admin share hands back a filtered token."
                }
                # SESSION_CREDENTIAL_CONFLICT: Windows allows one identity per
                # server at a time, so an earlier connection wins over -Credential.
                { $_ -eq 1219 } {
                    "\\$ComputerName\$share is already connected as a different user (error 1219). Drop the existing session with: net use \\$ComputerName\$share /delete"
                }
                # BAD_NETPATH, NETNAME_DELETED, BAD_NET_NAME, NETWORK_UNREACHABLE.
                { $_ -in 53, 64, 67, 1231 } {
                    if ($info.Reachable) {
                        "Answers ping, but \\$ComputerName\$share did not answer (error $_). Allow File and Printer Sharing (TCP 445) through its firewall."
                    } else {
                        "No response from $ComputerName."
                    }
                }
                default {
                    if ($info.Reachable) {
                        "Answers ping, but \\$ComputerName\$share is not reachable (error $($probe.Win32)): $($probe.Message)"
                    } else {
                        "No response from $ComputerName."
                    }
                }
            }
            return $info
        }

        $wmi = Connect-WouCim -ComputerName $ComputerName -Credential $Credential
        $info.WmiOpened = $wmi.Opened
        $cim = $wmi.Session
        if ($null -eq $cim) {
            $advice = Get-WouWmiAdvice -ComputerName $ComputerName -Exception $wmi.Failure `
                                       -Opened $wmi.Opened -OpenError $wmi.OpenError
            $info.Note = $advice.Note
            $info.Fix  = $advice.Fix
        } else {
            try {
                $disk = Get-CimInstance -CimSession $cim -ClassName Win32_LogicalDisk `
                            -Filter "DeviceID='$qualifier'" -ErrorAction Stop
                if ($disk) { $info.FreeGB = [Math]::Round($disk.FreeSpace / 1GB, 1) }

                $os = Read-WouMachineState -CimSession $cim
                $info.OsCaption      = $os.OsCaption
                $info.OsVersion      = $os.OsVersion
                $info.OsBuild        = $os.OsBuild
                $info.LastBootUpTime = $os.LastBootUpTime
            } catch {
                $advice = Get-WouWmiAdvice -ComputerName $ComputerName -Exception $_.Exception
                $info.Note = $advice.Note
                $info.Fix  = $advice.Fix
            } finally {
                Remove-CimSession -CimSession $cim -ErrorAction SilentlyContinue
            }
        }

        # DoUpdate.cmd only ever appends to this log, so one that is shorter
        # than an install left it has been rolled back with the machine. Read
        # over the admin share already open, so it does not depend on WMI.
        try {
            $updateLog = Get-Item -LiteralPath "\\$ComputerName\ADMIN`$\wsusofflineupdate.log" -ErrorAction Stop
            $info.UpdateLogBytes = $updateLog.Length
        } catch { }

        # Two operators, or an earlier run, may still be working here. This sits
        # in its own try/catch because it must not be able to reach $info.Note:
        # a task query that fails says nothing about whether the host is
        # connectable, and reporting "Access is denied" against a machine whose
        # admin share we just read would send the operator hunting the wrong
        # problem. A query we cannot complete leaves Busy $false, which is what
        # the field claims - no running task was found - and the run itself will
        # report the real permission error from /Create, where it belongs.
        try {
            $credArgs = @()
            if ($null -ne $Credential) {
                $credArgs = @('/U', $Credential.UserName, '/P', $Credential.GetNetworkCredential().Password)
            }
            foreach ($task in @($script:WouConfig.InstallTaskName, $script:WouConfig.ScanTaskName)) {
                # An array passed as a single argument would reach schtasks as one
                # space-joined string, so it goes through the same splatting helper
                # the worker uses.
                $state = Invoke-WouSchTasks (@('/S', $ComputerName) + $credArgs +
                                             @('/Query', '/TN', $task, '/FO', 'CSV', '/NH'))
                if ($state.Code -eq 0 -and $state.Output -match 'Running') {
                    $info.Busy     = $true
                    $info.BusyTask = $task
                    break
                }
            }
        } catch { }
    } catch {
        $info.Note = $_.Exception.Message
    } finally {
        try { if ($mapped) { $null = Invoke-WouNetUse @('use', "\\$ComputerName\$share", '/delete', '/y') } } catch { }
    }

    return $info
}

function Get-ScanResult {
    <#
    .SYNOPSIS
        Parses a scan directory collected from a target into update objects.

    .DESCRIPTION
        Reads the four files ScanOnly.cmd leaves in the payload's scan\
        directory:

            MissingUpdateIds.txt  one "kbId,UpdateGUID" line per update the
                                  Windows Update Agent found applicable
            UpdatesToInstall.txt  the payload files that would be installed
            scan.log              progress, plus the two lines that matter here
            scanresult.txt        ScanOnly.cmd's exit code

        InPayload is taken from the log rather than guessed, because
        ListUpdatesToInstall.cmd already answers the question: it writes
        "Warning: Update kbNNNNNNN (id: {...}) not found" for a KB it could find
        no file for at all. Note the distinct "Warning: Update file <name> ..."
        line, which is only one candidate location missing and is NOT the same
        claim - a later language directory often satisfies it - so those lines
        are collected separately and never set InPayload to false.

        File is best effort. UpdatesToInstall.txt is a flat list of paths with no
        KB column, so a file is attributed to a KB when its name contains the KB
        number - which is how ListUpdateFile.cmd searched for it in the first
        place. Updates resolved through UpdateTable\*.csv are named after the
        file rather than the KB, so File can be $null for an update that really
        is present; InPayload is the reliable field, File is a convenience.

    .PARAMETER Path
        The collected scan directory.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $summary = [pscustomobject]@{
        Path         = $Path
        ExitCode     = $null
        ScannedAt    = $null
        Applicable   = 0
        NotInPayload = 0
        Excluded     = 0
        Updates      = @()
        PayloadFiles = @()
        Warnings     = @()
    }
    if (-not (Test-Path -LiteralPath $Path)) { return $summary }

    $resultFile = Join-Path $Path 'scanresult.txt'
    if (Test-Path -LiteralPath $resultFile) {
        $raw = (Get-Content -LiteralPath $resultFile -Raw).Trim()
        if ($raw -match '^-?\d+$') { $summary.ExitCode = [int]$raw }
        $summary.ScannedAt = (Get-Item -LiteralPath $resultFile).LastWriteTime
    }

    $payloadFiles = @()
    $updatesFile  = Join-Path $Path 'UpdatesToInstall.txt'
    if (Test-Path -LiteralPath $updatesFile) {
        $payloadFiles = @(Get-Content -LiteralPath $updatesFile |
                            ForEach-Object { $_.Trim() } |
                            Where-Object { $_ -ne '' })
    }
    $summary.PayloadFiles = $payloadFiles

    # -- what the log says ----------------------------------------------------
    $notFound     = @{}   # normalised kb -> $true, the authoritative misses
    $fileWarnings = New-Object System.Collections.Generic.List[string]
    $excluded     = @{}   # normalised kb -> reason
    $logFile      = Join-Path $Path 'scan.log'
    if (Test-Path -LiteralPath $logFile) {
        foreach ($line in (Get-Content -LiteralPath $logFile)) {
            if ($line -match '-\s+Warning:\s+Update\s+file\s+(?<name>.+?)\s+not found\s*$') {
                $fileWarnings.Add($Matches['name'])
                continue
            }
            if ($line -match '-\s+Warning:\s+Update\s+(?<name>\S+?)(?:\s+\(id:\s*(?<id>[^)]*)\))?\s+not found\s*$') {
                $notFound[($Matches['name'] -replace '^kb', '').ToLowerInvariant()] = $true
                continue
            }
            if ($line -match '-\s+Info:\s+Skipped update\s+(?<kb>\S+?)(?:\s+\((?<why>[^)]*)\))?\s+due to matching black list entry\s*$') {
                $key = ($Matches['kb'] -replace '^kb', '').ToLowerInvariant()
                $excluded[$key] = if ($Matches['why']) { $Matches['why'] } else { 'black list' }
            }
        }
    }
    $summary.Warnings = $fileWarnings.ToArray()

    # -- one object per applicable update -------------------------------------
    $updates = New-Object System.Collections.Generic.List[object]
    $idsFile = Join-Path $Path 'MissingUpdateIds.txt'
    if (Test-Path -LiteralPath $idsFile) {
        foreach ($line in (Get-Content -LiteralPath $idsFile)) {
            $t = $line.Trim()
            if ($t -eq '') { continue }
            $parts = $t.Split(',')
            $kbRaw = $parts[0].Trim()
            if ($kbRaw -eq '') { continue }
            $key   = ($kbRaw -replace '^kb', '').ToLowerInvariant()

            $isExcluded = $excluded.ContainsKey($key)
            $inPayload  = -not ($notFound.ContainsKey($key) -or $isExcluded)

            # Best effort, as described above.
            $file = $null
            if ($inPayload -and $key -match '^\d+$') {
                $file = @($payloadFiles | Where-Object { $_ -like "*$key*" }) -join '; '
                if ($file -eq '') { $file = $null }
            }

            $updates.Add([pscustomobject]@{
                KB        = if ($kbRaw -match '^\d') { "kb$kbRaw" } else { $kbRaw }
                UpdateId  = if ($parts.Count -gt 1) { $parts[1].Trim() } else { $null }
                InPayload = $inPayload
                File      = $file
                Excluded  = $isExcluded
                Reason    = if ($isExcluded) { $excluded[$key] } elseif (-not $inPayload) { 'not downloaded' } else { $null }
            })
        }
    }

    $summary.Updates      = $updates.ToArray()
    $summary.Applicable   = $updates.Count
    $summary.NotInPayload = @($updates | Where-Object { -not $_.InPayload -and -not $_.Excluded }).Count
    $summary.Excluded     = @($updates | Where-Object { $_.Excluded }).Count
    return $summary
}

# ------------------------------------------------------------ host worker --

function Invoke-WouSchTasks {
    # Private. Runs schtasks.exe and hands back its exit code and its text. It
    # never throws: every caller is a state check that has to be able to say
    # "no" without unwinding the run around it.
    #
    # schtasks writes its diagnostics to stderr, so 2>&1 is needed to report why
    # a call failed. Under PowerShell 5.1 that redirection wraps each stderr
    # line in an ErrorRecord, which this module's $ErrorActionPreference = Stop
    # turns into a terminating error. That is not an edge case: schtasks reports
    # "the task does not exist" on stderr with exit code 1, which is the
    # ordinary answer on a host that has never been run against, so the throw
    # fired on the happy path. The preference is therefore relaxed for the
    # length of the call, and the records are unwrapped back into plain text -
    # an ErrorRecord whose message is empty stringifies to its own type name,
    # which would otherwise leak "System.Management.Automation.RemoteException"
    # into an operator-facing Detail column.
    param([string[]] $Arguments)

    $ErrorActionPreference = 'Continue'
    $raw  = & schtasks.exe @Arguments 2>&1
    $code = $LASTEXITCODE

    $lines = foreach ($item in $raw) {
        $line = if ($item -is [System.Management.Automation.ErrorRecord]) {
            $item.Exception.Message
        } else {
            [string] $item
        }
        if ($line -and $line.Trim()) { $line.Trim() }
    }

    return [pscustomobject]@{
        Code   = $code
        Output = (@($lines) -join [Environment]::NewLine)
    }
}

function New-WouCimSession {
    # Private. Opens a CIM session for the advisory readings (free space, OS
    # caption, last boot). Returns $null rather than throwing: every caller
    # treats these as nice-to-have, and a host that will not answer WMI is
    # still perfectly deployable.
    #
    # This exists because Get-CimInstance has no -Credential parameter. Passing
    # one in a splat is a parameter-binding failure, so the readings were never
    # available on exactly the hosts that need credentials - the workgroup
    # targets. Credentials reach CIM only through New-CimSession.
    #
    # DCOM first, because that is what the tooling promises: the targets are
    # configured for SMB and remote RPC, and nothing else in this module needs
    # WinRM. Get-CimInstance -ComputerName would have used WS-Management, which
    # silently added a WinRM requirement the documentation explicitly disclaims.
    # WS-Management is still tried second, for a host hardened the other way
    # round - DCOM shut off, WinRM open.
    #
    # -Failure, when given, receives the DCOM attempt's exception. That is the
    # one worth explaining: the WS-Management fallback fails on nearly every
    # host simply because WinRM was never set up, which says nothing useful.
    param([string] $ComputerName, $Credential, [ref] $Failure)

    $first = $null
    foreach ($protocol in 'Dcom', 'Wsman') {
        try {
            $args = @{ ComputerName  = $ComputerName
                       SessionOption = (New-CimSessionOption -Protocol $protocol)
                       ErrorAction   = 'Stop' }
            if ($null -ne $Credential) { $args.Credential = $Credential }
            return New-CimSession @args
        } catch {
            if ($null -eq $first) { $first = $_.Exception }
            continue
        }
    }
    if ($null -ne $Failure) { $Failure.Value = $first }
    return $null
}

function Get-WouCimErrorCode {
    # Private. The Win32 HRESULT behind a CIM failure, as '0x800706BA', or ''.
    # The message is localized, so it is only ever shown, never matched. The
    # code is text because Windows PowerShell reads a literal such as
    # 0x800706BA as a negative Int32, which never equals the unsigned value.
    param($Exception)
    try {
        $raw = $Exception.ErrorData.CimInstanceProperties['error_Code'].Value
        if ($null -ne $raw) { return '0x{0:X8}' -f [uint32] $raw }
    } catch { }
    return ''
}

# The "Windows Management Instrumentation (WMI)" firewall rule group, by the
# resource name Windows uses for it in every language. The display name is
# translated, so netsh's group="..." only finds it on an English system.
$script:WouWmiFirewallGroup = '@FirewallAPI.dll,-34251'

function Enable-WouRemoteWmi {
    # Private. Enables the target's WMI firewall rules from here. Returns Ok
    # and, when it did not work, Detail saying why. Never throws.
    param([string] $ComputerName, $Credential)

    return Invoke-WouSystemCommand -ComputerName $ComputerName -Credential $Credential `
               -TaskName $script:WouConfig.WmiTaskName `
               -Command "Enable-NetFirewallRule -Group '$script:WouWmiFirewallGroup'"
}

function Invoke-WouSystemCommand {
    # Private. Runs one PowerShell command on the target as SYSTEM, through a
    # one-off scheduled task - the same schtasks channel the runs use, which
    # still works when the firewall keeps WMI and remote shutdown out. Waits up
    # to a minute for it to finish, deletes the task, and returns Ok and, when
    # it did not work, Detail saying why. Never throws.
    #
    # The command goes in as -EncodedCommand so /TR carries no quotes: Windows
    # PowerShell does not escape quotes inside an argument it hands to a native
    # program, and schtasks would split the command at the first one. Encoding
    # roughly triples its length against the 261-character /TR limit, so keep
    # commands to about 60 characters.
    param([string] $ComputerName, $Credential, [string] $TaskName, [string] $Command)

    $task = $TaskName
    $base = @('/S', $ComputerName)
    if ($null -ne $Credential) {
        $base += @('/U', $Credential.UserName, '/P', $Credential.GetNetworkCredential().Password)
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
    $run     = "powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded"
    if ($run.Length -gt 261) {
        return [pscustomobject]@{ Ok = $false; Detail = "the command is too long for a scheduled task ($($run.Length) characters)." }
    }

    $create = Invoke-WouSchTasks ($base + @('/Create', '/TN', $task, '/RU', 'SYSTEM', '/RL', 'HIGHEST',
                                            '/SC', 'ONCE', '/ST', '23:59', '/TR', $run, '/F'))
    if ($create.Code -ne 0) {
        return [pscustomobject]@{ Ok = $false; Detail = "creating the task failed: $($create.Output)" }
    }
    try {
        $start = Invoke-WouSchTasks ($base + @('/Run', '/TN', $task))
        if ($start.Code -ne 0) {
            return [pscustomobject]@{ Ok = $false; Detail = "starting the task failed: $($start.Output)" }
        }
        # Last Result, the seventh /V column, is read rather than Status: it is
        # a number in every language, 267011 until the task has run and 267009
        # while it is running.
        $last     = $null
        $deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            $query = Invoke-WouSchTasks ($base + @('/Query', '/TN', $task, '/V', '/FO', 'CSV', '/NH'))
            if ($query.Code -ne 0) { continue }
            $row = $query.Output -split '\r?\n' | ConvertFrom-Csv -Header (1..40) | Select-Object -First 1
            $value = if ($row) { "$($row.'7')" } else { '' }
            if ($value -match '^-?\d+$' -and [int64] $value -notin 267011, 267009) {
                $last = [int64] $value
                break
            }
        }
        if ($null -eq $last) {
            return [pscustomobject]@{ Ok = $false; Detail = 'the task did not finish within a minute.' }
        }
        if ($last -ne 0) {
            return [pscustomobject]@{ Ok = $false; Detail = "the command exited $last on the target." }
        }
        return [pscustomobject]@{ Ok = $true; Detail = $null }
    } finally {
        $null = Invoke-WouSchTasks ($base + @('/Delete', '/TN', $task, '/F'))
    }
}

function Connect-WouCim {
    # Private. New-WouCimSession, and when the target's firewall is what keeps
    # WMI out, enable its WMI rules and try once more. Only that failure is
    # acted on: opening the firewall cannot help a refused logon or a stopped
    # service, and is not a change to make on a guess.
    #
    # Returns Session ($null when there is none), Failure (the exception to
    # explain), Opened (the rules were enabled by this call) and OpenError
    # (why enabling them failed).
    param([string] $ComputerName, $Credential)

    $out = [pscustomobject]@{ Session = $null; Failure = $null; Opened = $false; OpenError = $null }
    $failure = $null
    $out.Session = New-WouCimSession -ComputerName $ComputerName -Credential $Credential -Failure ([ref] $failure)
    $out.Failure = $failure
    if ($null -ne $out.Session -or (Get-WouCimErrorCode $failure) -ne '0x800706BA') { return $out }

    $open = Enable-WouRemoteWmi -ComputerName $ComputerName -Credential $Credential
    if (-not $open.Ok) { $out.OpenError = $open.Detail; return $out }
    $out.Opened = $true

    $failure = $null
    $out.Session = New-WouCimSession -ComputerName $ComputerName -Credential $Credential -Failure ([ref] $failure)
    $out.Failure = $failure
    return $out
}

function Get-WouWmiAdvice {
    # Private. Turns a failed WMI reading into a Note (what happened) and a Fix
    # (what to change on the target), the way Test-WouTarget does for the admin
    # share. -Opened and -OpenError are Connect-WouCim's: what became of the
    # attempt to open the firewall from here.
    param([string] $ComputerName, $Exception, [bool] $Opened = $false, [string] $OpenError)

    $code = Get-WouCimErrorCode $Exception
    $why  = if ($Exception) { "$($Exception.Message)".Trim() } else { 'no answer' }

    $firewall = "On $ComputerName, in an elevated prompt, allow WMI through the firewall: " +
                "powershell -Command `"Enable-NetFirewallRule -Group '$script:WouWmiFirewallGroup'`""

    switch ($code) {
        # RPC_S_SERVER_UNAVAILABLE: nothing answered on TCP 135 or the dynamic
        # RPC port behind it - the firewall, since SMB to the same host worked.
        '0x800706BA' {
            if ($Opened) {
                return @{ Note = "Connected and enabled the WMI firewall rules, but WMI still did not answer ($why), so free space and OS could not be read."
                          Fix  = "Something other than those rules is blocking WMI on $ComputerName. A firewall managed by Group Policy ignores local rules: enable the Windows Management Instrumentation (WMI) inbound rules in the GPO. A third-party firewall needs TCP 135 and the dynamic RPC ports allowed." }
            }
            if ($OpenError) {
                return @{ Note = "Connected, but WMI did not answer ($why), and enabling its firewall rules from here failed: $OpenError"
                          Fix  = $firewall }
            }
            return @{ Note = "Connected, but WMI did not answer ($why), so free space and OS could not be read."
                      Fix  = $firewall }
        }
        # E_ACCESSDENIED: WMI answered and refused the account.
        '0x80070005' {
            return @{ Note = "Connected, but WMI refused the logon ($why), so free space and OS could not be read."
                      Fix  = "The admin share accepted this account but WMI did not. On ${ComputerName}: for a local account on a workgroup machine, run " +
                             'reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System /v LocalAccountTokenFilterPolicy /t REG_DWORD /d 1 /f' +
                             '; otherwise give the account Remote Enable on root\cimv2 (wmimgmt.msc > WMI Control > Properties > Security).' }
        }
        default {
            return @{ Note = "Connected, but WMI is unavailable ($why), so free space and OS could not be read."
                      Fix  = "$firewall Also check that the Windows Management Instrumentation service (winmgmt) is running there." }
        }
    }
}

function Read-WouMachineState {
    # Private. What a front end needs to tell that a machine has changed under
    # its last run - rolled back to a snapshot, restored, or had updates taken
    # off: the full build with its revision, which drops when a cumulative
    # update comes off, and the last boot, which goes backwards when a snapshot
    # is reverted. Win32_OperatingSystem has no revision, so UBR is read from
    # the registry through StdRegProv, over the same session. Throws if the OS
    # cannot be read; a missing revision only leaves OsBuild without one.
    param($CimSession)

    $os = Get-CimInstance -CimSession $CimSession -ClassName Win32_OperatingSystem -ErrorAction Stop
    $build = "$($os.BuildNumber)"
    try {
        $ubr = Invoke-CimMethod -CimSession $CimSession -Namespace root/default -ClassName StdRegProv `
                   -MethodName GetDWORDValue -ErrorAction Stop -Arguments @{
                       hDefKey     = [uint32] 2147483650   # HKEY_LOCAL_MACHINE
                       sSubKeyName = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion'
                       sValueName  = 'UBR' }
        if ($ubr.ReturnValue -eq 0) { $build += ".$($ubr.uValue)" }
    } catch { }

    # Raised by Windows on every start; see Compare-WouBoot for why the boot
    # time is not enough. Absent where prefetching was never enabled.
    $bootId = $null
    try {
        $id = Invoke-CimMethod -CimSession $CimSession -Namespace root/default -ClassName StdRegProv `
                  -MethodName GetDWORDValue -ErrorAction Stop -Arguments @{
                      hDefKey     = [uint32] 2147483650   # HKEY_LOCAL_MACHINE
                      sSubKeyName = 'SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters'
                      sValueName  = 'BootId' }
        if ($id.ReturnValue -eq 0) { $bootId = [int64] $id.uValue }
    } catch { }

    return [pscustomobject]@{
        OsCaption      = ($os.Caption -replace '^Microsoft\s+', '').Trim()
        OsVersion      = $os.Version
        OsBuild        = $build
        LastBootUpTime = $os.LastBootUpTime
        BootId         = $bootId
    }
}

function Read-WouResultFile {
    # Private. Returns the exit code the wrapper wrote, or $null when the file
    # is absent, unreadable, or not yet a complete number - a read that catches
    # the wrapper mid-write must not be mistaken for a finished run.
    param([string] $Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop).Trim()
    } catch {
        return $null
    }
    if ($raw -match '^-?\d+$') { return [int] $raw }
    return $null
}

function Invoke-WouNetUse {
    # Private. The same contract as Invoke-WouSchTasks, for net.exe: run it,
    # hand back the exit code and the text, never throw.
    #
    # net.exe reports "System error 67 has occurred." and its siblings on
    # stderr, so capturing them with 2>&1 walks into the same PowerShell 5.1
    # trap documented above. Here it was worse than a stray throw: in
    # Test-WouTarget the terminating error skipped the admin-share probe and
    # the error-to-remedy switch with it, so every unreachable host - which is
    # exactly when the operator needs the remedy - came back with
    # AdminShareError 0 and a bare net.exe string in Note. In Invoke-HostRun it
    # made the AuthFailed branch unreachable, because $LASTEXITCODE was never
    # consulted.
    param([string[]] $Arguments)

    $ErrorActionPreference = 'Continue'
    $raw  = & net.exe @Arguments 2>&1
    $code = $LASTEXITCODE

    $lines = foreach ($item in $raw) {
        $line = if ($item -is [System.Management.Automation.ErrorRecord]) {
            $item.Exception.Message
        } else {
            [string] $item
        }
        if ($line -and $line.Trim()) { $line.Trim() }
    }

    return [pscustomobject]@{
        Code   = $code
        Output = (@($lines) -join [Environment]::NewLine)
    }
}

# ------------------------------------------------------------ live status --

function Read-WouLiveLog {
    # Private. The part of a target's log this run has written, summarised for
    # the live status file. $null when it cannot be read, which is normal while
    # a feature upgrade has the target busy - the caller keeps the last reading.
    param([string] $Path, [int] $SkipLines)

    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop | Select-Object -Skip $SkipLines)
    } catch {
        return $null
    }
    # Certificates are logged as "Installed" too, so only count update packages.
    return [pscustomobject]@{
        Installed = @($lines | Where-Object { $_ -match '- Info: Installed .*\.(msu|cab|exe|msi)\s*$' }).Count
        Errors    = @($lines | Where-Object { $_ -match '-\s+Error:' }).Count
        Tail      = @($lines | Where-Object { $_ -and $_.Trim() } | Select-Object -Last 15)
    }
}

function Write-WouLiveStatus {
    <#
    .SYNOPSIS
        Records where a run on one host has got to, for Show-RemoteProgress.ps1.

    .DESCRIPTION
        One JSON file per host in <LogDir>\live, replaced on every call. Written
        to a temporary name and moved into place, so a reader never sees half a
        file. Best effort throughout: a progress display must never be the
        reason a run fails.
    #>
    param(
        [Parameter(Mandatory)] [string] $LogDir,
        [Parameter(Mandatory)] [string] $ComputerName,
        [string]   $Mode = 'Install',
        [Parameter(Mandatory)] [string] $Phase,
        [datetime] $Started = (Get-Date),
        [string]   $Status,
        [string]   $Detail,
        $ExitCode,
        $LogInfo
    )

    try {
        $dir = Join-Path $LogDir 'live'
        if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }

        $doc = [ordered]@{
            ComputerName = $ComputerName
            Mode         = $Mode
            Phase        = $Phase
            Status       = $Status
            Detail       = $Detail
            ExitCode     = $ExitCode
            Started      = $Started.ToString('o')
            Updated      = (Get-Date).ToString('o')
            Installed    = if ($LogInfo) { $LogInfo.Installed } else { $null }
            Errors       = if ($LogInfo) { $LogInfo.Errors } else { $null }
            # Plain strings: lines from Get-Content carry PSPath and friends, and
            # ConvertTo-Json in 5.1 serialises those as objects, not strings.
            Tail         = if ($LogInfo) { [string[]] @($LogInfo.Tail | ForEach-Object { [string] $_ }) } else { @() }
        }

        $file = Join-Path $dir (($ComputerName -replace '[^\w\.\-]', '_') + '.json')
        $tmp  = "$file.tmp"
        [System.IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 3),
                                       (New-Object System.Text.UTF8Encoding $false))
        Move-Item -LiteralPath $tmp -Destination $file -Force
    } catch {
        Write-Verbose "Live status for ${ComputerName} not written: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------- progress page --
#
# A page on http://localhost:<port>/ that renders the live status files. It is
# served from a runspace inside the calling process with System.Net.HttpListener,
# so it needs nothing beyond Windows PowerShell itself: no module, no web server
# and - because it binds to localhost only - no administrative rights or URL ACL.

$script:WouProgressPage = @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Remote Update Progress</title>
<style>
  :root {
    --bg: #f6f7f9; --card: #fff; --fg: #1d2330; --muted: #667085; --line: #e3e6ec;
    --ok: #1a7f37; --warn: #9a6700; --bad: #c62828; --run: #1f6feb; --idle: #8a919c;
    --log: #f0f2f5;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #12151b; --card: #1b1f27; --fg: #e6e9ef; --muted: #98a2b3; --line: #2b313c;
      --ok: #3fb950; --warn: #d29922; --bad: #f85149; --run: #58a6ff; --idle: #8b949e;
      --log: #11141a;
    }
  }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--fg);
         font: 14px/1.45 "Segoe UI", system-ui, sans-serif; }
  main { max-width: 1100px; margin: 0 auto; padding: 20px 16px 40px; }
  header { display: flex; flex-wrap: wrap; align-items: baseline; gap: 8px 20px; margin-bottom: 16px; }
  h1 { font-size: 20px; margin: 0; font-weight: 600; }
  .counts { color: var(--muted); }
  .counts b { color: var(--fg); font-weight: 600; }
  .spacer { flex: 1; }
  label { color: var(--muted); user-select: none; }
  .host { background: var(--card); border: 1px solid var(--line); border-radius: 8px;
          padding: 12px 14px; margin-bottom: 10px; border-left: 4px solid var(--idle); }
  .host.run  { border-left-color: var(--run); }
  .host.ok   { border-left-color: var(--ok); }
  .host.warn { border-left-color: var(--warn); }
  .host.bad  { border-left-color: var(--bad); }
  .top { display: flex; flex-wrap: wrap; align-items: center; gap: 6px 14px; }
  .name { font-weight: 600; font-size: 15px; }
  .badge { font-size: 12px; font-weight: 600; padding: 1px 8px; border-radius: 999px;
           color: #fff; background: var(--idle); }
  .run .badge { background: var(--run); }
  .ok .badge { background: var(--ok); }
  .warn .badge { background: var(--warn); }
  .bad .badge { background: var(--bad); }
  .meta { color: var(--muted); font-size: 13px; }
  .stale { color: var(--warn); font-weight: 600; }
  .bar { height: 3px; background: var(--line); border-radius: 2px; overflow: hidden; margin-top: 8px; }
  .bar i { display: block; height: 100%; width: 30%; background: var(--run);
           animation: slide 1.6s ease-in-out infinite; }
  @keyframes slide { from { transform: translateX(-100%); } to { transform: translateX(340%); } }
  @media (prefers-reduced-motion: reduce) { .bar i { animation: none; width: 100%; opacity: .5; } }
  .detail { margin-top: 6px; }
  .last { margin-top: 6px; font-family: Consolas, ui-monospace, monospace; font-size: 12.5px;
          white-space: nowrap; overflow: hidden; text-overflow: ellipsis; color: var(--muted); }
  details { margin-top: 6px; }
  summary { cursor: pointer; color: var(--muted); font-size: 13px; }
  pre { background: var(--log); border-radius: 6px; padding: 8px 10px; margin: 6px 0 0;
        font: 12px/1.5 Consolas, ui-monospace, monospace; overflow-x: auto; white-space: pre; }
  .empty, .err { color: var(--muted); padding: 30px 0; text-align: center; }
  .err { color: var(--bad); }
</style>
</head>
<body>
<main>
  <header>
    <h1>Remote update progress</h1>
    <span class="counts" id="counts"></span>
    <span class="spacer"></span>
    <label><input type="checkbox" id="hideDone"> Hide finished</label>
    <span class="meta" id="clock"></span>
  </header>
  <div id="list"></div>
</main>
<script>
const ACTIVE = ['Queued', 'Connecting', 'Copying', 'Running', 'Collecting'];
const OK   = ['Complete', 'Scanned', 'Cleaned'];
const WARN = ['RebootRequired', 'RecallRequired', 'CompletedWithErrors', 'ScannedWithErrors', 'AlreadyRunning', 'Busy'];
let openTails = new Set();
let hideDone = false;
try { hideDone = localStorage.getItem('wou-hide-done') === '1'; } catch (e) {}
document.getElementById('hideDone').checked = hideDone;
document.getElementById('hideDone').onchange = e => {
  hideDone = e.target.checked;
  try { localStorage.setItem('wou-hide-done', hideDone ? '1' : '0'); } catch (err) {}
  refresh();
};

const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
function dur(ms) {
  if (!(ms >= 0)) return '-';
  const s = Math.floor(ms / 1000), h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
  return (h ? h + 'h ' : '') + (h || m ? m + 'm ' : '') + (s % 60) + 's';
}
function cls(h) {
  if (ACTIVE.includes(h.Phase)) return 'run';
  if (OK.includes(h.Status)) return 'ok';
  if (WARN.includes(h.Status)) return 'warn';
  return 'bad';
}

function render(data) {
  const now = Date.parse(data.now);
  let hosts = data.hosts.slice().sort((a, b) =>
    (ACTIVE.includes(b.Phase) - ACTIVE.includes(a.Phase)) || (Date.parse(b.Updated) - Date.parse(a.Updated)));
  const active = hosts.filter(h => ACTIVE.includes(h.Phase)).length;
  document.getElementById('counts').innerHTML =
    `<b>${active}</b> active &middot; <b>${hosts.length - active}</b> finished`;
  if (hideDone) hosts = hosts.filter(h => ACTIVE.includes(h.Phase));

  const list = document.getElementById('list');
  if (!hosts.length) {
    list.innerHTML = '<div class="empty">' + (data.hosts.length ? 'Nothing running.' :
      'No runs recorded yet. Start Invoke-RemoteUpdate.ps1 and hosts appear here.') + '</div>';
    return;
  }

  list.innerHTML = hosts.map(h => {
    const c = cls(h), started = Date.parse(h.Started), updated = Date.parse(h.Updated);
    const running = ACTIVE.includes(h.Phase);
    const elapsed = running ? now - started : updated - started;
    // A run polls every 15 seconds; a minute and a half of silence while it
    // should be polling means the process that owned it has gone.
    const stale = h.Phase === 'Running' && now - updated > 90000;
    const label = running ? h.Phase : (h.Status || 'Done');
    const tail = h.Tail || [];
    const last = tail.length ? tail[tail.length - 1].replace(/^.*? - (Info|Warning|Error): /, '$1: ') : '';
    const bits = [h.Mode, (running ? 'elapsed ' : 'took ') + dur(elapsed)];
    if (h.Installed != null) bits.push(h.Installed + ' installed');
    if (h.Errors) bits.push(h.Errors + ' error' + (h.Errors > 1 ? 's' : ''));
    if (h.ExitCode != null) bits.push('exit ' + h.ExitCode);
    if (!running) bits.push('finished ' + dur(now - updated) + ' ago');
    const key = h.ComputerName;
    return `<div class="host ${c}">
      <div class="top">
        <span class="name">${esc(h.ComputerName)}</span>
        <span class="badge">${esc(label)}</span>
        <span class="meta">${esc(bits.join(' \u00b7 '))}</span>
        ${stale ? `<span class="stale">no update for ${dur(now - updated)}</span>` : ''}
      </div>
      ${running && !stale ? '<div class="bar"><i></i></div>' : ''}
      ${h.Detail ? `<div class="detail">${esc(h.Detail)}</div>` : ''}
      ${last ? `<div class="last" title="${esc(last)}">${esc(last)}</div>` : ''}
      ${tail.length ? `<details data-key="${esc(key)}" ${openTails.has(key) ? 'open' : ''}>
        <summary>Log (last ${tail.length} lines)</summary><pre>${esc(tail.join('\n'))}</pre></details>` : ''}
    </div>`;
  }).join('');

  list.querySelectorAll('details').forEach(d => d.addEventListener('toggle', () => {
    d.open ? openTails.add(d.dataset.key) : openTails.delete(d.dataset.key);
  }));
}

async function refresh() {
  try {
    const r = await fetch('api/status', { cache: 'no-store' });
    if (!r.ok) throw new Error(r.status);
    render(await r.json());
    document.getElementById('clock').textContent = 'updated ' + new Date().toLocaleTimeString();
  } catch (e) {
    document.getElementById('clock').innerHTML = '<span class="stale">not updating - the run that served this page has ended</span>';
  }
}
refresh();
setInterval(refresh, 5000);
</script>
</body>
</html>
'@


# The request loop runs in a runspace of its own, which has none of this
# module's functions, so it is self-contained and handed over as text.
$script:WouProgressLoop = {
    param([System.Net.HttpListener] $Listener, [string] $LiveDir, [string] $Page)

    function Send-Body($Context, [int] $Code, [string] $Type, [string] $Body) {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $resp  = $Context.Response
        $resp.StatusCode      = $Code
        $resp.ContentType     = $Type
        $resp.ContentLength64 = $bytes.Length
        $resp.Headers['Cache-Control'] = 'no-store'
        $resp.OutputStream.Write($bytes, 0, $bytes.Length)
        $resp.OutputStream.Close()
    }

    function Get-StatusJson {
        # The status files are already JSON, so they are spliced into the array
        # as they are rather than parsed and re-serialised. One that cannot be
        # read - caught mid-replace - is picked up on the next refresh.
        $docs = New-Object System.Collections.Generic.List[string]
        if (Test-Path -LiteralPath $LiveDir) {
            foreach ($f in Get-ChildItem -LiteralPath $LiveDir -Filter '*.json' -File) {
                try {
                    $text = [System.IO.File]::ReadAllText($f.FullName).Trim()
                    if ($text.StartsWith('{')) { $docs.Add($text) }
                } catch { }
            }
        }
        return '{"now":"' + (Get-Date).ToString('o') + '","hosts":[' + ($docs -join ',') + ']}'
    }

    while ($Listener.IsListening) {
        # Waiting in short slices rather than in GetContext() lets Stop() on the
        # listener end this loop promptly.
        $pending = $Listener.BeginGetContext($null, $null)
        while (-not $pending.AsyncWaitHandle.WaitOne(500)) {
            if (-not $Listener.IsListening) { return }
        }
        try {
            $ctx = $Listener.EndGetContext($pending)
        } catch {
            if ($Listener.IsListening) { continue } else { return }
        }

        try {
            if ($ctx.Request.HttpMethod -ne 'GET') {
                Send-Body $ctx 405 'text/plain' 'GET only'
            } else {
                switch ($ctx.Request.Url.AbsolutePath) {
                    '/'           { Send-Body $ctx 200 'text/html; charset=utf-8' $Page }
                    '/api/status' { Send-Body $ctx 200 'application/json; charset=utf-8' (Get-StatusJson) }
                    default       { Send-Body $ctx 404 'text/plain' 'Not found' }
                }
            }
        } catch {
            # A browser that went away mid-response is not worth stopping for.
        }
    }
}

function Start-WouProgressServer {
    <#
    .SYNOPSIS
        Serves the progress page in the background of the calling session.

    .DESCRIPTION
        Returns a handle for Stop-WouProgressServer, or $null when the port
        cannot be bound - most often because another run is already serving
        the page there, which is not a reason to stop this run.

    .PARAMETER LiveDir
        The directory Write-WouLiveStatus writes to, normally log\remote\live.

    .PARAMETER Open
        Also open the page in the default browser. Started through explorer.exe
        so that an elevated run does not start an elevated browser.
    #>
    param(
        [Parameter(Mandatory)] [string] $LiveDir,
        [ValidateRange(1024, 65535)]
        [int]    $Port = 8642,
        [switch] $Open
    )

    $url      = "http://localhost:$Port/"
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($url)
    try {
        $listener.Start()
    } catch {
        Write-Verbose "Progress page not started on ${url}: $($_.Exception.Message)"
        $listener.Close()
        return $null
    }

    $ps = [powershell]::Create()
    $null = $ps.AddScript($script:WouProgressLoop.ToString()).
                AddArgument($listener).AddArgument($LiveDir).AddArgument($script:WouProgressPage)
    $async = $ps.BeginInvoke()

    if ($Open) {
        try { Start-Process -FilePath 'explorer.exe' -ArgumentList $url } catch { }
    }

    return [pscustomobject]@{
        Url        = $url
        Listener   = $listener
        PowerShell = $ps
        Async      = $async
    }
}

function Stop-WouProgressServer {
    <#
        Ends what Start-WouProgressServer started. Safe to call with $null, and
        more than once.

        -LingerSeconds keeps serving that long first. The page polls every five
        seconds, so a server stopped the moment the last host finishes leaves
        the page showing that host as still running.
    #>
    param($Server, [int] $LingerSeconds = 0)

    if ($null -eq $Server -or $null -eq $Server.PowerShell) { return }
    if ($LingerSeconds -gt 0) { Start-Sleep -Seconds $LingerSeconds }
    try { $Server.Listener.Stop(); $Server.Listener.Close() } catch { }
    # The loop notices the stopped listener within half a second.
    try { $null = $Server.PowerShell.EndInvoke($Server.Async) } catch { }
    $Server.PowerShell.Dispose()
    $Server.PowerShell = $null
}

function Invoke-HostRun {
    <#
    .SYNOPSIS
        Stages the payload on one target, runs it as SYSTEM, collects the
        results and cleans up.

    .DESCRIPTION
        The whole per-target sequence, for one host, in one call. Designed to run
        inside Start-Job; see the module .DESCRIPTION for the Import-Module
        pattern a job needs.

        -Mode Install runs cmd\DoUpdate.cmd and collects the delta of
        %SystemRoot%\wsusofflineupdate.log. -Mode Scan runs cmd\ScanOnly.cmd and
        collects the payload's scan\ directory instead, which installs nothing.
        Everything else - authentication, preflight, staging, robocopy, the
        wrapper, the scheduled task, the timeout and the cleanup rules - is
        shared, so the two modes cannot drift apart.

        Both modes stage into the same <StagingRoot>\wsusoffline, so with
        -KeepPayload a scan followed by an install is one transfer: the install's
        robocopy /MIR finds the tree already there.

    .PARAMETER Mode
        Install (default) or Scan.

    .PARAMETER PayloadSource
        Local directory to mirror to the target - normally <root>\client.

    .PARAMETER KeepPayload
        Leave the staged payload behind. Faster repeat runs, at the cost of
        several gigabytes per target until Clean up is run.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $TargetHost,

        [ValidateSet('Install', 'Scan')]
        [string] $Mode = 'Install',

        [Parameter(Mandatory)]
        [string] $PayloadSource,

        [string] $StagingRoot = 'C:\temp',
        [string] $Flags = '',
        [int]    $TimeoutMinutes = 180,
        [int]    $PollSeconds = 15,
        [bool]   $KeepPayload = $false,
        [double] $PayloadBytes = 0,

        [Parameter(Mandatory)]
        [string] $LogDir,

        [Parameter(Mandatory)]
        [string] $Stamp,

        $Credential
    )

    $ErrorActionPreference = 'Stop'
    $started = Get-Date

    $cfg        = $script:WouConfig
    $isScan     = ($Mode -eq 'Scan')
    $taskName   = if ($isScan) { $cfg.ScanTaskName } else { $cfg.InstallTaskName }
    $targetCmd  = if ($isScan) { 'cmd\ScanOnly.cmd' } else { 'cmd\DoUpdate.cmd' }
    $safeName   = $TargetHost -replace '[^\w\.\-]', '_'

    $result = [pscustomobject]@{
        ComputerName = $TargetHost
        Mode         = $Mode
        Status       = 'Failed'
        ExitCode     = $null
        Errors       = $null
        Duration     = $null
        Log          = $null
        ScanPath     = $null
        Scan         = $null
        Detail       = $null
        WmiOpened    = $false
        OsBuild        = $null
        LastBootUpTime = $null
        BootId         = $null
        UpdateLogBytes = $null
    }

    # Start-Job serialisation can hand back a PSCredential as a plain object.
    if ($null -ne $Credential -and $Credential -isnot [System.Management.Automation.PSCredential]) {
        $Credential = New-Object System.Management.Automation.PSCredential(
            $Credential.UserName, $Credential.Password)
    }

    # Build the UNC equivalents of the target-local staging paths. Splitting off
    # the qualifier keeps a nested -StagingRoot such as D:\build\temp working.
    $qualifier   = Split-Path -Path $StagingRoot -Qualifier
    $relative    = $StagingRoot.Substring($qualifier.Length).TrimStart('\')
    $share       = $qualifier.TrimEnd(':') + '$'
    $uncRoot     = "\\$TargetHost\$share\$relative"
    $uncPayload  = Join-Path $uncRoot $cfg.PayloadDir
    $uncScanDir  = Join-Path $uncPayload $cfg.ScanDir
    # ADMIN$ maps to %SystemRoot%, so this finds the log even when Windows is
    # not on the same drive as the staging root.
    $uncUpdateLog = "\\$TargetHost\ADMIN`$\wsusofflineupdate.log"

    $localPayload = Join-Path $StagingRoot $cfg.PayloadDir
    $localWrapper = Join-Path $localPayload $cfg.WrapperName

    $credArgs = @()
    if ($null -ne $Credential) {
        $credArgs = @('/U', $Credential.UserName, '/P', $Credential.GetNetworkCredential().Password)
    }

    $mapped      = $false
    $createdRoot = $false
    $taskCreated = $false
    $preLines    = 0

    # Progress for Show-RemoteProgress.ps1. $lastLog survives a poll in which
    # the target's log could not be read, so the display does not blank out.
    $lastLog = $null
    $live = {
        param([string] $Phase, [string] $Note)
        Write-WouLiveStatus -LogDir $LogDir -ComputerName $TargetHost -Mode $Mode -Phase $Phase `
                            -Started $started -Detail $Note -LogInfo $lastLog
    }
    & $live 'Connecting'

    # do/while($false) so every exit path is a break: the result object must be
    # emitted after the finally has run, otherwise Start-Job serialises it before
    # Duration and any cleanup note are recorded and they are silently lost.
    do {
        try {
            # -- authenticate --------------------------------------------------
            if ($null -ne $Credential) {
                # Windows allows one identity per server at a time, so a session
                # this host already holds - Test-WouTarget's own, an implicit one
                # opened as the interactive user, or a run that ended badly -
                # makes the logon below fail with error 1219 rather than being
                # replaced. Preflight then scan is the workflow the GUI's buttons
                # encourage and the sequence that trips it, so drop whatever is
                # there first. A delete with nothing to delete is a non-zero exit
                # and nothing else, which is why the result is discarded.
                $null = Invoke-WouNetUse @('use', "\\$TargetHost\$share", '/delete', '/y')

                $net = Invoke-WouNetUse @('use', "\\$TargetHost\$share",
                                          "/user:$($Credential.UserName)",
                                          $Credential.GetNetworkCredential().Password)
                if ($net.Code -ne 0) {
                    $result.Status = 'AuthFailed'
                    $result.Detail = $net.Output
                    break
                }
                $mapped = $true
            }

            # -- preflight -----------------------------------------------------
            # SMB is tested before ICMP, because plenty of hardened hosts drop
            # ping while the admin share still answers.
            if (-not (Test-Path -LiteralPath "\\$TargetHost\$share")) {
                $reachable = $false
                try { $reachable = Test-Connection -ComputerName $TargetHost -Count 2 -Quiet } catch { }
                if ($reachable) {
                    $result.Status = 'NoAdminShare'
                    $result.Detail = "\\$TargetHost\$share is not reachable; check the admin share and the firewall."
                } else {
                    $result.Status = 'Unreachable'
                    $result.Detail = "No response from $TargetHost."
                }
                break
            }

            # Advisory only: WMI/DCOM is often blocked even where SMB works, and
            # a missing free-space reading is not a reason to skip a host.
            # Connect-WouCim enables the target's WMI firewall rules when they
            # are the reason, so the next Check can read the machine too.
            try {
                $wmi = Connect-WouCim -ComputerName $TargetHost -Credential $Credential
                $result.WmiOpened = $wmi.Opened
                $cim = $wmi.Session
                if ($null -eq $cim) { throw 'no CIM session' }
                try {
                    # What the machine was when this run started, for spotting a
                    # later rollback. Its own try: losing it must not lose the
                    # free-space check.
                    try {
                        $machine = Read-WouMachineState -CimSession $cim
                        $result.OsBuild        = $machine.OsBuild
                        $result.LastBootUpTime = $machine.LastBootUpTime
                        $result.BootId         = $machine.BootId
                    } catch { }
                    $disk = Get-CimInstance -CimSession $cim -ClassName Win32_LogicalDisk `
                                -Filter "DeviceID='$qualifier'" -ErrorAction Stop
                } finally {
                    Remove-CimSession -CimSession $cim -ErrorAction SilentlyContinue
                }
                if ($disk -and $disk.FreeSpace -gt 0 -and $disk.FreeSpace -lt ($PayloadBytes * 1.1)) {
                    $result.Status = 'InsufficientSpace'
                    $result.Detail = ('Needs about {0:N1} GB on {1}, only {2:N1} GB free.' -f
                                      ($PayloadBytes / 1GB), $qualifier, ($disk.FreeSpace / 1GB))
                    break
                }
            } catch {
                Write-Verbose "Free-space check skipped for ${TargetHost}: $($_.Exception.Message)"
            }

            # Guard against two operators, or an earlier run, still working here.
            # Both task names are checked: a scan must not start on top of an
            # install, nor the other way round, because they share the payload.
            foreach ($other in @($cfg.InstallTaskName, $cfg.ScanTaskName)) {
                $query = Invoke-WouSchTasks (@('/S', $TargetHost) + $credArgs +
                                             @('/Query', '/TN', $other, '/FO', 'CSV', '/NH'))
                if ($query.Code -eq 0 -and $query.Output -match 'Running') {
                    $result.Status = 'AlreadyRunning'
                    $result.Detail = "Scheduled task '$other' is already running on this host."
                    break
                }
            }
            if ($result.Status -eq 'AlreadyRunning') { break }

            # -- stage ---------------------------------------------------------
            # Remember whether the staging root was ours to create; that is the
            # only thing that entitles us to delete it again at the end.
            $createdRoot = -not (Test-Path -LiteralPath $uncRoot)
            $null = New-Item -ItemType Directory -Path $uncPayload -Force

            $preLines = 0
            if (-not $isScan -and (Test-Path -LiteralPath $uncUpdateLog)) {
                $preLines = (Get-Content -LiteralPath $uncUpdateLog | Measure-Object -Line).Lines
            }

            # -- copy ----------------------------------------------------------
            # /MIR also clears any result.txt, wrapper and scan\ directory left
            # by an earlier run, since none of them exist in the source tree.
            # That is what keeps a stale scan from being read as a fresh one.
            & $live 'Copying' ('Mirroring {0:N1} GB payload to {1}' -f ($PayloadBytes / 1GB), $uncPayload)
            $roboOut = & robocopy.exe $PayloadSource $uncPayload /MIR /XJ /R:2 /W:5 /MT:16 /NFL /NDL /NP /NJH 2>&1
            $roboCode = $LASTEXITCODE
            # robocopy packs its result into bits; 0-7 are success, 8 and up are not.
            if ($roboCode -ge 8) {
                $result.Status = 'CopyFailed'
                $result.Detail = "robocopy exited $roboCode. " + (($roboOut | Select-Object -Last 6) -join ' ')
                break
            }

            # -- wrapper -------------------------------------------------------
            # Written after the copy so /MIR cannot delete it. It exists because
            # schtasks /TR is limited to about 261 characters (the flag list can
            # be longer), and because polling for a file the wrapper writes is
            # far more reliable than polling the task's LastTaskResult.
            # Built as an array so Set-Content joins the lines with CRLF; cmd.exe
            # is not reliable on LF-only batch files.
            #
            # The target script is called by full path on purpose: a scheduled
            # task starts in system32, and a host with
            # NoDefaultCurrentDirectoryInExePath set will not resolve a bare
            # "DoUpdate.cmd" even from the right directory. No cd is needed -
            # both DoUpdate.cmd and ScanOnly.cmd do cd /D "%~dp0" themselves.
            $wrapper = @(
                '@echo off'
                'rem *** Generated by cmd\WsusOfflineRemote.psm1 - do not edit. ***'
                'setlocal'
                "call `"%~dp0$targetCmd`" $Flags"
                'set RC=%errorlevel%'
                "> `"%~dp0$($cfg.ResultName)`" echo %RC%"
                'endlocal'
            )
            Set-Content -LiteralPath (Join-Path $uncPayload $cfg.WrapperName) -Value $wrapper -Encoding Ascii
            Remove-Item -LiteralPath (Join-Path $uncPayload $cfg.ResultName) -Force -ErrorAction SilentlyContinue

            # -- run -----------------------------------------------------------
            $create = Invoke-WouSchTasks (@('/S', $TargetHost) + $credArgs +
                                          @('/Create', '/TN', $taskName, '/RU', 'SYSTEM', '/RL', 'HIGHEST',
                                            '/SC', 'ONCE', '/ST', '23:59', '/TR', $localWrapper, '/F'))
            if ($create.Code -ne 0) {
                $result.Status = 'TaskCreateFailed'
                $result.Detail = $create.Output
                break
            }
            $taskCreated = $true

            $run = Invoke-WouSchTasks (@('/S', $TargetHost) + $credArgs + @('/Run', '/TN', $taskName))
            if ($run.Code -ne 0) {
                $result.Status = 'TaskRunFailed'
                $result.Detail = $run.Output
                break
            }

            # -- wait ----------------------------------------------------------
            $resultFile = Join-Path $uncPayload $cfg.ResultName
            $deadline   = (Get-Date).AddMinutes($TimeoutMinutes)
            $exitCode   = $null
            # A task reports Ready both before it has spun up and after it has
            # gone. Requiring three consecutive Ready readings avoids mistaking
            # the former for the latter.
            $readyStrikes = 0
            # A query we could not complete says nothing about the task, so it
            # must not count as "the task has gone". The target is busiest
            # exactly while a feature upgrade is under way, which is when the
            # RPC query is most likely to fail - counting those as strikes
            # abandoned runs that were still going. Tracked separately so a
            # target whose task interface has genuinely died still gives up
            # rather than waiting out the whole timeout.
            $queryFails = 0
            $liveLog    = if ($isScan) { Join-Path $uncScanDir 'scan.log' } else { $uncUpdateLog }
            $liveSkip   = if ($isScan) { 0 } else { $preLines }
            & $live 'Running'

            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds $PollSeconds

                $exitCode = Read-WouResultFile $resultFile
                if ($null -ne $exitCode) { break }

                $info = Read-WouLiveLog -Path $liveLog -SkipLines $liveSkip
                if ($null -ne $info) { $lastLog = $info }
                & $live 'Running'

                $state = Invoke-WouSchTasks (@('/S', $TargetHost) + $credArgs +
                                             @('/Query', '/TN', $taskName, '/FO', 'CSV', '/NH'))
                if ($state.Code -ne 0) {
                    $queryFails++
                    if ($queryFails -ge 20) { break }
                    continue
                }
                $queryFails = 0
                if ($state.Output -notmatch 'Running') {
                    $readyStrikes++
                    if ($readyStrikes -ge 3) { break }
                } else {
                    $readyStrikes = 0
                }
            }

            # The wrapper writes the result file immediately before it exits, so
            # the task can read as finished a moment before the file is visible
            # here - and an SMB client caches directory metadata for a few
            # seconds on top of that. A single look lost a completed 24-minute
            # install to a one-second race, so look again for half a minute
            # before concluding there is no result.
            if ($null -eq $exitCode) {
                foreach ($attempt in 1..6) {
                    Start-Sleep -Seconds 5
                    $exitCode = Read-WouResultFile $resultFile
                    if ($null -ne $exitCode) { break }
                }
            }

            $result.ExitCode = $exitCode
            if ($null -eq $exitCode) {
                $result.Status = if ((Get-Date) -ge $deadline) { 'Timeout' } else { 'NoResult' }
                $result.Detail = if ($result.Status -eq 'Timeout') {
                    "Gave up after $TimeoutMinutes minutes."
                } else {
                    'The task stopped without writing a result; see the collected log.'
                }
            } else {
                $result.Status = Get-StatusFromExitCode -ExitCode $exitCode -Mode $Mode
                $result.Detail = Get-ExitCodeDetail    -ExitCode $exitCode -Mode $Mode
            }

            # -- collect -------------------------------------------------------
            & $live 'Collecting'
            $info = Read-WouLiveLog -Path $liveLog -SkipLines $liveSkip
            if ($null -ne $info) { $lastLog = $info }
            if ($isScan) {
                # The whole scan\ directory comes back, not a delta: ScanOnly.cmd
                # writes a fresh scan.log each run and /MIR removed the previous
                # one, so everything present belongs to this run.
                if (Test-Path -LiteralPath $uncScanDir) {
                    $dest = Join-Path $LogDir "$safeName-$Stamp-scan"
                    $null = New-Item -ItemType Directory -Path $dest -Force
                    Copy-Item -LiteralPath $uncScanDir -Destination $dest -Recurse -Force `
                              -Container:$false -ErrorAction SilentlyContinue
                    foreach ($f in @('MissingUpdateIds.txt', 'UpdatesToInstall.txt', 'scan.log', 'scanresult.txt')) {
                        $src = Join-Path $uncScanDir $f
                        if (Test-Path -LiteralPath $src) {
                            Copy-Item -LiteralPath $src -Destination (Join-Path $dest $f) -Force
                        }
                    }
                    $result.ScanPath = $dest
                    $result.Log      = Join-Path $dest 'scan.log'
                    $scan            = Get-ScanResult -Path $dest
                    $result.Scan     = $scan

                    # Warning: lines are normal in a scan - they are how a
                    # missing download is reported - so only Error: lines count.
                    $errors = @(Get-Content -LiteralPath $result.Log -ErrorAction SilentlyContinue |
                                    Where-Object { $_ -match '-\s+Error:' })
                    $result.Errors = $errors.Count
                    if ($result.Status -eq 'Scanned' -and $errors.Count -gt 0) {
                        $result.Status = 'ScannedWithErrors'
                        $result.Detail = ($errors | Select-Object -First 1) -replace '^\s+', ''
                    }
                } elseif ($result.Status -eq 'Scanned') {
                    $result.Status = 'NoResult'
                    $result.Detail = 'ScanOnly.cmd reported success but left no scan directory behind.'
                }
            } elseif (Test-Path -LiteralPath $uncUpdateLog) {
                $dest  = Join-Path $LogDir "$safeName-$Stamp.log"
                $lines = @(Get-Content -LiteralPath $uncUpdateLog | Select-Object -Skip $preLines)
                Set-Content -LiteralPath $dest -Value $lines
                $result.Log = $dest
                # Test-WouTarget's UpdateLogBytes shrinking below this later
                # means the machine was rolled back past this install.
                $result.UpdateLogBytes = (Get-Item -LiteralPath $uncUpdateLog).Length

                # DoUpdate.cmd sets ERROR_OCCURRED on failure but never reads it,
                # so it exits 0 even when an install failed. The log is the only
                # place the failure actually shows up.
                $errors = @($lines | Where-Object { $_ -match '-\s+Error:' })
                $result.Errors = $errors.Count
                if ($result.Status -eq 'Complete' -and $errors.Count -gt 0) {
                    $result.Status = 'CompletedWithErrors'
                    $result.Detail = ($errors | Select-Object -First 1) -replace '^\s+', ''
                }
            }

            break
        } catch {
            $result.Status = 'Failed'
            $result.Detail = $_.Exception.Message
        } finally {
            # Cleanup runs even when the run failed - leaving a multi-gigabyte
            # payload and a scheduled task behind on a fleet is worse than the
            # original error.
            try {
                if ($taskCreated) {
                    $null = Invoke-WouSchTasks (@('/S', $TargetHost) + $credArgs +
                                                @('/Delete', '/TN', $taskName, '/F'))
                }
            } catch { }

            try {
                if (-not $KeepPayload -and (Test-Path -LiteralPath $uncPayload)) {
                    Remove-Item -LiteralPath $uncPayload -Recurse -Force -ErrorAction Stop
                } elseif ($KeepPayload -and $isScan -and (Test-Path -LiteralPath $uncScanDir)) {
                    # The results are collected by now, and leaving them on the
                    # target would only invite a later run to read them as fresh.
                    Remove-Item -LiteralPath $uncScanDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                # Only remove the staging root if we made it and left it empty; a
                # pre-existing C:\temp with the operator's files stays untouched.
                if (-not $KeepPayload -and $createdRoot -and (Test-Path -LiteralPath $uncRoot)) {
                    if (-not (Get-ChildItem -LiteralPath $uncRoot -Force)) {
                        Remove-Item -LiteralPath $uncRoot -Force -ErrorAction Stop
                    }
                }
            } catch {
                $note = "Cleanup failed: $($_.Exception.Message)"
                $result.Detail = if ($result.Detail) { "$($result.Detail) $note" } else { $note }
            }

            try {
                if ($mapped) { $null = Invoke-WouNetUse @('use', "\\$TargetHost\$share", '/delete', '/y') }
            } catch { }
        }
    } while ($false)

    $result.Duration = (Get-Date) - $started
    Write-WouLiveStatus -LogDir $LogDir -ComputerName $TargetHost -Mode $Mode -Phase 'Done' `
                        -Started $started -Status $result.Status -Detail $result.Detail `
                        -ExitCode $result.ExitCode -LogInfo $lastLog
    $result
}

# ----------------------------------------------------------------- cleanup --

function Remove-WouStaging {
    <#
    .SYNOPSIS
        Removes a staged payload and any leftover scheduled task from one target.

    .DESCRIPTION
        The counterpart to -KeepPayload: what that leaves behind, this takes
        away. Several gigabytes per target is not something to forget about, so
        the GUI offers it as a button and this is the implementation behind it.

        The staging root itself is never removed here, only <root>\wsusoffline
        inside it. Invoke-HostRun may remove the root because it knows whether it
        created it; called on its own, this function does not, and deleting an
        operator's C:\temp on that guess would be worse than leaving an empty
        directory behind.

        Both task names are deleted if present, but a task that is still running
        is left alone and reported instead - ending an installation halfway
        through is how a machine reaches a state nobody can explain.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,

        [string] $StagingRoot = 'C:\temp',
        $Credential
    )

    $cfg    = $script:WouConfig
    $result = [pscustomobject]@{
        ComputerName = $ComputerName
        Status       = 'Failed'
        Removed      = $false
        TasksDeleted = 0
        Detail       = $null
    }

    if ($null -ne $Credential -and $Credential -isnot [System.Management.Automation.PSCredential]) {
        $Credential = New-Object System.Management.Automation.PSCredential(
            $Credential.UserName, $Credential.Password)
    }

    $qualifier  = Split-Path -Path $StagingRoot -Qualifier
    $relative   = $StagingRoot.Substring($qualifier.Length).TrimStart('\')
    $share      = $qualifier.TrimEnd(':') + '$'
    $uncShare   = "\\$ComputerName\$share"
    $uncPayload = Join-Path (Join-Path $uncShare $relative) $cfg.PayloadDir

    $credArgs = @()
    $plain    = $null
    if ($null -ne $Credential) {
        $plain    = $Credential.GetNetworkCredential().Password
        $credArgs = @('/U', $Credential.UserName, '/P', $plain)
    }

    $mapped = $false
    try {
        if ($null -ne $Credential) {
            $net = Invoke-WouNetUse @('use', $uncShare, "/user:$($Credential.UserName)", $plain)
            if ($net.Code -eq 0) { $mapped = $true }
        }

        if (-not (Test-Path -LiteralPath $uncShare)) {
            $result.Status = 'Unreachable'
            $result.Detail = "$uncShare is not reachable."
            return $result
        }

        foreach ($task in @($cfg.InstallTaskName, $cfg.ScanTaskName)) {
            $state = Invoke-WouSchTasks (@('/S', $ComputerName) + $credArgs +
                                         @('/Query', '/TN', $task, '/FO', 'CSV', '/NH'))
            if ($state.Code -ne 0) { continue }
            if ($state.Output -match 'Running') {
                $result.Status = 'Busy'
                $result.Detail = "$task is still running; nothing was removed."
                return $result
            }
            $del = Invoke-WouSchTasks (@('/S', $ComputerName) + $credArgs +
                                       @('/Delete', '/TN', $task, '/F'))
            if ($del.Code -eq 0) { $result.TasksDeleted++ }
        }

        if (Test-Path -LiteralPath $uncPayload) {
            Remove-Item -LiteralPath $uncPayload -Recurse -Force -ErrorAction Stop
            $result.Removed = $true
            $result.Status  = 'Cleaned'
            $result.Detail  = "Removed $StagingRoot\$($cfg.PayloadDir)."
        } else {
            $result.Status = 'Cleaned'
            $result.Detail = 'Nothing was staged.'
        }
    } catch {
        $result.Status = 'Failed'
        $result.Detail = $_.Exception.Message
    } finally {
        try { if ($mapped) { $null = Invoke-WouNetUse @('use', $uncShare, '/delete', '/y') } } catch { }
    }

    return $result
}

function Stop-WouRun {
    <#
    .SYNOPSIS
        Ends a run in progress on one target and deletes its task.

    .DESCRIPTION
        Cancelling on the operator's side only stops the polling; the task on the
        target carries on regardless. This is the other half: /End then /Delete,
        both best effort, because the point of cancelling is not to be blocked
        further by the thing being cancelled.

        DoUpdate.cmd cannot be interrupted safely once it has begun installing, so
        /End stops the wrapper and whatever it happens to be running at that
        moment. That is a deliberately blunt instrument, and a machine cancelled
        mid-install should be scanned again before it is trusted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,

        [ValidateSet('Install', 'Scan', 'Both')]
        [string] $Mode = 'Both',
        $Credential
    )

    $cfg = $script:WouConfig
    if ($null -ne $Credential -and $Credential -isnot [System.Management.Automation.PSCredential]) {
        $Credential = New-Object System.Management.Automation.PSCredential(
            $Credential.UserName, $Credential.Password)
    }
    $credArgs = @()
    if ($null -ne $Credential) {
        $credArgs = @('/U', $Credential.UserName, '/P', $Credential.GetNetworkCredential().Password)
    }

    $tasks = switch ($Mode) {
        'Install' { @($cfg.InstallTaskName) }
        'Scan'    { @($cfg.ScanTaskName) }
        default   { @($cfg.InstallTaskName, $cfg.ScanTaskName) }
    }

    $ended = 0
    foreach ($task in $tasks) {
        try {
            $null = Invoke-WouSchTasks (@('/S', $ComputerName) + $credArgs + @('/End', '/TN', $task))
            $del  = Invoke-WouSchTasks (@('/S', $ComputerName) + $credArgs + @('/Delete', '/TN', $task, '/F'))
            if ($del.Code -eq 0) { $ended++ }
        } catch { }
    }
    return [pscustomobject]@{ ComputerName = $ComputerName; TasksEnded = $ended }
}

function Restart-WouTarget {
    <#
    .SYNOPSIS
        Restarts one target, on the operator's say-so, so a RebootRequired or
        RecallRequired machine can carry on with its next Install.

    .DESCRIPTION
        Nothing else in this module restarts a machine; this is only ever called
        for a client the operator picked. shutdown.exe runs on the target as
        SYSTEM through a one-off scheduled task, so it needs nothing beyond what
        a run needs - remote shutdown and its firewall rule stay as they are.

        Anyone signed in to the target sees Windows' restart warning for
        -DelaySeconds first, and the restart is recorded in its event log as a
        planned one for a hotfix.

        A target with a WSUS Offline task running is left alone and reported as
        Busy: restarting under an installation is how machines are broken.

        Status is Restarting when the restart was scheduled, Busy, or Failed
        with Detail saying why.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,

        [ValidateRange(0, 600)]
        [int] $DelaySeconds = 60,
        $Credential
    )

    $cfg = $script:WouConfig
    if ($null -ne $Credential -and $Credential -isnot [System.Management.Automation.PSCredential]) {
        $Credential = New-Object System.Management.Automation.PSCredential(
            $Credential.UserName, $Credential.Password)
    }
    $credArgs = @()
    if ($null -ne $Credential) {
        $credArgs = @('/U', $Credential.UserName, '/P', $Credential.GetNetworkCredential().Password)
    }
    $result = [pscustomobject]@{ ComputerName = $ComputerName; Status = 'Failed'; Detail = $null }

    foreach ($task in @($cfg.InstallTaskName, $cfg.ScanTaskName)) {
        $state = Invoke-WouSchTasks (@('/S', $ComputerName) + $credArgs +
                                     @('/Query', '/TN', $task, '/FO', 'CSV', '/NH'))
        if ($state.Code -eq 0 -and $state.Output -match 'Running') {
            $result.Status = 'Busy'
            $result.Detail = "$task is running; the client was not restarted."
            return $result
        }
    }

    # p:2:17 is "Operating System: Hot fix (Planned)". The explicit exit hands
    # shutdown.exe's own code back, so 1190 - a shutdown already scheduled -
    # can be told apart from a refusal.
    $run = Invoke-WouSystemCommand -ComputerName $ComputerName -Credential $Credential `
               -TaskName $cfg.RestartTaskName `
               -Command "shutdown /r /t $DelaySeconds /d p:2:17 /c 'Finishing updates';exit `$LASTEXITCODE"
    if ($run.Ok) {
        $result.Status = 'Restarting'
        $result.Detail = "Restarting in $DelaySeconds seconds. Run Install again once it is back."
    } elseif ($run.Detail -match 'exited 1190 ') {
        $result.Status = 'Restarting'
        $result.Detail = 'A restart or shutdown was already scheduled on the client.'
    } else {
        $result.Detail = "Could not restart the client: $($run.Detail)"
    }
    return $result
}

# ------------------------------------------------------- after a restart --

function Get-WouBootState {
    <#
    .SYNOPSIS
        Reads when a target last booted and what is installed on it, to notice
        that it has been restarted and check what the restart finished.

    .DESCRIPTION
        Meant to be called every minute or so while a target waits for a
        restart, so unlike Test-WouTarget it is WMI only: it maps no share and
        changes nothing, not even the firewall, and so cannot get in the way of
        anything else using the target.

        Status is Ok, Denied (WMI refused the account - stop asking, or a
        lockout policy will disable it) or NoAnswer, which is what a target in
        the middle of restarting looks like.

        -HotFixes also returns the KB numbers Windows lists as installed.
        HotFixes stays $null when that list could not be read.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ComputerName,
        [switch] $HotFixes,
        $Credential
    )

    if ($null -ne $Credential -and $Credential -isnot [System.Management.Automation.PSCredential]) {
        $Credential = New-Object System.Management.Automation.PSCredential(
            $Credential.UserName, $Credential.Password)
    }
    $out = [pscustomobject]@{
        ComputerName   = $ComputerName
        Status         = 'NoAnswer'
        Detail         = $null
        LastBootUpTime = $null
        BootId         = $null
        OsBuild        = $null
        RebootPending  = $null
        HotFixes       = $null
    }

    $failure = $null
    $cim = New-WouCimSession -ComputerName $ComputerName -Credential $Credential -Failure ([ref] $failure)
    try {
        if ($null -eq $cim) { throw $failure }
        $os = Read-WouMachineState -CimSession $cim
        $out.LastBootUpTime = $os.LastBootUpTime
        $out.BootId         = $os.BootId
        $out.OsBuild        = $os.OsBuild

        # The key only exists while servicing is waiting for a restart.
        try {
            $key = Invoke-CimMethod -CimSession $cim -Namespace root/default -ClassName StdRegProv `
                       -MethodName EnumKey -ErrorAction Stop -Arguments @{
                           hDefKey     = [uint32] 2147483650   # HKEY_LOCAL_MACHINE
                           sSubKeyName = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending' }
            if ($key.ReturnValue -in 0, 2) { $out.RebootPending = ($key.ReturnValue -eq 0) }
        } catch { }

        if ($HotFixes) {
            try {
                $out.HotFixes = [string[]] @(Get-CimInstance -CimSession $cim -ClassName Win32_QuickFixEngineering -ErrorAction Stop |
                                    ForEach-Object { "$($_.HotFixID)".ToLowerInvariant() } | Where-Object { $_ -match '^kb\d+$' })
            } catch { }
        }
        $out.Status = 'Ok'
    } catch {
        $out.Detail = "$($_.Exception.Message)".Trim()
        if ((Get-WouCimErrorCode $_.Exception) -eq '0x80070005') { $out.Status = 'Denied' }
    } finally {
        if ($null -ne $cim) { Remove-CimSession -CimSession $cim -ErrorAction SilentlyContinue }
    }
    return $out
}

function Compare-WouBoot {
    <#
        Same, Rebooted, RolledBack or Unknown, from two readings with
        LastBootUpTime and BootId.

        The boot time alone is not proof: Windows shifts it along with the
        clock, so a virtual machine resumed from a pause, or a clock put right,
        looks like a later boot. BootId is a counter Windows raises on every
        start, so where both readings have one it has to have changed too.
        Without it the boot time must have moved by more than two minutes.
        An earlier boot is a snapshot put back, as in the console's own check.
    #>
    param($Before, $After)

    if (-not $Before -or -not $After -or -not $Before.LastBootUpTime -or -not $After.LastBootUpTime) { return 'Unknown' }
    $moved = ([datetime] $After.LastBootUpTime) - ([datetime] $Before.LastBootUpTime)
    if ($null -ne $Before.BootId -and $null -ne $After.BootId) {
        if ([int64] $After.BootId -eq [int64] $Before.BootId) { return 'Same' }
        if ([int64] $After.BootId -lt [int64] $Before.BootId) { return 'RolledBack' }
        if ($moved.TotalMinutes -lt -2) { return 'RolledBack' }
        return 'Rebooted'
    }
    if ($moved.TotalMinutes -gt 2)  { return 'Rebooted' }
    if ($moved.TotalMinutes -lt -2) { return 'RolledBack' }
    return 'Same'
}

function Get-WouInstallActions {
    <#
        What an install log says was put on the machine: the KB numbers it
        installed, those that failed, and the feature upgrade, if one ran.
        Anything without a KB number in its file name (Defender definitions,
        Edge, certificates) is left out, as Windows does not list it either.
    #>
    param([string[]] $Lines)

    $installed = New-Object System.Collections.Generic.List[string]
    $failed    = New-Object System.Collections.Generic.List[string]
    $upgrade   = $null
    foreach ($line in $Lines) {
        if ($line -match '- Info: Performing feature upgrade from build (\d+) to (\d+)') {
            $upgrade = [pscustomobject]@{ From = $Matches[1]; To = $Matches[2] }
        } elseif ($line -match '- Info: Installed .*?(kb\d{6,})[^\\]*\.(msu|cab|exe|msi|msp)\s*$') {
            $kb = $Matches[1].ToLowerInvariant()
            if (-not $installed.Contains($kb)) { $installed.Add($kb) }
        } elseif ($line -match '- (?:Warning|Error): Installation of .*?(kb\d{6,}).* failed') {
            $kb = $Matches[1].ToLowerInvariant()
            if (-not $failed.Contains($kb)) { $failed.Add($kb) }
        }
    }
    return [pscustomobject]@{
        Installed = $installed.ToArray()
        Failed    = $failed.ToArray()
        Upgrade   = $upgrade
    }
}

function Get-WouInstallVerdict {
    <#
    .SYNOPSIS
        Compares what the installs said they did with what the machine shows
        after its restart.

    .DESCRIPTION
        Status is one of

            Verified      the feature upgrade reached its build and every
                          update is accounted for
            NotConfirmed  nothing is known to be wrong, but Windows does not
                          list some updates or the build could not be read.
                          Superseded and servicing stack updates are often not
                          listed, so this is not a failure
            NotInstalled  the build did not change, an update failed, or a scan
                          still asks for an update the payload has

        -Scan is a Get-ScanResult taken after the last install. It is the
        Windows Update Agent's own answer, so with it an update Windows does
        not list, but that is not needed any more, counts as installed.
        ScanFailed says a final scan was wanted and did not work.

        Updates has one entry per KB: State is Installed, NotListed, Failed or
        StillNeeded.
    #>
    param(
        [string[]] $Installed = @(),
        [string[]] $Failed = @(),
        $Upgrade,
        [string] $BuildBefore,
        [string] $BuildAfter,
        $HotFixes,
        $RebootPending,
        $Scan,
        [switch] $ScanFailed
    )

    $needed = @()
    if ($Scan) {
        $needed = @($Scan.Updates | Where-Object { $_.InPayload -and -not $_.Excluded } |
                    ForEach-Object { "$($_.KB)".ToLowerInvariant() })
    }
    # A list that could not be read says nothing about what is on the machine.
    $listed = @($HotFixes | Where-Object { $_ })

    $updates = foreach ($kb in @(@($Installed) + @($Failed) + $needed | Where-Object { $_ } | Select-Object -Unique)) {
        $state = if ($needed -contains $kb)       { 'StillNeeded' }
                 elseif ($listed -contains $kb)   { 'Installed' }
                 elseif ($Scan -and $Installed -contains $kb) { 'Installed' }
                 elseif ($Failed -contains $kb -and $Installed -notcontains $kb) { 'Failed' }
                 else                             { 'NotListed' }
        [pscustomobject]@{ KB = $kb; State = $state }
    }
    $updates = @($updates)

    $good = @($updates | Where-Object { $_.State -eq 'Installed' })
    $bad  = @($updates | Where-Object { $_.State -in 'Failed', 'StillNeeded' })
    $open = @($updates | Where-Object { $_.State -eq 'NotListed' })

    $text = New-Object System.Collections.Generic.List[string]
    $wrong = $bad.Count -gt 0
    $unsure = $open.Count -gt 0 -or [bool] $ScanFailed

    if ($Upgrade) {
        $major = ("$BuildAfter" -split '\.')[0]
        if ($major -notmatch '^\d+$') {
            $unsure = $true
            $text.Add("Could not read the build to confirm the feature upgrade to $($Upgrade.To).")
        } elseif ([int] $major -ge [int] $Upgrade.To) {
            $text.Add("Feature upgrade to $($Upgrade.To) installed, now build $BuildAfter.")
        } else {
            $wrong = $true
            $text.Add("Feature upgrade to $($Upgrade.To) did not install, still build $BuildAfter.")
        }
    } elseif ($BuildBefore -and $BuildAfter) {
        $text.Add($(if ($BuildBefore -ne $BuildAfter) { "Build went from $BuildBefore to $BuildAfter." } else { "Build is still $BuildAfter." }))
    }
    if ($good) { $text.Add("$($good.Count) of $($updates.Count) update(s) confirmed.") }
    if ($bad)  { $text.Add("Not installed: $(($bad | ForEach-Object { $_.KB }) -join ', ').") }
    if ($open) { $text.Add("Not listed by Windows: $(($open | ForEach-Object { $_.KB }) -join ', ').") }
    if ($ScanFailed) { $text.Add('The final scan did not finish, so nothing confirms that no updates are left.') }
    if ($Scan) {
        if (-not $needed) { $text.Add('The final scan found nothing left to install from this download.') }
        if ($Scan.NotInPayload) { $text.Add("$($Scan.NotInPayload) more needed but not downloaded.") }
    }
    if ($RebootPending) {
        $unsure = $true
        $text.Add('Windows is still waiting for another restart.')
    }

    return [pscustomobject]@{
        Status      = if ($wrong) { 'NotInstalled' } elseif ($unsure) { 'NotConfirmed' } else { 'Verified' }
        Detail      = $text -join ' '
        BuildBefore = $BuildBefore
        BuildAfter  = $BuildAfter
        Upgrade     = $Upgrade
        Updates     = $updates
    }
}


Export-ModuleMember -Function @(
    'Get-WouRemoteConfig'
    'Get-Root'
    'Get-ClientDir'
    'Read-IniFile'
    'Test-IniFlag'
    'Get-UpdateFlags'
    'Resolve-TargetList'
    'Format-Duration'
    'Get-NewLogLines'
    'Measure-LogLines'
    'Get-StatusFromExitCode'
    'Get-ExitCodeDetail'
    'Test-WouTarget'
    'Get-ScanResult'
    'Invoke-HostRun'
    'Write-WouLiveStatus'
    'Start-WouProgressServer'
    'Stop-WouProgressServer'
    'Remove-WouStaging'
    'Stop-WouRun'
    'Restart-WouTarget'
    'Get-WouBootState'
    'Compare-WouBoot'
    'Get-WouInstallActions'
    'Get-WouInstallVerdict'
)
