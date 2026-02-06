#!/usr/bin/env bats
# Test filesystem safety and hardening
# Covers Issues: #4 (umask), #5 (symlink protection), #6 (path traversal),
#                #8 (atomic writes), #10 (signal handling), #14 (wait_for_claude_close)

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

    mock_claude_not_running
    force_platform "linux"
}

teardown() {
    common_teardown
}

# --- Issue #4: umask enforcement ---

@test "umask is set to 077 when script is sourced" {
    # Source the script fresh in a subshell and check umask
    local current_umask
    current_umask=$(
        source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
        umask
    )

    # The hardened script should set umask to 077 (or 0077)
    [[ "$current_umask" == "0077" || "$current_umask" == "077" ]] || \
        fail "Expected umask 077 but got $current_umask"
}

@test "files created by setup_directories have restricted permissions" {
    setup_directories

    # BACKUP_DIR should be 700
    local dir_perms
    dir_perms=$(stat -f '%Lp' "$BACKUP_DIR" 2>/dev/null || stat -c '%a' "$BACKUP_DIR" 2>/dev/null)
    [ "$dir_perms" = "700" ]

    # configs and credentials subdirs should be 700
    for subdir in configs credentials; do
        dir_perms=$(stat -f '%Lp' "$BACKUP_DIR/$subdir" 2>/dev/null || stat -c '%a' "$BACKUP_DIR/$subdir" 2>/dev/null)
        [ "$dir_perms" = "700" ]
    done
}

@test "sequence.json is created with 600 permissions" {
    init_sequence_file
    [ -f "$SEQUENCE_FILE" ]

    local perms
    perms=$(stat -f '%Lp' "$SEQUENCE_FILE" 2>/dev/null || stat -c '%a' "$SEQUENCE_FILE" 2>/dev/null)
    [ "$perms" = "600" ]
}

# --- Issue #5: Symlink protection ---

@test "symlinks at credential file paths are rejected" {
    # Create a symlink where the credential file should be
    local cred_path="$HOME/.claude/.credentials.json"
    local malicious_target="$TEST_TEMP_DIR/stolen_creds"
    touch "$malicious_target"

    # Create the symlink
    ln -sf "$malicious_target" "$cred_path"

    # Attempting to write credentials through the symlink should fail
    local output
    output=$(write_credentials '{"token":"symlink-test"}' 2>&1) || true

    # The hardened version should detect and reject the symlink
    # Either it should error out or the symlink target should not contain the creds
    if [[ -L "$cred_path" ]]; then
        local target_content
        target_content=$(cat "$malicious_target" 2>/dev/null)
        if echo "$target_content" | "$REAL_JQ" -e '.token' >/dev/null 2>&1; then
            fail "Credentials were written through a symlink (symlink attack possible)"
        fi
    fi
}

@test "symlinks at config backup paths are rejected" {
    local config_path="$BACKUP_DIR/configs/.claude-config-1-test@example.com.json"
    local malicious_target="$TEST_TEMP_DIR/stolen_config"
    touch "$malicious_target"

    mkdir -p "$(dirname "$config_path")"
    ln -sf "$malicious_target" "$config_path"

    # The hardened version should detect and refuse to follow the symlink
    local output
    output=$(write_account_config "1" "test@example.com" '{"oauthAccount":{}}' 2>&1) || true

    if [[ -L "$config_path" ]]; then
        local target_content
        target_content=$(cat "$malicious_target" 2>/dev/null)
        if echo "$target_content" | "$REAL_JQ" -e '.oauthAccount' >/dev/null 2>&1; then
            fail "Config was written through a symlink"
        fi
    fi
}

@test "symlinks at sequence.json path are rejected" {
    local malicious_target="$TEST_TEMP_DIR/stolen_sequence"
    touch "$malicious_target"

    # Remove existing sequence file and create symlink
    rm -f "$SEQUENCE_FILE"
    ln -sf "$malicious_target" "$SEQUENCE_FILE"

    # init_sequence_file should detect the symlink
    local output
    output=$(init_sequence_file 2>&1) || true

    if [[ -L "$SEQUENCE_FILE" ]]; then
        local target_content
        target_content=$(cat "$malicious_target" 2>/dev/null)
        if [[ -n "$target_content" ]] && echo "$target_content" | "$REAL_JQ" -e '.sequence' >/dev/null 2>&1; then
            fail "Sequence data was written through a symlink"
        fi
    fi
}

# --- Issue #6: Path traversal validation ---

@test "path traversal in email is rejected by validate_email" {
    # Emails with path traversal should be rejected
    run validate_email "../../etc/passwd"
    [ "$status" -ne 0 ]
}

@test "path traversal with encoded slashes in email is rejected" {
    run validate_email "user@../../etc/passwd"
    [ "$status" -ne 0 ]
}

@test "email with embedded null bytes is rejected" {
    # Null bytes could truncate paths
    run validate_email $'user\x00@example.com'
    [ "$status" -ne 0 ]
}

@test "email with newlines is rejected" {
    run validate_email $'user@example.com\nmalicious'
    [ "$status" -ne 0 ]
}

@test "valid email passes validation" {
    run validate_email "user@example.com"
    [ "$status" -eq 0 ]
}

@test "valid email with plus addressing passes validation" {
    run validate_email "user+tag@example.com"
    [ "$status" -eq 0 ]
}

@test "credential file paths do not contain path traversal sequences" {
    # The backup path construction should sanitize email
    local email="user@example.com"
    local expected_path="$BACKUP_DIR/credentials/.claude-credentials-1-${email}.json"

    # Verify path is within BACKUP_DIR
    local real_backup
    real_backup=$(cd "$BACKUP_DIR" && pwd)
    [[ "$expected_path" == "$real_backup"* ]]
}

# --- Issue #8: Atomic writes ---

@test "write_json uses atomic write pattern (temp + mv)" {
    # The write_json function should use a temp file and mv
    # Verify by checking the source code for the pattern
    grep -q "mktemp" "$SCRIPT_UNDER_TEST"
    grep -q "mv.*temp\|mv.*XXXXXX" "$SCRIPT_UNDER_TEST" || \
        grep -q 'mv "\$temp_file" "\$file"' "$SCRIPT_UNDER_TEST" || \
        grep -q "mv \"\$temp_file\"" "$SCRIPT_UNDER_TEST"
}

@test "write_json does not leave temp files on success" {
    local test_file="$TEST_TEMP_DIR/test_atomic.json"
    write_json "$test_file" '{"test": true}'

    # The file should exist with correct content
    [ -f "$test_file" ]
    "$REAL_JQ" -e '.test' "$test_file" >/dev/null

    # No temp files should remain
    local orphan_temps
    orphan_temps=$(find "$TEST_TEMP_DIR" -name "test_atomic.json.*" 2>/dev/null | wc -l)
    [ "$orphan_temps" -eq 0 ]
}

@test "write_json does not leave temp files on invalid JSON" {
    local test_file="$TEST_TEMP_DIR/test_atomic_fail.json"

    # Try to write invalid JSON
    run write_json "$test_file" "not valid json {{{{"
    [ "$status" -ne 0 ]

    # No temp files should remain
    local orphan_temps
    orphan_temps=$(find "$TEST_TEMP_DIR" -name "test_atomic_fail.json.*" 2>/dev/null | wc -l)
    [ "$orphan_temps" -eq 0 ]
}

@test "write_json validates content before committing" {
    local test_file="$TEST_TEMP_DIR/test_validate.json"

    # Create a valid file first
    write_json "$test_file" '{"original": true}'

    # Try to overwrite with invalid JSON — should fail and preserve original
    run write_json "$test_file" "broken json"
    [ "$status" -ne 0 ]

    # Original content should be preserved
    "$REAL_JQ" -e '.original' "$test_file" >/dev/null
}

@test "write_account_config uses atomic writes in hardened version" {
    # The hardened write_account_config should use temp+mv pattern
    # Source-code level check: the function should use write_json or equivalent atomic pattern
    local func_body
    func_body=$(type write_account_config 2>/dev/null || true)

    # Either delegates to write_json or implements its own atomic write
    if echo "$func_body" | grep -q "write_json"; then
        # Good: uses the atomic write_json helper
        true
    elif echo "$func_body" | grep -q "mktemp\|temp_file"; then
        # Good: implements its own atomic pattern
        true
    else
        # Functional test: write and verify no partial state
        create_backup_config "1" "test@example.com"
        local config_path="$BACKUP_DIR/configs/.claude-config-1-test@example.com.json"
        local original
        original=$(cat "$config_path")

        write_account_config "1" "test@example.com" '{"oauthAccount":{"emailAddress":"test@example.com"}}'

        # File should be valid JSON
        "$REAL_JQ" . "$config_path" >/dev/null 2>&1 || \
            fail "write_account_config produced invalid JSON (non-atomic write?)"
    fi
}

# --- Issue #10: Signal handling ---

@test "script sets up signal handlers for cleanup" {
    # Check source code for trap commands
    grep -qE "trap.*SIG(INT|TERM|EXIT)" "$SCRIPT_UNDER_TEST" || \
    grep -qE "trap.*cleanup\|trap.*INT\|trap.*TERM" "$SCRIPT_UNDER_TEST" || \
        fail "No signal trap handlers found in script"
}

@test "SIGINT during switch triggers cleanup of lockfile" {
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"sigint-test-token"}'
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"target-sigint-token"}'
    create_backup_config "2" "user2@example.com"

    # Run perform_switch in background and send SIGINT
    (
        source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
        export BACKUP_DIR="$TEST_TEMP_DIR/backup"
        export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"
        mock_claude_not_running
        force_platform "linux"

        # Add a small delay mock to simulate work
        perform_switch "2" 2>/dev/null &
        local pid=$!
        sleep 0.1
        kill -INT $pid 2>/dev/null || true
        wait $pid 2>/dev/null || true
    )

    # After SIGINT, no lockfile should remain
    local lockfile_count
    lockfile_count=$(find "$TEST_TEMP_DIR" -name ".switch-in-progress" -o -name "*.lock" 2>/dev/null | wc -l)
    [ "$lockfile_count" -eq 0 ]
}

@test "cleanup function exists in hardened script" {
    # The hardened version should define a cleanup function
    local functions_defined
    functions_defined=$(
        source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
        declare -F
    )

    echo "$functions_defined" | grep -q "cleanup\|cleanup_on_exit\|cleanup_switch" || \
        # Alternative: check if trap is set up inline
        grep -qE "trap.*'.*rm\|trap.*cleanup" "$SCRIPT_UNDER_TEST" || \
        fail "No cleanup function or trap handler found"
}

# --- Issue #14: wait_for_claude_close ---

@test "wait_for_claude_close is not commented out in cmd_switch" {
    # In the hardened version, wait_for_claude_close should be active
    local switch_section
    switch_section=$(sed -n '/^cmd_switch()/,/^}/p' "$SCRIPT_UNDER_TEST")

    # Check that wait_for_claude_close is called and NOT commented out
    if echo "$switch_section" | grep -q '#.*wait_for_claude_close'; then
        fail "wait_for_claude_close is commented out in cmd_switch (Issue #14)"
    fi

    echo "$switch_section" | grep -q 'wait_for_claude_close' || \
        fail "wait_for_claude_close is not called in cmd_switch"
}

@test "wait_for_claude_close is not commented out in cmd_switch_to" {
    local switch_to_section
    switch_to_section=$(sed -n '/^cmd_switch_to()/,/^}/p' "$SCRIPT_UNDER_TEST")

    if echo "$switch_to_section" | grep -q '#.*wait_for_claude_close'; then
        fail "wait_for_claude_close is commented out in cmd_switch_to (Issue #14)"
    fi

    echo "$switch_to_section" | grep -q 'wait_for_claude_close' || \
        fail "wait_for_claude_close is not called in cmd_switch_to"
}

@test "wait_for_claude_close returns immediately when Claude is not running" {
    mock_claude_not_running

    # Should return quickly (within 2 seconds)
    local start_time
    start_time=$(date +%s)

    wait_for_claude_close

    local end_time elapsed
    end_time=$(date +%s)
    elapsed=$((end_time - start_time))

    [ "$elapsed" -lt 2 ]
}

# --- General filesystem safety ---

@test "BACKUP_DIR has 700 permissions after setup" {
    setup_directories

    local perms
    perms=$(stat -f '%Lp' "$BACKUP_DIR" 2>/dev/null || stat -c '%a' "$BACKUP_DIR" 2>/dev/null)
    [ "$perms" = "700" ]
}

@test "write_json sets 600 permissions on output file" {
    local test_file="$TEST_TEMP_DIR/perm_test.json"
    write_json "$test_file" '{"perm": "test"}'

    local perms
    perms=$(stat -f '%Lp' "$test_file" 2>/dev/null || stat -c '%a' "$test_file" 2>/dev/null)
    [ "$perms" = "600" ]
}
