# Start the Windows file as a double click does, with a console of its own, as a window and in a
# terminal: windows_window.ps1 EXE.  Before Windows 11 24H2 that differs from a start in a shell.
# It quits with a web window open: the app must end at once and leave neither that nor its data.
param([Parameter(Mandatory)] [string] $Exe)
$Exe = (Resolve-Path $Exe).Path
$bad = 0
foreach ($mode in 'gui', 'tui') {
    $dir = Join-Path ([IO.Path]::GetTempPath()) "emacs-os-$mode-$(New-Guid)"
    New-Item -ItemType Directory $dir | Out-Null
    $report = "$dir\report.txt"
    @"
(run-with-timer 4 nil (lambda ()
  (write-region (condition-case e (progn (emacs-os-files-open) (sit-for 1) (emacs-os-dashboard-open) (sit-for 1)
                  (emacs-os-rpc "webview.open" '((url . "https://example.org/") (remember . :false))) (sit-for 4)
                  (format "STARTED window=%s buffer=%s size=%sx%s" window-system (buffer-name (window-buffer)) (frame-pixel-width) (frame-pixel-height)))
                  (error (format "ERROR %S" e)))
                nil "$($report.Replace('\', '/'))")
  (kill-emacs)))
"@ | Set-Content "$dir\test.el"
    $env:EMACS_OS_DATA = "$dir\data"
    $p = Start-Process $Exe -ArgumentList "--$mode", '-l', "`"$dir\test.el`"" -PassThru  # by ShellExecute
    $ended = $p.WaitForExit(90000)
    $quit = if (Test-Path $report) { ((Get-Date) - (Get-Item $report).LastWriteTime).TotalSeconds } else { 99 }
    if (-not $ended) { $p.Kill($true) }  # most likely an error box
    $text = if (Test-Path $report) { Get-Content $report -Raw } else { 'NO REPORT' }
    $window = if ($mode -eq 'gui') { 'w32' } else { 'nil' }
    $web = @(Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%emacs-os-enclave-web-%'" | Where-Object Name -ne 'pwsh.exe').Count
    $kept = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'emacs-os-enclave-web-*' | Where-Object CreationTime -gt (Get-Item $dir).CreationTime).Count
    $text = "$($text.Trim()); quit in $([Math]::Round($quit, 1)) s, web processes left $web, profiles left $kept"
    $ok = $ended -and $quit -lt 10 -and $web -eq 0 -and $kept -eq 0 -and $p.ExitCode -eq 0 -and $text -match "^STARTED window=$window buffer=\*Emacs OS Home\*"
    "$(if ($ok) { 'ok  ' } else { $bad = 1; 'FAIL' }) $mode exit $($p.ExitCode) $text"
}
exit $bad
