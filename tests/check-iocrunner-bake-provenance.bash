#!/usr/bin/env bash
#
# Verifies the shipped validator and the public bake promotion boundary.

set -euo pipefail

declare -g SCRIPT_DIR
declare -g TOP
declare -g VALIDATOR
declare -g BAKE
declare -g WORKSPACE
declare -g REAL_SSH_KEYGEN
declare -g REAL_ANSIBLE_PLAYBOOK
declare -g REAL_MKTEMP
declare -g VM_RECORD_CHECKER="${CODEX_HOME:-${HOME}/.codex}/skills/agent-collaboration/scripts/check_vm_records.pl"
declare -g TEST_TOTAL=0
declare -g TEST_PASSED=0
declare -g TEST_FAILED=0
declare -ag FAILED_DETAILS=()
readonly INSTANCE_TEST_LABEL="m3label9"
readonly INSTANCE_TEST_RUN_ID="20261210T120000Z-111111111111"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP="$(cd "${SCRIPT_DIR}/.." && pwd)"
VALIDATOR="${TOP}/bin/validate_iocrunner_bake.bash"
BAKE="${TOP}/bin/bake_iocrunner_image.bash"
REAL_SSH_KEYGEN="$(command -v ssh-keygen)"
REAL_ANSIBLE_PLAYBOOK="$(command -v ansible-playbook)"
REAL_MKTEMP="$(command -v mktemp)"
readonly REAL_SSH_KEYGEN REAL_ANSIBLE_PLAYBOOK REAL_MKTEMP

function cleanup {
    local rc=$?
    if [[ -n "${WORKSPACE:-}" && -d "${WORKSPACE}" ]]; then
        if [[ "${rc}" != "0" || "${KEEP_WORKSPACE:-0}" == 1 ]]; then
            printf "Retained workspace: %s\n" "${WORKSPACE}" >&2
            return "${rc}"
        fi
        rm -rf "${WORKSPACE}"
    fi
    return "${rc}"
}

trap cleanup EXIT

function record_pass {
    local name="$1"
    TEST_TOTAL=$((TEST_TOTAL + 1))
    TEST_PASSED=$((TEST_PASSED + 1))
    printf "[ PASS ] %s\n" "${name}"
}

function record_fail {
    local name="$1"
    local detail="$2"
    TEST_TOTAL=$((TEST_TOTAL + 1))
    TEST_FAILED=$((TEST_FAILED + 1))
    FAILED_DETAILS+=("${name}: ${detail}")
    printf "[ FAIL ] %s\n" "${name}" >&2
    printf "  %s\n" "${detail}" >&2
}

function expect_equal {
    local name="$1"
    local want="$2"
    local got="$3"

    if [[ "${got}" == "${want}" ]]; then
        record_pass "${name}"
    else
        record_fail "${name}" "expected ${want}, got ${got}"
    fi
}

function expect_success {
    local name="$1"
    local output
    shift
    if output="$("$@" 2>&1)"; then
        record_pass "${name}"
    else
        record_fail "${name}" "command returned nonzero: ${output}"
    fi
}

function expect_failure {
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        record_fail "${name}" "command unexpectedly succeeded"
    else
        record_pass "${name}"
    fi
}

# Pins that every ssh this repository makes to a lab VM refuses connection
# multiplexing. A bake reaches the VM through its own call sites and through
# create_vm.bash's readiness probe, so one recorded log covers both scripts.
#
# The assertion is on the arguments, deliberately. With the options removed the
# bake still succeeds and every other case in this file stays green, while on a
# real host a master left over from a previous run at the same address accepts
# the connection, fails mid-request, and hands the caller back a non-blocking
# stdin that the next ansible-playbook refuses to start on.
function assert_ssh_multiplexing_off {
    local label="$1"
    local arg_log="$2"
    local total=0
    local offenders=0

    if [[ ! -s "${arg_log}" ]]; then
        record_fail "${label} records ssh invocations" \
            "no ssh invocation reached ${arg_log}"
        return 0
    fi
    total="$(wc -l < "${arg_log}")"
    offenders="$(awk \
        '!/-o ControlMaster=no/ || !/-o ControlPath=none/ {count++} END {print count + 0}' \
        "${arg_log}")"
    printf "  ssh invocations recorded: %s (missing options: %s)\n" \
        "${total}" "${offenders}"
    expect_equal "${label} every ssh refuses multiplexing" "0" "${offenders}"
}

function assert_runtime_inventory {
    local label="$1"
    local path_log="$2"
    local snapshot="$3"
    local os_type="$4"
    local invocation_count=0
    local path_count=0
    local runtime_path=""
    local runtime_host=""

    if [[ -s "${path_log}" ]]; then
        invocation_count="$(wc -l < "${path_log}")"
        path_count="$(sort -u "${path_log}" | wc -l)"
        runtime_path="$(head -n 1 "${path_log}")"
    fi
    if [[ "${invocation_count}" == "1" && "${path_count}" == "1" ]]; then
        record_pass "${label} passes one runtime inventory to every play"
    else
        record_fail "${label} passes one runtime inventory to every play" \
            "invocations=${invocation_count}, paths=${path_count}"
    fi

    runtime_host="$(awk -v prefix="lab-${os_type}-build-" \
        'index($1, prefix) == 1 && $2 ~ /^ansible_host=192[.]168[.]123[.][0-9]+$/ && \
         $3 == "ansible_user=vmadmin" {print $1; exit}' \
        "${snapshot}" 2>/dev/null || true)"
    if [[ -n "${runtime_host}" ]] && \
       grep -Fxq "[${os_type}]" "${snapshot}" && \
       grep -Fxq '[iocrunner]' "${snapshot}" && \
       grep -Fxq "${runtime_host}" "${snapshot}"; then
        record_pass "${label} assigns the run-specific host to required groups"
    else
        record_fail "${label} assigns the run-specific host to required groups" \
            "runtime inventory did not contain the expected host and groups"
    fi

    if [[ -n "${runtime_path}" && ! -e "${runtime_path}" ]]; then
        record_pass "${label} removes the runtime inventory"
    else
        record_fail "${label} removes the runtime inventory" \
            "runtime inventory remains or its path was not recorded"
    fi
}

function init_checkout {
    local checkout="$1"
    local repo_url="$2"

    git init -q "${checkout}"
    git -C "${checkout}" config user.name "Bake Test"
    git -C "${checkout}" config user.email "bake@example.invalid"
    git -C "${checkout}" remote add origin "${repo_url}"
    printf "%s\n" "source" > "${checkout}/source.txt"
    git -C "${checkout}" add source.txt
    git -C "${checkout}" -c core.hooksPath=/dev/null commit -q -m "Create source fixture"
}

function write_runner {
    local runner_bin="$1"
    local identity="$2"

    cat > "${runner_bin}" <<EOF
#!/usr/bin/env bash
printf "%s\\n" "epics-ioc-runner version 1.0.0 (${identity})"
printf "%s\\n" "commit date:  2026-07-29T00:00:00Z"
EOF
    chmod +x "${runner_bin}"
}

function write_valid_manifest {
    local manifest="$1"
    local epics_commit="$2"
    local runner_commit="$3"
    local fixture_commit="$4"

    cat > "${manifest}" <<EOF
# iocrunner golden bake manifest
manifest_schema 1
bake_date 2026-07-29T00:00:00Z
os_type rocky8
cloud-provision 1111111111111111111111111111111111111111-dirty
ansible-provision 2222222222222222222222222222222222222222-dirty
epics_env_version 1.2.2
epics_base_version 7.0.10
base_image schema=1 name=base.qcow2 sha256=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
app_con schema=1 repo=https://github.com/jeonghanlee/con commit=${fixture_commit} state=clean-untagged tag=- recorded_at=2026-07-29T00:00:00Z
app_procserv schema=1 repo=https://github.com/jeonghanlee/procServ-env commit=${fixture_commit} state=clean-untagged tag=- recorded_at=2026-07-29T00:00:00Z
app_conserver schema=1 repo=https://github.com/jeonghanlee/conserver-env commit=${fixture_commit} state=clean-untagged tag=- recorded_at=2026-07-29T00:00:00Z
app_epics schema=1 repo=https://github.com/jeonghanlee/EPICS-env-distribution commit=${epics_commit} state=clean-untagged tag=- recorded_at=2026-07-29T00:00:00Z
app_ioc_runner schema=1 repo=https://github.com/jeonghanlee/epics-ioc-runner commit=${runner_commit} state=clean-untagged tag=- recorded_at=2026-07-29T00:00:00Z
pip3 fixture-package==1.0
EOF
    chmod 0644 "${manifest}"
}

function prepare_proxy_guest_root {
    local root="$1"
    local os_type="$2"
    local mode="$3"
    local os_family apply_contract script_hash baseline_root config_path mutation_path

    case "${os_type}" in
        debian13) os_family=debian ;;
        rocky8) os_family=rocky ;;
        *) printf 'unsupported proxy guest OS: %s\n' "${os_type}" >&2; return 1 ;;
    esac
    apply_contract="${PROXY_APPLY_CONTRACT:-${TOP}/bin/proxy_contract.bash}"
    mkdir -p \
        "${root}/etc/profile.d" \
        "${root}/etc/apt/apt.conf.d" \
        "${root}/etc/dnf" \
        "${root}/etc/sudoers.d" \
        "${root}/etc/ssh/sshd_config.d" \
        "${root}/home/vmadmin/.ssh" \
        "${root}/run/cloud-provision" \
        "${root}/usr/bin" \
        "${root}/usr/sbin" \
        "${root}/var/lib/cloud/instances/fixture" \
        "${root}/var/lib/cloud/seed/nocloud" \
        "${root}/var/log"
    chmod 0755 \
        "${root}" \
        "${root}/etc" \
        "${root}/etc/profile.d" \
        "${root}/etc/apt" \
        "${root}/etc/apt/apt.conf.d" \
        "${root}/etc/dnf" \
        "${root}/etc/sudoers.d" \
        "${root}/etc/ssh" \
        "${root}/etc/ssh/sshd_config.d" \
        "${root}/home" \
        "${root}/home/vmadmin" \
        "${root}/run" \
        "${root}/run/cloud-provision"
    chmod 0700 "${root}/home/vmadmin/.ssh"
    printf 'root:x:0:0:root:/root:/bin/bash\n' > "${root}/etc/passwd"
    printf 'vmadmin:x:%s:%s::/home/vmadmin:/bin/bash\n' \
        "$(id -u)" "$(id -g)" >> "${root}/etc/passwd"
    printf 'ID=%s\n' "${os_family}" > "${root}/etc/os-release"
    printf 'LANG=C\n' > "${root}/etc/environment"
    chmod 0640 "${root}/etc/environment"
    printf '[user]\n    name = Fixture\n' > "${root}/etc/gitconfig"
    chmod 0600 "${root}/etc/gitconfig"
    if [[ "${os_family}" == rocky ]]; then
        printf '[main]\nkeep_dnf=true\n' > "${root}/etc/dnf/dnf.conf"
        chmod 0640 "${root}/etc/dnf/dnf.conf"
        printf 'Port 22\nMatch User nobody\n    X11Forwarding no\n' \
            > "${root}/etc/ssh/sshd_config"
    else
        printf 'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n' \
            > "${root}/etc/ssh/sshd_config"
    fi
    chmod 0644 "${root}/etc/ssh/sshd_config"

    baseline_root="${root}.before"
    mkdir -p "${baseline_root}/etc/dnf" "${baseline_root}/etc/ssh"
    cp -p -- "${root}/etc/environment" "${baseline_root}/etc/environment"
    cp -p -- "${root}/etc/gitconfig" "${baseline_root}/etc/gitconfig"
    if [[ "${os_family}" == rocky ]]; then
        cp -p -- "${root}/etc/dnf/dnf.conf" "${baseline_root}/etc/dnf/dnf.conf"
        cp -p -- "${root}/etc/ssh/sshd_config" \
            "${baseline_root}/etc/ssh/sshd_config"
    fi

    cp -- "${apply_contract}" "${root}/run/cloud-provision/proxy_contract.bash"
    chmod 0700 "${root}/run/cloud-provision/proxy_contract.bash"
    script_hash="$(sha256sum "${apply_contract}")"
    script_hash="${script_hash%% *}"
    printf 'schema=1\nproxy_url=http://fixture.invalid/\nscript_sha256=%s\n' \
        "${script_hash}" > "${root}/run/cloud-provision/proxy-contract.input"
    chmod 0600 "${root}/run/cloud-provision/proxy-contract.input"

    cat > "${root}/usr/sbin/visudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == -cf && -f "$2" ]]
grep -Fq 'Defaults env_keep +=' "$2"
EOF

    cat > "${root}/usr/sbin/sshd" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
guest_root="${0%/usr/sbin/sshd}"
config=""
previous=""
for argument in "$@"; do
    if [[ "${previous}" == -f ]]; then
        config="${argument}"
    fi
    previous="${argument}"
done
[[ -n "${config}" && -f "${config}" ]]
if grep -Fq 'PermitUserEnvironment yes' "${config}" ||
   grep -Fq 'PermitUserEnvironment yes' "${guest_root}/etc/ssh/sshd_config.d/95cloud-provision-proxy.conf"; then
    printf '%s\n' 'permituserenvironment yes'
else
    printf '%s\n' 'permituserenvironment no'
fi
EOF

    cat > "${root}/usr/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == reload ]]
case "$2" in
    ssh|sshd) ;;
    *) exit 2 ;;
esac
EOF

    cat > "${root}/usr/bin/cloud-init" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
root="${0%/usr/bin/cloud-init}"
if [[ "$*" == "clean --help" ]]; then
    printf '%s\n' 'usage: cloud-init clean [--logs] [--seed]'
    exit 0
fi
[[ "${1:-}" == clean ]]
rm -f -- "${root}/var/lib/cloud/instance"
rm -rf -- "${root}/var/lib/cloud/instances"/*
for argument in "$@"; do
    case "${argument}" in
        --logs)
            rm -f -- "${root}/var/log/cloud-init.log" \
                "${root}/var/log/cloud-init-output.log"
            ;;
        --seed)
            rm -rf -- "${root}/var/lib/cloud/seed"/*
            ;;
    esac
done
EOF
    chmod 0755 \
        "${root}/usr/sbin/visudo" \
        "${root}/usr/sbin/sshd" \
        "${root}/usr/bin/systemctl" \
        "${root}/usr/bin/cloud-init"
    "${root}/run/cloud-provision/proxy_contract.bash" \
        --test-root "${root}" apply > "${root}/proxy-apply.log"

    if [[ "${mode}" == placement-tamper ]]; then
        config_path="${root}/etc/ssh/sshd_config"
        mutation_path="${root}/etc/ssh/.sshd_config.placement-tamper"
        awk \
            -v begin='# BEGIN CLOUD-PROVISION PROXY CONTRACT' \
            -v end='# END CLOUD-PROVISION PROXY CONTRACT' '
            $0 == begin { inside = 1 }
            inside {
                block = block $0 ORS
                if ($0 == end) inside = 0
                next
            }
            { body = body $0 ORS }
            END { printf "%s%s", body, block }
        ' "${config_path}" > "${mutation_path}"
        chmod --reference="${config_path}" "${mutation_path}"
        mv -- "${mutation_path}" "${config_path}"
    fi

    printf '%s\n' 'instance state' > "${root}/var/lib/cloud/instances/fixture/state"
    ln -s "instances/fixture" "${root}/var/lib/cloud/instance"
    printf '%s\n' '#cloud-config' > "${root}/var/lib/cloud/seed/nocloud/user-data"
    printf '%s\n' 'cloud-init log' > "${root}/var/log/cloud-init.log"
    printf '%s\n' 'cloud-init output' > "${root}/var/log/cloud-init-output.log"
    chmod 0644 \
        "${root}/etc/passwd" \
        "${root}/etc/os-release" \
        "${root}/var/log/cloud-init.log" \
        "${root}/var/log/cloud-init-output.log"
}

function run_validator {
    local manifest="$1"
    local epics_checkout="$2"
    local runner_checkout="$3"
    local runner_bin="$4"
    local receipt
    local rc=0

    receipt="$(mktemp -d "${WORKSPACE}/validator-call.XXXXXX")"
    printf '%q ' "${VALIDATOR}" "$@" > "${receipt}/argv"
    printf '\n' >> "${receipt}/argv"
    sha256sum -- "${VALIDATOR}" "${manifest}" > "${receipt}/sources.sha256"
    unshare -Ur env GIT_DIR=/nonexistent BASH_ENV=/nonexistent \
        "${VALIDATOR}" "${manifest}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}" \
        > "${receipt}/stdout" 2> "${receipt}/stderr" || rc=$?
    printf '%s\n' "${rc}" > "${receipt}/native-status"
    cat "${receipt}/stdout"
    cat "${receipt}/stderr" >&2
    return "${rc}"
}

function run_validator_tests {
    local test_dir="${WORKSPACE}/validator"
    local epics_checkout="${test_dir}/epics"
    local runner_checkout="${test_dir}/runner"
    local runner_bin="${test_dir}/ioc-runner"
    local manifest="${test_dir}/manifest"
    local mutation="${test_dir}/mutation"
    local epics_commit runner_commit fixture_commit

    mkdir -p "${test_dir}"
    init_checkout "${epics_checkout}" "https://github.com/jeonghanlee/EPICS-env-distribution"
    init_checkout "${runner_checkout}" "https://github.com/jeonghanlee/epics-ioc-runner"
    epics_commit="$(git -C "${epics_checkout}" rev-parse HEAD)"
    runner_commit="$(git -C "${runner_checkout}" rev-parse HEAD)"
    fixture_commit="${runner_commit}"
    write_runner "${runner_bin}" "${runner_commit:0:7}"
    write_valid_manifest "${manifest}" "${epics_commit}" "${runner_commit}" "${fixture_commit}"

    expect_success "validator accepts complete real Git identities" \
        run_validator "${manifest}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"
    expect_failure "validator rejects unsafe plain Bash" \
        unshare -Ur /bin/bash "${VALIDATOR}" "${manifest}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    grep -v '^app_con ' "${manifest}" > "${mutation}"
    expect_failure "validator rejects a missing application" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    cp "${manifest}" "${mutation}"
    grep '^app_con ' "${manifest}" >> "${mutation}"
    expect_failure "validator rejects a duplicate application" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    cp "${manifest}" "${mutation}"
    printf "%s\n" "app_unknown schema=1 repo=x commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa state=dirty tag=- recorded_at=2026-07-29T00:00:00Z" \
        >> "${mutation}"
    expect_failure "validator rejects an unknown record" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed 's/app_con schema=1/app_con schema=2/' "${manifest}" > "${mutation}"
    expect_failure "validator rejects malformed schema" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed "s/${epics_commit}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/" "${manifest}" > "${mutation}"
    expect_failure "validator rejects retained commit mismatch" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_ioc_runner /s/state=clean-untagged/state=dirty/' "${manifest}" > "${mutation}"
    expect_failure "validator rejects dirty state mismatch" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    write_runner "${runner_bin}" "deadbee"
    expect_failure "validator rejects installed hash-prefix mismatch" \
        run_validator "${manifest}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    # The optional requested= field: ansible-provision writes it on
    # app_ioc_runner when a selector is set, recording what the caller asked
    # for beside the commit that was resolved. The unset manifest above is the
    # guard for the no-op path and must stay green.
    write_runner "${runner_bin}" "${runner_commit:0:7}"

    sed '/^app_ioc_runner /s/$/ requested=1.2.3/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_success "validator accepts a requested ref on the runner record" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    # A requested ref is caller intent; the tag that happens to point at the
    # resolved commit is not. They may differ, so the field is not tied to tag
    # or state.
    sed '/^app_ioc_runner /s/$/ requested=some-branch/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_success "validator does not tie the requested ref to the tag" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_ioc_runner /s/$/ requested=/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_failure "validator rejects an empty requested ref" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_ioc_runner /s/$/ requested=one two/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_failure "validator rejects a whitespace requested ref" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_epics /s/$/ requested=1.2.3/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_success "validator accepts a requested ref on the EPICS record" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_ioc_runner /s/$/ unexpected=1/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_failure "validator rejects an unknown trailing field" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_ioc_runner /s/$/ requested=1.2.3 extra=x/' "${manifest}" > "${mutation}"
    chmod 0644 "${mutation}"
    expect_failure "validator rejects a second trailing field" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    run_epics_compatibility_tests "${test_dir}" "${epics_checkout}" \
        "${runner_checkout}" "${runner_bin}" "${runner_commit}"
}

function expect_validator_rejection {
    local name="$1"
    local reason="$2"
    local output
    local rc=0
    shift 2

    output="$("$@" 2>&1)" || rc=$?
    if [[ "${rc}" != 0 && "${output}" == *"${reason}"* ]]; then
        record_pass "${name}"
    else
        record_fail "${name}" "status=${rc}; expected ${reason}; actual ${output}"
    fi
}

function run_default_source_validator {
    local root="$1"
    local manifest="$2"
    local source_checkout="$3"
    local runner_checkout="$4"
    local runner_bin="$5"
    local rc=0

    mkdir -p "${root}/etc" "${root}/opt/epics-env-src" \
        "${root}/home/vmadmin/gitsrc" "${root}/usr-local/bin"
    cp -R -- /etc/alternatives "${root}/etc/alternatives"
    cp -- "${manifest}" "${root}/etc/iocrunner-bake.manifest"
    cp -a -- "${source_checkout}" "${root}/opt/epics-env-src/EPICS-env"
    cp -a -- "${runner_checkout}" "${root}/home/vmadmin/gitsrc/epics-ioc-runner"
    cp -- "${runner_bin}" "${root}/usr-local/bin/ioc-runner"
    unshare -Urm /bin/bash -c '
        set -euo pipefail
        mount --make-rprivate /
        mount --bind "$1/etc" /etc
        mount --bind "$1/opt" /opt
        mount --bind "$1/home" /home
        mount --bind "$1/usr-local" /usr/local
        exec "$2"
    ' bash "${root}" "${VALIDATOR}" > "${root}/stdout" 2> "${root}/stderr" || rc=$?
    printf '%s\n' "${rc}" > "${root}/native-status"
    cat "${root}/stdout"
    cat "${root}/stderr" >&2
    return "${rc}"
}

function run_epics_compatibility_tests {
    local test_dir="$1"
    local epics_checkout="$2"
    local runner_checkout="$3"
    local runner_bin="$4"
    local runner_commit="$5"
    local source_checkout="${test_dir}/source"
    local custom_checkout="${test_dir}/custom source"
    local distribution_manifest="${test_dir}/distribution-tagged.manifest"
    local source_manifest="${test_dir}/source.manifest"
    local mutation="${test_dir}/epics-mutation.manifest"
    local source_commit epics_commit

    : > "${mutation}"
    chmod 0644 "${mutation}"
    epics_commit="$(git -C "${epics_checkout}" rev-parse HEAD)"
    git -C "${epics_checkout}" tag 1.5.0
    write_valid_manifest "${distribution_manifest}" "${epics_commit}" \
        "${runner_commit}" "${runner_commit}"
    sed '/^app_epics /s/state=clean-untagged tag=-/state=clean-tagged tag=1.5.0/; /^app_epics /s/$/ requested=release-branch/' \
        "${distribution_manifest}" > "${mutation}"
    expect_success "EPICS requested intent may differ from the actual tag" \
        run_validator "${mutation}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"

    init_checkout "${source_checkout}" "https://github.com/jeonghanlee/EPICS-env"
    source_commit="$(git -C "${source_checkout}" rev-parse HEAD)"
    write_valid_manifest "${source_manifest}" "${source_commit}" "${runner_commit}" "${runner_commit}"
    sed '/^app_epics /s@EPICS-env-distribution@EPICS-env@' "${source_manifest}" > "${mutation}"
    cp -- "${mutation}" "${source_manifest}"
    expect_success "validator accepts a legacy source EPICS record" \
        run_validator "${source_manifest}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_epics /s/$/ requested=1.3.0/' "${source_manifest}" > "${mutation}"
    expect_success "validator accepts source EPICS requested intent" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_epics /s/$/ requested=/' "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects empty EPICS requested intent" "invalid requested ref: app_epics" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"
    sed '/^app_epics /s/$/ requested=one two/' "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects whitespace in EPICS requested intent" "invalid requested ref: app_epics" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"
    sed '/^app_epics /s/$/ unexpected=1/' "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects an unknown EPICS trailing field" "unexpected trailing field: app_epics" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"
    sed '/^app_epics /s/$/ requested=1.3.0 extra=1/' "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects a second EPICS trailing field" "invalid requested ref: app_epics" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"

    sed '/^app_epics /s@repo=[^ ]*@repo=https://example.invalid/EPICS-env@' "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects an unapproved EPICS repository" "unexpected repository identity: app_epics" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"
    expect_validator_rejection "validator rejects a source retained-origin mismatch" "retained repository mismatch: app_epics" \
        run_validator "${source_manifest}" "${epics_checkout}" "${runner_checkout}" "${runner_bin}"
    sed '/^app_epics /s/commit=[^ ]*/commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/' \
        "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects a source retained-commit mismatch" "retained commit mismatch: app_epics" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"

    printf '%s\n' untracked > "${source_checkout}/untracked.txt"
    expect_validator_rejection "validator rejects a source retained-state mismatch" "retained dirty state mismatch: app_epics" \
        run_validator "${source_manifest}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"
    mv -- "${source_checkout}/untracked.txt" "${test_dir}/source-untracked-evidence.txt"
    sed '/^app_con /s/$/ requested=1.3.0/' "${source_manifest}" > "${mutation}"
    expect_validator_rejection "validator rejects requested intent on another application" "application record has extra fields: app_con" \
        run_validator "${mutation}" "${source_checkout}" "${runner_checkout}" "${runner_bin}"

    expect_success "zero-argument validator selects the fixed source checkout" \
        run_default_source_validator "${test_dir}/default-root" "${source_manifest}" \
            "${source_checkout}" "${runner_checkout}" "${runner_bin}"
    cp -a -- "${source_checkout}" "${custom_checkout}"
    expect_success "four-argument validator uses the custom source checkout" \
        run_validator "${source_manifest}" "${custom_checkout}" "${runner_checkout}" "${runner_bin}"
}

function prepare_ansible_context {
    local root="$1"
    local layout="$2"
    local actual="${TOP}/../ansible-provision"

    init_checkout "${root}" "https://github.com/jeonghanlee/ansible-provision"
    mkdir -p "${root}/roles/epics/defaults" "${root}/inventory"
    cp -- "${actual}/ansible.cfg" "${root}/ansible.cfg"
    printf '%s\n' '[rocky8]' '[debian13]' '[iocrunner]' > "${root}/inventory/lab.ini"
    if [[ "${layout}" == prepared ]]; then
        mkdir -p "${root}/playbooks/queries" "${root}/roles/epics_build/defaults"
        cp -- "${actual}/roles/epics/defaults/main.yml" "${root}/roles/epics/defaults/main.yml"
        cp -- "${actual}/roles/epics_build/defaults/main.yml" "${root}/roles/epics_build/defaults/main.yml"
        cp -a -- "${actual}/roles/epics_release" "${root}/roles/epics_release"
        cp -- "${actual}/playbooks/queries/epics_release.yml" "${root}/playbooks/queries/epics_release.yml"
    else
        # Legacy-layout data is an outer filesystem fixture, not a substitute
        # resolver: only the shipped bake reads these literal declarations.
        printf '%s\n' 'epics_env_version: "1.5.0"' 'epics_base_version: "7.0.10"' \
            > "${root}/roles/epics/defaults/main.yml"
    fi
}

function write_fake_host_commands {
    local fakebin="$1"

    cat > "${fakebin}/mktemp" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
arguments=()
for argument in "$@"; do
    case "${argument}" in
        /tmp/*|/dev/shm/*) arguments+=("${CASE_DIR}/tmp/${argument##*/}") ;;
        *) arguments+=("${argument}") ;;
    esac
done
exec "${REAL_MKTEMP}" "${arguments[@]}"
EOF

    cat > "${fakebin}/virsh" <<'EOF'
#!/usr/bin/env bash
set -e
command_name=""
for argument in "$@"; do
    case "${argument}" in
        list|dominfo|domuuid|domiflist|domblklist|domstate|net-dumpxml|net-dhcp-leases|net-update|shutdown|destroy|undefine|uri)
            command_name="${argument}"
            break
            ;;
    esac
done
printf '%s\n' "${command_name}" >> "${CASE_DIR}/lifecycle.log"
case "${command_name}" in
    uri)
        # create_vm.bash asks the connection separately so it can tell an
        # absent domain from an unreachable libvirt. A fake that does not
        # answer this reads as an outage and the provisioner refuses.
        printf "%s\n" "qemu:///system"
        ;;
    list)
        ;;
    dominfo)
        [[ -f "${DOMAIN_STATE_FILE}" ]]
        ;;
    domuuid)
        [[ -f "${DOMAIN_STATE_FILE}" ]]
        printf '%s\n' '11111111-2222-3333-4444-555555555555'
        ;;
    domiflist)
        printf 'Interface Type Source Model MAC\n'
        printf 'vnet0 network lab virtio %s\n' "$(cat "${CASE_DIR}/domain.mac")"
        ;;
    net-dhcp-leases)
        # No lease holds the build address, so the lease guard lets the bake on.
        printf '%s\n' ' Expiry Time   MAC address   Protocol   IP address   Hostname   Client ID or DUID'
        ;;
    net-dumpxml)
        if [[ "${PROMOTION_MODE}" == cleanup-read-fail && -f "${DOMAIN_STATE_FILE}" ]] && \
           [[ "$(cat "${DOMAIN_STATE_FILE}")" == 'shut off' ]]; then
            printf 'error: cleanup network lookup failed\n' >&2
            exit 1
        fi
        scope=live
        [[ "$*" != *--inactive* ]] || scope=config
        host=""
        [[ ! -f "${CASE_DIR}/reservation-${scope}.xml" ]] || \
            host="$(cat "${CASE_DIR}/reservation-${scope}.xml")"
        printf '<network><ip><dhcp>%s</dhcp></ip></network>\n' "${host}"
        ;;
    domblklist)
        printf "%s\n" " Type   Device   Target   Source"
        ;;
    domstate)
        if [[ -f "${DOMAIN_STATE_FILE}" ]]; then
            cat "${DOMAIN_STATE_FILE}"
        else
            exit 1
        fi
        ;;
    net-update)
        xml=""
        for argument in "$@"; do
            [[ "${argument}" != '<'* ]] || xml="${argument}"
        done
        if [[ "$*" == *' add ip-dhcp-host '* ]]; then
            printf '%s\n' "${xml}" > "${CASE_DIR}/reservation-live.xml"
            printf '%s\n' "${xml}" > "${CASE_DIR}/reservation-config.xml"
        elif [[ "$*" == *' delete ip-dhcp-host '* ]]; then
            if [[ "${PROMOTION_MODE}" == cleanup-delete-fail ]]; then
                printf 'error: cleanup reservation deletion failed\n' >&2
                exit 1
            fi
            scope=live
            [[ "$*" != *--config* ]] || scope=config
            [[ "$(cat "${CASE_DIR}/reservation-${scope}.xml")" == "${xml}" ]] || exit 7
            rm -f "${CASE_DIR}/reservation-${scope}.xml"
        fi
        ;;
    destroy)
        printf '%s\n' 'shut off' > "${DOMAIN_STATE_FILE}"
        ;;
    undefine)
        rm -f "${DOMAIN_STATE_FILE}"
        ;;
    shutdown)
        [[ -e "${FAKE_GUEST_ROOT}/.proxy-sealed" ]] || {
            printf "%s\n" "stop attempted before terminal proxy seal" >&2
            exit 5
        }
        printf "%s\n" "shut off" > "${DOMAIN_STATE_FILE}"
        ;;
    *)
        printf "unexpected virsh command: %s\n" "$*" >&2
        exit 2
        ;;
esac
EOF

    cat > "${fakebin}/qemu-img" <<'EOF'
#!/usr/bin/env bash
set -e
case "$1" in
    info)
        printf "%s\n" "file format: qcow2"
        ;;
    create)
        output="${@: -2:1}"
        printf "%s\n" "independent disk" > "${output}"
        ;;
    convert)
        output="${@: -1}"
        printf "convert %s\n" "${output}" >> "${CALL_LOG}"
        if [[ "${PROMOTION_MODE}" == "conversion-fail" && "${output}" == *"iocrunner-${CASE_OS_TYPE}-"* ]]; then
            exit 1
        fi
        printf "%s\n" "converted image" > "${output}"
        ;;
    resize)
        output="$2"
        [[ -f "${output}" && "$3" == "20G" ]] || exit 1
        printf "resize %s %s\n" "${output}" "$3" >> "${CALL_LOG}"
        ;;
    *)
        printf "unexpected qemu-img command: %s\n" "$*" >&2
        exit 2
        ;;
esac
EOF

    cat > "${fakebin}/virt-install" <<'EOF'
#!/usr/bin/env bash
set -e
printf "%s\n" "running" > "${DOMAIN_STATE_FILE}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --name) printf '%s\n' "$2" > "${CASE_DIR}/domain.name"; shift ;;
        --network) printf '%s\n' "${2##*,mac=}" > "${CASE_DIR}/domain.mac"; shift ;;
    esac
    shift
done
EOF

    cat > "${fakebin}/genisoimage" <<'EOF'
#!/usr/bin/env bash
set -e
output=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-output" ]]; then
        output="$2"
        break
    fi
    shift
done
printf "%s\n" "seed" > "${output}"
EOF

    cat > "${fakebin}/uuidgen" <<'EOF'
#!/usr/bin/env bash
printf "%s\n" "11111111-2222-3333-4444-555555555555"
EOF

    cat > "${fakebin}/ssh-keygen" <<'EOF'
#!/usr/bin/env bash
exec "${REAL_SSH_KEYGEN}" "$@"
EOF

    cat > "${fakebin}/ssh-keyscan" <<'EOF'
#!/usr/bin/env bash
printf "%s\n" "host ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixture"
EOF

    cat > "${fakebin}/sleep" <<'EOF'
#!/usr/bin/env bash
set -e
if [[ -n "${SLEEP_LOG:-}" ]]; then
    printf "%s\n" "$1" >> "${SLEEP_LOG}"
fi
exit 0
EOF

    cat > "${fakebin}/ansible-playbook" <<'EOF'
#!/usr/bin/env bash
set -e
if [[ "${@: -1}" == */playbooks/queries/epics_release.yml ]]; then
    printf '%s\n' "$*" >> "${ANSIBLE_QUERY_ARG_LOG}"
    exec "${REAL_ANSIBLE_PLAYBOOK}" "$@"
fi
runtime_inventory=""
expect_inventory_path=false
for argument in "$@"; do
    if [[ "${expect_inventory_path}" == true ]]; then
        expect_inventory_path=false
        if [[ -f "${argument}" ]] && \
           grep -Eq "^lab-${CASE_OS_TYPE}-${CASE_INSTANCE:-build}-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{12} ansible_host=192\\.168\\.123\\.[0-9]+ ansible_user=vmadmin$" \
               "${argument}" && \
           grep -Fxq "[${CASE_OS_TYPE}]" "${argument}" && \
           grep -Fxq '[iocrunner]' "${argument}"; then
            runtime_inventory="${argument}"
        fi
    elif [[ "${argument}" == "-i" ]]; then
        expect_inventory_path=true
    fi
done
[[ -n "${runtime_inventory}" ]] || {
    printf "%s\n" "runtime inventory was not passed to ansible-playbook" >&2
    exit 3
}
printf "%s\n" "${runtime_inventory}" >> "${RUNTIME_INVENTORY_ARG_LOG}"
if [[ ! -s "${RUNTIME_INVENTORY_SNAPSHOT}" ]]; then
    cat "${runtime_inventory}" > "${RUNTIME_INVENTORY_SNAPSHOT}"
fi
# Species arguments are recorded separately from real controller queries.
if [[ -n "${ANSIBLE_ARG_LOG:-}" ]]; then
    printf "%s
" "$*" >> "${ANSIBLE_ARG_LOG}"
fi
for argument in "$@"; do
    if [[ "${argument}" == @* && -f "${argument#@}" ]]; then
        cp -- "${argument#@}" "${CASE_DIR}/species-vars.json"
    fi
done
if [[ "$*" != *"species/iocrunner"* ]] || grep -q '^app_con ' "${REMOTE_MANIFEST}" 2>/dev/null; then
    exit 0
fi
timestamp="2026-07-29T00:00:00Z"
printf "app_con schema=1 repo=https://github.com/jeonghanlee/con commit=%s state=clean-untagged tag=- recorded_at=%s\n" \
    "${FIXTURE_COMMIT}" "${timestamp}" >> "${REMOTE_MANIFEST}"
printf "app_procserv schema=1 repo=https://github.com/jeonghanlee/procServ-env commit=%s state=clean-untagged tag=- recorded_at=%s\n" \
    "${FIXTURE_COMMIT}" "${timestamp}" >> "${REMOTE_MANIFEST}"
if [[ "${PROMOTION_MODE}" != "validator-reject" ]]; then
    printf "app_conserver schema=1 repo=https://github.com/jeonghanlee/conserver-env commit=%s state=clean-untagged tag=- recorded_at=%s\n" \
        "${FIXTURE_COMMIT}" "${timestamp}" >> "${REMOTE_MANIFEST}"
fi
printf "app_epics schema=1 repo=https://github.com/jeonghanlee/EPICS-env-distribution commit=%s state=clean-untagged tag=- recorded_at=%s\n" \
    "${EPICS_COMMIT}" "${timestamp}" >> "${REMOTE_MANIFEST}"
printf "app_ioc_runner schema=1 repo=https://github.com/jeonghanlee/epics-ioc-runner commit=%s state=clean-untagged tag=- recorded_at=%s\n" \
    "${RUNNER_COMMIT}" "${timestamp}" >> "${REMOTE_MANIFEST}"
EOF

    cat > "${fakebin}/ssh" <<'EOF'
#!/usr/bin/env bash
set -e
# Every invocation is recorded whole so a case can assert what each connection
# carried, not merely that the run succeeded. The multiplexing-off options are
# the claim; an exit-code assertion would stay green with them removed.
if [[ -n "${SSH_ARG_LOG:-}" ]]; then
    printf "%s\n" "$*" >> "${SSH_ARG_LOG}"
fi
if [[ -e "${FAKE_GUEST_ROOT:-/nonexistent}/.proxy-sealed" ]]; then
    printf "%s\n" "guest command attempted after terminal proxy seal" >&2
    exit 6
fi
remote_command="${@: -1}"
host="${@: -2:1}"
if "${REAL_SSH_KEYGEN}" -F "${host#*@}" -f "${HOME}/.ssh/known_hosts" \
    >/dev/null 2>&1; then
    printf '%s\n' 'REMOTE HOST IDENTIFICATION HAS CHANGED' >&2
    exit 255
fi
case "${remote_command}" in
    "sudo tee /etc/ethercat-bake.manifest >/dev/null")
        # Stop at the outer SSH boundary after the real EtherCAT readiness
        # and inventory paths; this case does not exercise image publication.
        printf '%s\n' 'EtherCAT readiness boundary reached' >&2
        exit 43
        ;;
    exit)
        if [[ "${PROMOTION_MODE}" == record-* ]]; then
            guest="$(cat "${CASE_DIR}/domain.name")"
            fixed="${CASE_DIR}/images/${guest}.vmrecord.json"
            if [[ -s "${fixed}" ]]; then
                cp -- "${fixed}" "${CASE_DIR}/record-before-readiness.json"
            fi
        fi
        exit 0
        ;;
    *"/var/lib/cloud/instance/boot-finished"*)
        cat "${CLOUD_INIT_DONE_FIXTURE}"
        exit 0
        ;;
    "sudo cat /etc/iocrunner-bake.manifest")
        cat "${REMOTE_MANIFEST}"
        exit 0
        ;;
esac

if [[ "${remote_command}" == sudo\ /bin/bash\ -p\ -s* ]]; then
    input_file="${CASE_DIR}/ssh-input"
    cat > "${input_file}"
    if grep -q 'function proxy_contract_seal' "${input_file}"; then
        [[ "${remote_command}" == "sudo /bin/bash -p -s -- seal" ]] || exit 4
        /bin/bash -p -s -- --test-root "${FAKE_GUEST_ROOT}" seal < "${input_file}"
        while IFS=$'\t' read -r os identity contract_path owner group mode form marker cleanup remnant; do
            [[ "${os}" == "${CASE_OS_FAMILY}" ]] || continue
            guest_path="${FAKE_GUEST_ROOT}${contract_path}"
            case "${form}" in
                dedicated)
                    if [[ -e "${guest_path}" || -L "${guest_path}" ]]; then
                        printf 'omitted proxy identity %s\n' "${identity}" >&2
                        exit 4
                    fi
                    ;;
                shared)
                    if grep -Eqi 'CLOUD-PROVISION PROXY CONTRACT|^[[:space:]]*(proxy|http_proxy|https_proxy|ftp_proxy|no_proxy|HTTP_PROXY|HTTPS_PROXY|FTP_PROXY|NO_PROXY)[[:space:]]*=' \
                        "${guest_path}"; then
                        printf 'omitted proxy identity %s\n' "${identity}" >&2
                        exit 4
                    fi
                    ;;
            esac
        done < "${CONTRACT_FIXTURE}"
        shared_paths=(/etc/environment /etc/gitconfig)
        if [[ "${CASE_OS_FAMILY}" == rocky ]]; then
            shared_paths+=(/etc/dnf/dnf.conf /etc/ssh/sshd_config)
        fi
        for contract_path in "${shared_paths[@]}"; do
            baseline_path="${FAKE_GUEST_ROOT}.before${contract_path}"
            guest_path="${FAKE_GUEST_ROOT}${contract_path}"
            if ! cmp -s -- "${baseline_path}" "${guest_path}" ||
               [[ "$(stat -Lc '%u:%g:%a' "${baseline_path}")" != \
                  "$(stat -Lc '%u:%g:%a' "${guest_path}")" ]]; then
                printf 'shared proxy identity was not restored: %s\n' \
                    "${contract_path}" >&2
                exit 4
            fi
        done
        printf '%s\n' seal >> "${PROXY_SEAL_LOG}"
        : > "${FAKE_GUEST_ROOT}/.proxy-sealed"
        exit 0
    fi
    if grep -q 'Validates a complete IOC runner bake manifest' "${input_file}"; then
        unshare -Ur env GIT_DIR=/nonexistent "${REAL_VALIDATOR}" \
            "${REMOTE_MANIFEST}" "${EPICS_CHECKOUT}" "${RUNNER_CHECKOUT}" "${RUNNER_BIN}"
        exit
    fi
    if grep -q '# iocrunner golden bake manifest' "${input_file}"; then
        read -r -a fields <<< "${remote_command}"
        cat > "${REMOTE_MANIFEST}" <<MANIFEST
# iocrunner golden bake manifest
manifest_schema 1
bake_date ${fields[5]}
os_type ${fields[6]}
cloud-provision ${fields[7]}
ansible-provision ${fields[8]}
epics_env_version ${fields[9]}
epics_base_version ${fields[10]}
base_image schema=1 name=${fields[11]} sha256=${fields[12]}
MANIFEST
        chmod 0644 "${REMOTE_MANIFEST}"
        exit 0
    fi
    if grep -q 'pip3 freeze' "${input_file}"; then
        printf "%s\n" "pip3 fixture-package==1.0" >> "${REMOTE_MANIFEST}"
        exit 0
    fi
    exit 0
fi

printf "unexpected ssh command: %s\n" "${remote_command}" >&2
exit 2
EOF

    chmod +x "${fakebin}"/*
}

# The public bake publishes an image pair before optional build VM cleanup.
# Cleanup cases omit -k and verify removal or preservation on DHCP failure.
# Other cases retain the build VM to isolate publication and sealing behavior.
function run_promotion_case {
    local mode="$1"
    local os_type="$2"
    local instance_case="${3:-}"
    local os_family base_image_name
    local label="${mode}-${os_type}${3:+-$3}"
    local case_dir="${WORKSPACE}/promotion-${label}"
    local fakebin="${case_dir}/bin"
    local image_dir="${case_dir}/images"
    local home_dir="${case_dir}/home"
    local epics_checkout="${case_dir}/epics"
    local runner_checkout="${case_dir}/runner"
    local runner_bin="${case_dir}/ioc-runner"
    local remote_manifest="${case_dir}/remote.manifest"
    local guest_root="${case_dir}/guest-root"
    local output_image=""
    local sidecar=""
    local record=""
    local image_name=""
    local image_id=""
    local image_stem=""
    local image_regex=""
    local epics_commit runner_commit fixture_commit
    local key_type key_body address_suffix
    local rc=0
    local ansible_dir="${case_dir}/ansible"
    local layout=legacy
    local -a images=()

    case "${os_type}" in
        debian13)
            os_family=debian
            base_image_name=debian-13-generic-amd64-daily.qcow2
            ;;
        rocky8)
            os_family=rocky
            base_image_name=Rocky-8-GenericCloud-Base.latest.x86_64.qcow2
            ;;
        *)
            record_fail "${label} resolves the requested OS" \
                "unsupported OS ${os_type}"
            return 0
            ;;
    esac
    image_regex="^iocrunner-${os_type}-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{12}[.]qcow2$"
    if [[ "${mode}" == ethercat-readiness ]]; then
        base_image_name=debian-13-genericcloud-amd64-20260601-2496.qcow2
    fi

    mkdir -p "${fakebin}" "${image_dir}" "${home_dir}/.ssh" "${case_dir}/tmp"
    chmod 0700 "${case_dir}/tmp"
    printf "%s\n" "ssh-ed25519 AAAAC3NzaFixture test" > "${home_dir}/.ssh/id_ed25519.pub"
    read -r key_type key_body _ < "${WORKSPACE}/host-key.pub"
    : > "${home_dir}/.ssh/known_hosts"
    for ((address_suffix=160; address_suffix<=254; address_suffix++)); do
        printf '192.168.123.%s %s %s\n' "${address_suffix}" "${key_type}" \
            "${key_body}" >> "${home_dir}/.ssh/known_hosts"
    done
    printf "%s\n" "base image" > "${image_dir}/${base_image_name}"
    init_checkout "${epics_checkout}" "https://github.com/jeonghanlee/EPICS-env-distribution"
    init_checkout "${runner_checkout}" "https://github.com/jeonghanlee/epics-ioc-runner"
    epics_commit="$(git -C "${epics_checkout}" rev-parse HEAD)"
    runner_commit="$(git -C "${runner_checkout}" rev-parse HEAD)"
    fixture_commit="${runner_commit}"
    write_runner "${runner_bin}" "${runner_commit:0:7}"
    write_fake_host_commands "${fakebin}"
    prepare_proxy_guest_root "${guest_root}" "${os_type}" "${mode}"
    case "${mode}" in
        selection-legacy-default|selection-legacy-override) ;;
        selection-*) layout=prepared ;;
    esac
    if [[ "${mode}" == ethercat-readiness ]]; then
        ansible_dir="${TOP}/../ansible-provision"
    else
        prepare_ansible_context "${ansible_dir}" "${layout}"
    fi
    case "${mode}" in
        selection-canonical)
            printf '%s\n' '[iocrunner:vars]' 'epics_env_version=1.3.0' \
                'path_epics_local=/opt/epics-custom' >> "${ansible_dir}/inventory/lab.ini" ;;
        selection-legacy|selection-legacy-override)
            printf '%s\n' '[iocrunner:vars]' 'epics_env_tag=1.3.0' >> "${ansible_dir}/inventory/lab.ini" ;;
        selection-equal)
            printf '%s\n' '[iocrunner:vars]' 'epics_env_version=1.3.0' \
                'epics_env_tag=1.3.0' >> "${ansible_dir}/inventory/lab.ini" ;;
        selection-conflict)
            printf '%s\n' '[iocrunner:vars]' 'epics_env_version=1.3.0' \
                'epics_env_tag=1.5.0' >> "${ansible_dir}/inventory/lab.ini" ;;
        selection-malformed)
            printf '%s\n' '_epics_env_default_version: ""' \
                'epics_env_version: "{{ epics_env_tag | default(_epics_env_default_version) }}"' \
                > "${ansible_dir}/roles/epics_release/defaults/main.yml" ;;
        selection-missing-query)
            mv -- "${ansible_dir}/playbooks/queries/epics_release.yml" \
                "${ansible_dir}/playbooks/queries/epics_release.unavailable" ;;
    esac

    local -a bake_env=(
        "REAL_SSH_KEYGEN=${REAL_SSH_KEYGEN}"
        "REAL_ANSIBLE_PLAYBOOK=${REAL_ANSIBLE_PLAYBOOK}"
        "REAL_MKTEMP=${REAL_MKTEMP}"
        "ANSIBLE_QUERY_ARG_LOG=${case_dir}/query-args.log"
        "ANSIBLE_ARG_LOG=${case_dir}/ansible-args.log"
        "RUNTIME_INVENTORY_ARG_LOG=${case_dir}/runtime-inventory-args.log"
        "RUNTIME_INVENTORY_SNAPSHOT=${case_dir}/runtime-inventory.ini"
        "SSH_ARG_LOG=${case_dir}/ssh-args.log"
        "SLEEP_LOG=${case_dir}/sleep.log"
        "CASE_DIR=${case_dir}"
        "DOMAIN_STATE_FILE=${case_dir}/domain.state"
        "BASE_IMAGE_PATH=${image_dir}/${base_image_name}"
        "CALL_LOG=${case_dir}/calls.log"
        "PROMOTION_MODE=${mode}"
        "CASE_OS_TYPE=${os_type}"
        "CASE_OS_FAMILY=${os_family}"
        "REMOTE_MANIFEST=${remote_manifest}"
        "FAKE_GUEST_ROOT=${guest_root}"
        "CONTRACT_FIXTURE=${TOP}/tests/fixtures/proxy-artifacts.tsv"
        "CLOUD_INIT_DONE_FIXTURE=${TOP}/tests/fixtures/cloud-init-status/done.txt"
        "PROXY_SEAL_LOG=${case_dir}/proxy-seal.log"
        "FIXTURE_COMMIT=${fixture_commit}"
        "EPICS_COMMIT=${epics_commit}"
        "RUNNER_COMMIT=${runner_commit}"
        "EPICS_CHECKOUT=${epics_checkout}"
        "RUNNER_CHECKOUT=${runner_checkout}"
        "RUNNER_BIN=${runner_bin}"
        "REAL_VALIDATOR=${VALIDATOR}"
        "PATH=${fakebin}:${PATH}"
        "HOME=${home_dir}"
        "TMPDIR=${case_dir}/tmp"
        "USER=$(id -un)"
        "REQUIRED_GROUP=$(id -gn)"
        "VM_WAIT_SHUTDOWN_INTERVAL_SECONDS=7"
    )
    local -a bake_command=(
        "${BAKE}" -o "${os_type}" -d "${image_dir}" \
        -a "${ansible_dir}"
    )
    if [[ "${mode}" == ethercat-readiness ]]; then
        bake_command[0]="${TOP}/bin/bake_ethercat_image.bash"
    fi
    [[ "${mode}" == cleanup-* || "${mode}" == record-missing-keep ]] || bake_command+=(-k)
    if [[ "${mode}" == record-* ]]; then
        bake_env+=("VM_RECORD_NOW=2026-12-07T00:00:00Z")
        bake_command+=(
            --requester-runtime codex --requester-launcher work
            --requester-display-name 'Requester "fixture" 100%'
            --purpose 'Verify retained bake record forwarding'
            --request-ref M3-forwarding-fixture
            --valid-until 2026-12-08T00:00:00Z
            --evidence false --retention removable_after_finished
            --provider-runtime codex --provider-session-id provider-fixture
            --provider-display-name 'Provider fixture'
        )
        [[ "${mode}" == record-missing-requester ]] || \
            bake_command+=(--requester-session-id requester-fixture)
        [[ "${mode}" == record-missing-authority ]] || \
            bake_command+=(--authority owner)
    fi
    if [[ -n "${CASE_RUNNER_REF:-}" ]]; then
        bake_command+=(-r "${CASE_RUNNER_REF}")
    fi
    if [[ -n "${instance_case}" ]]; then
        bake_env+=("IMAGE_WORKFLOW_RUN_ID=${INSTANCE_TEST_RUN_ID}"
            "CASE_INSTANCE=${INSTANCE_TEST_LABEL}")
        case "${instance_case}" in
            L1|L2|L3) bake_command+=(-n "${INSTANCE_TEST_LABEL}") ;;
            L4) bake_command+=(-n "") ;;
            L5) bake_command+=(-n "two labels") ;;
            L6) bake_command+=(-n "nested/label") ;;
            L7) bake_command+=(-n -k) ;;
            L8) bake_command+=(-n) ;;
            L9) bake_command+=(-n dhcp) ;;
        esac
    fi
    printf '%q ' env "${bake_env[@]}" "${bake_command[@]}" > "${case_dir}/argv.txt"
    printf '\n' >> "${case_dir}/argv.txt"
    sha256sum "${BAKE}" "${TOP}/bin/create_vm.bash" "${TOP}/bin/vm_record.bash" \
        "${TOP}/bin/generate_ansible_inventory.bash" "${VALIDATOR}" \
        "${TOP}/bin/image_workflow.bash" > "${case_dir}/source.sha256"
    env "${bake_env[@]}" "${bake_command[@]}" \
        > "${case_dir}/stdout.txt" 2> "${case_dir}/stderr.txt" || rc=$?
    printf '%s\n' "${rc}" > "${case_dir}/native-status"
    cat "${case_dir}/stdout.txt" "${case_dir}/stderr.txt" > "${case_dir}/output.txt"

    if [[ -n "${instance_case}" ]]; then
        assert_instance_case "${instance_case}" "${case_dir}" "${rc}"
        return 0
    fi

    if [[ "${mode}" == record-* ]]; then
        assert_record_case "${mode}" "${case_dir}" "${rc}"
        return 0
    fi

    if [[ "${mode}" == selection-* ]]; then
        assert_selection_case "${mode}" "${case_dir}" "${rc}"
        return 0
    fi

    if [[ "${mode}" == ethercat-readiness ]]; then
        expect_equal "EtherCAT reaches the post-readiness SSH boundary" 43 "${rc}"
        if grep -q '^READY$' "${case_dir}/output.txt" && \
           grep -q 'runtime inventory for .* \[OK\]' "${case_dir}/output.txt" && \
           grep -q 'EtherCAT readiness boundary reached' "${case_dir}/output.txt"; then
            record_pass 'EtherCAT clears the stale key before readiness and inventory'
        else
            record_fail 'EtherCAT clears the stale key before readiness and inventory' \
                'the real entry point stopped before the expected boundary'
        fi
        assert_ssh_multiplexing_off "${label}" "${case_dir}/ssh-args.log"
        return 0
    fi

    assert_runtime_inventory "${label}" \
        "${case_dir}/runtime-inventory-args.log" \
        "${case_dir}/runtime-inventory.ini" "${os_type}"
    assert_ssh_multiplexing_off "${label}" "${case_dir}/ssh-args.log"

    if [[ "${mode}" == cleanup-* ]]; then
        local vm_name disk seed cleanup_command want_rc=1
        vm_name="$(cat "${case_dir}/domain.name")"
        disk="${image_dir}/${vm_name}.qcow2"
        seed="${image_dir}/${vm_name}-seed.iso"
        cleanup_command="IMAGE_WORKFLOW_RUN_ID=${vm_name#lab-${os_type}-build-} ${TOP}/bin/create_vm.bash"
        cleanup_command+=" -o ${os_type} -n build -d ${image_dir} -p lab -c"
        [[ "${mode}" != cleanup-success ]] || want_rc=0
        expect_equal "${label} bake exit" "${want_rc}" "${rc}"
        shopt -s nullglob
        images=("${image_dir}"/iocrunner-"${os_type}"-*.qcow2)
        shopt -u nullglob
        if (( ${#images[@]} == 1 )) && \
           [[ -f "${images[0]}.manifest" && -f "${images[0]}.creation-record" ]]; then
            record_pass "${label} preserves the published image pair"
        else
            record_fail "${label} preserves the published image pair" 'publication did not complete'
        fi
        if [[ "${mode}" == cleanup-success ]]; then
            if [[ ! -e "${case_dir}/domain.state" && ! -e "${disk}" && \
                  ! -e "${disk}.creation-record" && ! -e "${seed}" && \
                  ! -e "${case_dir}/reservation-live.xml" && \
                  ! -e "${case_dir}/reservation-config.xml" ]]; then
                record_pass "${label} removes build resources and both reservations"
            else
                record_fail "${label} removes build resources and both reservations" 'resources remain'
            fi
            if grep -q '^Bake complete:' "${case_dir}/output.txt" && \
               ! grep -q 'was left for inspection' "${case_dir}/output.txt"; then
                record_pass "${label} reports success without failure guidance"
            else
                record_fail "${label} reports success without failure guidance" 'incorrect completion output'
            fi
        else
            if [[ -f "${case_dir}/domain.state" && -f "${disk}" && \
                  -f "${disk}.creation-record" && -f "${seed}" && \
                  -f "${case_dir}/reservation-live.xml" && \
                  -f "${case_dir}/reservation-config.xml" ]] && \
               ! grep -Eq '^(destroy|undefine)$' "${case_dir}/lifecycle.log"; then
                record_pass "${label} preserves build resources and both reservations"
            else
                record_fail "${label} preserves build resources and both reservations" 'resources were removed'
            fi
            if grep -q 'DHCP cleanup failed' "${case_dir}/output.txt" && \
               grep -Fq "Build VM ${vm_name} was left for inspection" "${case_dir}/output.txt" && \
               grep -Fq "${cleanup_command}" "${case_dir}/output.txt" && \
               ! grep -q '^Bake complete:' "${case_dir}/output.txt"; then
                record_pass "${label} reports failure with the exact cleanup identity"
            else
                record_fail "${label} reports failure with the exact cleanup identity" 'incorrect failure output'
            fi
        fi
        return 0
    fi

    if [[ "${mode}" == seal-case ]]; then
        shopt -s nullglob
        images=("${image_dir}"/iocrunner-"${os_type}"-*.qcow2)
        shopt -u nullglob
        if [[ "${rc}" == 0 ]]; then
            record_pass "${label} public bake completes"
            if [[ "$(wc -l < "${case_dir}/proxy-seal.log" 2>/dev/null || true)" == 1 ]]; then
                record_pass "${label} executes one terminal proxy seal"
            else
                record_fail "${label} executes one terminal proxy seal" \
                    "the seal completion count was not one"
            fi
            if (( ${#images[@]} == 1 )) &&
               [[ -f "${images[0]}.manifest" && -f "${images[0]}.creation-record" ]]; then
                record_pass "${label} publishes one complete image pair"
            else
                record_fail "${label} publishes one complete image pair" \
                    "the final image, manifest, or creation record is missing"
            fi
        else
            local omission_error
            omission_error="$(grep -m1 'omitted proxy identity ' \
                "${case_dir}/output.txt" || true)"
            record_fail "${label} public bake completes" \
                "${omission_error:-bake exited ${rc} before seal completion}"
            if [[ ! -s "${case_dir}/proxy-seal.log" ]]; then
                record_pass "${label} omits seal completion"
            else
                record_fail "${label} omits seal completion" \
                    "a seal completion record was written"
            fi
            if (( ${#images[@]} == 0 )) &&
               { [[ ! -e "${case_dir}/calls.log" ]] ||
                 ! grep -q "convert .*iocrunner-${os_type}-" \
                    "${case_dir}/calls.log"; }; then
                record_pass "${label} blocks publication before conversion"
            else
                record_fail "${label} blocks publication before conversion" \
                    "a final conversion or published image was observed"
            fi
        fi
        return 0
    fi

    if [[ "${mode}" == placement-tamper ]]; then
        if [[ "${rc}" != 0 ]] &&
           grep -Fq 'identity sshd contract block is not in global scope' \
            "${case_dir}/output.txt"; then
            record_pass "${mode} rejects a shared block outside global sshd scope"
        else
            record_fail "${mode} rejects a shared block outside global sshd scope" \
                "the public bake did not report the placement defect"
        fi
        if [[ ! -s "${case_dir}/proxy-seal.log" ]]; then
            record_pass "${mode} omits seal completion"
        else
            record_fail "${mode} omits seal completion" \
                "a seal completion record was written"
        fi
        shopt -s nullglob
        images=("${image_dir}"/iocrunner-"${os_type}"-*.qcow2)
        shopt -u nullglob
        if (( ${#images[@]} == 0 )) &&
           { [[ ! -e "${case_dir}/calls.log" ]] ||
             ! grep -q "convert .*iocrunner-${os_type}-" \
                "${case_dir}/calls.log"; }; then
            record_pass "${mode} blocks publication before conversion"
        else
            record_fail "${mode} blocks publication before conversion" \
                "a final conversion or published image was observed"
        fi
        return 0
    fi

    if [[ "${mode}" == "seed-argument-omission" ]]; then
        if [[ "${rc}" != "0" ]]; then
            record_pass "${mode} fails the public bake during terminal seal"
        else
            record_fail "${mode} fails the public bake during terminal seal" \
                "bake unexpectedly succeeded"
        fi
        if [[ -f "${guest_root}/var/lib/cloud/seed/nocloud/user-data" ]]; then
            record_pass "${mode} retains seed data when the argument is missing"
        else
            record_fail "${mode} retains seed data when the argument is missing" \
                "the argument-sensitive fake removed seed data"
        fi
        shopt -s nullglob
        images=("${image_dir}"/iocrunner-"${os_type}"-*.qcow2)
        shopt -u nullglob
        if (( ${#images[@]} == 0 )) &&
           { [[ ! -e "${case_dir}/calls.log" ]] ||
             ! grep -q "convert .*iocrunner-${os_type}-" "${case_dir}/calls.log"; }; then
            record_pass "${mode} blocks publication before conversion"
        else
            record_fail "${mode} blocks publication before conversion" \
                "a final image or conversion call was observed"
        fi
        return 0
    fi

    if [[ "${mode}" == "publish-clean" || "${mode}" == "publish-repeat" || \
        "${mode}" == "publish-pinned" ]]; then
        if [[ "${rc}" == "0" ]]; then
            record_pass "${mode} public bake completes"
        else
            record_fail "${mode} public bake completes" "bake exited ${rc}"
        fi

        if [[ "$(wc -l < "${case_dir}/proxy-seal.log" 2>/dev/null || true)" == "1" ]]; then
            record_pass "${mode} executes the exact terminal proxy seal"
        else
            record_fail "${mode} executes the exact terminal proxy seal" \
                "the streamed contract did not complete exactly once"
        fi

        shopt -s nullglob
        images=("${image_dir}"/iocrunner-"${os_type}"-*.qcow2)
        shopt -u nullglob
        if (( ${#images[@]} == 1 )); then
            output_image="${images[0]}"
            sidecar="${output_image}.manifest"
            record="${output_image}.creation-record"
            image_name="$(grep '^image_name=' "${record}" | cut -d= -f2- || true)"
            image_id="$(grep '^image_id=' "${record}" | cut -d= -f2- || true)"
            image_stem="${output_image##*/}"
            image_stem="${image_stem#iocrunner-${os_type}-}"
            image_stem="${image_stem%.qcow2}"
            if [[ "${output_image##*/}" =~ ${image_regex} \
                && "${image_name}" == "${output_image##*/}" \
                && "${image_id}" == "${image_stem}" ]]; then
                record_pass "${mode} names and records the published image"
            else
                record_fail "${mode} names and records the published image" \
                    "unexpected name or creation record"
            fi
        else
            record_fail "${mode} names and records the published image" \
                "found ${#images[@]} generated images"
        fi

        if (( ${#images[@]} == 1 )) && [[ -f "${sidecar}" && -f "${record}" ]]; then
            record_pass "${mode} publishes the complete image pair"
        else
            record_fail "${mode} publishes the complete image pair" "sidecar or record missing"
        fi

        if ! find "${image_dir}" -maxdepth 1 -type f \
            \( -name '*.tmp' -o -name '*.manifest.tmp' \) -print -quit | grep -q .; then
            record_pass "${mode} removes only current temporary outputs"
        else
            record_fail "${mode} removes only current temporary outputs" "temporary output remained"
        fi

        if grep -Eq \
            "VM 'lab-${os_type}-build-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{12}' is running\. Shutting down \(ACPI\)\.\.\." \
            "${case_dir}/output.txt" && \
           grep -Eq \
            "VM 'lab-${os_type}-build-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{12}' shut off \[OK\]" \
            "${case_dir}/output.txt"; then
            record_pass "${mode} uses the shared public stop path"
        else
            record_fail "${mode} uses the shared public stop path" \
                "public ACPI start or completion output is missing"
        fi

        if [[ "$(cat "${case_dir}/sleep.log")" == "7" ]]; then
            record_pass "${mode} passes the wait override to the shared stop path"
        else
            record_fail "${mode} passes the wait override to the shared stop path" \
                "the shared stop did not use the 7-second override"
        fi

        # These cases run with -k, which keeps the build VM on purpose. The
        # failure guidance must not fire here, or every successful debugging
        # bake would read as a failed one.
        if ! grep -q 'was left for inspection' "${case_dir}/output.txt"; then
            record_pass "${mode} prints no failure guidance on success"
        else
            record_fail "${mode} prints no failure guidance on success" \
                "cleanup guidance printed after a successful bake"
        fi

        # Where the version selector went: asserting only that the
        # bake succeeded would pass whether or not the selector reached the
        # species assembly run.
        local arg_log="${case_dir}/ansible-args.log"
        local site_lines other_with_ref
        site_lines="$(grep -c 'species/iocrunner' "${arg_log}" 2>/dev/null || true)"
        other_with_ref="$(grep 'ioc_runner_version' "${arg_log}" 2>/dev/null \
            | grep -c -v 'species/iocrunner' || true)"
        if [[ -z "${CASE_RUNNER_REF:-}" ]]; then
            if ! grep -q 'ioc_runner_version' "${arg_log}" 2>/dev/null; then
                record_pass "${mode} unset runner selector adds no runner pin"
            else
                record_fail "${mode} unset runner selector adds no runner pin" \
                    "$(grep 'ioc_runner_version' "${arg_log}" | head -1)"
            fi
        else
            if grep 'species/iocrunner' "${arg_log}" 2>/dev/null \
                | grep -q -- "-e ioc_runner_version=${CASE_RUNNER_REF}"; then
                record_pass "${mode} selector reaches the assembly"
            else
                record_fail "${mode} selector reaches the assembly" "not in the recorded arguments"
            fi
            expect_equal "${mode} selector reaches no other play" "0" "${other_with_ref}"
        fi
        expect_equal "${mode} assembly ran once" "1" "${site_lines}"

        # The published image must be a real file. A symlink would satisfy the
        # existence check and make the image pair point outside the output.
        if [[ -f "${output_image}" && ! -L "${output_image}" ]]; then
            record_pass "${mode} published image is a real file"
        else
            record_fail "${mode} published image is a real file" "not a regular file"
        fi
        return 0
    fi

    if [[ "${rc}" != "0" ]]; then
        record_pass "${mode} public bake fails safely"
    else
        record_fail "${mode} public bake fails safely" "bake unexpectedly succeeded"
    fi

    if [[ "${mode}" == "validator-reject" ]]; then
        if [[ ! -e "${case_dir}/calls.log" ]] || \
           ! grep -q "iocrunner-${os_type}-" "${case_dir}/calls.log"; then
            record_pass "validator rejection prevents conversion"
        else
            record_fail "validator rejection prevents conversion" "final image conversion was called"
        fi
    else
        if grep -q "iocrunner-${os_type}-" "${case_dir}/calls.log"; then
            record_pass "conversion failure reaches the real conversion boundary"
        else
            record_fail "conversion failure reaches the real conversion boundary" "conversion was not called"
        fi
    fi

    if ! find "${image_dir}" -maxdepth 1 -type f \( -name '*.tmp' -o -name '*.manifest.tmp' \) \
        -print -quit | grep -q .; then
        record_pass "${mode} removes only current temporary outputs"
    else
        record_fail "${mode} removes only current temporary outputs" "temporary output remained"
    fi

    # The runbook tells a reader who hits this to run the printed cleanup
    # command, so the failing bake has to print one and has to name the VM it
    # actually left. Asserting only that some text appeared would pass on a
    # message naming the wrong domain.
    if grep -q 'was left for inspection' "${case_dir}/output.txt"; then
        record_pass "${mode} names the build VM left behind"
    else
        record_fail "${mode} names the build VM left behind" "no cleanup guidance printed"
    fi
    if grep -q "IMAGE_WORKFLOW_RUN_ID=.*create_vm.bash -o ${os_type} -n build .* -p lab -c" \
        "${case_dir}/output.txt"; then
        record_pass "${mode} prints a runnable clean-restart command"
    else
        record_fail "${mode} prints a runnable clean-restart command" \
            "cleanup command absent or malformed"
    fi
}

function assert_instance_case {
    local name="$1"
    local case_dir="$2"
    local rc="$3"
    local guest="lab-rocky8-${INSTANCE_TEST_LABEL}-${INSTANCE_TEST_RUN_ID}"
    local image="${case_dir}/images/iocrunner-rocky8-${INSTANCE_TEST_RUN_ID}.qcow2"
    local disk="${case_dir}/images/${guest}.qcow2"
    local fixed="${case_dir}/images/${guest}.vmrecord.json"
    local events="${case_dir}/images/${guest}.events.jsonl"
    local reason='invalid instance label'
    local guidance="IMAGE_WORKFLOW_RUN_ID=${INSTANCE_TEST_RUN_ID} ${TOP}/bin/create_vm.bash"

    case "${name}" in
        L1)
            expect_equal 'L1 selected-label native completion' 0 "${rc}"
            if [[ -s "${case_dir}/domain.name" && "$(cat "${case_dir}/domain.name")" == "${guest}" &&
                  -s "${disk}" && -s "${case_dir}/images/${guest}-seed.iso" && -s "${fixed}" ]] &&
               jq -e --arg guest "${guest}" '.guest == {name:$guest,uuid:"11111111-2222-3333-4444-555555555555"}' \
                   "${fixed}" >/dev/null &&
               cmp -s -- "${fixed}" "${case_dir}/record-before-readiness.json"; then
                record_pass 'L1 exact guest disk seed and fixed-record identity'
            else
                record_fail 'L1 exact guest disk seed and fixed-record identity' "expected ${guest}; see ${case_dir}"
            fi
            if [[ -s "${case_dir}/runtime-inventory.ini" ]] &&
               grep -Eq "^${guest} ansible_host=192[.]168[.]123[.][0-9]+ ansible_user=vmadmin$" \
                   "${case_dir}/runtime-inventory.ini" &&
               grep -Fxq '[rocky8]' "${case_dir}/runtime-inventory.ini" &&
               grep -Fxq '[iocrunner]' "${case_dir}/runtime-inventory.ini" &&
               [[ "$(grep -Fxc "${guest}" "${case_dir}/runtime-inventory.ini")" == 1 ]]; then
                record_pass 'L1 exact runtime host and groups'
            else
                record_fail 'L1 exact runtime host and groups' "expected ${guest} in rocky8 and iocrunner; see ${case_dir}"
            fi
            if [[ -s "${image}" && -s "${image}.manifest" && -s "${image}.creation-record" ]] &&
               grep -Fxq "image_name=${image##*/}" "${image}.creation-record" &&
               grep -Fxq "image_id=${INSTANCE_TEST_RUN_ID}" "${image}.creation-record" &&
               grep -Fxq "source_image=${guest}.qcow2" "${image}.creation-record"; then
                record_pass 'L1 unchanged publication name and selected source identity'
            else
                record_fail 'L1 unchanged publication name and selected source identity' "expected ${image} from ${guest}; see ${case_dir}"
            fi
            if [[ -s "${events}" && -s "${case_dir}/reservation-live.xml" &&
                  -s "${case_dir}/reservation-config.xml" && -s "${case_dir}/domain.state" &&
                  "$(cat "${case_dir}/domain.state")" == 'shut off' && -s "${disk}" &&
                  -s "${case_dir}/images/${guest}-seed.iso" ]] &&
               jq -se 'length == 2 and .[0].event == "created" and .[1].event == "shutdown" and
                   .[1].authority == "owner" and all(.[]; .ref == "M3-forwarding-fixture")' \
                   "${events}" >/dev/null; then
                record_pass 'L1 retained selected build and valid shutdown event'
            else
                record_fail 'L1 retained selected build and valid shutdown event' "missing retained resource or selected stop event; see ${case_dir}"
            fi
            ;;
        L2)
            expect_equal 'L2 selected-label cleanup native completion' 0 "${rc}"
            if [[ -s "${case_dir}/domain.name" && "$(cat "${case_dir}/domain.name")" == "${guest}" &&
                  ! -e "${case_dir}/domain.state" && ! -e "${disk}" &&
                  ! -e "${disk}.creation-record" && ! -e "${case_dir}/images/${guest}-seed.iso" &&
                  ! -e "${case_dir}/reservation-live.xml" && ! -e "${case_dir}/reservation-config.xml" &&
                  -s "${image}" && -s "${image}.manifest" && -s "${image}.creation-record" ]]; then
                record_pass 'L2 exact selected resources removed after publication'
            else
                record_fail 'L2 exact selected resources removed after publication' "selected resources remain or publication missing; see ${case_dir}"
            fi
            ;;
        L3)
            if [[ "${rc}" != 0 ]] && grep -Fq 'app_conserver' "${case_dir}/output.txt" &&
               [[ -s "${case_dir}/runtime-inventory.ini" && -s "${case_dir}/remote.manifest" &&
                  ! -e "${image}" ]]; then
                record_pass 'L3 native validator rejection before publication'
            else
                record_fail 'L3 native validator rejection before publication' "expected real validator failure; native=${rc}; see ${case_dir}/output.txt"
            fi
            guidance+=" -o rocky8 -n ${INSTANCE_TEST_LABEL} -d ${case_dir}/images -p lab -c"
            if grep -Fq "Build VM ${guest} was left for inspection" "${case_dir}/output.txt" &&
               grep -Fq "${guidance}" "${case_dir}/output.txt"; then
                record_pass 'L3 exact selected-label failure guidance'
            else
                record_fail 'L3 exact selected-label failure guidance' "expected ${guidance}; see ${case_dir}/output.txt"
            fi
            ;;
        L4|L5|L6|L7|L8|L9)
            case "${name}" in
                L8) reason='-n requires an argument' ;;
                L9) reason='instance label dhcp is not supported' ;;
            esac
            if [[ "${rc}" != 0 ]] && grep -Fq -- "${reason}" "${case_dir}/output.txt"; then
                record_pass "${name} exact input diagnostic"
            else
                record_fail "${name} exact input diagnostic" "expected ${reason}; native=${rc}; see ${case_dir}/output.txt"
            fi
            if [[ ! -s "${case_dir}/lifecycle.log" && ! -s "${case_dir}/calls.log" &&
                  ! -e "${case_dir}/domain.state" && ! -e "${case_dir}/domain.name" ]] &&
               ! grep -Eq '^Bake:|^Bake evidence retained:' "${case_dir}/output.txt"; then
                record_pass "${name} no external or provisioning side effects"
            else
                record_fail "${name} no external or provisioning side effects" "external boundary or workspace reached; see ${case_dir}"
            fi
            ;;
    esac
}

function run_instance_tests {
    local name

    run_promotion_case record-complete rocky8 L1
    run_promotion_case cleanup-success rocky8 L2
    run_promotion_case validator-reject rocky8 L3
    for name in L4 L5 L6 L7 L8 L9; do
        run_promotion_case record-complete rocky8 "${name}"
    done
}

function print_summary {
    printf "Summary: %s passed / %s total\n" "${TEST_PASSED}" "${TEST_TOTAL}"
    if [[ "${TEST_FAILED}" -gt "0" ]]; then
        printf "Failures:\n" >&2
        printf "  %s\n" "${FAILED_DETAILS[@]}" >&2
        return 1
    fi
}

function run_ref_guard_case {
    local name="$1"
    local want_text="$2"
    shift 2
    local output rc=0

    output="$(env REQUIRED_GROUP="$(id -gn)" "${BAKE}" "$@" 2>&1)" || rc=$?
    if [[ "${rc}" != "0" && "${output}" == *"${want_text}"* ]]; then
        record_pass "${name}"
    else
        record_fail "${name}" "rc=${rc}, output: ${output%%$'\n'*}"
    fi

    # These refusals happen before Step 1, so no build VM exists. Naming one
    # here would send the reader to clean up a domain that was never created,
    # which is the failure mode the domain query in the trap exists to avoid.
    if [[ "${output}" != *"was left for inspection"* ]]; then
        record_pass "${name} leaves no build VM to clean up"
    else
        record_fail "${name} leaves no build VM to clean up" \
            "named a build VM that was never created"
    fi
}

function run_ref_guard_tests {
    run_ref_guard_case "bake rejects an empty ref" "requires a non-empty ref" \
        -o rocky8 -r "" -d /nonexistent
    run_ref_guard_case "bake rejects a dash-led ref" "starts with -" \
        -o rocky8 -r -k -d /nonexistent
    run_ref_guard_case "bake rejects a ref with a space" "invalid ioc-runner ref" \
        -o rocky8 -r "one two" -d /nonexistent
}

function assert_selection_case {
    local mode="$1"
    local case_dir="$2"
    local rc="$3"
    local version=1.5.0
    local checkout=/opt/epics
    local reason=""
    local query_count=0
    local want_query=1
    local species_count=0
    local evidence=""
    local -a images=()

    case "${mode}" in
        selection-legacy-default) want_query=0 ;;
        selection-new-default) ;;
        selection-canonical) version=1.3.0; checkout=/opt/epics-custom ;;
        selection-legacy|selection-equal) version=1.3.0 ;;
        selection-conflict) reason='must agree when both are supplied' ;;
        selection-malformed) reason='invalid common EPICS default definition'; want_query=0 ;;
        selection-missing-query) reason='prepared EPICS layout requires its common defaults and query'; want_query=0 ;;
        selection-legacy-override) reason='legacy EPICS overrides require resolver/query preparation'; want_query=0 ;;
        *) record_fail "${mode} has a declared contract" "unknown selection case"; return 0 ;;
    esac
    if [[ -s "${case_dir}/query-args.log" ]]; then
        query_count="$(wc -l < "${case_dir}/query-args.log")"
    fi
    if [[ -s "${case_dir}/ansible-args.log" ]]; then
        species_count="$(grep -c 'species/iocrunner' "${case_dir}/ansible-args.log" || true)"
    fi
    expect_equal "${mode} real query invocation count" "${want_query}" "${query_count}"

    if [[ -n "${reason}" ]]; then
        if [[ "${rc}" != 0 ]] && grep -Fq -- "${reason}" "${case_dir}/output.txt"; then
            record_pass "${mode} refuses for its declared reason"
        else
            record_fail "${mode} refuses for its declared reason" \
                "status=${rc}; expected ${reason}; see ${case_dir}/output.txt"
        fi
        expect_equal "${mode} does not run the species" 0 "${species_count}"
        shopt -s nullglob
        images=("${case_dir}/images"/iocrunner-*.qcow2)
        shopt -u nullglob
        expect_equal "${mode} publishes no image" 0 "${#images[@]}"
        if [[ "${mode}" == selection-malformed || "${mode}" == selection-missing-query ]]; then
            if [[ ! -e "${case_dir}/domain.state" ]]; then
                record_pass "${mode} refuses before VM creation"
            else
                record_fail "${mode} refuses before VM creation" "fixture VM state exists"
            fi
        fi
        return 0
    fi

    expect_equal "${mode} public bake native status" 0 "${rc}"
    expect_equal "${mode} runs the species once" 1 "${species_count}"
    if [[ -s "${case_dir}/species-vars.json" ]] && \
       jq -e --arg version "${version}" --arg checkout "${checkout}" \
           '.epics_env_version == $version and .epics_env_tag == $version and
            .path_epics_local == $checkout and
            .repo_epics == "https://github.com/jeonghanlee/EPICS-env-distribution"' \
           "${case_dir}/species-vars.json" >/dev/null; then
        record_pass "${mode} freezes the effective species inputs"
    else
        record_fail "${mode} freezes the effective species inputs" "missing or incorrect species variables"
    fi
    if [[ -s "${case_dir}/remote.manifest" ]] && \
       grep -Fxq "epics_env_version ${version}" "${case_dir}/remote.manifest"; then
        record_pass "${mode} stamps the effective header selector"
    else
        record_fail "${mode} stamps the effective header selector" "header does not contain ${version}"
    fi
    if [[ "${want_query}" == 1 ]]; then
        evidence="$(awk -F': ' '/^Bake evidence retained:/ {print $2}' "${case_dir}/output.txt")"
        if [[ -n "${evidence}" && -s "${evidence}/epics-release.json" ]] && \
           [[ "$(stat -c %a -- "${evidence}/epics-release.json")" == 600 ]] && \
           jq -e --arg version "${version}" --arg checkout "${checkout}" \
               'keys == ["acquisition", "checkout_path", "epics_env_version", "repository", "schema"] and
                .schema == 1 and .acquisition == "distribution" and
                .epics_env_version == $version and .checkout_path == $checkout and
                .repository == "https://github.com/jeonghanlee/EPICS-env-distribution"' \
               "${evidence}/epics-release.json" >/dev/null; then
            record_pass "${mode} retains the real five-key private query result"
        else
            record_fail "${mode} retains the real five-key private query result" "missing or incorrect native query evidence"
        fi
        if grep -q ioc_runner_version "${case_dir}/query-args.log"; then
            record_fail "${mode} keeps the runner pin out of the query" "runner pin reached the query"
        else
            record_pass "${mode} keeps the runner pin out of the query"
        fi
    fi
    if [[ "${checkout}" != /opt/epics ]]; then
        if grep -Fq -- "/etc/iocrunner-bake.manifest ${checkout} " "${case_dir}/ssh-args.log"; then
            record_pass "${mode} passes the effective custom checkout to validation"
        else
            record_fail "${mode} passes the effective custom checkout to validation" "custom checkout missing from SSH arguments"
        fi
    fi
}

function run_selection_tests {
    run_promotion_case selection-legacy-default rocky8
    run_promotion_case selection-new-default rocky8
    CASE_RUNNER_REF=1.2.3 run_promotion_case selection-canonical rocky8
    run_promotion_case selection-legacy rocky8
    run_promotion_case selection-equal rocky8
    run_promotion_case selection-conflict rocky8
    run_promotion_case selection-malformed rocky8
    run_promotion_case selection-missing-query rocky8
    run_promotion_case selection-legacy-override rocky8
}

function assert_record_case {
    local mode="$1"
    local case_dir="$2"
    local rc="$3"
    local reason=""
    local guest=""
    local fixed=""
    local events=""
    local checker_rc=0
    local -a images=()

    if [[ "${mode}" != record-complete ]]; then
        case "${mode}" in
            record-missing-requester) reason='--requester-session-id is required' ;;
            record-missing-authority) reason='--authority must be one of:' ;;
            record-missing-keep) reason='guest record options require -k' ;;
        esac
        if [[ "${rc}" != 0 ]] && grep -Fq -- "${reason}" "${case_dir}/output.txt"; then
            record_pass "${mode} refuses for the declared field"
        else
            record_fail "${mode} refuses for the declared field" \
                "status=${rc}; expected diagnostic: ${reason}; see ${case_dir}/output.txt"
        fi
        if [[ ! -e "${case_dir}/domain.state" && ! -e "${case_dir}/domain.name" ]] && \
           ! grep -Eq '^(shutdown|destroy|undefine)$' "${case_dir}/lifecycle.log" 2>/dev/null; then
            record_pass "${mode} refuses before VM creation"
        else
            record_fail "${mode} refuses before VM creation" 'domain or lifecycle action exists'
        fi
        return 0
    fi

    expect_equal "${mode} public bake native status" 0 "${rc}"
    if [[ ! -s "${case_dir}/domain.name" ]]; then
        record_fail "${mode} real provisioner writes the fixed record" \
            "no domain identity; see ${case_dir}/output.txt"
        return 0
    fi
    guest="$(cat "${case_dir}/domain.name")"
    fixed="${case_dir}/images/${guest}.vmrecord.json"
    events="${case_dir}/images/${guest}.events.jsonl"
    if [[ -s "${fixed}" ]] && jq -e --arg guest "${guest}" '
        .guest == {name: $guest, uuid: "11111111-2222-3333-4444-555555555555"} and
        .requester == {runtime: "codex", launcher: "work", session_id: "requester-fixture",
                      display_name: "Requester \"fixture\" 100%"} and
        .request_ref == "M3-forwarding-fixture" and
        .purpose == "Verify retained bake record forwarding" and
        .valid_until == "2026-12-08T00:00:00Z" and
        .evidence == false and .retention == "removable_after_finished" and
        .identity_source == "runtime-provenance" and
        .created == {utc: "2026-12-07T00:00:00Z", by: {runtime: "codex",
                    session_id: "provider-fixture", display_name: "Provider fixture"}}
    ' "${fixed}" >/dev/null; then
        record_pass "${mode} real provisioner writes the fixed record"
    else
        record_fail "${mode} real provisioner writes the fixed record" "missing or mismatched ${fixed}"
    fi
    if [[ -s "${case_dir}/record-before-readiness.json" ]] && \
       cmp -s -- "${fixed}" "${case_dir}/record-before-readiness.json"; then
        record_pass "${mode} fixes the record before SSH readiness"
    else
        record_fail "${mode} fixes the record before SSH readiness" 'record absent at readiness or changed afterwards'
    fi
    if [[ -s "${events}" ]] && jq -se '
        length == 2 and .[0].event == "created" and .[1].event == "shutdown" and
        all(.[]; .ref == "M3-forwarding-fixture" and .by == {runtime: "codex",
            session_id: "provider-fixture", display_name: "Provider fixture"}) and
        .[1].authority == "owner"
    ' "${events}" >/dev/null; then
        record_pass "${mode} binds the real stop event to the creation request"
    else
        record_fail "${mode} binds the real stop event to the creation request" "missing or mismatched ${events}"
    fi
    if [[ -f "${fixed}" && "$(stat -c %a "${fixed}")" == 600 &&
          -f "${events}" && "$(stat -c %a "${events}")" == 600 ]]; then
        record_pass "${mode} restricts both record files to their owner"
    else
        record_fail "${mode} restricts both record files to their owner" 'expected mode 600'
    fi
    env VM_RECORD_NOW=2026-12-07T00:00:00Z perl "${VM_RECORD_CHECKER}" \
        -d "${case_dir}/images" --ignore '^(Rocky-|iocrunner-)' \
        > "${case_dir}/record-checker.stdout" 2> "${case_dir}/record-checker.stderr" || checker_rc=$?
    printf '%s\n' "${checker_rc}" > "${case_dir}/record-checker.status"
    if [[ "${checker_rc}" == 0 ]] && \
       grep -Fxq 'guests=1 open=1' "${case_dir}/record-checker.stdout" && \
       grep -Eq "^${guest}[[:space:]]+shut-off[[:space:]]+open[[:space:]]" "${case_dir}/record-checker.stdout"; then
        record_pass "${mode} real shared checker accepts the stopped guest"
    else
        record_fail "${mode} real shared checker accepts the stopped guest" \
            "status=${checker_rc}; see ${case_dir}/record-checker.stdout and .stderr"
    fi
    if [[ -f "${case_dir}/images/${guest}.qcow2" && -f "${case_dir}/images/${guest}-seed.iso" &&
          -s "${case_dir}/reservation-live.xml" && -s "${case_dir}/reservation-config.xml" &&
          -f "${case_dir}/domain.state" && "$(cat "${case_dir}/domain.state")" == 'shut off' ]]; then
        record_pass "${mode} retains the stopped build and reservations"
    else
        record_fail "${mode} retains the stopped build and reservations" 'a required build resource is absent'
    fi
    mapfile -t images < <(find "${case_dir}/images" -maxdepth 1 -type f -name 'iocrunner-*.qcow2')
    if [[ "${#images[@]}" == 1 && -s "${images[0]}.manifest" && -s "${images[0]}.creation-record" ]]; then
        record_pass "${mode} retains the published image pair"
    else
        record_fail "${mode} retains the published image pair" 'expected one complete published pair'
    fi
}

mkdir -p -- "${TOP}/work/tmp"
WORKSPACE="$(mktemp -d "${TOP}/work/tmp/iocrunner-bake-provenance-test.XXXXXX")"
"${REAL_SSH_KEYGEN}" -q -t ed25519 -N '' -f "${WORKSPACE}/host-key"

case "${1:-all}" in
    validator)
        run_validator_tests
        ;;
    promotion)
        run_ref_guard_tests
        run_promotion_case placement-tamper rocky8
        run_promotion_case validator-reject rocky8
        run_promotion_case conversion-fail rocky8
        run_promotion_case publish-clean rocky8
        run_promotion_case publish-repeat rocky8
        CASE_RUNNER_REF=1.2.3 run_promotion_case publish-pinned rocky8
        ;;
    selection)
        run_selection_tests
        ;;
    instance-labels)
        run_instance_tests
        ;;
    instance-case)
        case "${2:-}" in
            L1) run_promotion_case record-complete rocky8 L1 ;;
            L2) run_promotion_case cleanup-success rocky8 L2 ;;
            L3) run_promotion_case validator-reject rocky8 L3 ;;
            L4|L5|L6|L7|L8|L9) run_promotion_case record-complete rocky8 "$2" ;;
            *) printf 'Usage: %s instance-case L1..L9\n' "$0" >&2; exit 2 ;;
        esac
        ;;
    record-complete|record-missing-requester|record-missing-authority|record-missing-keep)
        run_promotion_case "$1" rocky8
        ;;
    seed-omission)
        run_promotion_case seed-argument-omission rocky8
        ;;
    seal-case)
        case "${2:-}" in
            debian13|rocky8) run_promotion_case seal-case "$2" ;;
            *)
                printf 'Usage: %s seal-case {debian13|rocky8}\n' \
                    "$(basename "$0")" >&2
                exit 2
                ;;
        esac
        ;;
    all)
        run_instance_tests
        run_promotion_case record-complete rocky8
        run_promotion_case record-missing-requester rocky8
        run_promotion_case record-missing-authority rocky8
        run_promotion_case record-missing-keep rocky8
        run_validator_tests
        run_selection_tests
        run_ref_guard_tests
        run_promotion_case ethercat-readiness debian13
        run_promotion_case seal-case debian13
        run_promotion_case seal-case rocky8
        run_promotion_case placement-tamper rocky8
        run_promotion_case validator-reject rocky8
        run_promotion_case conversion-fail rocky8
        run_promotion_case publish-clean rocky8
        run_promotion_case publish-repeat rocky8
        CASE_RUNNER_REF=1.2.3 run_promotion_case publish-pinned rocky8
        for cleanup_os in debian13 rocky8; do
            run_promotion_case cleanup-success "${cleanup_os}"
            run_promotion_case cleanup-read-fail "${cleanup_os}"
            run_promotion_case cleanup-delete-fail "${cleanup_os}"
        done
        ;;
    *)
        printf "Usage: %s [validator|promotion|selection|instance-labels|instance-case L1..L9|record-complete|record-missing-requester|record-missing-authority|record-missing-keep|seed-omission|seal-case|all]\n" \
            "$(basename "$0")" >&2
        exit 2
        ;;
esac

print_summary
