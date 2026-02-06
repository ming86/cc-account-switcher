#!/usr/bin/env bash
# Mock functions for cc-account-switcher BATS tests

# --- Platform Override Functions ---

# Force platform detection to return a specific platform
# Usage: force_platform "macos" | "linux" | "wsl"
force_platform() {
    local platform="$1"
    eval "detect_platform() { echo '$platform'; }"
    export -f detect_platform
    # Also cache it if the hardened script uses caching
    export _CACHED_PLATFORM="$platform"
}

# --- macOS Security Command Mock ---

# Mock keychain storage: uses flat files instead of macOS Keychain
# Tracks how credentials are passed (stdin vs CLI args)
MOCK_SECURITY_STORE_DIR=""
MOCK_SECURITY_CALL_LOG=""

setup_mock_security() {
    MOCK_SECURITY_STORE_DIR="$(mktemp -d)"
    MOCK_SECURITY_CALL_LOG="$MOCK_SECURITY_STORE_DIR/.call_log"
    touch "$MOCK_SECURITY_CALL_LOG"
    export MOCK_SECURITY_STORE_DIR MOCK_SECURITY_CALL_LOG

    # Create the mock security binary
    local mock_bin="$MOCK_SECURITY_STORE_DIR/security"
    cat > "$mock_bin" <<'MOCK_SCRIPT'
#!/usr/bin/env bash
# Mock macOS security command
STORE_DIR="$MOCK_SECURITY_STORE_DIR"
LOG="$MOCK_SECURITY_CALL_LOG"

# Log the full command for inspection
echo "security $*" >> "$LOG"

case "$1" in
    add-generic-password)
        # Parse arguments
        local service="" account="" password="" update=false use_stdin=false
        shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -U) update=true; shift ;;
                -s) service="$2"; shift 2 ;;
                -a) account="$2"; shift 2 ;;
                -w)
                    if [[ $# -gt 1 && "$2" != -* ]]; then
                        # Password passed as CLI argument (INSECURE!)
                        password="$2"
                        echo "CLI_ARG_PASSWORD" >> "$LOG"
                        shift 2
                    else
                        # Password will be read from stdin (SECURE)
                        read -r password
                        echo "STDIN_PASSWORD" >> "$LOG"
                        shift
                    fi
                    ;;
                *) shift ;;
            esac
        done
        # Store the credential
        local safe_service="${service//\//_}"
        printf '%s' "$password" > "$STORE_DIR/$safe_service"
        ;;
    find-generic-password)
        local service=""
        shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -s) service="$2"; shift 2 ;;
                -w) shift ;;
                *) shift ;;
            esac
        done
        local safe_service="${service//\//_}"
        if [[ -f "$STORE_DIR/$safe_service" ]]; then
            cat "$STORE_DIR/$safe_service"
        else
            exit 44  # Item not found
        fi
        ;;
    delete-generic-password)
        local service=""
        shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -s) service="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        local safe_service="${service//\//_}"
        rm -f "$STORE_DIR/$safe_service"
        ;;
esac
MOCK_SCRIPT
    chmod +x "$mock_bin"
    export PATH="$MOCK_SECURITY_STORE_DIR:$PATH"
}

teardown_mock_security() {
    if [[ -n "$MOCK_SECURITY_STORE_DIR" && -d "$MOCK_SECURITY_STORE_DIR" ]]; then
        rm -rf "$MOCK_SECURITY_STORE_DIR"
    fi
}

# Check if security command received credentials via stdin (secure) or CLI args (insecure)
security_used_stdin() {
    grep -q "STDIN_PASSWORD" "$MOCK_SECURITY_CALL_LOG" 2>/dev/null
}

security_used_cli_args() {
    grep -q "CLI_ARG_PASSWORD" "$MOCK_SECURITY_CALL_LOG" 2>/dev/null
}

# --- jq Mock with Call Counting ---

JQ_CALL_COUNT_FILE=""

setup_mock_jq_counter() {
    JQ_CALL_COUNT_FILE="$(mktemp)"
    echo "0" > "$JQ_CALL_COUNT_FILE"
    export JQ_CALL_COUNT_FILE

    local real_jq
    real_jq="$(command -v jq)"

    # Create wrapper that counts calls
    local mock_dir
    mock_dir="$(mktemp -d)"
    cat > "$mock_dir/jq" <<MOCK_SCRIPT
#!/usr/bin/env bash
# Increment counter
count=\$(cat "$JQ_CALL_COUNT_FILE")
echo \$((count + 1)) > "$JQ_CALL_COUNT_FILE"
# Pass through to real jq
exec "$real_jq" "\$@"
MOCK_SCRIPT
    chmod +x "$mock_dir/jq"
    export PATH="$mock_dir:$PATH"
    export MOCK_JQ_DIR="$mock_dir"
}

get_jq_call_count() {
    cat "$JQ_CALL_COUNT_FILE" 2>/dev/null || echo "0"
}

teardown_mock_jq_counter() {
    rm -f "$JQ_CALL_COUNT_FILE"
    if [[ -n "${MOCK_JQ_DIR:-}" ]]; then
        rm -rf "$MOCK_JQ_DIR"
    fi
}

# --- GPG Mock ---

MOCK_GPG_DIR=""

setup_mock_gpg() {
    MOCK_GPG_DIR="$(mktemp -d)"
    export MOCK_GPG_DIR

    # Create a mock gpg that uses simple base64 encoding (NOT real encryption)
    # This lets tests verify that encryption is being called without requiring GPG setup
    cat > "$MOCK_GPG_DIR/gpg" <<'MOCK_SCRIPT'
#!/usr/bin/env bash
# Mock gpg - uses base64 to simulate encrypt/decrypt

encrypt=false
decrypt=false
recipient=""
output=""
passphrase=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --encrypt|-e) encrypt=true; shift ;;
        --decrypt|-d) decrypt=true; shift ;;
        --symmetric|-c) encrypt=true; shift ;;
        --recipient|-r) recipient="$2"; shift 2 ;;
        --output|-o) output="$2"; shift 2 ;;
        --passphrase) passphrase="$2"; shift 2 ;;
        --batch|--yes|--quiet|--armor|-a) shift ;;
        --passphrase-fd) shift 2 ;;
        *) shift ;;
    esac
done

if $encrypt; then
    # "Encrypt" by base64 encoding with a marker prefix
    input=$(cat)
    encoded=$(echo "$input" | base64)
    result="GPG_ENCRYPTED:${encoded}"
    if [[ -n "$output" ]]; then
        echo "$result" > "$output"
    else
        echo "$result"
    fi
elif $decrypt; then
    # "Decrypt" by base64 decoding, stripping the marker
    input=$(cat)
    if [[ "$input" == GPG_ENCRYPTED:* ]]; then
        encoded="${input#GPG_ENCRYPTED:}"
        echo "$encoded" | base64 --decode
    else
        echo "gpg: decryption failed: not a GPG-encrypted message" >&2
        exit 2
    fi
fi
MOCK_SCRIPT
    chmod +x "$MOCK_GPG_DIR/gpg"
    export PATH="$MOCK_GPG_DIR:$PATH"
}

teardown_mock_gpg() {
    if [[ -n "${MOCK_GPG_DIR:-}" && -d "$MOCK_GPG_DIR" ]]; then
        rm -rf "$MOCK_GPG_DIR"
    fi
}

# --- uname Mock for Platform Detection Caching Tests ---

MOCK_UNAME_DIR=""
UNAME_CALL_COUNT_FILE=""

setup_mock_uname() {
    local platform_output="${1:-Darwin}"
    UNAME_CALL_COUNT_FILE="$(mktemp)"
    echo "0" > "$UNAME_CALL_COUNT_FILE"
    export UNAME_CALL_COUNT_FILE

    MOCK_UNAME_DIR="$(mktemp -d)"
    export MOCK_UNAME_DIR

    cat > "$MOCK_UNAME_DIR/uname" <<MOCK_SCRIPT
#!/usr/bin/env bash
count=\$(cat "$UNAME_CALL_COUNT_FILE")
echo \$((count + 1)) > "$UNAME_CALL_COUNT_FILE"
if [[ "\${1:-}" == "-s" || -z "\${1:-}" ]]; then
    echo "$platform_output"
else
    /usr/bin/uname "\$@"
fi
MOCK_SCRIPT
    chmod +x "$MOCK_UNAME_DIR/uname"
    export PATH="$MOCK_UNAME_DIR:$PATH"
}

get_uname_call_count() {
    cat "$UNAME_CALL_COUNT_FILE" 2>/dev/null || echo "0"
}

teardown_mock_uname() {
    rm -f "$UNAME_CALL_COUNT_FILE"
    if [[ -n "${MOCK_UNAME_DIR:-}" ]]; then
        rm -rf "$MOCK_UNAME_DIR"
    fi
}

# --- Claude Process Detection Mock ---

# Mock is_claude_running to always return false (Claude not running)
mock_claude_not_running() {
    is_claude_running() { return 1; }
    export -f is_claude_running
}

# Mock is_claude_running to always return true (Claude is running)
mock_claude_running() {
    is_claude_running() { return 0; }
    export -f is_claude_running
}

# --- Fixture Helpers ---

# Create a valid sequence.json fixture at a given path
create_sequence_fixture() {
    local path="$1"
    local num_accounts="${2:-2}"
    local active="${3:-1}"

    local accounts="{}"
    local sequence="[]"
    local real_jq="${REAL_JQ:-$(command -v jq)}"

    for ((i = 1; i <= num_accounts; i++)); do
        accounts=$(echo "$accounts" | "$real_jq" \
            --arg num "$i" \
            --arg email "user${i}@example.com" \
            --arg uuid "uuid-${i}" \
            '.[$num] = {email: $email, uuid: $uuid, added: "2025-01-01T00:00:00Z"}')
        sequence=$(echo "$sequence" | "$real_jq" --arg num "$i" '. += [$num | tonumber]')
    done

    "$real_jq" -n \
        --argjson active "$active" \
        --argjson accounts "$accounts" \
        --argjson sequence "$sequence" \
        '{
            activeAccountNumber: $active,
            lastUpdated: "2025-01-01T00:00:00Z",
            sequence: $sequence,
            accounts: $accounts
        }' > "$path"
}

# Create a valid .claude.json fixture at a given path
create_claude_config_fixture() {
    local path="$1"
    local email="${2:-test@example.com}"
    local uuid="${3:-test-uuid-1234}"

    cat > "$path" <<EOF
{
  "oauthAccount": {
    "emailAddress": "$email",
    "accountUuid": "$uuid",
    "organizationName": "Test Org"
  }
}
EOF
}
