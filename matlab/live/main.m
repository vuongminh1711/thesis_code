%MAIN IBFD uplink test on one USRP X310.
%   AWG        : LTE downlink = the self-interference (+ a copy to the canceller)
%   X310 RF0   : LTE uplink (SOI) from genLteUplink, looped with transmitRepeat
%   X310 RF1   : signal after the canceller, captured and analyzed here
%
%   Edit the config block and run this script from any folder.
%   Modes: 'live' (snapshots analyzed as they arrive, close the figure to stop),
%          'record' (one long capture saved for offline analysis),
%          'depth' (uplink off, canceller off vs on).
%   backend 'sim' runs everything without a radio (simulated impairments).
%
%   Before the first run on hardware:
%     - nothing else may hold the X310 (close GNU Radio / uhd_* tools)
%     - default Ettus FPGA image at MATLAB's UHD version:
%         sdruload('Device', 'x310', 'IPAddress', '192.168.10.2')
%     - RF safety: start with low txGain and attenuators; keep RF1 input
%       well below the daughterboard's maximum input level

clear cfg

%% ---------------- What to run ----------------
cfg.mode       = 'live';     % 'live' | 'record' | 'depth'
cfg.backend    = 'x310';     % 'x310' | 'sim'

%% ---------------- Reference uplink ----------------
% cfg.refName set   -> that file is used as is (error if it does not exist)
% cfg.refName empty -> the uplink described by cfg.gen: an existing reference
%                      with the same settings is reused, otherwise it is generated
%                      (files in matlab/UL/UL_generated/)
cfg.refName = '';             % name in 'UL_generated/' or a full path, e.g. 'lte_ul_50RB_prb1-48_mcs10_10fr'

cfg.gen = struct();
cfg.gen.NULRB    = 50;        % carrier: 6 | 15 | 25 | 50 | 75 | 100 RB (sets the sample rate; 75/100 need 10 GbE)
cfg.gen.prbStart = 1;         % first PUSCH PRB (0-based)
cfg.gen.nPRB     = 48;        % PUSCH PRBs, 2^a*3^b*5^c (..., 12, 15, 16, 18, 20, 24, 25, 27, 30, 32, 36, 40, 45, 48, 50)
cfg.gen.mcs      = 10;        % 0-10 QPSK, 11-20 16QAM, 21-28 64QAM (see matlab/UL/PUSCH_MCS_table.md)
cfg.gen.nFrames  = 10;        % 10 ms frames in one loop of the file
% any other genLteUplink parameter can be added, e.g. cfg.gen.srsEnable = true;

%% ---------------- X310 ----------------
cfg.radio = X310Link.defaultConfig();
cfg.radio.ipAddress     = "192.168.10.2";
cfg.radio.centerFreqHz  = 763e6;        % Hz, TX and RX; same as the AWG downlink (IBFD)
cfg.radio.clockSource   = 'Internal';   % 'External' when the 10 MHz is shared with the AWG
cfg.radio.txChannel     = 1;            % 1 = RF0 (slot A, TX/RX port) transmits the uplink
cfg.radio.rxChannel     = 2;            % 2 = RF1 (slot B) receives after the canceller
cfg.radio.rxAntennaPort = 'TX/RX';        % RF1 input: 'RX2' | 'TX/RX'
cfg.radio.txGain        = 10;           % dB; start low, raise while watching the RX level
cfg.radio.rxGain        = 15;           % dB; lower if the console warns "RX near full scale"
% sample rate and samplesPerFrame (1 ms) follow the reference: 15.36 MS/s for 50 RB, 7.68 MS/s for 25 RB

%% ---------------- Simulation (backend 'sim' only) ----------------
cfg.sim = SimLink.defaultConfig();

%% ---------------- Analysis (analyzeLteUplink options) ----------------
cfg.analysis = struct('evmMode', 'simple', 'equalizer', 'MMSE');

%% ---------------- Mode: live ----------------
cfg.live.snapshotMs   = 120;     % per snapshot; analysis takes ~50x real time
cfg.live.maxSnapshots = Inf;    % Inf = until the figure is closed
cfg.live.pauseSec     = 0;
cfg.live.recordDir    = '/home/dawn/Documents/thesis/thesis_code/matlab/live/snapshots';
cfg.live.recordOverwrite = true; % true = each run first deletes the snap_* files of the previous run in recordDir
cfg.live.quiet        = true;   % one line per snapshot instead of the full report

%% ---------------- Mode: record ----------------
cfg.record.seconds   = 1;       % contiguous capture length (1 s = 123 MB as fc32)
cfg.record.settleSec = 1;       % wait after TX start (canceller convergence)
cfg.record.dir       = '/home/dawn/Documents/thesis/thesis_code/matlab/live/captures';     % e.g. fullfile(fileparts(mfilename('fullpath')), '..', 'UL', 'UL_generated', 'captures')
cfg.record.name      = '';      % '' = rx_<date>_<time>
cfg.record.analyze   = true;    % run analyzeLteUplink on the file afterwards

%% ---------------- Mode: depth ----------------
cfg.depth.ms     = 20;
cfg.depth.prompt = @(msg, link, cancellerOn) input(msg, 's');

%% ---------------- Run ----------------
out = runUplink(cfg);
