$folder = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Received'
New-Item -ItemType Directory -Force $folder | Out-Null
$file = Join-Path $folder 'my file.pdf'
Set-Content $file 'x'
$probe = Join-Path $env:RUNNER_TEMP 'probe.dart'
Set-Content $probe "import 'dart:io'; Future<void> main(List<String> a) async { await Process.start('explorer.exe', ['/select,', a.single]); }"
$shell = New-Object -ComObject Shell.Application
foreach ($path in @($file.Replace('\Received\', '/Received\'), $file)) {
  "EXPLORER asked for $path"
  dart run $probe $path
  Start-Sleep 15
  foreach ($window in @($shell.Windows())) {
    "EXPLORER shows $($window.LocationName) $($window.LocationURL)"
    foreach ($item in @($window.Document.SelectedItems())) { "EXPLORER selected $($item.Path)" }
    $window.Quit()
  }
  Start-Sleep 5
}
