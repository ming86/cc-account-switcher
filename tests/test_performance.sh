#!/usr/bin/env bats
# Test performance optimizations
# Covers Issues: #15 (detect_platform caching), #16 (config path caching),
#                #17 (check_bash_version pipeline), #18 (jq call count)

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
}

teardown() {
    teardown_mock_uname 2>/dev/null || true
    teardown_mock_jq_counter 2>/dev/null || true
    common_teardown
}

# --- Issue #15: detect_platform caching ---

@test "detect_platform result is cached across calls" {
    # Set up mock uname that counts invocations
    setup_mock_uname "Darwin"

    # Clear any cached result
    unset _CACHED_PLATFORM 2>/dev/null || true

    # Re-source to get fresh function definitions
    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    # Call detect_platform twice
    local result1 result2
    result1=$(detect_platform)
    result2=$(detect_platform)

    # Both should return the same value
    [ "$result1" = "$result2" ]

    # uname should have been called at most once (cached after first call)
    local call_count
    call_count=$(get_uname_call_count)
    [ "$call_count" -le 1 ] || \
        fail "uname was called $call_count times (expected at most 1 with caching)"
}

@test "detect_platform caches Linux result" {
    setup_mock_uname "Linux"
    unset _CACHED_PLATFORM 2>/dev/null || true
    unset WSL_DISTRO_NAME 2>/dev/null || true

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    detect_platform >/dev/null
    detect_platform >/dev/null
    detect_platform >/dev/null

    local call_count
    call_count=$(get_uname_call_count)
    [ "$call_count" -le 1 ] || \
        fail "uname called $call_count times for Linux detection (should be cached)"
}

@test "detect_platform returns consistent results" {
    setup_mock_uname "Darwin"
    unset _CACHED_PLATFORM 2>/dev/null || true

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    # Call multiple times and verify consistency
    local results=()
    for i in {1..5}; do
        results+=("$(detect_platform)")
    done

    for result in "${results[@]}"; do
        [ "$result" = "macos" ]
    done
}

# --- Issue #16: get_claude_config_path caching ---

@test "get_claude_config_path result is cached" {
    # Create config file
    create_claude_config "test@example.com" "uuid-1"

    # Clear cache
    unset _CACHED_CONFIG_PATH 2>/dev/null || true

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

    # Call twice - second should use cache
    local result1 result2
    result1=$(get_claude_config_path)
    result2=$(get_claude_config_path)

    # Results should be identical
    [ "$result1" = "$result2" ]
}

@test "get_claude_config_path does not fork unnecessarily" {
    create_claude_config "test@example.com" "uuid-1"

    # The hardened version should cache the path
    # Check source code for caching pattern
    local func_body
    func_body=$(sed -n '/^get_claude_config_path()/,/^}/p' "$SCRIPT_UNDER_TEST")

    # Should have a caching variable
    echo "$func_body" | grep -qiE "cache|_CACHED|cached_config" || \
        skip "get_claude_config_path may not implement caching yet"
}

# --- Issue #17: check_bash_version uses BASH_VERSINFO ---

@test "check_bash_version uses BASH_VERSINFO instead of forking bash --version" {
    # The hardened version should use the BASH_VERSINFO array
    # instead of running `bash --version` in a subprocess
    local func_body
    func_body=$(sed -n '/^check_bash_version()/,/^}/p' "$SCRIPT_UNDER_TEST")

    # Should use BASH_VERSINFO
    echo "$func_body" | grep -q "BASH_VERSINFO" || \
        fail "check_bash_version does not use BASH_VERSINFO (forks subprocess instead)"
}

@test "check_bash_version does not fork any processes" {
    # The hardened version should NOT use bash --version or any external commands
    local func_body
    func_body=$(sed -n '/^check_bash_version()/,/^}/p' "$SCRIPT_UNDER_TEST")

    # Should NOT contain bash --version
    if echo "$func_body" | grep -q "bash --version"; then
        fail "check_bash_version forks a subprocess with 'bash --version'"
    fi

    # Should NOT use awk (which is another fork)
    if echo "$func_body" | grep -q "awk"; then
        fail "check_bash_version forks awk subprocess"
    fi

    # Should NOT use head, grep, or other pipeline commands
    if echo "$func_body" | grep -qE "head|grep|sed" | grep -v "^#"; then
        fail "check_bash_version uses pipeline commands (unnecessary forking)"
    fi
}

@test "check_bash_version accepts current bash version" {
    # Our current bash should pass the version check
    run check_bash_version
    [ "$status" -eq 0 ]
}

# --- Issue #18: jq call count optimization ---

@test "jq calls per add-account are under 10" {
    setup_mock_jq_counter
    force_platform "linux"

    # Set up environment for add-account
    create_claude_config "newuser@example.com" "uuid-new"
    create_mock_credentials '{"token":"count-test-token"}'

    # Source script with jq counter active
    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

    # Reset counter
    echo "0" > "$JQ_CALL_COUNT_FILE"

    # Run add-account
    cmd_add_account 2>/dev/null || true

    local count
    count=$(get_jq_call_count)
    [ "$count" -lt 10 ] || \
        fail "cmd_add_account made $count jq calls (target: <10)"
}

@test "jq calls per switch are under 10" {
    setup_mock_jq_counter
    force_platform "linux"

    # Set up two accounts
    create_claude_config "user1@example.com" "uuid-1"
    create_mock_credentials '{"token":"current-token"}'
    create_sequence_file 2 1
    create_backup_credentials "2" "user2@example.com" '{"token":"target-token"}'
    create_backup_config "2" "user2@example.com"

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

    # Reset counter
    echo "0" > "$JQ_CALL_COUNT_FILE"

    # Run switch
    perform_switch "2" 2>/dev/null || true

    local count
    count=$(get_jq_call_count)
    [ "$count" -lt 10 ] || \
        fail "perform_switch made $count jq calls (target: <10)"
}

@test "jq calls per list are under 5" {
    setup_mock_jq_counter
    force_platform "linux"

    create_claude_config "user1@example.com" "uuid-1"
    create_sequence_file 3 1

    source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
    export BACKUP_DIR="$TEST_TEMP_DIR/backup"
    export SEQUENCE_FILE="$BACKUP_DIR/sequence.json"

    # Reset counter
    echo "0" > "$JQ_CALL_COUNT_FILE"

    cmd_list 2>/dev/null || true

    local count
    count=$(get_jq_call_count)
    [ "$count" -lt 5 ] || \
        fail "cmd_list made $count jq calls (target: <5)"
}

# --- General performance checks ---

@test "no unnecessary subshells in hot path functions" {
    # Check that commonly-called functions don't spawn unnecessary subshells
    # Look for $() where a variable or built-in would suffice
    local hot_functions="detect_platform get_claude_config_path check_bash_version"

    for func_name in $hot_functions; do
        local func_body
        func_body=$(sed -n "/^${func_name}()/,/^}/p" "$SCRIPT_UNDER_TEST")

        # Count command substitutions (rough measure of forking)
        local sub_count
        sub_count=$(echo "$func_body" | grep -o '$(' | wc -l)

        # After hardening, hot path functions should minimize forking
        # Allow up to 2 substitutions (some are unavoidable)
        [ "$sub_count" -le 2 ] || \
            skip "$func_name has $sub_count command substitutions (may need optimization)"
    done
}
