<#
.SYNOPSIS
Installs and starts Machinist on Windows with Docker. Safe to run again.

.DESCRIPTION
Builds the image, writes the configuration, saves a GitHub token to .env, starts
Machinist, signs Claude Code in and creates a web sign-in token. It keeps what is
already set up and remembers your answers. If a run stops part way, the next run offers to
continue or to restart. See docs/docker.md.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1

.EXAMPLE
powershell -ExecutionPolicy Bypass -File scripts\install-windows.ps1 -Repo owner/name -Handle login
#>
param(
    # Repository jobs may work on, as owner/name. Asked for when missing.
    [string]$Repo,
    # GitHub login that owns the token. Asked for when missing.
    [string]$Handle,
    # Let Machinist merge low-risk pull requests by itself. Off unless you ask.
    [switch]$AutoMerge
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$envFile = Join-Path $root '.env'
# Remembers your answers and how far an install got. Git ignores it.
$stateFile = Join-Path $root '.machinist-install.json'
# Holds the last web sign-in token this script created. Git ignores it.
$tokenFile = Join-Path $root '.machinist-token'
$url = 'http://127.0.0.1:7331'

function Write-Step([string]$text) { Write-Host "`n==> $text" -ForegroundColor Cyan }

function Assert-Success([string]$message) {
    if ($LASTEXITCODE -ne 0) { throw $message }
}

# Prints the Docker server's OS, or nothing when Docker is not running.
function Get-DockerOS {
    # Windows PowerShell turns redirected stderr into errors, which Stop would throw.
    $ErrorActionPreference = 'Continue'
    $os = docker info --format '{{.OSType}}' 2>$null
    if ($LASTEXITCODE -eq 0) { "$os".Trim() }
}

function Start-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'Docker is not installed. Run "winget install Docker.DockerDesktop", restart Windows, open Docker Desktop once, then run this script again.'
    }
    $os = Get-DockerOS
    if (-not $os) {
        $desktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
        if (-not (Test-Path $desktop)) { throw 'Docker is not running. Start it, then run this script again.' }
        Write-Host 'Starting Docker Desktop. This can take a minute or two.'
        Start-Process $desktop
        $deadline = (Get-Date).AddMinutes(3)
        while (-not $os -and (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $os = Get-DockerOS
        }
        if (-not $os) { throw 'Docker did not start in 3 minutes. Open Docker Desktop, fix what it reports, then run this script again.' }
    }
    if ($os -ne 'linux') { throw 'Docker is running Windows containers. Choose "Switch to Linux containers" in the Docker Desktop tray menu, then run this script again.' }
}

function Read-Value([string]$prompt, [string]$pattern, [string]$hint) {
    while ($true) {
        $value = (Read-Host $prompt).Trim()
        if ($value -match $pattern) { return $value }
        Write-Host $hint -ForegroundColor Yellow
    }
}

function Get-InstallState {
    if (Test-Path $stateFile) {
        try { return Get-Content $stateFile -Raw | ConvertFrom-Json } catch { }
    }
    [pscustomobject]@{ repo = $null; handle = $null; autoMerge = $false; step = $null; done = $false }
}

function Save-InstallState($state) {
    [IO.File]::WriteAllText($stateFile, ($state | ConvertTo-Json))
}

# Offers to continue an install that stopped part way, or to start over.
# Returns the saved state to use: the old one when continuing, a blank one otherwise.
function Select-InstallState {
    $state = Get-InstallState
    if ($state.done -or -not $state.step) { return $state }
    Write-Host "A previous install stopped at: $($state.step)." -ForegroundColor Yellow
    if ($state.repo) { Write-Host "  Repository: $($state.repo)   Login: $($state.handle)" }
    while ($true) {
        $answer = (Read-Host 'Continue where it stopped, or restart and answer again? [C]ontinue / [R]estart').Trim().ToLower()
        if (-not $answer -or $answer -in 'c', 'continue') { return $state }
        if ($answer -in 'r', 'restart') {
            Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
            return Get-InstallState
        }
    }
}

# Records the step now running, so a stop can be resumed.
function Set-InstallStep($state, [string]$step) {
    $state.step = $step
    $state.done = $false
    Save-InstallState $state
}

function Test-GitHubTokenSaved {
    (Test-Path $envFile) -and [bool](Select-String -Path $envFile -Pattern '^\s*GH_TOKEN\s*=\s*\S' -Quiet)
}

function Save-GitHubToken {
    Write-Host 'Machinist needs a GitHub token to clone, push and open pull requests.'
    Write-Host 'Steps can read it, so prefer one limited to this repository:'
    Write-Host '  https://github.com/settings/personal-access-tokens/new'
    Write-Host '  Read and write: Contents, Issues, Pull requests. Read-only: Actions, Commit statuses.'
    $canUseGh = [bool](Get-Command gh -ErrorAction SilentlyContinue)
    $prompt = 'Paste the token (hidden)'
    if ($canUseGh) { $prompt += ', or press Enter to use your GitHub CLI login' }
    $secure = Read-Host $prompt -AsSecureString
    $token = (New-Object System.Net.NetworkCredential('', $secure)).Password.Trim()
    if (-not $token -and $canUseGh) {
        $token = "$(gh auth token)".Trim()
        Assert-Success 'The GitHub CLI has no login. Run "gh auth login", then run this script again.'
    }
    if ($token -notmatch '^\S+$') { throw 'No valid GitHub token given. Run this script again and paste one.' }

    $lines = @()
    if (Test-Path $envFile) { $lines = @(Get-Content $envFile | Where-Object { $_ -notmatch '^\s*GH_TOKEN\s*=' }) }
    # WriteAllLines writes UTF-8 with no byte order mark, which Compose needs.
    [IO.File]::WriteAllLines($envFile, [string[]]($lines + "GH_TOKEN=$token"))
    Write-Host 'Saved to .env, which Git ignores.'
}

function Install-Machinist {
    Write-Step 'Checking Docker'
    Start-Docker
    $state = Select-InstallState

    # Compose prefers a shell variable to .env, so an unrelated token would win.
    if ($env:GH_TOKEN) {
        Write-Host 'Ignoring GH_TOKEN from your shell. Machinist uses the one in .env.' -ForegroundColor Yellow
        $env:GH_TOKEN = $null
    }

    # Ask Compose where the configuration is, so MACHINIST_DIR in .env counts.
    $compose = (docker compose config --format json) -join "`n"
    Assert-Success 'Docker Compose could not read compose.yaml. Update Docker Desktop, then run this script again.'
    $runnerFile = (($compose | ConvertFrom-Json).services.runner.volumes | Where-Object { $_.target -eq '/srv/machinist/runner.yaml' }).source
    $directory = Split-Path -Parent $runnerFile
    $configFile = Join-Path $directory 'config.yaml'
    $isNew = -not (Test-Path $configFile)

    if ($isNew) {
        # Explicit parameters win, then saved answers, then a prompt.
        if (-not $Repo) { $Repo = $state.repo }
        if (-not $Handle) { $Handle = $state.handle }
        if (-not $AutoMerge -and $state.autoMerge) { $AutoMerge = [switch]$true }
        $repoPattern = '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
        $handlePattern = '^[A-Za-z0-9][A-Za-z0-9_.-]*$'
        if (-not $Repo) { $Repo = Read-Value 'GitHub repository to work on (owner/name)' $repoPattern 'Use the form owner/name, such as octocat/hello-world.' }
        if (-not $Handle) { $Handle = Read-Value 'Your GitHub login' $handlePattern 'Use your GitHub login, without @.' }
        if ($Repo -notmatch $repoPattern) { throw "-Repo '$Repo' must be owner/name." }
        if ($Handle -notmatch $handlePattern) { throw "-Handle '$Handle' must be a GitHub login." }
        $state.repo = $Repo
        $state.handle = $Handle
        $state.autoMerge = [bool]$AutoMerge
        Set-InstallStep $state 'saving your answers'
    }
    if (-not (Test-GitHubTokenSaved)) {
        Write-Step 'Saving the GitHub token'
        Set-InstallStep $state 'saving the GitHub token'
        Save-GitHubToken
    }

    Write-Step 'Building the image (several minutes the first time)'
    Set-InstallStep $state 'building the image'
    docker compose build
    Assert-Success 'The image did not build. Read the error above, then run this script again.'

    Write-Step "Writing the configuration to $directory"
    Set-InstallStep $state 'writing the configuration'
    # setup keeps files that exist, and replaces a lost runner token.
    $setup = @()
    if ($isNew) { $setup = @('--repo', $Repo, '--handle', $Handle, '--login') }
    docker compose run --rm setup @setup
    Assert-Success 'Setup failed. Read the error above, then run this script again.'
    if ($isNew -and -not $AutoMerge) {
        $text = [IO.File]::ReadAllText($configFile)
        [IO.File]::WriteAllText($configFile, ($text -replace '(?m)^  auto_merge: true', '  auto_merge: false'))
        Write-Host 'Automatic merging is off, so you review every pull request.'
    }
    if (-not $isNew) { Write-Host 'Kept your existing configuration.' }

    Write-Step 'Starting Machinist'
    Set-InstallStep $state 'starting Machinist'
    docker compose up -d --wait
    Assert-Success 'Machinist did not start. Run "docker compose logs --tail 50" to see why.'

    $claude = 'not needed (the runner does not use a Claude login)'
    if (Select-String -Path $runnerFile -Pattern '^login:\s*true' -Quiet) {
        Write-Step 'Checking the Claude login'
        $status = (docker compose exec -T runner claude auth status) -join "`n"
        if ($status -match '"loggedIn":\s*true') {
            Write-Host 'Claude Code is signed in.'
            $claude = 'signed in'
        } else {
            Write-Host 'Open the link below, sign in, and paste the code back here if it gives you one.'
            docker compose exec runner claude auth login
            Assert-Success 'The Claude login did not finish. Run this script again to retry.'
            $claude = 'signed in just now'
        }
    }

    $access = 'not checked'
    if (-not $Repo) {
        $match = Select-String -Path $configFile -Pattern '^\s+repositories:\s*\[\s*([^\],\s]+)' | Select-Object -First 1
        if ($match) { $Repo = $match.Matches[0].Groups[1].Value }
    }
    if ($Repo) {
        Write-Step "Checking access to $Repo"
        docker compose exec -T runner machinist runner check --repo $Repo
        Assert-Success "The runner cannot reach $Repo. Check the name and GH_TOKEN in .env, then run this script again."
        $access = "can reach $Repo"
    }

    Write-Step 'Creating your sign-in token'
    $tokens = docker compose exec -T control-plane machinist token list
    Assert-Success 'Could not list tokens. Run "docker compose logs control-plane" to see why.'
    $create = $true
    $signIn = 'created now'
    if ($tokens -match '\s(operator|any)\s.*\s-\s*$') {
        Write-Host 'You already have a sign-in token. Machinist shows a token only once, so it cannot show it again.'
        $create = (Read-Host 'Create another one? [y/N]').Trim() -match '^(y|yes)$'
        $signIn = 'kept your existing token'
    }
    if ($create) {
        # A second token needs a new name.
        $name = 'admin'
        if ($tokens -match '(?m)^\s*admin\s') { $name = 'admin-' + (Get-Date -Format 'yyyyMMdd-HHmmss') }
        $token = (docker compose exec -T control-plane machinist token create $name) -join "`n"
        Assert-Success 'Could not create a token. To retry: docker compose exec control-plane machinist token create <new-name>'
        $token = $token.Trim()
        [IO.File]::WriteAllText($tokenFile, "$token`n")
        Write-Host 'Copy this token now. It is also saved to .machinist-token, which Git ignores:'
        Write-Host "`n  $token" -ForegroundColor Green
        Write-Host '  To make another: docker compose exec control-plane machinist token create <new-name>'
    } else {
        Write-Host 'To make another later:'
        Write-Host '  docker compose exec control-plane machinist token create <new-name>'
    }

    $state.step = $null
    $state.done = $true
    Save-InstallState $state

    Write-Host "`nMachinist is running. Open $url and paste your mch_ token." -ForegroundColor Green
    Write-Host "  Claude Code : $claude"
    Write-Host "  GitHub      : $access"
    Write-Host "  Sign-in     : $signIn"
    if (Test-Path $tokenFile) { Write-Host "  Token file  : $tokenFile" }
    Write-Host "Settings: $directory"
    Write-Host 'Stop: docker compose down    Start: docker compose up -d'
}

Push-Location $root
try {
    Install-Machinist
} catch {
    Write-Host "`nInstall stopped: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
} finally {
    Pop-Location
}
