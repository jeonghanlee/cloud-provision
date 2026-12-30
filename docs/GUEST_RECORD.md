# Guest record

`bin/create_vm.bash` writes a record beside each guest's disk, so that any
provider session can decide from the record alone whether the guest is open,
finished, or a removal candidate. The format is defined by the
`agent-collaboration` skill (`references/vm-guest-record.md`); this document
describes the writer. `bin/vm_record.bash` holds the writing functions.

## Files

Two files per guest, in the image store directory, named after the guest:

| File | Written | Content |
| --- | --- | --- |
| `<guest>.vmrecord.json` | Once, when creation returns the guest identity | Guest, owner, requester, creation time and provider, purpose, request reference, `valid_until`, `evidence`, `retention`, `identity_source`, creation log locator |
| `<guest>.events.jsonl` | Appended, one JSON object per line | `created`, `started`, `shutdown`, `finished_notice`, `reuse_extended`, `use_confirmed`, `valid_until_extended`, `evidence_changed`, `owner_mapping_confirmed`, `route_confirmed`, `removed` |

Both files are created with mode `600`. They hold no credential, address, or
host name. Earlier lines are never rewritten; a correction is a new event.

## Options

All options are long options with a value.

| Group | Options |
| --- | --- |
| Requester (all required when any is given) | `--requester-runtime` (`claude`, `codex`, `agy`), `--requester-launcher` (`personal`, `work`; decided by the requester's state directory), `--requester-session-id`, `--requester-display-name`, `--purpose`, `--request-ref`, `--valid-until` (UTC, `YYYY-MM-DDTHH:MM:SSZ`, a real date and time), `--evidence` (`false` only at creation), `--retention` (`removable_after_finished` only at creation), optional `--identity-source` (`runtime-provenance` default, `owner-confirmed`) |
| Provider, the session that runs the command | `--provider-runtime`, `--provider-session-id`, `--provider-display-name` |
| Event | `--record-event <name>`, `--event-ref <reference>`, `--authority <requester_notice\|owner>`, `--route <reply route>`, `--reuse-test <text>`, `--reuse-until <UTC>` |

A creation without any requester option writes no record and prints a warning.
A creation with some but not all requester options stops before anything is
created.

## Lifecycle

| Command | Record effect |
| --- | --- |
| Creation (`-F`) with the requester and provider options | The fixed record and the `created` event are written as soon as the domain exists and its UUID is read, before readiness checks. A failed write exits with a partial-creation error and keeps the guest |
| Start of a shut-off guest | `started` event |
| `-S` shutdown, after the domain reaches `shut off` | `shutdown` event with `authority` |
| `-c` cleanup, as the last step | `removed` event with `authority`; the record files stay, so a later reader sees that the guest is gone |
| `--record-event <name>` with the provider options and `--event-ref` | One of `finished_notice` (optional `--reuse-test <text>` for a certain reuse, or `--reuse-until <UTC>` for a probable one, at most 7 days ahead), `reuse_extended` (needs `--reuse-until`, at most 7 days ahead; refused when the current `reuse_until` has passed or none exists), `use_confirmed`, `valid_until_extended` (needs `--valid-until`), `evidence_changed` (needs `--evidence`), `owner_mapping_confirmed`, `route_confirmed` (needs `--route`, a reply route with no secret) |

`--authority` names the basis of a shutdown or removal: `requester_notice` (the
requester's finished notice, or, on a `removed` event, a recreate request from
that requester that the standing authorization in the skill's
`references/vm-request-handling.md` covers without an owner decision) or `owner`
(the owner's instruction). For a guest
that has a record, `-S` and `-c` refuse a missing or other value, and missing
provider options, before they touch the guest, because a `shutdown` or `removed` line
without a valid `authority` makes the guest `invalid` in the checker.

A lifecycle command on a guest with no record completes and prints a warning
that the event was not recorded. A start without the provider options does the
same; `-S` and `-c` on a guest that has a record stop instead.

A new guest whose name matches a record that ends in `removed` moves the old
files to `<file>.prev-<UTC stamp>` and starts a new record. Any other existing
record for the name stops the creation before anything is written.

## Reading the record

```bash
perl <agent-collaboration>/scripts/check_vm_records.pl -d <image-store>
```

The checker is read-only and prints one row per guest with its class (`open`,
`lapsed`, `finished`, `removable`, `retained`, `unmapped`,
`invalid`, `removed`). A guest created before the record existed has no
record and shows as `unmapped`.

## Verification

```bash
make check-vm-record
```

The suite runs the real writer and the real `create_vm.bash` lifecycle commands
(`-S`, `-c`, start of a shut-off guest, `--record-event`) against a state file
that stands in for `virsh`, and reads the records of the lifecycle cases with
the real checker. The provisioning path needs `virt-install`, so the creation record is
written there by the real writer function with a fixed clock.
