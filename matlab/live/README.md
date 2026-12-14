# Live uplink test on one USRP X310

Transmits the LTE uplink from `genLteUplink` on X310 RF0 and captures the signal after the canceller on RF1. Each capture is measured with `analyzeLteUplink`, either live in a dashboard or later from saved files.

```
AWG ── LTE downlink (self-interference) ──┐      AWG copy of the downlink ──> canceller
                                          v
X310 RF0 ── LTE uplink (SOI) ──>  [ channel + canceller ]  ──> X310 RF1 ──> MATLAB
```

All transmitting and receiving happens in one MATLAB program, because only one program can use the X310 at a time. RF0 loops the uplink in the background (`transmitRepeat`) while RF1 captures (`comm.SDRuReceiver`).

**The radio calls have not been run on hardware yet.** They follow the MATLAB R2026a documentation, and the objects build with these settings. The rest has been tested end to end with the simulated radio (`backend 'sim'`).

## Requirements

- MATLAB R2026a or later, with Communications Toolbox, LTE Toolbox, Signal Processing Toolbox and the Wireless Testbench Support Package for NI USRP Radios (`transmitRepeat` needs R2026a)
- USRP X310 with two WBX daughterboards, on 1 GbE at `192.168.10.2`
- The default Ettus FPGA image, at the UHD version MATLAB ships with
- `../UL/genLteUplink.m` and `../UL/analyzeLteUplink.m` (added to the path automatically)

## Files

| File | What it does |
|---|---|
| `main.m` | Settings, then one call to `runUplink(cfg)`. The only file you normally edit. |
| `runUplink.m` | Picks or generates the reference, opens the radio and runs the mode. On return, on an error and on Ctrl-C, it stops TX and releases the radio. |
| `liveUplinkLoop.m` | Live loop: capture a snapshot, analyze it, update the dashboard, repeat. |
| `X310Link.m` | The X310: TX on channel 1 (RF0, TX/RX port), RX on channel 2 (RF1, RX2 port). |
| `SimLink.m` | Simulated radio with the same functions as `X310Link` (CFO, noise, residual interference, DC offset, dropped samples). |

## Quick start

1. Close GNU Radio and any `uhd_*` tool, so nothing else holds the radio.
2. Check that MATLAB sees the radio: `findsdru("192.168.10.2", StatusOnly=false)`. If it does not, load the FPGA image with `sdruload('Device', 'x310', 'IPAddress', '192.168.10.2')`.
3. Open `main.m`, set `cfg.mode` and `cfg.backend`, and run it (F5, or `run main.m` from any folder).

`main.m` is a script and takes no arguments. Every setting is in its config block.

## Which reference is used

The reference is the uplink that is transmitted and measured against. `main.m` chooses it in this order:

1. **`cfg.refName` is set:** that file is used as is, with no other checks. Give a name in `../UL/UL_generated/` (e.g. `'lte_ul_50RB_prb1-48_mcs10_10fr'`) or a full path; the extension is optional. If the `.mat` or `.json` is missing, the run stops with `runUplink:refNotFound`.
2. **`cfg.refName` is empty (`''`):** the uplink is described by `cfg.gen`:
   ```matlab
   cfg.gen.NULRB    = 50;    % carrier in RB (sets the sample rate)
   cfg.gen.prbStart = 1;     % first PUSCH PRB
   cfg.gen.nPRB     = 48;    % number of PUSCH PRBs
   cfg.gen.mcs      = 10;
   cfg.gen.nFrames  = 10;    % frames in one loop
   cfg.gen.srsEnable = true; % optional: any other genLteUplink parameter
   ```
   - `../UL/UL_generated/` is searched for a reference with exactly these settings (all other genLteUplink parameters at their defaults). If one is found, it is used and nothing is generated.
   - If none is found, one is generated.
   - To keep references in another folder, add `cfg.refDir = '<folder>'` to `main.m`.
   - Only references made by the current `genLteUplink.m` count. After the generator is changed, older files are not reused.

**File names:** a generated reference gets genLteUplink's usual name, `lte_ul_<RB>RB_prb<first>-<last>_mcs<N>_<frames>fr`. If any other setting differs from the defaults (SRS, hopping, seed, ...), a short tag of those settings is appended, e.g. `lte_ul_50RB_prb1-48_mcs10_10fr_3fa91c02`. The same settings therefore always give the same name, and different signals never share one. If that file already exists but is outdated (older generator), it is overwritten; captures recorded against the old version then no longer match it.

## Modes

### `live`: near-real-time measurement

Loops the uplink and repeats: capture `cfg.live.snapshotMs` (40 ms) from RF1, analyze it, update the dashboard. Close the figure to stop.

- Analysis takes about 50 ms of CPU per 1 ms subframe, so a 40 ms snapshot refreshes about every 3 s. It is for tuning (gains, canceller), not for the final numbers.
- Every snapshot is synced on its own. A snapshot that contains a PRACH (one per loop of the reference) syncs on it; otherwise it syncs on the DMRS.
- A snapshot with dropped samples is skipped (a gap would break timing and give a wrong EVM).
- When the uplink is buried (canceller off, gain too low) the status shows "no sync" and the loop keeps going.
- Console: one line per snapshot with RX level, EVM, SINR, raw BER, BLER, carrier leakage and CFO, plus a `TX gap` line when the uplink paused between loops (also in the history, `txGapMs`). Set `cfg.live.quiet = false` for the full analyzer report.
- Dashboard: EVM and SINR per snapshot, raw BER and BLER per snapshot, the latest constellation, and the latest RF1 spectrum. The title shows the running total BLER.
- `cfg.live.recordDir`: if set, every analyzed snapshot is also saved there as `.fc32` + `.json`. With `cfg.live.recordOverwrite = true` (default) each run first deletes the `snap_*` files of the previous run, so the folder only holds the latest run.

### `record`: capture for offline analysis

Loops the uplink, waits `cfg.record.settleSec`, captures `cfg.record.seconds` (1 s by default) of continuous samples, saves them and analyzes the file with plots.

- Output: `../UL/UL_generated/captures/rx_<date>_<time>.fc32` + `.json` (radio settings, reference, time). The analysis is not saved; set `cfg.analysis.saveResults = true` to write `_analysis.mat/.json` next to it. The folder is git-ignored.
- 1 s is 15.36 M samples, 123 MB as fc32, held in memory during the capture.
- Analyze again later with any options:
  ```matlab
  r = analyzeLteUplink('lte_ul_50RB_prb1-48_mcs10_10fr', 'path/to/rx_....fc32', 'evmMode', 'annexF');
  ```
- Use these files for the thesis numbers.

### `depth`: cancellation depth

Uplink off. MATLAB asks you to switch the canceller off, then on (press Enter each time), captures `cfg.depth.ms` from RF1 each time and prints the in-band power (±NULRB·90 kHz) and the difference.

- The result is meaningful only while the "on" level is above the RX noise floor. Check the floor once with the AWG off.

## Radio settings (`cfg.radio`)

| Field | Default | Meaning |
|---|---|---|
| `ipAddress` | `"192.168.10.2"` | X310 address |
| `centerFreqHz` | `763e6` | Same as the AWG downlink (in-band full duplex) |
| `masterClockRate` | `184.32e6` | 184.32 MHz / 12 = 15.36 MS/s. The default 200 MHz cannot make the LTE rates. |
| `clockSource` | `'Internal'` | `'External'` when the 10 MHz reference is shared with the AWG (recommended) |
| `txChannel` / `rxChannel` | `1` / `2` | RF0 (slot A) transmits, RF1 (slot B) receives |
| `rxAntennaPort` | `'RX2'` | RF1 input port |
| `txGain` / `rxGain` | `10` / `15` dB | Start low and raise while watching the RX level |
| `samplesPerFrame` | `[]` | `[]` = 1 ms at the reference rate (15360 at 15.36 MS/s, 7680 at 7.68 MS/s) |
| `flushFrames` | `1` | Frames discarded at the start of each capture |

The sample rate comes from the reference (15.36 MS/s for 10 MHz).

**1 GbE:** TX and RX each carry 15.36 MS/s × 4 bytes = 61 MB/s. Ethernet is full duplex, so each direction runs at about half of the 125 MB/s. That works but leaves little margin: watch for `U` (TX underrun) and `O` (RX overrun) printed by UHD.

**WBX:** covers 763 MHz. RF0 transmits on its TX/RX port; RF1 receives on RX2.

## Simulation without a radio

Set `cfg.backend = 'sim'`. `cfg.sim` sets the impairments: `cfoHz`, `snrdB`, `interferencedB` (residual interference with the canceller on, relative to the uplink), `interferenceOffdB` (canceller off), `dcdBc`, `dropProb`. Use it to try settings and the workflow before going to the lab. Absolute dBFS levels in the simulation mean nothing (no ADC clipping).

## First run on the X310

1. Short reference (`cfg.gen.nFrames = 2`), low gains, attenuators between the ports.
2. `record` mode first, 1 s. In the analysis:
   - **TX gaps:** `transmitRepeat` streams from the PC. If it falls behind (CPU busy, 1 GbE), the uplink pauses, so far always where the loop restarts (1-7 ms of silence seen in live snapshots). The analyzer re-syncs on the next PRACH and prints `TX gap of ... ms`; the gap is not counted in EVM/BLER, but the last subframe before it can show a few % EVM from the TX stopping. Look also for `U` in the console.
   - **Gaps inside a loop** (samples lost elsewhere) are not re-synced: they still show as EVM/BLER spikes from that point on.
3. Then `live` mode. Compare a run with `cfg.live.pauseSec = 5`: if the `TX gap` lines disappear, the analysis is starving TX. (EVM/BLER no longer change with gaps between loops, since the analyzer re-syncs across them.)

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `X310Link:notFound` | Wrong IP or subnet, another program holds the radio, or the wrong FPGA image (`sdruload`) |
| "dropped samples" on every snapshot | 1 GbE or the PC cannot keep up: shorter snapshots, close other programs, check the network settings |
| "no sync" | Uplink buried: canceller off or not converged, TX gain too low, wrong frequency |
| "RX near full scale" | Lower `rxGain` or add attenuation; clipping ruins EVM |
| `runUplink:refNotFound` | `cfg.refName` points to a file that does not exist: fix the name, or set `cfg.refName = ''` to use `cfg.gen` |
| `runUplink:cfg` naming a `cfg.gen` field | Not a genLteUplink parameter (the message lists the valid ones) |
| EVM spikes that come and go | TX underruns while MATLAB analyzes (see "First run") |

## Limitations

- Near-real-time only: each snapshot is analyzed after it is captured, about 50× slower than real time.
- Separate snapshots do not share timing, so each one is synced from scratch. `syncOffset`/`cfoHz` from one snapshot cannot be reused for the next.
- The AWG and the canceller are set by hand (no Instrument Control Toolbox).
