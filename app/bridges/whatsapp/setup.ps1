# bridges\whatsapp\setup.ps1
#
# One-time setup for the WhatsApp bridge: a private virtual environment and the
# dependencies. It deliberately does not link a phone - that is a QR scan on the
# /whatsapp page, and automating it would be worse than the one scan it takes.
#
#   pwsh -File .\bridges\whatsapp\setup.ps1
#
# Why a venv of its own: the vendored runtime (vendor\python) has no pip, so the
# bridge cannot install into it, and the Copilot bridge's venv carries curl_cffi and
# playwright that WhatsApp does not need. One small environment per bridge keeps a
# broken dependency in one feature from taking the other down.

param(
    [string]$Python = 'python'
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$venv = Join-Path $here '.venv'
$venvPython = Join-Path $venv 'Scripts\python.exe'
$requirements = Join-Path $here 'requirements.txt'

function Find-Python {
    foreach ($candidate in @($Python, 'python', 'py')) {
        $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    return ''
}

if (-not (Test-Path -LiteralPath $venvPython)) {
    $py = Find-Python
    if (-not $py) {
        Write-Host ' Python is not on PATH. Install it, or pass -Python <path to python.exe>.' -ForegroundColor Red
        Write-Host '   winget install --id Python.Python.3.12' -ForegroundColor Yellow
        exit 1
    }
    Write-Host " creating $venv" -ForegroundColor Cyan
    & $py -m venv $venv
    if ($LASTEXITCODE -ne 0) { Write-Host ' could not create the venv' -ForegroundColor Red; exit 1 }
}

Write-Host ' installing the WhatsApp bridge dependencies' -ForegroundColor Cyan
& $venvPython -m pip install --disable-pip-version-check --quiet --upgrade pip
& $venvPython -m pip install --disable-pip-version-check --quiet -r $requirements
if ($LASTEXITCODE -ne 0) {
    Write-Host ' pip could not install the requirements - run it again on its own to see why' -ForegroundColor Red
    exit 1
}

# Importing is the only proof that the wheels are the right ones for this interpreter.
& $venvPython -c "import fastapi, uvicorn, segno, neonize; print('whatsapp bridge imports ok')"
if ($LASTEXITCODE -ne 0) {
    Write-Host ' the bridge dependencies are installed but do not import' -ForegroundColor Red
    exit 1
}

if (Test-Path -LiteralPath (Join-Path $here 'session\device')) {
    Write-Host ' a linked-device session is present - it will reconnect without a scan' -ForegroundColor DarkGray
} else {
    Write-Host ' no phone linked yet: start the bridge and scan the QR on the /whatsapp page' -ForegroundColor DarkGray
}
