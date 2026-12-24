. "$PSScriptRoot\pictures.ps1"
Clear-Desktop
$exe = Get-ChildItem clipboard_companion/build/windows/x64/runner/Debug -Filter clipboard_companion.exe | Select-Object -First 1
$app = Start-Process $exe.FullName -PassThru
Start-Sleep 20
"RUNNING $(-not $app.HasExited)"
try { "ID " + (Invoke-WebRequest http://127.0.0.1:51888/v1/id -UseBasicParsing -TimeoutSec 10).Content } catch { "NO ANSWER $_" }
[System.Windows.Forms.Clipboard]::SetText('Copied for everyone')
Start-Sleep 3
Copy-Private 'Only for the password field'
Start-Sleep 3
Shot 'Companion1'
List $app
# Flutter does not show its buttons to other programs. The window always opens at 10, 10.
foreach ($place in @(315, 78), @(220, 453), @(308, 138)) {
  Click-At $place[0] $place[1]
  Start-Sleep 5
  $count++
  Shot "Companion$($count + 1)"
}
"RUNNING $(-not $app.HasExited)"
if (-not $app.HasExited) { Stop-Process $app }
Print-Pictures
