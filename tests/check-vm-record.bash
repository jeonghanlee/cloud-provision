#!/usr/bin/env bash
#
# Verifies the guest record writer (bin/vm_record.bash) and its lifecycle hooks
# in bin/create_vm.bash.
#
# Replaced command boundary: virsh only, a small stateful stand-in that keeps a
# domain state in a file. The writer, the option parsing, the lifecycle
# commands (-S, -c, --record-event), and the record files all run for real, and
# every written record is read by the real read-only checker of the
# agent-collaboration skill (scripts/check_vm_records.pl), whose verdict is
# compared with the expected class. The provisioning path itself needs
# virt-install and a base image, so the creation record is written here by the
# real writer function with the clock fixed by VM_RECORD_NOW; the connection of
# that function to provisioning is proved by a live creation.
#
# VM_RECORDS_CHECKER overrides the checker location.

set -euo pipefail

declare -g SCRIPT_DIR
declare -g TOP
declare -g WORKSPACE
declare -g FAKEBIN
declare -g IMAGES
declare -g STATE_DIR
declare -g CHECKER
declare -g CASE_OUTPUT=""
declare -g CASE_RC=0
declare -g TEST_TOTAL=0
declare -g TEST_PASSED=0
declare -g TEST_FAILED=0
declare -ag FAILED_DETAILS=()

declare -gr GUEST="lab-rocky8-rec1"
declare -gr FIXED_NOW_CREATE="2026-12-06T09:30:00Z"
declare -gr FIXED_NOW_LATER="2026-12-06T10:00:00Z"
declare -gr FIXED_NOW_END="2026-12-06T12:00:00Z"
declare -gr FUTURE_VALID_UNTIL="2099-01-01T00:00:00Z"
declare -ar PROVIDER=(
    --provider-runtime claude
    --provider-session-id "provider-session-0001"
    --provider-display-name "provider-name"
)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECKER="${VM_RECORDS_CHECKER:-${HOME}/.claude/skills/agent-collaboration/scripts/check_vm_records.pl}"

function cleanup {
    local rc=$?
    if [[ -n "${WORKSPACE:-}" && -d "${WORKSPACE}" ]]; then
        if [[ "${rc}" -ne 0 || "${KEEP_WORKSPACE:-0}" -eq 1 ]]; then
            printf "Workspace retained: %s\n" "${WORKSPACE}" >&2
        else
            rm -rf -- "${WORKSPACE:?}"
        fi
    fi
    return "${rc}"
}

trap cleanup EXIT

function record_pass {
    TEST_TOTAL=$((TEST_TOTAL + 1))
    TEST_PASSED=$((TEST_PASSED + 1))
    printf "[ PASS ] %s\n" "$1"
}

function record_fail {
    TEST_TOTAL=$((TEST_TOTAL + 1))
    TEST_FAILED=$((TEST_FAILED + 1))
    FAILED_DETAILS+=("$1: $2")
    printf "[ FAIL ] %s\n" "$1" >&2
    printf "  %s\n" "$2" >&2
}

function expect_contains {
    local name="$1"
    local content="$2"
    local expected="$3"

    if [[ "${content}" == *"${expected}"* ]]; then
        record_pass "${name}"
    else
        record_fail "${name}" "missing: ${expected} in: ${content}"
    fi
}

function expect_equal {
    local name="$1"
    local actual="$2"
    local expected="$3"

    if [[ "${actual}" == "${expected}" ]]; then
        record_pass "${name}"
    else
        record_fail "${name}" "expected '${expected}', got '${actual}'"
    fi
}

function write_fake_virsh {
    cat > "${FAKEBIN}/virsh" <<'EOF'
#!/usr/bin/env bash
# Stateful stand-in for virsh: one domain whose state lives in a file.
set -e
state_file="${FAKE_STATE_DIR}/state"
args=()
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--connect" ]]; then
        shift 2
        continue
    fi
    args+=("$1")
    shift
done
case "${args[0]}" in
    uri) printf "qemu:///system\n" ;;
    dominfo) [[ -f "${state_file}" ]] ;;
    domstate) [[ -f "${state_file}" ]] && cat "${state_file}" ;;
    domiflist)
        printf " Interface   Type      Source   Model    MAC\n"
        printf -- "-------------------------------------------------------\n"
        printf " vnet0       network   lab      virtio   52:54:00:aa:bb:cc\n"
        ;;
    shutdown) printf "shut off\n" > "${state_file}" ;;
    destroy) printf "shut off\n" > "${state_file}" ;;
    undefine) rm -f "${state_file}" ;;
    list)
        if [[ -f "${state_file}" ]]; then
            printf "%s\n" "${FAKE_DOMAIN_NAME}"
        fi
        ;;
    net-dumpxml) printf "<network><name>lab</name><ip address='192.168.123.1'><dhcp></dhcp></ip></network>\n" ;;
    net-dhcp-leases) printf " Expiry Time   MAC address   Protocol   IP address   Hostname   Client ID\n---\n" ;;
    start) printf "running\n" > "${state_file}" ;;
    *) printf "unexpected virsh command: %s\n" "${args[*]}" >&2; exit 2 ;;
esac
EOF
    chmod +x "${FAKEBIN}/virsh"
}

# Runs create_vm.bash for the test guest with the stand-in virsh.
function run_create_vm {
    CASE_RC=0
    CASE_OUTPUT="$(
        FAKE_STATE_DIR="${STATE_DIR}" \
        FAKE_DOMAIN_NAME="${GUEST}" \
        PATH="${FAKEBIN}:${PATH}" \
        HOME="${WORKSPACE}/home" \
        USER="$(id -un)" \
        REQUIRED_GROUP="$(id -gn)" \
        VM_WAIT_SHUTDOWN_ATTEMPTS=2 \
        VM_WAIT_SHUTDOWN_INTERVAL_SECONDS=1 \
        VM_WAIT_IP_ATTEMPTS=1 \
        VM_WAIT_IP_INTERVAL_SECONDS=1 \
        VM_RECORD_NOW="${VM_RECORD_NOW:-${FIXED_NOW_LATER}}" \
        "${TOP}/bin/create_vm.bash" -o rocky8 -n rec1 -d "${IMAGES}" -p lab "$@" 2>&1
    )" || CASE_RC=$?
}

# Writes the creation record through the real writer, as provisioning does.
function write_created_record {
    (
        # shellcheck disable=SC1091
        source "${TOP}/bin/vm_record.bash"
        REC_REQ_RUNTIME="claude"
        REC_REQ_LAUNCHER="personal"
        REC_REQ_SESSION_ID="requester-session-0001"
        REC_REQ_DISPLAY="requester-name"
        REC_PURPOSE="check the record"
        REC_REQUEST_REF="request-0001"
        REC_VALID_UNTIL="$1"
        REC_EVIDENCE="false"
        REC_RETENTION="removable_after_finished"
        REC_IDENTITY_SOURCE="runtime-provenance"
        REC_PROV_RUNTIME="claude"
        REC_PROV_SESSION_ID="provider-session-0001"
        REC_PROV_DISPLAY="provider-name"
        VM_RECORD_NOW="${FIXED_NOW_CREATE}"
        vm_record_write_created "${IMAGES}" "${GUEST}" \
            "11111111-2222-3333-4444-555555555555" "${GUEST}.qcow2.creation-record"
    )
}

function checker_row {
    perl "${CHECKER}" -d "${IMAGES}" 2>&1 | awk -v g="${GUEST}" '$1 == g { print }'
}

function checker_class {
    local row

    row="$(checker_row)"
    # Columns: Guest State Class Next ...
    set -- ${row}
    printf "%s/%s\n" "${2:-none}" "${3:-none}"
}

function last_event {
    local line
    local last=""

    while IFS= read -r line; do
        last="${line}"
    done < "${IMAGES}/${GUEST}.events.jsonl"
    last="${last#*'"event":"'}"
    printf "%s\n" "${last%%\"*}"
}

function reset_case {
    rm -rf -- "${IMAGES:?}"/* "${STATE_DIR:?}"/*
    printf "disk\n" > "${IMAGES}/${GUEST}.qcow2"
    printf "schema=1\nimage_name=%s.qcow2\nimage_kind=vm-disk\nimage_platform=rocky8\nimage_id=x\nsource_image=x\n" \
        "${GUEST}" > "${IMAGES}/${GUEST}.qcow2.creation-record"
}

function case_fixed_record {
    local fixed="${IMAGES}/${GUEST}.vmrecord.json"
    local events="${IMAGES}/${GUEST}.events.jsonl"
    local mode

    reset_case
    printf "running\n" > "${STATE_DIR}/state"
    write_created_record "${FUTURE_VALID_UNTIL}"

    [[ -f "${fixed}" && -f "${events}" ]] \
        && record_pass "created writes both files" \
        || record_fail "created writes both files" "missing under ${IMAGES}"
    mode="$(stat -c %a "${fixed}") $(stat -c %a "${events}")"
    expect_equal "record files are private to the owner" "${mode}" "600 600"
    expect_equal "first event is created" "$(last_event)" "created"
    expect_equal "checker reads a running open guest" "$(checker_class)" "running/open"
}

function case_lifecycle {
    reset_case
    printf "running\n" > "${STATE_DIR}/state"
    write_created_record "${FUTURE_VALID_UNTIL}"

    run_create_vm -S "${PROVIDER[@]}" --event-ref "finished-0001" --authority requester_notice
    expect_equal "shutdown command succeeds" "${CASE_RC}" "0"
    expect_equal "shutdown appends the shutdown event" "$(last_event)" "shutdown"
    expect_contains "shutdown records its authority" "$(tail -n 1 "${IMAGES}/${GUEST}.events.jsonl")" \
        '"authority":"requester_notice"'
    expect_equal "checker reads a shut-off open guest" "$(checker_class)" "shut-off/open"

    run_create_vm --record-event finished_notice --event-ref "notice-0001" "${PROVIDER[@]}"
    expect_equal "finished notice command succeeds" "${CASE_RC}" "0"
    expect_equal "finished notice is recorded" "$(last_event)" "finished_notice"
    expect_equal "checker names the finished guest removable" "$(checker_class)" "shut-off/removable"

    run_create_vm "${PROVIDER[@]}"
    expect_contains "restart branch reports the start" "${CASE_OUTPUT}" "Starting..."
    expect_equal "restart appends the started event" "$(last_event)" "started"
    expect_equal "checker reads the restarted guest as running" "$(checker_class)" "running/open"
}

function case_removed {
    reset_case
    printf "shut off\n" > "${STATE_DIR}/state"
    write_created_record "${FUTURE_VALID_UNTIL}"

    run_create_vm -c "${PROVIDER[@]}" --event-ref "owner-approval-0001" --authority owner
    expect_equal "cleanup command succeeds" "${CASE_RC}" "0"
    expect_contains "removal records its authority" "$(tail -n 1 "${IMAGES}/${GUEST}.events.jsonl")" \
        '"authority":"owner"'
    [[ ! -e "${IMAGES}/${GUEST}.qcow2" ]] \
        && record_pass "cleanup removes the disk" \
        || record_fail "cleanup removes the disk" "disk still present"
    [[ -f "${IMAGES}/${GUEST}.vmrecord.json" && -f "${IMAGES}/${GUEST}.events.jsonl" ]] \
        && record_pass "cleanup keeps the record files" \
        || record_fail "cleanup keeps the record files" "record files missing"
    expect_equal "cleanup appends the removed event" "$(last_event)" "removed"
    expect_equal "checker reads a removed guest" "$(checker_class)" "removed/removed"
}

function case_lapsed {
    reset_case
    printf "running\n" > "${STATE_DIR}/state"
    write_created_record "2026-01-01T00:00:00Z"
    expect_equal "checker marks a lapsed guest" "$(checker_class)" "running/lapsed"
}

function case_rejections {
    local before
    local after

    reset_case
    run_create_vm -S
    expect_equal "shutdown without provider options still succeeds" "${CASE_RC}" "0"

    reset_case
    printf "running\n" > "${STATE_DIR}/state"
    write_created_record "${FUTURE_VALID_UNTIL}"
    before="$(< "${IMAGES}/${GUEST}.events.jsonl")"
    run_create_vm -S
    expect_equal "shutdown of a recorded guest without provider options is refused" "${CASE_RC}" "1"
    expect_contains "missing provider options are named" "${CASE_OUTPUT}" "--provider-* options are required"
    expect_equal "that refusal leaves the guest running" "$(< "${STATE_DIR}/state")" "running"
    run_create_vm -c
    expect_equal "cleanup of a recorded guest without provider options is refused" "${CASE_RC}" "1"
    [[ -e "${IMAGES}/${GUEST}.qcow2" ]] \
        && record_pass "that cleanup keeps the disk" \
        || record_fail "that cleanup keeps the disk" "disk removed"
    after="$(< "${IMAGES}/${GUEST}.events.jsonl")"
    expect_equal "refused commands leave the events file unchanged (no provider)" "${after}" "${before}"

    run_create_vm --record-event route_confirmed --event-ref r1 "${PROVIDER[@]}"
    expect_equal "route_confirmed without a route is refused" "${CASE_RC}" "1"
    expect_equal "a refused route_confirmed leaves the events file unchanged" \
        "$(< "${IMAGES}/${GUEST}.events.jsonl")" "${before}"
    run_create_vm --record-event route_confirmed --event-ref r1 --route "uds:/run/user/1000/cc-socks/9.sock" "${PROVIDER[@]}"
    expect_equal "route_confirmed with a route succeeds" "${CASE_RC}" "0"
    expect_contains "route_confirmed records the route" "$(tail -n 1 "${IMAGES}/${GUEST}.events.jsonl")" \
        '"route":"uds:/run/user/1000/cc-socks/9.sock"'
    expect_equal "checker reads a guest with a confirmed route as running" "$(checker_class)" "running/open"
    before="$(< "${IMAGES}/${GUEST}.events.jsonl")"

    printf "running\n" > "${STATE_DIR}/state"
    run_create_vm -S "${PROVIDER[@]}" --event-ref x
    expect_equal "shutdown without authority is refused" "${CASE_RC}" "1"
    expect_equal "a refused shutdown leaves the guest running" "$(< "${STATE_DIR}/state")" "running"
    run_create_vm -S "${PROVIDER[@]}" --event-ref x --authority requester
    expect_contains "a wrong authority value is named" "${CASE_OUTPUT}" "--authority"
    expect_equal "a wrong authority leaves the guest running" "$(< "${STATE_DIR}/state")" "running"
    run_create_vm -c "${PROVIDER[@]}" --event-ref x
    expect_equal "cleanup without authority is refused" "${CASE_RC}" "1"
    [[ -e "${IMAGES}/${GUEST}.qcow2" ]] \
        && record_pass "a refused cleanup keeps the disk" \
        || record_fail "a refused cleanup keeps the disk" "disk removed"
    after="$(< "${IMAGES}/${GUEST}.events.jsonl")"
    expect_equal "refused commands leave the events file unchanged" "${after}" "${before}"

    run_create_vm --record-event removed --event-ref "x" "${PROVIDER[@]}"
    expect_equal "a lifecycle event cannot be written by hand" "${CASE_RC}" "1"
    run_create_vm --record-event finished_notice "${PROVIDER[@]}"
    expect_equal "an event without a reference is refused" "${CASE_RC}" "1"
    run_create_vm --record-event finished_notice --event-ref r -c "${PROVIDER[@]}"
    expect_equal "an event cannot be combined with cleanup" "${CASE_RC}" "1"

    reset_case
    rm -f -- "${IMAGES}/${GUEST}.qcow2" "${IMAGES}/${GUEST}.qcow2.creation-record"
    run_create_vm -F --requester-runtime claude --requester-launcher personal \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "tomorrow" --evidence false --retention removable_after_finished \
        "${PROVIDER[@]}"
    expect_equal "a bad valid-until stops creation" "${CASE_RC}" "1"
    expect_contains "a bad valid-until is named" "${CASE_OUTPUT}" "--valid-until"
    run_create_vm -F --requester-runtime claude --requester-launcher personal \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "2026-02-30T00:00:00Z" --evidence false --retention removable_after_finished \
        "${PROVIDER[@]}"
    expect_contains "a day that does not exist is refused" "${CASE_OUTPUT}" "--valid-until"
    run_create_vm -F --requester-runtime claude --requester-launcher personal \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "2026-12-06T25:61:61Z" --evidence false --retention removable_after_finished \
        "${PROVIDER[@]}"
    expect_contains "an hour that does not exist is refused" "${CASE_OUTPUT}" "--valid-until"
    run_create_vm -F --requester-runtime claude --requester-launcher personal \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "${FUTURE_VALID_UNTIL}" --evidence maybe \
        --retention removable_after_finished "${PROVIDER[@]}"
    expect_contains "a bad evidence value is named" "${CASE_OUTPUT}" "--evidence"
    run_create_vm -F --requester-runtime claude --requester-launcher plain \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "${FUTURE_VALID_UNTIL}" --evidence false \
        --retention removable_after_finished "${PROVIDER[@]}"
    expect_contains "the retired plain launcher is refused" "${CASE_OUTPUT}" "--requester-launcher"
    run_create_vm -F --requester-runtime claude --requester-launcher personal \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "${FUTURE_VALID_UNTIL}" --evidence true \
        --retention removable_after_finished "${PROVIDER[@]}"
    expect_contains "evidence true is refused for a new record" "${CASE_OUTPUT}" "--evidence"
    run_create_vm -F --requester-runtime claude --requester-launcher personal \
        --requester-session-id s --requester-display-name d --purpose p --request-ref r \
        --valid-until "${FUTURE_VALID_UNTIL}" --evidence false \
        --retention keep_until_owner_removes "${PROVIDER[@]}"
    expect_contains "retention keep_until_owner_removes is refused for a new record" \
        "${CASE_OUTPUT}" "--retention"
    run_create_vm -F --requester-runtime claude "${PROVIDER[@]}"
    expect_contains "a partial requester set is refused" "${CASE_OUTPUT}" "--requester-launcher"
    run_create_vm -F --requester-runtime
    expect_contains "a long option without a value is refused" "${CASE_OUTPUT}" "requires an argument"
}

# Writes a shut-off guest with a record, ready for a finished notice.
function prepare_shut_off_guest {
    reset_case
    printf "running\n" > "${STATE_DIR}/state"
    write_created_record "${FUTURE_VALID_UNTIL}"
    run_create_vm -S "${PROVIDER[@]}" --event-ref "finished-0001" --authority requester_notice
}

function case_reuse {
    local before

    prepare_shut_off_guest
    run_create_vm --record-event finished_notice --event-ref "n1" --reuse-test "run the case again" "${PROVIDER[@]}"
    expect_equal "a finished notice with a reuse test succeeds" "${CASE_RC}" "0"
    expect_contains "the reuse test is recorded" "$(tail -n 1 "${IMAGES}/${GUEST}.events.jsonl")" \
        '"reuse_test":"run the case again"'
    expect_equal "a reuse test keeps the guest retained" \
        "$(VM_RECORD_NOW=2030-01-01T00:00:00Z checker_class)" "shut-off/retained"

    prepare_shut_off_guest
    run_create_vm --record-event finished_notice --event-ref "n1" --reuse-until 2026-12-08T10:00:00Z "${PROVIDER[@]}"
    expect_equal "a finished notice with a reuse deadline succeeds" "${CASE_RC}" "0"
    expect_contains "the reuse deadline is recorded" "$(tail -n 1 "${IMAGES}/${GUEST}.events.jsonl")" \
        '"reuse_until":"2026-12-08T10:00:00Z"'
    expect_equal "before the deadline the guest is retained" \
        "$(VM_RECORD_NOW=2026-12-07T10:00:00Z checker_class)" "shut-off/retained"
    expect_equal "after the deadline the guest is removable" \
        "$(VM_RECORD_NOW=2026-12-09T10:00:00Z checker_class)" "shut-off/removable"

    VM_RECORD_NOW=2026-12-07T10:00:00Z run_create_vm --record-event reuse_extended --event-ref "x1" \
        --reuse-until 2026-12-12T10:00:00Z "${PROVIDER[@]}"
    expect_equal "an extension before the deadline succeeds" "${CASE_RC}" "0"
    expect_equal "the extension is recorded as reuse_extended" "$(last_event)" "reuse_extended"
    expect_equal "after the old deadline the extended guest is retained" \
        "$(VM_RECORD_NOW=2026-12-10T10:00:00Z checker_class)" "shut-off/retained"
    expect_equal "after the new deadline the guest is removable" \
        "$(VM_RECORD_NOW=2026-12-13T10:00:00Z checker_class)" "shut-off/removable"

    before="$(< "${IMAGES}/${GUEST}.events.jsonl")"
    VM_RECORD_NOW=2026-12-12T11:00:00Z run_create_vm --record-event reuse_extended --event-ref "x2" \
        --reuse-until 2026-12-14T10:00:00Z "${PROVIDER[@]}"
    expect_equal "an extension after the deadline is refused" "${CASE_RC}" "1"
    expect_contains "the late extension is named" "${CASE_OUTPUT}" "has passed"
    expect_equal "a late extension leaves the events file unchanged" \
        "$(< "${IMAGES}/${GUEST}.events.jsonl")" "${before}"
}

function case_reuse_rejections {
    local before

    prepare_shut_off_guest
    before="$(< "${IMAGES}/${GUEST}.events.jsonl")"
    run_create_vm --record-event finished_notice --event-ref "n1" --reuse-until 2026-12-13T10:00:01Z "${PROVIDER[@]}"
    expect_equal "a deadline one second over 7 days is refused" "${CASE_RC}" "1"
    expect_contains "the 7 day limit is named" "${CASE_OUTPUT}" "more than 7 days"
    run_create_vm --record-event finished_notice --event-ref "n1" --reuse-until 2026-12-06T10:00:00Z "${PROVIDER[@]}"
    expect_equal "a deadline that is not after now is refused" "${CASE_RC}" "1"
    run_create_vm --record-event finished_notice --event-ref "n1" --reuse-until tomorrow "${PROVIDER[@]}"
    expect_contains "a bad deadline is named" "${CASE_OUTPUT}" "--reuse-until"
    run_create_vm --record-event finished_notice --event-ref "n1" --reuse-test t \
        --reuse-until 2026-12-08T10:00:00Z "${PROVIDER[@]}"
    expect_equal "a reuse test and a deadline together are refused" "${CASE_RC}" "1"
    run_create_vm --record-event use_confirmed --event-ref "u1" --reuse-test t "${PROVIDER[@]}"
    expect_equal "a reuse option on another event is refused" "${CASE_RC}" "1"
    run_create_vm --record-event reuse_extended --event-ref "x1" --reuse-until 2026-12-08T10:00:00Z "${PROVIDER[@]}"
    expect_contains "an extension with no stated reuse is refused" "${CASE_OUTPUT}" "no probable reuse"
    expect_equal "refused events leave the events file unchanged" \
        "$(< "${IMAGES}/${GUEST}.events.jsonl")" "${before}"

    run_create_vm --record-event finished_notice --event-ref "n2" --reuse-until 2026-12-13T10:00:00Z "${PROVIDER[@]}"
    expect_equal "a deadline of exactly 7 days is accepted" "${CASE_RC}" "0"
    run_create_vm --record-event reuse_extended --event-ref "x1" --reuse-test t "${PROVIDER[@]}"
    expect_equal "an extension takes a deadline, not a reuse test" "${CASE_RC}" "1"
    before="$(< "${IMAGES}/${GUEST}.events.jsonl")"
    run_create_vm --record-event finished_notice --event-ref "n3" --reuse-test "" "${PROVIDER[@]}"
    expect_equal "an empty reuse test is refused" "${CASE_RC}" "1"
    run_create_vm --record-event finished_notice --event-ref "n3" --reuse-until "" "${PROVIDER[@]}"
    expect_equal "an empty reuse deadline is refused" "${CASE_RC}" "1"
    run_create_vm --record-event reuse_extended --event-ref "x1" "${PROVIDER[@]}"
    expect_equal "an extension with no deadline is refused" "${CASE_RC}" "1"
    run_create_vm -S "${PROVIDER[@]}" --event-ref "x1" --authority requester_notice --reuse-until 2026-12-08T10:00:00Z
    expect_equal "a reuse option on a shutdown is refused" "${CASE_RC}" "1"
    expect_contains "that refusal names the rule" "${CASE_OUTPUT}" "valid only with --record-event"
    expect_equal "refused reuse options leave the events file unchanged" \
        "$(< "${IMAGES}/${GUEST}.events.jsonl")" "${before}"
}

function case_name_reuse {
    local stamped

    reset_case
    printf "running\n" > "${STATE_DIR}/state"
    write_created_record "${FUTURE_VALID_UNTIL}"
    if write_created_record "${FUTURE_VALID_UNTIL}" 2>/dev/null; then
        record_fail "a live record blocks a second creation" "second write succeeded"
    else
        record_pass "a live record blocks a second creation"
    fi

    printf "shut off\n" > "${STATE_DIR}/state"
    run_create_vm -c "${PROVIDER[@]}" --authority owner
    write_created_record "${FUTURE_VALID_UNTIL}"
    stamped="$(compgen -G "${IMAGES}/${GUEST}.vmrecord.json.prev-*" || true)"
    [[ -n "${stamped}" ]] \
        && record_pass "a removed record is kept under a stamped name" \
        || record_fail "a removed record is kept under a stamped name" "no .prev- file"
    expect_equal "the new record starts a new events file" "$(last_event)" "created"
}

function print_summary {
    printf "Summary: %s passed / %s total\n" "${TEST_PASSED}" "${TEST_TOTAL}"
    if [[ "${TEST_FAILED}" -gt 0 ]]; then
        printf "Failures:\n" >&2
        printf "  %s\n" "${FAILED_DETAILS[@]}" >&2
        return 1
    fi
}

if [[ ! -f "${CHECKER}" ]]; then
    printf "Error: record checker not found: %s\n" "${CHECKER}" >&2
    exit 1
fi

WORKSPACE="$(mktemp -d "${TOP}/work/tmp/vm-record-test.XXXXXX")"
FAKEBIN="${WORKSPACE}/bin"
IMAGES="${WORKSPACE}/images"
STATE_DIR="${WORKSPACE}/state"
mkdir -p "${FAKEBIN}" "${IMAGES}" "${STATE_DIR}" "${WORKSPACE}/home"
write_fake_virsh

case_fixed_record
case_lifecycle
case_removed
case_lapsed
case_rejections
case_reuse
case_reuse_rejections
case_name_reuse
print_summary
