# Scorpions CUDA

Scorpions CUDA is a Zig rewrite of the CUDA cores program, for use beside
Scorpion's Rebar.

This tree is GPL-2.0-only. It is derived from
[physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker)
and the later Extra fps / nv-uefi work. Keep that credit.

Scorpion's Rebar starts `\EFI\SCORPION\unlock.efi` after the big window is
open. This program then starts Windows or Linux from the firmware volumes.

## What this rewrite does now

- Finds NVIDIA display adapters
- Maps each card to a firmware family
- Reads the card without writing it
- Looks for the family firmware files on the boot volume
- Refuses a partial GPU write sequence
- Starts the OS from the volume that actually holds the loader

The family firmware files stay on the stick root, as the original program
expects: `booter_load_F.bin`, `gsp_boot_desc_F.bin`, `gsp_boot_F.bin`,
`fwimage_F.bin`, `fwsignature_F.bin`, and the family payload.

## Build

```powershell
zig build
```

The EFI is `zig-out/bin/unlock.efi`. Copy it to `\EFI\SCORPION\unlock.efi`.

## Sign

The repository holds only the public certificate
`secure-boot/scorpions-rebar.cer`. The private key stays in your own folder
and is never copied here.

```powershell
.\secure-boot\sign.ps1 -KeyFolder E:\dev\scorpions-rebar-signing
```

That command reads the key from `-KeyFolder`, signs a temporary copy, and
writes `dist\unlock.efi`. It does not write the key into this tree.
