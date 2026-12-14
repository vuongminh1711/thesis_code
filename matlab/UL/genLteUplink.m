function [waveform, info] = genLteUplink(varargin)
%GENLTEUPLINK Representative LTE FDD uplink (PRACH, SC-FDMA PUSCH + DMRS, optional SRS)
%   written to an interleaved complex-float32 (.fc32) IQ file for USRP playback.
%
%   Usage
%     genLteUplink()                          % all defaults (see defaultConfig below)
%     genLteUplink('mcs', 15, 'nPRB', 24)     % override any parameter by name/value
%     genLteUplink(cfg)                       % override with a (partial) struct
%     genLteUplink(cfg, 'nFrames', 50)        % struct first, then name/value pairs
%     cfg = genLteUplink('defaults')          % get the default parameter struct
%     [waveform, info] = genLteUplink(...)    % waveform = exactly what is in the file
%
%   File layout: nFrames x 10 ms of LTE uplink and nothing else (15.36 MS/s for
%   50 RB), so frame timing continues when the file is looped. One subframe, the
%   first PRACH occasion, carries the random access preamble (PRACH format 0,
%   TS 36.211 5.7) in place of PUSCH: that is how an eNB finds a UE's uplink, and
%   how analyzeLteUplink finds this one in a capture. 'prachEnable' false = PUSCH
%   in that subframe too.
%
%   Outputs written next to the .fc32 (same base name):
%     .json  sample rate, centre frequency, format, LTE parameters, where the
%            LTE part starts, scaling. Raw IQ has no header, so keep this.
%     .mat   reference for offline SIC/EVM/BER: resource grid, transport
%            blocks, per-subframe flags, config, and the waveform itself.
%
%   Format: fc32 = I0 Q0 I1 Q1 ... as float32 little-endian, full scale 1.0.
%   This is GNU Radio's gr_complex; UHD converts it to sc16 on the wire.
%
%   Requires LTE Toolbox (and Signal Processing Toolbox for the plot).

if nargin == 1 && (ischar(varargin{1}) || isstring(varargin{1})) && strcmpi(varargin{1}, 'defaults')
    waveform = defaultConfig();
    info = [];
    return;
end

cfg = applyOverrides(defaultConfig(), varargin{:});
validateConfig(cfg);

%% ---------------- UE, PUSCH and SRS configuration ----------------
ue = struct();
ue.NULRB          = cfg.NULRB;
ue.NCellID        = cfg.NCellID;
ue.RNTI           = cfg.RNTI;
ue.CyclicPrefixUL = cfg.CyclicPrefix;
ue.DuplexMode     = 'FDD';
ue.NTxAnts        = 1;
ue.Hopping        = cfg.groupHopping;
ue.SeqGroup       = cfg.seqGroup;
ue.CyclicShift    = cfg.cyclicShift;
ue.Shortened      = 0;
ue.NFrame         = 0;
ue.NSubframe      = 0;
if ~isempty(cfg.windowing)
    ue.Windowing = cfg.windowing;
end

pusch = struct();
pusch.PRBSet         = (cfg.prbStart : cfg.prbStart + cfg.nPRB - 1).';
pusch.NLayers        = 1;
pusch.RV             = cfg.rv;
pusch.DynCyclicShift = cfg.dynCyclicShift;
pusch.OrthCover      = 'Off';
[pusch.Modulation, itbs] = mcsToModTbs(cfg.mcs);
tbs = double(lteTBS(cfg.nPRB, itbs));   % integer class otherwise, which breaks ratios

srs = struct();
cellSrsPrb = zeros(0, 1);   % PRBs of the cell-specific SRS bandwidth (empty = no SRS)
if cfg.srsEnable
    srs.NTxAnts        = 1;
    srs.SubframeConfig = cfg.srsSubframeConfig;
    srs.ConfigIdx      = cfg.srsConfigIdx;
    srs.BWConfig       = cfg.srsBWConfig;
    srs.BW             = cfg.srsBW;
    srs.HoppingBW      = cfg.srsHoppingBW;
    srs.TxComb         = cfg.srsTxComb;
    srs.FreqPosition   = cfg.srsFreqDomPos;   % n_RRC; the toolbox field is FreqPosition
    srs.CyclicShift    = cfg.srsCyclicShift;
    % u (SeqGroup) and v (SeqIdx) are set per subframe in the loop, see srsSequence.
    srs.SeqGroup       = 0;
    srs.SeqIdx         = 0;
    cellSrsPrb = checkSrsConfig(ue, srs, 10 * cfg.nFrames);
end

if isempty(cfg.rngSeed)
    rs = RandStream.getGlobalStream();
else
    rs = RandStream('mt19937ar', 'Seed', cfg.rngSeed);
end

%% ---------------- PRACH: one random access preamble per file ----------------
% A UE sends neither PUSCH nor SRS in the subframe of its PRACH.
prachSf = -1;                       % subframe of the PRACH, -1 = none
if cfg.prachEnable
    [prach, prachInfo, prachSf, prachWave] = makePrach(ue, cfg);
end

%% ---------------- Build the resource grid, subframe by subframe ----------------
emptySf  = lteULResourceGrid(ue);
[nSC, nSymSf] = size(emptySf);
nSfTotal = 10 * cfg.nFrames;

grid        = complex(zeros(nSC, nSymSf * nSfTotal));
trBlocks    = cell(nSfTotal, 1);
sfActive    = false(nSfTotal, 1);   % PUSCH present
sfShortened = false(nSfTotal, 1);   % PUSCH leaves the last symbol free (N_SRS = 1)
sfSrs       = false(nSfTotal, 1);   % this UE sends SRS
codedBits   = zeros(nSfTotal, 1);   % G = PUSCH capacity in bits

for n = 0:nSfTotal-1
    ue.NFrame    = floor(n / 10);
    ue.NSubframe = mod(n, 10);
    puschOn      = ismember(ue.NSubframe, cfg.activeSubframes) && n ~= prachSf;

    % SRS first: it decides whether the PUSCH gives up the last symbol.
    % Periodic SRS is sent whether or not PUSCH is scheduled in this subframe.
    srsInd  = zeros(0, 1);
    cellSrs = false;
    if cfg.srsEnable && n ~= prachSf
        srsInfo = lteSRSInfo(ue, srs);
        cellSrs = logical(srsInfo.IsSRSSubframe);
        srsInd  = lteSRSIndices(ue, srs);
    end
    % TS 36.212 5.2.2.6: N_SRS = 1 if the UE sends PUSCH and SRS in the same subframe, or if
    % the PUSCH allocation even partially overlaps the cell-specific SRS subframe and bandwidth.
    ue.Shortened = double(~isempty(srsInd) || ...
        (cellSrs && any(ismember(pusch.PRBSet, cellSrsPrb))));
    sfShortened(n+1) = logical(ue.Shortened);

    sfGrid = emptySf;
    puschRe = zeros(0, 1);
    if puschOn
        [puschInd, puschInfo] = ltePUSCHIndices(ue, pusch);
        drsInd = ltePUSCHDRSIndices(ue, pusch);
        trBlk = randi(rs, [0 1], tbs, 1);
        % 3-arg form: the codeword length follows ue/pusch (incl. Shortened).
        % NB: the 4-arg form is (ue, chs, trblk, cqi), not an output length.
        cw    = lteULSCH(ue, pusch, trBlk);
        sfGrid(puschInd) = ltePUSCH(ue, pusch, cw);
        sfGrid(drsInd) = ltePUSCHDRS(ue, pusch);
        puschRe = [puschInd; drsInd];

        trBlocks{n+1}  = int8(trBlk);
        sfActive(n+1)  = true;
        codedBits(n+1) = puschInfo.G;
    end

    if ~isempty(srsInd)
        assert(isempty(intersect(srsInd, puschRe)), 'genLteUplink:srsCollision', ...
            'SRS overlaps PUSCH resource elements in subframe %d.', n);
        [srs.SeqGroup, srs.SeqIdx] = srsSequence(ue, numel(srsInd));
        sfGrid(srsInd) = lteSRS(ue, srs);
        sfSrs(n+1) = true;
    end

    grid(:, n*nSymSf + (1:nSymSf)) = sfGrid;
end
assert(any(sfActive | sfSrs), 'genLteUplink:cfg', ...
    'Nothing to transmit besides the PRACH: add activeSubframes or frames.');

%% ---------------- SC-FDMA modulation ----------------
[lteWave, scInfo] = lteSCFDMAModulate(ue, grid);
fs   = double(scInfo.SamplingRate);
Nfft = double(scInfo.Nfft);          % returned as an integer class
sfLen = round(fs * 1e-3);

% RMS over the subframes with PUSCH or SRS (DTX subframes are zero).
sfOn = sfActive | sfSrs;
onMask = repelem(sfOn, sfLen);
rmsActive = sqrt(mean(abs(lteWave(onMask)).^2));

%% ---------------- Add the PRACH ----------------
% By default at the same total power as the PUSCH, like a UE at maximum power.
waveform = lteWave;
if cfg.prachEnable
    assert(abs(prachInfo.SamplingRate - fs) < 1, 'genLteUplink:prach', ...
        'PRACH (%.2f MS/s) and SC-FDMA (%.2f MS/s) sample rates differ.', prachInfo.SamplingRate/1e6, fs/1e6);
    prachWave = prachWave * (rmsActive * 10^(cfg.prachPowerdB / 20) / sqrt(mean(abs(prachWave).^2)));
    prachIdx  = prachSf * sfLen + (1:numel(prachWave));
    waveform(prachIdx) = waveform(prachIdx) + prachWave;
end

%% ---------------- Scaling to DAC full scale ----------------
switch lower(cfg.normalization)
    case 'peak'
        g = 10^(cfg.targetdBFS / 20) / max(abs(waveform));
    case 'rms'
        g = 10^(cfg.targetdBFS / 20) / rmsActive;
end
waveform = single(waveform * g);

peakLin = max(abs(waveform));
if peakLin > 1
    error('genLteUplink:clipping', ...
        ['Peak is %+.2f dBFS, which would clip the DAC (PAPR %.1f dB). ' ...
         'Lower targetdBFS or use normalization ''peak''.'], ...
        20*log10(peakLin), 20*log10(peakLin / (rmsActive * g)));
end
peakdBFS = 20*log10(double(peakLin));
rmsdBFS  = 20*log10(rmsActive * g);

%% ---------------- Write files ----------------
outFile = cfg.outFile;
if isempty(outFile)
    name = sprintf('lte_ul_%dRB_prb%d-%d_mcs%d_%dfr', cfg.NULRB, cfg.prbStart, ...
        cfg.prbStart + cfg.nPRB - 1, cfg.mcs, cfg.nFrames);
    outFile = fullfile(pwd, 'UL_generated', [name '.fc32']);
end
outFile = char(outFile);
[outDir, baseName] = fileparts(outFile);
if ~isempty(outDir) && ~isfolder(outDir)
    mkdir(outDir);
end
base = fullfile(outDir, baseName);

writeFc32(outFile, waveform);
readBack = readFc32(outFile);
assert(isequal(readBack, waveform), 'genLteUplink:readback', 'Read-back of %s does not match.', outFile);

active = find(sfActive);
meta = struct();
meta.generator     = 'genLteUplink.m';
meta.generated     = char(datetime('now', 'Format', 'yyyy-MM-dd HH:mm:ss'));
meta.format        = 'fc32: interleaved complex float32 (I,Q), little-endian, no header, full scale 1.0';
meta.sampleRateHz  = fs;
meta.centerFreqHz  = cfg.centerFreqHz;
meta.nSamples      = numel(waveform);
meta.durationSec   = numel(waveform) / fs;
meta.lte = struct( ...
    'duplex', 'FDD', 'NULRB', cfg.NULRB, 'Nfft', Nfft, 'NCellID', cfg.NCellID, ...
    'RNTI', cfg.RNTI, 'cyclicPrefix', cfg.CyclicPrefix, 'nFrames', cfg.nFrames, ...
    'activeSubframes', cfg.activeSubframes, 'prbFirst', cfg.prbStart, ...
    'prbLast', cfg.prbStart + cfg.nPRB - 1, 'nPRB', cfg.nPRB, 'mcs', cfg.mcs, ...
    'iTbs', itbs, 'modulation', pusch.Modulation, 'tbsBits', tbs, ...
    'approxCodeRate', (tbs + 24) / mean(codedBits(active)), 'rv', cfg.rv, ...
    'groupHopping', cfg.groupHopping, 'seqGroup', cfg.seqGroup, ...
    'cyclicShift', cfg.cyclicShift, 'dynCyclicShift', cfg.dynCyclicShift, ...
    'srsEnable', cfg.srsEnable, 'nSrsSubframes', nnz(sfSrs));
meta.prach = struct('enable', logical(cfg.prachEnable));
if cfg.prachEnable
    meta.prach.format          = 0;
    meta.prach.configIdx       = prach.ConfigIdx;
    meta.prach.rootSeqIdx      = prach.SeqIdx;           % logical index
    meta.prach.root            = double(prachInfo.RootSeq);      % physical root u
    meta.prach.zeroCorrZone    = prach.CyclicShiftIdx;
    meta.prach.preambleIdx     = prach.PreambleIdx;
    meta.prach.freqOffset      = prach.FreqOffset;       % first of its 6 PRBs
    meta.prach.powerdB         = cfg.prachPowerdB;       % relative to the PUSCH
    meta.prach.subframe        = prachSf;                % in the file, 0-based
    meta.prach.startSample     = prachSf * sfLen;        % 0-based, as GNU Radio / Python count
    meta.prach.lengthSamples   = numel(prachWave);
end
meta.scaling = struct('mode', cfg.normalization, 'targetdBFS', cfg.targetdBFS, ...
    'gain', g, 'peakdBFS', peakdBFS, 'rmsActivedBFS', rmsdBFS, 'paprdB', peakdBFS - rmsdBFS);
meta.rngSeed = cfg.rngSeed;
meta.files.fc32 = outFile;

if cfg.saveJson, meta.files.json = [base '.json']; end
if cfg.saveMat,  meta.files.mat  = [base '.mat'];  end

%% ---------------- Verify: demodulate + decode what was written ----------------
verify = struct('done', false);
if cfg.verify
    lteSeg = double(readBack) / g;
    rxGrid = lteSCFDMADemodulate(ue, lteSeg);
    used   = grid ~= 0;
    evmdB  = 20*log10(norm(rxGrid(used) - grid(used)) / norm(grid(used)));

    nCrcFail = 0;
    nBitErr  = 0;
    for n = active.' - 1
        ue.NFrame    = floor(n / 10);
        ue.NSubframe = mod(n, 10);
        ue.Shortened = double(sfShortened(n+1));
        sfRx  = rxGrid(:, n*nSymSf + (1:nSymSf));
        ind   = ltePUSCHIndices(ue, pusch);
        soft  = ltePUSCHDecode(ue, pusch, sfRx(ind));
        if iscell(soft), soft = soft{1}; end
        [dec, crcErr] = lteULSCHDecode(ue, pusch, tbs, soft);
        nCrcFail = nCrcFail + double(crcErr ~= 0);
        nBitErr  = nBitErr + nnz(int8(dec) ~= trBlocks{n+1});
    end
    verify = struct('done', true, 'evmdB', evmdB, 'nSubframes', numel(active), ...
        'nCrcFail', nCrcFail, 'nBitErrors', nBitErr, 'prachDetected', NaN, ...
        'passed', nCrcFail == 0 && nBitErr == 0);
    if cfg.prachEnable
        % the eNB detector must find exactly this preamble (of the cell's 64), on time
        ue.NFrame    = floor(prachSf / 10);
        ue.NSubframe = mod(prachSf, 10);
        [idx, off] = ltePRACHDetect(ue, prach, lteSeg(prachSf*sfLen + (1:sfLen)), (0:63).');
        verify.prachDetected = isequal(idx, prach.PreambleIdx) && abs(off) <= 1;
        if ~verify.prachDetected
            error('genLteUplink:verify', 'PRACH preamble %d not detected in %s (found %s, offset %s).', ...
                prach.PreambleIdx, outFile, mat2str(idx), mat2str(off));
        end
    end
    if ~verify.passed
        error('genLteUplink:verify', '%d/%d subframes failed CRC (%d bit errors) in %s.', ...
            nCrcFail, numel(active), nBitErr, outFile);
    end
end
meta.verify = verify;

if cfg.saveMat
    ref = struct();
    ref.cfg         = cfg;
    ref.meta        = meta;
    ref.ue          = ue;
    ref.pusch       = pusch;
    ref.srs         = srs;
    ref.grid        = single(grid);      % transmitted resource grid (before scaling g)
    ref.trBlocks    = trBlocks;          % per subframe, empty where DTX
    ref.sfActive    = sfActive;
    ref.sfShortened = sfShortened;
    ref.sfSrs       = sfSrs;
    ref.prach       = struct('enable', logical(cfg.prachEnable));
    if cfg.prachEnable
        ref.prach.config      = prach;                    % ltePRACH settings
        ref.prach.waveform    = single(prachWave * g);    % as transmitted, with its cyclic prefix
        ref.prach.startSample = prachSf * sfLen;          % 0-based, in the file
    end
    ref.gain        = g;
    ref.waveform    = waveform;          % identical to the .fc32 content
    save(meta.files.mat, '-struct', 'ref', '-v7');
end

if cfg.saveJson
    fid = fopen(meta.files.json, 'w');
    assert(fid > 0, 'genLteUplink:io', 'Cannot open %s for writing.', meta.files.json);
    fprintf(fid, '%s\n', jsonencode(meta, 'PrettyPrint', true));
    fclose(fid);
end

info = meta;

%% ---------------- Report ----------------
fprintf('\nLTE uplink written: %s\n', outFile);
fprintf('  %.2f MS/s, %d samples (%.1f ms), fc %.3f MHz (metadata)\n', ...
    fs/1e6, numel(waveform), 1e3*numel(waveform)/fs, cfg.centerFreqHz/1e6);
fprintf('  %d RB cell %d | PUSCH PRB %d-%d, MCS %d (%s), TBS %d bits, code rate ~%.2f\n', ...
    cfg.NULRB, cfg.NCellID, cfg.prbStart, cfg.prbStart + cfg.nPRB - 1, cfg.mcs, ...
    pusch.Modulation, tbs, meta.lte.approxCodeRate);
fprintf('  %d/%d subframes with PUSCH, %d with SRS\n', nnz(sfActive), nSfTotal, nnz(sfSrs));
if cfg.prachEnable
    fprintf('  PRACH format 0, preamble %d, PRB %d-%d, in subframe %d (sample %d, 0-based)\n', ...
        prach.PreambleIdx, prach.FreqOffset, prach.FreqOffset + 5, prachSf, prachSf * sfLen);
end
fprintf('  peak %.2f dBFS, RMS %.2f dBFS, PAPR %.1f dB\n', peakdBFS, rmsdBFS, peakdBFS - rmsdBFS);
if verify.done
    fprintf('  verify: %d/%d subframes decoded, CRC fails %d, bit errors %d, grid EVM %.1f dB -> %s\n', ...
        verify.nSubframes - verify.nCrcFail, verify.nSubframes, verify.nCrcFail, ...
        verify.nBitErrors, verify.evmdB, ternary(verify.passed, 'PASS', 'FAIL'));
end

if cfg.plot
    plotWaveform(waveform, grid, nSymSf, fs, cfg);
end

if nargout == 0
    clear waveform info
end
end

%% =====================================================================
function cfg = defaultConfig()
% ---- Cell / UE ----
cfg.NULRB           = 50;        % uplink bandwidth in RB: 6,15,25,50,75,100 (50 = 10 MHz -> 15.36 MS/s)
cfg.NCellID         = 241;       % physical cell ID 0..503 (match the DL cell)
cfg.RNTI            = 4660;      % C-RNTI for PUSCH scrambling (0x1234, same as pdsch_enodeb)
cfg.CyclicPrefix    = 'Normal';  % 'Normal' | 'Extended'

% ---- Timing ----
cfg.nFrames         = 8;        % 10 ms radio frames to generate (the file loops on playback)
cfg.activeSubframes = 0:9;       % subframes (0..9) of each frame carrying PUSCH; the rest are DTX

% ---- PUSCH allocation ----
cfg.prbStart        = 1;         % first PRB, 0-based (PRB 0 and NULRB-1 left for PUCCH, as in a real cell)
cfg.nPRB            = 48;        % number of PRBs; must be 2^a*3^b*5^c (DFT-precoding constraint)
cfg.mcs             = 10;        % I_MCS 0..28, TS 36.213 Table 8.6.1-1: 0-10 QPSK, 11-20 16QAM, 21-28 64QAM
cfg.rv              = 0;         % redundancy version; must be 0 (every subframe is a new TB, no HARQ retransmissions)

% ---- DMRS ----
cfg.groupHopping    = 'Off';     % 'Off' | 'Group' | 'Sequence'
cfg.seqGroup        = 0;         % Delta_ss 0..29 (PUSCH DMRS only; SRS uses NCellID mod 30)
cfg.cyclicShift     = 0;         % RRC cyclicShift 0..7 -> n_DMRS^(1) = 0,2,3,4,6,8,9,10 (TS 36.211 Table 5.5.2.1.1-2)
cfg.dynCyclicShift  = 0;         % DCI format 0 cyclic shift field 0..7 -> n_DMRS^(2) = 0,6,3,4,2,8,10,9 (Table 5.5.2.1.1-1)

% ---- SRS (optional) ----
cfg.srsEnable         = false;
cfg.srsSubframeConfig = 3;       % cell-specific srs-SubframeConfig 0..15 (3: every 5 ms, offset 0)
cfg.srsConfigIdx      = 7;       % UE-specific I_SRS (7: every 10 ms, offset 0)
cfg.srsBWConfig       = 1;       % C_SRS 0..7
cfg.srsBW             = 0;       % B_SRS 0..3 (0 = widest)
cfg.srsHoppingBW      = 0;       % b_hop 0..3
cfg.srsTxComb         = 0;       % k_TC 0..1
cfg.srsFreqDomPos     = 0;       % n_RRC
cfg.srsCyclicShift    = 0;       % n_SRS^CS 0..7

% ---- SC-FDMA ----
cfg.windowing       = [];        % time-domain windowing length in samples; [] = LTE Toolbox default

% ---- PRACH (random access preamble, format 0): marks the uplink for the receiver's sync ----
cfg.prachEnable       = true;    % sent once per file, at the first PRACH occasion, in place of PUSCH
cfg.prachConfigIdx    = 3;       % prach-ConfigIndex 0..15, TS 36.211 Table 5.7.1-2 (3: subframe 1)
cfg.prachRootSeqIdx   = 22;      % rootSequenceIndex 0..837 (22 = root u 1: a CFO moves its peak by only a few samples)
cfg.prachZeroCorrZone = 1;       % zeroCorrelationZoneConfig 0..15 (1: N_CS 13)
cfg.prachPreambleIdx  = 0;       % which of the cell's 64 preambles, 0..63
cfg.prachFreqOffset   = [];      % prach-FrequencyOffset: first of its 6 PRBs; [] = centre of the carrier
cfg.prachPowerdB      = 0;       % total power relative to the PUSCH

% ---- Output scaling ----
cfg.normalization   = 'peak';    % 'peak' | 'rms'
cfg.targetdBFS      = -1;        % peak (or RMS of the active LTE part) relative to full scale 1.0

% ---- Output ----
cfg.centerFreqHz    = 763e6;     % metadata only; the file is complex baseband
cfg.rngSeed         = 1;         % payload RNG seed; [] = use the global stream
cfg.outFile         = '';        % '' = auto name under './UL_generated/'
cfg.saveJson        = true;
cfg.saveMat         = true;

% ---- Checks ----
cfg.verify          = true;      % demodulate + decode the written file, check every CRC
cfg.plot            = true;      % resource grid, spectrum and envelope
end

%% =====================================================================
function cfg = applyOverrides(cfg, varargin)
names = {};
vals  = {};
if ~isempty(varargin) && isstruct(varargin{1})
    names = fieldnames(varargin{1}).';
    vals  = struct2cell(varargin{1}).';
    varargin(1) = [];
end
if mod(numel(varargin), 2) ~= 0
    error('genLteUplink:args', 'Parameters must be name/value pairs (optionally after one struct).');
end
names = [names, cellfun(@char, varargin(1:2:end), 'UniformOutput', false)];
vals  = [vals, varargin(2:2:end)];

known = fieldnames(cfg);
for i = 1:numel(names)
    k = find(strcmpi(known, names{i}), 1);
    if isempty(k)
        error('genLteUplink:badParam', 'Unknown parameter "%s". Valid parameters:\n  %s', ...
            names{i}, strjoin(known.', ', '));
    end
    cfg.(known{k}) = vals{i};
end
end

%% =====================================================================
function validateConfig(cfg)
isInt = @(x) isnumeric(x) && isscalar(x) && x == round(x);

assert(ismember(cfg.NULRB, [6 15 25 50 75 100]), 'genLteUplink:cfg', ...
    'NULRB must be one of 6, 15, 25, 50, 75, 100.');
assert(isInt(cfg.NCellID) && cfg.NCellID >= 0 && cfg.NCellID <= 503, 'genLteUplink:cfg', ...
    'NCellID must be an integer 0..503.');
assert(isInt(cfg.RNTI) && cfg.RNTI >= 1 && cfg.RNTI <= 65523, 'genLteUplink:cfg', ...
    'RNTI must be an integer 1..65523.');
assert(any(strcmpi(cfg.CyclicPrefix, {'Normal', 'Extended'})), 'genLteUplink:cfg', ...
    'CyclicPrefix must be ''Normal'' or ''Extended''.');
assert(isInt(cfg.nFrames) && cfg.nFrames >= 1, 'genLteUplink:cfg', 'nFrames must be a positive integer.');
assert(all(ismember(cfg.activeSubframes, 0:9)), 'genLteUplink:cfg', ...
    'activeSubframes must be a subset of 0:9.');
assert(~isempty(cfg.activeSubframes) || cfg.srsEnable, 'genLteUplink:cfg', ...
    'Nothing to transmit: activeSubframes is empty and SRS is off.');

assert(isInt(cfg.prbStart) && cfg.prbStart >= 0, 'genLteUplink:cfg', 'prbStart must be an integer >= 0.');
assert(isInt(cfg.nPRB) && cfg.nPRB >= 1, 'genLteUplink:cfg', 'nPRB must be a positive integer.');
assert(cfg.prbStart + cfg.nPRB <= cfg.NULRB, 'genLteUplink:cfg', ...
    'PRBs %d..%d exceed the %d-RB carrier.', cfg.prbStart, cfg.prbStart + cfg.nPRB - 1, cfg.NULRB);
n = cfg.nPRB;
for p = [2 3 5]
    while mod(n, p) == 0, n = n / p; end
end
assert(n == 1, 'genLteUplink:cfg', ...
    ['nPRB = %d is not 2^a*3^b*5^c, which LTE PUSCH requires. Nearby valid values: %s.'], ...
    cfg.nPRB, mat2str(nearbyValidPrb(cfg.nPRB, cfg.NULRB - cfg.prbStart)));
assert(isInt(cfg.mcs) && cfg.mcs >= 0 && cfg.mcs <= 28, 'genLteUplink:cfg', 'mcs must be an integer 0..28.');
assert(isInt(cfg.rv) && cfg.rv == 0, 'genLteUplink:cfg', ...
    ['rv must be 0: every subframe carries a new transport block, and rv 1..3 is only used for ' ...
     'HARQ retransmissions of a block already sent with rv 0 (TS 36.213 Table 8.6.1-1), which ' ...
     'this generator does not model.']);
assert(any(strcmpi(cfg.groupHopping, {'Off', 'Group', 'Sequence'})), 'genLteUplink:cfg', ...
    'groupHopping must be ''Off'', ''Group'' or ''Sequence''.');

assert(any(strcmpi(cfg.normalization, {'peak', 'rms'})), 'genLteUplink:cfg', ...
    'normalization must be ''peak'' or ''rms''.');
assert(isnumeric(cfg.targetdBFS) && isscalar(cfg.targetdBFS) && cfg.targetdBFS <= 0, 'genLteUplink:cfg', ...
    'targetdBFS must be <= 0 dBFS.');
inRange = @(x, lo, hi) isInt(x) && x >= lo && x <= hi;
assert(inRange(cfg.prachConfigIdx, 0, 15), 'genLteUplink:cfg', ...
    'prachConfigIdx must be an integer 0..15 (preamble format 0).');
assert(inRange(cfg.prachRootSeqIdx, 0, 837), 'genLteUplink:cfg', 'prachRootSeqIdx must be an integer 0..837.');
assert(inRange(cfg.prachZeroCorrZone, 0, 15), 'genLteUplink:cfg', 'prachZeroCorrZone must be an integer 0..15.');
assert(inRange(cfg.prachPreambleIdx, 0, 63), 'genLteUplink:cfg', 'prachPreambleIdx must be an integer 0..63.');
assert(isempty(cfg.prachFreqOffset) || inRange(cfg.prachFreqOffset, 0, cfg.NULRB - 6), 'genLteUplink:cfg', ...
    'prachFreqOffset must be [] or an integer 0..%d (NULRB - 6).', cfg.NULRB - 6);
assert(isnumeric(cfg.prachPowerdB) && isscalar(cfg.prachPowerdB) && isfinite(cfg.prachPowerdB), ...
    'genLteUplink:cfg', 'prachPowerdB must be a number.');
end

function v = nearbyValidPrb(n, maxPrb)
cand = 1:maxPrb;
ok = arrayfun(@(x) is235(x), cand);
cand = cand(ok);
[~, idx] = sort(abs(cand - n));
v = sort(cand(idx(1:min(3, numel(idx)))));
end

function tf = is235(n)
for p = [2 3 5]
    while mod(n, p) == 0, n = n / p; end
end
tf = n == 1;
end

%% =====================================================================
function [modulation, itbs] = mcsToModTbs(mcs)
% TS 36.213 Table 8.6.1-1 (PUSCH, no 256QAM table)
if mcs <= 10
    modulation = 'QPSK';  itbs = mcs;
elseif mcs <= 20
    modulation = '16QAM'; itbs = mcs - 1;
else
    modulation = '64QAM'; itbs = mcs - 2;
end
end

%% =====================================================================
function cellPrb = checkSrsConfig(ue, srs, nSf)
% Returns the PRBs of the cell-specific SRS bandwidth (m_SRS,0 of C_SRS, TS 36.211
% 5.5.3.2), and checks that every UE-specific SRS subframe (I_SRS, TS 36.213 8.2) in
% the file is a cell-specific SRS subframe (srs-SubframeConfig, TS 36.211 5.5.3.3).
% lteSRSIndices only looks at I_SRS, so without this check an inconsistent pair puts
% the SRS on top of an unshortened PUSCH.
cellCfg = srs;
cellCfg.BW        = 0;      % B_SRS = 0 gives the full cell SRS bandwidth m_SRS,0
cellCfg.HoppingBW = 0;
cellCfg.ConfigIdx = 0;      % I_SRS = 0: every 2 ms, offset 0, so subframe 0 carries SRS
u0 = ue;
u0.NFrame    = 0;
u0.NSubframe = 0;
[~, cellInfo] = lteSRSIndices(u0, cellCfg);
cellPrb = cellInfo.PRBSet(:);

for n = 0:nSf-1
    ue.NFrame    = floor(n / 10);
    ue.NSubframe = mod(n, 10);
    srsInfo = lteSRSInfo(ue, srs);
    if ~isempty(lteSRSIndices(ue, srs)) && ~srsInfo.IsSRSSubframe
        error('genLteUplink:cfg', ...
            ['srsConfigIdx %d puts SRS in subframe %d, which is not a cell-specific SRS ' ...
             'subframe for srsSubframeConfig %d. Choose a UE SRS offset inside the cell SRS subframes.'], ...
            srs.ConfigIdx, ue.NSubframe, srs.SubframeConfig);
    end
end
end

function [u, v] = srsSequence(ue, mSc)
% SRS base sequence group u and number v for the slot carrying the SRS
% (n_s = 2*NSubframe+1), TS 36.211 5.5.3.1:
%   u = (f_gh(n_s) + f_ss^PUCCH) mod 30, f_ss^PUCCH = NCellID mod 30 (5.5.1.3, no Delta_ss)
%   v = c(n_s) with sequence hopping and M_sc^RS >= 6*N_sc^RB, else 0 (5.5.1.4,
%       generator initialised with f_ss^PUSCH, i.e. with Delta_ss)
% lteSRS uses SeqGroup/SeqIdx as given and does no hopping, so take u and v from
% the PUSCH DMRS of a 6-PRB allocation in the same subframe.
ueU = ue;
ueU.SeqGroup = 0;                                   % f_ss^PUSCH = f_ss^PUCCH
[~, infoU] = ltePUSCHDRS(ueU, struct('PRBSet', (0:5).'));
[~, infoV] = ltePUSCHDRS(ue,  struct('PRBSet', (0:5).'));
u = infoU.SeqGroup(2);
v = infoV.SeqIdx(2) * (mSc >= 72);
end

%% =====================================================================
function [prach, pinfo, n, w] = makePrach(ue, cfg)
% PRACH waveform (cyclic prefix and sequence, without the silence after it) and the
% subframe n of its first occasion in the file.
off = cfg.prachFreqOffset;
if isempty(off), off = floor((cfg.NULRB - 6) / 2); end
prach = struct('Format', 0, 'SeqIdx', cfg.prachRootSeqIdx, 'PreambleIdx', cfg.prachPreambleIdx, ...
    'CyclicShiftIdx', cfg.prachZeroCorrZone, 'HighSpeed', 0, 'FreqIdx', 0, ...
    'FreqOffset', off, 'ConfigIdx', cfg.prachConfigIdx);
ue.NFrame = 0;                                      % every format 0 configuration has one in frame 0
for n = 0:9
    ue.NSubframe = n;
    [w, pinfo] = ltePRACH(ue, prach);               % zeros in a subframe without an occasion
    if any(w), break; end
end
assert(any(w), 'genLteUplink:prach', 'No PRACH occasion for prachConfigIdx %d.', cfg.prachConfigIdx);
w = w(1:find(w, 1, 'last'));
end

%% =====================================================================
function writeFc32(fname, x)
fid = fopen(fname, 'w', 'ieee-le');
assert(fid > 0, 'genLteUplink:io', 'Cannot open %s for writing.', fname);
closer = onCleanup(@() fclose(fid));
iq = [real(x(:)).'; imag(x(:)).'];                 % column-major -> I0 Q0 I1 Q1 ...
cnt = fwrite(fid, iq, 'float32');
assert(cnt == 2 * numel(x), 'genLteUplink:io', 'Short write to %s.', fname);
end

function x = readFc32(fname)
fid = fopen(fname, 'r', 'ieee-le');
assert(fid > 0, 'genLteUplink:io', 'Cannot open %s for reading.', fname);
closer = onCleanup(@() fclose(fid));
r = fread(fid, [2 Inf], 'float32=>single');
x = complex(r(1, :), r(2, :)).';
end

%% =====================================================================
function plotWaveform(w, resGrid, nSymSf, fs, cfg)
figure('Name', 'LTE uplink');
tl = tiledlayout(3, 1, 'TileSpacing', 'compact');
title(tl, sprintf('LTE UL: %d RB, PRB %d-%d, MCS %d', cfg.NULRB, cfg.prbStart, ...
    cfg.prbStart + cfg.nPRB - 1, cfg.mcs));

nexttile;
nShow = min(size(resGrid, 2), 10 * nSymSf);
imagesc(0:nShow-1, 0:size(resGrid, 1)-1, abs(resGrid(:, 1:nShow)));
axis xy;
xlabel('SC-FDMA symbol (first frame)');
ylabel('Subcarrier');
title('Resource grid |X|');
colorbar;

nexttile;
nfft = 4096;
[pxx, f] = pwelch(double(w), hann(nfft), nfft/2, nfft, fs, 'centered');
plot((f + cfg.centerFreqHz) / 1e6, 10*log10(pxx));
grid on;
xlabel('Frequency (MHz)');
ylabel('PSD (dB/Hz)');
title('Spectrum');
xlim(([-fs/2 fs/2] + cfg.centerFreqHz) / 1e6);

nexttile;
nT = round(10e-3 * fs);
t  = (0:nT-1) / fs * 1e3;
plot(t, abs(w(1:nT)));
grid on;
xlabel('Time (ms)');
ylabel('|x|');
title('Envelope, first frame');
yline(1, 'r--', 'full scale');
ylim([0 1.05]);
end

function out = ternary(c, a, b)
if c, out = a; else, out = b; end
end
