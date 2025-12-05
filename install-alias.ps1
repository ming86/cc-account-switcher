#Requires -Version 5.1

<#
.SYNOPSIS
    Installs 'ccs' alias for Claude Code Account Switcher

.DESCRIPTION
    Automatically adds the 'ccs' function to your PowerShell profile for easy access.
    After installation, you can use: ccs list, ccs switch, ccs switch-to 2, etc.

.EXAMPLE
    .\install-alias.ps1
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

# Get the current script directory
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$CCSwitchPath = Join-Path $ScriptDir "ccswitch.ps1"

# Verify ccswitch.ps1 exists
if (-not (Test-Path $CCSwitchPath)) {
    Write-Host "Error: ccswitch.ps1 not found in $ScriptDir" -ForegroundColor Red
    exit 1
}

# Function to add to profile
$FunctionCode = @"

# Claude Code Account Switcher Alias
# Added by install-alias.ps1 on $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")
function ccs {
    <#
    .SYNOPSIS
        Quick alias for Claude Code Account Switcher

    .EXAMPLE
        ccs list
        ccs switch
        ccs switch-to 2
        ccs switch-to "user@example.com"
        ccs add-account
        ccs remove-account "user@example.com"
    #>
    param(
        [Parameter(Position=0)]
        [string]`$cmd,

        [Parameter(Position=1)]
        [string]`$id
    )

    `$scriptPath = "$CCSwitchPath"

    if (-not `$cmd) {
        & `$scriptPath -Command help
        return
    }

    if (`$id) {
        & `$scriptPath -Command `$cmd -Identifier `$id
    } else {
        & `$scriptPath -Command `$cmd
    }
}

# Autocomplete for ccs command
Register-ArgumentCompleter -CommandName ccs -ParameterName cmd -ScriptBlock {
    param(`$commandName, `$parameterName, `$wordToComplete, `$commandAst, `$fakeBoundParameters)

    @('add-account', 'remove-account', 'list', 'switch', 'switch-to', 'help') | Where-Object {
        `$_ -like "`$wordToComplete*"
    } | ForEach-Object {
        [System.Management.Automation.CompletionResult]::new(`$_, `$_, 'ParameterValue', `$_)
    }
}
"@

Write-Host "`n=== Claude Code Account Switcher - Alias Installer ===" -ForegroundColor Cyan
Write-Host ""

# Check if profile exists
if (-not (Test-Path $PROFILE)) {
    Write-Host "PowerShell profile not found. Creating: $PROFILE" -ForegroundColor Yellow

    $ProfileDir = Split-Path -Parent $PROFILE
    if (-not (Test-Path $ProfileDir)) {
        New-Item -ItemType Directory -Path $ProfileDir -Force | Out-Null
    }

    New-Item -ItemType File -Path $PROFILE -Force | Out-Null
    Write-Host "Created new profile: $PROFILE" -ForegroundColor Green
}

# Check if function already exists
$ProfileContent = Get-Content $PROFILE -Raw -ErrorAction SilentlyContinue

if ($ProfileContent -match 'function ccs\s*\{') {
    Write-Host "The 'ccs' function already exists in your profile." -ForegroundColor Yellow
    $response = Read-Host "Do you want to update it? [y/N]"

    if ($response -ne 'y' -and $response -ne 'Y') {
        Write-Host "Installation cancelled." -ForegroundColor Yellow
        exit 0
    }

    # Remove old function
    Write-Host "Removing old 'ccs' function..." -ForegroundColor Yellow

    # Use regex to remove the old function and related comments
    $Pattern = '(?ms)# Claude Code Account Switcher Alias.*?^}\s*$.*?^}\s*$'
    $ProfileContent = $ProfileContent -replace $Pattern, ''

    # Clean up extra blank lines
    $ProfileContent = $ProfileContent -replace '(\r?\n){3,}', "`n`n"

    Set-Content -Path $PROFILE -Value $ProfileContent.TrimEnd()
    Write-Host "Removed old function." -ForegroundColor Green
}

# Add function to profile
Write-Host "Adding 'ccs' function to profile..." -ForegroundColor Cyan
Add-Content -Path $PROFILE -Value $FunctionCode

Write-Host ""
Write-Host "=== Installation Complete! ===" -ForegroundColor Green
Write-Host ""
Write-Host "The 'ccs' alias has been added to your PowerShell profile." -ForegroundColor Green
Write-Host "Profile location: $PROFILE" -ForegroundColor Gray
Write-Host ""
Write-Host "To start using it, run one of the following:" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Option 1: Reload your profile in current session" -ForegroundColor Cyan
Write-Host "    . `$PROFILE" -ForegroundColor White
Write-Host ""
Write-Host "  Option 2: Restart PowerShell" -ForegroundColor Cyan
Write-Host ""
Write-Host "Usage examples:" -ForegroundColor Yellow
Write-Host "  ccs help              - Show help" -ForegroundColor White
Write-Host "  ccs list              - List accounts" -ForegroundColor White
Write-Host "  ccs add-account       - Add current account" -ForegroundColor White
Write-Host "  ccs switch            - Switch to next account" -ForegroundColor White
Write-Host "  ccs switch-to 2       - Switch to account 2" -ForegroundColor White
Write-Host "  ccs switch-to user@email.com - Switch by email" -ForegroundColor White
Write-Host ""

# Ask if user wants to reload profile now
$reload = Read-Host "Do you want to reload the profile now? [Y/n]"

if ($reload -ne 'n' -and $reload -ne 'N') {
    Write-Host ""
    Write-Host "Reloading profile..." -ForegroundColor Cyan

    try {
        . $PROFILE
        Write-Host "Profile reloaded successfully!" -ForegroundColor Green
        Write-Host ""
        Write-Host "Try it now: ccs help" -ForegroundColor Yellow
    }
    catch {
        Write-Host "Warning: Could not reload profile automatically." -ForegroundColor Yellow
        Write-Host "Please restart PowerShell or run: . `$PROFILE" -ForegroundColor Yellow
    }
} else {
    Write-Host ""
    Write-Host "Remember to reload your profile before using 'ccs':" -ForegroundColor Yellow
    Write-Host "  . `$PROFILE" -ForegroundColor White
    Write-Host ""
}
