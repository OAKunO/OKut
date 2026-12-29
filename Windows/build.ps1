# Run from any directory using a Windows x64 Python 3.12 or 3.13 installation.
param([string]$Python = "python", [switch]$Installer)
$ErrorActionPreference = "Stop"
$previousQt = $env:QT_QPA_PLATFORM
$previousEncoding = $env:PYTHONUTF8
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    $base = (Get-Location).Path
    if (-not (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue) -or
        -not (Get-Command ffprobe.exe -ErrorAction SilentlyContinue)) {
        throw "Install FFmpeg with ffprobe and add its bin directory to PATH."
    }
    & $Python -m venv .build/windows-env
    if ($LASTEXITCODE) { throw "Unable to create Python environment." }
    $py = Join-Path $base ".build/windows-env/Scripts/python.exe"
    function Invoke-OKutPython {
        & $py @args
        if ($LASTEXITCODE) { throw "Python failed with exit code $LASTEXITCODE." }
    }

    Invoke-OKutPython -m pip install -r Windows/requirements.txt pyinstaller==6.16.0 Pillow==11.3.0
    $env:QT_QPA_PLATFORM = "offscreen"
    $env:PYTHONUTF8 = "1"
    Invoke-OKutPython -m unittest discover -s Windows/tests -t Windows -v
    Invoke-OKutPython Windows/prepare_package.py
    Invoke-OKutPython -m PyInstaller --noconfirm --onedir --windowed --name OKut --noupx `
        --workpath .build/windows --specpath .build/windows --distpath dist/windows `
        --hidden-import wave --copy-metadata lzfse `
        --icon "$base/.build/windows-meta/OKut.ico" --version-file "$base/.build/windows-meta/version.txt" `
        --add-data "$base/Resources/OKut.png:Resources" `
        --add-data "$base/Sources/OKut/Resources/recognize_speech.py:." `
        --add-data "$base/Sources/OKutCore/Resources/*.py:workers" "$base/Windows/main.py"
    # PyInstaller picks up some Qt plugins not used by this desktop editor.
    $qt = "dist/windows/OKut/_internal/PySide6"
    foreach ($file in "plugins/platforminputcontexts/qtvirtualkeyboardplugin.dll", "Qt6VirtualKeyboard.dll",
                      "plugins/imageformats/qpdf.dll", "Qt6Pdf.dll") {
        if (Test-Path "$qt/$file") { Remove-Item -LiteralPath "$qt/$file" }
    }
    Copy-Item LICENSE, Windows/NOTICES.md, Windows/README.md dist/windows/OKut/
    Copy-Item .build/windows-meta/licenses dist/windows/OKut/ -Recurse -Force
    Copy-Item "*/procedural-sfx/LICENSE" dist/windows/OKut/LICENSE.procedural-sfx
    $app = Start-Process -FilePath "$base/dist/windows/OKut/OKut.exe" -ArgumentList "--smoke-test" -PassThru
    if (-not $app.WaitForExit(30000)) {
        $app.Kill()
        throw "Packaged editor did not start in time."
    }
    if ($app.ExitCode) { throw "Packaged editor failed its startup test." }
    Compress-Archive -Path dist/windows/OKut -DestinationPath dist/windows/OKut-Windows-x64.zip -Force
    if ($Installer) {
        $compiler = Get-Command ISCC.exe -ErrorAction SilentlyContinue
        $iscc = if ($compiler) { $compiler.Source } else { "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" }
        if (-not (Test-Path -LiteralPath $iscc)) { throw "Install Inno Setup 6.7 or later." }
        & $iscc /Qp Windows/installer.iss
        if ($LASTEXITCODE) { throw "Installer compilation failed." }
        $files = "OKut-Windows-x64-Setup.exe", "OKut-Windows-x64.zip"
        $files | ForEach-Object {
            $hash = (Get-FileHash "dist/windows/$_" -Algorithm SHA256).Hash.ToLowerInvariant()
            "$hash  $_"
        } | Set-Content dist/windows/SHA256SUMS.txt -Encoding Ascii
    }
} finally {
    $env:QT_QPA_PLATFORM = $previousQt
    $env:PYTHONUTF8 = $previousEncoding
    Pop-Location
}
