# Only on a disposable, local Windows 10 1809+ desktop with no other media sessions.
# From the checkout in Windows PowerShell (not pwsh, Wine, RDP or hosted CI):
#   $env:YASSP_TEST_DISPLAY = '1'
#   powershell.exe -NoProfile -Mta -File tests\windows_media.ps1 zig-out\bin\yassp.exe
# Uses the inbox .NET Framework compiler. No SDK, installed Ghost or downloaded assets.
param([Parameter(Mandatory, Position=0)][string]$Exe)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:YASSP_TEST_DISPLAY -cne '1' -or $PSVersionTable.PSEdition -ne 'Desktop' -or
    $env:OS -ne 'Windows_NT' -or $env:SESSIONNAME -ne 'Console' -or ![Environment]::UserInteractive) {
    throw 'Requires explicit YASSP_TEST_DISPLAY=1 on a disposable local Windows desktop.'
}
$binary = (Get-Item -LiteralPath $Exe).FullName
Add-Type -AssemblyName System.Windows.Forms,System.Drawing,System.Runtime.WindowsRuntime

# Win32 SMTC must be associated with our own top-level HWND. The form is never
# shown. No MediaPlayer, audio source, playback operation or media keys are used.
# https://learn.microsoft.com/windows/win32/api/systemmediatransportcontrolsinterop/nf-systemmediatransportcontrolsinterop-isystemmediatransportcontrolsinterop-getforwindow
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
public static class DesktopMedia {
    [ComImport, Guid("ddb0472d-c911-4a1f-86d9-dc3d71a95f5a"), InterfaceType(ComInterfaceType.InterfaceIsIInspectable)]
    interface ISystemMediaTransportControlsInterop {
        [return: MarshalAs(UnmanagedType.IInspectable)]
        object GetForWindow(IntPtr window, [In] ref Guid iid);
    }
    public static object ForWindow(Type type, IntPtr window) {
        var factory = (ISystemMediaTransportControlsInterop)WindowsRuntimeMarshal.GetActivationFactory(type);
        var iid = new Guid("99fa3ff4-1742-42a6-902e-087d41f965ec");
        return factory.GetForWindow(window, ref iid);
    }
}
'@
$managerType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType=WindowsRuntime]
$propertiesType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType=WindowsRuntime]
$controlsType = [Windows.Media.SystemMediaTransportControls, Windows.Media, ContentType=WindowsRuntime]
$asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Length -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
}
function Wait-Result($operation, [Type]$type) {
    $task = $asTask.MakeGenericMethod($type).Invoke($null, @($operation))
    if (!$task.Wait(4000)) { throw 'GSMTC readback timed out.' }
    return $task.Result
}
function Get-Sessions {
    $manager = Wait-Result ($managerType::RequestAsync()) $managerType
    $manager.GetSessions()
}
function Assert-EmptyDesktop {
    if (@(Get-Sessions).Count -ne 0) { throw 'Refusing to run with existing GSMTC sessions.' }
}
function Publish-Track([string]$title) {
    $display = $controls.DisplayUpdater
    $display.Type = [Windows.Media.MediaPlaybackType, Windows.Media, ContentType=WindowsRuntime]::Music
    $display.MusicProperties.Title = $title
    $display.MusicProperties.Artist = 'Fixture ' + [char]0x96ea
    $display.MusicProperties.AlbumTitle = 'Fixture album'
    $display.Update()
    $controls.PlaybackStatus = [Windows.Media.MediaPlaybackStatus, Windows.Media, ContentType=WindowsRuntime]::Playing

    # Verify the actual global publication (not the local DisplayUpdater) before
    # attributing any missing SHIORI request to YASSP. Windows can publish status
    # and metadata separately. Never print session IDs, titles or other fields.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        [Windows.Forms.Application]::DoEvents()
        $sessions = @(Get-Sessions)
        if ($sessions.Count -gt 1) { throw 'An unrelated media session appeared.' }
        if ($sessions.Count -eq 1) {
            $session = $sessions[0]
            $id = $session.SourceAppUserModelId
            if ($source -and $source -cne $id) { throw 'The GSMTC session changed.' }
            $info = $session.GetPlaybackInfo()
            if ($id -and $info -and $info.PlaybackStatus.ToString() -eq 'Playing') {
                $props = Wait-Result ($session.TryGetMediaPropertiesAsync()) $propertiesType
                if ($props -and $props.Title -ceq $title -and $props.Artist -ceq ('Fixture ' + [char]0x96ea) -and
                    $props.AlbumTitle -ceq 'Fixture album') { return $id }
            }
        }
        Start-Sleep -Milliseconds 100
    } while ($clock.ElapsedMilliseconds -lt 10000)
    throw 'Windows did not expose the metadata-only SMTC publication through GSMTC; acceptance not established.'
}
function Wait-Peer([string]$marker, [int]$holdMs = 0) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $seen = $null
    do {
        [Windows.Forms.Application]::DoEvents()
        if ([IO.File]::Exists("$master\failed")) { throw [IO.File]::ReadAllText("$master\failed") }
        if ($app.HasExited) { throw "YASSP exited before $marker." }
        $sessions = @(Get-Sessions)
        if ($sessions.Count -ne 1 -or $sessions[0].SourceAppUserModelId -cne $source) {
            throw 'Expected only the synthetic GSMTC session.'
        }
        if ([IO.File]::Exists("$master\$marker")) {
            if ($null -eq $seen) { $seen = $clock.ElapsedMilliseconds }
            if ($clock.ElapsedMilliseconds - $seen -ge $holdMs) { return }
        }
        Start-Sleep -Milliseconds 100
    } while ($clock.ElapsedMilliseconds -lt 15000)
    throw "Timed out waiting for SHIORI $marker."
}

Assert-EmptyDesktop
$token = 'YASSP-' + [Guid]::NewGuid().ToString('N')
$root = Join-Path ([IO.Path]::GetTempPath()) $token
$master = "$root\ghost\fixture\ghost\master"
$shell = "$root\ghost\fixture\shell\master"
$source = $controls = $window = $app = $null
[void][IO.Directory]::CreateDirectory($root)
try {
    [void][IO.Directory]::CreateDirectory($master)
    [void][IO.Directory]::CreateDirectory($shell)
    [IO.File]::WriteAllText("$master\descript.txt", @'
charset,UTF-8
type,ghost
name,MediaFixture
sakura.name,Fixture
sakura.seriko.defaultsurface,0
kero.seriko.defaultsurface,-1
shiori,peer.exe
shiori.transport,shiori-exe
'@)
    [IO.File]::WriteAllText("$shell\descript.txt", "charset,UTF-8`ntype,shell`nname,Fixture`n")
    $image = [Drawing.Bitmap]::new(2, 2)
    try {
        $image.SetPixel(1, 1, [Drawing.Color]::White)
        $image.Save("$shell\surface0.png", [Drawing.Imaging.ImageFormat]::Png)
    } finally { $image.Dispose() }
    $csc = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'
    & $csc /nologo /target:exe "/out:$master\peer.exe" "$PSScriptRoot\windows_media_peer.cs"
    if ($LASTEXITCODE -ne 0) { throw 'Could not compile the SHIORI-EXE peer.' }

    Assert-EmptyDesktop
    $window = [Windows.Forms.Form]::new()
    $controls = [DesktopMedia]::ForWindow($controlsType, $window.Handle)
    $controls.IsEnabled = $true
    $controls.IsPlayEnabled = $true
    $controls.IsPauseEnabled = $true
    $source = Publish-Track "$token A"

    $start = [Diagnostics.ProcessStartInfo]::new($binary, '--headless --media --sstp-listen none --ghost fixture')
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $root
    $start.EnvironmentVariables['YASSP_HOME'] = $root
    $start.EnvironmentVariables['YASSP_MEDIA_SOURCE'] = $source
    $start.EnvironmentVariables['YASSP_MEDIA_TOKEN'] = $token
    $app = [Diagnostics.Process]::Start($start)
    Wait-Peer fallback
    [void](Publish-Track "$token B")
    # Keep the handled track visible across two more samples to catch repeats.
    Wait-Peer handled 2000
    [IO.File]::WriteAllText("$master\stop", '')
    if (!$app.WaitForExit(6000)) { throw 'YASSP did not exit on the peer shutdown script.' }
    if ([IO.File]::Exists("$master\failed")) { throw [IO.File]::ReadAllText("$master\failed") }
    if ($app.ExitCode -ne 0 -or ![IO.File]::Exists("$master\unloaded")) { throw 'Unclean Ghost shutdown.' }
} finally {
    try {
        if ($app) {
            if (!$app.HasExited) {
                [IO.File]::WriteAllText("$master\stop", '')
                if (!$app.WaitForExit(4000)) { $app.Kill(); [void]$app.WaitForExit(3000) }
            }
            $app.Dispose()
        }
    } finally {
        try {
            if ($controls) { $controls.IsEnabled = $false }
        } finally {
            if ($window) { $window.Dispose() }
            Remove-Item -LiteralPath $root -Recurse -Force
        }
    }
}
'Windows GSMTC smoke passed: external OnMusicPlayEx, 204 fallback, handled Ex and clean unload.'
