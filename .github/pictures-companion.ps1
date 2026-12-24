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
Click-Item $app '*evices*'
Start-Sleep 3
Shot 'Companion2'
List $app
Click-Item $app '*dd a device*'
Start-Sleep 5
Shot 'Companion3'
List $app
"RUNNING $(-not $app.HasExited)"
if (-not $app.HasExited) { Stop-Process $app }
Print-Pictures
