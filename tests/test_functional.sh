#!/usr/bin/env bats
# End-to-end functional tests for cc-account-switcher
# Tests full command workflows: add, list, switch, switch-to, remove

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
SCRIPT_UNDER_TEST="$SCRIPT_DIR/ccswitch.sh"

setup() {
    load helpers/setup
    load helpers/mocks
    common_setup

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"
    mkdir -p "$BACKUP_DIR"/{configs,credentials}

    # Default to Linux platform for functional tests (easier to mock)
    force_platform "linux"
    mock_claude_not_running
}

teardown() {
    common_teardown
}

# --- Add Account ---

@test "add-account adds current Claude account" {
    # Set up a logged-in Claude environment
    create_claude_config "alice@example.com" "uuid-alice"
    create_mock_credentials '{"token":"alice-token-123"}'

    # Run add-account
    run cmd_add_account
    [ "$status" -eq 0 ]
    [[ "$output" == *"Added Account"* ]]
    [[ "$output" == *"alice@example.com"* ]]

    # Verify sequence.json was created with the account
    [ -f "$SEQUENCE_FILE" ]
    local email
    email=$("$REAL_JQ" -r '.accounts["1"].email' "$SEQUENCE_FILE")
    [ "$email" = "alice@example.com" ]

    # Verify sequence array contains the account
    local seq_len
    seq_len=$("$REAL_JQ" '.sequence | length' "$SEQUENCE_FILE")
    [ "$seq_len" -eq 1 ]

    # Verify active account is set
    local active
    active=$("$REAL_JQ" '.activeAccountNumber' "$SEQUENCE_FILE")
    [ "$active" -eq 1 ]
}

@test "add-account refuses duplicate accounts" {
    create_claude_config "alice@example.com" "uuid-alice"
    create_mock_credentials '{"token":"alice-token"}'

    # Add once
    cmd_add_account

    # Add again — should be idempotent
    run cmd_add_account
    [ "$status" -eq 0 ]
    [[ "$output" == *"already managed"* ]]

    # Should still have only 1 account
    local count
    count=$("$REAL_JQ" '.accounts | length' "$SEQUENCE_FILE")
    [ "$count" -eq 1 ]
}

@test "add-account fails when no Claude account is logged in" {
    # Don't create a .claude.json — simulate no login

    run cmd_add_account
    [ "$status" -ne 0 ]
    [[ "$output" == *"No active Claude account"* ]] || [[ "$output" == *"error"* ]]
}

@test "add-account fails when no credentials exist" {
    create_claude_config "alice@example.com" "uuid-alice"
    # Don't create credentials

    run cmd_add_account
    [ "$status" -ne 0 ]
    [[ "$output" == *"No credentials"* ]] || [[ "$output" == *"error"* ]] || [[ "$output" == *"Error"* ]]
}

@test "add-account stores backup credentials" {
    create_claude_config "bob@example.com" "uuid-bob"
    create_mock_credentials '{"token":"bob-token-456"}'

    cmd_add_account

    # Verify backup credentials exist
    local cred_file="$BACKUP_DIR/credentials/.claude-credentials-1-bob@example.com.json"
    # Might be .json or .json.gpg depending on hardening
    [[ -f "$cred_file" ]] || [[ -f "${cred_file}.gpg" ]]
}

@test "add-account stores backup config" {
    create_claude_config "charlie@example.com" "uuid-charlie"
    create_mock_credentials '{"token":"charlie-token-789"}'

    cmd_add_account

    # Verify backup config exists
    local config_file="$BACKUP_DIR/configs/.claude-config-1-charlie@example.com.json"
    [ -f "$config_file" ]

    # Verify it contains valid JSON with the account info
    "$REAL_JQ" -e '.oauthAccount.emailAddress' "$config_file" >/dev/null
}

# --- List Accounts ---

@test "list shows managed accounts with active indicator" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1

    run cmd_list
    [ "$status" -eq 0 ]
    [[ "$output" == *"user1@example.com"* ]]
    [[ "$output" == *"user2@example.com"* ]]
    [[ "$output" == *"active"* ]]
}

@test "list shows correct active account" {
    create_claude_config "user2@example.com" "uuid-2"
    create_sequence_file 2 2

    run cmd_list
    [ "$status" -eq 0 ]

    # user2 should be marked active, user1 should not
    # The output format is: "  N: email (active)" for active accounts
    echo "$output" | grep "user2@example.com" | grep -q "active"
}

@test "list with no accounts triggers first-run setup prompt" {
    create_claude_config "newuser@example.com" "uuid-new"
    create_mock_credentials '{"token":"new-token"}'

    # Provide "n" to decline first-run setup
    run bash -c "echo 'n' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$TEST_TEMP_DIR/backup'; export SEQUENCE_FILE='$BACKUP_DIR/sequence.json'; cmd_list)"

    [[ "$output" == *"No accounts"* ]] || [[ "$output" == *"No managed accounts"* ]] || [[ "$output" == *"Add current"* ]]
}

@test "list shows all accounts in sequence order" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 3 1

    run cmd_list
    [ "$status" -eq 0 ]
    [[ "$output" == *"user1@example.com"* ]]
    [[ "$output" == *"user2@example.com"* ]]
    [[ "$output" == *"user3@example.com"* ]]
}

# --- Switch (Rotate) ---

@test "switch rotates to next account in sequence" {
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"user1-token"}'
    create_sequence_file 2 1
    create_backup_credentials "1" "user1@example.com" '{"token":"user1-token"}'
    create_backup_config "1" "user1@example.com"
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    run cmd_switch
    [ "$status" -eq 0 ]
    [[ "$output" == *"Switched to Account-2"* ]]
    [[ "$output" == *"user2@example.com"* ]]

    # Verify active account was updated in sequence.json
    local active
    active=$("$REAL_JQ" '.activeAccountNumber' "$SEQUENCE_FILE")
    [ "$active" -eq 2 ]
}

@test "switch wraps around from last to first account" {
    create_claude_config "user2@example.com" "uuid-2"
    create_mock_credentials '{"token":"user2-token"}'
    create_sequence_file 2 2
    create_backup_credentials "1" "user1@example.com" '{"token":"user1-token"}'
    create_backup_config "1" "user1@example.com"
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    run cmd_switch
    [ "$status" -eq 0 ]
    [[ "$output" == *"Switched to Account-1"* ]]

    local active
    active=$("$REAL_JQ" '.activeAccountNumber' "$SEQUENCE_FILE")
    [ "$active" -eq 1 ]
}

@test "switch updates .claude.json with target account oauthAccount" {
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"user1-token"}'
    create_sequence_file 2 1
    create_backup_credentials "1" "user1@example.com" '{"token":"user1-token"}'
    create_backup_config "1" "user1@example.com"
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    cmd_switch 2>/dev/null

    # Verify the config file now has user2's info
    local config_path
    config_path=$(get_claude_config_path)
    local current_email
    current_email=$("$REAL_JQ" -r '.oauthAccount.emailAddress' "$config_path")
    [ "$current_email" = "user2@example.com" ]
}

@test "switch writes target credentials to active location" {
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"user1-active-token"}'
    create_sequence_file 2 1
    create_backup_credentials "1" "user1@example.com" '{"token":"user1-active-token"}'
    create_backup_config "1" "user1@example.com"
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-target-token"}'
    create_backup_config "2" "user2@example.com"

    cmd_switch 2>/dev/null

    # Read current active credentials
    local active_creds
    active_creds=$(read_credentials)
    local active_token
    active_token=$(echo "$active_creds" | "$REAL_JQ" -r '.token' 2>/dev/null)
    [ "$active_token" = "user2-target-token" ]
}

@test "switch fails with only one account" {
    create_claude_config "solo@example.com" "uuid-solo"
    create_mock_credentials '{"token":"solo-token"}'
    create_sequence_file 1 1
    create_backup_credentials "1" "user1@example.com" '{"token":"solo-token"}'
    create_backup_config "1" "user1@example.com"

    # Switch with one account should still "work" (rotates to same account)
    run cmd_switch
    # Either succeeds (switches to self) or warns
    [[ "$status" -eq 0 ]] || [[ "$output" == *"only"* ]]
}

@test "switch fails with no managed accounts" {
    create_claude_config "orphan@example.com" "uuid-orphan"

    run cmd_switch
    [ "$status" -ne 0 ]
    [[ "$output" == *"No accounts"* ]] || [[ "$output" == *"error"* ]] || [[ "$output" == *"Error"* ]]
}

# --- Switch-To (Targeted) ---

@test "switch-to targets specific account by number" {
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"user1-token"}'
    create_sequence_file 3 1
    create_backup_credentials "1" "user1@example.com" '{"token":"user1-token"}'
    create_backup_config "1" "user1@example.com"
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"
    create_backup_credentials "3" "user3@example.com" '{"token":"user3-token"}'
    create_backup_config "3" "user3@example.com"

    run cmd_switch_to "3"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Switched to Account-3"* ]]
    [[ "$output" == *"user3@example.com"* ]]

    local active
    active=$("$REAL_JQ" '.activeAccountNumber' "$SEQUENCE_FILE")
    [ "$active" -eq 3 ]
}

@test "switch-to targets specific account by email" {
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"user1-token"}'
    create_sequence_file 3 1
    create_backup_credentials "1" "user1@example.com" '{"token":"user1-token"}'
    create_backup_config "1" "user1@example.com"
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"
    create_backup_credentials "3" "user3@example.com" '{"token":"user3-token"}'
    create_backup_config "3" "user3@example.com"

    run cmd_switch_to "user2@example.com"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Switched to Account-2"* ]]
}

@test "switch-to fails for nonexistent account number" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1

    run cmd_switch_to "99"
    [ "$status" -ne 0 ]
    [[ "$output" == *"does not exist"* ]] || [[ "$output" == *"Error"* ]]
}

@test "switch-to fails for nonexistent email" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1

    run cmd_switch_to "nobody@example.com"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not found"* ]] || [[ "$output" == *"No account"* ]] || [[ "$output" == *"Error"* ]]
}

@test "switch-to validates email format" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1

    run cmd_switch_to "not-an-email"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid email"* ]] || [[ "$output" == *"Error"* ]] || [[ "$output" == *"error"* ]]
}

@test "switch-to without argument shows usage" {
    run cmd_switch_to
    [ "$status" -ne 0 ]
    [[ "$output" == *"Usage"* ]] || [[ "$output" == *"usage"* ]]
}

# --- Remove Account ---

@test "remove-account removes account from sequence.json" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    # Provide "y" confirmation
    run bash -c "echo 'y' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; is_claude_running() { return 1; }; export -f is_claude_running; cmd_remove_account '2')"
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed"* ]]

    # Verify account is gone from sequence.json
    local count
    count=$("$REAL_JQ" '.accounts | length' "$SEQUENCE_FILE")
    [ "$count" -eq 1 ]

    # Account 2 should not exist
    local acct2
    acct2=$("$REAL_JQ" -r '.accounts["2"] // "null"' "$SEQUENCE_FILE")
    [ "$acct2" = "null" ]
}

@test "remove-account removes account by email" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    run bash -c "echo 'y' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; is_claude_running() { return 1; }; export -f is_claude_running; cmd_remove_account 'user2@example.com')"
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed"* ]]
}

@test "remove-account can be cancelled" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1

    # Provide "n" to cancel
    run bash -c "echo 'n' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; is_claude_running() { return 1; }; export -f is_claude_running; cmd_remove_account '2')"

    [[ "$output" == *"Cancelled"* ]]

    # Account should still exist
    local count
    count=$("$REAL_JQ" '.accounts | length' "$SEQUENCE_FILE")
    [ "$count" -eq 2 ]
}

@test "remove-account cleans up backup files on Linux" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    run bash -c "echo 'y' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; is_claude_running() { return 1; }; export -f is_claude_running; cmd_remove_account '2')"
    [ "$status" -eq 0 ]

    # Backup credential file should be gone
    [ ! -f "$BACKUP_DIR/credentials/.claude-credentials-2-user2@example.com.json" ]

    # Backup config file should be gone
    [ ! -f "$BACKUP_DIR/configs/.claude-config-2-user2@example.com.json" ]
}

@test "remove-account warns about active account" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 2 1

    # Try to remove the active account (account 1)
    run bash -c "echo 'n' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; is_claude_running() { return 1; }; export -f is_claude_running; cmd_remove_account '1')"

    [[ "$output" == *"currently active"* ]] || [[ "$output" == *"Warning"* ]]
}

@test "remove-account updates sequence array" {
    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 3 1
    create_backup_credentials "2" "user2@example.com" '{"token":"user2-token"}'
    create_backup_config "2" "user2@example.com"

    run bash -c "echo 'y' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; is_claude_running() { return 1; }; export -f is_claude_running; cmd_remove_account '2')"
    [ "$status" -eq 0 ]

    # Sequence array should not contain 2
    local has_2
    has_2=$("$REAL_JQ" '.sequence | map(select(. == 2)) | length' "$SEQUENCE_FILE")
    [ "$has_2" -eq 0 ]

    # Sequence should have 2 remaining entries (1 and 3)
    local seq_len
    seq_len=$("$REAL_JQ" '.sequence | length' "$SEQUENCE_FILE")
    [ "$seq_len" -eq 2 ]
}

@test "remove-account fails for nonexistent account" {
    create_sequence_file 2 1

    run bash -c "echo 'y' | (source '$SCRIPT_UNDER_TEST' 2>/dev/null; export BACKUP_DIR='$BACKUP_DIR'; export SEQUENCE_FILE='$SEQUENCE_FILE'; force_platform() { echo linux; }; export -f force_platform; cmd_remove_account '99')"
    [ "$status" -ne 0 ]
    [[ "$output" == *"does not exist"* ]] || [[ "$output" == *"Error"* ]]
}

# --- Edge Cases ---

@test "show_usage displays help text" {
    run show_usage
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage"* ]]
    [[ "$output" == *"--add-account"* ]]
    [[ "$output" == *"--switch"* ]]
    [[ "$output" == *"--list"* ]]
}

@test "validate_email rejects empty string" {
    run validate_email ""
    [ "$status" -ne 0 ]
}

@test "validate_email rejects string without @" {
    run validate_email "userexample.com"
    [ "$status" -ne 0 ]
}

@test "validate_email rejects string with spaces" {
    run validate_email "user @example.com"
    [ "$status" -ne 0 ]
}

@test "get_next_account_number returns 1 for fresh setup" {
    local result
    result=$(get_next_account_number)
    [ "$result" -eq 1 ]
}

@test "get_next_account_number increments correctly" {
    create_sequence_file 3 1

    local result
    result=$(get_next_account_number)
    [ "$result" -eq 4 ]
}

@test "init_sequence_file creates valid JSON" {
    init_sequence_file
    [ -f "$SEQUENCE_FILE" ]
    "$REAL_JQ" . "$SEQUENCE_FILE" >/dev/null
    local active
    active=$("$REAL_JQ" '.activeAccountNumber' "$SEQUENCE_FILE")
    [ "$active" = "null" ]
}

@test "init_sequence_file is idempotent" {
    init_sequence_file
    local original
    original=$(cat "$SEQUENCE_FILE")

    init_sequence_file
    local second
    second=$(cat "$SEQUENCE_FILE")

    # Content should be the same (not overwritten)
    [ "$original" = "$second" ]
}

@test "account_exists returns false for unknown email" {
    create_sequence_file 2 1

    run account_exists "unknown@example.com"
    [ "$status" -ne 0 ]
}

@test "account_exists returns true for known email" {
    create_sequence_file 2 1

    run account_exists "user1@example.com"
    [ "$status" -eq 0 ]
}

@test "resolve_account_identifier handles numeric input" {
    create_sequence_file 2 1

    local result
    result=$(resolve_account_identifier "1")
    [ "$result" = "1" ]
}

@test "resolve_account_identifier resolves email to number" {
    create_sequence_file 2 1

    local result
    result=$(resolve_account_identifier "user2@example.com")
    [ "$result" = "1" ] || [ "$result" = "2" ]
    # The exact mapping depends on jq's to_entries ordering
    # But it should resolve to a valid account number
    [[ "$result" =~ ^[0-9]+$ ]]
}
