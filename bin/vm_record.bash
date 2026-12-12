#!/usr/bin/env bash
#
# Guest record writer: the fixed record and the append-only events file that
# sit beside a guest's disk in the image store. The record format is defined
# by the agent-collaboration skill (references/vm-guest-record.md); this file
# only writes it. A guest name <guest> owns two files:
#
#   <guest>.vmrecord.json   written once, when creation returns the identity
#   <guest>.events.jsonl    one JSON object per line, appended
#
# Sourced by bin/create_vm.bash. Callers set the REC_* globals below from
# their options before calling a writer.

declare -g REC_REQ_RUNTIME=""
declare -g REC_REQ_LAUNCHER=""
declare -g REC_REQ_SESSION_ID=""
declare -g REC_REQ_DISPLAY=""
declare -g REC_PURPOSE=""
declare -g REC_REQUEST_REF=""
declare -g REC_VALID_UNTIL=""
declare -g REC_EVIDENCE=""
declare -g REC_RETENTION=""
declare -g REC_IDENTITY_SOURCE=""
declare -g REC_PROV_RUNTIME=""
declare -g REC_PROV_SESSION_ID=""
declare -g REC_PROV_DISPLAY=""
declare -g REC_EVENT=""
declare -g REC_EVENT_REF=""
declare -g REC_AUTHORITY=""
declare -g REC_ROUTE=""
# Left unset until given, so an empty value on the command line is noticed.
declare -g REC_REUSE_TEST
declare -g REC_REUSE_UNTIL

declare -gr VM_RECORD_RUNTIMES="claude codex agy"
declare -gr VM_RECORD_LAUNCHERS="personal work"
declare -gr VM_RECORD_CREATE_EVIDENCE="false"
declare -gr VM_RECORD_RETENTIONS="removable_after_finished"
declare -gr VM_RECORD_IDENTITY_SOURCES="runtime-provenance owner-confirmed"
declare -gr VM_RECORD_FREE_EVENTS="finished_notice reuse_extended use_confirmed valid_until_extended evidence_changed owner_mapping_confirmed route_confirmed"
declare -gr VM_RECORD_MAX_REUSE_DAYS=7
declare -gr VM_RECORD_AUTHORITIES="requester_notice owner"
declare -gr VM_RECORD_UTC_PATTERN='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

# A UTC time is valid when it has the fixed shape and names a real instant:
# GNU date must print the same text back.
function vm_record_valid_utc {
    local value="$1"
    local back

    [[ "${value}" =~ ${VM_RECORD_UTC_PATTERN} ]] || return 1
    back="$(date -u -d "${value}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || return 1
    [[ "${back}" == "${value}" ]]
}

function vm_record_fixed_path {
    printf "%s/%s.vmrecord.json\n" "$1" "$2"
}

function vm_record_events_path {
    printf "%s/%s.events.jsonl\n" "$1" "$2"
}

# Current UTC time. VM_RECORD_NOW replaces the clock for one execution.
function vm_record_now {
    if [[ -n "${VM_RECORD_NOW:-}" ]]; then
        printf "%s\n" "${VM_RECORD_NOW}"
    else
        date -u +%Y-%m-%dT%H:%M:%SZ
    fi
}

function vm_record_in_list {
    local value="$1"
    local list="$2"
    local item

    for item in ${list}; do
        [[ "${item}" == "${value}" ]] && return 0
    done
    return 1
}

# Prints a JSON string literal. A control character has no safe single-line
# form, so it is refused instead of being rewritten.
function vm_record_json_string {
    local text="$1"

    if [[ "${text}" =~ [[:cntrl:]] ]]; then
        return 1
    fi
    text="${text//\\/\\\\}"
    text="${text//\"/\\\"}"
    printf '"%s"' "${text}"
}

function vm_record_requester_given {
    [[ -n "${REC_REQ_RUNTIME}${REC_REQ_LAUNCHER}${REC_REQ_SESSION_ID}${REC_REQ_DISPLAY}" ]] && return 0
    [[ -n "${REC_PURPOSE}${REC_REQUEST_REF}${REC_VALID_UNTIL}${REC_EVIDENCE}${REC_RETENTION}" ]] && return 0
    return 1
}

function vm_record_provider_given {
    [[ -n "${REC_PROV_RUNTIME}${REC_PROV_SESSION_ID}${REC_PROV_DISPLAY}" ]]
}

function vm_record_check_text {
    local label="$1"
    local value="$2"

    if [[ -z "${value}" ]]; then
        printf "Error: %s is required for the guest record.\n" "${label}" >&2
        return 1
    fi
    if [[ "${value}" =~ [[:cntrl:]] ]]; then
        printf "Error: %s must not contain a control character.\n" "${label}" >&2
        return 1
    fi
}

function vm_record_check_choice {
    local label="$1"
    local value="$2"
    local list="$3"

    if ! vm_record_in_list "${value}" "${list}"; then
        printf "Error: %s must be one of: %s (got: %s)\n" \
            "${label}" "${list}" "${value:-empty}" >&2
        return 1
    fi
}

function vm_record_check_provider {
    vm_record_check_choice "--provider-runtime" "${REC_PROV_RUNTIME}" \
        "${VM_RECORD_RUNTIMES}" || return 1
    vm_record_check_text "--provider-session-id" "${REC_PROV_SESSION_ID}" || return 1
    vm_record_check_text "--provider-display-name" "${REC_PROV_DISPLAY}" || return 1
}

# All requester and request fields are needed before a guest is created.
function vm_record_check_create {
    : "${REC_IDENTITY_SOURCE:=runtime-provenance}"

    vm_record_check_choice "--requester-runtime" "${REC_REQ_RUNTIME}" \
        "${VM_RECORD_RUNTIMES}" || return 1
    vm_record_check_choice "--requester-launcher" "${REC_REQ_LAUNCHER}" \
        "${VM_RECORD_LAUNCHERS}" || return 1
    vm_record_check_text "--requester-session-id" "${REC_REQ_SESSION_ID}" || return 1
    vm_record_check_text "--requester-display-name" "${REC_REQ_DISPLAY}" || return 1
    vm_record_check_text "--purpose" "${REC_PURPOSE}" || return 1
    vm_record_check_text "--request-ref" "${REC_REQUEST_REF}" || return 1
    if ! vm_record_valid_utc "${REC_VALID_UNTIL}"; then
        printf "Error: --valid-until must be a UTC time like 2026-12-06T13:00:00Z (got: %s)\n" \
            "${REC_VALID_UNTIL:-empty}" >&2
        return 1
    fi
    vm_record_check_choice "--evidence" "${REC_EVIDENCE}" \
        "${VM_RECORD_CREATE_EVIDENCE}" || return 1
    vm_record_check_choice "--retention" "${REC_RETENTION}" \
        "${VM_RECORD_RETENTIONS}" || return 1
    vm_record_check_choice "--identity-source" "${REC_IDENTITY_SOURCE}" \
        "${VM_RECORD_IDENTITY_SOURCES}" || return 1
    vm_record_check_provider
}

# The session that writes a line, from the provider options.
function vm_record_by_json {
    local runtime
    local session
    local display

    runtime="$(vm_record_json_string "${REC_PROV_RUNTIME}")" || return 1
    session="$(vm_record_json_string "${REC_PROV_SESSION_ID}")" || return 1
    display="$(vm_record_json_string "${REC_PROV_DISPLAY}")" || return 1
    printf '{"runtime":%s,"session_id":%s,"display_name":%s}' \
        "${runtime}" "${session}" "${display}"
}

# The last event name of an events file; fails when there is no event line.
function vm_record_last_event {
    local events="$1"
    local line
    local last=""
    local name

    [[ -f "${events}" && ! -L "${events}" ]] || return 1
    while IFS= read -r line || [[ -n "${line:-}" ]]; do
        [[ -n "${line}" ]] && last="${line}"
    done < "${events}"
    [[ "${last}" == *'"event":"'* ]] || return 1
    name="${last#*'"event":"'}"
    printf "%s\n" "${name%%\"*}"
}

# Read-only check made before a guest is created: an existing record of the
# same name blocks the new guest unless its last event is removed.
function vm_record_check_free_name {
    local fixed
    local events
    local last

    fixed="$(vm_record_fixed_path "$1" "$2")"
    events="$(vm_record_events_path "$1" "$2")"
    [[ -e "${fixed}" || -L "${fixed}" || -e "${events}" || -L "${events}" ]] || return 0
    if ! last="$(vm_record_last_event "${events}")" || [[ "${last}" != "removed" ]]; then
        printf "Error: a guest record already exists for %s and its last event is not removed.\n" \
            "$2" >&2
        return 1
    fi
}

# A record left by a removed guest of the same name is kept under a stamped
# name; any other existing record blocks the new one.
function vm_record_archive_removed {
    local fixed="$1"
    local events="$2"
    local stamp
    local last

    [[ -e "${fixed}" || -L "${fixed}" || -e "${events}" || -L "${events}" ]] || return 0
    if ! last="$(vm_record_last_event "${events}")" || [[ "${last}" != "removed" ]]; then
        printf "Error: a guest record already exists for this name and its last event is not removed: %s\n" \
            "${fixed}" >&2
        return 1
    fi
    stamp="$(vm_record_now)"
    stamp="${stamp//[:-]/}"
    mv -- "${fixed}" "${fixed}.prev-${stamp}" || return 1
    mv -- "${events}" "${events}.prev-${stamp}" || return 1
}

# Writes the fixed record and the first events line of a created guest.
# Arguments: image dir, guest name, guest uuid, creation log locator.
function vm_record_write_created {
    local image_dir="$1"
    local guest="$2"
    local uuid="$3"
    local creation_log="$4"
    local fixed
    local events
    local tmp
    local now
    local owner
    local by
    local j_guest j_uuid j_owner j_runtime j_launcher j_session j_display
    local j_purpose j_ref j_valid j_retention j_source j_log

    fixed="$(vm_record_fixed_path "${image_dir}" "${guest}")"
    events="$(vm_record_events_path "${image_dir}" "${guest}")"
    tmp="${fixed}.tmp"
    now="$(vm_record_now)"
    owner="$(id -un)"

    vm_record_archive_removed "${fixed}" "${events}" || return 1
    [[ ! -e "${tmp}" && ! -L "${tmp}" ]] || return 1

    j_guest="$(vm_record_json_string "${guest}")" || return 1
    j_uuid="$(vm_record_json_string "${uuid}")" || return 1
    j_owner="$(vm_record_json_string "${owner}")" || return 1
    j_runtime="$(vm_record_json_string "${REC_REQ_RUNTIME}")" || return 1
    j_launcher="$(vm_record_json_string "${REC_REQ_LAUNCHER}")" || return 1
    j_session="$(vm_record_json_string "${REC_REQ_SESSION_ID}")" || return 1
    j_display="$(vm_record_json_string "${REC_REQ_DISPLAY}")" || return 1
    j_purpose="$(vm_record_json_string "${REC_PURPOSE}")" || return 1
    j_ref="$(vm_record_json_string "${REC_REQUEST_REF}")" || return 1
    j_valid="$(vm_record_json_string "${REC_VALID_UNTIL}")" || return 1
    j_retention="$(vm_record_json_string "${REC_RETENTION}")" || return 1
    j_source="$(vm_record_json_string "${REC_IDENTITY_SOURCE}")" || return 1
    j_log="$(vm_record_json_string "${creation_log}")" || return 1
    by="$(vm_record_by_json)" || return 1

    # The file is created here with the owner-only mode; the group below only
    # writes into it, because a redirection is opened before the group's umask.
    (umask 077; : > "${tmp}") || return 1
    (
        printf '{\n'
        printf '  "schema_version": 1,\n'
        printf '  "guest": {"name": %s, "uuid": %s},\n' "${j_guest}" "${j_uuid}"
        printf '  "owner": %s,\n' "${j_owner}"
        printf '  "requester": {"runtime": %s, "launcher": %s, "session_id": %s, "display_name": %s},\n' \
            "${j_runtime}" "${j_launcher}" "${j_session}" "${j_display}"
        printf '  "created": {"utc": "%s", "by": %s},\n' "${now}" "${by}"
        printf '  "purpose": %s,\n' "${j_purpose}"
        printf '  "request_ref": %s,\n' "${j_ref}"
        printf '  "valid_until": %s,\n' "${j_valid}"
        printf '  "evidence": %s,\n' "${REC_EVIDENCE}"
        printf '  "retention": %s,\n' "${j_retention}"
        printf '  "identity_source": %s,\n' "${j_source}"
        printf '  "creation_log": %s\n' "${j_log}"
        printf '}\n'
    ) > "${tmp}" || return 1
    mv -f -- "${tmp}" "${fixed}" || return 1

    vm_record_append_event "${image_dir}" "${guest}" "created" "${REC_REQUEST_REF}"
}

# Appends one event line. Arguments: image dir, guest, event, ref, and an
# optional extra JSON member such as '"valid_until":"..."'.
function vm_record_append_event {
    local image_dir="$1"
    local guest="$2"
    local event="$3"
    local ref="${4:-}"
    local extra="${5:-}"
    local events
    local now
    local by
    local line
    local j_ref

    events="$(vm_record_events_path "${image_dir}" "${guest}")"
    now="$(vm_record_now)"
    by="$(vm_record_by_json)" || return 1
    line="$(printf '{"utc":"%s","by":%s,"event":"%s"' "${now}" "${by}" "${event}")"
    if [[ -n "${ref}" ]]; then
        j_ref="$(vm_record_json_string "${ref}")" || return 1
        line="${line},\"ref\":${j_ref}"
    fi
    if [[ -n "${extra}" ]]; then
        line="${line},${extra}"
    fi
    line="${line}}"

    if [[ ! -e "${events}" ]]; then
        (umask 077; : > "${events}") || return 1
    fi
    [[ -f "${events}" && ! -L "${events}" ]] || return 1
    printf "%s\n" "${line}" >> "${events}"
}

# Run before a shutdown or a removal. When the guest has a record, the event
# will be written, so the provider options and --authority must already be
# valid; the guest is not touched otherwise.
function vm_record_check_authority {
    local image_dir="$1"
    local guest="$2"

    [[ -f "$(vm_record_fixed_path "${image_dir}" "${guest}")" ]] || return 0
    if ! vm_record_provider_given; then
        printf "Error: %s has a guest record; --provider-* options are required; it was not changed.\n" \
            "${guest}" >&2
        return 1
    fi
    vm_record_check_provider || return 1
    if ! vm_record_in_list "${REC_AUTHORITY}" "${VM_RECORD_AUTHORITIES}"; then
        printf "Error: --authority must be one of: %s (got: %s); %s was not changed.\n" \
            "${VM_RECORD_AUTHORITIES}" "${REC_AUTHORITY:-empty}" "${guest}" >&2
        return 1
    fi
}

# Appends a lifecycle event for a guest that already has a record. A guest
# without a record, or a start without provider options, is reported and left
# alone; shutdown and removal need the provider options before they run.
function vm_record_lifecycle_event {
    local image_dir="$1"
    local guest="$2"
    local event="$3"
    local fixed
    local extra=""

    fixed="$(vm_record_fixed_path "${image_dir}" "${guest}")"
    if [[ ! -f "${fixed}" ]]; then
        printf "Warning: no guest record for %s; event %s was not recorded.\n" \
            "${guest}" "${event}" >&2
        return 0
    fi
    if ! vm_record_provider_given; then
        printf "Warning: no --provider-* options; event %s of %s was not recorded.\n" \
            "${event}" "${guest}" >&2
        return 0
    fi
    if ! vm_record_check_provider; then
        return 1
    fi
    case "${event}" in
        shutdown|removed)
            vm_record_check_choice "--authority" "${REC_AUTHORITY}" \
                "${VM_RECORD_AUTHORITIES}" || return 1
            extra="\"authority\":\"${REC_AUTHORITY}\""
            ;;
    esac
    if ! vm_record_append_event "${image_dir}" "${guest}" "${event}" "${REC_EVENT_REF}" "${extra}"; then
        printf "Error: event %s of %s could not be written.\n" "${event}" "${guest}" >&2
        return 1
    fi
}

# Prints the reuse state of a guest from its events file, folded the way the
# checker folds it: "test" for a stated reuse test, "until <UTC>" for a
# probable reuse, nothing otherwise. A start clears it.
function vm_record_reuse_state {
    local events="$1"
    local line
    local state=""

    [[ -f "${events}" && ! -L "${events}" ]] || return 0
    while IFS= read -r line || [[ -n "${line:-}" ]]; do
        [[ "${line}" =~ \"event\":\"([a-z_]+)\" ]] || continue
        case "${BASH_REMATCH[1]}" in
            created|started)
                state=""
                ;;
            finished_notice)
                state=""
                if [[ "${line}" == *'"reuse_test":'* ]]; then
                    state="test"
                elif [[ "${line}" =~ \"reuse_until\":\"([^\"]*)\" ]]; then
                    state="until ${BASH_REMATCH[1]}"
                fi
                ;;
            reuse_extended)
                if [[ "${state}" == until* && "${line}" =~ \"reuse_until\":\"([^\"]*)\" ]]; then
                    state="until ${BASH_REMATCH[1]}"
                fi
                ;;
        esac
    done < "${events}"
    printf "%s\n" "${state}"
}

# A reuse deadline is a real UTC time after now and at most
# VM_RECORD_MAX_REUSE_DAYS days after the event line that carries it.
function vm_record_check_reuse_until {
    local value="$1"
    local now
    local limit

    if ! vm_record_valid_utc "${value}"; then
        printf "Error: --reuse-until must be a UTC time like 2026-12-06T13:00:00Z (got: %s)\n" \
            "${value:-empty}" >&2
        return 1
    fi
    now="$(vm_record_now)"
    limit="$(date -u -d "${now} + ${VM_RECORD_MAX_REUSE_DAYS} days" +%Y-%m-%dT%H:%M:%SZ)" || return 1
    if [[ ! "${value}" > "${now}" ]]; then
        printf "Error: --reuse-until must be after now (%s).\n" "${now}" >&2
        return 1
    fi
    if [[ "${value}" > "${limit}" ]]; then
        printf "Error: --reuse-until is more than %s days after now; the latest is %s.\n" \
            "${VM_RECORD_MAX_REUSE_DAYS}" "${limit}" >&2
        return 1
    fi
}

# Appends a requester or owner event named on the command line. The
# lifecycle events (created, started, shutdown, removed) come only from the
# lifecycle commands.
function vm_record_free_event {
    local image_dir="$1"
    local guest="$2"
    local fixed
    local extra=""
    local j_route
    local j_reuse
    local reuse_state
    local now

    fixed="$(vm_record_fixed_path "${image_dir}" "${guest}")"
    if ! vm_record_in_list "${REC_EVENT}" "${VM_RECORD_FREE_EVENTS}"; then
        printf "Error: --record-event must be one of: %s (got: %s)\n" \
            "${VM_RECORD_FREE_EVENTS}" "${REC_EVENT}" >&2
        return 1
    fi
    if [[ ! -f "${fixed}" ]]; then
        printf "Error: no guest record for %s.\n" "${guest}" >&2
        return 1
    fi
    vm_record_check_provider || return 1
    vm_record_check_text "--event-ref" "${REC_EVENT_REF}" || return 1

    if [[ "${REC_EVENT}" != "finished_notice" && "${REC_EVENT}" != "reuse_extended" ]] \
        && [[ -n "${REC_REUSE_TEST+x}${REC_REUSE_UNTIL+x}" ]]; then
        printf "Error: --reuse-test and --reuse-until belong to finished_notice and reuse_extended only.\n" >&2
        return 1
    fi

    case "${REC_EVENT}" in
        finished_notice)
            if [[ -n "${REC_REUSE_TEST+x}" && -n "${REC_REUSE_UNTIL+x}" ]]; then
                printf "Error: give --reuse-test or --reuse-until, not both.\n" >&2
                return 1
            fi
            if [[ -n "${REC_REUSE_TEST+x}" ]]; then
                vm_record_check_text "--reuse-test" "${REC_REUSE_TEST}" || return 1
                j_reuse="$(vm_record_json_string "${REC_REUSE_TEST}")" || return 1
                extra="\"reuse_test\":${j_reuse}"
            elif [[ -n "${REC_REUSE_UNTIL+x}" ]]; then
                vm_record_check_reuse_until "${REC_REUSE_UNTIL}" || return 1
                extra="\"reuse_until\":\"${REC_REUSE_UNTIL}\""
            fi
            ;;
        reuse_extended)
            if [[ -n "${REC_REUSE_TEST+x}" ]]; then
                printf "Error: reuse_extended takes --reuse-until only.\n" >&2
                return 1
            fi
            reuse_state="$(vm_record_reuse_state "$(vm_record_events_path "${image_dir}" "${guest}")")"
            if [[ "${reuse_state}" != until\ * ]]; then
                printf "Error: %s has no probable reuse (reuse_until) to extend.\n" "${guest}" >&2
                return 1
            fi
            now="$(vm_record_now)"
            if [[ ! "${now}" < "${reuse_state#until }" ]]; then
                printf "Error: the reuse_until of %s (%s) has passed; it cannot be extended.\n" \
                    "${guest}" "${reuse_state#until }" >&2
                return 1
            fi
            vm_record_check_reuse_until "${REC_REUSE_UNTIL:-}" || return 1
            extra="\"reuse_until\":\"${REC_REUSE_UNTIL:-}\""
            ;;
        valid_until_extended)
            if ! vm_record_valid_utc "${REC_VALID_UNTIL}"; then
                printf "Error: valid_until_extended needs --valid-until as a UTC time.\n" >&2
                return 1
            fi
            extra="\"valid_until\":\"${REC_VALID_UNTIL}\""
            ;;
        route_confirmed)
            vm_record_check_text "--route" "${REC_ROUTE}" || return 1
            j_route="$(vm_record_json_string "${REC_ROUTE}")" || return 1
            extra="\"route\":${j_route}"
            ;;
        evidence_changed)
            vm_record_check_choice "--evidence" "${REC_EVIDENCE}" "true false" || return 1
            extra="\"evidence\":${REC_EVIDENCE}"
            ;;
    esac
    vm_record_append_event "${image_dir}" "${guest}" "${REC_EVENT}" \
        "${REC_EVENT_REF}" "${extra}"
}
