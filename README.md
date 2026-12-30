# Scorpions CUDA

A UEFI pre-driver NVIDIA GPU unlocker, written in Zig, built to be chainloaded
by [Scorpion's Rebar](https://github.com/Wallsy19/scorpions-rebar).

Scorpions CUDA is a Zig rewrite of the CUDA cores program derived from
[physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker).
That project is GPL-2.0-only and so is this one. Keep the credit.

---

## Status — read this first

| Stage | State |
|---|---|
| NVIDIA GPU discovery | **working** |
| Family mapping (TU10x / TU11x / GA102 / AD102) | **working** |
| Read-only register sample | **working** |
| Firmware asset-file presence checks | **working** |
| **GPU write transaction (M1–M3)** | **not implemented** |
| OS chainload | **working, tested in QEMU/OVMF** |

**The unlock itself is not written yet.** Today the program finds your card,
names its family, reads one register, checks whether the firmware files are on
the stick, and then *refuses to run a partial sequence* and boots your OS. It
makes **no writes to the GPU at all**. If you run it expecting an unlock, you
will get a clean boot and nothing else.

Because nothing is written to the card, there is nothing on the card to roll
back. The fail-safe posture is about not stranding you and not touching your
disks — see [Fail-safe design](#fail-safe-design).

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

An unmapped card is skipped with no writes. Datacenter parts (A100, H100, L40)
and the audio function fall outside these ranges by design.

### 4. Sample the card, read-only

[`src/sample.zig`](src/sample.zig) reads `PMC_BOOT_0` from BAR0 and prints it.
This is a read. Nothing is written.

### 5. Check the firmware assets

[`src/assets.zig`](src/assets.zig) verifies the family's files are present on
the boot volume before anything else is contemplated. See
[Asset file contract](#asset-file-contract).

### 6. The transaction — currently refused

[`src/tx.zig`](src/tx.zig) is where M1–M3 (SEC2 scrubber → FWSEC/WPR2 → signed
booter → PLM payload) will go. It currently reports that the write path is
unfinished and refuses, rather than performing part of a sequence.

### 7. Chainload the OS

[`src/chain.zig`](src/chain.zig) hands control to a real OS loader. This is the
part that is finished and tested.

---

## Chainload resolution

Four passes, in order. The first that starts an image wins.

**Pass 0 — operator pin.** If `\chain-target.txt` exists on any volume, its
first non-empty, non-`#` line is used as the target path (must begin with `\`,
≤ 240 characters). A stale or malformed pin never strands you: it logs and falls
through to the normal order.

```
# chain-target.txt
\EFI\Microsoft\Boot\bootmgfw.efi
```

**Pass 0.5 — the firmware's own choice.** Reads `BootOrder` and each `Boot####`
variable, parses the `EFI_LOAD_OPTION`, and starts the owner's configured
target — skipping `BootCurrent` (us) and our own volume. On a dual-ESP machine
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
abort window** — press any key to stop and return to the firmware. Our own
volume is excluded here, because that path is usually this very program.

---

## Fail-safe design

The program never writes to your GPU, never writes to your ESP, and never
touches NVRAM `BootOrder`. It only ever *reads* boot variables. Beyond that:

- **Fail closed.** Any step that cannot be completed with certainty is
  abandoned rather than half-done — an unmapped card, missing assets, or an
  unreadable volume all end in "no GPU writes".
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
  crashed run cannot block the next boot.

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

Note that QEMU has no NVIDIA card, so it exercises discovery, the asset checks
and the whole chainload — but it can never cover the transaction path.

[`qemu/FINDINGS.md`](qemu/FINDINGS.md) records what came out of mining 291
upstream issues for real-hardware configurations, and which of those findings
turned into the fixes above.

---

## Credit and licence

GPL-2.0-only. Derived from
[physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker)
and the later Extra fps / nv-uefi work. See [CREDIT.md](CREDIT.md) and keep that
credit, and the upstream credits named by that project, in every copy.
