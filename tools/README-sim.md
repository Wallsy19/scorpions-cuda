# Offline simulator

The native `sim` binary replays CUDA orchestration against in-memory mocks of
the boot volume, PciIo, and Boot Services. It is a unit-integration harness,
not a replacement for a real-hardware dry-run.

## Build and run

Requires Zig 0.17.1. From the repository root:

```powershell
zig build sim
.\zig-out\bin\sim.exe tu104-dryrun-m1
```

Or:

```powershell
zig build run-sim -- tu104-dryrun-m1
```

`zig build` still produces `zig-out/bin/unlock.efi` only. The simulator never
writes a real filesystem, never opens a socket, and never talks to a GPU.

Exit code 0 means `SIM EXIT: OK`. Any assertion failure prints
`SIM EXIT: ASSERT-FAIL: <reason>` and returns non-zero.

## MVP-1 scenario

`tu104-dryrun-m1` seeds a synthetic `10de:1e89` TU104 card, a dry-run M1
stick (manifest hashes recomputed from the seeded asset bytes), and a
two-volume ESP with Windows Boot Manager on the NVMe partition. The run
must show a clean 7-entry manifest cache, SAMPLE, at least three
`DRY: would` lines, and a `bs.loadImage` attempt on a Windows loader path.

Captured console output is printed between `SIM --- BEGIN CAPTURED LOG ---`
and `SIM --- END CAPTURED LOG ---`. Nothing is written to disk.

## Adding a scenario

1. Add a branch in `src/sim/scenarios.zig` `run()`.
2. Seed stick files with `sim_files.seedStick`, NVMe files with
   `sim_files.seedNvme`, and firmware variables through `sim/bs.zig`.
3. Hash asset blobs with `src/sim/manifest_gen.zig` so `\manifest.sha256`
   matches the bytes the scenario actually seeds.
4. Drive the same sequence `src/main.zig` uses: mock-GPU load, discovery,
   `tx.run`, then `chain.startOs`.
5. Assert on the captured log and on `sim/bs.zig` loadImage records.

Keep new scenarios in-memory only. Real-hardware dry-run remains the gate
before any armed silicon boot.
