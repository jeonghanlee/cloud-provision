#!/usr/bin/env bash
#
# Builds and validates an independent IOC runner image from a run-specific VM.

set -euo pipefail

declare -g SC_RPATH
declare -g SC_TOP

SC_RPATH="$(realpath "$0")"
SC_TOP="${SC_RPATH%/*}/.."
SC_TOP="$(realpath "${SC_TOP}")"
source "${SC_TOP}/bin/image_workflow.bash"
source "${SC_TOP}/bin/vm_record.bash"

declare -g OS_TYPE=""
declare -g IMAGE_DIR="${IMAGE_DIR:-${HOME}/libvirt/images}"
declare -g ANSIBLE_DIR="${ANSIBLE_PROVISION_DIR:-${SC_TOP}/../ansible-provision}"
declare -g KEEP_VM=false
declare -g IOC_RUNNER_VERSION=""
declare -g IOC_RUNNER_VERSION_GIVEN=false
declare -g FLAVOR="iocrunner"
declare -g ASSEMBLY=""
declare -g VM_PREFIX="${VM_PREFIX:-lab}"
declare -g NODE_ID="build"
declare -g IMAGE_WORKFLOW_RUN_ID="${IMAGE_WORKFLOW_RUN_ID:-}"
declare -g INVENTORY="${BAKE_INVENTORY:-inventory/lab.ini}"
declare -g ANSIBLE_USER="vmadmin"
declare -g LIBVIRT_URI="qemu:///system"
declare -g VM_IP=""
declare -g RUNTIME_INVENTORY=""
declare -g INVENTORY_GENERATOR="${SC_TOP}/bin/generate_ansible_inventory.bash"
declare -g PROXY_CONTRACT="${SC_TOP}/bin/proxy_contract.bash"
declare -g OUTPUT_TEMP_CREATED=false
declare -g SIDECAR_TEMP_CREATED=false
declare -g SEALED_VM_NAME=""
declare -g SEALED_SOURCE_DISK=""
declare -g BAKE_WORKSPACE=""
declare -g EPICS_LAYOUT="legacy"
declare -g EPICS_QUERY=""
declare -g BAKE_EPICS_CHECKOUT="/opt/epics"
declare -g EPICS_INPUTS_HASH=""
declare -g EPICS_ENV_VERSION=""
declare -ag SPECIES_EXTRA_VARS=()
declare -g RECORD_OPTIONS_GIVEN=false
declare -ag CLI_ARGS=()
declare -ag RECORD_CREATE_ARGS=()
declare -ag RECORD_STOP_ARGS=()
readonly EPICS_DISTRIBUTION_REPO="https://github.com/jeonghanlee/EPICS-env-distribution"

# Connection multiplexing is refused for every ssh this bake makes. An operator
# ssh_config that sets ControlMaster/ControlPath under Host * names its socket
# after the connection target, and the build VM is destroyed and recreated at a
# fixed address. A master left alive by a previous bake then accepts this run's
# first connection and fails mid-request behind it; ssh falls back to a direct
# connection and returns with O_NONBLOCK set on the caller's stdin, which it
# never clears. Ansible refuses to start on a non-blocking stdin, so a leak at
# step 2 or 3 fails the playbook at step 4 with no visible link back. Both
# options are needed: ControlPath=none stops this ssh from using a socket,
# ControlMaster=no stops it from becoming one for the next call. Stated here
# and in bin/create_vm.bash; ARCHITECTURE section 13 holds the contract.
declare -ag SSH_OPTIONS=(
    -o ControlMaster=no
    -o ControlPath=none
)

function die {
    printf "Error: %s\n" "$*" >&2
    exit 1
}

function validate_instance_label {
    local LC_ALL=C

    [[ "${NODE_ID}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
        || die "invalid instance label: ${NODE_ID}"
    [[ "${NODE_ID}" != dhcp ]] || die "instance label dhcp is not supported"
}

function print_usage {
    printf "Usage: %s -o <os_type> [options]\n" "$(basename "$0")"
    printf "\n"
    printf "Bake a validated golden IOC runner image from a fresh VM.\n"
    printf "\n"
    printf "Required:\n"
    printf "  -o <os_type>    rocky8 or debian13\n"
    printf "\n"
    printf "Options:\n"
    printf "  -n <instance>   Build instance label (default: build)\n"
    printf "  -d <image_dir>  Image storage (default: %s)\n" "${IMAGE_DIR}"
    printf "  -a <dir>        ansible-provision directory (default: %s)\n" "${ANSIBLE_DIR}"
    printf "  -k              Keep the build VM after bake (default: destroy)\n"
    printf "  -r <ref>        Pin the epics-ioc-runner version baked into the image.\n"
    printf "                  Unset bakes whatever the inventory resolves to.\n"
    printf "  -f <flavor>     Golden flavor: iocrunner or iocrunner-nfs\n"
    printf "                  (default: iocrunner)\n"
    printf "  -h              Show this help\n"
    printf "\nGuest record options (require -k and the complete creation/stop identity):\n"
    printf "  --requester-runtime <claude|codex|agy>\n"
    printf "  --requester-launcher <personal|work|plain>\n"
    printf "  --requester-session-id <id>  --requester-display-name <name>\n"
    printf "  --purpose <text>  --request-ref <reference>\n"
    printf "  --valid-until <YYYY-MM-DDTHH:MM:SSZ>\n"
    printf "  --evidence <true|false>\n"
    printf "  --retention <keep_until_owner_removes|removable_after_finished>\n"
    printf "  --identity-source <runtime-provenance|owner-confirmed> (default: runtime-provenance)\n"
    printf "  --provider-runtime <claude|codex|agy>\n"
    printf "  --provider-session-id <id>  --provider-display-name <name>\n"
    printf "  --authority <requester_notice|owner>\n"
    printf "The normal stop uses --request-ref as its event reference.\n"
}

# Record values remain data; short options retain their existing getopts path.
function parse_record_options {
    local target

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --requester-runtime)      target=REC_REQ_RUNTIME ;;
            --requester-launcher)     target=REC_REQ_LAUNCHER ;;
            --requester-session-id)   target=REC_REQ_SESSION_ID ;;
            --requester-display-name) target=REC_REQ_DISPLAY ;;
            --purpose)                target=REC_PURPOSE ;;
            --request-ref)            target=REC_REQUEST_REF ;;
            --valid-until)            target=REC_VALID_UNTIL ;;
            --evidence)               target=REC_EVIDENCE ;;
            --retention)              target=REC_RETENTION ;;
            --identity-source)        target=REC_IDENTITY_SOURCE ;;
            --provider-runtime)       target=REC_PROV_RUNTIME ;;
            --provider-session-id)    target=REC_PROV_SESSION_ID ;;
            --provider-display-name)  target=REC_PROV_DISPLAY ;;
            --authority)              target=REC_AUTHORITY ;;
            *) CLI_ARGS+=("$1"); shift; continue ;;
        esac
        [[ $# -ge 2 ]] || die "$1 requires an argument"
        RECORD_OPTIONS_GIVEN=true
        printf -v "${target}" '%s' "$2"
        if [[ "${target}" != REC_AUTHORITY ]]; then
            RECORD_CREATE_ARGS+=("$1" "$2")
        fi
        case "${target}" in
            REC_PROV_*|REC_AUTHORITY) RECORD_STOP_ARGS+=("$1" "$2") ;;
        esac
        shift 2
    done
}

function require_command {
    local command_name="$1"
    local command_path

    command_path="$(command -v "${command_name}" 2>/dev/null || true)"
    [[ -n "${command_path}" && -x "${command_path}" ]] \
        || die "required command not found: ${command_name}"
}

# A failed bake leaves the build VM running and half-provisioned so it can be
# inspected. docs/RUNBOOK_BAKE.md tells the reader to run the printed cleanup
# command; nothing was printed, and that runbook is read by agents working from
# a log more often than by operators at a terminal. The run-specific VM name
# makes the domain query unambiguous for this bake.
function report_build_vm_on_failure {
    local rc="$1"

    [[ "${rc}" != "0" ]] || return 0
    [[ -n "${VM_NAME:-}" ]] || return 0
    virsh --connect "${LIBVIRT_URI}" domstate "${VM_NAME}" >/dev/null 2>&1 || return 0

    printf "\nBuild VM %s was left for inspection. To restart clean:\n" \
        "${VM_NAME}" >&2
    printf "  IMAGE_WORKFLOW_RUN_ID=%q %s -o %s -n %s -d %s -p %s -c\n" \
        "${IMAGE_WORKFLOW_RUN_ID}" "${CREATE_VM}" "${OS_TYPE}" "${NODE_ID}" \
        "${IMAGE_DIR}" "${VM_PREFIX}" >&2
}

function cleanup_output_temps {
    local rc=$?

    if [[ -n "${RUNTIME_INVENTORY}" ]]; then
        rm -f -- "${RUNTIME_INVENTORY}"
    fi
    if [[ "${OUTPUT_TEMP_CREATED}" == true ]]; then
        rm -f -- "${OUTPUT_TEMP}"
    fi
    if [[ "${SIDECAR_TEMP_CREATED}" == true ]]; then
        rm -f -- "${SIDECAR_TEMP}"
    fi
    report_build_vm_on_failure "${rc}"
    if [[ -n "${BAKE_WORKSPACE}" ]]; then
        printf 'Bake evidence retained: %s\n' "${BAKE_WORKSPACE}"
    fi
    return "${rc}"
}

function write_runtime_inventory {
    RUNTIME_INVENTORY="$(mktemp "${BAKE_WORKSPACE}/inventory.XXXXXX")" \
        || die "failed to create runtime inventory"
    if ! "${INVENTORY_GENERATOR}" \
        --vm-name "${VM_NAME}" \
        --address "${VM_IP}" \
        --os-type "${OS_TYPE}" \
        --species "${FLAVOR}" \
        --ansible-user "${ANSIBLE_USER}" > "${RUNTIME_INVENTORY}"; then
        rm -f -- "${RUNTIME_INVENTORY}"
        RUNTIME_INVENTORY=""
        die "failed to generate runtime inventory"
    fi
    [[ -s "${RUNTIME_INVENTORY}" ]] || die "runtime inventory is empty"
    cp -- "${RUNTIME_INVENTORY}" "${BAKE_WORKSPACE}/runtime-inventory.ini"
}

function read_epics_literal {
    local source="$1"
    local key="$2"

    awk -v key="${key}:" '
        $1 == key {
            count++
            value = $2
            if (NF != 2) invalid = 1
            if (value ~ /^"/) {
                if (value !~ /^"[^"[:space:]]+"$/) invalid = 1
            } else if (value !~ /^[A-Za-z0-9._\/-]+$/) invalid = 1
            gsub(/^"|"$/, "", value)
        }
        END {
            if (count != 1 || invalid || value == "") exit 1
            print value
        }
    ' "${source}"
}

function validate_epics_layout {
    local defaults="${ANSIBLE_DIR}/roles/epics_release/defaults/main.yml"

    EPICS_QUERY="${ANSIBLE_DIR}/playbooks/queries/epics_release.yml"
    if [[ -e "${defaults}" || -L "${defaults}" || -e "${EPICS_QUERY}" || -L "${EPICS_QUERY}" ]]; then
        [[ -s "${defaults}" && ! -L "${defaults}" &&
           -s "${EPICS_QUERY}" && ! -L "${EPICS_QUERY}" ]] \
            || die "prepared EPICS layout requires its common defaults and query"
        EPICS_ENV_VERSION="$(read_epics_literal "${defaults}" _epics_env_default_version)" \
            || die "invalid common EPICS default definition"
        EPICS_LAYOUT="prepared"
    else
        EPICS_ENV_VERSION="$(read_epics_literal \
            "${ANSIBLE_DIR}/roles/epics/defaults/main.yml" epics_env_version)" \
            || die "legacy EPICS default is missing or malformed"
    fi
}

function snapshot_epics_inventory {
    local destination="$1"

    (cd "${ANSIBLE_DIR}" && ansible-inventory -i "${INVENTORY_PATH}" \
        -i "${RUNTIME_INVENTORY}" --host "${VM_NAME}") > "${destination}"
    jq -e 'type == "object"' "${destination}" >/dev/null \
        || die "effective EPICS inventory is not an object"
}

function epics_inputs_hash {
    local inventory_snapshot="$1"
    local relative_path

    {
        git -C "${ANSIBLE_DIR}" rev-parse --verify HEAD || return 1
        git -C "${ANSIBLE_DIR}" ls-files -z --cached --others --exclude-standard \
            | LC_ALL=C sort -z \
            | while IFS= read -r -d '' relative_path; do
                if [[ -f "${ANSIBLE_DIR}/${relative_path}" ]]; then
                    sha256sum -- "${ANSIBLE_DIR}/${relative_path}" || return 1
                else
                    printf 'missing %s\n' "${relative_path}"
                fi
            done || return 1
        sha256sum -- "${INVENTORY_PATH}" "${RUNTIME_INVENTORY}" || return 1
        jq -S -c . "${inventory_snapshot}" || return 1
    } | sha256sum
}

function resolve_epics_selection {
    local inventory_snapshot="${BAKE_WORKSPACE}/inventory-before.json"
    local query_vars="${BAKE_WORKSPACE}/query-vars.json"
    local query_result="${BAKE_WORKSPACE}/epics-release.json"
    local validated="${BAKE_WORKSPACE}/epics-release-validated.json"
    local species_vars="${BAKE_WORKSPACE}/species-vars.json"

    snapshot_epics_inventory "${inventory_snapshot}"
    EPICS_INPUTS_HASH="$(epics_inputs_hash "${inventory_snapshot}")" \
        || die "failed to freeze EPICS selector inputs"
    if [[ "${EPICS_LAYOUT}" == legacy ]]; then
        jq -e 'has("epics_env_version") or has("epics_env_tag")' \
            "${inventory_snapshot}" >/dev/null &&
            die "legacy EPICS overrides require resolver/query preparation"
        BAKE_EPICS_CHECKOUT="$(jq -er '.path_epics_local // "/opt/epics"' "${inventory_snapshot}")"
    else
        [[ ! -e "${query_result}" && ! -L "${query_result}" ]] \
            || die "EPICS query output already exists"
        jq -n --arg output "${query_result}" \
            '{epics_release_acquisition: "distribution", epics_release_output_path: $output}' \
            > "${query_vars}"
        (cd "${ANSIBLE_DIR}" && ansible-playbook -i "${INVENTORY_PATH}" \
            -i "${RUNTIME_INVENTORY}" --limit "${VM_NAME}" \
            -e "@${query_vars}" "${EPICS_QUERY}")
        [[ -s "${query_result}" && -f "${query_result}" && ! -L "${query_result}" &&
           "$(stat -c '%a:%u' -- "${query_result}")" == "600:$(id -u)" ]] \
            || die "EPICS query output is missing or unsafe"
        # Streaming retains duplicate keys, so exactly five scalar entries
        # establish the complete result shape before normal object access.
        jq --stream --slurp --exit-status '
            [.[] | select(length == 2)] as $entries
            | select(($entries | length) == 5)
            | select(all($entries[]; (.[0] | length) == 1))
            | select(($entries | map(.[0][0]) | sort) ==
                ["acquisition", "checkout_path", "epics_env_version", "repository", "schema"])
            | reduce $entries[] as $entry ({}; .[$entry[0][0]] = $entry[1])
            | select(.schema == 1 and .acquisition == "distribution")
            | select(all(.epics_env_version, .acquisition, .repository, .checkout_path;
                type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))
            | select(.epics_env_version | test("\\s") | not)
        ' "${query_result}" > "${validated}" \
            || die "EPICS query output is malformed"
        EPICS_ENV_VERSION="$(jq -r .epics_env_version "${validated}")"
        BAKE_EPICS_CHECKOUT="$(jq -r .checkout_path "${validated}")"
        [[ "$(jq -r .repository "${validated}")" == "${EPICS_DISTRIBUTION_REPO}" ]] \
            || die "unexpected EPICS query repository"
    fi
    [[ "${BAKE_EPICS_CHECKOUT}" == /* && "${BAKE_EPICS_CHECKOUT}" != *[$'\t\r\n']* ]] \
        || die "invalid EPICS checkout path"
    jq -n --arg selector "${EPICS_ENV_VERSION}" --arg checkout "${BAKE_EPICS_CHECKOUT}" \
        --arg repository "${EPICS_DISTRIBUTION_REPO}" \
        '{epics_env_version: $selector, epics_env_tag: $selector,
          path_epics_local: $checkout, repo_epics: $repository}' > "${species_vars}"
    SPECIES_EXTRA_VARS=(-e "@${species_vars}")
    if [[ -n "${IOC_RUNNER_VERSION}" ]]; then
        SPECIES_EXTRA_VARS+=(-e "ioc_runner_version=${IOC_RUNNER_VERSION}")
    fi
}

function verify_epics_inputs {
    local snapshot="${BAKE_WORKSPACE}/inventory-after.json"
    local actual_hash

    snapshot_epics_inventory "${snapshot}"
    actual_hash="$(epics_inputs_hash "${snapshot}")" \
        || die "failed to recheck EPICS selector inputs"
    [[ "${actual_hash}" == "${EPICS_INPUTS_HASH}" ]] \
        || die "EPICS selector inputs changed after resolution"
}

function repository_identity {
    local repository="$1"
    local identity

    identity="$(git -C "${repository}" rev-parse --verify HEAD)"
    [[ "${identity}" =~ ^[0-9a-f]{40}$ ]] \
        || die "repository HEAD is not a 40-hex commit: ${repository}"
    if [[ -n "$(git -C "${repository}" status --porcelain=v1 --untracked-files=normal)" ]]; then
        identity+="-dirty"
    fi
    printf "%s\n" "${identity}"
}

function stamp_manifest_header {
    local bake_date="$1"
    local cloud_head="$2"
    local ansible_head="$3"
    local epics_env_version="$4"
    local epics_base_version="$5"
    local base_name="$6"
    local base_digest="$7"
    local remote_command

    printf -v remote_command \
        'sudo /bin/bash -p -s -- %q %q %q %q %q %q %q %q' \
        "${bake_date}" "${OS_TYPE}" "${cloud_head}" "${ansible_head}" \
        "${epics_env_version}" "${epics_base_version}" "${base_name}" "${base_digest}"

    # shellcheck disable=SC2029
    ssh "${SSH_OPTIONS[@]}" "vmadmin@${VM_IP}" "${remote_command}" <<'REMOTE_MANIFEST'
if [[ ! -o privileged ]]; then
    printf "%s\n" "error: privileged Bash mode is required" >&2
    exit 1
fi
set -euo pipefail
unset BASH_ENV ENV CDPATH
unset TMPDIR TMP TEMP
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C
target="/etc/iocrunner-bake.manifest"
parent="${target%/*}"
[[ "${EUID}" == "0" ]]
[[ -d "${parent}" && ! -L "${parent}" ]]
[[ "$(stat -Lc '%u' "${parent}")" == "0" ]]
mode="$(stat -Lc '%a' "${parent}")"
(( (8#${mode} & 8#022) == 0 ))
if [[ -e "${target}" || -L "${target}" ]]; then
    [[ -f "${target}" && ! -L "${target}" ]]
fi
tmp="$(mktemp "${parent}/.iocrunner-bake.manifest.tmp.XXXXXX")"
trap 'rm -f -- "${tmp}"' EXIT HUP INT TERM
printf "%s\n" \
    "# iocrunner golden bake manifest" \
    "manifest_schema 1" \
    "bake_date $1" \
    "os_type $2" \
    "cloud-provision $3" \
    "ansible-provision $4" \
    "epics_env_version $5" \
    "epics_base_version $6" \
    "base_image schema=1 name=$7 sha256=$8" > "${tmp}"
chown 0:0 "${tmp}"
chmod 0644 "${tmp}"
mv -f -- "${tmp}" "${target}"
trap - EXIT HUP INT TERM
REMOTE_MANIFEST
}

function append_pip_provenance {
    ssh "${SSH_OPTIONS[@]}" "vmadmin@${VM_IP}" 'sudo /bin/bash -p -s' <<'REMOTE_PIP'
if [[ ! -o privileged ]]; then
    printf "%s\n" "error: privileged Bash mode is required" >&2
    exit 1
fi
set -euo pipefail
unset BASH_ENV ENV CDPATH
unset TMPDIR TMP TEMP
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C
manifest="/etc/iocrunner-bake.manifest"
[[ "${EUID}" == "0" ]]
[[ -f "${manifest}" && ! -L "${manifest}" ]]
package_tmp="$(mktemp /etc/.iocrunner-pip-freeze.tmp.XXXXXX)"
manifest_tmp="$(mktemp /etc/.iocrunner-bake.manifest.tmp.XXXXXX)"
trap 'rm -f -- "${package_tmp}" "${manifest_tmp}"' EXIT HUP INT TERM
pip3 freeze > "${package_tmp}"
[[ -s "${package_tmp}" ]]
awk '$1 != "pip3" {print}' "${manifest}" > "${manifest_tmp}"
sed 's/^/pip3 /' "${package_tmp}" >> "${manifest_tmp}"
[[ -s "${manifest_tmp}" ]]
chown 0:0 "${manifest_tmp}"
chmod 0644 "${manifest_tmp}"
mv -f -- "${manifest_tmp}" "${manifest}"
trap - EXIT HUP INT TERM
rm -f -- "${package_tmp}"
REMOTE_PIP
}

function seal_proxy_contract {
    ssh "${SSH_OPTIONS[@]}" "vmadmin@${VM_IP}" \
        'sudo /bin/bash -p -s -- seal' < "${PROXY_CONTRACT}"
    SEALED_VM_NAME="${VM_NAME}"
    SEALED_SOURCE_DISK="${SOURCE_DISK}"
}

parse_record_options "$@"
set -- "${CLI_ARGS[@]}"

while getopts ":o:n:d:a:kr:f:h" opt; do
    case "${opt}" in
        o) OS_TYPE="${OPTARG}" ;;
        n) NODE_ID="${OPTARG}" ;;
        d) IMAGE_DIR="${OPTARG}" ;;
        a) ANSIBLE_DIR="${OPTARG}" ;;
        k) KEEP_VM=true ;;
        r) IOC_RUNNER_VERSION="${OPTARG}"; IOC_RUNNER_VERSION_GIVEN=true ;;
        f) FLAVOR="${OPTARG}" ;;
        h) print_usage; exit 0 ;;
        :) die "-${OPTARG} requires an argument" ;;
        ?) die "unknown option -${OPTARG}" ;;
    esac
done

validate_instance_label

[[ -n "${OS_TYPE}" ]] || die "-o <os_type> is required"
case "${OS_TYPE}" in
    rocky8|debian13) ;;
    *) die "-o must be rocky8 or debian13 (got: ${OS_TYPE})" ;;
esac
case "${FLAVOR}" in
    iocrunner) ASSEMBLY="playbooks/species/iocrunner.yml" ;;
    iocrunner-nfs) ASSEMBLY="playbooks/species/iocrunner_nfs.yml" ;;
    *) die "-f must be iocrunner or iocrunner-nfs (got: ${FLAVOR})" ;;
esac

if [[ "${RECORD_OPTIONS_GIVEN}" == true ]]; then
    vm_record_check_create || exit 1
    vm_record_check_choice --authority "${REC_AUTHORITY}" "${VM_RECORD_AUTHORITIES}" || exit 1
    [[ "${KEEP_VM}" == true ]] || die "guest record options require -k"
    RECORD_CREATE_ARGS+=(-F)
    RECORD_STOP_ARGS+=(--event-ref "${REC_REQUEST_REF}")
fi

for command_name in ansible-playbook ansible-inventory awk cp du git id jq mkdir mktemp mv qemu-img realpath sed \
                    sha256sum sort ssh ssh-keygen stat virsh; do
    require_command "${command_name}"
done

if [[ "${IOC_RUNNER_VERSION_GIVEN}" == true ]]; then
    # -r with an empty value is rejected rather than treated as unset. An
    # operator writing -r "${SOME_VAR}" against an unset variable would
    # otherwise get an unpinned bake and learn about it hours later, from a
    # manifest with no requested field.
    [[ -n "${IOC_RUNNER_VERSION}" ]] || die "-r requires a non-empty ref"
    # getopts takes whatever token follows -r as its value, so a forgotten
    # value swallows the next flag: -r -k yields ref "-k", which the character
    # class below would accept. No Git ref starts with a dash, so refusing the
    # shape catches the mistake instead of pinning the bake to "-k".
    [[ "${IOC_RUNNER_VERSION}" != -* ]] \
        || die "invalid ioc-runner ref (starts with -): ${IOC_RUNNER_VERSION}"
    # A ref reaches Ansible as an extra variable and ends up in the manifest, so
    # it is constrained to what a Git ref can contain. Rejecting here keeps a
    # malformed value out of both.
    [[ "${IOC_RUNNER_VERSION}" =~ ^[A-Za-z0-9._/-]+$ ]] \
        || die "invalid ioc-runner ref: ${IOC_RUNNER_VERSION}"
fi

[[ -d "${IMAGE_DIR}" ]] || die "image directory not found: ${IMAGE_DIR}"
[[ -d "${ANSIBLE_DIR}" ]] || die "ansible-provision directory not found: ${ANSIBLE_DIR}"
IMAGE_DIR="$(realpath "${IMAGE_DIR}")"
ANSIBLE_DIR="$(realpath "${ANSIBLE_DIR}")"

if ! IMAGE_WORKFLOW_RUN_ID="$(image_workflow_resolve_run_id \
    "${IMAGE_WORKFLOW_RUN_ID}")"; then
    die "IMAGE_WORKFLOW_RUN_ID must match YYYYMMDDTHHMMSSZ-<12 lowercase hex>"
fi
export IMAGE_WORKFLOW_RUN_ID
if ! OUTPUT_IMAGE="${IMAGE_DIR}/$(image_workflow_image_name \
    "${FLAVOR}" "${OS_TYPE}" "${IMAGE_WORKFLOW_RUN_ID}")"; then
    die "failed to resolve ioc-runner image name"
fi
OUTPUT_TEMP="${OUTPUT_IMAGE}.tmp"
SIDECAR="${OUTPUT_IMAGE}.manifest"
SIDECAR_TEMP="${SIDECAR}.tmp"
if ! VM_NAME="$(image_workflow_vm_name \
    "${VM_PREFIX}" "${OS_TYPE}" "${NODE_ID}" \
    "${IMAGE_WORKFLOW_RUN_ID}")"; then
    die "failed to resolve build VM name"
fi
if ! SOURCE_DISK="$(image_workflow_vm_disk_path \
    "${IMAGE_DIR}" "${VM_PREFIX}" "${OS_TYPE}" "${NODE_ID}" \
    "${IMAGE_WORKFLOW_RUN_ID}")"; then
    die "failed to resolve build VM disk path"
fi
declare -g SOURCE_RECORD=""
declare -g BAKE_DATE=""
declare -g CREATE_VM="${SC_TOP}/bin/create_vm.bash"
declare -g VALIDATOR="${SC_TOP}/bin/validate_iocrunner_bake.bash"
declare -g INVENTORY_PATH

if [[ "${INVENTORY}" == /* ]]; then
    INVENTORY_PATH="${INVENTORY}"
else
    INVENTORY_PATH="${ANSIBLE_DIR}/${INVENTORY}"
fi

[[ -x "${CREATE_VM}" ]] || die "create_vm.bash is not executable: ${CREATE_VM}"
[[ -x "${INVENTORY_GENERATOR}" ]] \
    || die "inventory generator is not executable: ${INVENTORY_GENERATOR}"
[[ -f "${VALIDATOR}" ]] || die "validator not found: ${VALIDATOR}"
[[ -f "${PROXY_CONTRACT}" ]] || die "proxy contract not found: ${PROXY_CONTRACT}"
[[ -f "${INVENTORY_PATH}" ]] || die "inventory not found: ${INVENTORY_PATH}"

trap cleanup_output_temps EXIT
trap 'exit 1' HUP INT TERM

[[ ! -e "${OUTPUT_TEMP}" && ! -L "${OUTPUT_TEMP}" ]] \
    || die "temporary image already exists: ${OUTPUT_TEMP}"
[[ ! -e "${SIDECAR_TEMP}" && ! -L "${SIDECAR_TEMP}" ]] \
    || die "temporary sidecar already exists: ${SIDECAR_TEMP}"

validate_epics_layout
mkdir -p -- "${SC_TOP}/work/tmp"
BAKE_WORKSPACE="$(mktemp -d "${SC_TOP}/work/tmp/iocrunner-bake.XXXXXX")"

printf "%s\n" "------------------------------------------------------------"
printf "Bake: IOC runner image\n"
printf "  OS Type    : %s\n" "${OS_TYPE}"
printf "  Build VM   : %s\n" "${VM_NAME}"
printf "  Source disk: %s\n" "${SOURCE_DISK}"
printf "  Output     : %s\n" "${OUTPUT_IMAGE}"
printf "  Ansible    : %s\n" "${ANSIBLE_DIR}"
printf "%s\n" "------------------------------------------------------------"

printf "\nStep 1/8: Boot a fresh %s\n" "${VM_NAME}"
"${CREATE_VM}" -o "${OS_TYPE}" -n "${NODE_ID}" -d "${IMAGE_DIR}" -p "${VM_PREFIX}" \
    -R "${RECORD_CREATE_ARGS[@]}"

printf "\nStep 2/8: Resolve the VM address and generate runtime inventory\n"
VM_IP="$(
    "${CREATE_VM}" -o "${OS_TYPE}" -n "${NODE_ID}" -d "${IMAGE_DIR}" -p "${VM_PREFIX}" -s 2>/dev/null \
        | awk -F': *' '/^IP Address/ && !seen {print $2; seen=1}'
)"
[[ -n "${VM_IP}" ]] || die "failed to resolve VM IP"
printf "  VM_IP=%s [OK]\n" "${VM_IP}"
write_runtime_inventory
printf "  runtime inventory for %s [OK]\n" "${VM_NAME}"

printf "\nStep 3/8: Resolve base identity and stamp the manifest\n"
declare -g BASE_NAME
declare -g BASE_DIGEST
declare -g CLOUD_HEAD
declare -g ANSIBLE_HEAD
declare -g EPICS_BASE_VERSION

[[ -f "${SOURCE_DISK}" ]] || die "source disk missing: ${SOURCE_DISK}"
SOURCE_RECORD="$(image_workflow_record_path "${SOURCE_DISK}")"
BASE_NAME="$(image_workflow_record_value "${SOURCE_RECORD}" source_image)" \
    || die "source disk creation record has no source image: ${SOURCE_DISK}"
[[ -f "${IMAGE_DIR}/${BASE_NAME}" ]] || die "source image missing: ${IMAGE_DIR}/${BASE_NAME}"
BASE_DIGEST="$(sha256sum "${IMAGE_DIR}/${BASE_NAME}")"
BASE_DIGEST="${BASE_DIGEST%% *}"
CLOUD_HEAD="$(repository_identity "${SC_TOP}")"
ANSIBLE_HEAD="$(repository_identity "${ANSIBLE_DIR}")"
resolve_epics_selection
EPICS_BASE_VERSION="$(awk '$1 == "epics_base_version:" {gsub(/"/, "", $2); print $2; exit}' \
    "${ANSIBLE_DIR}/roles/epics/defaults/main.yml")"
[[ -n "${EPICS_ENV_VERSION}" && -n "${EPICS_BASE_VERSION}" ]] \
    || die "EPICS selectors are missing"
BAKE_DATE="$(date -u +%FT%TZ)"
stamp_manifest_header "${BAKE_DATE}" "${CLOUD_HEAD}" "${ANSIBLE_HEAD}" \
    "${EPICS_ENV_VERSION}" "${EPICS_BASE_VERSION}" "${BASE_NAME}" "${BASE_DIGEST}"
printf "  base image: %s sha256=%s [OK]\n" "${BASE_NAME}" "${BASE_DIGEST}"

printf "\nStep 4/8: Apply the %s species assembly on %s\n" "${FLAVOR}" "${VM_NAME}"
# The query validates original precedence; frozen extra variables bind the
# real species to that result while keeping the runner pin species-only.
verify_epics_inputs
(cd "${ANSIBLE_DIR}" && ansible-playbook -i "${INVENTORY_PATH}" \
    -i "${RUNTIME_INVENTORY}" --limit "${VM_NAME}" \
    "${SPECIES_EXTRA_VARS[@]}" "${ASSEMBLY}")

printf "\nStep 5/8: Finalize provenance\n"
append_pip_provenance
printf "  manifest provenance complete [OK]\n"

printf "\nStep 6/8: Validate provenance and extract the sidecar\n"
if [[ "${BAKE_EPICS_CHECKOUT}" == /opt/epics ]]; then
    ssh "${SSH_OPTIONS[@]}" "vmadmin@${VM_IP}" 'sudo /bin/bash -p -s' < "${VALIDATOR}"
else
    printf -v validator_command 'sudo /bin/bash -p -s -- %q %q %q %q' \
        /etc/iocrunner-bake.manifest "${BAKE_EPICS_CHECKOUT}" \
        /home/vmadmin/gitsrc/epics-ioc-runner /usr/local/bin/ioc-runner
    ssh "${SSH_OPTIONS[@]}" "vmadmin@${VM_IP}" "${validator_command}" < "${VALIDATOR}"
fi
printf "  validator accepted the manifest [OK]\n"

SIDECAR_TEMP_CREATED=true
ssh "${SSH_OPTIONS[@]}" "vmadmin@${VM_IP}" 'sudo cat /etc/iocrunner-bake.manifest' > "${SIDECAR_TEMP}"
[[ -s "${SIDECAR_TEMP}" ]] || die "sidecar extraction produced an empty file"

printf "\nStep 7/8: Seal the current proxy artifact contract\n"
seal_proxy_contract
printf "  terminal proxy seal complete [OK]\n"

printf "\nStep 8/8: Shutdown and publish the validated pair\n"
[[ "${SEALED_VM_NAME}" == "${VM_NAME}" && \
   "${SEALED_SOURCE_DISK}" == "${SOURCE_DISK}" ]] \
    || die "terminal seal state does not match the exact build VM and disk"
"${CREATE_VM}" -o "${OS_TYPE}" -n "${NODE_ID}" -d "${IMAGE_DIR}" \
    -p "${VM_PREFIX}" -S "${RECORD_STOP_ARGS[@]}"
[[ "$(virsh --connect "${LIBVIRT_URI}" domstate "${VM_NAME}")" == "shut off" ]] \
    || die "exact build VM is not shut off after the shared stop"
[[ -f "${SOURCE_DISK}" && ! -L "${SOURCE_DISK}" ]] \
    || die "exact stopped source disk is missing or not a regular file: ${SOURCE_DISK}"

OUTPUT_TEMP_CREATED=true
image_workflow_copy_qcow2 "${SOURCE_DISK}" "${OUTPUT_IMAGE}" \
    "${FLAVOR}" "${OS_TYPE}" "${IMAGE_WORKFLOW_RUN_ID}" "${SOURCE_DISK##*/}" \
    || die "failed to publish image copy: ${OUTPUT_IMAGE}"
OUTPUT_TEMP_CREATED=false
mv -f -- "${SIDECAR_TEMP}" "${SIDECAR}"
SIDECAR_TEMP_CREATED=false
printf "  Copied: %s (%s)\n" "${OUTPUT_IMAGE}" "$(du -h "${OUTPUT_IMAGE}" | awk '{print $1}')"
printf "  Manifest sidecar: %s\n" "${SIDECAR}"

printf "\nCleanup build VM\n"
if [[ "${KEEP_VM}" == true ]]; then
    printf "  Keeping build VM for explicit follow-up verification.\n"
else
    "${CREATE_VM}" -o "${OS_TYPE}" -n "${NODE_ID}" -d "${IMAGE_DIR}" -p "${VM_PREFIX}" -c
fi

printf "%s\n" "------------------------------------------------------------"
printf "Bake complete: %s\n" "${OUTPUT_IMAGE}"
printf "Boot the variant: a fresh %s-%s consumer via create_vm\n" "${OS_TYPE}" "${FLAVOR}"
printf "%s\n" "------------------------------------------------------------"
