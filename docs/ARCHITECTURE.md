# cloud-provision Architecture

## 1. Overview

A cloud-init based VM provisioner for libvirt/KVM. Provisions reproducible
test VMs across the supported OS variants from official cloud images without
manual OS installation.

---

## 2. Provisioning Flow

```
[ bin/create_vm.bash ]
     |
     | 1. Acquire base image (download + integrity check)
     |
     | 2. Copy the selected image to an independent qcow2 VM disk
     |    and set its virtual capacity from -z (default: 20 GiB)
     |
     | 3. Generate seed ISO
     |    - meta-data: instance-id, bounded hostname (from VM_NAME)
     |    - user-data: OS-specific template (templates/user-data.${OS_VARIANT})
     |    - SSH public key injection via perl substitution
     |
     | 4. Provision VM (virt-install, virtio, noautoconsole)
     |
     | 5. Readiness check
     |    - Poll for IP address via libvirt DHCP lease
     |    - Wait for SSH availability
     |    - Wait for cloud-init completion
     |
     V
[ VM running, SSH accessible ]
```

---

## 3. VM Lifecycle

The provisioner exposes four idempotent operations on every VM. State
transitions are deterministic and any operation can be replayed without
side effects beyond the intended target state.

```
not defined ───provision───> shut off ───start───> running
                              ^                       │
                              └─────── stop ──────────┘

any state   ───clean───>     not defined
```

| Operation | Effect | Idempotency rule |
|---|---|---|
| `provision` | Build disk, seed, virt-install, readiness check | Re-run on existing domain auto-routes to start (shut off) or no-op (running) |
| `start` | libvirt domain start, readiness check | Routed automatically by `provision` re-run; not exposed as a separate target |
| `stop` | ACPI shutdown plus 60-second poll | No-op for not-defined and shut off domains |
| `clean` | destroy + undefine + remove disk and creation record + remove seed + remove DHCP reservation | Safe on missing domain |

**Status reporting** is a separate read-only operation. It reports four
indicators in a single pass (domain state, IP, SSH reachability,
cloud-init completion) so partial-progress diagnostics survive any
failed stage.

**Reset to baseline.** A successive `clean` then provision returns a node to fresh OS state in roughly one minute per VM. Cleanup discards the VM disk, its creation record, and seed ISO. Provisioning copies the selected image to an independent VM disk, sets its virtual capacity from `-z` (default: 20 GiB), and runs cloud-init from scratch. Downstream provisioners can rely on this guarantee - software-side residue is not the responsibility of this layer.

---

## 4. Storage Architecture

```
${IMAGE_DIR}/
├── Rocky-8-GenericCloud-Base.latest.x86_64.qcow2   (base, read-only, shared)
├── debian-13-generic-amd64-daily.qcow2             (base, read-only, shared)
├── iocrunner-<platform>-<run-id>.qcow2             (golden, independent)
├── iocrunner-<platform>-<run-id>.qcow2.manifest    (provenance sidecar)
├── iocrunner-<platform>-<run-id>.qcow2.creation-record
├── ethercat-<platform>-<run-id>.qcow2              (golden, independent)
├── ethercat-<platform>-<run-id>.qcow2.manifest     (provenance sidecar)
├── ethercat-<platform>-<run-id>.qcow2.creation-record
├── ${VM_NAME}.qcow2                                (independent, per-VM)
├── ${VM_NAME}.qcow2.creation-record                (image identity)
├── ${VM_NAME}-seed.iso                             (cloud-init, per-VM)
└── ${VM_NAME}.seed_staging/                        (transient, per-VM)

```

Base images are downloaded once and remain read-only inputs. Every VM disk and baked image is an independent qcow2 copy with a creation record beside it. `create_vm.bash` sets each copied VM disk's virtual capacity from `-z` (default: 20 GiB) before first boot. A baked image retains its build VM disk's capacity when published. No produced image is used as another image's backing file.

---

## 5. VM Naming Convention

```
${VM_PREFIX}-${OS_TYPE}-${NODE_ID}-${run-id}
```

| Component   | Default    | Example Values           |
|-------------|------------|--------------------------|
| `VM_PREFIX` | `lab`      | configurable via `-p`    |
| `OS_TYPE`   | `rocky8`   | any selector in `OS_TYPES` (vacua, golden consumers, EPICS build hosts) |
| `NODE_ID`   | `main`     | `main`, `dhcp`, `build`, any label |

Ordinary VMs keep the stable name. Bake entry points set `NODE_ID=build` and append the shared run ID, for example `lab-debian13-rtbase-build-20260812T000000Z-a1b2c3d4e5f6`.

---

## 6. Cloud-Init Data Flow

Guest hostnames of up to 63 bytes retain the VM name. Longer VM names use
the first 50 bytes, a hyphen, and the first 12 hexadecimal characters of
the full VM name's SHA-256 digest. Domain names, disk names, and DHCP
ownership continue to use the full VM identity.

```
templates/user-data.${OS_VARIANT}
     |
     | perl: SSH_AUTHORIZED_KEY_PLACEHOLDER → ~/.ssh/id_ed25519.pub
     | proxy_contract.bash: optional deterministic proxy write_files
     |
     V
${IMAGE_DIR}/${VM_NAME}.seed_staging/{user-data, meta-data}
     |
     | genisoimage (cidata volume)
     |
     V
${VM_NAME}-seed.iso  →  attached as CDROM (bus=sata)
     |
     | VM first boot: cloud-init reads cidata
     |
     V
- hostname set
- vmadmin account created (sudo, SSH key)
- OS-specific packages installed
- `en_US.UTF-8` locale available before hand-off
- timezone configured
```

The staging directory is created beside the per-VM disk in `${IMAGE_DIR}`,
not inside the repository. It is removed once the seed ISO is written, and
deliberately left in place when `genisoimage` fails, because it holds the
exact inputs that produced the failure.

`OS_VARIANT` selects the base OS template for each selector. For example,
`rocky8-iocrunner` reuses `templates/user-data.rocky8`, and
`debian13-archiver-dev` reuses `templates/user-data.debian13`.

**Current proxy artifact contract.** When `create_vm.bash` discovers exactly
one host `*proxy.sh` file and validates its single quoted `PROXY_URL`, it calls
the source-only renderer in `bin/proxy_contract.bash`. The renderer stages the
contract and its input through `write_files`, and the guest's first-boot
`apply` installs the complete applicable inventory of the proxy artifact ADR;
the host script itself is never copied or sourced as guest shell code.

`docs/decisions/ADR-20260820-proxy-artifact-lifecycle.md` is the exact
inventory authority for paths, ownership and modes. It has nine Debian rows,
nine Ubuntu rows and eight Rocky rows: proxy settings for the shell profile,
`/etc/environment`, apt or dnf, sudo (Debian and Ubuntu only), sshd, the
vmadmin ssh environment, pip, system git, and Maven.

The profile owns the conventional lower- and upper-case proxy variables and
the fixed local bypass set. Dedicated hash-comment files have fixed first and
last markers; shared targets have one exact begin/end marker pair; the Maven
settings file is a whole XML document without markers. The production
inventory also fixes each identity's ownership form, marker identity, cleanup
requirement, remnant requirement, and format. A no-proxy input emits no proxy
`write_files` entries.

---

## 7. OS Support

Selector sets are intentionally different:

| Selector set | Values | Entry point | Meaning |
|---|---|---|---|
| `DEFAULT_OS_TYPES` | `rocky8`, `debian13` | `make all`, `make status`, `make stop` | Plain base test VMs. |
| `OS_TYPES` | every row in the OS table below | `make <os>[.<instance>]`, `make clean` | Every provisionable VM type. |
| `BAKE_OS_TYPES` | `rocky8`, `debian13` | `make bake`, `make bake.<os>` | Base OS inputs for IOC runner golden images. |
| `ETHERCAT_BAKE_OS_TYPES` | `debian13` | `make bake.ethercat`, `make bake.ethercat.<os>` | Base OS input for the EtherCAT golden image. |

| OS Type | Variant | Base Image Source | Package Manager | Role |
|---|---|---|---|---|
| rocky8 | rocky8 | download.rockylinux.org | dnf | Bare vacuum VM |
| debian12 | debian12 | cloud.debian.org/images/cloud/bookworm/latest | apt | Bare vacuum VM |
| debian13 | debian13 | cloud.debian.org/images/cloud/trixie/daily | apt | Bare vacuum VM |
| rocky10 | rocky10 | download.rockylinux.org | dnf | Bare vacuum VM |
| ubuntu24 | ubuntu24 | cloud-images.ubuntu.com/noble/current | apt | Bare vacuum VM |
| ubuntu26 | ubuntu26 | cloud-images.ubuntu.com/resolute/current | apt | Bare vacuum VM |
| rocky8-iocrunner | rocky8 | latest valid `${IMAGE_DIR}/iocrunner-rocky8-<run-id>.qcow2` pair | dnf | IOC runner runtime VM |
| debian13-iocrunner | debian13 | latest valid `${IMAGE_DIR}/iocrunner-debian13-<run-id>.qcow2` pair | apt | IOC runner runtime VM |
| rocky8-iocrunner-nfs | rocky8 | latest valid `${IMAGE_DIR}/iocrunner-nfs-rocky8-<run-id>.qcow2` pair | dnf | IOC runner runtime VM with NFS simulation |
| debian13-iocrunner-nfs | debian13 | latest valid `${IMAGE_DIR}/iocrunner-nfs-debian13-<run-id>.qcow2` pair | apt | IOC runner runtime VM with NFS simulation |
| debian13-ethercat | debian13 | latest valid `${IMAGE_DIR}/ethercat-debian13-<run-id>.qcow2` pair | apt | EtherCAT runtime VM |
| debian13-rtbase | debian13 | pinned Debian 13 release cloud image | apt | EtherCAT bake source VM |
| rocky8-epics-dev | rocky8 | download.rockylinux.org | dnf | EPICS source-build host |
| debian12-epics-dev | debian12 | cloud.debian.org/images/cloud/bookworm/latest | apt | EPICS source-build host |
| debian13-epics-dev | debian13 | cloud.debian.org/images/cloud/trixie/daily | apt | EPICS source-build host |
| rocky10-epics-dev | rocky10 | download.rockylinux.org | dnf | EPICS source-build host |
| ubuntu24-epics-dev | ubuntu24 | cloud-images.ubuntu.com/noble/current | apt | EPICS source-build host |
| ubuntu26-epics-dev | ubuntu26 | cloud-images.ubuntu.com/resolute/current | apt | EPICS source-build host |
| rocky8-archiver-dev | rocky8 | download.rockylinux.org | dnf | Archiver source-build host |
| debian13-archiver-dev | debian13 | cloud.debian.org/images/cloud/trixie/daily | apt | Archiver source-build host |

The `*-iocrunner` and `*-iocrunner-nfs` variants boot from images
produced by section 12. The default `DEFAULT_OS_TYPES` excludes them
from `make all`, regardless of whether their golden images exist.
Provision them through their individual targets after baking.
They share the base OS variant's cloud-init template and boot firmware.

The `debian13-ethercat` variant boots from the EtherCAT golden image.
The `debian13-rtbase` selector is a bake input, not the final EtherCAT
runtime host.

The `*-epics-dev` variants boot plain cloud images (no golden bake) and
exist to give EPICS from-source builds dedicated hosts. They are
excluded from `make all`.

The `*-archiver-dev` variants also boot plain cloud images and are excluded
from `make all`. They provide the OS and SSH baseline for Archiver source
builds; application installation is a separate step.

OS-specific differences are isolated to `templates/user-data.*` and `bin/create_vm.bash`:

| Concern           | Rocky 8.10            | Debian 13                          |
|-------------------|-----------------------|------------------------------------|
| Admin group       | `wheel`               | `sudo`                             |
| OpenSSL headers   | `openssl-devel`       | `libssl-dev`                       |
| Boot firmware     | BIOS                  | UEFI (`--boot uefi`, requires OVMF)|
| Image filename    | `...Base.latest...`   | `...-daily.qcow2`                  |

### Locale baseline

Every supported plain cloud-init guest provides the `en_US.UTF-8` locale before
hand-off. The Debian 13, Ubuntu 24, and Ubuntu 26 templates install `locales`,
activate and generate `en_US.UTF-8`, and set `LANG=en_US.UTF-8`. Rocky 8 and
Rocky 10 base images already provide the locale, so their user-data templates
do not add locale setup.

---

## 8. Network

All VMs use the libvirt `lab` network with static IP assignment via
DHCP reservation. IPs are derived deterministically from the OS type and
the instance label. New addressed VMs receive a locally administered
unicast MAC derived from their complete VM name, including the prefix and
any run ID. The `02` first byte is followed by the first five bytes of the
name's SHA-256 digest. Existing domains retain the MAC read from their
interface on the configured network.

`bin/vm_network.bash` owns MAC generation and DHCP reservation operations.
New reservations contain MAC and IP only; no DHCP name is configured.
Registration checks both live and persistent reservations before changing
either, rejecting an IP held by another MAC or a MAC held at another IP.
Existing named reservations are eligible for migration or removal only
when their MAC, IP and name identify the selected VM. An unnamed entry
requires the selected VM's MAC and IP to agree.

A DHCP lease outlives the reservation that produced it, and the network does
not hand a leased address to another MAC before the lease expires (one hour
on the lab network). Before a new domain with a static address creates its
disk, seed or reservation, the provisioner reads the network's active leases.
A lease for that address held by another MAC stops the run. When that MAC
still holds a live reservation, the run reports a VM in use, because its lease
keeps renewing; otherwise it reports the holding MAC and the lease expiry as
the retry point. A lease held by the new domain's own MAC, or no lease, does
not stop the run. A failed lease query, or a failed reservation read for a
foreign lease, also stops the run before anything is created.

**IP Base Addresses:**

Each addressed (vacuum, species) pair owns one base address; the `main`
instance sits exactly on the base. The `*_IP_BASE` constants live in
`bin/create_vm.bash` and are pairwise distinct, all below the .160 floor
of the hashed window.

| Vacuum    | bare | epics-dev | iocrunner | iocrunner-nfs | ethercat | rtbase | archiver-dev |
|-----------|------|-----------|-----------|---------------|----------|--------|--------------|
| Debian 13 | .10  | .20       | .50       | .55           | .70      | .80    | .60          |
| Debian 12 | .15  | .45       | —         | —             | —        | —      | —            |
| Ubuntu 26 | .25  | .30       | —         | —             | —        | —      | —            |
| Ubuntu 24 | .35  | .40       | —         | —             | —        | —      | —            |
| Rocky 8   | .100 | .120      | .150      | .155          | —        | —      | .140         |
| Rocky 10  | .110 | .130      | —         | —             | —        | —      | —            |

The operator definition assigns more pairs than are addressed; a pair
gains a base address when work first builds it.

Instance labels other than `main` and `dhcp` are mapped to the
160-254 range via a deterministic hash. The hash is taken over the OS type
and the instance label together, not over the label alone, so
the same label on two OS types yields two different addresses
and two different MACs. The range holds 95 slots, so distinct pairs can
still collide; the address is checked against the network's existing
reservations before registration and a collision is reported with the
holding MAC. The MAC digest is independent of this 95-slot address hash;
different VM identities sharing an address are rejected rather than sharing
its MAC. `NODE_ID=dhcp` bypasses static assignment and uses DHCP.

```
Host
  └── libvirt lab network (virbr-lab, 192.168.123.0/24, NAT)
        ├── lab-debian13-main                   192.168.123.10
        ├── lab-debian12-main                   192.168.123.15
        ├── lab-debian13-epics-dev-main         192.168.123.20
        ├── lab-ubuntu26-main                   192.168.123.25
        ├── lab-ubuntu26-epics-dev-main         192.168.123.30
        ├── lab-ubuntu24-main                   192.168.123.35
        ├── lab-ubuntu24-epics-dev-main         192.168.123.40
        ├── lab-debian12-epics-dev-main         192.168.123.45
        ├── lab-debian13-iocrunner-main         192.168.123.50
        ├── lab-debian13-iocrunner-nfs-main     192.168.123.55
        ├── lab-debian13-archiver-dev-main      192.168.123.60
        ├── lab-debian13-ethercat-main          192.168.123.70
        ├── lab-debian13-rtbase-main            192.168.123.80
        ├── lab-rocky8-main                     192.168.123.100
        ├── lab-rocky10-main                    192.168.123.110
        ├── lab-rocky8-epics-dev-main           192.168.123.120
        ├── lab-rocky10-epics-dev-main          192.168.123.130
        ├── lab-rocky8-archiver-dev-main        192.168.123.140
        ├── lab-rocky8-iocrunner-main           192.168.123.150
        └── lab-rocky8-iocrunner-nfs-main       192.168.123.155
```

The legacy MAC scheme uses the fixed prefix `52:54:00:01` with the
OS base and instance offset, or with 160 and the address hash. This
scheme remains recognizable for named orphan reservations. Existing
domains are managed using their actual interface MAC instead of
recomputing it with the new name-based scheme.

---

## 9. Test Environment Matrix

Default OS types (built by `make all`):

| Vacuum    | Main instance         | Address |
|-----------|-----------------------|---------|
| Debian 13 | `lab-debian13-main`   | .10     |
| Rocky 8   | `lab-rocky8-main`     | .100    |

Pre-baked IOC runner variants (require section 12 bake first):

| Flavor        | Debian 13                              | Rocky 8                              |
|---------------|----------------------------------------|--------------------------------------|
| iocrunner     | `lab-debian13-iocrunner-main` .50      | `lab-rocky8-iocrunner-main` .150     |
| iocrunner-nfs | `lab-debian13-iocrunner-nfs-main` .55  | `lab-rocky8-iocrunner-nfs-main` .155 |

---

## 10. VM Resources

| Resource | Value           |
|----------|-----------------|
| RAM      | 4096 MB (`-m`)  |
| vCPUs    | 2               |
| Disk     | 20 GiB by default (qcow2, `-z`) |
| Graphics | none (headless)  |
| Network  | virtio           |

---

## 11. Hand-off

A node is ready for downstream use once it reports `Domain running` /
`SSH ready` / `cloud-init done`. The static IP allocation defined in
section 8 is the contract between this layer and downstream tools.

| Layer | Tool | Source |
|---|---|---|
| OS baseline (this repo) | `cloud-provision` | this repository |
| Software deployment | `ansible-provision` | https://github.com/jeonghanlee/ansible-provision |

The canonical seam contract — responsibility boundary, cross-repo naming
contract, and consumer register — is `ansible-provision/docs/SEAM.md`.

`bin/generate_ansible_inventory.bash` carries the actual VM name and resolved
address into Ansible. It maps the cloud OS selector and species to the
required direct groups. `ansible-provision/inventory/lab.ini` contains no
host rows; it supplies only stable parent-child group relationships, and its
directory supplies the retained group variables.

Ordinary and consumer VM operators generate a temporary host inventory from
`create_vm.bash -s` output. The ioc-runner bake, EtherCAT bake, and EPICS-env
build create and remove their temporary host inventories automatically. Every
Ansible call receives both the maintained group source and the generated host
source.

**Pre-baked variants.** `rocky8-iocrunner` and `debian13-iocrunner`
boot from a golden image that already contains the
`ansible-provision` `iocrunner` species assembly output — the `iocrunner-nfs` flavor adds the `nfs_sim` operator (see
section 12). The runtime ansible step is therefore skipped at first
boot, trading a periodic re-bake against fast, reproducible
software-ready VMs for `epics-ioc-runner` integration tests.

---

## 12. IOC Runner Bake Pipeline

The `epics-ioc-runner` project consumes this repository as its test
substrate. To shorten the feedback loop, `bin/bake_iocrunner_image.bash`
produces an independent golden qcow2 per OS that already contains the full
software stack, so iocrunner integration tests boot directly into a
ready-to-use environment.

```
[ bin/bake_iocrunner_image.bash -o <os> ]
     |
     | 1. create_vm.bash -o <os> -n build -R with the shared run ID;
     |    refresh the resolved address's stored key before SSH readiness
     |
     | 2. resolve the build VM address and call the
     |    shared inventory generator for the run-specific host
     |
     | 3. resolve the source image from the source-disk creation record and
     |    stamp the manifest header
     |
     | 4. ansible-playbook playbooks/species/<flavor>.yml
     |    (iocrunner, or iocrunner_nfs with -f iocrunner-nfs)
     |
     | 5. append pip provenance
     |
     | 6. validate /etc/iocrunner-bake.manifest inside the VM, then extract
     |    it as the sidecar
     |
     | 7. stream proxy_contract.bash to privileged Bash in seal mode
     |
     | 8. stop through create_vm.bash -S, confirm the exact stopped domain
     |    and disk, copy to a unique pair, and publish
     |
     | Cleanup build VM (or keep with -k)
     |
     V
${IMAGE_DIR}/iocrunner-<platform>-<run-id>.qcow2  →  base image of <platform>-iocrunner variant
```

| Step | Tool | Purpose |
|------|------|---------|
| 1 | `create_vm.bash -R`, `ssh-keygen` | Boot a run-specific build VM and independent disk; remove the resolved address's stored key before the first SSH readiness probe |
| 2 | `create_vm.bash -s`, `generate_ansible_inventory.bash` | Resolve the build VM address and generate its temporary Ansible inventory entry |
| 3 | `qemu-img`, `sha256sum` | Record the selected source-image filename and digest |
| 4 | `ansible-playbook` | Apply the species assembly of the selected flavor in one invocation; its EPICS operators install the EPICS OS build dependencies defined in `configure/epics-packages` (guarded by `make check-epics-packages`) |
| 5 | remote privileged Bash | Append `pip3 freeze` provenance |
| 6 | `validate_iocrunner_bake.bash` | Validate the manifest before any sidecar extraction or image publication |
| 7 | `proxy_contract.bash seal` | Preflight and remove the exact applicable proxy set, clean cloud-init state and selected logs, and verify the value-free clean state |
| 8 | `create_vm.bash -S`, `virsh`, `qemu-img`, `mv` | Stop the sealed VM, confirm its exact domain and disk, and publish an independent image with its creation record |
| Cleanup | `create_vm.bash -c` | Tear down the build VM unless `-k` keeps it for explicit follow-up checks |

**Inputs.**

| Variable                  | Default                  | Override                          |
|---------------------------|--------------------------|-----------------------------------|
| `IMAGE_DIR`               | `~/libvirt/images`       | `-d` flag                         |
| `ANSIBLE_PROVISION_DIR`   | `${SC_TOP}/../ansible-provision` | `-a` flag or env var      |
| `OS_TYPE`                 | (required)               | `-o rocky8` / `-o debian13`       |

The bake script never mutates the upstream cloud base image. The output is an independent copy with a unique name, manifest sidecar, and creation record. Re-running the bake creates a new pair; an existing image is never overwritten.

The EtherCAT bake uses the same streamed stdin terminal seal and state binding after it
extracts and validates its manifest sidecar. In both callers, seal is the last
guest command. The only following operations are the exact VM stop, shut-off
confirmation, exact source-disk check, and pair publication. A failed seal,
later guest command, state mismatch, stop failure, or disk mismatch prevents
publication.

The maintained Ansible inventory supplies group relationships and group
variables. The shared generator adds the run-specific host and resolved address
through a temporary second inventory source, assigning it to its vacuum
group and to `iocrunner` (or `iocrunner_nfs` for the `-f iocrunner-nfs`
flavor). Every bake play receives both inventory sources, and
the temporary source is removed when the bake exits. The EtherCAT bake follows
the same contract with `rtbase`; the EPICS-env runner generates one
host source per selected VM and limits the play to the `epics_dev` group.

**Provenance manifest.** Each IOC runner bake writes
`/etc/iocrunner-bake.manifest` inside the build VM and, after validation,
publishes it as the `.manifest` sidecar beside the unique image. The
creation record beside the image carries the image name, kind, platform,
run ID, and source image. The manifest contains exactly one header, schema, bake date, OS selector,
repository identity for `cloud-provision` and `ansible-provision`, EPICS
selectors, observed base image identity, five application records, and
one or more `pip3` records. Application records use:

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

Allowed application states are `clean-tagged`, `clean-untagged`, and
`dirty`. Final release acceptance requires clean 40-hex repository
identities; dirty suffixes are permitted only for preliminary bakes.

**Validation boundary.** `bin/validate_iocrunner_bake.bash` is the single
validator for IOC runner bake outputs. It rejects malformed, duplicate,
missing, unknown, `(live)`, commit-mismatch, dirty-state-mismatch, and
installed-runner-mismatch records. Direct manifest mutations are parser
coverage only; promotion evidence comes from the public bake script
calling the real validator before publication.

**Runtime comparison matrix.**

| Manifest record | Runtime comparison | Acceptance rule |
|---|---|---|
| `base_image` | Source image filename and SHA-256 recorded from the source disk pair | Filename and digest are observed, not inferred from OS selector |
| `app_con` | Build-time source record | Exactly one valid record is required |
| `app_procserv` | Build-time source record | Exactly one valid record is required |
| `app_conserver` | Build-time source record | Exactly one valid record is required |
| `app_epics` | Retained distribution or source Git checkout, or the explicit checkout argument | Allowlisted repository URL, commit, dirty state, and tag match the record |
| `app_ioc_runner` | Retained runner checkout and installed `ioc-runner -V` | Repository identity matches the checkout and installed short hash |
| `pip3` | In-image `pip3 freeze` output | One or more non-empty package lines are required |

The build-time records cover tools whose source trees are removed after
installation. Retained-source records are checked against the live checkout
that remains in the image.

**Effective EPICS input.** A prepared ansible-provision checkout provides
`roles/epics_release/defaults/main.yml` and
`playbooks/queries/epics_release.yml` together. The bake invokes the real
controller query after generating runtime inventory and before package/build
work, using the same ordered inventories and selected host as its distribution
species. Its exact five-key JSON result selects the header release and retained
checkout. Frozen extra variables pass the same release as `epics_env_version`
and `epics_env_tag`, together with the selected repository/path. A source and
inventory fingerprint refuses changed inputs before assembly. `-r` remains the
IOC runner pin; Base selection is unchanged.

Known legacy layouts support their literal default only; an explicit EPICS
selector requires preparation. A malformed common definition or a partial new
layout is an error and never causes fallback. Checks that can use available
layout data run before VM creation; host-dependent resolution follows runtime
inventory creation. Historical bake headers are not rewritten by standalone
role application, and an absent manifest cannot establish recorded provenance.

The controller requires `ansible-inventory` and `jq` as well as
`ansible-playbook`. Query output must be a fresh, regular, owner-held mode-0600
file. Private inputs and results remain below `work/tmp/iocrunner-bake.*` for
inspection; the temporary inventory argument is removed on exit.

**Consumption.** The baked image is selected by the
`<os>-iocrunner`, `<os>-iocrunner-nfs`, or `debian13-ethercat` branch of
`bin/create_vm.bash`, which
accepts only the newest image whose creation record matches its name:

```
Error: no valid iocrunner image found for rocky8 in .../images
Hint: run bin/bake_iocrunner_image.bash to build it first.
```

`make all` and `make status` / `make stop` iterate over
`DEFAULT_OS_TYPES` (which excludes the iocrunner variants), so a
missing golden image never breaks the default workflow. `make clean`
iterates over the full `OS_TYPES` list and is safe on missing
domains.

## 13. VM Readiness Contract

`bin/create_vm.bash` gates every readiness decision on one SSH contract,
defined once as `SSH_USER`, `SSH_PROBE_OPTIONS`, and `ssh_probe`. The status
path (`-s`), the provisioning wait, and the `cloud-init` poll all go through
it, so the four paths cannot drift apart.

**Readiness means a non-interactive, key-only login as `vmadmin` that reaches
remote command execution.** It is not transport availability: a host whose
port 22 answers but whose key is not authorized is not ready. It is not a
broader operator-readiness condition either; nothing beyond running a remote
command is asserted.

Two option choices carry that meaning.

| Option | What it decides |
| --- | --- |
| `BatchMode=yes` | Removes password and keyboard-interactive authentication, so a probe can pass only with a usable key and never blocks on a prompt. |
| `StrictHostKeyChecking=accept-new` | Automatically records a previously unknown host key and rejects a changed stored key. |

That second limit produces a third outcome the contract names explicitly. VMs
reuse deterministic addresses, so an existing domain whose guest keys changed,
or an address whose stored key the provisioner did not refresh, makes every
probe fail. This is not "not ready yet" and waiting will not resolve it, so
`ssh_probe` returns a distinct code for it, `wait_for_ssh` stops instead of
spending its budget, and the operator is given the `ssh-keygen -R` repair for
that address.

A new domain generates new host keys, so a key stored for its address can
only belong to a removed VM. When the provisioner creates a new domain, it
removes only that address's stored key before the first SSH readiness probe,
without any option; the normal first-contact behavior then accepts the new
key. Existing domains keep the rejection: a stopped restart refreshes the key
only when provisioning-only `-R` is given, and running reuse does not probe
SSH but also refreshes under `-R`. IOC and EtherCAT bake pass `-R` so a
reused build VM is covered as well. A missing `~/.ssh/known_hosts` needs no
removal; a removal failure stops the operation. Refresh runs on a temporary
copy and preserves other addresses on comma-separated host lists. Matching shared patterns, non-regular
files and symlinks are refused without replacing the original file. Status,
stop and cleanup reject `-R`. Without it, changed
keys retain the rejection and repair behavior above. Bake step 2 resolves the
address and generates inventory without another host-key refresh.

### Wait policy

Readiness and shutdown use one set of positive integer environment settings.
The defaults come from measured Rocky 8 and Debian 13 behavior, and an operator
may override one or more values for a single execution without changing the
readiness or lifecycle semantics.

| Path | Attempts | Interval | Additional bound | Default behavior |
| --- | --- | --- | --- | --- |
| DHCP IP discovery | `VM_WAIT_IP_ATTEMPTS=6` | `VM_WAIT_IP_INTERVAL_SECONDS=10` | none | Six polls with five sleeps, up to 50 seconds between the first and final polls |
| SSH readiness | `VM_WAIT_SSH_ATTEMPTS=6` | `VM_WAIT_SSH_INTERVAL_SECONDS=10` | `VM_WAIT_SSH_CONNECT_TIMEOUT_SECONDS=5` | Six probes with five sleeps; each probe may also spend up to 5 seconds connecting |
| `cloud-init` completion | `VM_WAIT_CLOUD_INIT_ATTEMPTS=61` | `VM_WAIT_CLOUD_INIT_INTERVAL_SECONDS=30` | none | Sixty-one polls with sixty sleeps, 30 minutes between the first and final polls |
| Domain shutdown | `VM_WAIT_SHUTDOWN_ATTEMPTS=12` | `VM_WAIT_SHUTDOWN_INTERVAL_SECONDS=5` | none | Twelve polls after the ACPI request, up to 60 seconds |

Static-address nodes skip DHCP IP discovery and begin with the SSH probe. A
changed SSH host key remains an immediate failure and does not spend the SSH
budget. All settings reject zero, negative, and non-integer values.

The ioc-runner bake exports its run identity and calls the same
`create_vm.bash -S` path at publication step 8. It therefore uses the same
60-second shutdown default and the same execution-time overrides as an
ordinary public stop.

### Connection multiplexing is refused

Two further options are set, and they are not about what readiness means. They
refuse OpenSSH connection multiplexing outright.

| Option | What it decides |
| --- | --- |
| `ControlPath=none` | This connection uses no shared master socket, whatever the operator's `ssh_config` offers. |
| `ControlMaster=no` | This connection does not become a master for the calls that follow it. |

Both are needed. `ControlPath=none` only declines to join; without
`ControlMaster=no` a call can still open a socket the next caller inherits.

The reason is the same address reuse that produces the changed-host-key case
above. An operator `ssh_config` that enables multiplexing under `Host *`
typically names the socket after the connection target, so the name survives
the VM. A previous run leaves a master alive for its persist window; the VM at
that address is destroyed and recreated; the next run's first `ssh` finds that
master still listening with a dead connection behind it. The master accepts the
request and then fails mid-request, `ssh` falls back to a direct connection —
and returns with `O_NONBLOCK` set on the caller's stdin, which it never clears.

That flag is inherited by everything the script runs afterwards. Ansible
refuses to start on non-blocking standard streams, so an SSH call at a bake's
step 2 or 3 fails the playbook at step 4, with nothing in the failure naming
the SSH call that caused it. Refusing multiplexing is what keeps the fault from
crossing between steps; a master that is healthy, absent, or refused does not
produce it, so the refusal is aimed at exactly the accepts-then-breaks case.

The refusal is not confined to the probe. Both bake scripts define the same two
options once at the top of the file and pass them at every `ssh` call site, so
every connection this repository makes to a lab VM carries them. Three
files therefore state the same decision, which is the price of keeping each
script self-contained; lifting it into a shared definition is tracked
separately. `ssh-keyscan` is deliberately not given these options: it takes no
`ssh_config` override, never opens a session channel, and has no multiplexing
code path.

## 14. Libvirt Lifecycle Policy

Four public actions read or change domain state. They are stated as one table
because the failure this policy exists to prevent is the four drifting apart
without anyone noticing; a divergence shows up here as a row that no longer
matches.

| Domain state | `-s` status | provision (default) | `-S` stop | `-c` cleanup |
| --- | --- | --- | --- | --- |
| `running` | reports IP, SSH, `cloud-init` | prints the summary and exits 0, idempotent | ACPI shutdown, polls until off | removes DHCP first, then destroys, undefines, removes disk and seed |
| `shut off` | reports the state, hints `virsh start`, exits 1 | starts and waits for readiness | reports already off, exits 0 | same as above; failed destroy is accepted after confirming already stopped |
| `not defined` | reports the state, hints provision, exits 1 | provisions from scratch | reports not defined, exits 0 | same as above; failed virsh steps are accepted after confirming absence |
| unexpected (`paused`, `crashed`, `pmsuspended`) | reports the state, hints cleanup, exits 1 | reports the state, hints cleanup, exits 1 | reports the state, hints cleanup, exits 1 | attempts removal regardless of state |
| `unavailable` (libvirt did not answer) | reports it and says the domain was not checked, exits 1 | refuses before creating anything, exits 1 | reports it and exits 1 | stops if DHCP cleanup fails, preserving resources; otherwise attempts removal |

Three rules explain the table.

**An unexpected state is not resolved by waiting.** Every action that reads or
starts refuses and points at cleanup, because cleanup is the way back. Cleanup
itself proceeds for the same reason.

**`unavailable` is not `not defined`.** `virsh domstate` fails identically when
the domain is absent and when libvirt cannot be reached, so `get_domain_state`
asks the connection separately. Reporting an outage as absence would tell the
operator to provision a VM that may already exist, and would let a stop exit 0
for a question nobody answered. The distinction stops at reporting: nothing
retries or reconnects, because that would be a wait budget, which is tracked
separately.

**Cleanup has no state precheck.** Its contract is idempotent
removal, and the end state is the same from every starting state. A pre-check
would race — the domain can change between the check and the command — and would
buy nothing. DHCP reservations are removed before the domain or its files.
If DHCP lookup or deletion fails, cleanup returns 1 and preserves the domain,
disk pair and seed so a retry can still read the actual interface MAC.
After DHCP cleanup succeeds, cleanup attempts destroy and undefine in order.
A failed destroy is tolerated only when the domain reports `shut off` or a
successful full domain listing proves it absent. A failed undefine is tolerated
only when a successful full listing proves absence. Any other failure returns
1 before removing the disk pair or seed; a destroy failure also stops before
undefine. These checks follow failed commands, rather than predicting their
outcomes. DHCP reservations already removed are not restored after a later
teardown failure.

## 15. Image Selection

A new VM selects one base image after existing-domain dispatch and before
creating its disk. The creation header prints that selected image.
Status, stop, cleanup, running reuse and stopped restart operate on the VM's
identity and independent disk; they do not select or require a retained golden
image. Status reports domain, IP, SSH and cloud-init readiness without a
base-image line. A missing or invalid golden image pair still blocks creation
of a new consumer VM.

What matters operationally is not the file name but whether the image can be
obtained again. Three classes follow from that.

| Class | Meaning | Types |
| --- | --- | --- |
| upstream, moving | A "latest" or "current" upstream path. Re-fetched on demand; its contents change over time. | The six bare vacua, six `*-epics-dev` build hosts, and two `*-archiver-dev` build hosts |
| upstream, pinned | A dated upstream release at a fixed URL. Re-fetchable and stable. | `debian13-rtbase` |
| baked locally, not downloadable | Produced by `bin/bake_*_image.bash` on this host. There is no URL; losing it costs a full bake. | `rocky8-iocrunner`, `debian13-iocrunner`, `rocky8-iocrunner-nfs`, `debian13-iocrunner-nfs`, `debian13-ethercat` |

Two consequences are load-bearing.

**The provisioner never deletes a base image.** A failed inspection reports the
reason and stops; it does not remove the file. For a locally baked golden a
delete would destroy work that cannot be fetched back, and for a downloadable
one the subsequent `curl -f -L -o` overwrites the target anyway, so the delete
was never buying anything. The inspection uses `qemu-img info --force-share`,
matching the bake: without that flag an image a running consumer holds is
refused rather than described, which says nothing about the image being bad.

**A bake output and a consumer input are one valid pair.**
`bin/image_workflow.bash` composes the image name from kind, platform, and run
ID. The consumer type selects the newest pair whose creation record agrees with
the name, kind, and platform.

Two types may share one image — `rocky8` and `rocky8-epics-dev` select the same
Rocky 8 base, as does every vacuum with its `-epics-dev` counterpart. That is
intended: the EPICS build hosts are the same base with a different build
applied on top.

## 16. Image Pair and Selection Rules

Every produced golden image is an independent qcow2 file. Its name has the form
`<kind>-<platform>-<run-id>.qcow2`, where the run ID is a UTC timestamp followed
by a 12-character hash. The image has two sidecars: `.manifest` for bake
provenance and `.creation-record` for image identity.

Ordinary runtime VM disks are also independent qcow2 copies, but retain the
stable `${VM_PREFIX}-${OS_TYPE}-${NODE_ID}.qcow2` name required by lifecycle
selectors. `create_vm.bash` sets each copied VM disk's virtual capacity from
`-z` (default: 20 GiB) before first boot. Their creation record carries the generated run ID
for provenance; they are not selected by the golden image pair resolver.

`bin/image_workflow.bash` is the single implementation of naming, copying,
record writing, pair validation, and no-backing inspection. Both bake entry
points call its copy function. `create_vm.bash` calls its selector and accepts
only the newest valid image and creation-record pair.

### The rules that make it work

**The pair is a real file and record, never a symlink.** Pair validation rejects
either symlink, requires the record name to equal the image basename, and checks
the kind, platform, and run ID. A missing or mismatched record is ignored.

**The image name is unique per run.** A second bake creates a second pair and
does not overwrite an existing image. The current consumer selector chooses the
newest valid pair by the lexicographic run ID.

### Not covered here

Upstream base images are excluded deliberately. They are re-fetchable inputs and
their identity remains their source filename and qemu image inspection. Disk and
time costs of independent copies remain outside this design.
