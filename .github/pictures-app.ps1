. "$PSScriptRoot\pictures.ps1"
Clear-Desktop
Set-Content "$env:RUNNER_TEMP\sample.txt" "Meet at seven`r`nTable for four people`r`nBring the tickets"
$note = Start-Process notepad "$env:RUNNER_TEMP\sample.txt" -PassThru
Start-Sleep 4
$note.Refresh()
$text = $auto::FromHandle($note.MainWindowHandle).Current.BoundingRectangle
$exe = Get-ChildItem ClipboardSS.Windows/src/ClipboardSS.WinApp/bin -Recurse -Filter ClipboardSS.App.exe | Select-Object -First 1

"== screen text"
$app = Start-Process $exe.FullName -PassThru
Start-Sleep 8
Click-Item $app 'Screen Text'
Start-Sleep 6
# From the empty space right of the last line up to the first word.
Drag ($text.X + 260) ($text.Y + 96) ($text.X + 16) ($text.Y + 60) 'Text1'
Start-Sleep 1
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep 2
"COPIED <$((Get-Clipboard) -join '|')>"
"RUNNING $(-not $app.HasExited)"
Stop-Process $app
Start-Sleep 1

"== private content"
$app = Start-Process $exe.FullName -PassThru
Start-Sleep 6
[System.Windows.Forms.Clipboard]::SetText('Copied for everyone')
Start-Sleep 2
Copy-Private 'Only for the password field'
Start-Sleep 2
List $app
Shot 'Private1'

"== screenshot"
Click-Item $app 'Screenshot'
Start-Sleep 2
Drag ($text.X + 5) ($text.Y + 45) ($text.X + 300) ($text.Y + 130) 'Region1'
Start-Sleep 5
Shot 'Region2'
List $app
"RUNNING $(-not $app.HasExited)"
if (-not $app.HasExited) { Stop-Process $app }
Stop-Process $note
Print-Pictures
