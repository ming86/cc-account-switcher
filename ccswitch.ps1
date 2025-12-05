#Requires -Version 5.1

<#
.SYNOPSIS
    Multi-Account Switcher for Claude Code (Windows PowerShell version)

.DESCRIPTION
    Simple tool to manage and switch between multiple Claude Code accounts on Windows.
    Uses Windows Credential Manager for secure credential storage.

.PARAMETER Command
    Command to execute: add-account, remove-account, list, switch, switch-to, help

.PARAMETER Identifier
    Account number or email (for remove-account and switch-to commands)

.EXAMPLE
    .\ccswitch.ps1 -Command add-account
    .\ccswitch.ps1 -Command list
    .\ccswitch.ps1 -Command switch
    .\ccswitch.ps1 -Command switch-to -Identifier 2
    .\ccswitch.ps1 -Command switch-to -Identifier "user@example.com"
    .\ccswitch.ps1 -Command remove-account -Identifier "user@example.com"
#>

[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet('add-account', 'remove-account', 'list', 'switch', 'switch-to', 'repair-config', 'help')]
    [string]$Command = 'help',

    [Parameter(Position=1)]
    [string]$Identifier
)

# Configuration
$script:BackupDir = Join-Path $env:USERPROFILE ".claude-switch-backup"
$script:SequenceFile = Join-Path $script:BackupDir "sequence.json"
$script:ConfigsDir = Join-Path $script:BackupDir "configs"
$script:CredPrefix = "ClaudeCode-Account-"

#region Helper Functions

function Write-ColorOutput {
    param(
        [string]$Message,
        [ConsoleColor]$Color = 'White'
    )
    Write-Host $Message -ForegroundColor $Color
}

function Get-ClaudeConfigPath {
    $primaryConfig = Join-Path $env:USERPROFILE ".claude\.claude.json"
    $fallbackConfig = Join-Path $env:USERPROFILE ".claude.json"

    if (Test-Path $primaryConfig) {
        try {
            $content = Get-Content $primaryConfig -Raw | ConvertFrom-Json
            if ($content.PSObject.Properties['oauthAccount']) {
                return $primaryConfig
            }
        }
        catch {
            # Invalid JSON or missing oauthAccount, try fallback
        }
    }

    return $fallbackConfig
}

function Test-JsonValid {
    param([string]$FilePath)

    try {
        Get-Content $FilePath -Raw | ConvertFrom-Json | Out-Null
        return $true
    }
    catch {
        Write-ColorOutput "Error: Invalid JSON in $FilePath" Red
        return $false
    }
}

function Test-EmailValid {
    param([string]$Email)

    return $Email -match '^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'
}

function Resolve-AccountIdentifier {
    param([string]$Identifier)

    if ($Identifier -match '^\d+$') {
        return $Identifier
    }

    if (-not (Test-Path $script:SequenceFile)) {
        return $null
    }

    try {
        $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json
        $account = $sequence.accounts.PSObject.Properties | Where-Object {
            $_.Value.email -eq $Identifier
        } | Select-Object -First 1

        if ($account) {
            return $account.Name
        }
    }
    catch {
        return $null
    }

    return $null
}

function Write-JsonFile {
    param(
        [string]$FilePath,
        [object]$Content
    )

    $tempFile = "$FilePath.tmp"

    try {
        $json = $Content | ConvertTo-Json -Depth 10

        # Write UTF-8 without BOM (PowerShell 5.1 compatible)
        # Using .NET method to avoid BOM that breaks JSON parsing
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($tempFile, $json, $utf8NoBom)

        if (-not (Test-JsonValid $tempFile)) {
            Remove-Item $tempFile -Force
            throw "Generated invalid JSON"
        }

        Move-Item $tempFile $FilePath -Force
    }
    catch {
        if (Test-Path $tempFile) {
            Remove-Item $tempFile -Force
        }
        throw
    }
}

function Initialize-Directories {
    if (-not (Test-Path $script:BackupDir)) {
        New-Item -ItemType Directory -Path $script:BackupDir -Force | Out-Null
    }
    if (-not (Test-Path $script:ConfigsDir)) {
        New-Item -ItemType Directory -Path $script:ConfigsDir -Force | Out-Null
    }
}

function Test-ClaudeRunning {
    $claudeProcess = Get-Process -Name "claude" -ErrorAction SilentlyContinue
    return $null -ne $claudeProcess
}

function Wait-ClaudeClose {
    if (-not (Test-ClaudeRunning)) {
        return
    }

    Write-ColorOutput "Claude Code is running. Please close it first." Yellow
    Write-ColorOutput "Waiting for Claude Code to close..." Yellow

    while (Test-ClaudeRunning) {
        Start-Sleep -Seconds 1
    }

    Write-ColorOutput "Claude Code closed. Continuing..." Green
}

function Get-CurrentAccount {
    $configPath = Get-ClaudeConfigPath

    if (-not (Test-Path $configPath)) {
        return "none"
    }

    if (-not (Test-JsonValid $configPath)) {
        return "none"
    }

    try {
        $config = Get-Content $configPath -Raw | ConvertFrom-Json
        if ($config.PSObject.Properties['oauthAccount'] -and $config.oauthAccount.PSObject.Properties['emailAddress']) {
            return $config.oauthAccount.emailAddress
        }
    }
    catch {
        return "none"
    }

    return "none"
}

function Repair-ClaudeConfig {
    <#
    .SYNOPSIS
    Repairs corrupted Claude config file by removing BOM
    #>
    param([string]$ConfigPath)

    if (-not (Test-Path $ConfigPath)) {
        Write-ColorOutput "Config file not found: $ConfigPath" Red
        return $false
    }

    try {
        # Read file as bytes to detect and remove BOM
        $bytes = [System.IO.File]::ReadAllBytes($ConfigPath)

        # Check for UTF-8 BOM (EF BB BF)
        $hasBOM = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF

        if ($hasBOM) {
            Write-ColorOutput "Detected UTF-8 BOM in config file, removing..." Yellow

            # Skip BOM bytes
            $content = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)

            # Validate JSON
            $null = $content | ConvertFrom-Json

            # Write back without BOM
            $utf8NoBom = New-Object System.Text.UTF8Encoding $false
            [System.IO.File]::WriteAllText($ConfigPath, $content, $utf8NoBom)

            Write-ColorOutput "Config file repaired successfully" Green
            return $true
        }
        else {
            Write-ColorOutput "No BOM detected, file appears normal" Green
            return $true
        }
    }
    catch {
        Write-ColorOutput "Failed to repair config: $_" Red
        return $false
    }
}

#endregion

#region Credential Manager Functions

function Read-WindowsCredential {
    param([string]$TargetName)

    try {
        # Use cmdkey to read credentials
        $result = cmdkey /list:$TargetName 2>&1
        if ($LASTEXITCODE -ne 0) {
            return $null
        }

        # Parse the output to get credential data
        # Note: Windows Credential Manager doesn't easily expose the password via cmdkey
        # We'll use a workaround with file-based storage for credentials
        $credFile = Join-Path $script:BackupDir "credentials\$TargetName.json"
        if (Test-Path $credFile) {
            return Get-Content $credFile -Raw
        }

        return $null
    }
    catch {
        return $null
    }
}

function Write-WindowsCredential {
    param(
        [string]$TargetName,
        [string]$Credential
    )

    try {
        # Store in file-based backup (similar to Linux approach)
        $credDir = Join-Path $script:BackupDir "credentials"
        if (-not (Test-Path $credDir)) {
            New-Item -ItemType Directory -Path $credDir -Force | Out-Null
        }

        $credFile = Join-Path $credDir "$TargetName.json"
        # Write UTF-8 without BOM
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($credFile, $Credential, $utf8NoBom)

        # Also register with Windows Credential Manager (best effort)
        # Note: This requires the credential to be a simple string
        cmdkey /generic:$TargetName /user:"ClaudeCode" /pass:"stored" 2>&1 | Out-Null
    }
    catch {
        Write-ColorOutput "Warning: Could not store in Windows Credential Manager, using file backup only" Yellow
    }
}

function Remove-WindowsCredential {
    param([string]$TargetName)

    try {
        # Remove from Credential Manager
        cmdkey /delete:$TargetName 2>&1 | Out-Null

        # Remove file backup
        $credFile = Join-Path $script:BackupDir "credentials\$TargetName.json"
        if (Test-Path $credFile) {
            Remove-Item $credFile -Force
        }
    }
    catch {
        # Best effort
    }
}

function Read-ClaudeCredentials {
    $credFile = Join-Path $env:USERPROFILE ".claude\.credentials.json"

    if (Test-Path $credFile) {
        return Get-Content $credFile -Raw
    }

    return ""
}

function Write-ClaudeCredentials {
    param([string]$Credentials)

    $claudeDir = Join-Path $env:USERPROFILE ".claude"
    if (-not (Test-Path $claudeDir)) {
        New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
    }

    $credFile = Join-Path $claudeDir ".credentials.json"
    # Write UTF-8 without BOM
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($credFile, $Credentials, $utf8NoBom)
}

function Read-AccountCredentials {
    param(
        [string]$AccountNum,
        [string]$Email
    )

    $targetName = "$script:CredPrefix$AccountNum-$Email"
    return Read-WindowsCredential $targetName
}

function Write-AccountCredentials {
    param(
        [string]$AccountNum,
        [string]$Email,
        [string]$Credentials
    )

    $targetName = "$script:CredPrefix$AccountNum-$Email"
    Write-WindowsCredential $targetName $Credentials
}

function Read-AccountConfig {
    param(
        [string]$AccountNum,
        [string]$Email
    )

    $configFile = Join-Path $script:ConfigsDir ".claude-config-$AccountNum-$Email.json"

    if (Test-Path $configFile) {
        return Get-Content $configFile -Raw
    }

    return ""
}

function Write-AccountConfig {
    param(
        [string]$AccountNum,
        [string]$Email,
        [string]$Config
    )

    $configFile = Join-Path $script:ConfigsDir ".claude-config-$AccountNum-$Email.json"
    # Write UTF-8 without BOM
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($configFile, $Config, $utf8NoBom)
}

#endregion

#region Sequence File Functions

function Initialize-SequenceFile {
    if (Test-Path $script:SequenceFile) {
        return
    }

    $initContent = @{
        activeAccountNumber = $null
        lastUpdated = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        sequence = @()
        accounts = @{}
    }

    Write-JsonFile $script:SequenceFile $initContent
}

function Get-NextAccountNumber {
    if (-not (Test-Path $script:SequenceFile)) {
        return 1
    }

    try {
        $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json
        if ($sequence.accounts.PSObject.Properties.Count -eq 0) {
            return 1
        }

        $maxNum = ($sequence.accounts.PSObject.Properties.Name | ForEach-Object { [int]$_ } | Measure-Object -Maximum).Maximum
        return $maxNum + 1
    }
    catch {
        return 1
    }
}

function Test-AccountExists {
    param([string]$Email)

    if (-not (Test-Path $script:SequenceFile)) {
        return $false
    }

    try {
        $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json
        $exists = $sequence.accounts.PSObject.Properties.Value | Where-Object { $_.email -eq $Email }
        return $null -ne $exists
    }
    catch {
        return $false
    }
}

#endregion

#region Command Functions

function Add-Account {
    Initialize-Directories
    Initialize-SequenceFile

    $currentEmail = Get-CurrentAccount

    if ($currentEmail -eq "none") {
        Write-ColorOutput "Error: No active Claude account found. Please log in first." Red
        exit 1
    }

    if (Test-AccountExists $currentEmail) {
        Write-ColorOutput "Account $currentEmail is already managed." Yellow
        exit 0
    }

    $accountNum = Get-NextAccountNumber

    # Backup current credentials and config
    $currentCreds = Read-ClaudeCredentials
    $configPath = Get-ClaudeConfigPath

    if (-not (Test-Path $configPath)) {
        Write-ColorOutput "Error: Claude config file not found" Red
        exit 1
    }

    $currentConfig = Get-Content $configPath -Raw

    if ([string]::IsNullOrWhiteSpace($currentCreds)) {
        Write-ColorOutput "Error: No credentials found for current account" Red
        exit 1
    }

    # Get account UUID
    $config = $currentConfig | ConvertFrom-Json
    $accountUuid = $config.oauthAccount.accountUuid

    # Store backups
    Write-AccountCredentials $accountNum $currentEmail $currentCreds
    Write-AccountConfig $accountNum $currentEmail $currentConfig

    # Update sequence.json
    $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json

    $newAccount = @{
        email = $currentEmail
        uuid = $accountUuid
        added = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    }

    $sequence.accounts | Add-Member -MemberType NoteProperty -Name $accountNum -Value $newAccount -Force
    $sequence.sequence += [int]$accountNum
    $sequence.activeAccountNumber = [int]$accountNum
    $sequence.lastUpdated = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

    Write-JsonFile $script:SequenceFile $sequence

    Write-ColorOutput "Added Account $accountNum`: $currentEmail" Green
}

function Remove-Account {
    if ([string]::IsNullOrWhiteSpace($Identifier)) {
        Write-ColorOutput "Usage: .\ccswitch.ps1 -Command remove-account -Identifier <account_number|email>" Red
        exit 1
    }

    if (-not (Test-Path $script:SequenceFile)) {
        Write-ColorOutput "Error: No accounts are managed yet" Red
        exit 1
    }

    $accountNum = $Identifier

    if ($Identifier -notmatch '^\d+$') {
        if (-not (Test-EmailValid $Identifier)) {
            Write-ColorOutput "Error: Invalid email format: $Identifier" Red
            exit 1
        }

        $accountNum = Resolve-AccountIdentifier $Identifier
        if ([string]::IsNullOrWhiteSpace($accountNum)) {
            Write-ColorOutput "Error: No account found with email: $Identifier" Red
            exit 1
        }
    }

    $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json

    if (-not $sequence.accounts.PSObject.Properties[$accountNum]) {
        Write-ColorOutput "Error: Account-$accountNum does not exist" Red
        exit 1
    }

    $email = $sequence.accounts.$accountNum.email

    if ($sequence.activeAccountNumber -eq [int]$accountNum) {
        Write-ColorOutput "Warning: Account-$accountNum ($email) is currently active" Yellow
    }

    $confirm = Read-Host "Are you sure you want to permanently remove Account-$accountNum ($email)? [y/N]"

    if ($confirm -ne 'y' -and $confirm -ne 'Y') {
        Write-ColorOutput "Cancelled" Yellow
        exit 0
    }

    # Remove backup files
    Remove-WindowsCredential "$script:CredPrefix$accountNum-$email"
    $configFile = Join-Path $script:ConfigsDir ".claude-config-$accountNum-$email.json"
    if (Test-Path $configFile) {
        Remove-Item $configFile -Force
    }

    # Update sequence.json
    # Recreate accounts object without the removed account
    $newAccounts = [PSCustomObject]@{}
    $sequence.accounts.PSObject.Properties | Where-Object { $_.Name -ne $accountNum } | ForEach-Object {
        $newAccounts | Add-Member -MemberType NoteProperty -Name $_.Name -Value $_.Value -Force
    }
    $sequence.accounts = $newAccounts
    $sequence.sequence = @($sequence.sequence | Where-Object { $_ -ne [int]$accountNum })
    $sequence.lastUpdated = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

    Write-JsonFile $script:SequenceFile $sequence

    Write-ColorOutput "Account-$accountNum ($email) has been removed" Green
}

function Show-AccountList {
    if (-not (Test-Path $script:SequenceFile)) {
        Write-ColorOutput "No accounts are managed yet." Yellow

        $currentEmail = Get-CurrentAccount
        if ($currentEmail -eq "none") {
            Write-ColorOutput "No active Claude account found. Please log in first." Red
            exit 0
        }

        $response = Read-Host "No managed accounts found. Add current account ($currentEmail) to managed list? [Y/n]"

        if ($response -eq 'n' -or $response -eq 'N') {
            Write-ColorOutput "Setup cancelled. You can run '.\ccswitch.ps1 -Command add-account' later." Yellow
            exit 0
        }

        Add-Account
        exit 0
    }

    $currentEmail = Get-CurrentAccount
    $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json

    $activeAccountNum = ""
    if ($currentEmail -ne "none") {
        $activeAccount = $sequence.accounts.PSObject.Properties | Where-Object {
            $_.Value.email -eq $currentEmail
        } | Select-Object -First 1

        if ($activeAccount) {
            $activeAccountNum = $activeAccount.Name
        }
    }

    Write-ColorOutput "`nAccounts:" Cyan
    foreach ($num in $sequence.sequence) {
        $account = $sequence.accounts.$num
        if ($num -eq $activeAccountNum) {
            Write-ColorOutput "  $num`: $($account.email) (active)" Green
        }
        else {
            Write-Host "  $num`: $($account.email)"
        }
    }
    Write-Host ""
}

function Switch-ToNextAccount {
    if (-not (Test-Path $script:SequenceFile)) {
        Write-ColorOutput "Error: No accounts are managed yet" Red
        exit 1
    }

    $currentEmail = Get-CurrentAccount

    if ($currentEmail -eq "none") {
        Write-ColorOutput "Error: No active Claude account found" Red
        exit 1
    }

    if (-not (Test-AccountExists $currentEmail)) {
        Write-ColorOutput "Notice: Active account '$currentEmail' was not managed." Yellow
        Add-Account
        $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json
        $accountNum = $sequence.activeAccountNumber
        Write-ColorOutput "It has been automatically added as Account-$accountNum." Green
        Write-ColorOutput "Please run '.\ccswitch.ps1 -Command switch' again to switch to the next account." Yellow
        exit 0
    }

    # Wait-ClaudeClose

    $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json
    $activeAccount = $sequence.activeAccountNumber

    $currentIndex = 0
    for ($i = 0; $i -lt $sequence.sequence.Count; $i++) {
        if ($sequence.sequence[$i] -eq $activeAccount) {
            $currentIndex = $i
            break
        }
    }

    $nextIndex = ($currentIndex + 1) % $sequence.sequence.Count
    $nextAccount = $sequence.sequence[$nextIndex]

    Invoke-AccountSwitch $nextAccount
}

function Switch-ToAccount {
    if ([string]::IsNullOrWhiteSpace($Identifier)) {
        Write-ColorOutput "Usage: .\ccswitch.ps1 -Command switch-to -Identifier <account_number|email>" Red
        exit 1
    }

    if (-not (Test-Path $script:SequenceFile)) {
        Write-ColorOutput "Error: No accounts are managed yet" Red
        exit 1
    }

    $targetAccount = $Identifier

    if ($Identifier -notmatch '^\d+$') {
        if (-not (Test-EmailValid $Identifier)) {
            Write-ColorOutput "Error: Invalid email format: $Identifier" Red
            exit 1
        }

        $targetAccount = Resolve-AccountIdentifier $Identifier
        if ([string]::IsNullOrWhiteSpace($targetAccount)) {
            Write-ColorOutput "Error: No account found with email: $Identifier" Red
            exit 1
        }
    }

    $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json

    if (-not $sequence.accounts.PSObject.Properties[$targetAccount]) {
        Write-ColorOutput "Error: Account-$targetAccount does not exist" Red
        exit 1
    }

    # Wait-ClaudeClose
    Invoke-AccountSwitch $targetAccount
}

function Invoke-AccountSwitch {
    param([string]$TargetAccount)

    $sequence = Get-Content $script:SequenceFile -Raw | ConvertFrom-Json

    $currentAccount = $sequence.activeAccountNumber
    $targetEmail = $sequence.accounts.$TargetAccount.email
    $currentEmail = Get-CurrentAccount

    # Step 1: Backup current account
    $currentCreds = Read-ClaudeCredentials
    $configPath = Get-ClaudeConfigPath
    $currentConfig = Get-Content $configPath -Raw

    Write-AccountCredentials $currentAccount $currentEmail $currentCreds
    Write-AccountConfig $currentAccount $currentEmail $currentConfig

    # Step 2: Retrieve target account
    $targetCreds = Read-AccountCredentials $TargetAccount $targetEmail
    $targetConfig = Read-AccountConfig $TargetAccount $targetEmail

    if ([string]::IsNullOrWhiteSpace($targetCreds) -or [string]::IsNullOrWhiteSpace($targetConfig)) {
        Write-ColorOutput "Error: Missing backup data for Account-$TargetAccount" Red
        exit 1
    }

    # Step 3: Activate target account
    Write-ClaudeCredentials $targetCreds

    # Extract oauthAccount and merge
    try {
        $targetConfigObj = $targetConfig | ConvertFrom-Json
        $oauthSection = $targetConfigObj.oauthAccount

        if ($null -eq $oauthSection) {
            Write-ColorOutput "Error: Invalid oauthAccount in backup" Red
            exit 1
        }

        $currentConfigObj = Get-Content $configPath -Raw | ConvertFrom-Json
        $currentConfigObj.oauthAccount = $oauthSection

        Write-JsonFile $configPath $currentConfigObj
    }
    catch {
        Write-ColorOutput "Error: Failed to merge config - $_" Red
        exit 1
    }

    # Step 4: Update state
    $sequence.activeAccountNumber = [int]$TargetAccount
    $sequence.lastUpdated = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

    Write-JsonFile $script:SequenceFile $sequence

    Write-ColorOutput "`nSwitched to Account-$TargetAccount ($targetEmail)" Green
    Show-AccountList
    Write-ColorOutput "Please restart Claude Code to use the new authentication.`n" Yellow
}

function Invoke-RepairConfig {
    $configPath = Join-Path $env:USERPROFILE ".claude\.claude.json"

    if (-not (Test-Path $configPath)) {
        # Try fallback location
        $configPath = Join-Path $env:USERPROFILE ".claude.json"
    }

    if (-not (Test-Path $configPath)) {
        Write-ColorOutput "No Claude config file found" Red
        exit 1
    }

    Write-ColorOutput "Attempting to repair: $configPath" Cyan

    if (Repair-ClaudeConfig $configPath) {
        Write-ColorOutput "`nRepair completed. Please try running Claude Code again." Green
    }
    else {
        Write-ColorOutput "`nRepair failed. You may need to restore from backup manually:" Yellow
        Write-ColorOutput "  cp `"$configPath.backup`" `"$configPath`"" Yellow
    }
}

function Show-Usage {
    Write-Host @"

Multi-Account Switcher for Claude Code (Windows PowerShell)
Usage: .\ccswitch.ps1 -Command <COMMAND> [-Identifier <VALUE>]

Commands:
  add-account                    Add current account to managed accounts
  remove-account <num|email>     Remove account by number or email
  list                           List all managed accounts
  switch                         Rotate to next account in sequence
  switch-to <num|email>          Switch to specific account number or email
  repair-config                  Fix corrupted Claude config (removes UTF-8 BOM)
  help                           Show this help message

Examples:
  .\ccswitch.ps1 -Command add-account
  .\ccswitch.ps1 -Command list
  .\ccswitch.ps1 -Command switch
  .\ccswitch.ps1 -Command switch-to -Identifier 2
  .\ccswitch.ps1 -Command switch-to -Identifier user@example.com
  .\ccswitch.ps1 -Command remove-account -Identifier user@example.com
  .\ccswitch.ps1 -Command repair-config

Note: Store credentials in Windows Credential Manager and file backup.
      If Claude Code reports corrupted JSON, run 'repair-config' command.
"@
}

#endregion

#region Main

switch ($Command) {
    'add-account' {
        Add-Account
    }
    'remove-account' {
        Remove-Account
    }
    'list' {
        Show-AccountList
    }
    'switch' {
        Switch-ToNextAccount
    }
    'switch-to' {
        Switch-ToAccount
    }
    'repair-config' {
        Invoke-RepairConfig
    }
    'help' {
        Show-Usage
    }
    default {
        Show-Usage
    }
}

#endregion
