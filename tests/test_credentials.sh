#!/usr/bin/env bats
# Test credential security hardening
# Covers Issues: #1 (process table exposure), #2 (Linux/WSL encryption),
#                #3 (credential cleanup), #9 (WSL warnings)

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
SCRIPT_UNDER_TEST="$SCRIPT_DIR/ccswitch.sh"

setup() {
    load helpers/setup
    load helpers/mocks
    common_setup

    # Source the script to get function definitions
    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    # Override readonly vars for test isolation
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"
    mkdir -p "$BACKUP_DIR"/{configs,credentials}

    # Mock Claude as not running
    mock_claude_not_running
}

teardown() {
    teardown_mock_security 2>/dev/null || true
    teardown_mock_gpg 2>/dev/null || true
    common_teardown
}

# --- Issue #1: Process table credential exposure ---

@test "macOS write_credentials does not pass credentials as CLI argument to security" {
    # Set up macOS platform and mock security
    force_platform "macos"
    setup_mock_security

    # Write credentials
    local test_creds='{"token":"super-secret-token-12345"}'
    write_credentials "$test_creds"

    # Verify the security command was called
    [ -f "$MOCK_SECURITY_CALL_LOG" ]

    # In the hardened version, -w should read from stdin, NOT have the credential
    # as a CLI argument. Check the call log for how the password was passed.
    # The mock logs "STDIN_PASSWORD" for stdin and "CLI_ARG_PASSWORD" for args.
    if security_used_cli_args; then
        # If CLI args were used, the credential would be visible in `ps` output
        fail "Credentials were passed as CLI argument to security command (visible in process table)"
    fi
}

@test "macOS write_account_credentials does not expose credentials in process table" {
    force_platform "macos"
    setup_mock_security

    local test_creds='{"token":"account-secret-token-67890"}'
    write_account_credentials "1" "test@example.com" "$test_creds"

    # Verify credentials were stored (mock security should have the data)
    local stored
    stored=$(security find-generic-password -s "Claude Code-Account-1-test@example.com" -w 2>/dev/null)
    [ "$stored" = "$test_creds" ]

    # Check that stdin was used, not CLI args
    if security_used_cli_args; then
        fail "Account credentials were passed as CLI argument to security command"
    fi
}

@test "security command invocations do not contain credential values in argument string" {
    force_platform "macos"
    setup_mock_security

    local secret='{"token":"visible-in-ps-if-insecure"}'
    write_credentials "$secret"

    # Parse the call log: the credential value should NOT appear in the command line
    # (it should only appear in stdin)
    if grep -q "visible-in-ps-if-insecure" "$MOCK_SECURITY_CALL_LOG" 2>/dev/null; then
        # Check if it's only in STDIN_PASSWORD marker context
        local non_marker_lines
        non_marker_lines=$(grep -v "STDIN_PASSWORD\|CLI_ARG_PASSWORD" "$MOCK_SECURITY_CALL_LOG" || true)
        if echo "$non_marker_lines" | grep -q "visible-in-ps-if-insecure"; then
            fail "Credential value found in security command arguments (process table exposure)"
        fi
    fi
}

# --- Issue #2: Linux/WSL credential encryption ---

@test "Linux credentials are encrypted, not stored as plaintext JSON" {
    force_platform "linux"
    setup_mock_gpg

    local test_creds='{"token":"linux-secret-token"}'
    write_credentials "$test_creds"

    # The credentials file should exist
    local cred_file="$HOME/.claude/.credentials.json"
    [ -f "$cred_file" ] || [ -f "$HOME/.claude/.credentials.json.gpg" ]

    # The stored content should NOT be valid plaintext JSON
    # In the hardened version, it should be encrypted
    local stored_content
    if [[ -f "$HOME/.claude/.credentials.json.gpg" ]]; then
        stored_content=$(cat "$HOME/.claude/.credentials.json.gpg")
    elif [[ -f "$cred_file" ]]; then
        stored_content=$(cat "$cred_file")
    fi

    # The stored content should not be the raw credential JSON
    if echo "$stored_content" | "$REAL_JQ" . >/dev/null 2>&1; then
        local stored_token
        stored_token=$(echo "$stored_content" | "$REAL_JQ" -r '.token // empty' 2>/dev/null)
        if [[ "$stored_token" == "linux-secret-token" ]]; then
            fail "Linux credentials are stored as plaintext JSON (should be encrypted)"
        fi
    fi
}

@test "Linux backup credentials are encrypted" {
    force_platform "linux"
    setup_mock_gpg

    local test_creds='{"token":"backup-linux-token"}'
    write_account_credentials "1" "test@example.com" "$test_creds"

    # Find the credential file
    local cred_file="$BACKUP_DIR/credentials/.claude-credentials-1-test@example.com.json"
    local cred_file_gpg="${cred_file}.gpg"

    # At least one should exist
    [[ -f "$cred_file" ]] || [[ -f "$cred_file_gpg" ]]

    # Content should not be plaintext
    local stored
    if [[ -f "$cred_file_gpg" ]]; then
        stored=$(cat "$cred_file_gpg")
    elif [[ -f "$cred_file" ]]; then
        stored=$(cat "$cred_file")
    fi

    if echo "$stored" | "$REAL_JQ" -e '.token' >/dev/null 2>&1; then
        local raw_token
        raw_token=$(echo "$stored" | "$REAL_JQ" -r '.token')
        if [[ "$raw_token" == "backup-linux-token" ]]; then
            fail "Backup credentials stored as plaintext on Linux"
        fi
    fi
}

@test "encrypted Linux credentials can be decrypted back" {
    force_platform "linux"
    setup_mock_gpg

    local original_creds='{"token":"roundtrip-test-token"}'
    write_credentials "$original_creds"

    # Read them back
    local recovered_creds
    recovered_creds=$(read_credentials)

    # Should recover the original data
    local recovered_token
    recovered_token=$(echo "$recovered_creds" | "$REAL_JQ" -r '.token' 2>/dev/null)
    [ "$recovered_token" = "roundtrip-test-token" ]
}

# --- Issue #3: Credential cleanup after use ---

@test "credential variables are unset after perform_switch completes" {
    force_platform "linux"

    # Set up two accounts
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"current-token"}'
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"target-token"}'
    create_backup_config "2" "user2@example.com"

    # Source script
    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

    # Run perform_switch in a subshell and check variable state after
    # The hardened version should unset credential vars
    (
        perform_switch "2" 2>/dev/null || true

        # After perform_switch, these vars should be unset or empty
        if [[ -n "${current_creds:-}" ]]; then
            echo "LEAK:current_creds"
        fi
        if [[ -n "${target_creds:-}" ]]; then
            echo "LEAK:target_creds"
        fi
    ) > "$TEST_TEMP_DIR/leak_check.txt" 2>&1

    # Check for leaked variables
    if grep -q "LEAK:" "$TEST_TEMP_DIR/leak_check.txt" 2>/dev/null; then
        fail "Credential variables were not cleaned up after perform_switch: $(grep 'LEAK:' "$TEST_TEMP_DIR/leak_check.txt")"
    fi
}

@test "temporary credential files are cleaned up after switch" {
    force_platform "linux"

    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"temp-test-token"}'
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"target-token-2"}'
    create_backup_config "2" "user2@example.com"

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

    perform_switch "2" 2>/dev/null || true

    # No stale temp files should remain
    local temp_files
    temp_files=$(find "$TEST_TEMP_DIR" -name "*.XXXXXX" -o -name "*.tmp" 2>/dev/null | wc -l)
    [ "$temp_files" -eq 0 ]
}

# --- Issue #9: WSL security warnings ---

@test "WSL platform displays security warning when writing credentials" {
    force_platform "wsl"

    local test_creds='{"token":"wsl-token"}'

    # Capture output from write_credentials
    local output
    output=$(write_credentials "$test_creds" 2>&1)

    # The hardened version should warn about Windows visibility
    echo "$output" | grep -iq "warn\|caution\|windows\|visible\|security" || \
        fail "WSL write_credentials did not display a security warning about Windows credential visibility"
}

@test "WSL platform warns about credential visibility in Windows filesystem" {
    force_platform "wsl"

    local test_creds='{"token":"wsl-visible-token"}'

    # Write credentials and capture all output
    local output
    output=$(write_credentials "$test_creds" 2>&1)

    # Check that the warning mentions Windows or the filesystem
    if ! echo "$output" | grep -iq "windows"; then
        fail "WSL security warning does not mention Windows filesystem visibility"
    fi
}

@test "WSL write_account_credentials also shows warning" {
    force_platform "wsl"

    local test_creds='{"token":"wsl-backup-token"}'

    local output
    output=$(write_account_credentials "1" "test@example.com" "$test_creds" 2>&1)

    echo "$output" | grep -iq "warn\|caution\|windows\|visible\|security" || \
        fail "WSL write_account_credentials did not display a security warning"
}

# --- Credential file permissions ---

@test "credential files are created with 600 permissions" {
    force_platform "linux"

    local test_creds='{"token":"perm-test-token"}'
    write_credentials "$test_creds"

    local cred_file="$HOME/.claude/.credentials.json"
    if [[ -f "$cred_file" ]]; then
        local perms
        perms=$(stat -f '%Lp' "$cred_file" 2>/dev/null || stat -c '%a' "$cred_file" 2>/dev/null)
        [ "$perms" = "600" ]
    fi
    # If the hardened version uses .gpg extension, check that instead
    local gpg_file="${cred_file}.gpg"
    if [[ -f "$gpg_file" ]]; then
        local perms
        perms=$(stat -f '%Lp' "$gpg_file" 2>/dev/null || stat -c '%a' "$gpg_file" 2>/dev/null)
        [ "$perms" = "600" ]
    fi
}
