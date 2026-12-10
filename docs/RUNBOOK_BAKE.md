# Bake Runbook

Operational procedures for the golden-image bakes
(`bin/bake_iocrunner_image.bash`, `bin/bake_ethercat_image.bash`).
Architecture lives in `docs/ARCHITECTURE.md` section 12; this page
covers bake entry points, failure handling, proxy handling, and acceptance
checks.

## Runbook rules

This is a command-based runbook. Every procedure must stay executable from
this page alone, in any situation and at any point in the project's life.

Do not write into this file:

- milestone, issue, plan, or review identifiers;
- current project state, such as what is next, pending, or recently landed;
- any reference that resolves only against a tracker or a session record.

Such names are renumbered and retired on their own schedule, which leaves a
command step pointing at something the reader at the terminal cannot resolve.
State the operating condition and the command instead. Tracking documents may
point here; this page does not point back.

## Why every ssh here carries two options

Every `ssh` command on this page begins with
`-o ControlMaster=no -o ControlPath=none`. Keep them when you copy a command.

OpenSSH connection multiplexing keys its shared socket on the connection target,
and the target here is an address. These VMs are destroyed and recreated at the
same fixed addresses, so a socket left by an earlier VM outlives it and the next
connection to that address finds a master whose connection is already dead. The
fallback from that state leaves the caller's standard input and standard error
non-blocking, which nothing clears; a later `ansible-playbook` in the same shell
then refuses to run at all. The two options keep each command off that path,
without touching the multiplexing an operator wants everywhere else.

## Which bake entry point to use

Use the selector by the image you need to produce, not by the VM you will boot later:

| Need | Command | Output image | Later runtime selector |
|---|---|---|---|
| Rocky 8 ioc-runner golden | `make bake.rocky8` | `iocrunner-rocky8-<run-id>.qcow2` | `rocky8-iocrunner` |
| Debian 13 ioc-runner golden | `make bake.debian13` | `iocrunner-debian13-<run-id>.qcow2` | `debian13-iocrunner` |
| Both ioc-runner goldens | `make bake` | both ioc-runner images | both `*-iocrunner` selectors |
| ioc-runner-nfs flavor golden | `make bake.iocrunner-nfs.<os>` (or `make bake.iocrunner-nfs` for both) | `iocrunner-nfs-<os>-<run-id>.qcow2` | `<os>-iocrunner-nfs` |
| Debian 13 EtherCAT golden | `make bake.ethercat.debian13` | `ethercat-debian13-<run-id>.qcow2` | `debian13-ethercat` |

To accept a production ioc-runner golden image, run the Rocky 8 and Debian 13 ioc-runner bakes from the current GitHub `origin/master`, then boot fresh `rocky8-iocrunner.main` and `debian13-iocrunner.main` consumers and compare the manifests against the running systems.

## Baking from origin/master with a WIP working checkout

A production golden bakes from each supplier's `origin/master` (above). When the
working `cloud-provision` and `ansible-provision` checkouts are on WIP branches,
do not switch the shared checkouts. Clone each supplier's `master` into a scratch
directory and run the bake from there.

The bake driver runs from whichever `cloud-provision` checkout holds the script
(`SC_TOP`), resolves `ansible-provision` from the sibling `../ansible-provision`
or from an explicit `ANSIBLE_PROVISION_DIR`, and publishes images to `${IMAGE_DIR}`.
Clone the two suppliers as siblings so the default resolution finds them, and pass
the site's real image directory with `-d`, because the scratch clone carries no
`configure/CONFIG_SITE.local` override.

```bash
git clone --branch master git@github.com:jeonghanlee/cloud-provision.git /tmp/bake-master/cloud-provision
git clone --branch master git@github.com:jeonghanlee/ansible-provision.git /tmp/bake-master/ansible-provision
```

```bash
/tmp/bake-master/cloud-provision/bin/bake_iocrunner_image.bash -o rocky8 -d ~/libvirt/images
/tmp/bake-master/cloud-provision/bin/bake_iocrunner_image.bash -o debian13 -d ~/libvirt/images
```

The golden images land in the image directory as usual; the scratch clones hold
only the driver trees, and the bake manifest records each supplier's `master`
HEAD. Remove the scratch directory once the goldens are accepted.

```bash
rm -rf /tmp/bake-master
```

## Where a bake writes

`make bake.<os>` creates a new independent golden pair in the image directory.
The run ID is a UTC timestamp followed by a 12-character hash.

```bash
latest_iocrunner="$(ls -1t ~/libvirt/images/iocrunner-rocky8-*.qcow2 | head -n 1)"
ls -l "${latest_iocrunner}" "${latest_iocrunner}.creation-record" "${latest_iocrunner}.manifest"
```

Provisioning selects the newest valid image and creation-record pair. A missing
or mismatched record is ignored, so an incomplete output cannot become a VM
input.

## Pinning the ioc-runner version

`-r <ref>` pins the `epics-ioc-runner` version baked into the image. This
repository passes it to Ansible as `ioc_runner_version` on the species
assembly play and does nothing else with it; the `requested=<ref>` field on the
`app_ioc_runner` manifest record is written by `ansible-provision`, and this
repository's validator only shape-checks it.

```bash
bin/bake_iocrunner_image.bash -o rocky8 -r 1.2.3
```

Without `-r` the bake takes whatever the inventory resolves to and the manifest
record is unchanged. A ref that does not exist fails during the Ansible run and
publishes nothing.

## Selecting an IOC runner build instance

`bin/bake_iocrunner_image.bash` accepts `-n <instance>` and defaults to `build`.
Labels use ASCII `[A-Za-z0-9][A-Za-z0-9._-]*`; empty values, whitespace,
slashes, leading dashes, and the reserved label `dhcp` are refused before
dependency discovery or provisioning. The existing Make bake targets retain
the default label. The following example selects a named static instance,
`retry1`, through the driver CLI. Run it in Bash from the selected
cloud-provision checkout root, with the site's existing image directory:

```bash
bake_os=rocky8
bake_instance=retry1
bake_images="${IMAGE_DIR:-${HOME}/libvirt/images}"
bake_prefix="${VM_PREFIX:-lab}"
test -d "$bake_images"
bake_images="$(realpath "$bake_images")"
source bin/image_workflow.bash
export IMAGE_WORKFLOW_RUN_ID="$(image_workflow_new_run_id)"
export VM_PREFIX="$bake_prefix"
bake_guest="$(image_workflow_vm_name "$bake_prefix" "$bake_os" "$bake_instance" "$IMAGE_WORKFLOW_RUN_ID")"
bake_mac="$(source bin/vm_network.bash; vm_network_mac "$bake_guest")"
printf 'VM=%s\nMAC=%s\n' "$bake_guest" "$bake_mac"
```

The build identity is `<prefix>-<os>-<instance>-<run-id>`. Creation, status,
inventory, publication stop, optional cleanup, and failure guidance use that
same instance. The published image remains `<flavor>-<os>-<run-id>.qcow2`;
its creation record names the actual selected source disk.

Generate `IMAGE_WORKFLOW_RUN_ID` once and keep this shell and these values
through the checks and the bake. Do not generate another run ID after checking
the candidate: the domain, source disk, seed and MAC would change. The
following checks allocate nothing. Stop on any unexpected command error.

First list the domains and candidate files:

```bash
bake_domains="$(virsh --connect qemu:///system list --all --name)"
printf '%s\n' "$bake_domains" | grep -Fx -- "$bake_guest"
ls -ld -- "$bake_images/$bake_guest"*
ls -ld -- "$bake_images/iocrunner-$bake_os-$IMAGE_WORKFLOW_RUN_ID"*
```

The domain listing must succeed. No matching domain is the expected `grep`
status 1; missing candidate files are the expected `ls` status 2. Any matching
domain or file means stop and choose another candidate. Only after confirming
domain absence, use the provisioner's read-only status with the same selectors:

```bash
bake_vm=(bin/create_vm.bash -o "$bake_os" -n "$bake_instance" -d "$bake_images" -p "$bake_prefix")
bake_status_rc=0
bake_status="$("${bake_vm[@]}" -s)" || bake_status_rc=$?
printf '%s\n' "$bake_status"
printf 'Status=%s\n' "$bake_status_rc"
bake_ip="$(sed -n 's/^Note: .* mapped to //p' <<< "$bake_status")"
test -n "$bake_ip"
```

For this fresh named instance, require status 1 with `Domain : not defined`
(allowing the printed alignment spaces), `VM Name` equal to `$bake_guest`,
and one mapped address in `$bake_ip`. This example uses a hashed named
instance, not the separate `main` base address. An unavailable connection or
any existing domain is not an absent-domain result.

Inspect both reservation views, leases, and the stored key for that address:

```bash
virsh --connect qemu:///system net-dumpxml lab
virsh --connect qemu:///system net-dumpxml lab --inactive
virsh --connect qemu:///system net-dhcp-leases lab
bake_known_hosts="${HOME}/.ssh/known_hosts"
if test -f "$bake_known_hosts"; then ssh-keygen -F "$bake_ip" -f "$bake_known_hosts"; fi
```

Neither reservation view may claim the exact `$bake_ip` or `$bake_mac`, and
there must be no active lease for that address. A different label may hash
to an occupied address: it is a candidate, not an allocation. Neither a new
run ID nor a different VM prefix alone selects a different address. If the
address is occupied, choose another instance and repeat preparation and checks.
Do not remove a guest, lease or reservation as part of this read-only procedure.

For `ssh-keygen`, status 1 means no stored match; status 0 reports a stored
key. A missing known-hosts file needs no lookup. Existing keys follow the
"Build VM SSH host keys" procedure below; do not delete or replace them during
these checks. Other lookup errors stop preparation.

After the checks pass and provisioning is authorized, construct the bake
command in the same shell:

```bash
bake_command=(bin/bake_iocrunner_image.bash -o "$bake_os" -n "$bake_instance" -d "$bake_images" -k)
```

Append the complete requester/provider options from "Build VM record options"
below when a guest record is required. Invoke only after those fields are
complete. The exported run ID and prefix remain the ones checked above:

```bash
"${bake_command[@]}"
```

The `Build VM` and `Source disk` printed by the bake must name `$bake_guest`
and `$bake_images/$bake_guest.qcow2`. A preflight result is not a reservation;
the provisioner's normal conflict checks still run immediately before creation.

Retain earlier guests, disks, reservations, and evidence when they are still
needed. Choose and preflight a distinct label for a fresh IOC runner bake;
do not release an earlier reservation to make room for the same label.
EtherCAT has an independent fixed `build` instance and does not accept this
IOC runner option.

## Build VM record options

`bin/bake_iocrunner_image.bash` accepts the provisioner's guest record options.
Supply the requester's actual identity and request values, the invoking
provider's identity, and the authority for the normal publication stop.

| Options | Required values |
| --- | --- |
| `--requester-runtime`, `--requester-launcher` | Runtime (`claude`, `codex`, or `agy`) and launcher (`personal`, `work`, or `plain`) |
| `--requester-session-id`, `--requester-display-name` | Requester session identity and its separate display name |
| `--purpose`, `--request-ref` | Purpose and nonempty request reference |
| `--valid-until` | Absolute UTC time in `YYYY-MM-DDTHH:MM:SSZ` form |
| `--evidence` | `true` or `false` |
| `--retention` | `keep_until_owner_removes` or `removable_after_finished` |
| `--identity-source` | Optional: `runtime-provenance` (default) or `owner-confirmed` |
| `--provider-runtime`, `--provider-session-id`, `--provider-display-name` | Invoking provider's runtime, session identity, and display name |
| `--authority` | `owner` for an owner-authorized publication stop; `requester_notice` requires an actual finished notice |

Supplying any record option requires the complete creation and stop identity
and `-k`. Invalid or incomplete fields stop the driver before VM creation.
The driver refuses reuse of an existing domain in this record-enabled path.
Calls without record options retain their argument behavior; they do not waive
the provider's record policy.

The normal provisioner creates `<guest>.vmrecord.json` and
`<guest>.events.jsonl` beside the source disk before SSH readiness verification.
Step 8 forwards provider identity and authority to the normal stop and uses
the creation `--request-ref` as the stop event reference. The bake accepts no
independent `--event-ref` input. Status, inventory, and EPICS calls receive no
record options.

With `-k`, successful publication retains the stopped definition, source disk,
seed, reservations, guest records, published image, and evidence. A failed
operation retains its actual partial state. Removal requires the owner's
authorization and the provisioner's provider/authority fields; a printed
legacy cleanup command alone does not provide that authority.

For a request that ends 24 hours after creation:

1. Immediately before the authorized invocation, refresh the supplied absolute
   `--valid-until`; do not reuse a preparation-time preview.
2. Read `created.utc` from the actual creation record and derive its UTC instant
   plus exactly 86400 seconds.
3. After the synchronous driver returns, use the provisioner's existing
   `--record-event valid_until_extended` operation when alignment is needed.
   Target that same build VM with `-o` set to the bake's OS selector,
   `-n` set to the selected instance (`build` when omitted from the bake),
   `-d` set to the directory of the printed `Source disk`,
   and `-p` set to the bake's `VM_PREFIX` (default `lab`).
   Take the original run ID from `guest.name` in its fixed record,
   after the exact `<prefix>-<os_type>-<instance>-` prefix.
   Supply it as `IMAGE_WORKFLOW_RUN_ID` on this `create_vm.bash` invocation.
   Before appending, confirm that these inputs reproduce `guest.name` shown
   by the bake's `Build VM` output.
   Supply the actual provider identity, the request reference as `--event-ref`,
   and the derived `--valid-until`. Preserve the original fixed record.
4. Before handoff, verify the fixed record and the effective deadline event.
   Preserve failed outcomes; neither a deadline nor a failed bake grants
   automatic shutdown, deletion, or retry authority.

Agree this operational sequence with the requester before releasing the native
bake. The driver forwards the absolute time unchanged; it implements no timer
or automatic deadline extension.

## Build VM SSH host keys

A new build VM is a new domain, so `create_vm.bash` removes the stored key of
its resolved static or DHCP address from `~/.ssh/known_hosts` before the first
SSH readiness check. The first connection accepts the new key. Other stored
addresses are preserved. Comma-separated host lists retain their other
addresses. Refresh runs on a temporary copy and replaces the original only
after successful removal. Matching shared patterns, non-regular files and
symlinks stop the bake without replacing the original. A missing file needs
no removal; a removal failure stops the bake.

Both bake entry points also pass `-R` to `create_vm.bash`, so the refresh
also applies if the build VM is already running or is restarted. Ordinary VM
probes use `StrictHostKeyChecking=accept-new` to accept previously unknown
keys and reject changed stored keys. `-R` is valid only for provisioning;
status, stop and cleanup reject it. Bake step 2 does not refresh the key
again.

## Build VM address lease

Each bake with the same OS and instance has a new name and MAC at the same
build address. Both
bake entry points remove the build VM after a successful bake unless `-k` is
given. The previous build VM's DHCP lease stays active for up to one hour
after it is removed. A bake of the same OS started within that time stops at
Step 1 before creating any disk, seed or reservation:

```text
Error: <address> is leased to MAC <mac> until <date> <time>; nothing was created.
```

Retry after the printed expiry. Nothing needs cleanup.

When the previous build VM still exists, kept with `-k` or left by a failed
bake, it keeps its reservation and renews its lease, so waiting does not help.
Step 1 then reports the VM instead:

```text
Error: <address> is in use by the VM with MAC <mac>, which holds its reservation and an active lease; nothing was created.
```

When that VM must be retained, use a distinct, preflighted IOC runner instance
as described above. Remove it only when the owner authorizes removal, then
retry after its lease expires. A failed bake printed the exact cleanup
command (see "Failed bake mid-way"). A bake kept with `-k` prints no complete
command, so use its recorded selectors and exact guest name:

```bash
IMAGE_WORKFLOW_RUN_ID=<run-id> bin/create_vm.bash -o <os> -n <instance> -d <IMAGE_DIR> -p lab -c
```

Confirm `<os>`, `<instance>`, prefix, and `<run-id>` reproduce the original
guest name before any lifecycle operation. Recorded guests also require the
provider and authority options described above. The
EtherCAT build VM runs the `<os>-rtbase` selector, so its name reads
`lab-debian13-rtbase-build-<run-id>`, `<os>` is `debian13-rtbase`, and its
instance remains `build`.

## Fresh consumer SSH host keys

Fresh consumer VMs reuse deterministic lab IP addresses. After a VM is deleted
and recreated from a new golden image, the SSH server host key changes.
`create_vm.bash` removes the stored key for the address of every new domain
before its first SSH readiness check, so a consumer created through it needs
no manual removal. A consumer recreated by any other means still needs the
old key removed before the first SSH connection, for example for the default
ioc-runner consumers:

```bash
ssh-keygen -f ~/.ssh/known_hosts -R 192.168.123.150
ssh-keygen -f ~/.ssh/known_hosts -R 192.168.123.50
```

Then connect normally:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.150
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.50
```

Do not disable host-key checking for final acceptance. The expected workflow is that the stale deterministic-IP entry is gone (removed by `create_vm.bash` or by hand), the new key of the freshly provisioned VM is accepted, and then `/etc/iocrunner-bake.manifest` is read or the provenance validator is run.

Use this SSH command contract for post-bake final acceptance. Run the command
on the remote VM and let the result print to the terminal. Do not wrap these
SSH checks in local output redirection.

Rocky 8 consumer:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.150 "sudo stat -c '%U:%G %a %n' /etc/iocrunner-bake.manifest"
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.150 "sudo sha256sum /etc/iocrunner-bake.manifest"
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.150 "sudo sed -n '1,80p' /etc/iocrunner-bake.manifest"
scp bin/validate_iocrunner_bake.bash vmadmin@192.168.123.150:/tmp/validate_iocrunner_bake.bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.150 "sudo /bin/bash -p /tmp/validate_iocrunner_bake.bash"
```

Debian 13 consumer:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.50 "sudo stat -c '%U:%G %a %n' /etc/iocrunner-bake.manifest"
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.50 "sudo sha256sum /etc/iocrunner-bake.manifest"
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.50 "sudo sed -n '1,80p' /etc/iocrunner-bake.manifest"
scp bin/validate_iocrunner_bake.bash vmadmin@192.168.123.50:/tmp/validate_iocrunner_bake.bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@192.168.123.50 "sudo /bin/bash -p /tmp/validate_iocrunner_bake.bash"
```

Compare the remote manifest hash against the sidecar hash on the control host:

```bash
latest_iocrunner="$(ls -1t /home/jeonglee/libvirt/images/iocrunner-rocky8-*.qcow2 | head -n 1)"
latest_debian_iocrunner="$(ls -1t /home/jeonglee/libvirt/images/iocrunner-debian13-*.qcow2 | head -n 1)"
sha256sum "${latest_iocrunner}.manifest" "${latest_debian_iocrunner}.manifest"
```

## Baking behind a site proxy

Keep the site proxy value in the host's protected site configuration. The
default discovery directory is `/etc/profile.d`; override it for one run with
`PROXY_SOURCE_DIR`. Exactly one regular `*proxy.sh` file may be present, and it
must contain exactly one quoted `PROXY_URL` assignment. The provisioner parses
that scalar as data and never executes or copies the host script.

The generated seed stages only the byte-identical shipped contract and its
validated data input under `/run/cloud-provision`. It creates exactly one
top-level `write_files` and one top-level `runcmd`, with privileged contract
apply as the first command. Existing locale commands remain in their original
order after apply. The source `templates/user-data.*` files are not modified.

Package install ordering (D018): under proxy injection the `packages:` directive
is stripped, so packages install after the proxy apply through Ansible, not
through the cloud-init package module. The cloud-init package module runs in the
config stage, before the runcmd proxy apply, so it has no proxy yet and cannot
fetch. Without proxy injection the cloud-init baseline (the hand-off subset of
P_common in `docs/IMAGE_WORKFLOW.md`) installs them at first boot.

Base-image locale dependency (D018): stripping `packages:` removes the `locales`
entry with it, while the runcmd locale commands are kept and still run at first
boot. On a proxy-injected build those commands rely on the base image already
shipping locale support (the `locales` package on the Debian family, glibc
langpacks on Rocky). A base image lacking it fails locale generation; the
debian-family templates carry a first-boot self-check that makes the absence
surface instead of passing silently. Keep that self-check as the last `runcmd`
entry: cloud-init runs `runcmd` as one `set -e`-less script whose exit status is
its last line, so a command placed after it would mask the self-check failure.

Apply writes the exact family set:

- Debian and Ubuntu: profile, environment, APT, sudo, sshd drop-in,
  `vmadmin` SSH environment, pip, and system Git;
- Rocky: profile, environment, DNF, global sshd configuration, `vmadmin` SSH
  environment, pip, and system Git.

Dedicated artifacts use exact content and metadata. Shared targets keep safe
existing metadata and every byte outside the marked block. A non-empty shared
target without a final newline fails before mutation. Debian and Ubuntu require
the global sshd include before using the drop-in. Rocky places
`PermitUserEnvironment yes` before the first active `Match` and rejects a
competing active setting. Apply validates sudo, installed metadata, and the
effective sshd configuration before it reports success.

Both bake callers validate and extract their manifest sidecar, then stream the
same `bin/proxy_contract.bash` bytes through the exact privileged
`/bin/bash -p -s -- seal` stdin form. Seal is the last guest mutation. It
preflights the complete family set, removes final artifacts in reverse order,
reloads sshd, removes `/run/cloud-provision` contract state, verifies value-free
absence, runs supported `cloud-init clean`, and verifies the selected
cloud-init state and logs are absent. Publication begins only after the exact
sealed VM is shut off and its exact source disk is confirmed.

Local IOC checks cover the public Debian 13 and Rocky 8 paths. They do not
constitute production acceptance; accept each family only after one real bake
and one fresh consumer pass on supported Libvirt/KVM. The IOC-only aggregate
does not verify EtherCAT.

The control host still needs its own network policy for base-image downloads
and host-side fetches. That policy is outside the guest artifact contract.

## Auditing published IOC runner images

`bin/audit_iocrunner_images.bash` audits every regular, non-symlink `iocrunner-*.qcow2` file in one image directory. Each image must follow the `iocrunner-debian13-<run-id>.qcow2`, `iocrunner-rocky8-<run-id>.qcow2`, `iocrunner-nfs-debian13-<run-id>.qcow2`, or `iocrunner-nfs-rocky8-<run-id>.qcow2` naming contract and have a non-empty regular `<image>.manifest` sidecar.

The entry point requires root privileges. It checks qcow2 metadata and integrity, starts one read-only guestfish appliance per image, finds exactly one guest root, and tests the value-free proxy artifact paths, markers, and key names pinned to the shipped `bin/proxy_contract.bash`. It does not create a host mount, attach an NBD device, execute a command in the guest, print a proxy value or guest file content, or modify an image. EtherCAT images and remediation are outside this command.

On the verified Debian 13 control host, install the runtime packages with:

```bash
sudo apt-get install bash coreutils findutils guestfish jq mawk qemu-utils sed
```

The key package mapping is `guestfish` from `guestfish`, `qemu-img` from `qemu-utils`, and `jq` from `jq`. The remaining packages provide the Bash interpreter and the standard `awk`, `find`, `realpath`, `sed`, `sha256sum`, `sleep`, and `sort` commands. `shellcheck` is required only for repository validation, not for an audit run.

From the repository root, audit the default `/data/libvirt/images` directory:

```bash
sudo /bin/bash -p bin/audit_iocrunner_images.bash
```

Select another absolute image directory with `-d`:

```bash
sudo /bin/bash -p bin/audit_iocrunner_images.bash -d /absolute/image/directory
```

Show the command interface without root privileges:

```bash
bin/audit_iocrunner_images.bash -h
```

Success prints one aggregate line and no per-image identifier:

```
audit: completed images=<count> debian=<count> rocky=<count> passed=<count> failed=0 residue=clean
```

Failure prints `audit: failed stage=<stage>` and exits nonzero. A `proxy-contract-drift` failure means `bin/proxy_contract.bash` changed after the audit inventory and digest were reviewed; update the value-free inventory and pinned digest together before running the audit against the changed contract.

## VM wait policy

The provisioner and ioc-runner bake use the same validated wait settings. Each
setting is a positive integer environment value, and an override applies only
to the command that receives it.

| Path | Default settings | Effective wait structure |
| --- | --- | --- |
| DHCP IP discovery | `VM_WAIT_IP_ATTEMPTS=6`, `VM_WAIT_IP_INTERVAL_SECONDS=10` | Six polls with five 10-second sleeps |
| SSH readiness | `VM_WAIT_SSH_ATTEMPTS=6`, `VM_WAIT_SSH_INTERVAL_SECONDS=10`, `VM_WAIT_SSH_CONNECT_TIMEOUT_SECONDS=5` | Six probes with five 10-second sleeps and up to 5 seconds per connection attempt |
| `cloud-init` completion | `VM_WAIT_CLOUD_INIT_ATTEMPTS=61`, `VM_WAIT_CLOUD_INIT_INTERVAL_SECONDS=30` | Sixty-one polls with 30 minutes between the first and final polls |
| Domain shutdown | `VM_WAIT_SHUTDOWN_ATTEMPTS=12`, `VM_WAIT_SHUTDOWN_INTERVAL_SECONDS=5` | Twelve polls after the ACPI request, up to 60 seconds |

For a known slow package-installing boot, extend only that execution. This
example allows 40 minutes between the first and final `cloud-init` polls:

```bash
VM_WAIT_CLOUD_INIT_ATTEMPTS=81 make bake.rocky8
```

The ioc-runner bake calls `create_vm.bash -S` at publication step 8, so it uses
the same 60-second shutdown default as `make <os>.<instance>.stop`. Zero, negative,
and non-integer settings are rejected before a VM action begins.

## Slow boot and package-manager diagnosis

Long waits are not automatically bake failures. Use the following read-only
checks to decide whether the VM is still making progress or has stopped.

During Step 1, repeated `cloud-init: retrying` lines mean the VM is reachable
over SSH but cloud-init has not reported completion. Check the live cloud-init
state from the control host:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> sudo cloud-init status --long
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> systemctl --no-pager --failed
```

If cloud-init reports `status: running`, `Running in stage: modules-final`, no
errors, and no failed systemd units, continue waiting until the shared
`cloud-init` limit is reached. Treat it as a failure only when cloud-init
reports an error, SSH becomes unavailable, the VM has failed systemd units
relevant to boot or networking, or the bake script exits non-zero.

During Rocky 8 package installation, Ansible can be quiet while `dnf` downloads
or runs the RPM transaction. Check the package manager process and logs:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> pgrep -af dnf
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> sudo tail -n 80 /var/log/dnf.log
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> sudo tail -n 80 /var/log/dnf.librepo.log
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> sudo tail -n 80 /var/log/dnf.rpm.log
```

Mirror timeouts in `dnf makecache --timer` do not by themselves prove the
Ansible task failed. If the `dnf install` process is still present, downloads
are progressing, or `dnf.log` has reached `Running transaction`, continue
watching the bake output. A final Ansible failure or a vanished package-manager
process with no task progress requires normal failure handling.

During Debian 13 base package installation, Ansible can be quiet while `apt`
downloads and `dpkg` unpacks a large package set. Check the live processes and
available disk space:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> pgrep -af apt
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> pgrep -af dpkg
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> df -h / /var
```

If `apt` or `dpkg` is active and disk space is sufficient, continue waiting.
If both package-manager processes are gone and the Ansible task does not resume,
inspect the apt logs before retrying:

```bash
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> sudo tail -n 80 /var/log/apt/term.log
ssh -o ControlMaster=no -o ControlPath=none vmadmin@<vm-ip> sudo tail -n 80 /var/log/apt/history.log
```

## Failed bake mid-way

`set -e` aborts the script; know what state remains:

- The build VM survives, running and half-provisioned. Its name includes the
  current run ID. A later run ID changes the name, but the same OS and instance
  still select the same address. Preserve the failed VM when needed and use
  a distinct, preflighted IOC runner instance for an authorized fresh attempt.
- A bake that fails after the build VM exists prints a cleanup command containing
  the same run ID. The unique image name is never reused, and a failed `.tmp`
  output is removed by the script trap.
- An earlier image pair is never overwritten. Each bake creates a new image,
  manifest sidecar, and creation record only after validation succeeds.
- `-k` keeps the build VM after a successful bake for debugging.
- When removal is authorized, use the printed cleanup command with the
  original OS, selected instance, image directory, prefix, run ID, and required
  provider/authority options. The run ID identifies the exact build VM.
  Cleanup removes its disk and disk creation record; base images remain cached.
  A printed command grants no removal or retry authority.
- The nfs_sim role is order-sensitive on a partially-applied VM; when
  a failure happened inside the `nfs_sim` operator of the
  `iocrunner-nfs` assembly, prefer the clean restart over a resume.

## Site overrides honored by the bake scripts

- `BAKE_INVENTORY` — host-free Ansible group inventory passed to every
  playbook call (default `inventory/lab.ini`; relative to
  ansible-provision). Each bake also calls
  `bin/generate_ansible_inventory.bash` and passes a temporary host inventory.
  The ioc-runner build host enters its vacuum group and `iocrunner` (or
  `iocrunner_nfs` for the `-f iocrunner-nfs` flavor); the EtherCAT build
  host enters its vacuum group and `rtbase`. Each temporary file is removed
  when its bake exits.
- `VM_PREFIX` — build-VM name prefix (default `lab`), now a single
  source shared with the make targets when exported.
- `REQUIRED_GROUP` — host group required by `create_vm.bash` before
  provisioning or cleanup (default `libvirt`).
- `IMAGE_DIR`, `ANSIBLE_PROVISION_DIR` — as before.

## Image pair contract

Both bake entry points use `bin/image_workflow.bash`. The shared path creates
an independent qcow2 copy, writes a `.creation-record`, rejects a non-empty
backing file, and validates the image and record together. The bake also writes
its provenance manifest beside the image.

The image name is `<kind>-<platform>-<run-id>.qcow2`, where `<run-id>` is a UTC
timestamp followed by a 12-character hash. The provisioner selects the newest
valid pair for `rocky8-iocrunner`, `debian13-iocrunner`,
`rocky8-iocrunner-nfs`, `debian13-iocrunner-nfs`, and
`debian13-ethercat`; it does not select by a static filename.

To inspect a pair after a bake:

```bash
latest_iocrunner="$(ls -1t ~/libvirt/images/iocrunner-rocky8-*.qcow2 | head -n 1)"
cat "${latest_iocrunner}.creation-record"
qemu-img info --output=json --force-share "${latest_iocrunner}"
```

The image is ready for acceptance when `virtual-size` is `21474836480`
(20 GiB), no `backing-filename` is present, and the creation record names the
same image and run ID.

## ioc-runner bake provenance

Each ioc-runner bake stamps `/etc/iocrunner-bake.manifest` inside the build VM
and publishes the image together with its `.manifest` sidecar in `${IMAGE_DIR}`.
The `.creation-record` beside the image records the image identity. The
manifest records:

- bake date, OS selector, both repository identities, and EPICS selectors;
- actual base-image filename and SHA-256 digest from the source image pair;
- one record for each fixed application: `app_con`, `app_procserv`, `app_conserver`, `app_epics`, and `app_ioc_runner`;
- one or more `pip3` lines from a successful non-empty `pip3 freeze`.

Application records use:

```
app_name schema=1 repo=<url> commit=<40-hex> state=<state> tag=<tag> recorded_at=<UTC>
```

`app_epics` and `app_ioc_runner` may each carry one optional final
`requested=<ref>` field. Other application records have exactly six fields:

```
app_ioc_runner schema=1 repo=<url> commit=<40-hex> state=<state> tag=<tag> recorded_at=<UTC> requested=<ref>
app_epics schema=1 repo=<url> commit=<40-hex> state=<state> tag=<tag> recorded_at=<UTC> requested=<selector>
```

The IOC runner records `requested` when its caller supplies a selector. EPICS
producers may record the effective release, including the default. Existing
six-field records remain valid. Requested intent is nonempty and contains no
whitespace; it need not equal the actual checkout's tag or dirty state.

EPICS repository identities are restricted to
`https://github.com/jeonghanlee/EPICS-env-distribution` and
`https://github.com/jeonghanlee/EPICS-env`. Zero-argument validation maps them to
`/opt/epics` and `/opt/epics-env-src/EPICS-env`, respectively. The existing
four-argument invocation supplies an explicit retained checkout instead; its
actual origin, commit, state and tag must still match. The manifest supplies
neither an executable command nor an unrestricted checkout path.

`state` is `clean-tagged`, `clean-untagged`, or `dirty`. Dirty repository
suffixes are acceptable for preliminary bakes only; final acceptance
requires exact clean 40-hex repository identities.

## Provenance comparison matrix

| Manifest record | Compared with | Result required |
|---|---|---|
| `base_image` | Source image named by the source-disk creation record | Filename and SHA-256 match the observed source image |
| `app_con` | Build-time checkout record | Exactly one valid source record |
| `app_procserv` | Build-time checkout record | Exactly one valid source record |
| `app_conserver` | Build-time checkout record | Exactly one valid source record |
| `app_epics` | Retained distribution/source checkout or explicit checkout argument | Allowlisted URL, commit, state, and tag match |
| `app_ioc_runner` | Retained checkout plus `ioc-runner -V` | URL, commit, state, tag, and installed short hash match |
| `pip3` | Successful `pip3 freeze` | One or more non-empty package lines |

## Effective EPICS selection

The controller requires `ansible-playbook`, `ansible-inventory` and `jq`.
Supply EPICS inventory variables through the existing `BAKE_INVENTORY` source.
`epics_env_version` is canonical; `epics_env_tag` is the legacy fallback.
Conflicting explicit values fail before package/build work. `-r` continues to
select the IOC runner rather than EPICS.

A prepared ansible checkout contains both
`roles/epics_release/defaults/main.yml` and
`playbooks/queries/epics_release.yml`. The real query runs on the controller
with the bake's ordered inventory sources and exact generated host. Its fresh
mode-0600 JSON result contains exactly `schema`, `epics_env_version`,
`acquisition`, `repository` and `checkout_path`. Current IOC runner bakes select
distribution acquisition. The effective release is stamped into the header
and passed to the species as both selector names; a custom checkout is passed
to the real validator. Changed input fingerprints stop assembly.

Legacy checkouts with neither prepared file support their literal default;
an explicit EPICS selector requires preparation. Partial prepared layouts and
malformed definitions fail without fallback. Available layout checks precede
VM creation; exact host resolution follows runtime inventory generation.

The bake prints its private evidence directory under
`work/tmp/iocrunner-bake.*` on exit. It retains the query, inventory snapshots
and frozen species variables, while removing the temporary inventory argument.
Keep this directory with verification evidence. A local fixture suite checks
its declared parser or transport boundary; native query/species/validator/image
acceptance requires the separately authorized complete bake.

## Offline bake checks

Run these checks after editing the bake scripts, validator, proxy contract,
IOC image audit, or bake tests:

```
make check-bake
```

The target expands to:

- `make check-bake-fresh-inputs`
- `make check-bake-provenance`
- `make check-proxy-lifecycle`
- `make check-package-parity`
- `make check-epics-packages`
- `make check-middleware-packages`
- `make check-audit-inventory`

The first three checks replace only the host boundary commands. The public
bake scripts, producer, proxy contract, and validator still run through their
normal entry points. The remaining four are consistency checks that read
source files: the cloud-init templates against P_common, the EPICS and
middleware package sources, and the IOC image audit against the shipped proxy
contract. The aggregate covers the IOC image workflow only and does not run
a dedicated EtherCAT image workflow test, while production `bake.ethercat`
targets stay available. These local checks do not replace the supported
Libvirt/KVM producer-consumer gates or an authorized existing-artifact audit.
