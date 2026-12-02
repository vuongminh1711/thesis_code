# genLteUplink

Generates a representative **LTE FDD uplink**, a UE transmitting SC-FDMA PUSCH with DMRS and optional SRS. The output is an `.fc32` IQ file that a USRP (via GNU Radio or UHD) can play back.

The waveform is built with the MATLAB LTE Toolbox, and each run checks itself by decoding the file it wrote. You get the transmitted signal and an exact reference for offline analysis (EVM, BER, self-interference cancellation).

## Requirements

- MATLAB (tested on R2026a)
- LTE Toolbox
- Signal Processing Toolbox (only for the plot; use `'plot', false` without it)

## Quick start

```matlab
cd matlab/UL                          % from the repo root (thesis_code)

genLteUplink()                        % defaults: 10 MHz cell, 48 PRB QPSK, 10 frames
```

This writes three files to `./UL generated/` under the **current MATLAB folder**, so run it from `matlab/UL` to keep them in `matlab/UL/UL generated/`. To run it from elsewhere, use `addpath('<repo>/matlab/UL')` and set `'outFile'`. The `UL generated/` folders are git-ignored: the files are large and the default seed (`rngSeed = 1`) regenerates them exactly.

It prints a summary:

```
LTE uplink written: .../UL generated/lte_ul_50RB_prb1-48_mcs10_10fr.fc32
  15.36 MS/s, 1553664 samples (101.2 ms), fc 763.000 MHz (metadata)
  50 RB cell 241 | PUSCH PRB 1-48, MCS 10 (QPSK), TBS 8504 bits, code rate ~0.62
  100/100 subframes with PUSCH, 0 with SRS
  preamble 2304 samples + 15360 guard; LTE starts at sample 17664 (0-based)
  peak -1.00 dBFS, RMS -9.10 dBFS, PAPR 8.1 dB
  verify: 100/100 subframes decoded, CRC fails 0, bit errors 0, grid EVM -154.4 dB -> PASS
```

## Changing parameters

Any parameter can be overridden by name/value, by a struct, or both:

```matlab
genLteUplink('mcs', 15, 'prbStart', 13, 'nPRB', 24)

cfg = genLteUplink('defaults');       % full default struct
cfg.srsEnable = true;
cfg.activeSubframes = [1 2 3 6 7 8];
genLteUplink(cfg, 'nFrames', 50)      % struct first, then name/value pairs

[waveform, info] = genLteUplink(...); % waveform = exactly what is in the .fc32
```

Parameter names are not case-sensitive. An unknown name or an invalid value stops with an error explaining what is allowed.

### Parameters

| Group | Parameter | Default | Meaning |
|---|---|---|---|
| Cell / UE | `NULRB` | `50` | Carrier bandwidth in RB: 6, 15, 25, 50, 75, 100 (1.4, 3, 5, 10, 15, 20 MHz). Also sets the sample rate (see below). |
| | `NCellID` | `241` | Physical cell ID 0–503. Match the DL cell. |
| | `RNTI` | `4660` | C-RNTI (0x1234) used for PUSCH scrambling |
| | `CyclicPrefix` | `'Normal'` | `'Normal'` or `'Extended'` |
| Timing | `nFrames` | `10` | Number of 10 ms radio frames in the file |
| | `activeSubframes` | `0:9` | Subframes of each frame that carry PUSCH; the others are silent (DTX) |
| PUSCH | `prbStart` | `1` | First PRB (0-based) |
| | `nPRB` | `48` | Number of PRBs. Must be 2^a·3^b·5^c (1–6, 8, 9, 10, 12, 15, 16, 18, 20, 24, 25, 27, 30, 32, 36, 40, 45, 48, 50, …) |
| | `mcs` | `10` | I_MCS 0–28 (TS 36.213 Table 8.6.1-1): 0–10 QPSK, 11–20 16QAM, 21–28 64QAM |
| | `rv` | `0` | Redundancy version 0–3 |
| DMRS | `groupHopping` | `'Off'` | `'Off'`, `'Group'` or `'Sequence'` |
| | `seqGroup` | `0` | Sequence-group shift Δss, 0–29 |
| | `cyclicShift` | `0` | n_DMRS^(1), 0–7 (cell-specific) |
| | `dynCyclicShift` | `0` | n_DMRS^(2), 0–7 (from DCI format 0) |
| SRS | `srsEnable` | `false` | Add periodic sounding reference signals |
| | `srsSubframeConfig` | `3` | Cell-specific SRS subframes, 0–15 (3 = every 5 ms). PUSCH drops its last symbol in these subframes. |
| | `srsConfigIdx` | `7` | UE-specific I_SRS (7 = every 10 ms, offset 0) |
| | `srsBWConfig`, `srsBW`, `srsHoppingBW` | `1`, `0`, `0` | C_SRS, B_SRS, b_hop |
| | `srsTxComb`, `srsFreqDomPos`, `srsCyclicShift` | `0`, `0`, `0` | k_TC, n_RRC, n_SRS^CS |
| Waveform | `windowing` | `[]` | SC-FDMA windowing length in samples; `[]` uses the LTE Toolbox default |
| Preamble | `preambleEnable` | `true` | Put an alignment marker before the LTE frames |
| | `preambleRoot` | `25` | Zadoff-Chu root |
| | `preambleRepeats` | `2` | Identical symbols back to back (allows a CFO estimate) |
| | `preambleGuardSec` | `1e-3` | Silence between the preamble and the first subframe |
| Level | `normalization` | `'peak'` | `'peak'` or `'rms'` |
| | `targetdBFS` | `-1` | Target peak (or RMS of the active LTE part) relative to full scale 1.0 |
| Output | `centerFreqHz` | `763e6` | **Metadata only** (JSON and plot axis); see below |
| | `rngSeed` | `1` | Payload seed for repeatable files; `[]` uses MATLAB's global random stream |
| | `outFile` | `''` | Output path; `''` builds a name from the settings under `./UL generated/` |
| | `saveJson`, `saveMat` | `true` | Write the sidecar files |
| Checks | `verify` | `true` | Demodulate and decode the written file and report CRC, bit errors and EVM |
| | `plot` | `true` | Plot the resource grid, spectrum and envelope |

### Things that are easy to get wrong

- **Centre frequency is not in the file.** The `.fc32` is complex baseband. The RF frequency is whatever you set on the USRP; `centerFreqHz` only labels the JSON and the plot.
- **Carrier bandwidth and UE bandwidth are different things.** `NULRB` is the cell's uplink carrier, normally the same as the downlink. `prbStart`/`nPRB` set how much of it this UE occupies (`nPRB × 180 kHz`). A real UE is usually given only part of the carrier; the default of 48 PRB represents a single UE using the whole cell. For a more typical UE, keep `NULRB` and reduce `nPRB`, e.g. `'prbStart', 13, 'nPRB', 24`.
- **The sample rate follows `NULRB`.** It does not change with `nPRB`.

  | NULRB | 6 | 15 | 25 | 50 | 75 | 100 |
  |---|---|---|---|---|---|---|
  | Sample rate (MS/s) | 1.92 | 3.84 | 7.68 | 15.36 | 23.04 | 30.72 |

  The USRP and GNU Radio must use the same rate. The JSON records it.
- **Clipping.** With `'rms'` normalization a high `targetdBFS` can push peaks above full scale. The script stops with an error instead of writing a clipped file. SC-FDMA PAPR is typically 8–10 dB.

## Output files

All three share a base name.

| File | Needed for playback | Contents |
|---|---|---|
| `.fc32` | yes | The IQ samples |
| `.json` | no | What the samples are: sample rate, centre frequency, format, LTE parameters, where the LTE part starts, scaling, verification result. Raw IQ has no header, so keep this with the `.fc32`. |
| `.mat` | no | Reference for offline analysis: transmitted resource grid (`grid`), transport blocks (`trBlocks`), per-subframe flags (`sfActive`, `sfShortened`, `sfSrs`), scaling `gain`, `ue`/`pusch`/`srs` configs, and the waveform. Needed for EVM, BER and cancellation measurements. |

Disable either sidecar with `'saveJson', false` or `'saveMat', false`.

### `.fc32` format

Interleaved complex float32, little-endian, no header: `I0 Q0 I1 Q1 …`, 8 bytes per sample, full scale ±1.0. This is GNU Radio's `gr_complex` and the same format as srsRAN's `pdsch_enodeb -o`. UHD converts it to `sc16` for the radio.

### File layout

```
| preamble | guard (zeros) | LTE frame 0 | LTE frame 1 | ... | LTE frame nFrames-1 |
0          2304            17664                                                   (defaults, 0-based samples)
```

`lteStartSample` in the JSON gives the first LTE sample. With `'preambleEnable', false` the file is pure LTE and starts at sample 0.

The preamble is **not part of LTE**. It is a Zadoff-Chu symbol confined to the LTE channel bandwidth, so you can find the uplink in a capture by cross-correlation. Its repeated symbols also allow a frequency-offset estimate. A real eNB would not decode it.

## Playing it back

GNU Radio, one process driving the USRP:

```
File Source (fc32, repeat = yes) -> USRP Sink   (sample rate from the JSON, e.g. 15.36e6)
```

- **No Throttle block** when a USRP is in the flowgraph; the radio sets the pace.
- With repeat on, the whole file loops, so the preamble and guard come back every `durationSec` (about 101 ms with the defaults).
- The guard and any DTX subframes are exact zeros. In a GNU Radio waterfall they appear as dark rows. That is expected and is not a dropout.

## Reading the files back

MATLAB:

```matlab
fid = fopen('lte_ul.fc32', 'r', 'ieee-le');
r = fread(fid, [2 Inf], 'float32=>single');  fclose(fid);
x = complex(r(1,:), r(2,:)).';

meta = jsondecode(fileread('lte_ul.json'));
lte  = x(meta.lteStartSample + 1 : end);      % LTE part (JSON index is 0-based)

ref = load('lte_ul.mat');                     % ref.grid, ref.trBlocks, ref.ue, ref.pusch, ...
```

Python:

```python
import json, numpy as np
x = np.fromfile('lte_ul.fc32', dtype=np.complex64)
meta = json.load(open('lte_ul.json'))
lte = x[meta['lteStartSample']:]
fs = meta['sampleRateHz']
```

To decode a captured uplink in MATLAB, divide by `ref.gain`, then use `lteSCFDMADemodulate(ref.ue, ...)` followed by `ltePUSCHDecode` and `lteULSCHDecode`. Set `ue.NFrame`, `ue.NSubframe` and `ue.Shortened` per subframe from `ref.sfShortened`. The verification block in `genLteUplink.m` shows the full sequence.

## Scope

- FDD only (no TDD special subframes).
- Single antenna, single layer.
- PUSCH data only. No PUCCH, PRACH or UCI (CQI/ACK) multiplexing.
- Every subframe carries a new transport block with RV `rv`. There are no HARQ retransmissions.
- Open loop: there is no timing advance or power control, and no link to a real eNB.
