# Run in the same step as zig build. Keep SDK directories off PATH so that
# running the installed program exercises its own packaged DLLs.
param([Parameter(Mandatory)][ValidateSet('x64', 'arm64')][string]$Arch)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$env:wxWidgets_ROOT_DIR = "$env:RUNNER_TEMP\wx"

function Expand-WxRelease($Name, $Sha256) {
    $url = "https://github.com/wxWidgets/wxWidgets/releases/download/v3.4.0/$Name"
    $archive = Join-Path $env:RUNNER_TEMP $Name
    Invoke-WebRequest $url -OutFile $archive
    if ((Get-FileHash $archive -Algorithm SHA256).Hash -ne $Sha256) {
        throw "SHA-256 mismatch: $Name"
    }
    7z x -y "-o$env:wxWidgets_ROOT_DIR" $archive
}

if ($Arch -eq 'x64') {
    Expand-WxRelease 'wxWidgets-3.4.0-headers.7z' 'e257354f1c813f06e8bc3c31d26654d45ba577d699e3ecd0a3dd06347601d597'
    Expand-WxRelease 'wxMSW-3.4.0_vc14x_x64_Dev.7z' '7b662fce462b4e38f0de123224b1540bde744ad6f531c089ca363bde6ac2cec9'
    Expand-WxRelease 'wxMSW-3.4.0_vc14x_x64_ReleaseDLL.7z' 'f1a64fb724899e4083c1f40016f6b310ac9c39c93cb193a28db513392a186594'
    $env:wxWidgets_LIB_DIR = "$env:wxWidgets_ROOT_DIR\lib\vc14x_x64_dll"
} else {
    # Upstream has no ARM64 binary SDK. Build only core and its dependencies;
    # in particular, don't let the WebView component fetch an additional SDK.
    Expand-WxRelease 'wxWidgets-3.4.0.7z' '374190ddb662baaa8dfd186bff75b9d484641f307f9b8da72872cf50f5a4a433'
    $build = "$env:RUNNER_TEMP\wx-build"
    cmake -S $env:wxWidgets_ROOT_DIR -B $build -A ARM64 -DwxBUILD_SHARED=ON -DwxBUILD_MSVC_MULTIPROC=ON -DwxUSE_WEBVIEW=OFF
    cmake --build $build --config Release --target wxcore --parallel 3
    $env:wxWidgets_LIB_DIR = "$build\lib\vc_arm64_dll"
}
