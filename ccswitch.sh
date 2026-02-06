#!/usr/bin/env bash

# Multi-Account Switcher for Claude Code
# Simple tool to manage and switch between multiple Claude Code accounts

set -euo pipefail
umask 077

# Global for resolved jq path (set in check_dependencies)
JQ_CMD=""

# Cache variables for performance
_CACHED_PLATFORM=""
_CACHED_CONFIG_PATH=""

# Configuration
readonly BACKUP_DIR="$HOME/.claude-switch-backup"
readonly SEQUENCE_FILE="$BACKUP_DIR/sequence.json"
readonly SWITCH_LOCKFILE="$BACKUP_DIR/.switch-in-progress"

# Container detection
is_running_in_container() {
    # Check for Docker environment file
    if [[ -f /.dockerenv ]]; then
        return 0
    fi

    # Check cgroup for container indicators
    if [[ -f /proc/1/cgroup ]] && grep -q 'docker\|lxc\|containerd\|kubepods' /proc/1/cgroup 2>/dev/null; then
        return 0
    fi

    # Check mount info for container filesystems
    if [[ -f /proc/self/mountinfo ]] && grep -q 'docker\|overlay' /proc/self/mountinfo 2>/dev/null; then
        return 0
    fi

    # Environment variables are only supplementary, not standalone evidence
    # Removed: CONTAINER/container env var check as sole indicator

    return 1
}

# Platform detection (cached)
detect_platform() {
    if [[ -n "$_CACHED_PLATFORM" ]]; then
        echo "$_CACHED_PLATFORM"
        return
    fi
    local result
    case "$(uname -s)" in
        Darwin) result="macos" ;;
        Linux)
            if [[ -n "${WSL_DISTRO_NAME:-}" ]]; then
                result="wsl"
            else
                result="linux"
            fi
            ;;
        *) result="unknown" ;;
    esac
    _CACHED_PLATFORM="$result"
    echo "$result"
}

# Get Claude configuration file path with fallback (cached)
get_claude_config_path() {
    if [[ -n "$_CACHED_CONFIG_PATH" ]]; then
        echo "$_CACHED_CONFIG_PATH"
        return
    fi
    local primary_config="$HOME/.claude/.claude.json"
    local fallback_config="$HOME/.claude.json"

    if [[ -f "$primary_config" ]]; then
        if "$JQ_CMD" -e '.oauthAccount' "$primary_config" >/dev/null 2>&1; then
            _CACHED_CONFIG_PATH="$primary_config"
            echo "$primary_config"
            return
        fi
    fi

    _CACHED_CONFIG_PATH="$fallback_config"
    echo "$fallback_config"
}

# Basic validation that JSON is valid
validate_json() {
    local file="$1"
    if ! "$JQ_CMD" . "$file" >/dev/null 2>&1; then
        echo "Error: Invalid JSON in $file"
        return 1
    fi
}

# Email validation function
validate_email() {
    local email="$1"
    # Use robust regex for email validation
    if [[ "$email" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
        return 0
    else
        return 1
    fi
}

# Symlink protection for file paths
safe_path_check() {
    local path="$1"
    if [[ -L "$path" ]]; then
        echo "Error: Security check failed — '$path' is a symbolic link" >&2
        return 1
    fi
    local parent_dir
    parent_dir=$(dirname "$path")
    if [[ -L "$parent_dir" ]]; then
        echo "Error: Security check failed — parent directory '$parent_dir' is a symbolic link" >&2
        return 1
    fi
    return 0
}

# Validate path component for traversal attacks
validate_path_component() {
    local component="$1"
    if [[ "$component" == *"/"* ]] || [[ "$component" == *".."* ]] || [[ "$component" == *$'\0'* ]]; then
        echo "Error: Invalid path component: '$component'" >&2
        return 1
    fi
    return 0
}

# Display WSL security warning
warn_wsl_credential_risk() {
    echo "WARNING: Running on WSL. Windows processes may be able to access" >&2
    echo "credential files stored in the Linux filesystem. Consider using" >&2
    echo "Windows Credential Manager (cmdkey.exe) for additional security." >&2
}

# Derive encryption passphrase from machine identity
_get_encryption_key() {
    local machine_id=""
    if [[ -f /etc/machine-id ]]; then
        machine_id=$(cat /etc/machine-id)
    elif [[ -f /var/lib/dbus/machine-id ]]; then
        machine_id=$(cat /var/lib/dbus/machine-id)
    else
        machine_id=$(hostname)
    fi
    printf '%s' "${machine_id}:${USER}:claude-switch" | sha256sum | cut -d' ' -f1
}

# Encrypt credential data
encrypt_credential() {
    local data="$1"
    local key
    key=$(_get_encryption_key)
    printf '%s' "$data" | gpg --symmetric --batch --yes --passphrase-fd 3 --cipher-algo AES256 3< <(printf '%s' "$key") | base64
}

# Decrypt credential data
decrypt_credential() {
    local encrypted="$1"
    local key
    key=$(_get_encryption_key)
    printf '%s' "$encrypted" | base64 -d | gpg --decrypt --batch --yes --passphrase-fd 3 --quiet 2>/dev/null 3< <(printf '%s' "$key")
}

# Check if data is encrypted (not valid JSON = encrypted)
is_encrypted() {
    local data="$1"
    ! echo "$data" | "$JQ_CMD" . >/dev/null 2>&1
}

# Migrate unencrypted credentials to encrypted format
migrate_credentials_if_needed() {
    local file="$1"
    if [[ ! -f "$file" ]]; then return; fi
    local content
    content=$(cat "$file")
    if ! is_encrypted "$content" && [[ -n "$content" ]]; then
        echo "Migrating credentials to encrypted format..."
        local encrypted
        encrypted=$(encrypt_credential "$content")
        printf '%s' "$encrypted" > "$file"
        chmod 600 "$file"
    fi
}

# Account identifier resolution function
resolve_account_identifier() {
    local identifier="$1"
    if [[ "$identifier" =~ ^[0-9]+$ ]]; then
        echo "$identifier"  # It's a number
    else
        # Look up account number by email
        local account_num
        account_num=$("$JQ_CMD" -r --arg email "$identifier" '.accounts | to_entries[] | select(.value.email == $email) | .key' "$SEQUENCE_FILE" 2>/dev/null)
        if [[ -n "$account_num" && "$account_num" != "null" ]]; then
            echo "$account_num"
        else
            echo ""
        fi
    fi
}

# Safe JSON write with validation
write_json() {
    local file="$1"
    local content="$2"

    safe_path_check "$file" || return 1

    local temp_file
    temp_file=$(mktemp "${file}.XXXXXX")

    echo "$content" > "$temp_file"
    if ! "$JQ_CMD" . "$temp_file" >/dev/null 2>&1; then
        rm -f "$temp_file"
        echo "Error: Generated invalid JSON"
        return 1
    fi

    mv "$temp_file" "$file"
    chmod 600 "$file"
}

# Check Bash version (4.4+ required)
check_bash_version() {
    if [[ ${BASH_VERSINFO[0]} -lt 4 ]] || { [[ ${BASH_VERSINFO[0]} -eq 4 ]] && [[ ${BASH_VERSINFO[1]} -lt 4 ]]; }; then
        echo "Error: Bash 4.4+ required (found ${BASH_VERSION})"
        exit 1
    fi
}

# Check dependencies
check_dependencies() {
    local platform
    platform=$(detect_platform)

    local jq_path
    jq_path=$(command -v jq 2>/dev/null || true)

    if [[ -z "$jq_path" ]]; then
        echo "Error: Required command 'jq' not found"
        echo "Install with: apt install jq (Linux) or brew install jq (macOS)"
        exit 1
    fi

    # Resolve to absolute path
    jq_path=$(realpath "$jq_path" 2>/dev/null || readlink -f "$jq_path" 2>/dev/null || echo "$jq_path")

    # Validate jq is in a trusted system directory
    local trusted_dirs=("/usr/bin" "/usr/local/bin" "/opt/homebrew/bin" "/home/linuxbrew" "/usr/sbin" "/snap/bin")
    local jq_dir
    jq_dir=$(dirname "$jq_path")
    local is_trusted=false
    for dir in "${trusted_dirs[@]}"; do
        if [[ "$jq_dir" == "$dir"* ]]; then
            is_trusted=true
            break
        fi
    done

    if [[ "$is_trusted" != "true" ]]; then
        echo "Warning: jq found at untrusted path: $jq_path" >&2
        echo "Expected in system directories: ${trusted_dirs[*]}" >&2
        echo "Continuing with caution..." >&2
    fi

    JQ_CMD="$jq_path"
    readonly JQ_CMD

    # gpg required for credential encryption on Linux/WSL
    if [[ "$platform" == "linux" || "$platform" == "wsl" ]]; then
        if ! command -v gpg >/dev/null 2>&1; then
            echo "Error: Required command 'gpg' not found (needed for credential encryption)"
            echo "Install with: apt install gnupg (Linux)"
            exit 1
        fi
    fi
}

# Setup backup directories
setup_directories() {
    mkdir -p "$BACKUP_DIR"/{configs,credentials}
    chmod 700 "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"/{configs,credentials}
}

# Claude Code process detection (Node.js app)
is_claude_running() {
    ps -eo pid,comm,args | awk '$2 == "claude" || $3 == "claude" {exit 0} END {exit 1}'
}

# Wait for Claude Code to close (no timeout - user controlled)
wait_for_claude_close() {
    if ! is_claude_running; then
        return 0
    fi
    
    echo "Claude Code is running. Please close it first."
    echo "Waiting for Claude Code to close..."
    
    while is_claude_running; do
        sleep 1
    done
    
    echo "Claude Code closed. Continuing..."
}

# Get current account info from .claude.json
get_current_account() {
    if [[ ! -f "$(get_claude_config_path)" ]]; then
        echo "none"
        return
    fi
    
    if ! validate_json "$(get_claude_config_path)"; then
        echo "none"
        return
    fi
    
    local email
    email=$("$JQ_CMD" -r '.oauthAccount.emailAddress // empty' "$(get_claude_config_path)" 2>/dev/null)
    echo "${email:-none}"
}

# Read credentials based on platform
read_credentials() {
    local platform
    platform=$(detect_platform)
    
    case "$platform" in
        macos)
            security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null || echo ""
            ;;
        linux|wsl)
            if [[ -f "$HOME/.claude/.credentials.json" ]]; then
                safe_path_check "$HOME/.claude/.credentials.json" || return 1
                local content
                content=$(cat "$HOME/.claude/.credentials.json")
                if is_encrypted "$content"; then
                    decrypt_credential "$content"
                else
                    # Migrate plaintext to encrypted
                    migrate_credentials_if_needed "$HOME/.claude/.credentials.json"
                    echo "$content"
                fi
            else
                echo ""
            fi
            ;;
    esac
}

# Write credentials based on platform
write_credentials() {
    local credentials="$1"
    local platform
    platform=$(detect_platform)
    
    case "$platform" in
        macos)
            printf '%s' "$credentials" | security add-generic-password -U -s "Claude Code-credentials" -a "$USER" -w 2>/dev/null
            ;;
        linux|wsl)
            if [[ "$platform" == "wsl" ]]; then
                warn_wsl_credential_risk
            fi
            mkdir -p "$HOME/.claude"
            safe_path_check "$HOME/.claude/.credentials.json" || return 1
            local encrypted
            encrypted=$(encrypt_credential "$credentials")
            printf '%s' "$encrypted" > "$HOME/.claude/.credentials.json"
            chmod 600 "$HOME/.claude/.credentials.json"
            ;;
    esac
}

# Read account credentials from backup
read_account_credentials() {
    local account_num="$1"
    local email="$2"

    validate_email "$email" || { echo "Error: Invalid email format: '$email'" >&2; return 1; }
    validate_path_component "$email" || return 1

    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            security find-generic-password -s "Claude Code-Account-${account_num}-${email}" -w 2>/dev/null || echo ""
            ;;
        linux|wsl)
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            if [[ -f "$cred_file" ]]; then
                safe_path_check "$cred_file" || return 1
                local content
                content=$(cat "$cred_file")
                if is_encrypted "$content"; then
                    decrypt_credential "$content"
                else
                    # Migrate plaintext to encrypted
                    migrate_credentials_if_needed "$cred_file"
                    echo "$content"
                fi
            else
                echo ""
            fi
            ;;
    esac
}

# Write account credentials to backup
write_account_credentials() {
    local account_num="$1"
    local email="$2"
    local credentials="$3"

    validate_email "$email" || { echo "Error: Invalid email format: '$email'" >&2; return 1; }
    validate_path_component "$email" || return 1

    local platform
    platform=$(detect_platform)

    case "$platform" in
        macos)
            printf '%s' "$credentials" | security add-generic-password -U -s "Claude Code-Account-${account_num}-${email}" -a "$USER" -w 2>/dev/null
            ;;
        linux|wsl)
            if [[ "$platform" == "wsl" ]]; then
                warn_wsl_credential_risk
            fi
            local cred_file="$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            safe_path_check "$cred_file" || return 1
            local encrypted
            encrypted=$(encrypt_credential "$credentials")
            local temp_file
            temp_file=$(mktemp "${cred_file}.XXXXXX")
            printf '%s' "$encrypted" > "$temp_file"
            mv "$temp_file" "$cred_file"
            chmod 600 "$cred_file"
            ;;
    esac
}

# Read account config from backup
read_account_config() {
    local account_num="$1"
    local email="$2"

    validate_email "$email" || { echo "Error: Invalid email format: '$email'" >&2; return 1; }
    validate_path_component "$email" || return 1

    local config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"

    if [[ -f "$config_file" ]]; then
        safe_path_check "$config_file" || return 1
        cat "$config_file"
    else
        echo ""
    fi
}

# Write account config to backup
write_account_config() {
    local account_num="$1"
    local email="$2"
    local config="$3"

    validate_path_component "$email" || return 1

    local config_file="$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"
    safe_path_check "$config_file" || return 1

    local temp_file
    temp_file=$(mktemp "${config_file}.XXXXXX")
    echo "$config" > "$temp_file"

    if ! "$JQ_CMD" . "$temp_file" >/dev/null 2>&1; then
        rm -f "$temp_file"
        echo "Error: Generated invalid JSON for account config" >&2
        return 1
    fi

    mv "$temp_file" "$config_file"
    chmod 600 "$config_file"
}

# Initialize sequence.json if it doesn't exist
init_sequence_file() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        local init_content='{
  "activeAccountNumber": null,
  "lastUpdated": "'$(date -u +%Y-%m-%dT%H:%M:%SZ)'",
  "sequence": [],
  "accounts": {}
}'
        write_json "$SEQUENCE_FILE" "$init_content"
    fi
}

# Get next account number
get_next_account_number() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "1"
        return
    fi
    
    local max_num
    max_num=$("$JQ_CMD" -r '.accounts | keys | map(tonumber) | max // 0' "$SEQUENCE_FILE")
    echo $((max_num + 1))
}

# Check if account exists by email
account_exists() {
    local email="$1"
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        return 1
    fi
    
    "$JQ_CMD" -e --arg email "$email" '.accounts[] | select(.email == $email)' "$SEQUENCE_FILE" >/dev/null 2>&1
}

# Add account
cmd_add_account() {
    setup_directories
    init_sequence_file
    
    local current_email
    current_email=$(get_current_account)
    
    if [[ "$current_email" == "none" ]]; then
        echo "Error: No active Claude account found. Please log in first."
        exit 1
    fi
    
    if account_exists "$current_email"; then
        echo "Account $current_email is already managed."
        exit 0
    fi
    
    local account_num
    account_num=$(get_next_account_number)
    
    # Backup current credentials and config
    local current_creds current_config
    current_creds=$(read_credentials)
    current_config=$(cat "$(get_claude_config_path)")
    
    if [[ -z "$current_creds" ]]; then
        echo "Error: No credentials found for current account"
        exit 1
    fi
    
    # Get account UUID
    local account_uuid
    account_uuid=$("$JQ_CMD" -r '.oauthAccount.accountUuid' "$(get_claude_config_path)")
    
    # Store backups
    write_account_credentials "$account_num" "$current_email" "$current_creds"
    write_account_config "$account_num" "$current_email" "$current_config"

    # Clear credential variable from memory
    unset current_creds

    # Update sequence.json
    local updated_sequence
    updated_sequence=$("$JQ_CMD" --arg num "$account_num" --arg email "$current_email" --arg uuid "$account_uuid" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .accounts[$num] = {
            email: $email,
            uuid: $uuid,
            added: $now
        } |
        .sequence += [$num | tonumber] |
        .activeAccountNumber = ($num | tonumber) |
        .lastUpdated = $now
    ' "$SEQUENCE_FILE")
    
    write_json "$SEQUENCE_FILE" "$updated_sequence"
    
    echo "Added Account $account_num: $current_email"
}

# Remove account
cmd_remove_account() {
    if [[ $# -eq 0 ]]; then
        echo "Usage: $0 --remove-account <account_number|email>"
        exit 1
    fi
    
    local identifier="$1"
    local account_num
    
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi
    
    # Handle email vs numeric identifier
    if [[ "$identifier" =~ ^[0-9]+$ ]]; then
        account_num="$identifier"
    else
        # Validate email format
        if ! validate_email "$identifier"; then
            echo "Error: Invalid email format: $identifier"
            exit 1
        fi
        
        # Resolve email to account number
        account_num=$(resolve_account_identifier "$identifier")
        if [[ -z "$account_num" ]]; then
            echo "Error: No account found with email: $identifier"
            exit 1
        fi
    fi
    
    local account_info
    account_info=$("$JQ_CMD" -r --arg num "$account_num" '.accounts[$num] // empty' "$SEQUENCE_FILE")

    if [[ -z "$account_info" ]]; then
        echo "Error: Account-$account_num does not exist"
        exit 1
    fi

    local email
    email=$(echo "$account_info" | "$JQ_CMD" -r '.email')

    local active_account
    active_account=$("$JQ_CMD" -r '.activeAccountNumber' "$SEQUENCE_FILE")
    
    if [[ "$active_account" == "$account_num" ]]; then
        echo "Warning: Account-$account_num ($email) is currently active"
    fi
    
    echo -n "Are you sure you want to permanently remove Account-$account_num ($email)? [y/N] "
    read -r confirm
    
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        echo "Cancelled"
        exit 0
    fi
    
    # Remove backup files
    local platform
    platform=$(detect_platform)
    case "$platform" in
        macos)
            security delete-generic-password -s "Claude Code-Account-${account_num}-${email}" 2>/dev/null || true
            ;;
        linux|wsl)
            rm -f "$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
            ;;
    esac
    rm -f "$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"
    
    # Update sequence.json
    local updated_sequence
    updated_sequence=$("$JQ_CMD" --arg num "$account_num" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        del(.accounts[$num]) |
        .sequence = (.sequence | map(select(. != ($num | tonumber)))) |
        .lastUpdated = $now
    ' "$SEQUENCE_FILE")
    
    write_json "$SEQUENCE_FILE" "$updated_sequence"
    
    echo "Account-$account_num ($email) has been removed"
}

# First-run setup workflow
first_run_setup() {
    local current_email
    current_email=$(get_current_account)
    
    if [[ "$current_email" == "none" ]]; then
        echo "No active Claude account found. Please log in first."
        return 1
    fi
    
    echo -n "No managed accounts found. Add current account ($current_email) to managed list? [Y/n] "
    read -r response
    
    if [[ "$response" == "n" || "$response" == "N" ]]; then
        echo "Setup cancelled. You can run '$0 --add-account' later."
        return 1
    fi
    
    cmd_add_account
    return 0
}

# List accounts
cmd_list() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "No accounts are managed yet."
        first_run_setup
        exit 0
    fi
    
    # Get current active account from .claude.json
    local current_email
    current_email=$(get_current_account)
    
    # Find which account number corresponds to the current email
    local active_account_num=""
    if [[ "$current_email" != "none" ]]; then
        active_account_num=$("$JQ_CMD" -r --arg email "$current_email" '.accounts | to_entries[] | select(.value.email == $email) | .key' "$SEQUENCE_FILE" 2>/dev/null)
    fi
    
    echo "Accounts:"
    "$JQ_CMD" -r --arg active "$active_account_num" '
        .sequence[] as $num |
        .accounts["\($num)"] |
        if "\($num)" == $active then
            "  \($num): \(.email) (active)"
        else
            "  \($num): \(.email)"
        end
    ' "$SEQUENCE_FILE"
}

# Switch to next account
cmd_switch() {
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi
    
    local current_email
    current_email=$(get_current_account)
    
    if [[ "$current_email" == "none" ]]; then
        echo "Error: No active Claude account found"
        exit 1
    fi
    
    # Check if current account is managed
    if ! account_exists "$current_email"; then
        echo "Notice: Active account '$current_email' was not managed."
        cmd_add_account
        local account_num
        account_num=$("$JQ_CMD" -r '.activeAccountNumber' "$SEQUENCE_FILE")
        echo "It has been automatically added as Account-$account_num."
        echo "Please run './ccswitch.sh --switch' again to switch to the next account."
        exit 0
    fi
    
    wait_for_claude_close

    local active_account sequence
    active_account=$("$JQ_CMD" -r '.activeAccountNumber' "$SEQUENCE_FILE")
    mapfile -t sequence < <("$JQ_CMD" -r '.sequence[]' "$SEQUENCE_FILE")
    
    # Find next account in sequence
    local next_account current_index=0
    for i in "${!sequence[@]}"; do
        if [[ "${sequence[i]}" == "$active_account" ]]; then
            current_index=$i
            break
        fi
    done
    
    next_account="${sequence[$(((current_index + 1) % ${#sequence[@]}))]}"
    
    perform_switch "$next_account"
}

# Switch to specific account
cmd_switch_to() {
    if [[ $# -eq 0 ]]; then
        echo "Usage: $0 --switch-to <account_number|email>"
        exit 1
    fi
    
    local identifier="$1"
    local target_account
    
    if [[ ! -f "$SEQUENCE_FILE" ]]; then
        echo "Error: No accounts are managed yet"
        exit 1
    fi
    
    # Handle email vs numeric identifier
    if [[ "$identifier" =~ ^[0-9]+$ ]]; then
        target_account="$identifier"
    else
        # Validate email format
        if ! validate_email "$identifier"; then
            echo "Error: Invalid email format: $identifier"
            exit 1
        fi
        
        # Resolve email to account number
        target_account=$(resolve_account_identifier "$identifier")
        if [[ -z "$target_account" ]]; then
            echo "Error: No account found with email: $identifier"
            exit 1
        fi
    fi
    
    local account_info
    account_info=$("$JQ_CMD" -r --arg num "$target_account" '.accounts[$num] // empty' "$SEQUENCE_FILE")
    
    if [[ -z "$account_info" ]]; then
        echo "Error: Account-$target_account does not exist"
        exit 1
    fi
    
    wait_for_claude_close
    perform_switch "$target_account"
}

# Cleanup function for interrupted switches
cleanup_switch() {
    if [[ -f "$SWITCH_LOCKFILE" ]]; then
        echo "Switch interrupted — cleaning up..." >&2
        local rollback_account rollback_email
        rollback_account=$("$JQ_CMD" -r '.account // empty' "$SWITCH_LOCKFILE" 2>/dev/null)
        rollback_email=$("$JQ_CMD" -r '.email // empty' "$SWITCH_LOCKFILE" 2>/dev/null)

        if [[ -n "$rollback_account" && -n "$rollback_email" ]]; then
            echo "Restoring Account-$rollback_account ($rollback_email)..." >&2
            local rollback_creds rollback_config
            rollback_creds=$(read_account_credentials "$rollback_account" "$rollback_email")
            rollback_config=$(read_account_config "$rollback_account" "$rollback_email")
            if [[ -n "$rollback_creds" && -n "$rollback_config" ]]; then
                write_credentials "$rollback_creds"
                local oauth_section
                oauth_section=$(echo "$rollback_config" | "$JQ_CMD" '.oauthAccount' 2>/dev/null)
                if [[ -n "$oauth_section" && "$oauth_section" != "null" ]]; then
                    local merged_config
                    merged_config=$("$JQ_CMD" --argjson oauth "$oauth_section" '.oauthAccount = $oauth' "$(get_claude_config_path)" 2>/dev/null)
                    if [[ -n "$merged_config" ]]; then
                        write_json "$(get_claude_config_path)" "$merged_config"
                    fi
                fi
                unset rollback_creds rollback_config
            fi
        fi
        rm -f "$SWITCH_LOCKFILE"
    fi
}

# Check for stale lockfile at start of switch operations
check_stale_lockfile() {
    if [[ -f "$SWITCH_LOCKFILE" ]]; then
        echo "WARNING: A previous switch was interrupted." >&2
        echo "The lockfile '$SWITCH_LOCKFILE' exists." >&2
        echo "Your account state may be inconsistent." >&2
        echo "Please verify your current account and re-add if needed." >&2
        rm -f "$SWITCH_LOCKFILE"
    fi
}

# Perform the actual account switch
perform_switch() {
    local target_account="$1"

    check_stale_lockfile

    # Get current and target account info (consolidated jq call)
    local current_account target_email current_email
    local switch_info
    switch_info=$("$JQ_CMD" -r --arg num "$target_account" '
        [.activeAccountNumber, .accounts[$num].email] | @tsv
    ' "$SEQUENCE_FILE")
    current_account=$(echo "$switch_info" | cut -f1)
    target_email=$(echo "$switch_info" | cut -f2)
    current_email=$(get_current_account)

    # Set up signal handling for safe rollback
    trap cleanup_switch SIGINT SIGTERM EXIT
    printf '{"account":"%s","email":"%s"}' "$current_account" "$current_email" > "$SWITCH_LOCKFILE"

    # Step 1: Backup current account
    local current_creds current_config
    current_creds=$(read_credentials)
    current_config=$(cat "$(get_claude_config_path)")
    
    write_account_credentials "$current_account" "$current_email" "$current_creds"
    write_account_config "$current_account" "$current_email" "$current_config"
    
    # Step 2: Retrieve target account
    local target_creds target_config
    target_creds=$(read_account_credentials "$target_account" "$target_email")
    target_config=$(read_account_config "$target_account" "$target_email")
    
    if [[ -z "$target_creds" || -z "$target_config" ]]; then
        echo "Error: Missing backup data for Account-$target_account"
        exit 1
    fi
    
    # Step 3: Activate target account
    write_credentials "$target_creds"
    
    # Extract oauthAccount from backup and validate
    local oauth_section
    oauth_section=$(echo "$target_config" | "$JQ_CMD" '.oauthAccount' 2>/dev/null)
    if [[ -z "$oauth_section" || "$oauth_section" == "null" ]]; then
        echo "Error: Invalid oauthAccount in backup"
        exit 1
    fi
    
    # Merge with current config and validate
    local merged_config
    merged_config=$("$JQ_CMD" --argjson oauth "$oauth_section" '.oauthAccount = $oauth' "$(get_claude_config_path)" 2>/dev/null)
    if [[ $? -ne 0 ]]; then
        echo "Error: Failed to merge config"
        exit 1
    fi
    
    # Use existing safe write_json function
    write_json "$(get_claude_config_path)" "$merged_config"
    
    # Step 4: Update state
    local updated_sequence
    updated_sequence=$("$JQ_CMD" --arg num "$target_account" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        .activeAccountNumber = ($num | tonumber) |
        .lastUpdated = $now
    ' "$SEQUENCE_FILE")
    
    write_json "$SEQUENCE_FILE" "$updated_sequence"
    
    # Clear credential variables from memory
    unset current_creds target_creds

    # Switch successful — remove lockfile and clear trap
    rm -f "$SWITCH_LOCKFILE"
    trap - SIGINT SIGTERM EXIT

    echo "Switched to Account-$target_account ($target_email)"
    # Display updated account list
    cmd_list
    echo ""
    echo "Please restart Claude Code to use the new authentication."
    echo ""
    
}

# Show usage
show_usage() {
    echo "Multi-Account Switcher for Claude Code"
    echo "Usage: $0 [COMMAND]"
    echo ""
    echo "Commands:"
    echo "  --add-account                    Add current account to managed accounts"
    echo "  --remove-account <num|email>    Remove account by number or email"
    echo "  --list                           List all managed accounts"
    echo "  --switch                         Rotate to next account in sequence"
    echo "  --switch-to <num|email>          Switch to specific account number or email"
    echo "  --help                           Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0 --add-account"
    echo "  $0 --list"
    echo "  $0 --switch"
    echo "  $0 --switch-to 2"
    echo "  $0 --switch-to user@example.com"
    echo "  $0 --remove-account user@example.com"
}

# Main script logic
main() {
    # Basic checks - allow root execution in containers
    if [[ $EUID -eq 0 ]] && ! is_running_in_container; then
        echo "Error: Do not run this script as root (unless running in a container)"
        exit 1
    fi
    
    check_bash_version
    check_dependencies
    
    case "${1:-}" in
        --add-account)
            cmd_add_account
            ;;
        --remove-account)
            shift
            cmd_remove_account "$@"
            ;;
        --list)
            cmd_list
            ;;
        --switch)
            cmd_switch
            ;;
        --switch-to)
            shift
            cmd_switch_to "$@"
            ;;
        --help)
            show_usage
            ;;
        "")
            show_usage
            ;;
        *)
            echo "Error: Unknown command '$1'"
            show_usage
            exit 1
            ;;
    esac
}

# Check if script is being sourced or executed
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi