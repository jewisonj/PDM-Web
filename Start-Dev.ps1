# PDM-Web Local Development Startup Script
# Usage: .\Start-Dev.ps1
# Stops any running services and starts frontend, backend, and workers

param(
    [switch]$NoDocker,      # Skip Docker workers
    [switch]$NoUpload,      # Skip PDM-Upload service
    [switch]$FrontendOnly,  # Only start frontend
    [switch]$BackendOnly,   # Only start backend
    [switch]$Stop           # Just stop services, don't restart
)

$PDMUploadBat = "C:\PDM-Upload\Start-PDMUpload.bat"

$ErrorActionPreference = "Continue"
$ProjectRoot = $PSScriptRoot

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  PDM-Web Development Environment" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# -----------------------------------------
# Stop Running Services
# -----------------------------------------
Write-Host "Stopping existing services..." -ForegroundColor Yellow

# Stop Node/Vite processes (frontend)
$nodeProcesses = Get-Process -Name "node" -ErrorAction SilentlyContinue | Where-Object {
    $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($_.Id)" -ErrorAction SilentlyContinue).CommandLine
    $cmdLine -match "vite" -or $cmdLine -match "frontend"
}
if ($nodeProcesses) {
    Write-Host "  Stopping Vite/Node processes..." -ForegroundColor Gray
    $nodeProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
}

# Stop Python processes (backend uvicorn + DXF worker loop)
# Note: Get-Process .CommandLine is empty on Windows PowerShell 5.1, so query CIM instead
$pythonProcesses = Get-Process -Name "python" -ErrorAction SilentlyContinue | Where-Object {
    $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($_.Id)" -ErrorAction SilentlyContinue).CommandLine
    $cmdLine -match "uvicorn" -or $cmdLine -match "backend" -or $cmdLine -match "worker_loop"
}
if ($pythonProcesses) {
    Write-Host "  Stopping uvicorn/worker Python processes..." -ForegroundColor Gray
    $pythonProcesses | Stop-Process -Force -ErrorAction SilentlyContinue
}

# Stop Docker containers
if (-not $NoDocker) {
    $containers = docker ps -q --filter "name=pdm-" 2>$null
    if ($containers) {
        Write-Host "  Stopping Docker containers..." -ForegroundColor Gray
        docker stop $containers 2>$null | Out-Null
    }
}

# Stop PDM-Upload service
if (-not $NoUpload) {
    # Look for PowerShell/cmd windows running PDM-Upload
    $uploadProcs = Get-Process -Name powershell, pwsh, cmd -ErrorAction SilentlyContinue | Where-Object {
        try {
            $cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId = $($_.Id)" -ErrorAction SilentlyContinue).CommandLine
            $cmdLine -match "PDM-Upload" -or $cmdLine -match "Start-PDMUpload"
        } catch { $false }
    }
    if ($uploadProcs) {
        Write-Host "  Stopping PDM-Upload service..." -ForegroundColor Gray
        $uploadProcs | Stop-Process -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "  Done." -ForegroundColor Green

# Exit if just stopping
if ($Stop) {
    Write-Host ""
    Write-Host "Services stopped." -ForegroundColor Green
    exit 0
}

Write-Host ""

# -----------------------------------------
# Start Backend (FastAPI)
# -----------------------------------------
if (-not $FrontendOnly) {
    Write-Host "Starting Backend (FastAPI on port 8001)..." -ForegroundColor Yellow

    $backendPath = Join-Path $ProjectRoot "backend"

    # Check if virtual environment exists
    $venvPath = Join-Path $backendPath ".venv\Scripts\Activate.ps1"

    if (Test-Path $venvPath) {
        # Start with venv activation
        Start-Process powershell -ArgumentList @(
            "-NoExit",
            "-Command",
            "Set-Location '$backendPath'; & '$venvPath'; Write-Host 'Backend starting on http://localhost:8001' -ForegroundColor Cyan; python -m uvicorn app.main:app --reload --port 8001 --host 0.0.0.0"
        )
    } else {
        # Start without venv (use global python)
        Start-Process powershell -ArgumentList @(
            "-NoExit",
            "-Command",
            "Set-Location '$backendPath'; Write-Host 'Backend starting on http://localhost:8001' -ForegroundColor Cyan; python -m uvicorn app.main:app --reload --port 8001 --host 0.0.0.0"
        )
    }

    Write-Host "  Backend window opened." -ForegroundColor Green
    Start-Sleep -Milliseconds 500
}

# -----------------------------------------
# Start Frontend (Vue/Vite)
# -----------------------------------------
if (-not $BackendOnly) {
    Write-Host "Starting Frontend (Vite on port 5174)..." -ForegroundColor Yellow

    $frontendPath = Join-Path $ProjectRoot "frontend"

    Start-Process powershell -ArgumentList @(
        "-NoExit",
        "-Command",
        "Set-Location '$frontendPath'; Write-Host 'Frontend starting on http://localhost:5174' -ForegroundColor Cyan; npm run dev"
    )

    Write-Host "  Frontend window opened." -ForegroundColor Green
    Start-Sleep -Milliseconds 500
}

# -----------------------------------------
# Start Docker Workers
# -----------------------------------------
if (-not $NoDocker -and -not $FrontendOnly -and -not $BackendOnly) {
    Write-Host "Starting Docker workers..." -ForegroundColor Yellow

    # Check if Docker is running
    $dockerRunning = docker info 2>$null
    if ($LASTEXITCODE -eq 0) {
        Push-Location $ProjectRoot
        docker-compose up -d 2>$null
        Pop-Location

        if ($LASTEXITCODE -eq 0) {
            Write-Host "  Docker workers started." -ForegroundColor Green
        } else {
            Write-Host "  Docker workers failed to start (check docker-compose.yml)" -ForegroundColor Red
        }
    } else {
        Write-Host "  Docker not running - skipping workers." -ForegroundColor DarkYellow
    }
}

# -----------------------------------------
# Start DXF Worker Loop (polls work_queue, runs FreeCAD jobs via docker exec)
# -----------------------------------------
if (-not $NoDocker -and -not $FrontendOnly -and -not $BackendOnly) {
    Write-Host "Starting DXF Worker Loop..." -ForegroundColor Yellow

    $workerPath = Join-Path $ProjectRoot "worker"

    Start-Process powershell -ArgumentList @(
        "-NoExit",
        "-Command",
        "Set-Location '$workerPath'; Write-Host 'DXF Worker Loop - polls work_queue for GENERATE_DXF/SVG jobs' -ForegroundColor Cyan; python worker_loop.py"
    )

    Write-Host "  Worker loop window opened." -ForegroundColor Green
    Start-Sleep -Milliseconds 500
}

# -----------------------------------------
# Start PDM-Upload Service
# -----------------------------------------
if (-not $NoUpload -and -not $FrontendOnly -and -not $BackendOnly) {
    Write-Host "Starting PDM-Upload Service..." -ForegroundColor Yellow

    if (Test-Path $PDMUploadBat) {
        Start-Process cmd -ArgumentList "/c", "`"$PDMUploadBat`"" -WindowStyle Normal
        Write-Host "  PDM-Upload window opened." -ForegroundColor Green
    } else {
        Write-Host "  PDM-Upload not found at: $PDMUploadBat" -ForegroundColor DarkYellow
    }
}

# -----------------------------------------
# Summary
# -----------------------------------------
Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  Development Environment Ready" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "  Frontend:  http://localhost:5174" -ForegroundColor White
Write-Host "  Backend:   http://localhost:8001" -ForegroundColor White
Write-Host "  API Docs:  http://localhost:8001/docs" -ForegroundColor White
Write-Host ""
Write-Host "  PDM-Upload: C:\PDM-Upload (file watcher)" -ForegroundColor White
Write-Host "  DXF Worker: worker\worker_loop.py (work_queue processor)" -ForegroundColor White
Write-Host ""
Write-Host "  Options:" -ForegroundColor Gray
Write-Host "    .\Start-Dev.ps1 -Stop          # Stop all services" -ForegroundColor Gray
Write-Host "    .\Start-Dev.ps1 -NoDocker      # Skip Docker workers" -ForegroundColor Gray
Write-Host "    .\Start-Dev.ps1 -NoUpload      # Skip PDM-Upload service" -ForegroundColor Gray
Write-Host "    .\Start-Dev.ps1 -FrontendOnly  # Only frontend" -ForegroundColor Gray
Write-Host "    .\Start-Dev.ps1 -BackendOnly   # Only backend" -ForegroundColor Gray
Write-Host ""
