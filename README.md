![Scorpions CUDA: LOCKED to UNLOCKED, for Turing, Ampere and Ada GPUs](logo/banner.png)

# Scorpions CUDA

> [!CAUTION]
> ### Do not build or use this program yet.
>
> This repository is public, but it is **not finished and not tested on real
> hardware.** Do not build it. Do not run it. Do not put it on a stick. Wait
> until I post the go-ahead here on this README.
>
> This class of program can do real harm if something is done wrong. It
> touches the card's protected firmware side, and a mistake there could be
> **permanent** — not something a restart clears. A bricked GPU does not
> come back.
>
> **[Scorpion's Rebar](https://github.com/Wallsy19/scorpions-rebar) is a
> separate program and is not affected by any of this.** It does not touch
> any protected firmware, and the one thing it changes on the card (the BAR
> window size) is forgotten when you restart. Rebar is safe to use; this is
> not, yet.

A UEFI pre-driver NVIDIA GPU unlocker, written in Zig, built to be chainloaded
by [Scorpion's Rebar](https://github.com/Wallsy19/scorpions-rebar).

Scorpions CUDA is a Zig rewrite of the CUDA cores program derived from
[physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker).
That project is GPL-2.0-only and so is this one. Keep the credit.

---

## Status — read this first

> ÔÜá´©Å **No build of this program has ever run on real NVIDIA hardware.**
> The whole write transaction is a first-draft port of upstream's Rust and
> has only been exercised by `zig build` and the QEMU chainload matrix
> (QEMU has no NVIDIA card; the stage bodies run against the mock-GPU
> synthetic card for orchestration coverage, but no real Falcon/SEC2
> silicon has ever been touched).
> The first boot on a real card is the first test. **Your GPU is at real
> risk the moment you create a per-stage arm file (`\arm-m1-detach.txt`
> and the later `\arm-m2-*.txt` / `\arm-m3-booter.txt` markers) or the
> legacy `\i_know_what_i_am_doing.txt` on an armed stick** — until then
> every safety gate holds and the write stages cannot run. Start with the
> mock-GPU shakedown and the four disarmed sanity boots in
> [How to test it on your own PC safely](#how-to-test-it-on-your-own-pc-safely)
> before you ever arm the stick.

| Stage | State |
|---|---|
| NVIDIA GPU discovery | **working** |
| Family mapping (TU10x / TU11x / GA102 / AD102) | **working** |
| Read-only register sample | **working** |
| Firmware asset-file presence checks | **working** |
| Safety gates (chip-id, device-ID whitelist, BDF pin, per-stage arm files, countdown) | **working** |
| Hash-verified assets (`\manifest.sha256`) | **working** |
| Dry-run mode (`\dry-run.txt`), log to stick (`\scorpions-cuda.log`) | **working** |
| Mock-GPU mode (`\mock-gpu.txt`) — synthetic card for no-hardware shakedown | **working, QEMU-verified** |
| Native sim harness (`zig build sim` + `zig build run-sim -- tu104-dryrun-m1`) | **working, `SIM EXIT: OK`** |
| Secondary Bus Reset fallback (`\tx-sbr-on-fail.txt`) — opt-in bridge reset if a stage fails and the GPU goes unresponsive | **working, untested on hardware** |
| **M1 — tx_detach (driver detach + exclusive claim)** | **ported, untested on hardware** |
| **M2 — tx_fwsec (FWSEC ignition + WPR2 scrubber)** | **ported, untested on hardware** |
| **M2 — tx_portal (Falcon IMEM/DMEM helpers)** | **ported, untested on hardware** |
| **M3 — tx_booter (SEC2 booter fire + verify)** | **ported, untested on hardware** |
| **M2-tensor — host selector profile (`\arm-m2-tensor.txt`)** | **ported, untested on hardware** |
| OS chainload | **working, tested in QEMU/OVMF** |

All four GPU write stages are ported from upstream Rust and compile clean.
None has been executed on real silicon yet, so the sequence is a first draft:
register addresses and poll budgets are preserved byte-for-byte from upstream,
but nothing about this build has been proved on a card. Three family-specific
post-fire paths are deferred: the TU11x four-gate verify branch, `flr_phase`,
`probe_post_console`, and the `\tx-tolerate-spin.txt` opt-in. The main
`booter_fire` + `verify_execution` path is complete without them.

Because every write stage sits behind the safety gates, nothing on your
card changes while the stick is disarmed. The fail-safe posture is about not
stranding you and not touching your disks — see
[Fail-safe design](#fail-safe-design).

### Pre-silicon audit

Before any hardware run, the current source has had an external code-quality
review pass against upstream that caught and fixed real blockers without
touching a card:

- **M3 asset filenames** — the orchestrator opened `\booter_<F>.bin`,
  `\gsp_boot_<F>.bin` and `\v67_<F>.bin`; the bundle actually has
  `\booter_load_<F>.bin`, `\gsp_boot_desc_<F>.bin` and
  `\v67-<F>-four-plm.bin` (trap 11: the v67 silent fallthrough meant M3
  would have "succeeded" without unlocking anything).
- **M3 fwimage buffer** — 256 KiB BSS vs ~29 MiB real firmware; bumped to
  48 MiB.
- **M3 radix DMA cap** — 512 KiB `RADIX_CAP` vs ~30.5 MiB needed for a
  tu10x fwimage; lifted to 64 MiB (upstream has no cap).
- **M2 small-WPR heap** — request was `0xF000` instead of `0xF0000` (10├ù
  too small); corrected against upstream.
- **Mock-GPU BAR0** — scratch was 1 MiB but live register offsets sit
  above it, so seeded FB/WPR2/fuse values never landed and any M2+ sim
  scenario would have failed before code ran.
- **Fail-open safety paths** — `cardlist`, `files`, `manifest`, `safety`
  and `dry_run` treated every file-read error as "absent", so a transient
  USB glitch could silently disable a safety layer. Replaced with explicit
  absent-vs-error distinction.
- Plus the FWSEC WPR2-cold precondition, the sim stdout garbling on
  redirect, the scrubber signature-DMEM bounds check, and several
  Zig 0.17.1 API drift spots.

Zero hardware runs. Details in the commit log from `c194977` onwards.

---

## How it fits together

Scorpion's Rebar opens the large BAR window, then starts
`\EFI\SCORPION\unlock.efi` — this program. The two are **separate programs in
separate repositories**: Rebar is GPL-3.0 and contains none of this source, and
they are linked only by the chainload. Scorpions CUDA then hands control to
Windows or Linux.

```
firmware  ->  Scorpion's Rebar  ->  Scorpions CUDA  ->  your OS loader
                (BAR window)        (this program)      (bootmgfw / grub / ...)
```

It also runs perfectly well on its own, started directly by the firmware as
`\EFI\BOOT\BOOTX64.EFI` on a USB stick.

---

## How it works

![How Scorpions CUDA works, illustrated with an RTX 2060 (TU106). Before: the factory fuses re-fill the feature-mask SRAM at power-on, the card advertises 30 SMs out of 48 physical, and the driver gates CUDA workloads to those 30. After: the UEFI app detaches the GOP driver, scrubs WPR2, loads the signed SEC2 booter through FWSEC, and fires SEC2 to patch the feature-mask mirror; the register reads back unlocked, all 48 SMs enabled, and Windows or Linux starts with every CUDA core live. Anything else: every register is put back. A cold restart clears it all.](logo/how-it-works.png)

It runs as a **DXE-phase UEFI application** — before any OS driver has claimed
the GPU, which is the only time this class of work is possible. The sequence in
[`src/main.zig`](src/main.zig):

### 1. Disable the watchdog

`SetWatchdogTimer(0, 0, null)`. Firmware would otherwise reset the machine
mid-sequence after five minutes.

### 2. Find NVIDIA display adapters

[`src/pci.zig`](src/pci.zig) walks every handle carrying `EFI_PCI_IO_PROTOCOL`
and keeps only devices matching **all three** of:

- vendor ID `0x10DE`
- **function 0**
- PCI class code `0x03` (display controller)

The function and class tests matter: every modern NVIDIA card also exposes an
HD-Audio companion at function `.1` with class `0x0403` (e.g. `10de:22ba`), and
a vendor-only filter would happily mistake it for the GPU.

### 3. Map the card to a firmware family

[`src/family.zig`](src/family.zig) maps the PCI device ID to the asset-family
token, using the same ranges as the original:

| Family | Device ID ranges |
|---|---|
| `tu10x` | `0x1e02`–`0x1f80` |
| `tu11x` | `0x1f81`–`0x1fff`, `0x2182`–`0x21d1` |
| `ga102` | `0x2200`–`0x223f`, `0x2400`–`0x25ff` |
| `ad102` | `0x2600`–`0x28ff` |

An unmapped card is skipped with no writes.

**Why the ranges are what they are** — these match upstream byte-for-byte,
and the gaps are deliberate:

- The **TU10x / TU11x split at `0x1f81`** is a die boundary. NVIDIA ships
  two separate `BooterLoadUcode` archives — TU102 for (TU102/104/106, the
  20-series, Quadro RTX, CMP 40/50HX) and TU116 for (TU116/117, GTX 16
  series, CMP 30HX). Merging the two ranges would route TU116 cards
  through a TU102-signed booter. `0x1f81` is the first TU117 ID.
- The **GA10x range omits `0x2240`–`0x22ff` on purpose.** Upstream
  verified that block holds no GPU cores — only GA104/GA106/GA107
  HD-audio functions, Ada/Blackwell audio functions, Tegra/Orin/THOR/GB10
  ARM blocks, and the GH100 H100 NVSwitch (Hopper). The class-03/function-0
  enumeration filter already drops them; the gap is defence-in-depth
  against a filter regression and should not be closed.
- **Out of scope by design** (no entry, do not add): GA100 (A100, `0x20b0`),
  A30 (`0x20c2`, `0x20f1`), anything `0x23xx` (Hopper), anything `0x2bxx`
  and above (Blackwell, RTX 50-series). Pascal (GTX 10) and Volta never
  supported upstream.

### 4. Sample the card, read-only

[`src/sample.zig`](src/sample.zig) reads `PMC_BOOT_0` and a sweep of about 35
BAR0 registers (framebuffer size, MMU and WPR2 bounds, fuse and PLM state),
tagging each `[ok]`, `[PRIV_VIOLATION]` or `[NO_DECODE]`. Every one is a read.
Nothing is written.

### 5. Report the safety gates

[`src/safety.zig`](src/safety.zig) prints the state of every gate — chip id,
device-ID whitelist, BDF pin, manifest hash gate, per-stage arm files — on
every boot, even when nothing else is on the stick. See
[The safety gates](#the-safety-gates).

### 6. Check the firmware assets

[`src/assets.zig`](src/assets.zig) verifies the family's files are present on
the boot volume and hashes each against `\manifest.sha256` before the
countdown gate runs. The earlier gate state lines are reported first, so a
bare stick still logs what the guardrails saw. See
[Asset file contract](#asset-file-contract).

### 7. The transaction — ported from upstream, not tested on hardware

[`src/tx.zig`](src/tx.zig) runs the write stages in the order the upstream logs
show — `tx_detach` ÔåÆ `tx_fwsec` ÔåÆ `tx_portal` (helpers) ÔåÆ `tx_booter`. All four
are first-draft ports of upstream's Rust, routed through [`src/tx_core.zig`](src/tx_core.zig)
for every BAR0 read/write/poll so there is one choke point for every GPU
mutation. None has been executed against a real card yet.

- [`src/tx_detach.zig`](src/tx_detach.zig) — stages GOP / PCI driver disconnect,
  takes an EXCLUSIVE PciIo claim, enables IO|MEM|BME, snapshots config. Pure
  UEFI protocol work; the only writes are two PCI config-space bits upstream
  also writes (PM D0, command register).
- [`src/tx_fwsec.zig`](src/tx_fwsec.zig) — parses the firmware image, computes
  the WPR2/FB layout from live register state, fires FWSEC, runs the
  `scrubber_if_needed` sweep on non-Turing families.
- [`src/tx_portal.zig`](src/tx_portal.zig) — Falcon IMEM/DMEM load/verify
  helpers; called from `tx_booter`.
- [`src/tx_booter.zig`](src/tx_booter.zig) — loads the signed booter image,
  patches the stock signature pointer, builds the WPR2 metadata block, fires
  SEC2 (portal or direct FB), polls mailbox0 and classifies the verdict, then
  runs `verify_execution`. Three family-specific post-fire paths are deferred
  (flagged in the file header): the TU11x four-gate verify branch,
  `flr_phase`, `probe_post_console`, and the `\tx-tolerate-spin.txt` opt-in.

**M2-tensor: selectable selector profile.** After M3 lands, `\arm-m2-tensor.txt`
may pick a host-side selector profile. Absent (or empty / `gaming`) leaves the
signed payload's `SS0=0x88888888` / `SS1=0x8` values alone. `quadro` writes
`SS0=0x03900888` / `SS1=0x00000008` via the shape-B host path once the PLM is
open. `read-only` / `report-only` logs the current selectors and writes
nothing. The same chip-id, whitelist, BDF, manifest, arm, confirmation-menu,
and dry-run gates apply.

Any stage that does not return `.ran` aborts the card's sequence before the
next write. A stage whose own arm file is absent returns `.skipped`. If
`tx_detach` already ran and a later stage is skipped for missing arm, the
orchestrator calls `tx_detach.restore_vga` before chainload so the card is
not left with GOP disconnected. Register addresses and poll budgets come
from upstream byte-for-byte; nothing was inferred.

### 8. Chainload the OS

[`src/chain.zig`](src/chain.zig) hands control to a real OS loader. This is the
part that is finished and tested.

---

## Chainload resolution

Four passes, in order. The first that starts an image wins.

**Pass 0 — operator pin.** If `\chain-target.txt` exists on the volume this
program was started from, its first non-empty, non-`#**Pass 0 — operator pin.** If `\chain-target.txt` exists on the volume this
program was started from, its first non-empty, non-`#` line is the target path
(must begin with `\`, plain ASCII, Ôëñ 240 characters). That path is then tried
on every volume. A stale or malformed pin never strands you: it logs and falls
through to the normal order.

```
# chain-target.txt
\EFI\Microsoft\Boot\bootmgfw.efi
```

**Pass 0.5 — the firmware's own choice.** Reads `BootOrder` and each `Boot####`
variable, parses the `EFI_LOAD_OPTION`, and starts the owner's configured
target — skipping `BootCurrent` (us), our own volume, and any entry switched
off in firmware setup (`LOAD_OPTION_ACTIVE` clear). On a dual-ESP machine
this beats enumeration order, which would otherwise pick a leftover drive's
stale loader.

**Pass 1 — known loaders**, tried in this order across every volume:

| | Path |
|---|---|
| Windows | `\EFI\Microsoft\Boot\bootmgfw.efi` |
| Ubuntu | `\EFI\ubuntu\shimx64.efi`, `\EFI\ubuntu\grubx64.efi` |
| Fedora | `\EFI\fedora\shimx64.efi`, `\EFI\fedora\grubx64.efi` |
| Debian | `\EFI\debian\shimx64.efi` |
| Arch | `\EFI\arch\grubx64.efi` |
| Manjaro | `\EFI\Manjaro\grubx64.efi` |
| openSUSE | `\EFI\opensuse\shimx64.efi` |
| Kali | `\EFI\Kali_GNU-Linux\grubx64.efi`, `\EFI\kali\grubx64.efi` |
| Gentoo | `\EFI\gentoo\grubx64.efi` |
| generic GRUB | `\EFI\grub\grubx64.efi` |
| systemd-boot | `\EFI\systemd\systemd-bootx64.efi` |
| Limine | `\EFI\limine\limine_x64.efi` |
| rEFInd | `\EFI\refind\refind_x64.efi` |
| shim | `\EFI\shim\shimx64.efi` |

Windows is tried on *every* volume before the first Linux loader, so
`bootmgfw.efi` on any disk wins over a shim on another.

**Pass 2 — generic fallback.** `\EFI\BOOT\BOOTX64.EFI`, last, with a **5-second
abort window** — press any key to stop and return to the firmware. If the
firmware offers no console input the window counts as aborted, so the generic
path never starts unseen. Our own volume is excluded here, because that path
is usually this very program.

---

## Fail-safe design

The program never writes to your GPU except through the gated write stages
below, writes nothing to your system disk, and never touches NVRAM
`BootOrder` or any `Boot####` entry — it only *reads* those. Its one
variable write is the chain-depth counter described below: volatile,
boot-service-only, under its own private GUID, gone on reboot. Beyond that,
every write stage passes through the gates in
[`src/safety.zig`](src/safety.zig). Every gate must open; any one holds.
On every boot where an NVIDIA display adapter is found, the state of each
gate is printed before anything else is tried; the countdown only fires
once every earlier gate has opened, at least one stage is armed, and the
family's asset files are present and hash-verified, so the "write stage
begins" line never appears on a run that could not have touched the card.

The one disk-write exception is `\scorpions-cuda.log` on the boot volume:
every boot overwrites that file with the latest run's console log. No other
file on the stick is written.

### The safety gates

They are checked in this order. Every gate holds the card by default; a
write stage runs only when every gate above it has opened.

**1. Chip-id sanity.** The `PMC_BOOT_0` register is read in the M1 sample,
and its architecture field (bits 31:20) must be a known NVIDIA value —
Turing `0x162`/`0x164`/`0x166`, Ampere `0x172`/`0x174`, Ada `0x192`/`0x194`.
A card that returns `0x00000000`, `0xffffffff` or the firmware's refusal
sentinel `0xbadf5040` is not in a state to accept a write, and the
transaction is held.

**2. Device-ID whitelist.** The card's PCI vendor:device ID is checked
against `\tx-tested-cards.txt` on the boot volume. The file is plain ASCII,
one `VVVV:DDDD` entry per line (four hex digits each, case-insensitive).
Blank lines and lines beginning with `#` are comments. A trailing comment
after whitespace is allowed:

```
# tested cards - add new VID:DID here after you've verified a safe run
10de:1f82    # RTX 2060 TU104 sample
10de:1f06    # RTX 2070 TU106
```

A card whose VID:DID is not on the list is held; no write stage runs.
This check is additional to chip-id sanity: a plausible `PMC_BOOT_0` is
not enough if that specific card has not been opted in. Discovery keeps
only NVIDIA vendor `10de`, so the live device ID is matched with that
vendor. At most 64 entries are kept. Malformed lines are logged and
ignored; the log never prints raw list text, only parsed hex.

A missing `\tx-tested-cards.txt` holds by default. To run without a list,
place `\skip-tested-cards.txt` on the stick (content ignored). That
opt-out is ignored when `\tx-tested-cards.txt` is present, so a damaged
list cannot be skipped by leaving the marker in place. A present but
unreadable list still gates.

**3. BDF pin.** `\tx-select-bdf.txt`, if present, limits the transaction to
one exact PCI address. The first non-empty, non-`#` line is `SSSS:BB:DD.F`
— segment, bus, device, function, all hex, nothing after it. Any card at any
other address is skipped. If the file is present but that line does not
parse (a typo, a missing `.F`, an out-of-range field, or a file with no
address line at all), **everything is held** — a typo never widens the
filter to "all cards". This is the "don't touch my other NVIDIA card"
switch, useful on multi-GPU hosts and on laptops with a discrete +
integrated setup.

```
# tx-select-bdf.txt
0000:01:00.0
```

**4. Asset-file hashes.** `\manifest.sha256` on the boot volume lists
SHA-256 hashes of each firmware asset file in `sha256sum` format
(`<64 hex>  <path>` per line). Every stage hashes the bytes it loads and
compares to the manifest; a mismatch, or a missing entry for a file the
stage actually loaded, holds the card at this gate. A missing manifest
also holds by default; to run without it, place `\skip-manifest.txt`
(content ignored) on the stick. As with the whitelist, the opt-out is
ignored when the manifest file is itself present, so a damaged manifest
cannot be silently skipped. See
[Manifest + hash verification](#manifest--hash-verification).

**5. Per-stage arm files.** Each write stage has its own marker on the
boot volume. The file's *content* is never read — presence alone is the
arm. Absence of a stage's file means that stage returns `.skipped` and
the orchestrator stops before the next write. Absence of every marker is
the default, so plugging in a stick without any arm file does nothing to
your card.

| File | Enables |
|---|---|
| `\arm-m1-detach.txt` | `tx_detach` (M1) |
| `\arm-m2-fwsec.txt` | `tx_fwsec` (M2) |
| `\arm-m2-portal.txt` | `tx_portal` (M2 portal helpers) |
| `\arm-m2-tensor.txt` | post-booter host selector profile (`gaming` / `quadro` / `read-only`) |
| `\arm-m3-booter.txt` | `tx_booter` (M3) |

The legacy single file `\i_know_what_i_am_doing.txt`, if present, is
treated as all four markers being present. When an earlier stage runs
but a later stage's arm file is absent, the orchestrator calls
`tx_detach.restore_vga` before chainload so the card is not left
claimed.

**6. Countdown.** A 5-second any-key abort window, only once the gates
above have opened and at least one stage is armed. On firmware with no
console input the gate is defensive and holds — a silent run cannot
green-light a write. If no per-stage arm file and no legacy arm file is
present, no countdown runs.

### Supplements (not gates)

These change *what happens* once the gates have opened, not whether the
stages run. They sit next to the gates, and each is opt-in on the stick.

- **Dry-run.** `\dry-run.txt` on the boot volume intercepts every BAR0
  and PCI config write at the lowest level and logs the planned write as
  `DRY: would write ...` instead of touching the card. Polls that would
  wait for a write effect short-circuit as success. Reads stay real, so
  the stages' decision-making code runs against the live card state.
  Dry-run is an **addition** to the gates, never a bypass: the arm file
  is still required. This is the right first real-hardware boot for an
  armed stick — zero GPU-state risk, full code path exercised.

- **Mock-GPU mode.** `\mock-gpu.txt` on the boot volume skips real PCI
  discovery and injects one synthetic card at BDF `0000:00:00.0` whose
  BAR0 is a 1 MiB BSS scratch. Every BAR0 read, write, and poll goes to
  that scratch; polls that would wait on a hardware handshake force the
  expected value in and log `MOCK: pollUs forced ...` so no reader can
  mistake it for real firmware progress. The file's optional one-line
  content is `VVVV:DDDD[:family]` where family is
  `tu10x | tu11x | ga102 | ad102`; missing fields default to
  `10de:1f82:tu10x`. A present-but-malformed file still activates mock
  mode with defaults, with one log line naming the parse failure — a
  bogus file never silently disables mock. Every existing safety gate
  still applies: the mock card must pass the device-ID whitelist (or
  skip marker), the BDF pin, chip-id, manifest, arm files, and the
  5-second countdown. Dry-run coexists with mock-GPU and wins at the
  write intercept, so a stick with both files logs the planned writes
  as `DRY:` and the mock scratch is not touched. Mock-GPU is a
  **testing** layer, not a hardware mitigation — it catches
  orchestration bugs on any PC (laptop, QEMU, build server) before a
  dry-run on the real card.

- **Secondary Bus Reset fallback.** `\tx-sbr-on-fail.txt` on the boot
  volume opts in to a one-shot PCIe Secondary Bus Reset on the GPU's
  parent bridge, fired at the tail of a card's transaction when a stage
  returned `.failed` and the GPU reads back as unresponsive on PCI
  config. SBR toggles bit 6 of the bridge's Bridge Control Register
  (config `0x3E`) around a 100 ms stall, waits 200 ms for link training,
  and re-reads the GPU's vendor ID to log whether recovery worked. It is
  a **fallback**, not a cure: when it succeeds you still reboot; when it
  fails a cold power-cycle is still required. SBR resets every device on
  the bridge's secondary bus segment, not only the GPU — on a discrete
  GPU in its own PCIe root port that segment is normally the GPU alone,
  but the segment's other devices (if any) are enumerated to the log
  before the reset fires so the operator sees what signed up. SBR is
  skipped in dry-run and in mock-GPU mode, and it is silent when the
  opt-in file is absent (the default).

- **Log to stick.** On every boot the program mirrors each console line
  into a 64 KiB buffer and writes it to `\scorpions-cuda.log` on the
  boot volume at every exit point (chainload, stage failure, no-card
  exit). The file is overwritten on each boot. This is the **only
  write** the program makes to the stick and the simplest post-mortem
  artefact when a real-hardware run goes sideways.

### Other invariants

- **Fail closed.** Any step that cannot be completed with certainty is
  abandoned rather than half-done — an unmapped card, missing assets, or an
  unreadable volume all end in "no GPU writes".
- **Stage-failure fallback (opt-in).** When `\tx-sbr-on-fail.txt` is
  present and a stage returns `.failed` leaving the GPU unresponsive, a
  Secondary Bus Reset on the parent PCIe bridge is attempted before
  chain-to-OS; see the *Supplements (not gates)* entry.
- **Never strand the user.** A failed `LoadImage` *or* `StartImage` falls
  through to the next candidate instead of ending the chain. If every pass
  fails, it says so plainly and leaves you at the firmware boot menu.
- **Never relaunch itself.** Pass 2 excludes the volume we were launched from,
  by device-path fingerprint with a device-handle fallback.
- **Chain-depth guard.** The own-volume check alone is not enough: with a copy
  of this loader at the generic path on *two* volumes, each instance correctly
  skips its own volume and starts the other one's copy — and because
  `StartImage` nests rather than returns, that grows boot-services memory until
  the firmware dies. A volatile, boot-service-only variable
  (`ScorpionsCudaChainDepth`, under a private GUID, never `EFI_GLOBAL_VARIABLE`)
  bounds the nesting. It never reaches NVRAM flash and is gone on reboot, so a
  crashed run cannot block the next boot. If the firmware refuses that
  variable, the guard cannot work, so the generic fallback (pass 2) is
  skipped for the whole run.

---

## How to test it on your own PC safely

> ÔÜá´©Å **No build has ever run on real NVIDIA hardware.** The first time you
> arm a stage, you are the first person doing that. The safety gates stand
> between you and any GPU write, but once you create a per-stage arm file
> on a stick with assets present, that stage can fire on your card. There
> is no undo for a mis-fire of M2–M3. Treat the mock-GPU shakedown and the
> four disarmed boots below as mandatory, not optional. Arm one stage at a
> time.

- **Log file on the stick.** This program writes `\scorpions-cuda.log` to
  the stick on every boot (every exit point), overwriting the prior run's
  log. This is the ONLY write the program makes to the stick on any boot.

- **Manifest required for armed boots.** Once you create any arm file, the
  stick must also carry `\manifest.sha256` covering every asset the stages
  load, or the explicit opt-out `\skip-manifest.txt`. A missing manifest
  with no opt-out holds every stage arm. Disarmed sanity boots still
  chainload without a manifest. See
  [Manifest + hash verification](#manifest--hash-verification).

- **Device-ID whitelist required for armed boots.** Once you create any
  arm file, the stick must also carry `\tx-tested-cards.txt` listing the
  card's `VVVV:DDDD`, or the explicit opt-out `\skip-tested-cards.txt`. A
  missing list with no opt-out holds every stage arm. See
  [Device-ID whitelist](#the-safety-gates).

**Nothing on your card changes while every arm file is absent.** Chip-id,
the device-ID whitelist, BDF pin, the per-stage arm files and the 5-second
countdown all have to agree, and the assets have to be present. The four
disarmed boots below (steps 1–4) exercise everything *except* the GPU
writes, so you can verify the gates, the family mapping and the chainload
behaviour on your own hardware before you arm anything.

0. **Mock-GPU shakedown on any PC.** Before touching a real card, copy
   `unlock.efi` to a USB stick as `\EFI\BOOT\BOOTX64.EFI` and add
   `\mock-gpu.txt` (empty, or one line `VVVV:DDDD[:family]`). Boot any
   UEFI PC — laptop, QEMU, build server, no NVIDIA card needed. The log
   should start with
   `SAFETY: mock-gpu.txt present - synthetic GPU 10de:1f82 (tu10x), no real card touched`,
   then the usual gates and `MOCK: wrote BAR0[...]` / `MOCK: pollUs
   forced ...` lines as the stages run against the scratch BAR. Repeat
   with the full arm-file set and `\manifest.sha256` /
   `\tx-tested-cards.txt` present to exercise every orchestration path
   before you boot on the real card. When arms are present you should
   also see `TX-DETACH: MOCK: tx_detach would open PciIo, disconnect
   driver, claim exclusive on BDF 0000:00:00.0` — that is the
   handle-dependent path short-circuiting, which lets the stage body run
   in mock without touching a UEFI handle. Delete `\mock-gpu.txt` before
   the dry-run step below.

1. **Disarmed sanity boot (no assets).** Copy `unlock.efi` to a USB stick
   as `\EFI\BOOT\BOOTX64.EFI`. Nothing else on the stick. Boot it. You
   should see: the M1 sample reading your card, then the safety lines —
   `PMC_BOOT_0 looks like a live NVIDIA chip id`,
   `tx-tested-cards.txt absent - no opt-out marker, write stages will be held`,
   `BDF pin ... absent - no card filter`,
   `manifest.sha256 absent - no opt-out marker, all stage arms will be held`,
   `arm-m1-detach.txt absent - M1 will be skipped`,
   `arm-m2-fwsec.txt absent - M2 will be skipped`,
   `arm-m2-portal.txt absent - M2 portal helpers will be skipped`,
   `arm-m3-booter.txt absent - M3 will be skipped`, and
   `arm summary - M1:absent M2:absent M2p:absent M3:absent` — then
   `family files absent`, then your OS boots. If the chip-id line says
   `does NOT look like`, **stop and report it** — don't go further, that's
   the first gate catching something it doesn't recognise.

2. **BDF pin test.** If you have more than one NVIDIA card, create
   `\tx-select-bdf.txt` on the stick with the single-line BDF of the card
   you intend to target. Boot again (still no arm files). Confirm the log
   says `SAFETY: BDF pin matches this card` on the right one and
   `does NOT match` on the others. If any card logs `unparseable`, fix the
   line — everything stays held until you do.

3. **Device-ID whitelist test.** Create `\tx-tested-cards.txt` on the stick
   with your card's `VVVV:DDDD` (for example `10de:1f82`). Boot again
   (still no arm files). Confirm the log says
   `SAFETY: card 10de:.... is on tx-tested-cards.txt`. A card whose ID is
   not in the file logs `is NOT on tx-tested-cards.txt - held`. If the
   list is absent, the log says write stages will be held unless
   `\skip-tested-cards.txt` is present. Add a new VID:DID only after you
   have verified a safe run on that card, then copy the stick fresh.

4. **Assets-present dry run.** Place the family's firmware asset files in
   the layout [Asset file contract](#asset-file-contract) describes.
   Also place `\manifest.sha256` (or `\skip-manifest.txt` if you are
   deliberately skipping hash checks) and `\tx-tested-cards.txt` (or
   `\skip-tested-cards.txt` if you are deliberately skipping the card
   whitelist). Boot *without* any arm file. The
   log should now show the asset check passing but every per-stage arm
   line `absent`. No countdown, no write. If you see the countdown line
   without any arm file present, stop and open an issue — that's a
   safety bug. If the log says `hash check failed` or
   `no manifest entry`, fix the manifest before arming anything.

5. **M1 only — dry-run, then armed.** Armed boots require
   `\manifest.sha256` or `\skip-manifest.txt`, and
   `\tx-tested-cards.txt` or `\skip-tested-cards.txt`. Create `\arm-m1-detach.txt`
   (any content, even empty). Also create `\dry-run.txt`. Boot. The countdown
   runs; the log should show `arm-m1-detach.txt present` and the other
   three stages `absent`. `tx_detach` runs with writes logged as
   `DRY: would write ...`; `tx_fwsec` returns `.skipped`; the orchestrator
   logs `TX: partial arm detected - restoring GOP after tx_detach ran`.
   Delete `\dry-run.txt` only when you intend the real M1 boot. Boot
   again with only `\arm-m1-detach.txt`. After chainload, confirm the
   card comes back with a working display. If the screen stays black,
   stop — do not add later arm files.

6. **M1 + M2 fwsec — dry-run, then armed.** Keep `\arm-m1-detach.txt` and
   add `\arm-m2-fwsec.txt`. Put `\dry-run.txt` back, boot, and confirm
   the dry-run log covers the FWSEC writes. Delete `\dry-run.txt`, boot
   armed, and verify the card still comes back clean before going further.

7. **M1 + M2 + portal — dry-run, then armed.** Keep the M1 and M2 files
   and add `\arm-m2-portal.txt`. Repeat the dry-run boot, then the armed
   boot. `tx_portal` is a library helper and performs no writes of its
   own; the arm file still has to be present or the stage returns
   `.skipped` and later stages do not run.

8. **M1 + M2 + portal + M3 — dry-run, then armed (first full sequence).**
   Keep the earlier files and add `\arm-m3-booter.txt`. Dry-run first.
   Then delete `\dry-run.txt` and boot. The 5-second countdown runs;
   **press any key to abort** if anything looks wrong in the state lines
   you saw on the disarmed boots. If you let it run, the four write
   stages execute in sequence. Have a serial-log capture or phone camera
   on the boot screen — the mailbox0 and EXCI lines from `tx_booter` are
   the only operator signal if the run goes sideways. A cold power cycle
   resets every volatile register on the GPU; it does not touch your
   disks.

Rollback at any pre-write step: delete the per-stage arm files (or the
legacy file below) or the EFI itself, or just unplug the stick. The
program never writes to your system disk. A fired-but-wedged `tx_booter`
is cleared by a cold power cycle — pull the plug, wait 30 seconds, boot
again without any arm file, and the card comes back to stock.

**Legacy single-file arm.** If `\i_know_what_i_am_doing.txt` is present
on the boot volume, it is treated as all four per-stage arm files being
present. The log still prints each per-stage line as `present`, plus
`SAFETY: arm file \i_know_what_i_am_doing.txt present`. Use this only
after the staged walkthrough above has shaken out; the per-stage files
are the intended path for first hardware runs.

---

## Asset file contract

The family firmware files live on the **root of the boot volume**, exactly as
the original program expects. `<F>` is the family token from the table above.

Opened for every card:

```
booter_load_<F>.bin      gsp_boot_desc_<F>.bin    gsp_boot_<F>.bin
fwimage_<F>.bin          fwsignature_<F>.bin
```

Turing only (`tu10x`, `tu11x`) — the generic falcon BL for the WITH_LOADER
FWSEC fire:

```
sec2_bl_<F>.bin
```

The unlock payload, accepted in this precedence order:

| Payload | Applies to |
|---|---|
| `v67-<F>-four-plm.bin` | every family — the four-write default |
| `v67-direct-ss.bin` | **TU10x only** — SS override |
| `v67-cmp40hx-gen3.bin` | **TU10x only** — CMP 40HX six-write |

The last two carry die-keyed TU10x material and are refused on any other family.

Optional: `scrubber_ad10x.bin` for the AD10x FWSEC scrub. Only some AD10x boards
need it, it is opened on demand, and its absence is reported but never fatal.

### Manifest + hash verification

Before any firmware asset is loaded, its SHA-256 is checked against
`\manifest.sha256` on the boot volume. The file is plain ASCII in
`sha256sum` text-mode format, one entry per line:

```
<64 hex chars><two spaces></path>
```

CRLF, blank lines, and lines starting with `#` are accepted. Paths must
begin with `/` or `\` and are compared case-insensitively. Example:

```
# family TU10x
0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  /fwimage_tu10x.bin
fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210  /gsp_boot_tu10x.bin
```

Generate it from the stick root with `sha256sum` in text mode (not `-b`).
A manifest entry for a file that is not on the stick is ignored. A file
that is loaded but has no manifest entry, or whose bytes do not match,
holds the card at the assets gate: no write stage runs.

A missing `\manifest.sha256` holds by default. To run without a manifest,
place `\skip-manifest.txt` on the stick (content ignored). That opt-out
is ignored when `\manifest.sha256` is present, so a damaged manifest
cannot be skipped by leaving the marker in place.

The log never prints asset bytes — only hashes and paths. Armed boots
require `\manifest.sha256` or the explicit `\skip-manifest.txt` marker.

---

## Build

Requires Zig 0.17.1. Target is `x86_64-uefi`, `ReleaseSmall`, PIE disabled.

```powershell
zig build
```

The output is `zig-out/bin/unlock.efi`. Copy it to `\EFI\SCORPION\unlock.efi`
for Rebar to chainload, or to `\EFI\BOOT\BOOTX64.EFI` to boot it directly.

Unit tests:

```powershell
zig test src/family.zig
```

---

## Developer workflow

- Offline simulator: `zig build sim` builds the native `sim` binary; run `zig-out/bin/sim tu104-dryrun-m1` or `zig build run-sim -- tu104-dryrun-m1`. See [`tools/README-sim.md`](tools/README-sim.md).

---

## Sign

This repository holds only the **public** certificate
`secure-boot/scorpions-rebar.cer`. The private key stays in your own folder and
is never copied here.

```powershell
.\secure-boot\sign.ps1 -KeyFolder E:\dev\scorpions-rebar-signing
```

That reads the key from `-KeyFolder`, signs a temporary copy, and writes
`dist\unlock.efi`. It does not write the key into this tree.

---

## Testing

### Native sim

```bash
zig build sim                           # builds the native exe
zig build run-sim -- tu104-dryrun-m1    # runs the M1 dry-run scenario
```

The sim compiles every module with `build_options.sim = true`, which swaps
the UEFI console/PCI/file backends for in-process mocks while leaving the
stage bodies byte-for-byte identical to the UEFI build. `tu104-dryrun-m1`
seeds a synthetic `10de:1e89` tu10x card, 15 files on a mock stick,
hashes assets at scenario-build time so the manifest matches, and walks
the whole chain through `chain.startOs`. `SIM EXIT: OK` means every gate
held and zero cfg/BAR writes reached a (still non-existent) card.

### QEMU

[`qemu/run-qemu.sh`](qemu/run-qemu.sh) boots an ESP tree under QEMU + OVMF and
prints the serial console with the firmware's ANSI noise stripped.

```bash
./qemu/run-qemu.sh <esp-dir> [timeout-seconds] [second-esp-dir]
```

A second ESP directory attaches a second volume, which is what makes
cross-volume chainload and the own-volume exclusion testable.
[`qemu/fake-loader.zig`](qemu/fake-loader.zig) builds a small stand-in OS loader
so the chain exercises a real `LoadImage` + `StartImage` against a valid PE
image, not just a file-exists check.

Note that QEMU has no NVIDIA card. Without extra opt-ins it exercises
discovery, the asset checks and the whole chainload but not the stages. Add
`\mock-gpu.txt` to an ESP (see the *Mock-GPU mode* supplement) and the four
stage bodies execute against a synthetic card backed by a BSS BAR0 scratch,
so the orchestration path is also covered end-to-end — the one thing that
stays out of reach either way is real Falcon/SEC2 firmware semantics.

[`qemu/FINDINGS.md`](qemu/FINDINGS.md) records what came out of mining 291
upstream issues for real-hardware configurations, and which of those findings
turned into the fixes above.

---

## Credit and licence

GPL-2.0-only. Derived from
[physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker)
and the later Extra fps / nv-uefi work. See [CREDIT.md](CREDIT.md) and keep that
credit, and the upstream credits named by that project, in every copy.
