# Credit

Scorpions CUDA is by Wallsy19. It is a Zig rewrite of the CUDA cores program
derived from physicsdolphin's nv-uefi-unlocker:

https://github.com/physicsdolphin/nv-uefi-unlocker

Keep that credit, and the upstream credits named by that project, in every
copy.

Scorpion's Rebar by Wallsy may chain-load this program. Scorpion's Rebar is a
separate GPL-3.0 program and does not contain this source:

https://github.com/Wallsy19/scorpions-rebar

The public certificate `secure-boot/scorpions-rebar.cer` is Wallsy's Secure
Boot certificate. The matching private key is not in this repository.

## Contributors

- **AnarchyzR** — defensive correctness-and-safety review of the GPU-write
  stages, focused on `tx_booter`. Found and fixed several input-handling bugs:
  an out-of-bounds DMEM read in the audit loop, a missing signature-range
  check in the booter loader, a dead-code fuse-table branch, and a stale
  buffer-cap comment (findings F1–F4). Review and defensive hardening only; no
  changes to the unlock path itself. Also contributed the Rebar-style operator
  confirmation menu (`src/logo.zig`, the `confirmMenu` safety gate in
  `src/safety.zig`, and its sim keystroke harness): an active ENTER / N / R
  prompt that replaces the passive countdown and fails closed when no choice
  is made.
