# Draws the Internet Fix icon and builds "Internet Fix.exe", a small launcher that opens
# the dashboard in its own window. No administrator rights needed.
# Output: internet_fix.ico, Internet Fix.exe, and the page icon inside dashboard.html.

param([string]$PreviewPng = '')

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$Root = $PSScriptRoot

function New-IconBitmap([int]$Size) {
    $bmp = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.PixelOffsetMode = 'HighQuality'
    $g.Clear([System.Drawing.Color]::Transparent)
    $k = $Size / 256.0
    $g.ScaleTransform($k, $k)

    # Rounded blue tile
    $r = 58; $d = $r * 2
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc(4, 4, $d, $d, 180, 90)
    $path.AddArc(252 - $d, 4, $d, $d, 270, 90)
    $path.AddArc(252 - $d, 252 - $d, $d, $d, 0, 90)
    $path.AddArc(4, 252 - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $rect = New-Object System.Drawing.RectangleF(0, 0, 256, 256)
    $bg = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect,
        [System.Drawing.ColorTranslator]::FromHtml('#3d97f2'), [System.Drawing.ColorTranslator]::FromHtml('#134f9e'), 60.0)
    $g.FillPath($bg, $path)

    # Wi-Fi arcs and dot
    $white = [System.Drawing.Color]::White
    $pen = New-Object System.Drawing.Pen($white, 22)
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    $cx = 118; $cy = 186
    foreach ($rad in 110, 72, 34) {
        $g.DrawArc($pen, [single]($cx - $rad), [single]($cy - $rad), [single]($rad * 2), [single]($rad * 2), 227, 86)
    }
    $dot = New-Object System.Drawing.SolidBrush($white)
    $g.FillEllipse($dot, $cx - 15, $cy - 15, 30, 30)

    # Green "fixed" badge with a check
    $bx = 192; $by = 192; $br = 46
    $g.FillEllipse($dot, $bx - $br - 9, $by - $br - 9, ($br + 9) * 2, ($br + 9) * 2)
    $green = New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml('#0aac23'))
    $g.FillEllipse($green, $bx - $br, $by - $br, $br * 2, $br * 2)
    $check = New-Object System.Drawing.Pen($white, 13)
    $check.StartCap = 'Round'; $check.EndCap = 'Round'; $check.LineJoin = 'Round'
    $pts = [System.Drawing.PointF[]]@(
        (New-Object System.Drawing.PointF(($bx - 22), ($by + 1))),
        (New-Object System.Drawing.PointF(($bx - 6), ($by + 17))),
        (New-Object System.Drawing.PointF(($bx + 23), ($by - 16))))
    $g.DrawLines($check, $pts)

    $g.Dispose()
    return $bmp
}

function Get-PngBytes($Bitmap) {
    $ms = New-Object System.IO.MemoryStream
    $Bitmap.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    return ,$ms.ToArray()
}

# --- .ico with several sizes
$sizes = 256, 64, 48, 32, 24, 16
$images = @()
foreach ($s in $sizes) { $b = New-IconBitmap $s; $images += ,(Get-PngBytes $b); $b.Dispose() }
$icoPath = Join-Path $Root 'internet_fix.ico'
$fs = [System.IO.File]::Create($icoPath)
$bw = New-Object System.IO.BinaryWriter($fs)
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $dim = $sizes[$i]; if ($dim -ge 256) { $dim = 0 }
    $bw.Write([byte]$dim); $bw.Write([byte]$dim); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$images[$i].Length); $bw.Write([uint32]$offset)
    $offset += $images[$i].Length
}
foreach ($img in $images) { $bw.Write($img) }
$bw.Close(); $fs.Close()

if ($PreviewPng) { $p = New-IconBitmap 256; $p.Save($PreviewPng, [System.Drawing.Imaging.ImageFormat]::Png); $p.Dispose() }

# --- page icon (shown on the window and taskbar)
$b64 = [Convert]::ToBase64String($images[1])
$htmlPath = Join-Path $Root 'dashboard.html'
$html = [System.IO.File]::ReadAllText($htmlPath)
$link = "<link rel=`"icon`" type=`"image/png`" href=`"data:image/png;base64,$b64`">"
if ($html -match '<link rel="icon"[^>]*>') { $html = [regex]::Replace($html, '<link rel="icon"[^>]*>', $link) }
else { $html = $html.Replace('<title>Internet Fix</title>', "<title>Internet Fix</title>`n$link") }
[System.IO.File]::WriteAllText($htmlPath, $html, (New-Object System.Text.UTF8Encoding($false)))

# --- launcher program
$code = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Threading;

static class Launcher
{
    const string Url = "http://localhost:8765/";

    static bool Answering()
    {
        try { using (var c = new TcpClient()) { return c.ConnectAsync("127.0.0.1", 8765).Wait(700) && c.Connected; } }
        catch { return false; }
    }

    static void RunTask(string name)
    {
        try
        {
            var p = new ProcessStartInfo("schtasks.exe", "/run /tn \"" + name + "\"");
            p.CreateNoWindow = true; p.UseShellExecute = false;
            Process.Start(p).WaitForExit(5000);
        }
        catch { }
    }

    [STAThread]
    static void Main()
    {
        // Start the background parts if they are not running, then wait for the page.
        if (!Answering())
        {
            RunTask("InternetFixDashboard");
            RunTask("WifiWatchdog");
            for (int i = 0; i < 20 && !Answering(); i++) Thread.Sleep(500);
        }

        // Open as its own window in Edge when Edge is there, otherwise in the default browser.
        string[] roots = {
            Environment.GetEnvironmentVariable("ProgramFiles(x86)"),
            Environment.GetEnvironmentVariable("ProgramFiles"),
            Environment.GetEnvironmentVariable("LocalAppData")
        };
        foreach (string root in roots)
        {
            if (string.IsNullOrEmpty(root)) continue;
            string edge = Path.Combine(root, @"Microsoft\Edge\Application\msedge.exe");
            if (File.Exists(edge))
            {
                Process.Start(edge, "--app=" + Url + "#app --window-size=960,800");
                return;
            }
        }
        Process.Start(Url);
    }
}
'@
$csFile = Join-Path $Root 'launcher.cs'
[System.IO.File]::WriteAllText($csFile, $code)
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
$exe = Join-Path $Root 'Internet Fix.exe'
& $csc /nologo /target:winexe /optimize+ "/win32icon:$icoPath" "/out:$exe" $csFile
if ($LASTEXITCODE -ne 0) { throw "Building the launcher failed." }

# --- desktop icon (named without ".exe")
$desktop = [Environment]::GetFolderPath('Desktop')
foreach ($old in 'Internet Fix.url', 'Internet Fix.exe') { Remove-Item (Join-Path $desktop $old) -Force -ErrorAction SilentlyContinue }
$link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $desktop 'Internet Fix.lnk'))
$link.TargetPath = Join-Path $Root 'Internet Fix.exe'
$link.WorkingDirectory = $Root
$link.IconLocation = (Join-Path $Root 'internet_fix.ico') + ',0'
$link.Save()
"Built: $exe"
