#!/usr/bin/env bash
# Common BATS test setup/teardown helpers for cc-account-switcher

# Resolve paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT_UNDER_TEST="$SCRIPT_DIR/ccswitch.sh"

# Export BATS_LIB_PATH for bats-support/bats-assert
export BATS_LIB_PATH="${BATS_LIB_PATH:-/tmp}"

# Load bats helpers if available
if [[ -d "$BATS_LIB_PATH/bats-support" ]]; then
    load "$BATS_LIB_PATH/bats-support/load"
fi
if [[ -d "$BATS_LIB_PATH/bats-assert" ]]; then
    load "$BATS_LIB_PATH/bats-assert/load"
fi

# Common setup: create isolated temp environment
common_setup() {
    # Create isolated temp directory for this test
    TEST_TEMP_DIR="$(mktemp -d)"
    export TEST_TEMP_DIR

    # Save original HOME
    ORIGINAL_HOME="$HOME"
    export ORIGINAL_HOME

    # Redirect HOME to temp directory for test isolation
    export HOME="$TEST_TEMP_DIR/home"
    mkdir -p "$HOME/.claude"

    # Override BACKUP_DIR to use temp directory
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    mkdir -p "$BACKUP_DIR"/{configs,credentials}

    # Override SEQUENCE_FILE
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

    # Create a mock jq that passes through to real jq
    REAL_JQ="$(command -v jq 2>/dev/null || true)"
    export REAL_JQ

    # Ensure we have jq
    if [[ -z "$REAL_JQ" ]]; then
        skip "jq is required for tests"
    fi
}

# Common teardown: clean up temp directories
common_teardown() {
    # Restore original HOME
    if [[ -n "${ORIGINAL_HOME:-}" ]]; then
        export HOME="$ORIGINAL_HOME"
    fi

    # Remove temp directory
    if [[ -n "${TEST_TEMP_DIR:-}" && -d "$TEST_TEMP_DIR" ]]; then
        rm -rf "$TEST_TEMP_DIR"
    fi
}

# Source the script under test (uses BASH_SOURCE guard so it won't run main)
source_script() {
    # Unset readonly vars if they were set by a previous source
    # We need to work around bash readonly limitations
    (
        # Source in subshell to avoid readonly conflicts
        unset BACKUP_DIR SEQUENCE_FILE 2>/dev/null || true
        source "$SCRIPT_UNDER_TEST"
    ) 2>/dev/null || true

    # Source again in current shell - functions will be available
    # The readonly vars from the script will conflict, so we override after
    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
}

# Source the script in a way that allows overriding readonly vars
# This creates wrapper functions that use our test BACKUP_DIR/SEQUENCE_FILE
source_script_with_overrides() {
    # Source the script to get all function definitions
    # The BASH_SOURCE guard prevents main() from running
    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    # Re-export our test paths (these take precedence in child processes)
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"
}

# Helper: create a minimal valid .claude.json config
create_claude_config() {
    local email="${1:-test@example.com}"
    local uuid="${2:-test-uuid-1234}"
    local config_path
    config_path="$HOME/.claude/.claude.json"

    cat > "$config_path" <<EOF
{
  "oauthAccount": {
    "emailAddress": "$email",
    "accountUuid": "$uuid",
    "organizationName": "Test Org"
  }
}
EOF
    chmod 600 "$config_path"
    echo "$config_path"
}

# Helper: create a valid sequence.json with N accounts
create_sequence_file() {
    local num_accounts="${1:-2}"
    local active="${2:-1}"

    local accounts="{}"
    local sequence="[]"

    for ((i = 1; i <= num_accounts; i++)); do
        accounts=$(echo "$accounts" | "$REAL_JQ" \
            --arg num "$i" \
            --arg email "user${i}@example.com" \
            --arg uuid "uuid-${i}" \
            '.[$num] = {email: $email, uuid: $uuid, added: "2025-01-01T00:00:00Z"}')
        sequence=$(echo "$sequence" | "$REAL_JQ" --arg num "$i" '. += [$num | tonumber]')
    done

    local content
    content=$("$REAL_JQ" -n \
        --argjson active "$active" \
        --argjson accounts "$accounts" \
        --argjson sequence "$sequence" \
        '{
            activeAccountNumber: $active,
            lastUpdated: "2025-01-01T00:00:00Z",
            sequence: $sequence,
            accounts: $accounts
        }')

    echo "$content" > "$SEQUENCE_FILE"
    chmod 600 "$SEQUENCE_FILE"
}

# Helper: create mock credentials file (Linux/WSL style)
create_mock_credentials() {
    local content="${1:-'{\"token\":\"mock-token-12345\"}'}"
    mkdir -p "$HOME/.claude"
    printf '%s' "$content" > "$HOME/.claude/.credentials.json"
    chmod 600 "$HOME/.claude/.credentials.json"
}

# Helper: create backup credentials for an account
create_backup_credentials() {
    local account_num="$1"
    local email="$2"
    local cred_content="${3:-'{\"token\":\"backup-token-'$account_num'\"}'}"

    mkdir -p "$BACKUP_DIR/credentials"
    printf '%s' "$cred_content" > "$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
    chmod 600 "$BACKUP_DIR/credentials/.claude-credentials-${account_num}-${email}.json"
}

# Helper: create backup config for an account
create_backup_config() {
    local account_num="$1"
    local email="$2"

    mkdir -p "$BACKUP_DIR/configs"
    cat > "$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json" <<EOF
{
  "oauthAccount": {
    "emailAddress": "$email",
    "accountUuid": "uuid-$account_num",
    "organizationName": "Test Org $account_num"
  }
}
EOF
    chmod 600 "$BACKUP_DIR/configs/.claude-config-${account_num}-${email}.json"
}
