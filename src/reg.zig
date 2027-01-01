// SPDX-License-Identifier: GPL-2.0-only
//
// Scorpions CUDA — Zig rewrite derived from physicsdolphin/nv-uefi-unlocker (GPL-2.0).
// Copyright (C) the nv-uefi-unlocker authors and Wallsy19.
// Upstream credit is retained; see CREDIT.md. Keep this notice in every copy.
//
// BAR0 register offsets. Every offset here is lifted from upstream LOG LINES
// only (see TX-LOG-TRACE.txt). No offset was read from the upstream source,
// so every constant below is exactly as a real card's log reported it.

// --- Boot / identity -------------------------------------------------------
pub const PMC_BOOT_0: u32 = 0x000000; // chip-id, read in M1 sample
pub const FB_SIZE_MIB: u32 = 0x1183a4;
pub const VGA_WORKSPACE: u32 = 0x625f04;
pub const GFW_PLM: u32 = 0x118128;
pub const GFW_SCRATCH: u32 = 0x118234;
pub const GSP_CPUCTL: u32 = 0x110100;
pub const PGC6_BSI_SCRATCH15: u32 = 0x1180fc;

// --- MMU / WPR2 (memory protection window 2) -------------------------------
pub const MMU_PLM: u32 = 0x1fa7c8;
pub const MMU_LOCK_LO: u32 = 0x1fa82c;
pub const MMU_LOCK_HI: u32 = 0x1fa830;
pub const WPR2_LO: u32 = 0x1fa824;
pub const WPR2_HI: u32 = 0x1fa828;

// --- SEC2 ------------------------------------------------------------------
pub const SEC2_CPUCTL: u32 = 0x840100;
pub const SEC2_MBOX0: u32 = 0x840040; // seen as SEC2_MBOX0 in log register table

// --- FUSE ------------------------------------------------------------------
pub const FUSE_EN_SW_OVERRIDE: u32 = 0x820040;
pub const FUSE_SS_PLM: u32 = 0x8200fc;
pub const SECURE_FEAT_OVR_QUADRO_WR: u32 = 0x82038c;
pub const FUSE_OPT_FEAT_OVR_DISABLE: u32 = 0x8203f0;
pub const FUSE_SS_DP: u32 = 0x820224;
pub const FUSE_SS_FFMA: u32 = 0x82059c;
pub const FUSE_SS_FMLA16: u32 = 0x8207d4;
pub const FUSE_SS_FMLA32: u32 = 0x8207d8;
pub const FUSE_SS_IMLA0: u32 = 0x8207dc;
pub const FUSE_SS_IMLA1: u32 = 0x8207e0;
pub const FUSE_SS_IMLA2: u32 = 0x8207e4;
pub const FUSE_SS_IMLA3: u32 = 0x8207e8;
pub const FUSE_SS_IMLA4: u32 = 0x8207ec;
pub const FUSE_VER: u32 = 0x824140;
pub const FUSE_VER_DECODE: u32 = 0x8241c0;

// --- FEAT sweep (0x823800-0x82382f + 0x823b00, dword stride) ---------------
pub const FEAT_PLM: u32 = 0x823804;
pub const FEAT_OVR_QUADRO: u32 = 0x823808;
pub const FEAT_OVR_ECC: u32 = 0x82380c;
pub const FEAT_OVR_ECC_1: u32 = 0x823810;
pub const FEAT_READOUT_0: u32 = 0x823814;
pub const FEAT_READOUT_1: u32 = 0x823818;
pub const FEAT_SS0: u32 = 0x82381c;
pub const FEAT_SS1: u32 = 0x823820;
pub const RECONFIG_PLM: u32 = 0x8200d8;

// --- SM --------------------------------------------------------------------
pub const SM_ISSUE_RATE_MODIFIER: u32 = 0x504204;

// --- AD1xx (Ada-only landing points, named by upstream logs) --------------
pub const AD1XX_CYA: u32 = 0x088724;
pub const AD1XX_CFG: u32 = 0x088dcc;
pub const AD1XX_XVE_PLM: u32 = 0x088ff4;
pub const AD1XX_BAR1_CAP_MIRROR: u32 = 0x088bbc;

// --- Ada WPR cluster -------------------------------------------------------
pub const ADA_WPR_PLM: u32 = 0x1fa7c4;
pub const ADA_WPRCFG_PLM: u32 = 0x1fa7cc;
pub const ADA_FBPA_PLM: u32 = 0x9a0148;

// --- TU10x FEAT ------------------------------------------------------------
pub const TU10X_FEAT_PLM: u32 = 0x409650;
pub const TU10X_FEAT_SS0: u32 = 0x409664;
pub const TU10X_FEAT_READOUT: u32 = 0x409668;
pub const TU10X_FEAT_SS1: u32 = 0x40966c;

// --- XP3G link / PLM --------------------------------------------------------
pub const XP3G_PLM0: u32 = 0x08e1b0;
pub const XP3G_PLMC: u32 = 0x08e1bc;
pub const XP3G_OVR0: u32 = 0x08e110;
pub const XP3G_VAL0: u32 = 0x08e120;

// --- XVE / link PCIe mirror -------------------------------------------------
pub const XVE_LNKCAP: u32 = 0x088084;
pub const XVE_LNKCTL: u32 = 0x088088;
pub const XVE_LNKCAP2: u32 = 0x0880a4;
pub const XVE_LNKCTL2: u32 = 0x0880a8;
pub const LNK_MISC_1: u32 = 0x08841c;
pub const LNK_VSEC_HIER: u32 = 0x088610;
pub const LNK_LTSSM_KICK: u32 = 0x08872c;
pub const LNK_LINK_CONFIG_0: u32 = 0x08c040;
pub const LNK_PL_LINK_RATE: u32 = 0x08c1c0;
pub const LNK_CYA_DISG2: u32 = 0x08c2c0;

// --- Marker values seen in logs --------------------------------------------
/// Returned by a privilege-locked read on a TU10x/GA10x/AD10x card.
/// Sample log: `SAMPLE FB_SIZE_MIB 0x1183a4 = 0xbadf5040 [PRIV_VIOLATION]`.
pub const PRIV_VIOLATION: u32 = 0xbadf5040;
