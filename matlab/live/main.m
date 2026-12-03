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

%% ---------------- Reference uplink (genLteUplink) ----------------
cfg.gen        = struct();   % overrides for genLteUplink, e.g. struct('mcs', 15, 'nPRB', 24, 'prbStart', 13)
cfg.refName    = '';         % '' = genLteUplink's auto name from the overrides above; or a name/path
cfg.regenerate = false;      % true = rebuild even if the reference exists (in matlab/UL/UL generated/)

%% ---------------- X310 ----------------
cfg.radio = X310Link.defaultConfig();
cfg.radio.ipAddress     = "192.168.10.2";
cfg.radio.centerFreqHz  = 763e6;        % Hz, TX and RX; same as the AWG downlink (IBFD)
cfg.radio.clockSource   = 'Internal';   % 'External' when the 10 MHz is shared with the AWG
cfg.radio.txChannel     = 1;            % 1 = RF0 (slot A, TX/RX port) transmits the uplink
cfg.radio.rxChannel     = 2;            % 2 = RF1 (slot B) receives after the canceller
cfg.radio.rxAntennaPort = 'RX2';        % RF1 input: 'RX2' | 'TX/RX'
cfg.radio.txGain        = 10;           % dB; start low, raise while watching the RX level
cfg.radio.rxGain        = 15;           % dB; lower if the console warns "RX near full scale"
% sample rate and samplesPerFrame (1 ms) follow the reference: 15.36 MS/s for 50 RB, 7.68 MS/s for 25 RB

%% ---------------- Simulation (backend 'sim' only) ----------------
cfg.sim = SimLink.defaultConfig();

%% ---------------- Analysis (analyzeLteUplink options) ----------------
cfg.analysis = struct('evmMode', 'simple', 'equalizer', 'MMSE');

%% ---------------- Mode: live ----------------
cfg.live.snapshotMs   = 40;     % per snapshot; analysis takes ~50x real time
cfg.live.maxSnapshots = Inf;    % Inf = until the figure is closed
cfg.live.pauseSec     = 0;
cfg.live.recordDir    = '';     % e.g. fullfile(fileparts(which('genLteUplink')), 'UL generated', 'snapshots')
cfg.live.quiet        = true;   % one line per snapshot instead of the full report

%% ---------------- Mode: record ----------------
cfg.record.seconds   = 1;       % contiguous capture length (1 s = 123 MB as fc32)
cfg.record.settleSec = 1;       % wait after TX start (canceller convergence)
cfg.record.dir       = fullfile(fileparts(mfilename('fullpath')), '..', 'UL', 'UL generated', 'captures');
cfg.record.name      = '';      % '' = rx_<date>_<time>
cfg.record.analyze   = true;    % run analyzeLteUplink on the file afterwards

%% ---------------- Mode: depth ----------------
cfg.depth.ms     = 20;
cfg.depth.prompt = @(msg, link, cancellerOn) input(msg, 's');

%% ---------------- Run ----------------
out = runUplink(cfg);
