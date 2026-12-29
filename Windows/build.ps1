# Run from any directory using a Windows x64 Python 3.12 or 3.13 installation.
param([string]$Python = "python")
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
    Invoke-OKutPython -m PyInstaller --noconfirm --onedir --windowed --name OKut --noupx `
        --workpath .build/windows --specpath .build/windows --distpath dist/windows `
        --hidden-import wave --copy-metadata lzfse `
        --icon "$base/Resources/OKut.png" --add-data "$base/Resources/OKut.png:Resources" `
        --add-data "$base/Sources/OKut/Resources/recognize_speech.py:." `
        --add-data "$base/Sources/OKutCore/Resources/*.py:workers" "$base/Windows/main.py"
    Copy-Item LICENSE dist/windows/OKut/
    Copy-Item "*/procedural-sfx/LICENSE" dist/windows/OKut/LICENSE.procedural-sfx
    Copy-Item Windows/README.md dist/windows/OKut/
    $app = Start-Process -FilePath "$base/dist/windows/OKut/OKut.exe" -ArgumentList "--smoke-test" -PassThru
    if (-not $app.WaitForExit(30000)) {
        $app.Kill()
        throw "Packaged editor did not start in time."
    }
    if ($app.ExitCode) { throw "Packaged editor failed its startup test." }
    Compress-Archive -Path dist/windows/OKut -DestinationPath dist/windows/OKut-Windows-x64.zip -Force
} finally {
    $env:QT_QPA_PLATFORM = $previousQt
    $env:PYTHONUTF8 = $previousEncoding
    Pop-Location
}
