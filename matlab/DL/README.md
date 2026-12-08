# genLteDownlink

Generates a **fully loaded LTE FDD downlink**, a base station transmitting OFDM on one antenna port. In this project it is the self-interference signal. The output is a baseband `.fc32` IQ file that can be looped without a gap.

The waveform is built with the MATLAB LTE Toolbox, and each run checks itself by decoding the file it wrote. You get the transmitted signal and an exact reference for offline analysis.

## Requirements

- MATLAB (tested on R2026a)
- LTE Toolbox
- Signal Processing Toolbox (only for the plot; use `'plot', false` without it)

## Quick start

```matlab
cd matlab/DL                          % from the repo root (thesis_code)

genLteDownlink()                      % defaults: 10 MHz cell, all 50 PRB, 16QAM, 8 frames
```

This writes three files to `./DL_generated/` under the **current MATLAB folder**. To run it from elsewhere, use `addpath('<repo>/matlab/DL')` and set `'outFile'`. The generated files are git-ignored: they are large, and the default seed (`rngSeed = 1`) regenerates the same signal.

It prints a summary:

```
LTE downlink written: .../DL_generated/lte_dl_50RB_cell241_mcs10_cfi1_8fr.fc32
  15.36 MS/s, 1228800 samples (80.0 ms), fc 763.000 MHz (metadata)
  50 RB cell 241, 1 port, CFI 1, Ng Sixth
  PDSCH PRB 0-49, MCS 10 (16QAM), TBS 7992 bits, code rate <= 0.28, in 80/80 subframes
  98.7% of resource elements used
  peak -1.00 dBFS, RMS -12.30 dBFS, PAPR 11.3 dB
  windowing 6 samples: worst EVM 1.4% (limit 12.5% for 16QAM)
  verify: MIB 8/8, CFI 80/80, PDCCH 80/80, PDSCH CRC 80/80, bit errors 0, grid EVM -154.3 dB -> PASS
```

## What is in the signal

| Signal / channel | Where | Content |
|---|---|---|
| CRS | every subframe | Cell reference signals, port 0 |
| PSS, SSS | subframes 0 and 5 | Cell ID |
| PBCH | subframe 0 | MIB: bandwidth, PHICH configuration, frame number (SFN) |
| PCFICH | every subframe | CFI (size of the control region) |
| PHICH | every subframe | One ACK per PHICH group |
| PDCCH | every subframe | One DCI format 1 for the test RNTI; the unused CCEs are filled with random QPSK |
| PDSCH | every subframe | Random data, a new transport block each time |

Every transmitted resource element has the same average power, and one gain is used for the whole file. The elements that LTE leaves empty (for example beside PSS/SSS) are zero, which is why 98.7% and not 100% are used.

## Changing parameters

Any parameter can be overridden by name/value, by a struct, or both:

```matlab
genLteDownlink('mcs', 20, 'CFI', 2)

cfg = genLteDownlink('defaults');       % full default struct
cfg.NCellID = 212;
genLteDownlink(cfg, 'nFrames', 16)      % struct first, then name/value pairs

[waveform, info] = genLteDownlink(...); % waveform = exactly what is in the .fc32
```

Parameter names are not case-sensitive. An unknown name or an invalid value stops with an error explaining what is allowed.

### Parameters

| Group | Parameter | Default | Meaning |
|---|---|---|---|
| Cell | `NDLRB` | `50` | Carrier bandwidth in RB: 6, 15, 25, 50, 75, 100 (1.4, 3, 5, 10, 15, 20 MHz). Also sets the sample rate (see below). |
| | `NCellID` | `241` | Physical cell ID 0–503. Same default as `genLteUplink`. |
| | `CyclicPrefix` | `'Normal'` | `'Normal'` or `'Extended'` |
| | `CFI` | `1` | Control region size, 1–3 (OFDM symbols; one more at 6 RB) |
| | `Ng` | `'Sixth'` | PHICH resources: `'Sixth'`, `'Half'`, `'One'`, `'Two'` |
| | `PHICHDuration` | `'Normal'` | `'Normal'` or `'Extended'`. Extended needs at least 3 control symbols. |
| Timing | `nFrames` | `8` | Number of 10 ms radio frames, a multiple of 8 up to 1024 (see Looping) |
| | `activeSubframes` | `0:9` | Subframes of each frame that carry PDSCH. The others still carry CRS, sync and control. |
| PDSCH | `RNTI` | `4660` | C-RNTI (0x1234) for the DCI and the PDSCH scrambling |
| | `prbStart` | `0` | First PRB (0-based), at the start of a resource block group (RBG) |
| | `nPRB` | `[]` | Number of PRBs, in whole RBGs; `[]` fills the carrier up to the band edge |
| | `mcs` | `10` | I_MCS 0–28 (TS 36.213 Table 7.1.7.1-1): 0–9 QPSK, 10–16 16QAM, 17–28 64QAM |
| Control | `pdcchFormat` | `2` | PDCCH format 0–3 = 1, 2, 4, 8 CCE for the DCI |
| | `fillControl` | `true` | Fill the unused CCEs and send PHICH |
| OFDM | `nfft` | `[]` | FFT size; `[]` uses the LTE Toolbox default. Otherwise a multiple of 128 larger than 12 × `NDLRB`. |
| | `windowing` | `[]` | OFDM windowing length in samples; `[]` uses the LTE Toolbox default |
| Level | `normalization` | `'peak'` | `'peak'` or `'rms'` |
| | `targetdBFS` | `-1` | Target peak (or RMS) relative to full scale 1.0 |
| Output | `centerFreqHz` | `763e6` | **Metadata only** (JSON and plot axis); see below |
| | `rngSeed` | `1` | Payload seed for repeatable files; `[]` uses MATLAB's global random stream |
| | `outFile` | `''` | Output path; `''` builds a name from the settings under `./DL_generated/` |
| | `saveJson`, `saveMat` | `true` | Write the sidecar files |
| Checks | `verify` | `true` | Decode the written file and check MIB, CFI, DCI, CRC and bit errors |
| | `plot` | `true` | Plot the resource grid, spectrum and envelope |

### Things that are easy to get wrong

- **Centre frequency is not in the file.** The `.fc32` is complex baseband. `centerFreqHz` only labels the JSON and the plot.
- **Automatic file names can collide.** The name holds only the bandwidth, cell ID, MCS, CFI and number of frames. Runs that differ in anything else (e.g. `nfft` or `activeSubframes`) overwrite each other, so set `'outFile'` for them.
- **The MCS table is not the uplink one.** MCS 10 is 16QAM here but QPSK in `genLteUplink`.
- **The sample rate follows `NDLRB`** (or `nfft` × 15 kHz if you set it). The JSON records it.

  | NDLRB | 6 | 15 | 25 | 50 | 75 | 100 |
  |---|---|---|---|---|---|---|
  | Sample rate (MS/s) | 1.92 | 3.84 | 7.68 | 15.36 | 30.72 | 30.72 |

- **PRBs come in groups.** DCI format 1 allocates whole RBGs: 1 PRB at 6 RB, 2 at 15 and 25 RB, 3 at 50 RB, 4 at 75 and 100 RB. For example, `'prbStart', 12, 'nPRB', 24` is valid at 50 RB and `'nPRB', 10` is not.
- **High MCS can be rejected.** The code rate must be at most 0.93 (TS 36.213 7.1.7). Subframe 0 has the least room because of PBCH, PSS and SSS. At 50 RB with the default settings the highest MCS is 28 for CFI 1 and 27 for CFI 2 and 3.
- **Small bandwidths have few CCEs.** The default `pdcchFormat` of 2 does not fit at 6 or 15 RB with CFI 1. Raise `CFI` or lower `pdcchFormat`.
- **Long windowing distorts the signal.** The script measures the EVM at both ends of the EVM window (TS 36.104 Annex E, without its equalizer) and stops if it is above the limit: 17.5% for QPSK, 12.5% for 16QAM, 8% for 64QAM.
- **Clipping.** OFDM has a PAPR of about 11–13 dB, higher than the uplink. With `'rms'` normalization, a `targetdBFS` above about −12 clips, and the script stops with an error.

## Output files

All three share a base name.

| File | Contents |
|---|---|
| `.fc32` | The IQ samples |
| `.json` | What the samples are: sample rate, centre frequency, format, LTE parameters, scaling, verification result. Raw IQ has no header, so keep this with the `.fc32`. |
| `.mat` | Reference for offline analysis: transmitted resource grid (`grid`), transport blocks (`trBlocks`), `sfActive`, scaling `gain`, `enb`/`pdsch` configs, `cfg`, `meta`, and the waveform |

Disable either sidecar with `'saveJson', false` or `'saveMat', false`.

**`.fc32` format:** interleaved complex float32, little-endian, no header: `I0 Q0 I1 Q1 …`, 8 bytes per sample, full scale ±1.0. This is the same format as `genLteUplink`, GNU Radio's `gr_complex` and the srsRAN IQ files.

### Looping

The file is `nFrames` × 10 ms of LTE with no preamble and no gap, and LTE starts at sample 0. It is made to be repeated:

- The last OFDM symbol is windowed into the first one, so there is no step at the loop.
- `nFrames` is a multiple of 8. This keeps the 40 ms PBCH period intact, and the new-data indicator (NDI) of every HARQ process still toggles across the loop.
- The frame number (SFN) restarts at 0 in each loop.

### Playing it back

- **GNU Radio / USRP:** File Source (repeat on) → USRP Sink at the sample rate from the JSON, without a Throttle block.
- **AWG (Keysight M8195A):** the `.fc32` **cannot be loaded directly**. The AWG needs a real waveform, already at 763 MHz, sampled at GSa/s rates. That export is not written yet.

## Reading the files back

MATLAB:

```matlab
fid = fopen('lte_dl.fc32', 'r', 'ieee-le');
r = fread(fid, [2 Inf], 'float32=>single');  fclose(fid);
x = complex(r(1,:), r(2,:)).';

meta = jsondecode(fileread('lte_dl.json'));
ref  = load('lte_dl.mat');                    % ref.grid, ref.trBlocks, ref.enb, ref.pdsch, ...
```

Python:

```python
import json, numpy as np
x = np.fromfile('lte_dl.fc32', dtype=np.complex64)
meta = json.load(open('lte_dl.json'))
fs = meta['sampleRateHz']
```

## Relation to the customized srsRAN (VRI_software)

The channel chain follows `transmit_channel()` in `app/src/transmit.cc`, with these differences:

| | srsRAN (`transmit.cc`) | `genLteDownlink` defaults |
|---|---|---|
| PDSCH | Not in subframes 0 and 5 | All subframes |
| Gain | Set per subframe; 0 and 5 are about 17 dB higher at 50 RB | One gain for the whole file |
| PHICH, unused CCEs | Not sent | Sent / filled |
| PDCCH | 1 CCE | 4 CCE (`pdcchFormat` 2) |
| Sample rate at 50 RB | 11.52 MS/s | 15.36 MS/s |
| HARQ process, NDI | Always 0 | 8 processes, NDI toggles |
| Cell ID, CFI, Ng | From the cell it found | Set by parameters |

To get the same channels, PDCCH size and sample rate as srsRAN at 50 RB:

```matlab
genLteDownlink('activeSubframes', [1:4 6:9], 'fillControl', false, ...
               'pdcchFormat', 0, 'nfft', 768, ...  % plus NCellID, CFI and Ng of the cell
               'outFile', 'DL_generated/lte_dl_srsran_style.fc32')
```

### Decoding a file with srsRAN

`pdsch_ue` can decode a file as an independent check. Its file mode assumes `Ng = 'One'`, and this srsRAN build uses an FFT size of 768 at 50 RB, so generate the file for it:

```matlab
genLteDownlink('Ng', 'One', 'nfft', 768, 'outFile', 'srs_test.fc32')
```

```bash
<VRI_software>/build/lib/examples/pdsch_ue -i srs_test.fc32 -p 50 -P 1 -c 241 -r 1234 -n 80 -d -v
```

Each decoded subframe prints `TB decoded OK`. The first subframe is used to read the MIB, so 79 of the 80 are decoded. `-r` is the RNTI in hex.

## Scope

- FDD only, one antenna port (transmission mode 1), one UE.
- No SIB1, other system information or paging. A UE can find the cell but not camp on it.
- Every subframe carries a new transport block with RV 0. There are no HARQ retransmissions.
- MCS up to 64QAM (no 256QAM).
- The EVM and level figures describe the digital file, not the signal after the transmitter.
