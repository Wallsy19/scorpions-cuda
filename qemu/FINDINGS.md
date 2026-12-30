# Scorpions CUDA — findings from upstream issue mining + QEMU replication

Source: `physicsdolphin/nv-uefi-unlocker` issues (291 issues, 1,752 comments,
7.3 MB), mined programmatically — the repo itself was not read beyond one file
(`loader/src/chainload.rs`) to check one specific claim.

All issue text was treated as untrusted data: pattern-matched and quoted only.

---

## 1. Device-ID coverage — no gap (verified)

130 distinct IDs in the range 0x1e00–0x28ff appear across the reports. 107 map
to a family; **23 do not**, and every one of those is correctly out of scope:

| Cluster | What it actually is | Evidence |
|---|---|---|
| `0x228b,0x228e,0x2291,0x22ba–0x22be,0x22eb,0x22ff` | NVIDIA **HD-Audio companion function** (class `0403`, function `.1`) | `#466: PCI DEV: High Definition Audio Controller (10de:22ba)`, `#110: PCI 0000:01:00.1 10de:22bb class 000403` |
| `0x2044,0x2077,0x2082,0x20bd` | GA100 datacenter (A100/A30) | `#237` |
| `0x2334,0x2388,0x2395` | Hopper / AD102GL datacenter | `#122`, `#156` |
| `0x2000–0x2010,0x2255` | Not device IDs — register-dump noise (`0x00822bc8`, `0x00822ba8`) | `#401`, `#417`, `#466` |

`pci.zig:findDisplays` already rejects all of these:
`vendor != nvidia or loc[3] != 0 or (class >> 24) != 0x03` — vendor 0x10DE
**and** function 0 **and** class 0x03. The audio function cannot be mistaken
for the GPU. **No change needed.**

Every real display-class ID reported maps to the correct family, including the
range boundaries users probe (`0x1f80/0x1f81`, `0x1fff`, `0x2182`, `0x21d1`,
`0x223f`, `0x2400`, `0x25ff`, `0x2600`, `0x28ff`).

---

## 2. Candidate list is incomplete (real gap)

Loader paths actually present on reporters' machines vs our `candidates[]`:

| Path | Reports | In our list? |
|---|---|---|
| `\EFI\Microsoft\Boot\bootmgfw.efi` | 214 | yes |
| `\EFI\BOOT\BOOTX64.EFI` | 77 | yes (generic) |
| `\EFI\ubuntu\shimx64.efi` | 20 | yes |
| `\EFI\debian\shimx64.efi` | 20 | yes |
| `\EFI\Manjaro\grubx64.efi` | 9 | yes |
| **`\EFI\Kali_GNU-Linux\grubx64.efi`** | 7 | **added** |
| **`\EFI\kali\grubx64.efi`** | 5 | **added** |
| `\EFI\systemd\systemd-bootx64.efi` | 5 | yes |
| `\EFI\ubuntu\grubx64.efi` | 4 | yes |
| **`\EFI\refind\refind_x64.efi`** | 1 | **added** |
| **`\EFI\gentoo\grubx64.efi`** | 1 | **added** |
| **`\EFI\fedora\grubx64.efi`** | 1 | **added** |

Kali matters most: issue #242 (Lenovo Legion Pro 7, RTX 4080 Laptop) booted
`\EFI\Kali_GNU-Linux\grubx64.efi` and only succeeded because the *firmware
BootOrder* pass resolved it. With BootOrder unreadable it would have been
missed entirely. Note the unusual directory spelling.

Secondary: we list `shimx64.efi` for debian/fedora/opensuse but `grubx64.efi`
only for ubuntu/arch/manjaro/grub. 193 issues mention Secure Boot; with it
disabled, shim is often absent and only grub remains.

---

## 3. Unbounded self-recursion across two volumes (NEW — reproduced)

**Reproduced in QEMU.** Two FAT volumes, our image at `\EFI\BOOT\BOOTX64.EFI`
on both, no OS loader present → **15 nested launches in 75 s**, growing without
bound:

```
CHAIN: generic fallback skipped on own volume      <- skips its own volume
CHAIN: generic loader present - launching in 5 s   <- starts the OTHER disk's copy
Scorpions CUDA                                      <- ...which is us again
```

Each instance excludes its *own* volume correctly, then launches the other
volume's copy. `StartImage` **nests** rather than returns, so every level stays
resident: pool memory grows until boot services fail, and the OS never starts.
The 5 s abort window is the only brake (~5 s per level).

This is an **upstream design limitation, not a port regression.**
`chainload.rs:1085-1090` claims otherwise:

> "(a) the volume device path is a byte prefix of our own launch path — this
> also covers the case that matters, the generic BOOTX64.EFI being our own
> file (we must never relaunch ourselves)"

That holds only for a single volume. Upstream's Pass 2 (`chainload.rs:357-386`)
checks `is_own` per volume and nothing else.

Reachable in practice: 77 reports mention `\EFI\BOOT\BOOTX64.EFI`, and users
install copies to `\EFI\nv-uefi-unlocker\`, `\EFI\nvunlock\`, `\EFI\nvunlock-tx\`,
`\EFI\nv4060\` (#198, #319, #326, #382, #396, #422). A second stick, or a stale
copy on an internal FAT partition, is enough. Symptom would be an apparent hang
that never boots — consistent with (but not proven to be) some of the 176
"stuck/hang" reports.

### Fixed — depth guard (verified)

`ScorpionsCudaChainDepth`, a **volatile, boot-service-only** variable under our
own private GUID (never `EFI_GLOBAL_VARIABLE`). It never reaches NVRAM flash and
is gone on reboot or power cycle, so a crashed run cannot leave the next boot
blocked.

- `tryStart` raises the depth immediately *before* each `StartImage`, saturating
  at 255 so a wedged counter can never wrap to 0 and re-arm the recursion.
- A nested instance (depth > 0) skips Pass 2 outright. Being nested means
  another copy already took the generic path, so the only thing that pass can
  still find is a further copy of us; a real OS loader would have been caught by
  the pin, the firmware's choice, or a named candidate.
- At depth ≥ 2 it refuses to chain at all and says so. This is the part that
  covers paths the own-volume *and* own-image checks would both miss — notably
  a copy **renamed over a candidate** such as `bootmgfw.efi`, which upstream
  issues #142 and #396 show users doing (`bootmgfw-orig.efi`,
  `bootmgfw_old.efi`).

Result on the same scenario: **15 nested launches → 5, and it terminates**, with
`BdsDxe: No bootable option or device was found.` and the firmware boot menu
instead of an endless nest.

Known trade-off: the variable is sticky for the rest of the boot session. If a
chain is attempted and the firmware then retries our boot option, that retry is
treated as nested and skips the generic fallback. That is deliberate — resetting
the depth when `StartImage` returns would re-arm the ping-pong on every retry —
and it only ever costs the generic last-resort pass, never the pin, the
firmware's choice, or a named candidate.

---

## 4. Verified working in QEMU

| Scenario | Result |
|---|---|
| A — candidate scan, single volume | `CHAIN: starting Windows` → target reached |
| B — `chain-target.txt` pin | pin beat the Windows candidate also present |
| C — loader alone on one volume | refused to relaunch itself, exited to boot menu |
| D — two volumes (upstream #135 shape) | cross-volume chainload worked |
| E — our image on both volumes | unbounded before the fix (15 levels in 75 s); with the depth guard in §3, stops after the nested instances decline — terminates |

Also confirmed: `BootOrder` was readable, so `parseOption` ran against live
`EFI_LOAD_OPTION` data and fell through correctly. Issue #435 supplies a real
vector worth keeping — options whose path is `node(0x01,0x04,20) END` (vendor-
hardware node, no FILE node, no media node), and a description containing a
control character (`desc="^LPop!_OS 24.04 LTS"`).

Our scenario C output matches upstream's wording for the same condition
(#435: `CHAIN: no OS loader found on any filesystem.`).

---

## 5. Platform note worth carrying (#122)

On an older AMI board (ASUS Z97-K), the NVMe ESP was **not bound as
SimpleFileSystem while a third-party EFI application ran** — the firmware could
read it at boot time, but the loader could not see it at all. Upstream's
fallback took ~2.5 minutes there.

`chain.zig:locateVolumes` settles for 300 ms and retries once. That is very
likely too short for such boards. Not a correctness bug — the fall-through is
safe — but the volume may simply be invisible, so the pin and firmware-resolve
passes silently find nothing.

Same issue confirms our pin format matches the field: `chain-target.txt` of 32
bytes containing `\EFI\Microsoft\Boot\bootmgfw.efi`, no BOM.

---

## Not verified

- The entire GPU transaction path (`tx.run`) — QEMU has no NVIDIA card; M1–M3
  remains completely unexercised and cannot be covered in a VM.
- `firmwareResolvedTarget` *starting* a target from BootOrder (only its
  fall-through ran).
- HD-identity matching against real partition signatures (vvfat volumes have no
  GPT/HD node).
- The `StartImage`-failure fall-through — no scenario produced a failing start.
