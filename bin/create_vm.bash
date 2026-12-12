#!/usr/bin/env bash
#
# Cloud-init based VM provisioner for libvirt/KVM.
# Provisions the lab vacua (debian12, debian13, rocky8, rocky10, ubuntu24, ubuntu26)
# and their species consumers per docs/IMAGE_WORKFLOW.md (Operator definition).

set -e

declare -g SC_RPATH
declare -g SC_TOP

SC_RPATH="$(realpath "$0")"
SC_TOP="${SC_RPATH%/*}/.."
SC_TOP="$(realpath "${SC_TOP}")"
source "${SC_TOP}/bin/image_workflow.bash"
source "${SC_TOP}/bin/proxy_contract.bash"
source "${SC_TOP}/bin/vm_network.bash"
source "${SC_TOP}/bin/vm_record.bash"

# --- Global Configuration ---
declare -g VM_PREFIX="lab"
declare -g VM_NAME
declare -gr VM_HOSTNAME_MAX_LENGTH=63
declare -gr VM_HOSTNAME_HASH_LENGTH=12
declare -g VM_RAM=4096
declare -g VM_VCPUS=2
declare -g VM_DISK_SIZE="20G"
declare -g IMAGE_DIR
declare -g OS_TYPE
declare -g OS_VARIANT
# libosinfo id for virt-install when it differs from OS_VARIANT: OS_VARIANT
# names the cloud-init template, and for an OS newer than the host's osinfo
# database the nearest known id stands in for device-default selection.
declare -g OSINFO_VARIANT=""
declare -g NODE_ID
declare -g LIBVIRT_URI="qemu:///system"
declare -g LIBVIRT_NETWORK="lab"
declare -g VM_BOOT_FIRMWARE=""
declare -g REQUIRED_GROUP="${REQUIRED_GROUP:-libvirt}"
declare -g PROXY_SOURCE_DIR="${PROXY_SOURCE_DIR:-/etc/profile.d}"
declare -g PROXY_FILE=""
declare -g PROXY_FILE_NAME=""
declare -g PROXY_URL=""

# Wait settings are positive integer counts or seconds. Environment values
# override the measured defaults for one execution without changing the
# readiness or lifecycle semantics.
declare -g VM_WAIT_IP_ATTEMPTS="${VM_WAIT_IP_ATTEMPTS:-6}"
declare -g VM_WAIT_IP_INTERVAL_SECONDS="${VM_WAIT_IP_INTERVAL_SECONDS:-10}"
declare -g VM_WAIT_SSH_ATTEMPTS="${VM_WAIT_SSH_ATTEMPTS:-6}"
declare -g VM_WAIT_SSH_INTERVAL_SECONDS="${VM_WAIT_SSH_INTERVAL_SECONDS:-10}"
declare -g VM_WAIT_SSH_CONNECT_TIMEOUT_SECONDS="${VM_WAIT_SSH_CONNECT_TIMEOUT_SECONDS:-5}"
declare -g VM_WAIT_CLOUD_INIT_ATTEMPTS="${VM_WAIT_CLOUD_INIT_ATTEMPTS:-61}"
declare -g VM_WAIT_CLOUD_INIT_INTERVAL_SECONDS="${VM_WAIT_CLOUD_INIT_INTERVAL_SECONDS:-30}"
declare -g VM_WAIT_SHUTDOWN_ATTEMPTS="${VM_WAIT_SHUTDOWN_ATTEMPTS:-12}"
declare -g VM_WAIT_SHUTDOWN_INTERVAL_SECONDS="${VM_WAIT_SHUTDOWN_INTERVAL_SECONDS:-5}"

# Static address configuration and the legacy MAC scheme for existing VMs.
declare -g NETWORK_SUBNET="192.168.123"
declare -g MAC_PREFIX="52:54:00:01"
# Vacuum-by-species address table. Each pair listed here owns one base
# address; the main instance sits on the base and named instances hash
# into the shared 160-254 window. The operator definition assigns more
# pairs than are listed; a pair gains a row when work first builds it.
declare -g DEBIAN13_IP_BASE=10
declare -g DEBIAN13_EPICS_DEV_IP_BASE=20
declare -g DEBIAN12_IP_BASE=15
declare -g DEBIAN12_EPICS_DEV_IP_BASE=45
declare -g UBUNTU26_IP_BASE=25
declare -g UBUNTU26_EPICS_DEV_IP_BASE=30
declare -g UBUNTU24_IP_BASE=35
declare -g UBUNTU24_EPICS_DEV_IP_BASE=40
declare -g DEBIAN13_IOCRUNNER_IP_BASE=50
declare -g DEBIAN13_IOCRUNNER_NFS_IP_BASE=55
declare -g DEBIAN13_ETHERCAT_IP_BASE=70
declare -g DEBIAN13_RTBASE_IP_BASE=80
declare -g ROCKY8_IP_BASE=100
declare -g ROCKY10_IP_BASE=110
declare -g ROCKY8_EPICS_DEV_IP_BASE=120
declare -g ROCKY10_EPICS_DEV_IP_BASE=130
declare -g ROCKY8_IOCRUNNER_IP_BASE=150
declare -g ROCKY8_IOCRUNNER_NFS_IP_BASE=155
declare -g DEBIAN13_ARCHIVER_DEV_IP_BASE=60
declare -g ROCKY8_ARCHIVER_DEV_IP_BASE=140
declare -g VM_IP=""
declare -g VM_MAC=""
declare -g VM_LEGACY_MAC=""

# Base image details
declare -g BASE_URL
declare -g BASE_IMAGE_NAME
declare -g BASE_IMAGE_FULL_PATH
declare -g TARGET_DISK
declare -g CLOUD_INIT_ISO
declare -g BASE_IMAGE_KIND=""
declare -g BASE_IMAGE_PLATFORM=""
declare -g IMAGE_WORKFLOW_RUN_ID="${IMAGE_WORKFLOW_RUN_ID:-}"

# Action flags
declare -g DO_CLEANUP=false
declare -g DO_STATUS=false
declare -g DO_STOP=false
declare -g DO_FRESH=false
declare -g DO_REFRESH_HOST_KEY=false
declare -g DO_RECORD_EVENT=false
declare -g WRITE_GUEST_RECORD=false
declare -ag CLI_ARGS=()

function print_usage {
    printf "Usage: %s [options]\n" "$(basename "$0")"
    printf "\n"
    printf "Options:\n"
    printf "  -o <os_type>   OS type (default: rocky8)\n"
    printf "                 Vacua: rocky8, debian12, debian13, rocky10, ubuntu24, ubuntu26\n"
    printf "                 Golden consumers: rocky8-iocrunner, debian13-iocrunner,\n"
    printf "                 rocky8-iocrunner-nfs, debian13-iocrunner-nfs,\n"
    printf "                 debian13-ethercat, debian13-rtbase\n"
    printf "                 Source-build hosts: rocky8-epics-dev, debian12-epics-dev,\n"
    printf "                 debian13-epics-dev, rocky10-epics-dev, ubuntu24-epics-dev,\n"
    printf "                 ubuntu26-epics-dev\n"
    printf "                 Archiver hosts: rocky8-archiver-dev,\n"
    printf "                 debian13-archiver-dev\n"
    printf "  -n <instance>  Instance label (default: main). main takes the static\n"
    printf "                 base address, dhcp takes a DHCP lease, any other label\n"
    printf "                 hashes into the shared 160-254 window.\n"
    printf "  -d <image_dir> Image storage directory (default: ~/libvirt/images)\n"
    printf "  -p <prefix>    VM name prefix (default: lab)\n"
    printf "  -m <mb>        VM memory in MB (default: 4096)\n"
    printf "  -z <size>      VM disk size with M/G/T suffix (default: 20G)\n"
    printf "  -c             Remove VM domain, disk pair, and seed ISO\n"
    printf "  -s             Check VM domain, IP, SSH, and cloud-init readiness\n"
    printf "  -S             Graceful shutdown of running VM (ACPI, polls until shut off)\n"
    printf "  -F             Require a new domain and disk (provisioning only)\n"
    printf "  -R             Refresh the resolved IP's stored SSH key on stopped restart\n"
    printf "                 or running reuse (a new domain always refreshes;\n"
    printf "                 provisioning only)\n"
    printf "  -h             Show this help message\n"
    printf "\n"
    printf "Guest record (see docs/GUEST_RECORD.md). Creating a guest writes\n"
    printf "<guest>.vmrecord.json and <guest>.events.jsonl beside its disk when\n"
    printf "the requester options are given; all of them are then required:\n"
    printf "  --requester-runtime <claude|codex|agy>\n"
    printf "  --requester-launcher <personal|work>\n"
    printf "  --requester-session-id <unique session identity>\n"
    printf "  --requester-display-name <name shown in the session list>\n"
    printf "  --purpose <text>  --request-ref <reference>\n"
    printf "  --valid-until <UTC time, e.g. 2026-12-06T13:00:00Z>\n"
    printf "  --evidence <false> (a disk is not kept as evidence)\n"
    printf "  --retention <removable_after_finished>\n"
    printf "  --identity-source <runtime-provenance|owner-confirmed> (default runtime-provenance)\n"
    printf "The provider session that runs the command is named by:\n"
    printf "  --provider-runtime <claude|codex|agy>\n"
    printf "  --provider-session-id <id>  --provider-display-name <name>\n"
    printf "Lifecycle commands (start, -S, -c) append an event when these are given.\n"
    printf "  --authority <requester_notice|owner>  required with -S and -c on a guest\n"
    printf "                 that has a record, with the provider options: the basis of\n"
    printf "                 the shutdown or removal.\n"
    printf "  --record-event <finished_notice|reuse_extended|use_confirmed|\n"
    printf "                 valid_until_extended|evidence_changed|\n"
    printf "                 owner_mapping_confirmed|route_confirmed>\n"
    printf "                 Append one event for an existing record; needs the\n"
    printf "                 provider options and --event-ref <reference>.\n"
    printf "  --route <reply route, no secret>  required with --record-event route_confirmed.\n"
    printf "  --reuse-test <text>  or  --reuse-until <UTC time, at most 7 days ahead>\n"
    printf "                 on finished_notice: the stated reuse; --reuse-until alone on\n"
    printf "                 reuse_extended, before the current reuse_until passes.\n"
    printf "\n"
    printf "Examples:\n"
    printf "  %s -o rocky8\n" "$(basename "$0")"
    printf "  %s -o debian13-iocrunner -n a\n" "$(basename "$0")"
    printf "  %s -o ubuntu24 -m 4096\n" "$(basename "$0")"
    printf "  %s -o rocky8 -z 30G\n" "$(basename "$0")"
    printf "  %s -o rocky8 -s\n" "$(basename "$0")"
    printf "  %s -o rocky8 -c\n" "$(basename "$0")"
}

# --- Group Membership Check ---
if ! groups "$USER" | grep -q "\b${REQUIRED_GROUP}\b"; then
    printf "Error: User is not in the %s group.\n" "$REQUIRED_GROUP"
    printf "Action: Run 'sudo usermod -aG %s %s' and re-login.\n" "$REQUIRED_GROUP" "$USER"
    exit 1
fi

# --- Argument Processing ---
# Guest record options are long options with a value. They are taken out of the
# argument list first; everything else goes to getopts unchanged.
function parse_long_options {
    local target

    CLI_ARGS=()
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
            --event-ref)              target=REC_EVENT_REF ;;
            --authority)              target=REC_AUTHORITY ;;
            --route)                  target=REC_ROUTE ;;
            --reuse-test)             target=REC_REUSE_TEST ;;
            --reuse-until)            target=REC_REUSE_UNTIL ;;
            --record-event)           target=REC_EVENT; DO_RECORD_EVENT=true ;;
            *)
                CLI_ARGS+=("$1")
                shift
                continue
                ;;
        esac
        if [[ $# -lt 2 ]]; then
            printf "Error: Option %s requires an argument.\n" "$1" >&2
            return 1
        fi
        printf -v "${target}" '%s' "$2"
        shift 2
    done
}

parse_long_options "$@" || exit 1
set -- "${CLI_ARGS[@]+"${CLI_ARGS[@]}"}"

while getopts ":o:n:d:p:m:z:csSFRh" opt; do
    case "$opt" in
        o) OS_TYPE="$OPTARG" ;;
        n) NODE_ID="$OPTARG" ;;
        d) IMAGE_DIR="$OPTARG" ;;
        p) VM_PREFIX="$OPTARG" ;;
        m) VM_RAM="$OPTARG" ;;
        z) VM_DISK_SIZE="$OPTARG" ;;
        c) DO_CLEANUP=true ;;
        s) DO_STATUS=true ;;
        S) DO_STOP=true ;;
        F) DO_FRESH=true ;;
        R) DO_REFRESH_HOST_KEY=true ;;
        h) print_usage; exit 0 ;;
        :) printf "Error: Option -%s requires an argument.\n" "$OPTARG"; exit 1 ;;
        ?) printf "Error: Unknown option -%s\n" "$OPTARG"; exit 1 ;;
    esac
done

: "${OS_TYPE:=rocky8}"
: "${NODE_ID:=main}"
: "${IMAGE_DIR:=${HOME}/libvirt/images}"

if [[ "${DO_FRESH}" == true ]] && \
   { [[ "${DO_CLEANUP}" == true ]] || [[ "${DO_STATUS}" == true ]] || [[ "${DO_STOP}" == true ]]; }; then
    printf "Error: -F is valid only for provisioning.\n" >&2
    exit 1
fi

if [[ "${DO_REFRESH_HOST_KEY}" == true ]] && \
   { [[ "${DO_CLEANUP}" == true ]] || [[ "${DO_STATUS}" == true ]] || [[ "${DO_STOP}" == true ]]; }; then
    printf "Error: -R is valid only for provisioning.\n" >&2
    exit 1
fi

if [[ "${DO_RECORD_EVENT}" == true ]] && \
   { [[ "${DO_CLEANUP}" == true ]] || [[ "${DO_STATUS}" == true ]] || [[ "${DO_STOP}" == true ]] \
     || [[ "${DO_FRESH}" == true ]] || [[ "${DO_REFRESH_HOST_KEY}" == true ]]; }; then
    printf "Error: --record-event cannot be combined with -c, -s, -S, -F, or -R.\n" >&2
    exit 1
fi

if [[ "${DO_RECORD_EVENT}" != true ]] && [[ -n "${REC_REUSE_TEST+x}${REC_REUSE_UNTIL+x}" ]]; then
    printf "Error: --reuse-test and --reuse-until are valid only with --record-event.\n" >&2
    exit 1
fi

if [[ ! "${VM_RAM}" =~ ^[1-9][0-9]*$ ]]; then
    printf "Error: -m memory must be a positive integer in MB, got: %s\n" "${VM_RAM}"
    exit 1
fi

if [[ ! "${VM_DISK_SIZE}" =~ ^[1-9][0-9]*[MGT]$ ]]; then
    printf "Error: -z disk size must be a positive integer with an M, G, or T suffix, got: %s\n" "${VM_DISK_SIZE}"
    exit 1
fi

function validate_wait_settings {
    local name
    local value
    local -a names=(
        VM_WAIT_IP_ATTEMPTS
        VM_WAIT_IP_INTERVAL_SECONDS
        VM_WAIT_SSH_ATTEMPTS
        VM_WAIT_SSH_INTERVAL_SECONDS
        VM_WAIT_SSH_CONNECT_TIMEOUT_SECONDS
        VM_WAIT_CLOUD_INIT_ATTEMPTS
        VM_WAIT_CLOUD_INIT_INTERVAL_SECONDS
        VM_WAIT_SHUTDOWN_ATTEMPTS
        VM_WAIT_SHUTDOWN_INTERVAL_SECONDS
    )

    for name in "${names[@]}"; do
        value="${!name}"
        if [[ ! "${value}" =~ ^[1-9][0-9]*$ ]]; then
            printf "Error: %s must be a positive integer, got: %s\n" \
                "${name}" "${value}" >&2
            return 1
        fi
    done
}

validate_wait_settings || exit 1

# --- OS-Specific Configuration ---
if [[ "${OS_TYPE}" == "rocky8" ]]; then
    OS_VARIANT="rocky8"
    BASE_IMAGE_NAME="Rocky-8-GenericCloud-Base.latest.x86_64.qcow2"
    BASE_URL="https://download.rockylinux.org/pub/rocky/8/images/x86_64/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "debian13" ]]; then
    # The "generic" variant, not "genericcloud": the genericcloud image boots a
    # -cloud-amd64 kernel without CONFIG_HWMON, so /sys/class/hwmon is absent.
    # The generic variant ships the full-driver kernel.
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="debian-13-generic-amd64-daily.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/trixie/daily/latest/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "debian12" ]]; then
    # Debian 12 (bookworm) is stable, so its image comes from the
    # bookworm/latest release path, not the trixie/daily path debian13 uses.
    # The "generic" variant, not "genericcloud": the bookworm genericcloud
    # image failed to see the SATA cloud-init seed cdrom (no cloud-init, no
    # DHCP), while the full-driver generic variant boots the same wiring.
    OS_VARIANT="debian12"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="debian-12-generic-amd64.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/bookworm/latest/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "rocky10" ]]; then
    # RHEL 10 family dropped legacy BIOS boot on x86_64, so UEFI is required;
    # the host osinfo database tops out at rocky9, which stands in for
    # device-default selection.
    OS_VARIANT="rocky10"
    OSINFO_VARIANT="rocky9"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="Rocky-10-GenericCloud-Base.latest.x86_64.qcow2"
    BASE_URL="https://download.rockylinux.org/pub/rocky/10/images/x86_64/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "ubuntu24" ]]; then
    OS_VARIANT="ubuntu24"
    OSINFO_VARIANT="ubuntu24.04"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="noble-server-cloudimg-amd64.img"
    BASE_URL="https://cloud-images.ubuntu.com/noble/current/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "ubuntu26" ]]; then
    # The host osinfo database tops out at ubuntu25.10, which stands in for
    # device-default selection.
    OS_VARIANT="ubuntu26"
    OSINFO_VARIANT="ubuntu25.10"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="resolute-server-cloudimg-amd64.img"
    BASE_URL="https://cloud-images.ubuntu.com/resolute/current/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "rocky8-iocrunner" ]]; then
    OS_VARIANT="rocky8"
    BASE_IMAGE_KIND="iocrunner"
    BASE_IMAGE_PLATFORM="rocky8"
    BASE_URL=""
elif [[ "${OS_TYPE}" == "debian13-iocrunner" ]]; then
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_KIND="iocrunner"
    BASE_IMAGE_PLATFORM="debian13"
    BASE_URL=""
elif [[ "${OS_TYPE}" == "rocky8-iocrunner-nfs" ]]; then
    OS_VARIANT="rocky8"
    BASE_IMAGE_KIND="iocrunner-nfs"
    BASE_IMAGE_PLATFORM="rocky8"
    BASE_URL=""
elif [[ "${OS_TYPE}" == "debian13-iocrunner-nfs" ]]; then
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_KIND="iocrunner-nfs"
    BASE_IMAGE_PLATFORM="debian13"
    BASE_URL=""
elif [[ "${OS_TYPE}" == "debian13-ethercat" ]]; then
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_KIND="ethercat"
    BASE_IMAGE_PLATFORM="debian13"
    BASE_URL=""
elif [[ "${OS_TYPE}" == "debian13-rtbase" ]]; then
    # Pinned Debian 13 genericcloud RELEASE image used as the EtherCAT/RT bake
    # base. Unlike the moving "-daily" image, a dated release has published
    # kernel headers, so module builds resolve. Bump this pin at least quarterly
    # (consciously, like ethercat-env SRC_HASH) from
    # https://cloud.debian.org/images/cloud/trixie/<DATE-BUILD>/.
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="debian-13-genericcloud-amd64-20260601-2496.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/trixie/20260601-2496/debian-13-genericcloud-amd64-20260601-2496.qcow2"
elif [[ "${OS_TYPE}" == "rocky8-epics-dev" ]]; then
    # EPICS-env from-source build host on the plain Rocky 8 base image.
    OS_VARIANT="rocky8"
    BASE_IMAGE_NAME="Rocky-8-GenericCloud-Base.latest.x86_64.qcow2"
    BASE_URL="https://download.rockylinux.org/pub/rocky/8/images/x86_64/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "debian13-epics-dev" ]]; then
    # Generic image for its full-driver kernel (hwmon); see the debian13 type.
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="debian-13-generic-amd64-daily.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/trixie/daily/latest/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "debian12-epics-dev" ]]; then
    OS_VARIANT="debian12"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="debian-12-generic-amd64.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/bookworm/latest/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "rocky10-epics-dev" ]]; then
    OS_VARIANT="rocky10"
    OSINFO_VARIANT="rocky9"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="Rocky-10-GenericCloud-Base.latest.x86_64.qcow2"
    BASE_URL="https://download.rockylinux.org/pub/rocky/10/images/x86_64/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "ubuntu24-epics-dev" ]]; then
    OS_VARIANT="ubuntu24"
    OSINFO_VARIANT="ubuntu24.04"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="noble-server-cloudimg-amd64.img"
    BASE_URL="https://cloud-images.ubuntu.com/noble/current/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "ubuntu26-epics-dev" ]]; then
    OS_VARIANT="ubuntu26"
    OSINFO_VARIANT="ubuntu25.10"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="resolute-server-cloudimg-amd64.img"
    BASE_URL="https://cloud-images.ubuntu.com/resolute/current/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "rocky8-archiver-dev" ]]; then
    # Archiver Appliance source-build host on the plain Rocky 8 base image.
    OS_VARIANT="rocky8"
    BASE_IMAGE_NAME="Rocky-8-GenericCloud-Base.latest.x86_64.qcow2"
    BASE_URL="https://download.rockylinux.org/pub/rocky/8/images/x86_64/${BASE_IMAGE_NAME}"
elif [[ "${OS_TYPE}" == "debian13-archiver-dev" ]]; then
    # Generic image for its full-driver kernel (hwmon); see the debian13 type.
    OS_VARIANT="debian13"
    VM_BOOT_FIRMWARE="uefi"
    BASE_IMAGE_NAME="debian-13-generic-amd64-daily.qcow2"
    BASE_URL="https://cloud.debian.org/images/cloud/trixie/daily/latest/${BASE_IMAGE_NAME}"
else
    printf "Error: Unsupported OS type: %s\n" "${OS_TYPE}"
    exit 1
fi

# --- Derived Paths ---
if [[ ! -d "${IMAGE_DIR}" ]]; then
    mkdir -p "${IMAGE_DIR}"
    chmod 755 "${IMAGE_DIR}"
fi
IMAGE_DIR="$(realpath "${IMAGE_DIR}")"

if [[ -n "${IMAGE_WORKFLOW_RUN_ID}" ]] && \
   ! image_workflow_validate_run_id "${IMAGE_WORKFLOW_RUN_ID}"; then
    printf "Error: IMAGE_WORKFLOW_RUN_ID must match YYYYMMDDTHHMMSSZ-<12 lowercase hex>\n" >&2
    exit 1
fi
if ! VM_NAME="$(image_workflow_vm_name \
    "${VM_PREFIX}" "${OS_TYPE}" "${NODE_ID}" "${IMAGE_WORKFLOW_RUN_ID}")"; then
    printf "Error: failed to resolve VM name\n" >&2
    exit 1
fi
if ! TARGET_DISK="$(image_workflow_vm_disk_path \
    "${IMAGE_DIR}" "${VM_PREFIX}" "${OS_TYPE}" "${NODE_ID}" \
    "${IMAGE_WORKFLOW_RUN_ID}")"; then
    printf "Error: failed to resolve VM disk path\n" >&2
    exit 1
fi
CLOUD_INIT_ISO="${IMAGE_DIR}/${VM_NAME}-seed.iso"

# --- Network Resolution ---
# Derives static IP from OS type and node identifier, and MAC from VM identity.
# IP:  ${NETWORK_SUBNET}.${OS_BASE + NODE_OFFSET}
# Existing domains retain their actual MAC; new names use a separate digest.
function resolve_network {
    local os_base=0
    local node_offset=0

    case "${OS_TYPE}" in
        debian13)               os_base=${DEBIAN13_IP_BASE} ;;
        debian12)               os_base=${DEBIAN12_IP_BASE} ;;
        rocky8)                 os_base=${ROCKY8_IP_BASE} ;;
        rocky10)                os_base=${ROCKY10_IP_BASE} ;;
        ubuntu24)               os_base=${UBUNTU24_IP_BASE} ;;
        ubuntu26)               os_base=${UBUNTU26_IP_BASE} ;;
        debian13-iocrunner)     os_base=${DEBIAN13_IOCRUNNER_IP_BASE} ;;
        rocky8-iocrunner)       os_base=${ROCKY8_IOCRUNNER_IP_BASE} ;;
        debian13-iocrunner-nfs) os_base=${DEBIAN13_IOCRUNNER_NFS_IP_BASE} ;;
        rocky8-iocrunner-nfs)   os_base=${ROCKY8_IOCRUNNER_NFS_IP_BASE} ;;
        debian13-ethercat)      os_base=${DEBIAN13_ETHERCAT_IP_BASE} ;;
        debian13-rtbase)        os_base=${DEBIAN13_RTBASE_IP_BASE} ;;
        debian13-epics-dev)     os_base=${DEBIAN13_EPICS_DEV_IP_BASE} ;;
        debian12-epics-dev)     os_base=${DEBIAN12_EPICS_DEV_IP_BASE} ;;
        rocky8-epics-dev)       os_base=${ROCKY8_EPICS_DEV_IP_BASE} ;;
        rocky10-epics-dev)      os_base=${ROCKY10_EPICS_DEV_IP_BASE} ;;
        ubuntu24-epics-dev)     os_base=${UBUNTU24_EPICS_DEV_IP_BASE} ;;
        ubuntu26-epics-dev)     os_base=${UBUNTU26_EPICS_DEV_IP_BASE} ;;
        rocky8-archiver-dev)    os_base=${ROCKY8_ARCHIVER_DEV_IP_BASE} ;;
        debian13-archiver-dev)  os_base=${DEBIAN13_ARCHIVER_DEV_IP_BASE} ;;
    esac

    case "${NODE_ID}" in
        main) node_offset=0 ;;
        dhcp)
            printf "Warning: NODE_ID=dhcp uses DHCP (no static IP).\n"
            return 1
            ;;
        *)
            # Deterministic hash of OS_TYPE and NODE_ID mapped to 160-254.
            # 160-199 sits between the highest static base (155) and the
            # old 200-254 window, and nothing else uses it, so widening
            # costs nothing and roughly halves the collision rate. A
            # fixed range still collides; register_dhcp reports it when it does.
            # Both go into the hash: an address identifies a VM, not a node
            # name. Hashing NODE_ID alone gave every OS type the same address
            # and the same MAC for a given node ID, so the second VM could not
            # be created at all.
            local hash=0
            local i ch
            local hash_key="${OS_TYPE}/${NODE_ID}"
            for (( i=0; i<${#hash_key}; i++ )); do
                printf -v ch '%d' "'${hash_key:$i:1}"
                hash=$(( (hash * 31 + ch) % 95 ))
            done
            local ip_last=$(( 160 + hash ))
            VM_IP="${NETWORK_SUBNET}.${ip_last}"
            VM_LEGACY_MAC=$(printf "%s:%02x:%02x" "${MAC_PREFIX}" "160" "${hash}")
            VM_MAC="$(vm_network_mac "${VM_NAME}")" || return 1
            printf "Note: NODE_ID=%s mapped to %s\n" "${NODE_ID}" "${VM_IP}"
            return 0
            ;;
    esac

    local ip_last=$(( os_base + node_offset ))
    VM_IP="${NETWORK_SUBNET}.${ip_last}"
    VM_LEGACY_MAC=$(printf "%s:%02x:%02x" "${MAC_PREFIX}" "${os_base}" "${node_offset}")
    VM_MAC="$(vm_network_mac "${VM_NAME}")" || return 1
}

# Resolve network (non-fatal if NODE_ID is unknown)
if ! resolve_network; then
    [[ "${NODE_ID}" == "dhcp" ]] || exit 1
fi

# --- Cleanup ---
function cleanup_domain_is_absent {
    local domains
    local domain

    # A successful full listing distinguishes absence from a failed lookup.
    if ! domains=$(virsh --connect "${LIBVIRT_URI}" list --all --name); then
        return 1
    fi
    while IFS= read -r domain; do
        [[ "${domain}" != "${VM_NAME}" ]] || return 1
    done <<< "${domains}"
    return 0
}

function do_cleanup {
    local target_record
    local state

    target_record="$(image_workflow_record_path "${TARGET_DISK}")"
    vm_record_check_authority "${IMAGE_DIR}" "${VM_NAME}" || return 1
    printf "Cleanup: %s\n" "${VM_NAME}"

    # Preserve the domain's actual MAC and disk pair until DHCP removal succeeds.
    if ! unregister_dhcp; then
        printf 'Error: DHCP cleanup failed; domain and disk files were preserved.\n' >&2
        return 1
    fi

    printf "  Stopping VM... "
    if virsh --connect "${LIBVIRT_URI}" destroy "${VM_NAME}"; then
        printf "[OK]\n"
    elif state=$(LC_ALL=C virsh --connect "${LIBVIRT_URI}" domstate "${VM_NAME}" 2>/dev/null) && \
         [[ "${state}" == "shut off" ]]; then
        printf "[already stopped]\n"
    elif cleanup_domain_is_absent; then
        printf "[already absent]\n"
    else
        printf 'Error: VM stop failed; disk pair and seed were preserved.\n' >&2
        return 1
    fi

    printf "  Undefining VM... "
    if virsh --connect "${LIBVIRT_URI}" undefine "${VM_NAME}" --nvram; then
        printf "[OK]\n"
    elif cleanup_domain_is_absent; then
        printf "[already absent]\n"
    else
        printf 'Error: VM undefine failed; disk pair and seed were preserved.\n' >&2
        return 1
    fi

    printf "  Removing disk pair... "
    rm -f -- "${TARGET_DISK}" "${target_record}" \
        && printf "[OK]\n" || printf "[not found]\n"

    printf "  Removing seed ISO... "
    rm -f "${CLOUD_INIT_ISO}" && printf "[OK]\n" || printf "[not found]\n"

    # The record files stay: the last event removed is how a later reader
    # learns that the guest is gone and by whom.
    vm_record_lifecycle_event "${IMAGE_DIR}" "${VM_NAME}" removed || return 1
}

# --- Graceful Shutdown ---
# Issues an ACPI shutdown request and polls until the domain reaches "shut off"
# or the timeout expires (60s default). Idempotent across all states:
#   - not defined / shut off  -> success, no-op
#   - running                 -> shutdown + poll
#   - other (paused, etc.)    -> reported as unexpected, exit 1
function do_stop {
    local state
    local max_retry="${VM_WAIT_SHUTDOWN_ATTEMPTS}"
    local interval="${VM_WAIT_SHUTDOWN_INTERVAL_SECONDS}"
    local attempt=0

    state=$(get_domain_state)
    case "${state}" in
        "not defined")
            printf "VM '%s' is not defined.\n" "${VM_NAME}"
            return 0
            ;;
        unavailable)
            printf "libvirt did not answer at %s; '%s' was not checked.\n" \
                "${LIBVIRT_URI}" "${VM_NAME}"
            return 1
            ;;
        "shut off")
            printf "VM '%s' is already shut off.\n" "${VM_NAME}"
            return 0
            ;;
        running)
            vm_record_check_authority "${IMAGE_DIR}" "${VM_NAME}" || return 1
            printf "VM '%s' is running. Shutting down (ACPI)...\n" "${VM_NAME}"
            virsh --connect "${LIBVIRT_URI}" shutdown "${VM_NAME}" >/dev/null
            while [[ ${attempt} -lt ${max_retry} ]]; do
                sleep "${interval}"
                state=$(get_domain_state)
                if [[ "${state}" == "shut off" ]]; then
                    printf "VM '%s' shut off [OK]\n" "${VM_NAME}"
                    vm_record_lifecycle_event "${IMAGE_DIR}" "${VM_NAME}" shutdown || return 1
                    return 0
                fi
                attempt=$(( attempt + 1 ))
            done
            printf "VM '%s' did not shut off within %ss\n" \
                "${VM_NAME}" "$(( max_retry * interval ))"
            return 1
            ;;
        *)
            printf "VM '%s' is in unexpected state: %s\n" "${VM_NAME}" "${state}"
            printf "Hint: run 'make %s.%s.clean' then re-run\n" "${OS_TYPE}" "${NODE_ID}"
            return 1
            ;;
    esac
}

# Requires a new provisioning input while preserving any existing domain or
# source disk. The printed cleanup command is the sole recovery action.
function require_fresh_input {
    local cleanup_command

    printf -v cleanup_command '%q -o %q -n %q -d %q -p %q -c' \
        "${SC_RPATH}" "${OS_TYPE}" "${NODE_ID}" "${IMAGE_DIR}" "${VM_PREFIX}"

    if virsh --connect "${LIBVIRT_URI}" dominfo "${VM_NAME}" >/dev/null 2>&1; then
        printf "Error: fresh provisioning requires an undefined domain: %s\n" \
            "${VM_NAME}" >&2
        printf "Cleanup: %s\n" "${cleanup_command}" >&2
        return 1
    fi

    if [[ -e "${TARGET_DISK}" || -L "${TARGET_DISK}" ]]; then
        printf "Error: fresh provisioning requires an absent source disk: %s\n" \
            "${TARGET_DISK}" >&2
        printf "Cleanup: %s\n" "${cleanup_command}" >&2
        return 1
    fi
}

# Discovers at most one host proxy script, extracts one quoted PROXY_URL
# assignment without executing the host file, and validates values used in
# generated package-manager and Git configuration.
function discover_proxy_configuration {
    local candidate
    local line
    local value
    local proxy_file_count=0
    local -a proxy_files=()
    local -a proxy_urls=()

    if [[ -d "${PROXY_SOURCE_DIR}" ]]; then
        shopt -s nullglob
        proxy_files=("${PROXY_SOURCE_DIR}"/*proxy.sh)
        shopt -u nullglob
    fi

    for candidate in "${proxy_files[@]}"; do
        if [[ -f "${candidate}" ]]; then
            PROXY_FILE="${candidate}"
            proxy_urls=()
            break
        fi
    done

    if [[ ${#proxy_files[@]} -gt 0 ]]; then
        for candidate in "${proxy_files[@]}"; do
            if [[ -f "${candidate}" ]]; then
                proxy_file_count=$((proxy_file_count + 1))
            fi
        done
        if [[ ${proxy_file_count} -gt 1 ]]; then
            printf "Error: multiple proxy files found in %s.\n" \
                "${PROXY_SOURCE_DIR}" >&2
            exit 1
        fi
    fi

    if [[ -z "${PROXY_FILE}" ]]; then
        return 0
    fi

    PROXY_FILE_NAME="${PROXY_FILE##*/}"
    if [[ ! "${PROXY_FILE_NAME}" =~ ^[A-Za-z0-9._-]+\.sh$ ]]; then
        printf "Error: proxy file name is not safe: %s\n" \
            "${PROXY_FILE_NAME}" >&2
        exit 1
    fi

    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?PROXY_URL[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            value="${BASH_REMATCH[2]}"
            case "${value}" in
                \"*\")
                    value="${value#\"}"
                    value="${value%\"}"
                    ;;
                \'*\')
                    value="${value#\'}"
                    value="${value%\'}"
                    ;;
                *)
                    printf "Error: proxy file must quote PROXY_URL.\n" >&2
                    exit 1
                    ;;
            esac
            proxy_urls+=("${value}")
        fi
    done < "${PROXY_FILE}"

    if [[ ${#proxy_urls[@]} -ne 1 ]]; then
        printf "Error: proxy file must contain exactly one PROXY_URL assignment.\n" >&2
        exit 1
    fi

    PROXY_URL="${proxy_urls[0]}"
    if ! proxy_contract_validate_url "${PROXY_URL}"; then
        exit 1
    fi
}

# --- Base Image Acquisition ---
# Names the class of the selected base image. The operationally important fact
# is not the file name but whether it can be obtained again: a moving upstream
# image reappears on the next run, a pinned one reappears at a fixed URL, and a
# locally baked one does not reappear at all.
function base_image_class {
    if [[ -z "${BASE_URL}" ]]; then
        printf "baked locally, not downloadable\n"
    elif [[ "${BASE_URL}" == *"/latest/"* || "${BASE_URL}" == *"/current/"* \
            || "${BASE_IMAGE_NAME}" == *"daily"* || "${BASE_IMAGE_NAME}" == *".latest."* ]]; then
        printf "upstream, moving\n"
    else
        printf "upstream, pinned\n"
    fi
}

# Never deletes the base image. A locally baked golden has no download URL, so
# removing it on a failed inspection destroys hours of work that cannot be
# fetched back; and for a downloadable image the curl below overwrites the
# target anyway, so a delete buys nothing there either. --force-share matches
# the bake's own inspection: without it qemu-img takes a lock and an image a
# running consumer is using is refused rather than described, which has nothing
# to do with the image being bad.
function verify_base_image {
    local info_output
    local info_rc

    if [[ -f "${BASE_IMAGE_FULL_PATH}" ]]; then
        printf "Base image: verifying... "
        info_rc=0
        info_output="$(qemu-img info --force-share "${BASE_IMAGE_FULL_PATH}" 2>&1)" \
            || info_rc=$?
        if [[ "${info_rc}" == "0" ]] && grep -q "file format: qcow2" <<< "${info_output}"; then
            printf "[OK]\n"
            return 0
        fi

        printf "[UNUSABLE]\n"
        printf "Error: base image %s did not verify.\n" "${BASE_IMAGE_FULL_PATH}" >&2
        printf "qemu-img: %s\n" "${info_output%%$'\n'*}" >&2
        if [[ -z "${BASE_URL}" ]]; then
            printf "Hint: this image is produced locally and has no download URL.\n" >&2
            printf "Hint: it was left in place; inspect it before re-baking.\n" >&2
            exit 1
        fi
        printf "Hint: re-downloading over it from %s\n" "${BASE_URL}" >&2
    fi

    if [[ -z "${BASE_URL}" ]]; then
        printf "Error: Base image %s not found and no download URL.\n" \
            "${BASE_IMAGE_FULL_PATH}" >&2
        # Provisioning never creates a missing baked pair on its own: the
        # selected environment must come from an existing valid image pair.
        printf "Hint: otherwise run the matching bin/bake_*_image.bash first.\n" >&2
        exit 1
    fi

    printf "Base image: downloading from mirror...\n"
    curl -f -L --retry 3 -o "${BASE_IMAGE_FULL_PATH}" "${BASE_URL}"
    printf "Base image: download complete.\n"
}

# --- Disk Preparation ---
function prepare_disk {
    if [[ -f "${TARGET_DISK}" ]]; then
        rm -f "${TARGET_DISK}"
    fi

    if ! IMAGE_WORKFLOW_RUN_ID="$(image_workflow_resolve_run_id \
        "${IMAGE_WORKFLOW_RUN_ID}")"; then
        printf "Error: failed to resolve image workflow run ID\n" >&2
        exit 1
    fi
    printf "Disk: copying independent qcow2... "
    image_workflow_copy_qcow2 "${BASE_IMAGE_FULL_PATH}" "${TARGET_DISK}" \
        "vm-disk" "${OS_TYPE}" "${IMAGE_WORKFLOW_RUN_ID}" "${BASE_IMAGE_NAME}" \
        || { printf "[FAILED]\n" >&2; exit 1; }
    printf "[OK]\n"

    printf "Disk: resizing independent qcow2 to %s... " "${VM_DISK_SIZE}"
    qemu-img resize "${TARGET_DISK}" "${VM_DISK_SIZE}" > /dev/null \
        || { printf "[FAILED]\n" >&2; exit 1; }
    printf "[OK]\n"
}

# --- Cloud-Init Seed Generation ---
function merge_proxy_user_data {
    local user_data_path="$1"
    local merged_path line proxy_write_files
    local write_files_count runcmd_count final_message_count
    local merged_write_files_count merged_runcmd_count apply_count
    local merged_packages_count
    local inserted_write_files=false inserted_apply=false
    local skipping_packages=false

    if [[ -z "${PROXY_FILE}" ]]; then
        return 0
    fi

    write_files_count="$(grep -Ec '^write_files:' "${user_data_path}" || true)"
    runcmd_count="$(grep -Ec '^runcmd:' "${user_data_path}" || true)"
    final_message_count="$(grep -Ec '^final_message:' "${user_data_path}" || true)"
    if [[ ( "${write_files_count}" != 0 && "${write_files_count}" != 1 ) ||
          ( "${runcmd_count}" != 0 && "${runcmd_count}" != 1 ) ||
          "${final_message_count}" != 1 ]]; then
        printf "Error: unsupported cloud-init structure for proxy merge.\n" >&2
        return 1
    fi

    merged_path="$(mktemp "${user_data_path}.proxy-merge.XXXXXX")" || return 1
    if ! proxy_write_files="$(proxy_contract_render_write_files "${OS_VARIANT}" "${PROXY_URL}")"; then
        rm -f -- "${merged_path}"
        return 1
    fi
    # The cloud-init packages module installs in the config stage, before the
    # runcmd proxy apply in the final stage. In a no-direct-route topology the
    # package manager has no proxy yet and cannot fetch, so drop the packages
    # directive here and let post-apply provisioning install packages through
    # the applied proxy.
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" =~ ^packages: ]]; then
            skipping_packages=true
            continue
        fi
        # This block boundary (the packages: key starts it; the first line not
        # starting with whitespace, a blank line included, ends it) is mirrored
        # by tests/check-package-parity.bash so the parity guard reads exactly
        # the set dropped here. Keep the two boundary rules in sync.
        if [[ "${skipping_packages}" == true ]]; then
            if [[ "${line}" =~ ^[[:space:]] ]]; then
                continue
            fi
            skipping_packages=false
        fi
        if [[ "${write_files_count}" == 1 && "${line}" =~ ^write_files: ]]; then
            printf '%s\n' "${line}" "${proxy_write_files#*$'\n'}" >> "${merged_path}"
            inserted_write_files=true
            continue
        fi
        if [[ "${runcmd_count}" == 1 && "${line}" =~ ^runcmd: ]] ||
           [[ "${runcmd_count}" == 0 && "${line}" =~ ^final_message: ]]; then
            if [[ "${inserted_write_files}" == false ]]; then
                printf '%s\n\n' "${proxy_write_files}" >> "${merged_path}"
                inserted_write_files=true
            fi
            if [[ "${runcmd_count}" == 0 ]]; then
                printf 'runcmd:\n' >> "${merged_path}"
                printf '%s\n\n' \
                    '  - [sudo, /bin/bash, -p, /run/cloud-provision/proxy_contract.bash, apply]' \
                    >> "${merged_path}"
                inserted_apply=true
            fi
        fi
        printf '%s\n' "${line}" >> "${merged_path}"
        if [[ "${runcmd_count}" == 1 && "${line}" =~ ^runcmd: ]]; then
            printf '%s\n' \
                '  - [sudo, /bin/bash, -p, /run/cloud-provision/proxy_contract.bash, apply]' \
                >> "${merged_path}"
            inserted_apply=true
        fi
    done < "${user_data_path}"

    merged_write_files_count="$(grep -Ec '^write_files:' "${merged_path}" || true)"
    merged_runcmd_count="$(grep -Ec '^runcmd:' "${merged_path}" || true)"
    apply_count="$(grep -Fxc \
        '  - [sudo, /bin/bash, -p, /run/cloud-provision/proxy_contract.bash, apply]' \
        "${merged_path}" || true)"
    merged_packages_count="$(grep -Ec '^packages:' "${merged_path}" || true)"
    if [[ "${inserted_write_files}" != true || "${inserted_apply}" != true ||
          "${merged_write_files_count}" != 1 || "${merged_runcmd_count}" != 1 ||
          "${apply_count}" != 1 || "${merged_packages_count}" != 0 ]]; then
        rm -f -- "${merged_path}"
        printf "Error: proxy cloud-init merge did not produce one write_files and runcmd.\n" >&2
        return 1
    fi
    chmod --reference="${user_data_path}" "${merged_path}" || {
        rm -f -- "${merged_path}"
        return 1
    }
    mv -f -- "${merged_path}" "${user_data_path}"
}

function guest_hostname {
    local LC_ALL=C
    local digest
    local prefix_length

    if [[ ${#VM_NAME} -le ${VM_HOSTNAME_MAX_LENGTH} ]]; then
        printf '%s\n' "${VM_NAME}"
        return 0
    fi
    digest="$(printf '%s' "${VM_NAME}" | sha256sum)" || return 1
    digest="${digest%% *}"
    [[ "${digest}" =~ ^[0-9a-f]{64}$ ]] || return 1
    prefix_length=$((VM_HOSTNAME_MAX_LENGTH - VM_HOSTNAME_HASH_LENGTH - 1))
    printf '%s-%s\n' "${VM_NAME:0:prefix_length}" "${digest:0:VM_HOSTNAME_HASH_LENGTH}"
}

function generate_seed {
    local pub_key_path=""
    local pub_key_data=""
    local hostname
    local seed_dir="${IMAGE_DIR}/${VM_NAME}.seed_staging"
    # Variants share the base OS cloud-init template (e.g. rocky8-iocrunner uses user-data.rocky8).
    local user_data_template="${SC_TOP}/templates/user-data.${OS_VARIANT}"

    # SSH key discovery
    for key_file in "id_ed25519.pub" "id_rsa.pub"; do
        if [[ -f "${HOME}/.ssh/${key_file}" ]]; then
            pub_key_path="${HOME}/.ssh/${key_file}"
            break
        fi
    done

    if [[ -z "${pub_key_path}" ]]; then
        printf "Error: No SSH public key found in ~/.ssh/\n"
        exit 1
    fi
    pub_key_data=$(cat "${pub_key_path}")

    if [[ ! -f "${user_data_template}" ]]; then
        printf "Error: user-data template not found: %s\n" "${user_data_template}"
        exit 1
    fi

    printf "Seed: generating cloud-init ISO... "

    rm -rf "${seed_dir}"
    mkdir -p "${seed_dir}"

    # Keep guest hostnames within one DNS label while retaining VM identity.
    hostname="$(guest_hostname)" || {
        printf 'Error: failed to derive guest hostname.\n' >&2
        exit 1
    }
    printf "instance-id: %s\n" "$(uuidgen)" > "${seed_dir}/meta-data"
    printf "local-hostname: %s\n" "${hostname}" >> "${seed_dir}/meta-data"

    # user-data: inject SSH key into OS-specific template
    export PUB_KEY_DATA="${pub_key_data}"
    perl -pe 's/SSH_AUTHORIZED_KEY_PLACEHOLDER/$ENV{PUB_KEY_DATA}/g' \
        "${user_data_template}" > "${seed_dir}/user-data"
    merge_proxy_user_data "${seed_dir}/user-data" || exit 1

    if [[ -f "${CLOUD_INIT_ISO}" ]]; then
        rm -f "${CLOUD_INIT_ISO}"
    fi

    # genisoimage writes its statistics to stderr even on success, so the
    # output is captured rather than discarded and replayed only on failure.
    # Discarding it left a failed run showing a truncated progress line and no
    # reason at all. The staging directory is deliberately left in place when
    # this fails: it holds the exact inputs that produced the failure.
    local iso_log
    iso_log="$(mktemp)"
    if ! genisoimage -output "${CLOUD_INIT_ISO}" \
        -volid cidata -joliet -rock \
        -input-charset utf-8 \
        -graft-points \
        "user-data=${seed_dir}/user-data" \
        "meta-data=${seed_dir}/meta-data" 2>"${iso_log}"; then
        printf "[FAILED]\n"
        printf "Error: cloud-init seed generation failed for %s\n" "${VM_NAME}" >&2
        sed 's/^/  genisoimage: /' "${iso_log}" >&2
        printf "Staging left for inspection: %s\n" "${seed_dir}" >&2
        rm -f -- "${iso_log}"
        exit 1
    fi
    rm -f -- "${iso_log}"

    rm -rf "${seed_dir}"
    printf "[OK]\n"
}

# --- VM Provisioning ---
function provision_vm {
    printf "Provisioning: %s\n" "${VM_NAME}"

    local boot_args=()
    if [[ -n "${VM_BOOT_FIRMWARE}" ]]; then
        boot_args=(--boot "${VM_BOOT_FIRMWARE}")
    fi


    local net_args="network=${LIBVIRT_NETWORK},model=virtio"
    if [[ -n "${VM_MAC}" ]]; then
        net_args="${net_args},mac=${VM_MAC}"
    fi

    virt-install \
        --connect "${LIBVIRT_URI}" \
        --name "${VM_NAME}" \
        --vcpus "${VM_VCPUS}" \
        --memory "${VM_RAM}" \
        --disk path="${TARGET_DISK}",format=qcow2,bus=virtio \
        --disk path="${CLOUD_INIT_ISO}",device=cdrom,bus=sata \
        --import \
        --network "${net_args}" \
        --os-variant "${OSINFO_VARIANT:-${OS_VARIANT}}" \
        --graphics none \
        "${boot_args[@]+"${boot_args[@]}"}" \
        --noautoconsole
}

# --- Domain State Inspection ---
# Reports libvirt domain state without polling. Treats undefined domains as
# a first-class state so callers can branch without inspecting virsh exit codes.
# Reports the domain state as libvirt sees it, plus two states of our own.
# "not defined" means libvirt answered and has no such domain. "unavailable"
# means libvirt did not answer at all: domstate fails identically for both, so
# the connection is asked separately rather than assuming absence. Reporting an
# outage as absence would tell the operator to provision a VM that may already
# exist, and would let a stop exit 0 for a question nobody answered.
function get_domain_state {
    local state
    if state=$(virsh --connect "${LIBVIRT_URI}" domstate "${VM_NAME}" 2>/dev/null); then
        printf "%s\n" "${state}"
        return 0
    fi
    if virsh --connect "${LIBVIRT_URI}" uri >/dev/null 2>&1; then
        printf "not defined\n"
    else
        printf "unavailable\n"
    fi
}

# Resolves the runtime IP: prefers the statically reserved VM_IP, falls back
# to virsh domifaddr for DHCP-only nodes. Empty stdout means no IP yet.
function resolve_runtime_ip {
    if [[ -n "${VM_IP}" ]]; then
        printf "%s\n" "${VM_IP}"
        return 0
    fi
    virsh --connect "${LIBVIRT_URI}" domifaddr "${VM_NAME}" 2>/dev/null \
        | awk '/ipv4/ {print $4; exit}' | cut -d'/' -f1
}

# --- SSH Readiness Contract ---
# Readiness means a non-interactive, key-only login as SSH_USER that reaches
# remote command execution. BatchMode=yes removes password and keyboard-
# interactive authentication, so a probe can pass only with a usable key, and
# the probe runs a remote command rather than opening a socket. A first-time
# host key is accepted; accept-new rejects a CHANGED host key. That case means
# the address now answers for a
# different host, which is a different fact from "not ready yet", so ssh_probe
# reports it separately and the callers say so.
#
# Connection multiplexing is refused, not merely left unconfigured. An operator
# ssh_config that sets ControlMaster/ControlPath under Host * names its socket
# after the connection target, and this repository's VMs are destroyed and
# recreated at fixed addresses. A master left alive by a previous run then
# accepts the next run's first connection and fails mid-request behind it; ssh
# falls back to a direct connection and returns with O_NONBLOCK set on the
# caller's stdin, which it never clears. Ansible refuses to start on a
# non-blocking stdin, so the leak surfaces hours later at a bake's playbook
# step. Both options are needed: ControlPath=none stops this ssh from using a
# socket, ControlMaster=no stops it from becoming one for the next call.
declare -g SSH_USER="vmadmin"
declare -ag SSH_PROBE_OPTIONS=(
    -o StrictHostKeyChecking=accept-new
    -o "ConnectTimeout=${VM_WAIT_SSH_CONNECT_TIMEOUT_SECONDS}"
    -o BatchMode=yes
    -o ControlMaster=no
    -o ControlPath=none
)

# Runs one remote command under the contract above and prints its stdout.
# Returns 0 on success, 2 when the stored host key conflicts, 1 otherwise.
function ssh_probe {
    local ip_addr="$1"
    shift
    local stderr_file
    local rc=0

    stderr_file="$(mktemp)"
    # shellcheck disable=SC2029
    # Client-side expansion is intended: callers pass a fixed remote command.
    ssh "${SSH_PROBE_OPTIONS[@]}" "${SSH_USER}@${ip_addr}" "$@" \
        2>"${stderr_file}" || rc=$?
    if [[ "${rc}" != "0" ]] && grep -qE \
        'REMOTE HOST IDENTIFICATION HAS CHANGED|Host key verification failed' \
        "${stderr_file}"; then
        rc=2
    fi
    rm -f -- "${stderr_file}"
    return "${rc}"
}

# Prints the operator-facing explanation and repair for a host-key conflict.
function report_host_key_conflict {
    local ip_addr="$1"

    printf "SSH: %s answers with a different host key than the stored one.\n" \
        "${ip_addr}"
    printf "SSH: repair with: ssh-keygen -f %s/.ssh/known_hosts -R %s\n" \
        "${HOME}" "${ip_addr}"
}

# Reads cloud-init readiness without privilege. The `cloud-init status` tool is
# avoided: the 23.4-7.el8_10.11.0.2 rebuild hardens /run/cloud-init to 0700, so
# an unprivileged call aborts reading /run/cloud-init/cloud.cfg with a
# PermissionError and prints no status word, and the tool's exit code is not
# portable across versions (25.1.4 exits 2 while printing "done"). Instead the
# probe reads two files cloud-init writes world-readable on every supported
# version, and parse_cloud_init_status derives the status word from them.
declare -g CLOUD_INIT_READINESS_PROBE='if [ -f /var/lib/cloud/instance/boot-finished ]; then echo boot-finished:yes; else echo boot-finished:no; fi; cat /var/lib/cloud/data/status.json 2>/dev/null'

# Parses the CLOUD_INIT_READINESS_PROBE output. boot-finished existence marks a
# finished boot; status.json carries a per-stage "errors" array and a top-level
# "stage". Non-empty errors give "error"; a finished boot with "stage": null
# gives "done"; anything else is still "running". Returns success only for done.
function parse_cloud_init_status {
    local output="$1"
    local boot_finished="no"
    local status="unknown"
    local total_errors=0
    local empty_errors=0

    if [[ "${output}" == *"boot-finished:yes"* ]]; then
        boot_finished="yes"
    fi

    # An empty array renders as `"errors": []`; a non-empty one breaks onto
    # further lines, so a mismatch in the two counts means an error is present.
    # The leading quote keeps this from matching "recoverable_errors".
    total_errors=$(grep -c '"errors":' <<< "${output}" || true)
    empty_errors=$(grep -Ec '"errors": \[\]' <<< "${output}" || true)

    if [[ "${boot_finished}" != "yes" ]]; then
        status="running"
    elif [[ "${total_errors}" -ne "${empty_errors}" ]]; then
        status="error"
    elif grep -q '"stage": null' <<< "${output}"; then
        status="done"
    else
        status="running"
    fi

    printf "%s\n" "${status}"
    [[ "${status}" == "done" ]]
}

# --- Status Report ---
# Single-pass diagnostic used by `-s` and the `<os>.<node>.status` make target.
# Always prints Domain / IP / SSH / cloud-init lines plus a summary block so
# operators see partial progress regardless of which stage is failing.
# Exit code is 0 only when domain is running, SSH succeeds, and cloud-init is done.
function print_status_report {
    local domain_state ip_addr ci_output ci_status
    local rc=0

    domain_state=$(get_domain_state)
    printf "Domain     : %s\n" "${domain_state}"

    if [[ "${domain_state}" != "running" ]]; then
        printf "IP         : (n/a)\n"
        printf "SSH        : (n/a)\n"
        printf "cloud-init : (n/a)\n"
        printf "%s\n" "------------------------------------------------------------"
        printf "VM Name    : %s\n" "${VM_NAME}"
        case "${domain_state}" in
            "shut off")
                printf "Hint       : virsh -c %s start %s\n" "${LIBVIRT_URI}" "${VM_NAME}"
                ;;
            "not defined")
                printf "Hint       : run 'make %s.%s' to provision\n" "${OS_TYPE}" "${NODE_ID}"
                ;;
            unavailable)
                printf "Hint       : libvirt did not answer at %s; the domain was not checked\n" \
                    "${LIBVIRT_URI}"
                ;;
            *)
                printf "Hint       : run 'make %s.%s.clean' then re-run\n" "${OS_TYPE}" "${NODE_ID}"
                ;;
        esac
        printf "%s\n" "------------------------------------------------------------"
        return 1
    fi

    ip_addr=$(resolve_runtime_ip)
    if [[ -z "${ip_addr}" ]]; then
        printf "IP         : (not yet assigned)\n"
        printf "SSH        : (n/a)\n"
        printf "cloud-init : (n/a)\n"
        rc=1
    else
        printf "IP         : %s\n" "${ip_addr}"

        local probe_rc=0
        ssh_probe "${ip_addr}" "exit" >/dev/null || probe_rc=$?
        if [[ "${probe_rc}" == "0" ]]; then
            printf "SSH        : ready\n"
            ci_output=$(ssh_probe "${ip_addr}" "${CLOUD_INIT_READINESS_PROBE}" || true)
            ci_status=$(parse_cloud_init_status "${ci_output}") || rc=1
            printf "cloud-init : %s\n" "${ci_status}"
        elif [[ "${probe_rc}" == "2" ]]; then
            printf "SSH        : host key mismatch\n"
            printf "cloud-init : (n/a)\n"
            report_host_key_conflict "${ip_addr}"
            rc=1
        else
            printf "SSH        : not available\n"
            printf "cloud-init : (n/a)\n"
            rc=1
        fi
    fi

    printf "%s\n" "------------------------------------------------------------"
    printf "VM Name    : %s\n" "${VM_NAME}"
    if [[ -n "${ip_addr}" ]]; then
        printf "IP Address : %s\n" "${ip_addr}"
        printf "SSH command: ssh vmadmin@%s\n" "${ip_addr}"
    fi
    printf "%s\n" "------------------------------------------------------------"

    return ${rc}
}

# --- VM Readiness Check ---
function wait_for_vm {
    local mode="${1:-retry}"
    local ip_addr="${VM_IP}"

    # Static IP: skip polling, go straight to readiness check
    if [[ -n "${ip_addr}" ]]; then
        wait_for_ssh "${ip_addr}" "${mode}" || return 1
        wait_for_cloud_init "${ip_addr}" "${mode}" || return 1

        printf "%s\n" "------------------------------------------------------------"
        printf "VM Name    : %s\n" "${VM_NAME}"
        printf "IP Address : %s\n" "${ip_addr}"
        printf "SSH        : ssh vmadmin@%s\n" "${ip_addr}"
        printf "%s\n" "------------------------------------------------------------"
        return 0
    fi

    # DHCP fallback: poll for IP
    local max_retry="${VM_WAIT_IP_ATTEMPTS}"
    local interval="${VM_WAIT_IP_INTERVAL_SECONDS}"
    local attempt=0

    printf "Status: retrieving IP for %s...\n" "${VM_NAME}"

    while [[ ${attempt} -lt ${max_retry} ]]; do
        ip_addr=$(virsh --connect "${LIBVIRT_URI}" domifaddr "${VM_NAME}" 2>/dev/null \
            | awk '/ipv4/ {print $4; exit}' | cut -d'/' -f1)

        if [[ -n "${ip_addr}" ]]; then
            wait_for_ssh "${ip_addr}" "${mode}" || return 1
            wait_for_cloud_init "${ip_addr}" "${mode}" || return 1

            printf "%s\n" "------------------------------------------------------------"
            printf "VM Name    : %s\n" "${VM_NAME}"
            printf "IP Address : %s\n" "${ip_addr}"
            printf "SSH        : ssh vmadmin@%s\n" "${ip_addr}"
            printf "%s\n" "------------------------------------------------------------"
            return 0
        fi

        if [[ "${mode}" == "once" ]]; then
            printf "Status: IP not available.\n"
            return 1
        fi

        attempt=$(( attempt + 1 ))
        if [[ ${attempt} -lt ${max_retry} ]]; then
            printf "Status: IP not yet available. Retrying in %ss... (%s/%s)\n" \
                "${interval}" "${attempt}" "${max_retry}"
            sleep "${interval}"
        fi
    done

    printf "Status: IP not available. Check manually: %s -s\n" "$(basename "$0")"
    return 1
}

# Removes only this address's stored identity, for every new domain and for an
# existing domain under -R. The first readiness connection accepts the new key
# through the normal SSH contract.
function refresh_host_key {
    local ip_addr="$1"
    local known_hosts="${HOME}/.ssh/known_hosts"
    local workspace matches
    local rc=0
    local lookup_rc=0

    [[ "${DO_REFRESH_HOST_KEY}" == true ]] || return 0
    [[ -n "${ip_addr}" ]] || return 0
    [[ -e "${known_hosts}" || -L "${known_hosts}" ]] || return 0
    if [[ ! -f "${known_hosts}" || -L "${known_hosts}" ]]; then
        printf 'Error: host-key refresh requires a regular non-symlink file: %s\n' \
            "${known_hosts}" >&2
        return 1
    fi
    workspace="$(mktemp -d "${known_hosts}.refresh.XXXXXX")" || return 1
    # Remove an exact address from shared host lists before OpenSSH removes
    # whole matching lines. Keep every other host token and the key bytes.
    if ! cp -p -- "${known_hosts}" "${workspace}/known_hosts" || \
       ! awk -v target="${ip_addr}" '
        /^[[:space:]]*#/ || NF == 0 { print; next }
        {
            field = ($1 ~ /^@/) ? 2 : 1
            hosts = $field
            count = split(hosts, tokens, ",")
            found = 0
            kept = ""
            for (i = 1; i <= count; i++) {
                if (tokens[i] == target) found = 1
                else kept = kept (kept == "" ? "" : ",") tokens[i]
            }
            if (count > 1 && found) {
                if (kept != "") {
                    start = index($0, hosts)
                    print substr($0, 1, start - 1) kept substr($0, start + length(hosts))
                }
                next
            }
            print
        }
    ' "${known_hosts}" > "${workspace}/normalized" || \
       ! cat "${workspace}/normalized" > "${workspace}/known_hosts"; then
        rc=1
    fi
    if [[ "${rc}" == 0 ]]; then
        matches="$(ssh-keygen -f "${workspace}/known_hosts" -F "${ip_addr}")" || lookup_rc=$?
        # A matching pattern identifies more than one address. Refuse instead
        # of deleting its shared trust entry. Hashed single hosts are safe.
        # OpenSSH returns 1 when no key matches; other failures stop refresh.
        if [[ "${lookup_rc}" != 0 && "${lookup_rc}" != 1 ]]; then
            rc=1
        elif ! awk -v target="${ip_addr}" '
            /^[[:space:]]*#/ || NF == 0 { next }
            {
                host = ($1 ~ /^@/) ? $2 : $1
                if (host != target && host !~ /^\|1\|[^,]+$/) exit 1
            }
        ' <<< "${matches}"; then
            printf 'Error: cannot refresh a shared host pattern for %s.\n' "${ip_addr}" >&2
            rc=1
        elif ! ssh-keygen -f "${workspace}/known_hosts" -R "${ip_addr}" || \
             ! mv -- "${workspace}/known_hosts" "${known_hosts}"; then
            rc=1
        fi
    fi
    rm -rf -- "${workspace}"
    if [[ "${rc}" != 0 ]]; then
        printf "Error: failed to refresh the stored SSH key for %s.\n" \
            "${ip_addr}" >&2
        return 1
    fi
    return 0
}

function wait_for_ssh {
    local ip_addr="$1"
    local mode="${2:-retry}"
    local max_retry="${VM_WAIT_SSH_ATTEMPTS}"
    local interval="${VM_WAIT_SSH_INTERVAL_SECONDS}"
    local attempt=0
    local probe_rc

    refresh_host_key "${ip_addr}" || return 1

    while [[ ${attempt} -lt ${max_retry} ]]; do
        probe_rc=0
        ssh_probe "${ip_addr}" "exit" >/dev/null || probe_rc=$?
        if [[ "${probe_rc}" == "0" ]]; then
            printf "SSH: ready [OK]\n"
            return 0
        fi

        # A changed host key will not resolve by waiting; retrying only spends
        # the budget and then blames the wrong thing.
        if [[ "${probe_rc}" == "2" ]]; then
            report_host_key_conflict "${ip_addr}"
            return 1
        fi

        if [[ "${mode}" == "once" ]]; then
            printf "SSH: not available.\n"
            return 1
        fi

        attempt=$(( attempt + 1 ))
        if [[ ${attempt} -lt ${max_retry} ]]; then
            printf "SSH: retrying in %ss... (%s/%s)\n" "${interval}" "${attempt}" "${max_retry}"
            sleep "${interval}"
        fi
    done

    printf "SSH: not available after %s attempts.\n" "${max_retry}"
    return 1
}

function wait_for_cloud_init {
    local ip_addr="$1"
    local mode="${2:-retry}"
    # The default spans 30 minutes between the first and final polls so a
    # healthy package-installing boot is not failed by a short fixed window.
    local max_retry="${VM_WAIT_CLOUD_INIT_ATTEMPTS}"
    local interval="${VM_WAIT_CLOUD_INIT_INTERVAL_SECONDS}"
    local attempt=0
    local status
    local ci_status

    while [[ ${attempt} -lt ${max_retry} ]]; do
        status=$(ssh_probe "${ip_addr}" "${CLOUD_INIT_READINESS_PROBE}" || true)

        if ci_status=$(parse_cloud_init_status "${status}"); then
            printf "cloud-init: complete [OK]\n"
            return 0
        fi

        if [[ "${mode}" == "once" ]]; then
            printf "cloud-init: %s\n" "${ci_status}"
            return 1
        fi

        attempt=$(( attempt + 1 ))
        if [[ ${attempt} -lt ${max_retry} ]]; then
            printf "cloud-init: retrying in %ss... (%s/%s)\n" "${interval}" "${attempt}" "${max_retry}"
            sleep "${interval}"
        fi
    done

    printf "cloud-init: not complete after %s attempts.\n" "${max_retry}"
    return 1
}

# --- Main ---
if [[ "${DO_FRESH}" == true ]]; then
    require_fresh_input || exit 1
fi
vm_network_existing_mac || exit 1

if [[ "${DO_RECORD_EVENT}" == true ]]; then
    vm_record_free_event "${IMAGE_DIR}" "${VM_NAME}" || exit 1
    printf "Recorded event %s for %s\n" "${REC_EVENT}" "${VM_NAME}"
    exit 0
fi

if [[ "${DO_CLEANUP}" == true ]]; then
    do_cleanup || exit 1
    exit 0
fi

if [[ "${DO_STATUS}" == true ]]; then
    if print_status_report; then
        exit 0
    else
        exit 1
    fi
fi

if [[ "${DO_STOP}" == true ]]; then
    if do_stop; then
        exit 0
    else
        exit 1
    fi
fi

printf "%s\n" "------------------------------------------------------------"
printf "OS Type    : %s\n" "${OS_TYPE}"
printf "Node ID    : %s\n" "${NODE_ID}"
printf "VM Name    : %s\n" "${VM_NAME}"
printf "Storage    : %s\n" "${IMAGE_DIR}"
if [[ -n "${VM_IP}" ]]; then
    printf "IP Address : %s\n" "${VM_IP}"
    printf "MAC Address: %s\n" "${VM_MAC}"
fi
printf "%s\n" "------------------------------------------------------------"

# Existing-domain dispatch (no interactive menu — all states resolve automatically):
#   - shut off  -> auto start + readiness check (symmetric to "not defined -> auto provision")
#   - running   -> emit IP/SSH summary and exit 0 (idempotent, group targets flow through)
#   - other     -> abnormal state (paused, crashed, ...) — print state and exit 1;
#                  user reclaims via `make <os>.<node>.clean` then re-run
# Ask the connection before the dispatch: dominfo fails identically for an
# absent domain and an unreachable libvirt, and taking an outage for absence
# would start provisioning a VM that may already exist.
if [[ "$(get_domain_state)" == "unavailable" ]]; then
    printf "Error: libvirt did not answer at %s; nothing was created.\n" \
        "${LIBVIRT_URI}" >&2
    exit 1
fi

if virsh --connect "${LIBVIRT_URI}" dominfo "${VM_NAME}" >/dev/null 2>&1; then
    existing_state=$(get_domain_state)

    case "${existing_state}" in
        "shut off")
            printf "VM '%s' is shut off. Starting...\n" "${VM_NAME}"
            virsh --connect "${LIBVIRT_URI}" start "${VM_NAME}"
            vm_record_lifecycle_event "${IMAGE_DIR}" "${VM_NAME}" started || exit 1
            wait_for_vm "retry" || exit 1
            printf "%s\n" "------------------------------------------------------------"
            printf "READY\n"
            printf "%s\n" "------------------------------------------------------------"
            exit 0
            ;;
        running)
            existing_ip=$(resolve_runtime_ip)
            refresh_host_key "${existing_ip}" || exit 1
            printf "VM '%s' is already running.\n" "${VM_NAME}"
            printf "%s\n" "------------------------------------------------------------"
            printf "VM Name    : %s\n" "${VM_NAME}"
            if [[ -n "${existing_ip}" ]]; then
                printf "IP Address : %s\n" "${existing_ip}"
                printf "SSH command: ssh vmadmin@%s\n" "${existing_ip}"
            else
                printf "IP Address : (not yet assigned)\n"
            fi
            printf "%s\n" "------------------------------------------------------------"
            exit 0
            ;;
        *)
            printf "VM '%s' is in unexpected state: %s\n" "${VM_NAME}" "${existing_state}"
            printf "Hint       : run 'make %s.%s.clean' then re-run\n" "${OS_TYPE}" "${NODE_ID}"
            exit 1
            ;;
    esac
fi

if [[ -n "${BASE_IMAGE_KIND}" ]]; then
    if ! BASE_IMAGE_NAME="$(image_workflow_select_latest_image \
        "${IMAGE_DIR}" "${BASE_IMAGE_KIND}" "${BASE_IMAGE_PLATFORM}")"; then
        printf "Error: no valid %s image found for %s in %s\n" \
            "${BASE_IMAGE_KIND}" "${BASE_IMAGE_PLATFORM}" "${IMAGE_DIR}" >&2
        exit 1
    fi
fi
BASE_IMAGE_FULL_PATH="${IMAGE_DIR}/${BASE_IMAGE_NAME}"

printf "Base image : %s (%s)\n" "${BASE_IMAGE_NAME}" "$(base_image_class)"

# The record fields are checked before anything is written, so a missing
# field never leaves a guest behind without its record.
if vm_record_requester_given; then
    : "${REC_IDENTITY_SOURCE:=runtime-provenance}"
    vm_record_check_create || exit 1
    vm_record_check_free_name "${IMAGE_DIR}" "${VM_NAME}" || exit 1
    WRITE_GUEST_RECORD=true
else
    printf "Warning: no --requester-* options; no guest record will be written.\n" >&2
fi

check_dhcp_lease || exit 1
discover_proxy_configuration
verify_base_image
prepare_disk
generate_seed
register_dhcp || exit 1
provision_vm
if [[ "${WRITE_GUEST_RECORD}" == true ]]; then
    guest_uuid="$(virsh --connect "${LIBVIRT_URI}" domuuid "${VM_NAME}")" || guest_uuid=""
    if [[ -z "${guest_uuid}" ]] || ! vm_record_write_created "${IMAGE_DIR}" "${VM_NAME}" \
        "${guest_uuid}" "$(basename "$(image_workflow_record_path "${TARGET_DISK}")")"; then
        printf "Error: partial creation: %s exists but its guest record was not written.\n" \
            "${VM_NAME}" >&2
        exit 1
    fi
    printf "Guest record: %s\n" "$(vm_record_fixed_path "${IMAGE_DIR}" "${VM_NAME}")"
fi
# A new guest generates new host keys, so a key stored for its address belongs
# to a removed VM and is refreshed without -R.
DO_REFRESH_HOST_KEY=true
wait_for_vm "retry" || exit 1

printf "%s\n" "------------------------------------------------------------"
printf "READY\n"
printf "%s\n" "------------------------------------------------------------"
