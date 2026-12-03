function results = analyzeLteUplink(refName, rx, varargin)
%ANALYZELTEUPLINK BER, EVM and constellation of a received LTE uplink, measured
%   against the reference written by genLteUplink.
%
%   The received signal is the uplink after it was mixed with the interference
%   and passed through the self-interference canceller (or any other point in
%   the chain). The reference .json and .mat tell the analyzer exactly what was
%   sent, so every bit and every symbol can be compared.
%
%   Usage
%     r = analyzeLteUplink(refName, rxFile)             % rxFile: path to a .fc32
%     r = analyzeLteUplink(refName, rxVector, 'rxSampleRate', fs)
%     r = analyzeLteUplink(refName, rxFile, 'maxSubframes', 500, 'skipMs', 20)
%     opts = analyzeLteUplink('defaults')               % all options with defaults
%
%   refName  Base name of the genLteUplink output, e.g.
%            'lte_ul_50RB_prb13-36_mcs10_500fr'. Looked up in 'UL generated/'
%            next to this file. A path (with or without .fc32/.json/.mat)
%            also works. The .json and the .mat must both exist.
%   rx       Received signal: path to an interleaved complex float32 file
%            (.fc32), or a complex vector already in MATLAB.
%
%   Receiver chain
%     1. optional resampling to the LTE rate ('rxSampleRate')
%     2. timing: correlation with the preamble; if that peak is weak (the
%        interference can be far stronger than the uplink), correlation with
%        a slice of the known LTE waveform, which has much more gain.
%        'syncOffset' skips the search.
%     3. CFO: coarse from the preamble's repeated symbols, fine from the DMRS
%        of the first subframes, then tracked per subframe
%     4. per subframe: SC-FDMA demodulation, DMRS channel estimate, MMSE
%        equalization, transform deprecoding, PUSCH and UL-SCH decoding,
%        timing tracking (handles sample-clock drift over long captures)
%
%   Metrics (all against the reference, so data-aided and exact)
%     EVM       RMS error of the equalized, deprecoded PUSCH symbols, as in
%               TS 36.101 Annex F but without the EVM-window search
%     SINR      -EVM in dB, the post-equalizer signal to (interference+noise)
%     raw BER   hard decisions on the codeword bits before turbo decoding;
%               the most sensitive measure of residual interference
%     coded BER errors in the decoded transport blocks
%     BLER      fraction of subframes whose transport-block CRC failed
%   plus EVM per subframe (time) and per subcarrier (frequency), the
%   constellation, and the received spectrum against the expected uplink.
%
%   The received file may be longer or shorter than the reference and may
%   start anywhere in it: a looped USRP playback is followed across loops.
%
%   Comparing points in the chain
%     Before cancellation the uplink can be buried under the interference and
%     sync can fail. If the before-SIC and after-SIC files share timing (same
%     capture, digital canceller), sync on the cleaner one and reuse it:
%       a = analyzeLteUplink(ref, 'after_sic.fc32');
%       b = analyzeLteUplink(ref, 'before_sic.fc32', ...
%                            'syncOffset', a.sync.offset, 'cfoHz', a.sync.cfoHz);
%
%   Requires LTE Toolbox (and Signal Processing Toolbox for resampling and
%   the spectrum plot).

if nargin == 1 && (ischar(refName) || isstring(refName)) && strcmpi(refName, 'defaults')
    results = defaultOptions();
    return;
end
narginchk(2, Inf);
opt = applyOverrides(defaultOptions(), varargin{:});
validateOptions(opt);
tStart = tic;

%% ---------------- Reference: .json + .mat ----------------
refFiles = resolveReference(refName);
meta = jsondecode(fileread(refFiles.json));
ref  = load(refFiles.mat, 'ue', 'pusch', 'grid', 'trBlocks', 'sfActive', ...
    'sfShortened', 'preamble', 'gain');
refWave = [];                                 % the 4 bytes/sample reference, loaded only when needed

fs       = double(meta.sampleRateHz);
sfLen    = round(fs * 1e-3);
refLen   = double(meta.nSamples);            % one loop of the file
lteStart = double(meta.lteStartSample);       % 0-based
nSfRef   = 10 * double(meta.lte.nFrames);
ue       = ref.ue;
pusch    = ref.pusch;
nPRB     = numel(pusch.PRBSet);
tbs      = double(meta.lte.tbsBits);
nSymSf   = size(ref.grid, 2) / nSfRef;
gainTx   = double(ref.gain);
hasPreamble = isfield(meta, 'preamble') && isfield(meta.preamble, 'enable') && meta.preamble.enable;

%% ---------------- Received signal ----------------
if ischar(rx) || isstring(rx)
    rxFile = char(rx);
    assert(isfile(rxFile), 'analyzeLteUplink:io', 'Received file not found: %s', rxFile);
    x = readFc32(rxFile);
else
    rxFile = '';
    assert(isnumeric(rx) && isvector(rx), 'analyzeLteUplink:args', ...
        'rx must be a .fc32 path or a complex vector.');
    x = single(rx(:));
end
rxFs = opt.rxSampleRate;
if isempty(rxFs), rxFs = fs; end

rxInfo = struct();
rxInfo.file          = rxFile;
rxInfo.sampleRateHz  = rxFs;
rxInfo.nSamples      = numel(x);
rxInfo.durationSec   = numel(x) / rxFs;
rxInfo.peakdBFS      = 20*log10(double(max(abs(x))) + eps);
rxInfo.rmsdBFS       = 10*log10(mean(abs(double(x)).^2) + eps);
% A clipped ADC pins I or Q at full scale (sc16 32767 -> 0.99997). Floats beyond
% 1.0 come from a simulation, not an ADC, and are not counted.
pinned = @(v) abs(v) >= 0.999 & abs(v) <= 1.0001;
adcLike = max(max(abs(real(x))), max(abs(imag(x)))) <= 1.0001;
rxInfo.clippedFraction = adcLike * mean(pinned(real(x)) | pinned(imag(x)));
if rxInfo.clippedFraction > 1e-4
    warning('analyzeLteUplink:clipping', ...
        '%.3f%% of received samples are at full scale: the capture is clipped.', ...
        100 * rxInfo.clippedFraction);
end

if abs(rxFs - fs) > 1e-6 * fs
    [p, q] = rat(fs / rxFs, 1e-7);
    fprintf('Resampling %.4f -> %.4f MS/s (%d/%d)...\n', rxFs/1e6, fs/1e6, p, q);
    x = single(resample(double(x), p, q));
end
nRx = numel(x);
assert(nRx >= 2 * sfLen, 'analyzeLteUplink:short', 'Received signal is shorter than 2 ms.');
skipSample = round(opt.skipMs * 1e-3 * fs);

%% ---------------- Timing sync ----------------
sync = struct('method', '', 'offset', NaN, 'metricdB', NaN, 'reliable', false, ...
    'cfoCoarseHz', NaN, 'cfoHz', NaN);
if ~isempty(opt.syncOffset)
    sync.method   = 'manual';
    sync.offset   = opt.syncOffset;
    sync.reliable = true;
else
    method = lower(opt.syncMethod);
    if strcmp(method, 'auto')
        if hasPreamble, method = 'preamble'; else, method = 'waveform'; end
    end
    if strcmp(method, 'preamble')
        assert(hasPreamble, 'analyzeLteUplink:sync', 'The reference has no preamble; use syncMethod ''waveform''.');
        [sync.offset, sync.metricdB] = syncPreamble(x, double(ref.preamble), skipSample, refLen);
        sync.method   = 'preamble';
        sync.reliable = sync.metricdB >= opt.syncThresholddB;
        if ~sync.reliable && strcmpi(opt.syncMethod, 'auto')
            fprintf('Preamble peak only %.1f dB above the floor; trying the LTE waveform.\n', sync.metricdB);
            method = 'waveform';
        end
    end
    if strcmp(method, 'waveform')
        chunkLen = round(opt.syncChunkMs * 1e-3 * fs);
        refWave = loadRefWaveform(refFiles.mat, refWave);
        [sync.offset, sync.metricdB] = syncWaveform(x, refWave, skipSample, chunkLen, refLen);
        sync.method   = 'waveform';
        sync.reliable = sync.metricdB >= opt.syncThresholddB;
    end
    if ~sync.reliable
        error('analyzeLteUplink:sync', ...
            ['Sync failed: best correlation peak (%s) is %.1f dB above the floor, below the ' ...
             '%.1f dB threshold. The uplink may be buried under interference. If another file ' ...
             'with the same timing synced (e.g. the after-SIC output), pass its ' ...
             'results.sync.offset and results.sync.cfoHz as ''syncOffset'' and ''cfoHz''.'], ...
            sync.method, sync.metricdB, opt.syncThresholddB);
    end
end

%% ---------------- Coarse CFO ----------------
cfo = 0;
if ~isempty(opt.cfoHz)
    cfo = opt.cfoHz;
    sync.cfoCoarseHz = cfo;
elseif opt.cfoCorrection && hasPreamble && strcmp(sync.method, 'preamble')
    cfo = preambleCfo(x, sync.offset, meta.preamble, fs);
    sync.cfoCoarseHz = cfo;
end

%% ---------------- Subframes to analyze ----------------
% Ref subframe m of loop r starts at rx sample  offset + r*refLen + lteStart + m*sfLen.
r0 = floor((skipSample - sync.offset - lteStart) / refLen);
m0 = 0;
while subframeStart(sync.offset, r0, m0) < skipSample
    m0 = m0 + 1;
    if m0 == nSfRef, m0 = 0; r0 = r0 + 1; end
end

ctx = struct('ue', ue, 'pusch', pusch, 'nPRB', nPRB, 'tbs', tbs, 'nSymSf', nSymSf, ...
    'sfLen', sfLen, 'fs', fs, 'Nfft', double(meta.lte.Nfft), 'grid', ref.grid, 'trBlocks', {ref.trBlocks}, ...
    'sfShortened', ref.sfShortened, 'cec', channelEstimatorConfig(opt));

%% ---------------- Fine CFO and timing from the first subframes ----------------
% The sync point can be far from where the analysis starts (a preamble late in a
% looped capture), so the window there may be off by the clock drift in between.
% The DMRS timing estimate (range +-Nfft/2) moves the window onto the signal; it
% also centres it on the channel's mean delay. Repeated so each pass starts
% from a better window and CFO.
timing0 = 0;
if opt.cfoCorrection || opt.trackTiming
    for pass = 1:3
        rr = r0; mm = m0; nUsed = 0; cfoRes = []; tauList = [];
        while nUsed < opt.cfoInitSubframes
            p = subframeStart(sync.offset, rr, mm) + timing0;
            if p + sfLen > nRx, break; end
            if ref.sfActive(mm+1) && p >= 0
                sfx = takeSubframe(x, p, sfLen, cfo, fs);
                ue1 = ueFor(ctx, mm);
                [dfHz, tau] = dmrsCfoTiming(ctx, lteSCFDMADemodulate(ue1, sfx), ue1);
                cfoRes(end+1) = dfHz;             %#ok<AGROW>
                tauList(end+1) = tau;             %#ok<AGROW>
                nUsed = nUsed + 1;
            end
            [rr, mm] = nextSubframe(rr, mm, nSfRef);
        end
        if isempty(cfoRes), break; end
        if opt.cfoCorrection && isempty(opt.cfoHz)
            cfo = cfo + median(cfoRes);
        end
        if opt.trackTiming
            timing0 = timing0 + round(median(tauList));
        end
    end
end
sync.cfoHz = cfo;
sync.initialTimingSamples = timing0;

%% ---------------- Main loop ----------------
maxSf = opt.maxSubframes;
if isempty(maxSf), maxSf = Inf; end

cap = min(maxSf, ceil(nRx / sfLen) + 1);
rec = struct('rxSample', zeros(cap, 1), 'loop', zeros(cap, 1), 'refSubframe', zeros(cap, 1), ...
    'evmPct', zeros(cap, 1), 'rawBitErrors', zeros(cap, 1), 'rawBits', zeros(cap, 1), ...
    'codedBitErrors', zeros(cap, 1), 'crcFail', false(cap, 1), 'cfoHz', zeros(cap, 1), ...
    'timingSamples', zeros(cap, 1), 'tracked', false(cap, 1));

nSC = size(ref.grid, 1);
scErr = zeros(nSC, 1);
scRef = zeros(nSC, 1);
symErrPow = 0; symRefPow = 0;
hPow = 0; hCount = 0;

maxConst = opt.maxConstellationPoints;
constEq  = complex(zeros(0, 1, 'single'));
constRef = complex(zeros(0, 1, 'single'));

% Timing tracker: second-order loop, so a constant sample-clock offset (a
% timing ramp) is followed without lag. Rate in samples per sample = -ppm*1e-6.
timingPos   = timing0;    % estimated timing (samples) relative to the sync point
timingShift = timing0;    % integer part applied to the FFT window
driftRate   = 0;
pNomLast    = NaN;
k = 0;
rr = r0; mm = m0;
% How many PUSCH subframes fit in the received signal (for the progress line)
nExpect = 0;
[r2, m2] = deal(r0, m0);
while nExpect < maxSf && subframeStart(sync.offset + timing0, r2, m2) + sfLen <= nRx
    nExpect = nExpect + ref.sfActive(m2+1);
    [r2, m2] = nextSubframe(r2, m2, nSfRef);
end
fprintf('Analyzing %s against %s: %d PUSCH subframes\n', ...
    ternary(isempty(rxFile), '<vector>', rxFile), refFiles.base, nExpect);
tLoop = tic;
while k < maxSf
    pNom = subframeStart(sync.offset, rr, mm);
    if opt.trackTiming && ~isnan(pNomLast)
        timingPos = timingPos + driftRate * (pNom - pNomLast);   % predict across the gap
        timingShift = round(timingPos);
    end
    pNomLast = pNom;
    p = pNom + timingShift;
    if p + sfLen > nRx, break; end
    if ~ref.sfActive(mm+1) || p < 0
        [rr, mm] = nextSubframe(rr, mm, nSfRef);
        continue;
    end

    sfx = takeSubframe(x, p, sfLen, cfo, fs);
    out = processSubframe(ctx, sfx, mm, opt);

    k = k + 1;
    rec.rxSample(k)       = p;
    rec.loop(k)           = rr;
    rec.refSubframe(k)    = mm;
    rec.evmPct(k)         = 100 * sqrt(out.errPow / out.refPow);
    rec.rawBitErrors(k)   = out.rawBitErrors;
    rec.rawBits(k)        = out.rawBits;
    rec.codedBitErrors(k) = out.codedBitErrors;
    rec.crcFail(k)        = out.crcFail;
    rec.cfoHz(k)          = cfo;
    rec.timingSamples(k)  = timingShift + out.tau;

    symErrPow = symErrPow + out.errPow;
    symRefPow = symRefPow + out.refPow;
    scErr = scErr + out.scErr;
    scRef = scRef + out.scRef;
    hPow   = hPow + out.hPow;
    hCount = hCount + 1;

    if numel(constEq) < maxConst
        nTake = min(numel(out.eqSym), maxConst - numel(constEq));
        constEq  = [constEq;  single(out.eqSym(1:nTake))];   %#ok<AGROW>
        constRef = [constRef; single(out.refSym(1:nTake))];  %#ok<AGROW>
    end

    % ---- tracking, only on subframes clean enough for the DMRS estimates to mean something ----
    trackOk = rec.evmPct(k) <= opt.trackMaxEvmPct;
    if trackOk && opt.cfoCorrection && isempty(opt.cfoHz)
        cfo = cfo + opt.cfoLoopGain * out.cfoResHz;
    end
    rec.tracked(k) = trackOk;
    if trackOk && opt.trackTiming
        e = rec.timingSamples(k) - timingPos;           % measured minus predicted
        timingPos = timingPos + opt.timingKp * e;
        driftRate = driftRate + opt.timingKi * e / sfLen;
    end

    if mod(k, opt.progressEvery) == 0
        el = toc(tLoop);
        fprintf('  %5d / %d subframes (%3.0f%%), %.0f s elapsed, ~%.0f s left | EVM so far %.2f%%, CRC fails %d\n', ...
            k, nExpect, 100 * k / max(nExpect, 1), el, el / k * max(nExpect - k, 0), ...
            100 * sqrt(symErrPow / symRefPow), nnz(rec.crcFail(1:k)));
    end
    [rr, mm] = nextSubframe(rr, mm, nSfRef);
end
assert(k > 0, 'analyzeLteUplink:empty', ...
    'No complete PUSCH subframe in the received signal after sync (offset %d, skip %d samples).', ...
    sync.offset, skipSample);
rec = structfun(@(v) v(1:k), rec, 'UniformOutput', false);

%% ---------------- Results ----------------
evmRms = sqrt(symErrPow / symRefPow);
rawErr = sum(rec.rawBitErrors);
rawBits = sum(rec.rawBits);
codedErr = sum(rec.codedBitErrors);

summary = struct();
summary.nSubframes       = k;
summary.analyzedSec      = k * 1e-3;
summary.evmPct           = 100 * evmRms;
summary.evmdB            = 20*log10(evmRms);
summary.sinrdB           = -20*log10(evmRms);
summary.evmPctMedian     = median(rec.evmPct);
summary.evmPctWorst      = max(rec.evmPct);
summary.rawBER           = rawErr / rawBits;
summary.rawBitErrors     = rawErr;
summary.rawBits          = rawBits;
summary.codedBER         = codedErr / (k * tbs);
summary.codedBitErrors   = codedErr;
summary.codedBits        = k * tbs;
summary.BLER             = nnz(rec.crcFail) / k;
summary.nCrcFail         = nnz(rec.crcFail);
summary.channelGaindB    = 10*log10(hPow / hCount);
summary.cfoHz            = mean(rec.cfoHz);
summary.cfoDriftHz       = rec.cfoHz(end) - rec.cfoHz(1);
% Clock offset from a line through the timing of the subframes that were clean
% enough to track (the others' DMRS timing is noise).
ok = rec.tracked;
if nnz(ok) >= 10 && max(rec.rxSample(ok)) > min(rec.rxSample(ok))
    c = polyfit(double(rec.rxSample(ok)), rec.timingSamples(ok), 1);
    summary.sampleClockOffsetPpm = 1e6 * c(1);
    summary.timingDriftSamples   = c(1) * (rec.rxSample(end) - rec.rxSample(1));
else
    summary.sampleClockOffsetPpm = NaN;
    summary.timingDriftSamples   = NaN;
end
summary.trackedFraction = mean(ok);

scIdx = find(scRef > 0);
perSc = struct('subcarrier', scIdx - 1, ...
    'freqHz', (scIdx - 1 - nSC/2) * 15e3 + 7.5e3, ...    % UL has a half-subcarrier shift
    'evmPct', 100 * sqrt(scErr(scIdx) ./ scRef(scIdx)));

results = struct();
results.summary     = summary;
results.perSubframe = rec;
results.perSubframe.timeSec = rec.rxSample / fs;
results.perSubcarrier = perSc;
results.constellation = struct('equalized', constEq, 'reference', constRef, ...
    'modulation', pusch.Modulation);
results.sync        = sync;
results.rx          = rxInfo;
results.reference   = struct('base', refFiles.base, 'json', refFiles.json, 'mat', refFiles.mat, ...
    'sampleRateHz', fs, 'lte', meta.lte);
results.options     = opt;
results.elapsedSec  = toc(tStart);

%% ---------------- Report ----------------
printReport(results);

if opt.plot
    refWave = loadRefWaveform(refFiles.mat, refWave);
    plotResults(results, x, refWave, meta, gainTx, fs);
end

if opt.saveResults && ~isempty(rxFile)
    [d, b] = fileparts(rxFile);
    outBase = fullfile(d, [b '_analysis']);
    save([outBase '.mat'], 'results', '-v7');
    js = rmfield(results, {'perSubframe', 'perSubcarrier', 'constellation'});
    fid = fopen([outBase '.json'], 'w');
    if fid > 0
        fprintf(fid, '%s\n', jsonencode(js, 'PrettyPrint', true));
        fclose(fid);
    end
    fprintf('  saved %s.{mat,json}\n', outBase);
    results.files = struct('mat', [outBase '.mat'], 'json', [outBase '.json']);
end

if nargout == 0
    clear results
end

    function p = subframeStart(offset, r, m)
        p = offset + r * refLen + lteStart + m * sfLen;
    end
end

%% =====================================================================
function opt = defaultOptions()
% ---- Received signal ----
opt.rxSampleRate     = [];       % Hz; [] = the reference rate from the JSON. Otherwise resampled.
opt.skipMs           = 0;        % ignore the first ms of the received signal (e.g. canceller converging)
opt.maxSubframes     = [];       % stop after this many PUSCH subframes; [] = all available

% ---- Sync ----
opt.syncMethod       = 'auto';   % 'auto' | 'preamble' | 'waveform'
opt.syncOffset       = [];       % rx sample (0-based) where reference sample 0 sits; skips the search
opt.syncThresholddB  = 16;       % correlation peak over its mean needed to trust the sync
opt.syncChunkMs      = 1;        % received slice correlated against the waveform (longer = more gain, less CFO tolerance)

% ---- CFO and timing tracking ----
opt.cfoCorrection    = true;     % estimate and remove carrier frequency offset
opt.cfoHz            = [];       % fixed CFO instead of estimating it (no tracking)
opt.cfoInitSubframes = 20;       % subframes averaged for the initial DMRS CFO estimate
opt.cfoLoopGain      = 0.05;     % per-subframe CFO tracking gain (0 = no tracking)
opt.trackTiming      = true;     % follow sample-clock drift
opt.timingKp         = 0.3;      % timing loop, proportional gain (per subframe)
opt.timingKi         = 0.05;     % timing loop, integral gain: learns the clock drift rate
opt.trackMaxEvmPct   = 50;       % freeze CFO/timing tracking on subframes worse than this

% ---- Receiver ----
opt.equalizer        = 'MMSE';   % 'MMSE' | 'ZF'
opt.chanEstFreqWindow = 13;      % DMRS averaging over subcarriers (odd, or 0 = toolbox default)

% ---- Output ----
opt.maxConstellationPoints = 2e5; % equalized symbols kept for the constellation plot
opt.plot             = true;
opt.saveResults      = true;     % <rx>_analysis.mat/.json next to the received file
opt.progressEvery    = 500;      % progress line every N subframes
end

%% =====================================================================
function opt = applyOverrides(opt, varargin)
names = {};
vals  = {};
if ~isempty(varargin) && isstruct(varargin{1})
    names = fieldnames(varargin{1}).';
    vals  = struct2cell(varargin{1}).';
    varargin(1) = [];
end
if mod(numel(varargin), 2) ~= 0
    error('analyzeLteUplink:args', 'Options must be name/value pairs (optionally after one struct).');
end
names = [names, cellfun(@char, varargin(1:2:end), 'UniformOutput', false)];
vals  = [vals, varargin(2:2:end)];

known = fieldnames(opt);
for i = 1:numel(names)
    k = find(strcmpi(known, names{i}), 1);
    if isempty(k)
        error('analyzeLteUplink:badParam', 'Unknown option "%s". Valid options:\n  %s', ...
            names{i}, strjoin(known.', ', '));
    end
    opt.(known{k}) = vals{i};
end
end

function validateOptions(opt)
isNum = @(x) isnumeric(x) && isscalar(x) && isreal(x);
assert(isempty(opt.rxSampleRate) || (isNum(opt.rxSampleRate) && opt.rxSampleRate > 0), ...
    'analyzeLteUplink:opt', 'rxSampleRate must be [] or a positive number (Hz).');
assert(isNum(opt.skipMs) && opt.skipMs >= 0, 'analyzeLteUplink:opt', 'skipMs must be >= 0.');
assert(isempty(opt.maxSubframes) || (isNum(opt.maxSubframes) && opt.maxSubframes >= 1), ...
    'analyzeLteUplink:opt', 'maxSubframes must be [] or >= 1.');
assert(any(strcmpi(opt.syncMethod, {'auto', 'preamble', 'waveform'})), 'analyzeLteUplink:opt', ...
    'syncMethod must be ''auto'', ''preamble'' or ''waveform''.');
assert(isempty(opt.syncOffset) || (isNum(opt.syncOffset) && opt.syncOffset == round(opt.syncOffset)), ...
    'analyzeLteUplink:opt', 'syncOffset must be [] or an integer sample index.');
assert(isempty(opt.cfoHz) || isNum(opt.cfoHz), 'analyzeLteUplink:opt', 'cfoHz must be [] or a number.');
assert(isNum(opt.syncChunkMs) && opt.syncChunkMs > 0, 'analyzeLteUplink:opt', 'syncChunkMs must be > 0.');
assert(any(strcmpi(opt.equalizer, {'MMSE', 'ZF'})), 'analyzeLteUplink:opt', ...
    'equalizer must be ''MMSE'' or ''ZF''.');
assert(isNum(opt.chanEstFreqWindow) && (opt.chanEstFreqWindow == 0 || mod(opt.chanEstFreqWindow, 2) == 1), ...
    'analyzeLteUplink:opt', 'chanEstFreqWindow must be 0 or odd.');
end

%% =====================================================================
function f = resolveReference(refName)
refName = char(refName);
[d, b, e] = fileparts(refName);
if ~any(strcmpi(e, {'.fc32', '.json', '.mat', ''}))
    b = [b e];                    % a dot inside the name, not an extension
end
if isempty(d)
    here = fileparts(mfilename('fullpath'));
    cands = {fullfile(here, 'UL generated'), fullfile(pwd, 'UL generated'), pwd};
    d = '';
    for i = 1:numel(cands)
        if isfile(fullfile(cands{i}, [b '.json']))
            d = cands{i};
            break;
        end
    end
    assert(~isempty(d), 'analyzeLteUplink:ref', ...
        'Reference "%s.json" not found in:\n  %s', b, strjoin(cands, '\n  '));
end
f.base = b;
f.dir  = d;
f.json = fullfile(d, [b '.json']);
f.mat  = fullfile(d, [b '.mat']);
assert(isfile(f.json), 'analyzeLteUplink:ref', 'Missing %s', f.json);
assert(isfile(f.mat), 'analyzeLteUplink:ref', ...
    'Missing %s. Regenerate with genLteUplink and saveMat true.', f.mat);
end

%% =====================================================================
function [offset, metricdB] = syncPreamble(x, pre, skipSample, refLen)
% Matched filter for the preamble over one loop of the file (plus a preamble),
% so at least one instance is inside the window if the capture is long enough.
L   = numel(pre);
n1  = skipSample + 1;
n2  = min(numel(x), skipSample + refLen + 2 * L);
seg = double(x(n1:n2));
c   = abs(fftfilt(conj(flipud(pre)), seg)).^2;
c(1:L-1) = 0;                          % filter not yet full
[pk, i] = max(c);
metricdB = 10*log10(pk / mean(c(L:end)));
offset = skipSample + (i - L);         % 0-based rx index of the first preamble sample
end

function [offset, metricdB] = syncWaveform(x, refWave, skipSample, chunkLen, refLen)
% Find where a slice of the received signal sits in the (looped) reference.
% Overlap-save cross-correlation against the whole reference.
n1 = skipSample + 1;
n2 = min(numel(x), n1 + chunkLen - 1);
c  = double(x(n1:n2));
Lc = numel(c);
w  = [refWave(:); refWave(1:Lc-1)];    % cyclic extension so the slice may straddle the loop point
nBlk = 2^nextpow2(max(4 * Lc, 2^20));
step = nBlk - Lc + 1;
C  = conj(fft(c, nBlk));
best = -Inf; bestLag = 0; sumPow = 0; nLag = 0;
for s = 1:step:refLen
    blk = double(w(s : min(numel(w), s + nBlk - 1)));
    r = ifft(fft(blk, nBlk) .* C);
    nValid = min(step, refLen - s + 1);
    r = abs(r(1:nValid)).^2;
    [pk, i] = max(r);
    if pk > best
        best = pk;
        bestLag = s - 1 + i - 1;       % reference index (0-based) matching rx sample skipSample
    end
    sumPow = sumPow + sum(r);
    nLag = nLag + nValid;
end
metricdB = 10*log10(best / (sumPow / nLag));
offset = skipSample - bestLag;         % rx index where reference sample 0 sits (may be negative)
end

function cfo = preambleCfo(x, offset, pre, fs)
% Phase rotation between the repeated preamble symbols. Range +-fs/(2*Nfft).
N = double(pre.symbolSamples);
s = offset + double(pre.cpSamples);
if double(pre.repeats) < 2 || s < 0 || s + 2*N > numel(x)
    cfo = 0;
    return;
end
y1 = double(x(s + (1:N)));
y2 = double(x(s + N + (1:N)));
cfo = angle(sum(conj(y1) .* y2)) * fs / (2 * pi * N);
end

%% =====================================================================
function sfx = takeSubframe(x, p, sfLen, cfo, fs)
sfx = double(x(p + (1:sfLen)));
if cfo ~= 0
    sfx = sfx .* exp(-1j * 2 * pi * cfo * (0:sfLen-1).' / fs);
end
end

function [r, m] = nextSubframe(r, m, nSf)
m = m + 1;
if m == nSf
    m = 0;
    r = r + 1;
end
end

function ue = ueFor(ctx, m)
ue = ctx.ue;
ue.NFrame    = floor(m / 10);
ue.NSubframe = mod(m, 10);
ue.Shortened = double(ctx.sfShortened(m+1));
end

function cec = channelEstimatorConfig(opt)
if opt.chanEstFreqWindow == 0
    cec = [];
else
    cec = struct('FreqWindow', opt.chanEstFreqWindow, 'TimeWindow', 1, ...
        'InterpType', 'cubic', 'PilotAverage', 'UserDefined');
end
end

function [dfHz, tau] = dmrsCfoTiming(ctx, g, ue)
% Raw DMRS channel samples of the two slots: their phase difference is the
% CFO (they are exactly one slot apart), their phase slope across subcarriers
% is the timing error in samples.
ind = ltePUSCHDRSIndices(ue, ctx.pusch);
drs = ltePUSCHDRS(ue, ctx.pusch);
h   = g(ind) .* conj(drs);
nPer = numel(h) / 2;
h0 = h(1:nPer);
h1 = h(nPer+1:end);
dfHz = angle(sum(conj(h0) .* h1)) / (2 * pi * 0.5e-3);
hs  = h0 + h1;
tau = -angle(sum(conj(hs(1:end-1)) .* hs(2:end))) * ctx.Nfft / (2 * pi);
end

function out = processSubframe(ctx, sfx, m, opt)
ue    = ueFor(ctx, m);
pusch = ctx.pusch;
g     = lteSCFDMADemodulate(ue, sfx);
nSymSf = ctx.nSymSf;
txGrid = double(ctx.grid(:, m*nSymSf + (1:nSymSf)));

% CFO residual and timing from raw DMRS
[out.cfoResHz, out.tau] = dmrsCfoTiming(ctx, g, ue);

if isempty(ctx.cec)
    [hest, nvar] = lteULChannelEstimate(ue, pusch, g);
else
    [hest, nvar] = lteULChannelEstimate(ue, pusch, ctx.cec, g);
end
[ind, info] = ltePUSCHIndices(ue, pusch);
rxRe = g(ind);
hRe  = hest(ind);
if strcmpi(opt.equalizer, 'ZF')
    eqRe = rxRe ./ hRe;
else
    eqRe = lteEqualizeMMSE(rxRe, hRe, max(nvar, 1e-12));
end
txRe = txGrid(ind);
out.hPow = mean(abs(hRe).^2);

% Frequency-domain error per subcarrier (before transform deprecoding)
[sc, ~] = ind2sub(size(g), ind);
e2 = abs(eqRe - txRe).^2;
out.scErr = accumarray(sc, e2, [size(g, 1) 1]);
out.scRef = accumarray(sc, abs(txRe).^2, [size(g, 1) 1]);

% Constellation-domain symbols (after the DFT despreading)
eqSym  = lteULDeprecode(eqRe, ctx.nPRB);
refSym = lteULDeprecode(txRe, ctx.nPRB);
out.eqSym  = eqSym;
out.refSym = refSym;
out.errPow = sum(abs(eqSym - refSym).^2);
out.refPow = sum(abs(refSym).^2);

% Raw (uncoded) BER: hard decisions on the descrambled codeword
soft = ltePUSCHDecode(ue, pusch, eqRe);
if iscell(soft), soft = soft{1}; end
trBlk = double(ctx.trBlocks{m+1});
cw    = lteULSCH(ue, pusch, trBlk);
hard  = double(soft > 0);              % LTE Toolbox: positive soft value = bit 1
out.rawBitErrors = nnz(hard ~= cw);
out.rawBits      = numel(cw);

% Coded BER / CRC
[dec, crcErr] = lteULSCHDecode(ue, pusch, ctx.tbs, soft);
if iscell(dec), dec = dec{1}; end
out.codedBitErrors = nnz(double(dec) ~= trBlk);
out.crcFail = crcErr ~= 0;
out.G = info.G;
end

%% =====================================================================
function printReport(r)
s = r.summary;
fprintf('\nLTE uplink analysis: %s\n', ternary(isempty(r.rx.file), '<vector>', r.rx.file));
fprintf('  reference %s  (%s, PRB %d-%d, MCS %d)\n', r.reference.base, ...
    r.reference.lte.modulation, r.reference.lte.prbFirst, r.reference.lte.prbLast, r.reference.lte.mcs);
fprintf('  sync %s, peak %.1f dB over floor, offset %d, CFO %.1f Hz', r.sync.method, ...
    r.sync.metricdB, r.sync.offset, r.sync.cfoHz);
if isfinite(s.sampleClockOffsetPpm)
    fprintf(', clock %+.2f ppm', s.sampleClockOffsetPpm);
end
fprintf('\n');
fprintf('  %d subframes (%.2f s) | rx peak %.1f dBFS, RMS %.1f dBFS\n', s.nSubframes, ...
    s.analyzedSec, r.rx.peakdBFS, r.rx.rmsdBFS);
fprintf('  EVM   %.2f%% (%.1f dB), median %.2f%%, worst subframe %.2f%%  ->  SINR %.1f dB\n', ...
    s.evmPct, s.evmdB, s.evmPctMedian, s.evmPctWorst, s.sinrdB);
fprintf('  raw BER   %.3e  (%d / %d bits, before decoding)\n', s.rawBER, s.rawBitErrors, s.rawBits);
fprintf('  coded BER %.3e  (%d / %d bits)\n', s.codedBER, s.codedBitErrors, s.codedBits);
fprintf('  BLER      %.3e  (%d / %d CRC fails)\n', s.BLER, s.nCrcFail, s.nSubframes);
fprintf('  %.1f s\n', r.elapsedSec);
end

%% =====================================================================
function plotResults(r, x, refWave, meta, gainTx, fs)
s = r.summary;
lte = r.reference.lte;
ttl = sprintf('%s | %d sf | EVM %.2f%% | raw BER %.2e | BLER %.2e', ...
    strrep(r.reference.base, '_', '\_'), s.nSubframes, s.evmPct, s.rawBER, s.BLER);

figure('Name', 'LTE UL analysis');
tl = tiledlayout(2, 2, 'TileSpacing', 'compact');
title(tl, ttl);

% ---- constellation ----
nexttile;
c = r.constellation.equalized;
ideal = unique(round(r.constellation.reference * 1e4) / 1e4);
if numel(c) > 2e4
    % density view for many points
    lim = 1.6 * max(abs([real(ideal); imag(ideal)]));
    edges = linspace(-lim, lim, 241);
    Nh = histcounts2(real(c), imag(c), edges, edges);
    ctr = (edges(1:end-1) + edges(2:end)) / 2;
    imagesc(ctr, ctr, log10(Nh.' + 1));
    axis xy equal tight;
    colormap(gca, flipud(gray));
    hold on;
else
    plot(real(c), imag(c), '.', 'MarkerSize', 4);
    axis equal;
    hold on;
end
plot(real(ideal), imag(ideal), 'r+', 'MarkerSize', 10, 'LineWidth', 1.5);
hold off;
grid on;
xlabel('I'); ylabel('Q');
title(sprintf('%s constellation (%d symbols)', lte.modulation, numel(c)));

% ---- EVM vs time ----
nexttile;
t = r.perSubframe.timeSec;
plot(t, r.perSubframe.evmPct, '.-');
hold on;
f = r.perSubframe.crcFail;
if any(f)
    plot(t(f), r.perSubframe.evmPct(f), 'rx', 'MarkerSize', 8);
    legend('EVM', 'CRC fail', 'Location', 'best');
end
hold off;
grid on;
xlabel('Time in received signal (s)');
ylabel('EVM (%)');
ber = r.perSubframe.rawBitErrors ./ r.perSubframe.rawBits;
if any(ber > 0)
    yyaxis right;
    semilogy(t(ber > 0), ber(ber > 0), '.');
    ylabel('raw BER (subframes with errors)');
    title('Per subframe');
else
    title('Per subframe (raw BER = 0 in every subframe)');
end

% ---- EVM vs frequency ----
nexttile;
plot(r.perSubcarrier.freqHz / 1e6, r.perSubcarrier.evmPct, '.-');
grid on;
xlabel('Baseband frequency (MHz)');
ylabel('EVM (%)');
title(sprintf('Per subcarrier, PRB %d-%d', lte.prbFirst, lte.prbLast));

% ---- spectrum ----
nexttile;
p0 = r.perSubframe.rxSample(1);
n  = min(numel(x) - p0, round(0.2 * fs));
nfft = 4096;
[pr, fr] = pwelch(double(x(p0 + (1:n))), hann(nfft), nfft/2, nfft, fs, 'centered');
plot(fr / 1e6, 10*log10(pr));
hold on;
% expected uplink at the received level: reference / tx gain * channel gain
w0 = double(meta.lteStartSample);
nr = min(n, numel(refWave) - w0);
[pt, ft] = pwelch(double(refWave(w0 + (1:nr))) / gainTx, hann(nfft), nfft/2, nfft, fs, 'centered');
plot(ft / 1e6, 10*log10(pt) + s.channelGaindB, '--', 'LineWidth', 1);
hold off;
grid on;
xlabel('Baseband frequency (MHz)');
ylabel('PSD (dB/Hz)');
legend('received', 'uplink alone (estimated level)', 'Location', 'south');
title('Spectrum');
xlim([-fs/2 fs/2] / 1e6);
end

%% =====================================================================
function w = loadRefWaveform(matFile, w)
if isempty(w)
    s = load(matFile, 'waveform');
    w = s.waveform;
end
end

function x = readFc32(fname)
fid = fopen(fname, 'r', 'ieee-le');
assert(fid > 0, 'analyzeLteUplink:io', 'Cannot open %s for reading.', fname);
closer = onCleanup(@() fclose(fid));
r = fread(fid, [2 Inf], 'float32=>single');
x = complex(r(1, :), r(2, :)).';
end

function out = ternary(c, a, b)
if c, out = a; else, out = b; end
end
