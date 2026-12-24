# Temporary: starts the Windows apps, uses them as a person would and prints pictures into the log.
$ErrorActionPreference = 'Continue'
$pictures = "$env:RUNNER_TEMP\pictures"
New-Item -ItemType Directory -Force $pictures | Out-Null
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, UIAutomationClient, UIAutomationTypes
Add-Type -Namespace Win -Name Mouse -MemberDefinition '
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, System.UIntPtr extra);'
$auto = [System.Windows.Automation.AutomationElement]

function Shot($name) {
  $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $shot = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
  [System.Drawing.Graphics]::FromImage($shot).CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
  $shot.Save("$pictures\$name.png")
}

function Press($down) { [Win.Mouse]::mouse_event($(if ($down) { 2 } else { 4 }), 0, 0, 0, [UIntPtr]::Zero) }

function Move-Mouse($x, $y) { [Win.Mouse]::SetCursorPos([int]$x, [int]$y) | Out-Null }

function Click-At($x, $y) { Move-Mouse $x $y; Start-Sleep -Milliseconds 300; Press $true; Start-Sleep -Milliseconds 60; Press $false }

function Drag($x1, $y1, $x2, $y2, $name) {
  Move-Mouse $x1 $y1; Start-Sleep -Milliseconds 300; Press $true
  foreach ($i in 1..40) { Move-Mouse ($x1 + ($x2 - $x1) * $i / 40) ($y1 + ($y2 - $y1) * $i / 40); Start-Sleep -Milliseconds 20 }
  Shot $name
  Press $false
}

function Items($app) {
  $mine = New-Object System.Windows.Automation.PropertyCondition ($auto::ProcessIdProperty), $app.Id
  $auto::RootElement.FindAll([System.Windows.Automation.TreeScope]::Descendants, $mine)
}

function Item($app, $name) { Items $app | Where-Object { $_.Current.Name -like $name } | Select-Object -First 1 }

function List($app) {
  Items $app | Where-Object { $_.Current.Name } | ForEach-Object {
    "ITEM $($_.Current.ControlType.ProgrammaticName.Replace('ControlType.', '')) '$($_.Current.Name -replace '\s+', ' ')'"
  }
}

function Click-Item($app, $name) {
  $item = Item $app $name
  if (-not $item) { "NOT FOUND $name"; return }
  $place = $item.Current.BoundingRectangle
  Click-At ($place.X + $place.Width / 2) ($place.Y + $place.Height / 2)
}

function Copy-Private($text) {
  $data = New-Object System.Windows.Forms.DataObject
  $data.SetText($text)
  $data.SetData('ExcludeClipboardContentFromMonitorProcessing', (New-Object System.IO.MemoryStream (, [byte[]](1, 0, 0, 0))))
  [System.Windows.Forms.Clipboard]::SetDataObject($data, $true)
}

function Clear-Desktop { (New-Object -ComObject Shell.Application).MinimizeAll(); Start-Sleep 1 }

function Print-Pictures {
  Get-ChildItem $pictures -Filter *.png | ForEach-Object {
    "PICTURE $($_.Name)"
    [Convert]::ToBase64String([IO.File]::ReadAllBytes($_.FullName)) -split '(.{3000})' | Where-Object { $_ }
    "PICTURE END"
  }
}
