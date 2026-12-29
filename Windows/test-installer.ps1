# Runs on a fresh, disposable GitHub-hosted Windows VM after the build job.
$ErrorActionPreference = "Stop"
if ($env:RUNNER_ENVIRONMENT -ne "github-hosted" -or $env:RUNNER_OS -ne "Windows") {
    throw "This test installs and uninstalls OKut. Only run it on a disposable hosted Windows runner."
}
$release = Join-Path $PSScriptRoot "../dist/windows"
$stage = Join-Path $env:RUNNER_TEMP "OKut 中文测试"
$install = Join-Path $stage "应用 Programs"
$privateTools = Join-Path $install "tools/ffmpeg-9.1-essentials_build/bin"
$setup = Join-Path $release "OKut-Windows-x64-Setup.exe"
$shortcut = Join-Path ([Environment]::GetFolderPath("Programs")) "OKut.lnk"
$registry = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\OKut.Windows.Community.x64_is1"
$flags = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART'
$previousPath = $env:PATH
$previousQt = $env:QT_QPA_PLATFORM

function Invoke-OKutCheck([string]$file, [string]$arguments, [int]$seconds = 60) {
    $process = Start-Process -FilePath $file -ArgumentList $arguments -WorkingDirectory $stage -PassThru
    if (-not $process.WaitForExit($seconds * 1000)) {
        $process.Kill($true)
        throw "Timed out running $file."
    }
    if ($process.ExitCode -ne 0) { throw "$file failed with exit code $($process.ExitCode)." }
}

function Install-OKut([string]$options) {
    $log = Join-Path $stage "installer.log"
    Invoke-OKutCheck $setup "$flags /LOG=`"$log`" /DIR=`"$install`" $options" 300
    if (-not (Test-Path $shortcut) -or -not (Test-Path $registry)) {
        throw "Missing Start Menu shortcut or per-user uninstall entry."
    }
    $exe = Join-Path $install "OKut.exe"
    # WScript.Shell.TargetPath loses non-ANSI characters on an English runner.
    $shell = New-Object -ComObject Shell.Application
    $menu = $shell.NameSpace([Environment]::GetFolderPath("Programs"))
    $target = $menu.ParseName("OKut.lnk").GetLink.Path
    Write-Host "Start Menu target: $target"
    if ($target -ne $exe -or -not (Test-Path -LiteralPath $target)) {
        throw "Expected Start Menu target $exe, got $target."
    }
    if ((Get-FileHash $exe).Hash -ne (Get-FileHash "$stage/portable/OKut/OKut.exe").Hash) {
        throw "The installed editor differs from the tested portable binary."
    }
}

function Uninstall-OKut {
    # Follow the command registered in Windows Settings. Inno Setup numbers
    # uninstallers dynamically when the destination already contains files.
    $uninstaller = (Get-ItemPropertyValue $registry -Name UninstallString).Trim('"')
    if ((Split-Path $uninstaller -Parent) -ne $install -or
        (Split-Path $uninstaller -Leaf) -notmatch '^unins[0-9]+\.exe$') {
        throw "Unexpected uninstall entry: $uninstaller"
    }
    Write-Host "Uninstalling with $uninstaller"
    $log = Join-Path $stage "uninstaller.log"
    Invoke-OKutCheck $uninstaller "$flags /LOG=`"$log`""
    # Its temporary child process can still be removing the original executable.
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while ((Test-Path -LiteralPath $uninstaller) -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 250
    }
    if ((Test-Path "$install/OKut.exe") -or (Test-Path $shortcut) -or (Test-Path $registry) -or
        (Test-Path -LiteralPath $uninstaller) -or
        (Test-Path "$privateTools/ffmpeg.exe") -or (Test-Path "$install/_internal/python313.dll")) {
        throw "Uninstall left installed files or registration behind."
    }
    if ((Get-Content -Raw "$install/我的项目/OKut.json").Trim() -ne '{"name":"keep"}') {
        throw "Uninstall damaged an unrelated project."
    }
}

if ((Test-Path $registry) -or (Test-Path $shortcut)) { throw "OKut is already installed." }
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    $manifest = Get-Content "$release/SHA256SUMS.txt"
    foreach ($file in "OKut-Windows-x64-Setup.exe", "OKut-Windows-x64.zip") {
        $hash = (Get-FileHash "$release/$file" -Algorithm SHA256).Hash.ToLowerInvariant()
        if ("$hash  $file" -notin $manifest) { throw "Checksum mismatch for $file." }
    }
    Expand-Archive "$release/OKut-Windows-x64.zip" "$stage/portable"
    # Keep Python, FFmpeg and developer tooling off PATH. Use the native Qt platform plugin.
    $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
    $env:QT_QPA_PLATFORM = "windows"
    Write-Host "Testing Simplified Chinese setup, default download and private FFmpeg..."
    Install-OKut "/LANG=zh"
    foreach ($name in "ffmpeg.exe", "ffprobe.exe") {
        if (-not (Test-Path "$privateTools/$name")) { throw "Missing private $name." }
    }
    Invoke-OKutCheck "$install/OKut.exe" "--smoke-test"
    New-Item -ItemType Directory -Path "$install/我的项目" | Out-Null
    Set-Content -Path "$install/我的项目/OKut.json" -Value '{"name":"keep"}'
    Copy-Item $privateTools "$stage/external-tools" -Recurse
    Uninstall-OKut
    Write-Host "Testing offline English setup with existing FFmpeg on PATH..."
    $env:PATH = "$stage/external-tools;$env:PATH"
    Install-OKut "/LANG=en /MERGETASKS=!ffmpeg"
    if (Test-Path "$privateTools/ffmpeg.exe") { throw "Installer ignored the user's choice to skip FFmpeg." }
    Invoke-OKutCheck "$install/OKut.exe" "--smoke-test"
    Uninstall-OKut
    Write-Host "Testing the standalone portable ZIP..."
    Invoke-OKutCheck "$stage/portable/OKut/OKut.exe" "--smoke-test"
    Write-Host "Both installer paths, native launch, media export, uninstall and portable ZIP passed."
} catch {
    Get-Content "$stage/*.log" -Tail 25 -ErrorAction SilentlyContinue
    throw
} finally {
    $env:PATH = $previousPath
    $env:QT_QPA_PLATFORM = $previousQt
}
