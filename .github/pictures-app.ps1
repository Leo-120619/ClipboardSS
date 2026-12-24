. "$PSScriptRoot\pictures.ps1"
$env:DEVICES_PICTURES = $pictures
dotnet test ClipboardSS.Windows/tests/ClipboardSS.App.Tests -- --filter-class ClipboardSS.App.Tests.DevicesWindowRenderTests
$wanted = 'Devices-light.png', 'Devices-dark.png', 'Activity-light.png', 'Problems-light.png'
Get-ChildItem $pictures | Where-Object { $_.Name -notin $wanted } | Remove-Item
Print-Pictures
