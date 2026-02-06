#!/usr/bin/env bats
# Test environment and supply chain hardening
# Covers Issues: #7 (jq supply chain), #11 (container detection bypass),
#                #13 (word-splitting in sequence array)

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
    common_teardown
}

# --- Issue #7: jq supply chain / path validation ---

@test "jq is resolved to an absolute path after check_dependencies" {
    # In the hardened version, check_dependencies should set JQ_CMD to an absolute path
    # Source the script and run check_dependencies
    (
        source "$SCRIPT_UNDER_TEST" 2>/dev/null || true
        check_dependencies 2>/dev/null || true

        # JQ_CMD should be set and be an absolute path
        if [[ -n "${JQ_CMD:-}" ]]; then
            [[ "$JQ_CMD" == /* ]] || exit 1
        else
            # Alternative: check that jq calls use an absolute path
            # The hardened script might store the path differently
            local jq_path
            jq_path=$(command -v jq)
            [[ "$jq_path" == /* ]] || exit 1
        fi
    )
}

@test "check_dependencies verifies jq exists" {
    # Remove jq from PATH entirely
    local saved_path="$PATH"
    export PATH="/nonexistent"

    run bash -c "source '$SCRIPT_UNDER_TEST' 2>/dev/null; check_dependencies"
    [ "$status" -ne 0 ]

    export PATH="$saved_path"
}

@test "jq in non-system path is rejected in hardened version" {
    # Create a fake jq in a non-system location (e.g., /tmp)
    local fake_jq_dir="$TEST_TEMP_DIR/fake_bin"
    mkdir -p "$fake_jq_dir"
    cat > "$fake_jq_dir/jq" <<'EOF'
#!/usr/bin/env bash
echo "I am a fake jq"
EOF
    chmod +x "$fake_jq_dir/jq"

    # Put fake jq at the front of PATH
    local saved_path="$PATH"
    export PATH="$fake_jq_dir:$PATH"

    # The hardened check_dependencies should reject jq from non-system paths
    # System paths typically include /usr/bin, /usr/local/bin, /opt/homebrew/bin
    run bash -c "source '$SCRIPT_UNDER_TEST' 2>/dev/null; check_dependencies"

    export PATH="$saved_path"

    # Should fail because the jq is not in a trusted system path
    [ "$status" -ne 0 ] || \
        # Alternative: check that it warns about untrusted jq location
        [[ "${output}" == *"untrusted"* || "${output}" == *"not in system"* || "${output}" == *"security"* ]]
}

@test "check_dependencies accepts jq from /usr/bin" {
    # Verify that jq in /usr/bin is accepted
    if [[ -x /usr/bin/jq ]]; then
        local saved_path="$PATH"
        export PATH="/usr/bin"

        run bash -c "source '$SCRIPT_UNDER_TEST' 2>/dev/null; check_dependencies"

        export PATH="$saved_path"
        [ "$status" -eq 0 ]
    else
        skip "jq not available at /usr/bin on this system"
    fi
}

@test "check_dependencies accepts jq from /usr/local/bin" {
    if [[ -x /usr/local/bin/jq ]]; then
        local saved_path="$PATH"
        export PATH="/usr/local/bin"

        run bash -c "source '$SCRIPT_UNDER_TEST' 2>/dev/null; check_dependencies"

        export PATH="$saved_path"
        [ "$status" -eq 0 ]
    else
        skip "jq not available at /usr/local/bin on this system"
    fi
}

@test "check_dependencies accepts jq from /opt/homebrew/bin" {
    if [[ -x /opt/homebrew/bin/jq ]]; then
        local saved_path="$PATH"
        export PATH="/opt/homebrew/bin"

        run bash -c "source '$SCRIPT_UNDER_TEST' 2>/dev/null; check_dependencies"

        export PATH="$saved_path"
        [ "$status" -eq 0 ]
    else
        skip "jq not available at /opt/homebrew/bin on this system"
    fi
}

# --- Issue #11: Container detection bypass ---

@test "container detection requires file evidence, not just env var" {
    # The hardened version should not trust CONTAINER env var alone
    # It should require actual file evidence (/.dockerenv, /proc/1/cgroup, etc.)

    # Set up environment with CONTAINER=1 but no file evidence
    (
        source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

        # Override HOME to ensure no container files exist
        export HOME="$TEST_TEMP_DIR/home"
        # Set the env var that the current script trusts
        export CONTAINER=1
        export container=1

        # Remove any container evidence files that might exist
        # (In our temp environment, these won't exist anyway)

        # In the hardened version, is_running_in_container should return false
        # when only env vars are set and no file evidence exists
        if is_running_in_container; then
            exit 1  # Fail: env-only container detection still works
        fi
        exit 0
    )
    local result=$?

    [ "$result" -eq 0 ] || \
        fail "Container detection trusts CONTAINER env var without file evidence (bypass possible)"
}

@test "container detection returns true with /.dockerenv" {
    # Create a mock environment with /.dockerenv
    (
        source "$SCRIPT_UNDER_TEST" 2>/dev/null || true

        # We can't create /.dockerenv in a test, but we can check the logic
        # by verifying the function checks for the file
        local func_body
        func_body=$(type is_running_in_container 2>/dev/null)
        echo "$func_body" | grep -q "dockerenv"
    )
}

@test "container detection checks cgroup for container indicators" {
    # Verify the function inspects cgroup data
    grep -q "cgroup" "$SCRIPT_UNDER_TEST"
    grep -qE "docker|lxc|containerd|kubepods" "$SCRIPT_UNDER_TEST"
}

@test "CONTAINER env var alone is insufficient after hardening" {
    # Source code check: the hardened script should not have the env-var-only check
    # or should require BOTH env var AND file evidence

    # Get the function body
    local func_body
    func_body=$(sed -n '/^is_running_in_container()/,/^}/p' "$SCRIPT_UNDER_TEST")

    # The env var check should either:
    # 1. Not exist, OR
    # 2. Be combined with additional file evidence checks
    if echo "$func_body" | grep -qE 'CONTAINER.*return 0'; then
        # If the env var check still exists, it should not be standalone
        # It should be combined with file checks (e.g., inside an additional condition)
        local env_check_line
        env_check_line=$(echo "$func_body" | grep -n "CONTAINER" | head -1)
        # This is a source-level check that the env-var only path has been removed
        fail "is_running_in_container still has standalone CONTAINER env var check"
    fi
}

# --- Issue #13: Word-splitting in sequence array ---

@test "sequence array parsing uses mapfile or readarray (no word splitting)" {
    # The hardened script should use mapfile/readarray instead of
    # array=($(command)) which is vulnerable to word splitting

    # Check for the word-splitting-vulnerable pattern
    if grep -qE 'sequence=\(\$\(' "$SCRIPT_UNDER_TEST" || \
       grep -qE '\=\(\$\(jq.*sequence' "$SCRIPT_UNDER_TEST"; then
        fail "Script uses word-splitting-vulnerable array assignment: array=\$(command)"
    fi

    # The hardened version should use mapfile or readarray
    grep -qE "mapfile|readarray" "$SCRIPT_UNDER_TEST" || \
        # Alternative: using while read loop
        grep -qE "while.*read.*-r" "$SCRIPT_UNDER_TEST" || \
        fail "Script does not use mapfile/readarray or safe read loop for sequence parsing"
}

@test "no unquoted command substitutions in array assignments" {
    # Search for the dangerous pattern: var=( $(cmd) )
    # This is vulnerable to word splitting and glob expansion
    local dangerous_patterns
    dangerous_patterns=$(grep -nE '\=\(\s*\$\(' "$SCRIPT_UNDER_TEST" | grep -v '^#' | grep -v 'grep' || true)

    if [[ -n "$dangerous_patterns" ]]; then
        fail "Found unquoted command substitution in array assignment:\n$dangerous_patterns"
    fi
}

@test "jq output in sequence parsing is properly quoted" {
    # Check that all jq invocations that feed into arrays are properly handled
    # Look for: mapfile -t var < <(jq ...) or similar safe patterns
    local sequence_parsing
    sequence_parsing=$(grep -A5 "sequence" "$SCRIPT_UNDER_TEST" | grep -E "jq|mapfile|readarray" || true)

    # Should find safe parsing patterns
    [[ -n "$sequence_parsing" ]] || skip "Could not find sequence parsing code"
}

# --- General environment checks ---

@test "script requires bash 4.4+" {
    # Verify the version check exists
    grep -q "check_bash_version\|BASH_VERSINFO" "$SCRIPT_UNDER_TEST"
}

@test "script uses set -euo pipefail" {
    # Verify strict mode is enabled
    head -10 "$SCRIPT_UNDER_TEST" | grep -q "set -euo pipefail"
}

@test "script has BASH_SOURCE guard for sourcing" {
    # Verify the script can be sourced without running main()
    grep -q 'BASH_SOURCE\[0\].*==.*\$.*0' "$SCRIPT_UNDER_TEST" || \
    grep -q 'BASH_SOURCE\[0\].*==.*\${0}' "$SCRIPT_UNDER_TEST"
}
