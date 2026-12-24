param([Parameter(Mandatory=$true)][string]$Installer)
# Optional visual evidence from the disposable Windows CI runner. No click,
# no account, no interaction with unrelated windows, no installation begins.
$ErrorActionPreference = 'Stop'
$process = $null
$bitmap = $null
$graphics = $null
try {
  Add-Type -AssemblyName System.Drawing
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NexusSetupCapture {
  [StructLayout(LayoutKind.Sequential)] public struct RECT {
    public int Left, Top, Right, Bottom;
  }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);
}
'@
  $process = Start-Process -FilePath (Resolve-Path $Installer).Path -PassThru
  $deadline = (Get-Date).AddSeconds(25)
  do {
    Start-Sleep -Milliseconds 250
    $process.Refresh()
    if ($process.HasExited) { throw 'Setup closed before its welcome window appeared' }
    $handle = $process.MainWindowHandle
    $title = $process.MainWindowTitle
  } while (($handle -eq [IntPtr]::Zero -or $title -notmatch 'Nexus Desktop') -and (Get-Date) -lt $deadline)
  if ($handle -eq [IntPtr]::Zero -or $title -notmatch 'Nexus Desktop') { throw 'Welcome window is not available on this runner' }
  Start-Sleep -Milliseconds 500
  $rect = New-Object NexusSetupCapture+RECT
  if (![NexusSetupCapture]::GetWindowRect($handle,[ref]$rect)) { throw 'Cannot get Setup window dimensions' }
  $w = $rect.Right-$rect.Left; $h = $rect.Bottom-$rect.Top
  if ($w -lt 250 -or $h -lt 180 -or $w -gt 3000 -or $h -gt 3000) { throw 'Unexpected Setup dimensions' }
  $bitmap = [System.Drawing.Bitmap]::new($w,$h)
  $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
  $hdc = $graphics.GetHdc()
  try { $ok = [NexusSetupCapture]::PrintWindow($handle,$hdc,2) }
  finally { $graphics.ReleaseHdc($hdc) }
  if (!$ok) { throw 'PrintWindow did not capture Setup' }
  $colors = [System.Collections.Generic.HashSet[int]]::new()
  for ($y=0; $y -lt $h; $y+=7) {
    for ($x=0; $x -lt $w; $x+=7) { [void]$colors.Add($bitmap.GetPixel($x,$y).ToArgb()) }
  }
  if ($colors.Count -lt 16) { throw 'The captured Setup image was blank or incomplete' }
  New-Item -ItemType Directory -Force evidence | Out-Null
  $destination = Join-Path (Resolve-Path evidence).Path 'nexus-windows-installer-welcome.png'
  $bitmap.Save($destination,[System.Drawing.Imaging.ImageFormat]::Png)
  Write-Host "Captured actual Setup welcome window: $w x $h"
} catch {
  Write-Warning "Optional visual capture unavailable: $($_.Exception.Message)"
} finally {
  if ($graphics) { $graphics.Dispose() }
  if ($bitmap) { $bitmap.Dispose() }
  # The only process stopped is the specific, just-launched installer. Do not
  # click Next or install from this visual probe; CI separately runs silent Setup.
  if ($process) {
    $process.Refresh()
    if (!$process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
  }
}
