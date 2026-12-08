function [waveform, info] = genLteDownlink(varargin)
%GENLTEDOWNLINK Fully loaded LTE FDD downlink (OFDM, one antenna port) written to an
%   interleaved complex-float32 (.fc32) IQ file. It is the self-interference signal.
%
%   Usage
%     genLteDownlink()                          % all defaults (see defaultConfig below)
%     genLteDownlink('mcs', 20, 'CFI', 2)       % override any parameter by name/value
%     genLteDownlink(cfg)                       % override with a (partial) struct
%     genLteDownlink(cfg, 'nFrames', 16)        % struct first, then name/value pairs
%     cfg = genLteDownlink('defaults')          % get the default parameter struct
%     [waveform, info] = genLteDownlink(...)    % waveform = exactly what is in the file
%
%   Content of every subframe: CRS, PCFICH, PHICH, PDCCH (one DCI format 1 for the test
%   RNTI, other CCEs filled) and PDSCH with random data. PSS/SSS are in subframes 0 and 5,
%   PBCH in subframe 0. Every transmitted resource element has the same average power;
%   the ones LTE leaves empty (e.g. beside PSS/SSS) are zero. There is no SIB1 or paging:
%   a UE can find the cell but not camp on it.
%
%   The channel chain follows transmit_channel() in the customized srsRAN (VRI_software),
%   except that here subframes 0 and 5 also carry PDSCH, PHICH is sent, the unused CCEs
%   are filled, and one gain is used for the whole file. For the same channels, PDCCH size
%   and sample rate as srsRAN at 50 RB use
%     genLteDownlink('activeSubframes', [1:4 6:9], 'fillControl', false, ...
%                    'pdcchFormat', 0, 'nfft', 768)
%   plus the NCellID, CFI and Ng of the cell srsRAN found. The payload, the gain per
%   subframe and the HARQ, NDI and TPC fields of the DCI still differ.
%
%   File layout: nFrames x 10 ms, no preamble and no gap. The last OFDM symbol is windowed
%   into the first one, so the file can be looped without a step. PBCH timing and the
%   HARQ new-data indicator stay valid across the loop; only the SFN restarts.
%
%   Outputs written next to the .fc32 (same base name):
%     .json  sample rate, centre frequency, format, LTE parameters, scaling.
%     .mat   reference: resource grid, transport blocks, config, and the waveform itself.
%
%   Format: fc32 = I0 Q0 I1 Q1 ... as float32 little-endian, full scale 1.0.
%
%   Requires LTE Toolbox (and Signal Processing Toolbox for the plot).

if nargin == 1 && (ischar(varargin{1}) || isstring(varargin{1})) && strcmpi(varargin{1}, 'defaults')
    waveform = defaultConfig();
    info = [];
    return;
end

cfg = applyOverrides(defaultConfig(), varargin{:});
if isempty(cfg.nPRB)
    cfg.nPRB = cfg.NDLRB - cfg.prbStart;
end
validateConfig(cfg);

%% ---------------- Cell, PDSCH and DCI configuration ----------------
enb = struct();
enb.NDLRB         = cfg.NDLRB;
enb.NULRB         = cfg.NDLRB;      % sets the DCI format 0/1A size, which format 1 must differ from
enb.NCellID       = cfg.NCellID;
enb.CellRefP      = 1;
enb.CyclicPrefix  = cfg.CyclicPrefix;
enb.DuplexMode    = 'FDD';
enb.CFI           = cfg.CFI;
enb.Ng            = cfg.Ng;
enb.PHICHDuration = cfg.PHICHDuration;
enb.NFrame        = 0;
enb.NSubframe     = 0;

pdsch = struct();
pdsch.TxScheme = 'Port0';           % TM1, single antenna port
pdsch.NLayers  = 1;
pdsch.RNTI     = cfg.RNTI;
pdsch.RV       = 0;                 % every subframe is a new transport block
pdsch.PRBSet   = (cfg.prbStart : cfg.prbStart + cfg.nPRB - 1).';
[itbs, pdsch.Modulation] = lteMCS(cfg.mcs, 'PDSCH');    % TS 36.213 Table 7.1.7.1-1 (not the PUSCH table)
tbs = double(lteTBS(cfg.nPRB, itbs));
nCb = double(lteDLSCHInfo(tbs).C);
infoBits = tbs + 24 + 24 * nCb * (nCb > 1);             % with transport and code block CRCs (TS 36.212 5.1.2)

ueCtl = struct('RNTI', cfg.RNTI, 'PDCCHFormat', cfg.pdcchFormat);

dci = struct('DCIFormat', 'Format1', 'AllocationType', 0);
dci.Allocation.Bitmap = rbgBitmap(cfg);
dci.ModCoding = cfg.mcs;
dci.RV        = 0;
dci.TPCPUCCH  = 1;                  % 0 dB (TS 36.213 Table 5.1.2.1-1; the value 0 means -1 dB)
assert(isequal(sort(double(lteDCIResourceAllocation(enb, lteDCI(enb, dci)))), pdsch.PRBSet), ...
    'genLteDownlink:dci', 'The DCI allocation does not match the PDSCH PRBs.');

if isempty(cfg.rngSeed)
    rs = RandStream.getGlobalStream();
else
    rs = RandStream('mt19937ar', 'Seed', cfg.rngSeed);
end

%% ---------------- Build the resource grid, subframe by subframe ----------------
emptySf  = lteDLResourceGrid(enb);
[nSC, nSymSf] = size(emptySf);
nSfTotal = 10 * cfg.nFrames;

grid      = complex(zeros(nSC, nSymSf * nSfTotal));
trBlocks  = cell(nSfTotal, 1);
dciMsgs   = cell(nSfTotal, 1);
sfActive  = false(nSfTotal, 1);     % PDSCH present
codedBits = zeros(nSfTotal, 1);     % G = PDSCH capacity in bits
ndi       = zeros(8, 1);            % last new-data indicator of each HARQ process

for n = 0:nSfTotal-1
    enb.NFrame    = floor(n / 10);
    enb.NSubframe = mod(n, 10);
    sfGrid = emptySf;

    sfGrid(lteCellRSIndices(enb, 0)) = lteCellRS(enb, 0);
    sfGrid(ltePSSIndices(enb)) = ltePSS(enb);           % empty outside subframes 0 and 5
    sfGrid(lteSSSIndices(enb)) = lteSSS(enb);

    if enb.NSubframe == 0
        if mod(enb.NFrame, 4) == 0                      % one coded BCH block per 40 ms
            pbchSym = ltePBCH(enb, lteBCH(enb, lteMIB(enb)));
        end
        q = reshape(pbchSym, [], 4);                    % one quarter per radio frame
        sfGrid(ltePBCHIndices(enb)) = q(:, mod(enb.NFrame, 4) + 1);
    end

    sfGrid(ltePCFICHIndices(enb)) = ltePCFICH(enb, lteCFI(enb));

    if cfg.fillControl
        nGroups = double(ltePHICHInfo(enb).NGroups);
        hiSet = [(0:nGroups-1).', zeros(nGroups, 1), ones(nGroups, 1)];    % one ACK per group
        sfGrid(ltePHICHIndices(enb)) = ltePHICH(enb, hiSet);
    end

    pdschOn = ismember(enb.NSubframe, cfg.activeSubframes);
    ctl = ltePDCCHInfo(enb);
    pdcchBits = -ones(double(ctl.MTot), 1);             % -1 = not transmitted
    if cfg.fillControl
        nUse = 72 * double(ctl.NCCE);
        pdcchBits(1:nUse) = randi(rs, [0 1], nUse, 1);
    end
    if pdschOn
        % Every subframe is a new transport block, so NDI toggles each time a HARQ process is
        % used (TS 36.321 5.3.2.2). The process/subframe pattern repeats every 40 ms, so with
        % nFrames a multiple of 8 each process is used an even number of times and NDI also
        % toggles where the file loops.
        h = mod(n, 8);
        ndi(h+1)    = 1 - ndi(h+1);
        dci.HARQNo  = h;
        dci.NewData = ndi(h+1);
        [dciMsgs{n+1}, dciBits] = lteDCI(enb, dci);
        cand = ltePDCCHSpace(enb, ueCtl, {'bits', '1based'});
        cand = cand(all(cand >= 1 & cand <= 72 * double(ctl.NCCE), 2), :);
        assert(~isempty(cand), 'genLteDownlink:pdcch', ...
            ['No room for PDCCH format %d (%d CCE) in subframe %d: the control region has %d CCE. ' ...
             'Raise CFI or lower pdcchFormat.'], cfg.pdcchFormat, 2^cfg.pdcchFormat, enb.NSubframe, ctl.NCCE);
        pdcchBits(cand(1, 1):cand(1, 2)) = lteDCIEncode(ueCtl, dciBits);
    end
    sfGrid(ltePDCCHIndices(enb)) = ltePDCCH(enb, pdcchBits);

    if pdschOn
        [pdschInd, pdschInfo] = ltePDSCHIndices(enb, pdsch, pdsch.PRBSet);
        G = double(pdschInfo.G);
        % TS 36.213 7.1.7: above 0.93 the UE may skip decoding. Subframe 0 is the
        % worst case because PBCH, PSS and SSS take PDSCH resource elements.
        assert(infoBits / G <= 0.93, 'genLteDownlink:codeRate', ...
            'MCS %d gives code rate %.4f in subframe %d (limit 0.93). Lower mcs or CFI.', ...
            cfg.mcs, infoBits / G, enb.NSubframe);
        assert(~any(sfGrid(pdschInd)), 'genLteDownlink:collision', ...
            'PDSCH overlaps another channel in subframe %d.', n);
        trBlk = randi(rs, [0 1], tbs, 1);
        cw    = lteDLSCH(enb, pdsch, G, trBlk);
        sfGrid(pdschInd) = ltePDSCH(enb, pdsch, cw);

        trBlocks{n+1}  = int8(trBlk);
        sfActive(n+1)  = true;
        codedBits(n+1) = G;
    end

    grid(:, n*nSymSf + (1:nSymSf)) = sfGrid;
end

%% ---------------- OFDM modulation ----------------
[lteWave, ofdm] = lteOFDMModulate(enb, grid, cfg.windowing, cfg.nfft);
fs   = double(ofdm.SamplingRate);
Nfft = double(ofdm.Nfft);

% Windowing distorts the symbol edges, so check it before anything is written.
[evmPct, evmLimit] = windowEvm(lteWave, grid, enb, ofdm, pdsch.Modulation);
assert(evmPct <= evmLimit, 'genLteDownlink:windowing', ...
    ['windowing = %d samples gives %.1f%% EVM at the edge of the EVM window, above the %.1f%% ' ...
     'limit for %s (TS 36.104 Table 6.5.2-1). Use a smaller value or [].'], ...
    ofdm.Windowing, evmPct, evmLimit, pdsch.Modulation);

%% ---------------- Scaling to DAC full scale ----------------
% One gain for the whole file, so the CRS level is the same in every subframe.
rmsLin = sqrt(mean(abs(lteWave).^2));
switch lower(cfg.normalization)
    case 'peak'
        g = 10^(cfg.targetdBFS / 20) / max(abs(lteWave));
    case 'rms'
        g = 10^(cfg.targetdBFS / 20) / rmsLin;
end
waveform = single(lteWave * g);

peakLin = double(max(abs(waveform)));
peakdBFS = 20*log10(peakLin);
rmsdBFS  = 20*log10(rmsLin * g);
if peakLin > 1
    error('genLteDownlink:clipping', ...
        ['Peak is %+.2f dBFS, which would clip the DAC (PAPR %.1f dB). ' ...
         'Lower targetdBFS or use normalization ''peak''.'], peakdBFS, peakdBFS - rmsdBFS);
end

%% ---------------- Write files ----------------
outFile = cfg.outFile;
if isempty(outFile)
    name = sprintf('lte_dl_%dRB_cell%d_mcs%d_cfi%d_%dfr', cfg.NDLRB, cfg.NCellID, ...
        cfg.mcs, cfg.CFI, cfg.nFrames);
    outFile = fullfile(pwd, 'DL_generated', [name '.fc32']);
end
outFile = char(outFile);
[outDir, baseName] = fileparts(outFile);
if ~isempty(outDir) && ~isfolder(outDir)
    mkdir(outDir);
end
base = fullfile(outDir, baseName);

writeFc32(outFile, waveform);
readBack = readFc32(outFile);
assert(isequal(readBack, waveform), 'genLteDownlink:readback', 'Read-back of %s does not match.', outFile);

active = find(sfActive);
maxCodeRate = 0;
if ~isempty(active)
    maxCodeRate = infoBits / min(codedBits(active));
end
meta = struct();
meta.generator    = 'genLteDownlink.m';
meta.generated    = char(datetime('now', 'Format', 'yyyy-MM-dd HH:mm:ss'));
meta.format       = 'fc32: interleaved complex float32 (I,Q), little-endian, no header, full scale 1.0';
meta.sampleRateHz = fs;
meta.centerFreqHz = cfg.centerFreqHz;
meta.nSamples     = numel(waveform);
meta.durationSec  = numel(waveform) / fs;
meta.lte = struct( ...
    'duplex', 'FDD', 'NDLRB', cfg.NDLRB, 'Nfft', Nfft, 'windowing', double(ofdm.Windowing), ...
    'windowEvmPercent', evmPct, 'evmLimitPercent', evmLimit, ...
    'NCellID', cfg.NCellID, 'nPorts', 1, 'cyclicPrefix', cfg.CyclicPrefix, 'CFI', cfg.CFI, ...
    'Ng', cfg.Ng, 'phichDuration', cfg.PHICHDuration, 'nFrames', cfg.nFrames, ...
    'activeSubframes', cfg.activeSubframes, 'fillControl', cfg.fillControl, ...
    'RNTI', cfg.RNTI, 'prbFirst', cfg.prbStart, 'prbLast', cfg.prbStart + cfg.nPRB - 1, ...
    'nPRB', cfg.nPRB, 'mcs', cfg.mcs, 'iTbs', double(itbs), 'modulation', pdsch.Modulation, ...
    'tbsBits', tbs, 'maxCodeRate', maxCodeRate, 'usedREpercent', 100 * nnz(grid) / numel(grid));
meta.scaling = struct('mode', cfg.normalization, 'targetdBFS', cfg.targetdBFS, ...
    'gain', g, 'peakdBFS', peakdBFS, 'rmsdBFS', rmsdBFS, 'paprdB', peakdBFS - rmsdBFS);
meta.rngSeed = cfg.rngSeed;
meta.files.fc32 = outFile;
if cfg.saveJson, meta.files.json = [base '.json']; end
if cfg.saveMat,  meta.files.mat  = [base '.mat'];  end

%% ---------------- Verify: demodulate + decode what was written ----------------
verify = struct('done', false);
if cfg.verify
    verify = verifyFile(double(readBack) / g, enb, pdsch, ueCtl, grid, trBlocks, dciMsgs, tbs, Nfft);
    if ~verify.passed
        error('genLteDownlink:verify', ...
            ['%s failed the check: MIB errors %d, CFI errors %d, PDCCH missed %d, ' ...
             'PDSCH CRC fails %d, bit errors %d.'], outFile, verify.nMibErr, verify.nCfiErr, ...
            verify.nDciMiss, verify.nCrcFail, verify.nBitErrors);
    end
end
meta.verify = verify;

if cfg.saveMat
    ref = struct();
    ref.cfg       = cfg;
    ref.meta      = meta;
    ref.enb       = enb;
    ref.pdsch     = pdsch;
    ref.grid      = single(grid);      % transmitted resource grid (before scaling g)
    ref.trBlocks  = trBlocks;          % per subframe, empty where there is no PDSCH
    ref.sfActive  = sfActive;
    ref.gain      = g;
    ref.waveform  = waveform;          % identical to the .fc32 content
    save(meta.files.mat, '-struct', 'ref', '-v7');
end

if cfg.saveJson
    fid = fopen(meta.files.json, 'w');
    assert(fid > 0, 'genLteDownlink:io', 'Cannot open %s for writing.', meta.files.json);
    fprintf(fid, '%s\n', jsonencode(meta, 'PrettyPrint', true));
    fclose(fid);
end

info = meta;

%% ---------------- Report ----------------
fprintf('\nLTE downlink written: %s\n', outFile);
fprintf('  %.2f MS/s, %d samples (%.1f ms), fc %.3f MHz (metadata)\n', ...
    fs/1e6, numel(waveform), 1e3*numel(waveform)/fs, cfg.centerFreqHz/1e6);
fprintf('  %d RB cell %d, 1 port, CFI %d, Ng %s\n', cfg.NDLRB, cfg.NCellID, cfg.CFI, cfg.Ng);
fprintf('  PDSCH PRB %d-%d, MCS %d (%s), TBS %d bits, code rate <= %.2f, in %d/%d subframes\n', ...
    cfg.prbStart, cfg.prbStart + cfg.nPRB - 1, cfg.mcs, pdsch.Modulation, tbs, ...
    maxCodeRate, nnz(sfActive), nSfTotal);
fprintf('  %.1f%% of resource elements used\n', meta.lte.usedREpercent);
fprintf('  peak %.2f dBFS, RMS %.2f dBFS, PAPR %.1f dB\n', peakdBFS, rmsdBFS, peakdBFS - rmsdBFS);
fprintf('  windowing %d samples: worst EVM %.1f%% (limit %.1f%% for %s)\n', ...
    ofdm.Windowing, evmPct, evmLimit, pdsch.Modulation);
if verify.done
    fprintf(['  verify: MIB %d/%d, CFI %d/%d, PDCCH %d/%d, PDSCH CRC %d/%d, bit errors %d, ' ...
        'grid EVM %.1f dB -> PASS\n'], cfg.nFrames - verify.nMibErr, cfg.nFrames, ...
        nSfTotal - verify.nCfiErr, nSfTotal, numel(active) - verify.nDciMiss, numel(active), ...
        numel(active) - verify.nCrcFail, numel(active), verify.nBitErrors, verify.evmdB);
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
% ---- Cell ----
cfg.NDLRB           = 50;        % downlink bandwidth in RB: 6,15,25,50,75,100 (50 = 10 MHz)
cfg.NCellID         = 241;       % physical cell ID 0..503 (same as genLteUplink)
cfg.CyclicPrefix    = 'Normal';  % 'Normal' | 'Extended'
cfg.CFI             = 1;         % control format indicator 1..3 (control region size)
cfg.Ng              = 'Sixth';   % PHICH resources: 'Sixth' | 'Half' | 'One' | 'Two'
cfg.PHICHDuration   = 'Normal';  % 'Normal' | 'Extended'

% ---- Timing ----
cfg.nFrames         = 8;         % 10 ms frames; a multiple of 8 keeps PBCH and HARQ/NDI valid when looped
cfg.activeSubframes = 0:9;       % subframes (0..9) of each frame carrying PDSCH

% ---- PDSCH ----
cfg.RNTI            = 4660;      % C-RNTI (0x1234, same as srsRAN and genLteUplink)
cfg.prbStart        = 0;         % first PRB, 0-based; must be the start of an RBG
cfg.nPRB            = [];        % number of PRBs, whole RBGs; [] = up to the band edge (fully loaded)
cfg.mcs             = 10;        % I_MCS 0..28, TS 36.213 Table 7.1.7.1-1: 0-9 QPSK, 10-16 16QAM, 17-28 64QAM

% ---- Control region ----
cfg.pdcchFormat     = 2;         % PDCCH format 0..3 = 1, 2, 4, 8 CCE
cfg.fillControl     = true;      % fill the unused CCEs with random QPSK and send PHICH

% ---- OFDM ----
cfg.nfft            = [];        % [] = LTE Toolbox default (1024 for 50 RB = 15.36 MS/s); 768 = 11.52 MS/s as in srsRAN
cfg.windowing       = [];        % time-domain windowing length in samples; [] = LTE Toolbox default

% ---- Output scaling ----
cfg.normalization   = 'peak';    % 'peak' | 'rms'
cfg.targetdBFS      = -1;        % peak (or RMS) relative to full scale 1.0

% ---- Output ----
cfg.centerFreqHz    = 763e6;     % metadata only; the file is complex baseband
cfg.rngSeed         = 1;         % payload RNG seed; [] = use the global stream
cfg.outFile         = '';        % '' = auto name under './DL_generated/'
cfg.saveJson        = true;
cfg.saveMat         = true;

% ---- Checks ----
cfg.verify          = true;      % demodulate + decode the written file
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
    error('genLteDownlink:args', 'Parameters must be name/value pairs (optionally after one struct).');
end
names = [names, cellfun(@char, varargin(1:2:end), 'UniformOutput', false)];
vals  = [vals, varargin(2:2:end)];

known = fieldnames(cfg);
for i = 1:numel(names)
    k = find(strcmpi(known, names{i}), 1);
    if isempty(k)
        error('genLteDownlink:badParam', 'Unknown parameter "%s". Valid parameters:\n  %s', ...
            names{i}, strjoin(known.', ', '));
    end
    cfg.(known{k}) = vals{i};
end
end

%% =====================================================================
function validateConfig(cfg)
id = 'genLteDownlink:cfg';
isInt = @(x) isnumeric(x) && isscalar(x) && x == round(x);

assert(isInt(cfg.NDLRB) && ismember(cfg.NDLRB, [6 15 25 50 75 100]), id, ...
    'NDLRB must be one of 6, 15, 25, 50, 75, 100.');
assert(isInt(cfg.NCellID) && cfg.NCellID >= 0 && cfg.NCellID <= 503, id, 'NCellID must be an integer 0..503.');
assert(isInt(cfg.RNTI) && cfg.RNTI >= 1 && cfg.RNTI <= 65523, id, 'RNTI must be an integer 1..65523.');
assert(any(strcmpi(cfg.CyclicPrefix, {'Normal', 'Extended'})), id, ...
    'CyclicPrefix must be ''Normal'' or ''Extended''.');
assert(isInt(cfg.CFI) && cfg.CFI >= 1 && cfg.CFI <= 3, id, 'CFI must be 1, 2 or 3.');
assert(any(strcmpi(cfg.Ng, {'Sixth', 'Half', 'One', 'Two'})), id, ...
    'Ng must be ''Sixth'', ''Half'', ''One'' or ''Two''.');
assert(any(strcmpi(cfg.PHICHDuration, {'Normal', 'Extended'})), id, ...
    'PHICHDuration must be ''Normal'' or ''Extended''.');
% TS 36.211 Table 6.9.3-1: extended PHICH spans 3 symbols (6 RB cells have CFI+1 control symbols).
assert(strcmpi(cfg.PHICHDuration, 'Normal') || cfg.CFI + (cfg.NDLRB <= 10) >= 3, id, ...
    'PHICHDuration ''Extended'' needs a control region of at least 3 symbols: raise CFI.');

assert(isInt(cfg.nFrames) && cfg.nFrames >= 8 && cfg.nFrames <= 1024 && mod(cfg.nFrames, 8) == 0, id, ...
    'nFrames must be a multiple of 8, 8..1024, so that PBCH and the HARQ new-data indicator stay valid when looped.');
assert(all(ismember(cfg.activeSubframes, 0:9)), id, 'activeSubframes must be a subset of 0:9.');

P = rbgSize(cfg.NDLRB);
last = cfg.prbStart + cfg.nPRB;
assert(isInt(cfg.prbStart) && cfg.prbStart >= 0 && isInt(cfg.nPRB) && cfg.nPRB >= 1 && last <= cfg.NDLRB, id, ...
    'prbStart/nPRB must select at least one PRB inside the %d-RB carrier.', cfg.NDLRB);
assert(mod(cfg.prbStart, P) == 0 && (mod(last, P) == 0 || last == cfg.NDLRB), id, ...
    ['PRBs %d..%d are not whole RBGs. DCI format 1 allocates groups of %d PRBs at this bandwidth, ' ...
     'so start at a multiple of %d and end at a multiple of %d or the band edge.'], ...
    cfg.prbStart, last - 1, P, P, P);
assert(isInt(cfg.mcs) && cfg.mcs >= 0 && cfg.mcs <= 28, id, 'mcs must be an integer 0..28.');
assert(isInt(cfg.pdcchFormat) && cfg.pdcchFormat >= 0 && cfg.pdcchFormat <= 3, id, ...
    'pdcchFormat must be 0, 1, 2 or 3.');

assert(isempty(cfg.nfft) || (isInt(cfg.nfft) && cfg.nfft > 12 * cfg.NDLRB && mod(cfg.nfft, 128) == 0), id, ...
    'nfft must be [] or a multiple of 128 larger than the %d subcarriers.', 12 * cfg.NDLRB);
assert(isempty(cfg.windowing) || (isInt(cfg.windowing) && cfg.windowing >= 0), id, ...
    'windowing must be [] or an integer >= 0.');
assert(any(strcmpi(cfg.normalization, {'peak', 'rms'})), id, 'normalization must be ''peak'' or ''rms''.');
assert(isnumeric(cfg.targetdBFS) && isscalar(cfg.targetdBFS) && cfg.targetdBFS <= 0, id, ...
    'targetdBFS must be <= 0 dBFS.');
end

%% =====================================================================
function P = rbgSize(nRB)
% TS 36.213 Table 7.1.6.1-1
if nRB <= 10,     P = 1;
elseif nRB <= 26, P = 2;
elseif nRB <= 63, P = 3;
else,             P = 4;
end
end

function s = rbgBitmap(cfg)
% Resource allocation type 0 bitmap, RBG 0 first (TS 36.213 7.1.6.1)
P = rbgSize(cfg.NDLRB);
first = (0:ceil(cfg.NDLRB / P) - 1) * P;
s = char('0' + (first >= cfg.prbStart & first < cfg.prbStart + cfg.nPRB));
end

%% =====================================================================
function [evmPct, limit] = windowEvm(x, grid, enb, ofdm, modulation)
% Worst EVM of the first frame with the FFT window at either end of the EVM window
% (TS 36.104 Annex E.5.1). The equalizer of Annex E.6 is not applied.
bw = find([6 15 25 50 75 100] == enb.NDLRB);
if strcmpi(enb.CyclicPrefix, 'Normal')
    W  = [5 12 32 66 102 136];          % Table E.5.1-1
    cp = [9 18 36 72 108 144];
else
    W  = [28 58 124 250 378 504];       % Table E.5.1-2
    cp = [32 64 128 256 384 512];
end
ratio = W(bw) / cp(bw);                 % same fraction of the CP at any Nfft

cpLen  = double(ofdm.CyclicPrefixLengths);
nSamp  = 10 * (sum(cpLen) + numel(cpLen) * double(ofdm.Nfft));
ref    = grid(:, 1:10 * numel(cpLen));
used   = ref ~= 0;
evmPct = 0;
for frac = [1 - ratio, 1 + ratio] / 2
    rx = lteOFDMDemodulate(enb, x(1:nSamp), frac, double(ofdm.Nfft));
    evmPct = max(evmPct, 100 * norm(rx(used) - ref(used)) / norm(ref(used)));
end

switch modulation                       % Table 6.5.2-1
    case 'QPSK',  limit = 17.5;
    case '16QAM', limit = 12.5;
    case '64QAM', limit = 8;
end
end

%% =====================================================================
function v = verifyFile(x, enb, pdsch, ueCtl, grid, trBlocks, dciMsgs, tbs, Nfft)
% Decode the file like a receiver with known timing and a flat, unit-gain channel.
rxGrid = lteOFDMDemodulate(enb, x, 0.55, Nfft);
used   = grid ~= 0;
v = struct('done', true, 'passed', false, 'nMibErr', 0, 'nCfiErr', 0, 'nDciMiss', 0, ...
    'nCrcFail', 0, 'nBitErrors', 0, ...
    'evmdB', 20*log10(norm(rxGrid(used) - grid(used)) / norm(grid(used))));

nSymSf = size(lteDLResourceGrid(enb), 2);
for n = 0:numel(trBlocks)-1
    enb.NFrame    = floor(n / 10);
    enb.NSubframe = mod(n, 10);
    sf = rxGrid(:, n*nSymSf + (1:nSymSf));

    if enb.NSubframe == 0
        [~, ~, nfMod4, mibBits, nPorts] = ltePBCHDecode(enb, sf(ltePBCHIndices(enb)));
        ok = nPorts == 1 && nfMod4 == mod(enb.NFrame, 4);
        if ok
            mib = lteMIB(mibBits);
            ok = mib.NDLRB == enb.NDLRB && strcmpi(mib.Ng, enb.Ng) && ...
                strcmpi(mib.PHICHDuration, enb.PHICHDuration) && mib.NFrame + nfMod4 == enb.NFrame;
        end
        v.nMibErr = v.nMibErr + ~ok;
    end

    cfi = lteCFIDecode(ltePCFICHDecode(enb, sf(ltePCFICHIndices(enb))));
    v.nCfiErr = v.nCfiErr + (double(cfi) ~= enb.CFI);

    if isempty(trBlocks{n+1})
        continue;
    end
    found = ltePDCCHSearch(enb, ueCtl, ltePDCCHDecode(enb, sf(ltePDCCHIndices(enb))));
    hit = cellfun(@(d) sameDci(d, dciMsgs{n+1}), found);
    v.nDciMiss = v.nDciMiss + ~any(hit);

    ind  = ltePDSCHIndices(enb, pdsch, pdsch.PRBSet);
    soft = ltePDSCHDecode(enb, pdsch, sf(ind));
    [dec, crcErr] = lteDLSCHDecode(enb, pdsch, tbs, soft);
    if iscell(dec), dec = dec{1}; end
    v.nCrcFail   = v.nCrcFail + double(crcErr ~= 0);
    v.nBitErrors = v.nBitErrors + nnz(int8(dec) ~= trBlocks{n+1});
end
v.passed = v.nMibErr + v.nCfiErr + v.nDciMiss + v.nCrcFail + v.nBitErrors == 0;
end

function tf = sameDci(a, b)
tf = strcmp(a.DCIFormat, b.DCIFormat) && strcmp(a.Allocation.Bitmap, b.Allocation.Bitmap) && ...
    a.ModCoding == b.ModCoding && a.HARQNo == b.HARQNo && a.NewData == b.NewData && a.RV == b.RV && ...
    a.TPCPUCCH == b.TPCPUCCH;
end

%% =====================================================================
function writeFc32(fname, x)
fid = fopen(fname, 'w', 'ieee-le');
assert(fid > 0, 'genLteDownlink:io', 'Cannot open %s for writing.', fname);
closer = onCleanup(@() fclose(fid));
iq = [real(x(:)).'; imag(x(:)).'];                 % column-major -> I0 Q0 I1 Q1 ...
cnt = fwrite(fid, iq, 'float32');
assert(cnt == 2 * numel(x), 'genLteDownlink:io', 'Short write to %s.', fname);
end

function x = readFc32(fname)
fid = fopen(fname, 'r', 'ieee-le');
assert(fid > 0, 'genLteDownlink:io', 'Cannot open %s for reading.', fname);
closer = onCleanup(@() fclose(fid));
r = fread(fid, [2 Inf], 'float32=>single');
x = complex(r(1, :), r(2, :)).';
end

%% =====================================================================
function plotWaveform(w, resGrid, nSymSf, fs, cfg)
figure('Name', 'LTE downlink');
tl = tiledlayout(3, 1, 'TileSpacing', 'compact');
title(tl, sprintf('LTE DL: %d RB, cell %d, MCS %d, CFI %d', cfg.NDLRB, cfg.NCellID, cfg.mcs, cfg.CFI));

nexttile;
nShow = 10 * nSymSf;
imagesc(0:nShow-1, 0:size(resGrid, 1)-1, abs(resGrid(:, 1:nShow)));
axis xy;
xlabel('OFDM symbol (first frame)');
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
plot((0:nT-1) / fs * 1e3, abs(w(1:nT)));
grid on;
xlabel('Time (ms)');
ylabel('|x|');
title('Envelope: first frame');
yline(1, 'r--', 'full scale');
ylim([0 1.05]);
end
