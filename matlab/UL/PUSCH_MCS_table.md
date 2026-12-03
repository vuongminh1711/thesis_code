# PUSCH MCS table (LTE FDD uplink, genLteUplink.m)

Source: TS 36.213 Table 8.6.1-1 "Modulation, TBS index and redundancy version table for PUSCH",
taken from ETSI TS 136 213 **V19.5.0 (Release 19)**. The table is identical to V10.13.0 (Release 10)
and to the Release 8 mapping: I_MCS 0-10 is QPSK with I_TBS = I_MCS, 11-20 is 16QAM with
I_TBS = I_MCS-1, and 21-28 is 64QAM with I_TBS = I_MCS-2.

The spec gives no code rate for PUSCH MCS values, so the code rates below are computed:

- Code rate = (TBS + 24 + 24·C if C > 1) / G. This counts the transport block CRC24A and,
  when the block is segmented, one CRC24B per code block (TS 36.212 5.1.1, 5.1.2). Filler bits are ignored.
- G = nPRB · 12 · N_sym · Q_m. N_sym is 12 in a normal subframe (normal CP: 14 symbols minus 2 DMRS)
  and 11 in an SRS-shortened subframe (N_SRS = 1, TS 36.212 5.2.2.6).
- TBS comes from `lteTBS(nPRB, I_TBS)` (TS 36.213 Table 7.1.7.2.1-1). C comes from the
  code block segmentation (TS 36.212 5.1.2). G comes from `ltePUSCHIndices`. These are the same
  calls the generator makes (LTE Toolbox R2026a).
- Allocations: nPRB = 48 (generator default, PRB 1..48) and nPRB = 50 (all 50 RB, as in the
  36.104 10 MHz FRCs).
- **Bold** marks a code rate >= 0.93. Rates at or above 0.93 are not decodable in practice (no spec
  limit for UL; 0.93 is the DL "may skip decoding" threshold of TS 36.213 7.1.7). Rates above 1 are impossible.
- "16QAM-only" columns: a UE that does not support UL 64QAM, or that is configured for QPSK/16QAM
  only, uses Q_m = min(4, Q'_m) with the **same I_TBS** (TS 36.213 8.6.1). For MCS 21-28 that
  raises the code rate by 1.5x. The generator always uses Q'_m (64QAM) and has no
  16QAM-only option.

| I_MCS | Q'_m | Q_m (no UL 64QAM) | I_TBS | rv_idx | TBS 48 PRB | C | rate 48, normal | rate 48, shortened | rate 48, 16QAM-only normal | rate 48, 16QAM-only shortened | TBS 50 PRB | C | rate 50, normal | rate 50, shortened | rate 50, 16QAM-only normal | rate 50, 16QAM-only shortened |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 0 | 2 | 2 | 0 | 0 | 1320 | 1 | 0.097 | 0.106 | — | — | 1384 | 1 | 0.098 | 0.107 | — | — |
| 1 | 2 | 2 | 1 | 0 | 1736 | 1 | 0.127 | 0.139 | — | — | 1800 | 1 | 0.127 | 0.138 | — | — |
| 2 | 2 | 2 | 2 | 0 | 2152 | 1 | 0.157 | 0.172 | — | — | 2216 | 1 | 0.156 | 0.170 | — | — |
| 3 | 2 | 2 | 3 | 0 | 2792 | 1 | 0.204 | 0.222 | — | — | 2856 | 1 | 0.200 | 0.218 | — | — |
| 4 | 2 | 2 | 4 | 0 | 3496 | 1 | 0.255 | 0.278 | — | — | 3624 | 1 | 0.253 | 0.276 | — | — |
| 5 | 2 | 2 | 5 | 0 | 4264 | 1 | 0.310 | 0.338 | — | — | 4392 | 1 | 0.307 | 0.335 | — | — |
| 6 | 2 | 2 | 6 | 0 | 4968 | 1 | 0.361 | 0.394 | — | — | 5160 | 1 | 0.360 | 0.393 | — | — |
| 7 | 2 | 2 | 7 | 0 | 5992 | 1 | 0.435 | 0.475 | — | — | 6200 | 2 | 0.436 | 0.475 | — | — |
| 8 | 2 | 2 | 8 | 0 | 6712 | 2 | 0.491 | 0.535 | — | — | 6968 | 2 | 0.489 | 0.533 | — | — |
| 9 | 2 | 2 | 9 | 0 | 7480 | 2 | 0.546 | 0.596 | — | — | 7992 | 2 | 0.560 | 0.611 | — | — |
| 10 | 2 | 2 | 10 | 0 | 8504 | 2 | 0.620 | 0.677 | — | — | 8760 | 2 | 0.613 | 0.669 | — | — |
| 11 | 4 | 4 | 10 | 0 | 8504 | 2 | 0.310 | 0.338 | — | — | 8760 | 2 | 0.307 | 0.335 | — | — |
| 12 | 4 | 4 | 11 | 0 | 9528 | 2 | 0.347 | 0.379 | — | — | 9912 | 2 | 0.347 | 0.378 | — | — |
| 13 | 4 | 4 | 12 | 0 | 11064 | 2 | 0.403 | 0.439 | — | — | 11448 | 2 | 0.400 | 0.436 | — | — |
| 14 | 4 | 4 | 13 | 0 | 12216 | 2 | 0.444 | 0.485 | — | — | 12960 | 3 | 0.453 | 0.495 | — | — |
| 15 | 4 | 4 | 14 | 0 | 13536 | 3 | 0.493 | 0.538 | — | — | 14112 | 3 | 0.493 | 0.538 | — | — |
| 16 | 4 | 4 | 15 | 0 | 14688 | 3 | 0.535 | 0.583 | — | — | 15264 | 3 | 0.533 | 0.582 | — | — |
| 17 | 4 | 4 | 16 | 0 | 15840 | 3 | 0.576 | 0.629 | — | — | 16416 | 3 | 0.573 | 0.625 | — | — |
| 18 | 4 | 4 | 17 | 0 | 17568 | 3 | 0.639 | 0.697 | — | — | 18336 | 3 | 0.640 | 0.698 | — | — |
| 19 | 4 | 4 | 18 | 0 | 19080 | 4 | 0.694 | 0.758 | — | — | 19848 | 4 | 0.693 | 0.756 | — | — |
| 20 | 4 | 4 | 19 | 0 | 20616 | 4 | 0.750 | 0.818 | — | — | 21384 | 4 | 0.747 | 0.815 | — | — |
| 21 | 6 | 4 | 19 | 0 | 20616 | 4 | 0.500 | 0.545 | 0.750 | 0.818 | 21384 | 4 | 0.498 | 0.543 | 0.747 | 0.815 |
| 22 | 6 | 4 | 20 | 0 | 22152 | 4 | 0.537 | 0.586 | 0.806 | 0.879 | 22920 | 4 | 0.533 | 0.582 | 0.800 | 0.873 |
| 23 | 6 | 4 | 21 | 0 | 24496 | 5 | 0.594 | 0.648 | 0.891 | **0.972** | 25456 | 5 | 0.593 | 0.646 | 0.889 | **0.970** |
| 24 | 6 | 4 | 22 | 0 | 25456 | 5 | 0.617 | 0.673 | 0.926 | **1.010** | 27376 | 5 | 0.637 | 0.695 | **0.956** | **1.042** |
| 25 | 6 | 4 | 23 | 0 | 27376 | 5 | 0.664 | 0.724 | **0.995** | **1.086** | 28336 | 5 | 0.659 | 0.719 | **0.989** | **1.079** |
| 26 | 6 | 4 | 24 | 0 | 29296 | 5 | 0.710 | 0.774 | **1.065** | **1.162** | 30576 | 5 | 0.711 | 0.776 | **1.067** | **1.164** |
| 27 | 6 | 4 | 25 | 0 | 30576 | 5 | 0.741 | 0.808 | **1.111** | **1.212** | 31704 | 6 | 0.738 | 0.805 | **1.107** | **1.207** |
| 28 | 6 | 4 | 26 | 0 | 35160 | 6 | 0.852 | 0.929 | **1.278** | **1.394** | 36696 | 6 | 0.853 | **0.931** | **1.280** | **1.396** |
| 29 | reserved | | reserved | 1 | | | | | | | | | | | | |
| 30 | reserved | | reserved | 2 | | | | | | | | | | | | |
| 31 | reserved | | reserved | 3 | | | | | | | | | | | | |

I_MCS 29-31 carry no new modulation or TBS. They signal rv_idx 1/2/3 for an adaptive retransmission;
Q_m and TBS come from the earlier grant for the same transport block (TS 36.213 8.6.1, 8.6.2).
I_MCS 29 is also used for aperiodic CSI without UL-SCH when the conditions of 8.6.1 hold. The generator
accepts only I_MCS 0-28 with rv = 0, which matches the rv_idx = 0 column for new transmissions.

Sanity check against the 36.104 Annex A 10 MHz FRCs (values from LTE Toolbox `lteRMCUL`, not
checked against the 36.104 tables): A3-5 (QPSK, 50 RB) TBS 5160 is I_TBS 6. A4-6 (16QAM)
TBS 21384 is I_TBS 19. A5-5 (64QAM) TBS 36696 is I_TBS 26. All three match the 50-PRB column.

## Notes

- **UL 256QAM:** Release 14 added TS 36.213 Table 8.6.1-3, used when the UE supports UL 256QAM and is
  configured with Enable256QAM. The generator does not support it (no `Enable256QAM`, max Q_m = 6).
- **UE categories with UL 64QAM** (TS 36.306 V19.3.0, Table 4.1-2 "Support for 64QAM in UL"):
  - ue-Category 5 and 8 support it.
  - Categories 1-4, 6, 7 and 9-12 do not.
  - With ue-CategoryUL (Table 4.1A-2), UL categories 5, 8 and 13-26 support it. M1, M2, 0, 1bis, 3 and 7 do not.
  - So a typical Cat 3/4/6 phone uses the 16QAM-only columns for I_MCS 21-28.
- **UE maximum UL-SCH TB size** (same table): Category 1 is limited to 5160 bits, which is
  I_MCS <= 6 at 48/50 PRB. Category 2 is limited to 25456 bits, which is I_MCS <= 24 at 48 PRB
  and <= 23 at 50 PRB. Categories 3, 4 and 6 are limited to 51024 bits, which does not restrict this table.

## Sources

- [ETSI TS 136 213 V19.5.0 (3GPP TS 36.213 Rel-19)](https://www.etsi.org/deliver/etsi_ts/136200_136299/136213/19.05.00_60/ts_136213v190500p.pdf): 8.6.1, Table 8.6.1-1, Table 8.6.1-3, 8.6.2, 7.1.7
- [ETSI TS 136 213 V10.13.0 (Rel-10)](https://www.etsi.org/deliver/etsi_ts/136200_136299/136213/10.13.00_60/ts_136213v101300p.pdf): Table 8.6.1-1 for comparison
- [ETSI TS 136 212 V10.9.0](https://www.etsi.org/deliver/etsi_ts/136200_136299/136212/10.09.00_60/ts_136212v100900p.pdf): 5.1.1, 5.1.2, 5.2.2.6
- [ETSI TS 136 306 V19.3.0](https://www.etsi.org/deliver/etsi_ts/136300_136399/136306/19.03.00_60/ts_136306v190300p.pdf): Tables 4.1-2 and 4.1A-2
