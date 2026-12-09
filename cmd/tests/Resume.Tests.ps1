# Restart detection, the verdict on an install, and the web console's way from
# one install pass to the next. The console script needs elevation and opens a
# listener, so its functions are lifted out of it and run against stand-ins.
$ErrorActionPreference = 'Stop'
$RepoRoot   = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$ModulePath = Join-Path $RepoRoot 'cmd\WsusOfflineRemote.psm1'
Import-Module $ModulePath -Force

$pass = 0; $fail = 0
function Check($name, $expected, $actual) {
    $ok = ($expected -eq $actual)
    if ($ok) { $script:pass++ } else { $script:fail++ }
    '{0} {1}: expected [{2}] got [{3}]' -f $(if ($ok) { 'PASS' } else { 'FAIL' }), $name, $expected, $actual
}

# --- was it restarted ---------------------------------------------------------
$t0 = (Get-Date).AddHours(-5)
function Boot($minutes, $id) { [pscustomobject]@{ LastBootUpTime = $t0.AddMinutes($minutes); BootId = $id } }
Check 'same boot'                 'Same'       (Compare-WouBoot (Boot 0 7) (Boot 0 7))
Check 'restart'                   'Rebooted'   (Compare-WouBoot (Boot 0 7) (Boot 90 8))
Check 'clock moved, same boot id' 'Same'       (Compare-WouBoot (Boot 0 7) (Boot 90 7))
Check 'boot id went back'         'RolledBack' (Compare-WouBoot (Boot 0 7) (Boot 90 5))
Check 'restart without boot id'   'Rebooted'   (Compare-WouBoot (Boot 0 $null) (Boot 90 8))
Check 'jitter without boot id'    'Same'       (Compare-WouBoot (Boot 0 $null) (Boot 1 $null))
Check 'earlier without boot id'   'RolledBack' (Compare-WouBoot (Boot 0 $null) (Boot -30 $null))
Check 'no reading'                'Unknown'    (Compare-WouBoot $null (Boot 0 7))

# --- what the log says --------------------------------------------------------
$log = @(
    'Wed 10/21/2026 11:49:23.94 - Info: Installed ..\win\glb\MicRooCerAut2011_2011_03_22.crt'
    'Wed 10/21/2026 11:49:24.76 - Info: Performing feature upgrade from build 26100 to 26200'
    'Wed 10/21/2026 11:49:28.12 - Info: Installed ..\w100-x64\glb\windows11.0-kb5054156-x64_a0c1638cbcf4cf33dbe9a5bef69db374b4786974.msu'
    'Wed 10/21/2026 11:49:28.13 - Warning: Installation of ..\w100-x64\glb\windows11.0-kb5127690-x64_ab.msu failed (errorlevel: 5)'
    'Wed 10/21/2026 11:49:28.15 - Info: Installed 1 updates'
)
$a = Get-WouInstallActions -Lines $log
Check 'log installed' 'kb5054156' ($a.Installed -join ',')
Check 'log failed'    'kb5127690' ($a.Failed -join ',')
Check 'log upgrade'   '26100>26200' "$($a.Upgrade.From)>$($a.Upgrade.To)"
Check 'empty log'     0 @((Get-WouInstallActions -Lines @()).Installed).Count

# --- did it take --------------------------------------------------------------
$up = [pscustomobject]@{ From = '26100'; To = '26200' }
$v = Get-WouInstallVerdict -Installed 'kb1' -Upgrade $up -BuildBefore '26100.5074' -BuildAfter '26200.5074' -HotFixes 'kb1', 'kb9'
Check 'upgrade took' 'Verified' $v.Status
$v = Get-WouInstallVerdict -Installed 'kb1' -Upgrade $up -BuildBefore '26100.5074' -BuildAfter '26100.5074' -HotFixes 'kb1'
Check 'upgrade did not take' 'NotInstalled' $v.Status
Check 'upgrade says so'      $true ($v.Detail -match 'did not install, still build 26100')
$v = Get-WouInstallVerdict -Installed 'kb1' -Upgrade $up -BuildAfter '' -HotFixes 'kb1'
Check 'build unreadable' 'NotConfirmed' $v.Status
$v = Get-WouInstallVerdict -Installed 'kb1', 'kb2' -HotFixes 'kb1'
Check 'unlisted update'       'NotConfirmed' $v.Status
Check 'unlisted update state' 'NotListed' ($v.Updates | Where-Object KB -eq 'kb2').State
Check 'failed update'  'NotInstalled' (Get-WouInstallVerdict -Installed 'kb1' -Failed 'kb2' -HotFixes 'kb1').Status
Check 'restart pending' 'NotConfirmed' (Get-WouInstallVerdict -Installed 'kb1' -HotFixes 'kb1' -RebootPending $true).Status
function ScanOf($kbs, $missing = 0) {
    [pscustomobject]@{ NotInPayload = $missing; Updates = @($kbs | ForEach-Object { [pscustomobject]@{ KB = $_; InPayload = $true; Excluded = $false } }) }
}
Check 'scan clears unlisted'  'Verified'     (Get-WouInstallVerdict -Installed 'kb2' -Scan (ScanOf @())).Status
Check 'scan still needs it'   'NotInstalled' (Get-WouInstallVerdict -Installed 'kb2' -HotFixes 'kb2' -Scan (ScanOf 'kb2')).Status
Check 'scan failed'           'NotConfirmed' (Get-WouInstallVerdict -Installed 'kb2' -HotFixes 'kb2' -ScanFailed).Status
$v = Get-WouInstallVerdict -Scan (ScanOf @())
Check 'nothing installed'     'Verified 0' "$($v.Status) $(@($v.Updates).Count)"

# --- the console, pass to pass ------------------------------------------------
$errs = $null; $tok = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'cmd\Show-RemoteWebConsole.ps1'), [ref] $tok, [ref] $errs)
Check 'console parses' 0 @($errs).Count
$want = 'New-ClientRecord', 'New-Resume', 'ConvertTo-BootRecord', 'Set-Outcome', 'Update-InstallChain',
        'Complete-VerifyScan', 'Stop-Resume', 'Update-Resume', 'Stop-ClientWork', 'Get-Client'
$defs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $want }, $true)
Check 'console functions found' $want.Count @($defs).Count
foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }

$script:SettleSeconds = 90; $script:MaxPasses = 6
$script:Ops = @{}; $script:Hist = @(); $script:Clients = New-Object System.Collections.Generic.List[object]
function Save-Clients { }
function Add-HistoryEntry { param($Entry) $script:Hist += [pscustomobject] $Entry }
function Add-Work { param($Name, $Kind) $script:Ops[$Name] = @{ Kind = $Kind; State = 'Queued'; Since = Get-Date } }
function Reading($minutes, $id, $build = '26200.5074', $kbs = @('kb5054156')) {
    [pscustomobject]@{ Status = 'Ok'; LastBootUpTime = $t0.AddMinutes($minutes); BootId = $id; OsBuild = $build
                       RebootPending = $false; HotFixes = $kbs }
}
function RunResult($status, $minutes, $id, $build) {
    [pscustomobject]@{ Status = $status; Log = 'x'; OsBuild = $build; LastBootUpTime = $t0.AddMinutes($minutes); BootId = $id }
}
function RoundTrip($c) { ConvertFrom-Json (ConvertTo-Json -InputObject $c -Depth 8) }   # closing and reopening the console
function NewWaiting {
    $script:Ops = @{}; $script:Hist = @(); $script:Clients.Clear()
    $c = New-ClientRecord -Name 'PC1'
    Update-InstallChain -Client $c -Op @{ Kind = 'Install'; Continue = $true; KeepPayload = $true } `
        -Result (RunResult 'RecallRequired' 0 7 '26100.5074') -LogLines $log[1..2]
    $c = RoundTrip $c
    $script:Clients.Add($c)
    return $c
}

$c = NewWaiting
Check 'waits after install' 'Waiting' $c.Resume.State
Update-Resume $c (Reading 0 7)
Check 'same boot keeps waiting' 'Waiting' $c.Resume.State
Update-Resume $c ([pscustomobject]@{ Status = 'NoAnswer' })
Check 'no answer keeps waiting' 'Waiting False' "$($c.Resume.State) $($c.Resume.Answered)"
Update-Resume $c (Reading 60 8) 6>$null
Check 'restart noticed'  'Back' $c.Resume.State
Check 'nothing started yet' 0 $script:Ops.Count
$c.Resume.BackAt = (Get-Date).AddMinutes(-5).ToString('o')
Update-Resume $c (Reading 64 9)
Check 'second restart settles again' $true ($c.Resume -and $script:Ops.Count -eq 0)
$c.Resume.BackAt = (Get-Date).AddMinutes(-5).ToString('o')
Update-Resume $c (Reading 64 9) 6>$null
Check 'next install queued'   'Install' $script:Ops['PC1'].Kind
Check 'next install is pass 2' 2 $script:Ops['PC1'].Chain.Pass
Check 'payload choice kept'   $true $script:Ops['PC1'].KeepPayload
Check 'no longer waiting'     $null $c.Resume
Check 'verdict after restart' 'Verified False' "$($c.Outcome.Status) $($c.Outcome.Final)"

$op = $script:Ops['PC1']; $script:Ops = @{}
Update-InstallChain -Client $c -Op $op -Result (RunResult 'Unreachable' 64 9 $null) -LogLines @()
Check 'unreachable is retried' 'Back 1' "$($c.Resume.State) $($c.Resume.Chain.Retries)"
Update-Resume $c (Reading 64 9)
$c.Resume.BackAt = (Get-Date).AddMinutes(-5).ToString('o')
Update-Resume $c (Reading 64 9) 6>$null
Check 'retry keeps its pass' 2 $script:Ops['PC1'].Chain.Pass
$op = $script:Ops['PC1']; $script:Ops = @{}
Update-InstallChain -Client $c -Op $op -Result (RunResult 'Complete' 64 9 '26200.5074') -LogLines @()
Check 'complete queues the scan' 'Scan' $script:Ops['PC1'].Kind
Check 'retries cleared' 0 $script:Ops['PC1'].Verify.Retries
Complete-VerifyScan -Client $c -Chain $script:Ops['PC1'].Verify -Result ([pscustomobject]@{
    Status = 'Scanned'; OsBuild = '26200.5074'; Scan = (ScanOf @()) }) 6>$null
Check 'final verdict' 'Verified True' "$($c.Outcome.Status) $($c.Outcome.Final)"
Complete-VerifyScan -Client $c -Chain $script:Ops['PC1'].Verify -Result $null 6>$null
Check 'dead scan is not a pass' 'NotConfirmed' $c.Outcome.Status

# Reasons to stop.
$c = NewWaiting
1..2 | ForEach-Object { Update-Resume $c ([pscustomobject]@{ Status = 'Denied' }) }
Check 'refused logon stops it' 'Denied' $c.Resume.State
$c = NewWaiting
Update-Resume $c (Reading 60 3)
Check 'rollback stops it' 'Stopped 0' "$($c.Resume.State) $($script:Ops.Count)"
$c = NewWaiting
$c.Resume.Chain.Pass = 6
Update-Resume $c (Reading 60 8) 6>$null
$c.Resume.BackAt = (Get-Date).AddMinutes(-5).ToString('o')
Update-Resume $c (Reading 60 8) 6>$null
Check 'endless restarts stop' 'Stopped 0' "$($c.Resume.State) $($script:Ops.Count)"
$c = NewWaiting
Check 'cancel stops waiting' 'True ' "$(Stop-ClientWork 'PC1') $($c.Resume)"

# WMI silent during the run: the first reading decides.
$c = NewWaiting; $c.Resume.Boot = $null
Update-Resume $c (Reading 0 7)
Check 'old boot becomes the baseline' 'Waiting 7' "$($c.Resume.State) $($c.Resume.Boot.BootId)"
$c = NewWaiting; $c.Resume.Boot = $null; $c.Resume.Since = $t0.ToString('o')
Update-Resume $c (Reading 60 8) 6>$null
Check 'boot after the run is the restart' 'Back' $c.Resume.State

# Not asked to continue.
$c = New-ClientRecord -Name 'PC1'; $script:Ops = @{}
Update-InstallChain -Client $c -Op @{ Kind = 'Install' } -Result (RunResult 'RebootRequired' 0 7 '26100.1') -LogLines $log
Check 'option off does not wait' $null $c.Resume

'{0} passed, {1} failed' -f $pass, $fail
"RESULT pass=$pass fail=$fail"
