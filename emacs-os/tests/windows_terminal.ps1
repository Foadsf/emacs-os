# Full-screen programs in the terminal of the Windows file, as a window and in a terminal:
# windows_terminal.ps1 EXE.  windows_terminal.el types and looks; here is checked that the app quits at
# once while vim runs in its terminal, and that nothing which ran in there is left.
param([Parameter(Mandatory)] [string] $Exe, [string[]] $Modes = @('gui', 'tui'))
$Exe = (Resolve-Path $Exe).Path
$vim = @("$env:ProgramFiles\Git\usr\bin\vim.exe", "$env:ProgramFiles\Git\bin\..\usr\bin\vim.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $vim) { 'FAIL there is no vim in Git for Windows'; exit 1 }

# All programs that PROCESS started, and those that they started.
function Get-Family([int] $Root) {
    $all = @(Get-CimInstance Win32_Process)
    $found = @(); $next = @($Root)
    while ($next) {
        $children = @($all | Where-Object { $_.ParentProcessId -in $next -and $_.ProcessId -notin $found.ProcessId })
        $found += $children
        $next = @($children.ProcessId)
    }
    $found
}

$bad = 0
foreach ($mode in $Modes) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) "emacs-os-terminal-$mode-$(New-Guid)"
    New-Item -ItemType Directory $dir | Out-Null
    $report = "$dir\report.txt"
    $env:EMACS_OS_DATA = "$dir\data"
    $env:EMACS_OS_TEST_REPORT = $report
    $env:EMACS_OS_TEST_VIM = $vim
    $p = Start-Process $Exe -ArgumentList "--$mode", '-l', "`"$PSScriptRoot\windows_terminal.el`"" -PassThru  # by ShellExecute
    $deadline = (Get-Date).AddMinutes(6)
    $family = @(); $quit = $null
    while (-not $p.HasExited -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        if (-not $quit -and (Test-Path $report) -and (Get-Content $report -Raw) -match '(?m)^QUIT ') {
            $family = @(Get-Family $p.Id)
            $quit = (Get-Item $report).LastWriteTime.AddSeconds(6)  # when kill-emacs is called
        }
    }
    $ended = $p.HasExited
    $took = if ($quit) { [Math]::Round(((Get-Date) - $quit).TotalSeconds, 1) } else { 99 }
    if (-not $ended) { $p.Kill($true) }
    Start-Sleep 2
    $left = @($family | Where-Object { $now = Get-Process -Id $_.ProcessId -ErrorAction Ignore; $now -and $now.ProcessName -eq [IO.Path]::GetFileNameWithoutExtension($_.Name) })
    $text = if (Test-Path $report) { Get-Content $report -Raw } else { 'NO REPORT' }
    $text.TrimEnd() -split "`n" | ForEach-Object { "     $mode $($_.TrimEnd())" }
    $window = if ($mode -eq 'gui') { 'w32' } else { 'nil' }
    $ran = @($family.Name | Sort-Object -Unique)
    $ok = $ended -and $took -lt 8 -and -not $left -and $ran -contains 'vim.exe' -and $ran -contains 'emacs-os-daemon.exe' -and
        $p.ExitCode -eq 0 -and $text -notmatch 'FAIL|NO REPORT' -and $text -match "QUIT window=$window"
    "$(if ($ok) { 'ok  ' } else { $bad = 1; 'FAIL' }) $mode exit $($p.ExitCode), quit in $took s with vim open; ran: $($ran -join ' '); left: $($left.Name -join ' ')"
}
exit $bad
