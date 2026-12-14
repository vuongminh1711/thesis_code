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
%            'lte_ul_50RB_prb13-36_mcs10_500fr'. Looked up in 'UL_generated/'
%            next to this file. A path (with or without .fc32/.json/.mat)
%            also works. The .json and the .mat must both exist.
%   rx       Received signal: path to an interleaved complex float32 file
%            (.fc32), or a complex vector already in MATLAB.
%
%   Receiver chain
%     1. optional resampling to the LTE rate ('rxSampleRate')
%     2. timing, from signals a base station knows too: correlation with the
%        PRACH preamble; if that peak is weak, with the PUSCH DMRS. The DMRS
%        repeat every 10 ms, so the frame within the loop is then found by
%        comparing the payload (a base station has its own frame counter).
%        'syncOffset' skips the search.
%     3. CFO: coarse from the PRACH (+-'cfoMaxHz'); fine from the DMRS of the
%        first subframes (+-1 kHz, the DMRS are one slot apart), then tracked
%        per subframe. Without a PRACH in the capture only +-1 kHz is covered.
%     4. per subframe: SC-FDMA demodulation, IQ origin (DC) offset removal per
%        slot, DMRS channel estimate, MMSE or ZF equalization, transform
%        deprecoding, PUSCH and UL-SCH decoding, timing tracking (handles
%        sample-clock drift over long captures)
%
%   Metrics (all against the reference, so data-aided and exact)
%     EVM       evmMode 'simple' (default, summary.evmPct): RMS error of the
%               PUSCH data symbols after a ZF equalizer built from the DMRS
%               channel estimate and after transform deprecoding (DMRS and
%               SRS symbols excluded), IQ origin offset removed, one FFT
%               window per symbol (toolbox CP fraction 0.55), error power
%               summed over all analyzed subframes. ZF is used for EVM even
%               when 'equalizer' is MMSE, so EVM is not shrunk by the MMSE
%               bias. This is a receiver-side metric, NOT the TS 36.101
%               Annex F transmitter EVM.
%               evmMode 'annexF' (adds results.annexF): TS 36.101 Annex F:
%               per slot, frequency-offset and IQ-origin-offset removal,
%               data-aided ZF coefficients averaged over the slot (DMRS +
%               data), EVM_l and EVM_h with the FFT window at the extremities
%               of the window W (Table F.5.3-1/F.5.4-1, scaled to the FFT
%               size), RMS over 20 slots, max(EVM_l, EVM_h). Transient
%               exclusion periods are not applied.
%     SINR      summary.sinrdB = -EVM in dB (simple mode, ZF): the post-equalizer
%               signal to (interference + noise) ratio, unbiased.
%     raw BER   hard decisions on the codeword bits before turbo decoding;
%               the most sensitive measure of residual interference
%     coded BER errors in the decoded transport blocks
%     BLER      fraction of subframes whose transport-block CRC failed
%     carrier leakage  removed IQ origin offset power relative to the signal (dBc)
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
% ref.srs is not used here; note that its SeqGroup/SeqIdx hold only the last SRS
% subframe's u/v (genLteUplink sets them per subframe).
if ~isfield(meta, 'prach')
    error('analyzeLteUplink:oldRef', ['%s was made by an older genLteUplink (custom preamble, no PRACH). ' ...
        'Generate it again; captures of the old signal cannot be analyzed any more.'], refFiles.json);
end
refVars = {'ue', 'pusch', 'grid', 'trBlocks', 'sfActive', 'sfShortened', 'prach', 'gain'};
if any(strcmp(who('-file', refFiles.mat), 'meta')), refVars{end+1} = 'meta'; end
ref  = load(refFiles.mat, refVars{:});
if opt.checkReference
    checkReferenceFiles(meta, ref, refFiles);
end
refWave = [];                                 % the 4 bytes/sample reference, loaded only when needed

fs       = double(meta.sampleRateHz);
sfLen    = round(fs * 1e-3);
refLen   = double(meta.nSamples);            % one loop of the file
nSfRef   = 10 * double(meta.lte.nFrames);
ue       = ref.ue;
pusch    = ref.pusch;
nPRB     = numel(pusch.PRBSet);
tbs      = double(meta.lte.tbsBits);
nSymSf   = size(ref.grid, 2) / nSfRef;
gainTx   = double(ref.gain);
prach = [];                                   % the PRACH in the reference, [] = none
if meta.prach.enable
    prach = struct('wave', double(ref.prach.waveform(:)), 'start', double(ref.prach.startSample));
end
dmrsSf = dmrsWaveform(ue, pusch, ref.sfActive, sfLen);   % DMRS alone, one column per subframe of a frame

%% ---------------- Received signal ----------------
if ischar(rx) || isstring(rx)
    rxFile = strtrim(char(rx));   % a stray space from copy-paste would make the path relative
    assert(isfile(rxFile), 'analyzeLteUplink:io', 'Received file not found: ''%s''', rxFile);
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
    'cfoCoarseHz', NaN, 'cfoHz', NaN, 'cfoWaveformHz', NaN);
if ~isempty(opt.syncOffset)
    sync.method   = 'manual';
    sync.offset   = opt.syncOffset;
    sync.reliable = true;
else
    method = lower(opt.syncMethod);
    if strcmp(method, 'auto')
        if isempty(prach), method = 'dmrs'; else, method = 'prach'; end
    end
    if strcmp(method, 'prach')
        assert(~isempty(prach), 'analyzeLteUplink:sync', 'The reference has no PRACH; use syncMethod ''dmrs''.');
        [P, Pm] = findPrachs(x, prach.wave, skipSample, refLen, opt.syncThresholddB);
        [sync.metricdB, i] = max(Pm);             % the strongest one
        sync.offset   = P(i) - prach.start;
        sync.method   = 'prach';
        sync.reliable = sync.metricdB >= opt.syncThresholddB;
        if ~sync.reliable && strcmpi(opt.syncMethod, 'auto')
            fprintf('PRACH peak only %.1f dB above the floor; trying the DMRS.\n', sync.metricdB);
            method = 'dmrs';
        end
    end
    if strcmp(method, 'dmrs')
        refWave = loadRefWaveform(refFiles.mat, refWave);
        [sync.offset, sync.metricdB, sync.reliable] = syncDmrs(x, dmrsSf, refWave, skipSample, ...
            round(opt.syncDmrsMs * 1e-3 * fs), opt.syncDmrsThresholddB);
        sync.method = 'dmrs';
    end
    if strcmp(method, 'waveform')
        chunkLen = round(opt.syncChunkMs * 1e-3 * fs);
        refWave = loadRefWaveform(refFiles.mat, refWave);
        [sync.offset, sync.metricdB] = syncWaveform(x, refWave, skipSample, chunkLen, refLen, 1);
        [cfoW, rhoW] = waveformCfo(x, refWave, skipSample, chunkLen, sync.offset, refLen, fs, opt.cfoMaxHz);
        nSub = max(1, round(chunkLen / round(opt.syncSubblockUs * 1e-6 * fs)));
        if sync.metricdB < opt.syncThresholddB + 10 && nSub > 1
            % A CFO near a multiple of 1/syncChunkMs cancels the coherent correlation,
            % and a wrong lag can then just pass the threshold. Also try short
            % sub-blocks combined non-coherently (CFO tolerant) and keep the lag
            % whose CFO-compensated correlation with the reference is higher.
            [off2, met2] = syncWaveform(x, refWave, skipSample, chunkLen, refLen, nSub);
            [cfo2, rho2] = waveformCfo(x, refWave, skipSample, chunkLen, off2, refLen, fs, opt.cfoMaxHz);
            if rho2 > rhoW
                sync.offset = off2;
                sync.metricdB = met2;
                cfoW = cfo2;
            end
        end
        sync.cfoWaveformHz = cfoW;
        sync.method   = 'waveform';
        sync.reliable = sync.metricdB >= opt.syncThresholddB;
    end
    if ~sync.reliable
        error('analyzeLteUplink:sync', ...
            ['Sync failed: best correlation peak (%s) is %.1f dB above the floor, too weak to ' ...
             'trust. The uplink may be buried under interference. If another file ' ...
             'with the same timing synced (e.g. the after-SIC output), pass its ' ...
             'results.sync.offset and results.sync.cfoHz as ''syncOffset'' and ''cfoHz''.'], ...
            sync.method, sync.metricdB);
    end
end

%% ---------------- Coarse CFO ----------------
if strcmp(sync.method, 'prach')
    % A CFO also moves the PRACH peak (a ZC sequence is a chirp: 1.25 kHz looks like
    % a delay of one ZC sample, for root 1). The DMRS give the true timing, and with
    % it the PRACH gives the true CFO.
    maxLag = ceil(opt.cfoMaxHz / 1250 * fs / (839 * 1250)) + 16;
    sync.offset = sync.offset + dmrsLag(x, dmrsSf, ref.sfActive, sync.offset, ...
        floor(prach.start / sfLen) + 1, maxLag, opt.cfoInitSubframes);
end
cfo = 0;
if ~isempty(opt.cfoHz)
    cfo = opt.cfoHz;
    sync.cfoCoarseHz = cfo;
elseif opt.cfoCorrection && strcmp(sync.method, 'prach')
    cfo = prachCfo(x, sync.offset + prach.start, prach.wave, fs, opt.cfoMaxHz);
    sync.cfoCoarseHz = cfo;
elseif opt.cfoCorrection && any(strcmp(sync.method, {'waveform', 'manual'}))
    % Lab-only: coarse estimate aided by the known payload. The DMRS estimate below
    % covers +-1 kHz, which is all there is after a sync on the DMRS.
    if ~isnan(sync.cfoWaveformHz)
        cfo = sync.cfoWaveformHz;
    else
        refWave = loadRefWaveform(refFiles.mat, refWave);
        cfo = waveformCfo(x, refWave, skipSample, round(opt.syncChunkMs * 1e-3 * fs), ...
            sync.offset, refLen, fs, opt.cfoMaxHz);
    end
    sync.cfoCoarseHz = cfo;
end

%% ---------------- Loop starts ----------------
% Ref subframe m of loop r starts at rx sample  loopStart(r) + m*sfLen.
% Without a pause in the transmission loopStart(r) = offset + r*refLen. A TX that
% pauses between loops (e.g. transmitRepeat refilling late) shifts every later loop
% by the pause; with one sync point all subframes after it would be misplaced
% (raw BER 0.5, EVM of thousands of %). With resyncLoops every PRACH in the
% capture anchors its own loop, and the pauses are reported as TX gaps.
[loops, refWave] = findLoopStarts(x, sync, opt, prach, cfo, dmrsSf, refFiles.mat, ...
    refWave, skipSample, refLen, sfLen, fs, nRx);
sync.loops = loops;

%% ---------------- Subframes to analyze ----------------
r0 = loops.loop(1) + floor((skipSample - loops.start(1)) / refLen);
if loops.resynced
    r0 = max(r0, loops.loop(1));       % nothing before the first measured loop start
end
m0 = 0;
while subframeStart(r0, m0) < skipSample
    m0 = m0 + 1;
    if m0 == nSfRef, m0 = 0; r0 = r0 + 1; end
end

ctx = struct('ue', ue, 'pusch', pusch, 'nPRB', nPRB, 'tbs', tbs, 'nSymSf', nSymSf, ...
    'sfLen', sfLen, 'fs', fs, 'Nfft', double(meta.lte.Nfft), 'grid', ref.grid, 'trBlocks', {ref.trBlocks}, ...
    'sfShortened', ref.sfShortened, 'cec', channelEstimatorConfig(opt), ...
    'removeIq', opt.removeIqOffset, 'dcGrid', [], 'af', []);
% Resource grid of a unit DC offset after SC-FDMA demodulation (no RE is free
% of it: with the half-subcarrier shift, DC falls between subcarriers).
ctx.dcGrid = lteSCFDMADemodulate(ue, ones(sfLen, 1));
if strcmpi(opt.evmMode, 'annexF')
    ctx.af = annexFConfig(ue, fs, size(ref.grid, 1));
end

%% ---------------- Fine CFO and timing from the first subframes ----------------
% The sync point can be far from where the analysis starts (a PRACH late in a
% looped capture), so the window there may be off by the clock drift in between.
% The DMRS timing estimate (range +-Nfft/2) moves the window onto the signal; it
% also centres it on the channel's mean delay. Repeated so each pass starts
% from a better window and CFO.
timing0 = 0;
if opt.cfoCorrection || opt.trackTiming
    for pass = 1:3
        rr = r0; mm = m0; nUsed = 0; cfoRes = []; tauList = [];
        while nUsed < opt.cfoInitSubframes
            p = subframeStart(rr, mm) + timing0;
            if p + sfLen > nRx, break; end
            if ref.sfActive(mm+1) && p >= 0 && insideLoop(rr, mm)
                sfx = takeSubframe(x, p, sfLen, cfo, fs);
                ue1 = ueFor(ctx, mm);
                g1  = removeIqOffset(ctx, lteSCFDMADemodulate(ue1, sfx), mm, sfx);
                [dfHz, tau] = dmrsCfoTiming(ctx, g1, ue1);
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
    'timingSamples', zeros(cap, 1), 'tracked', false(cap, 1), ...
    'carrierLeakagedBc', zeros(cap, 1));

nSC = size(ref.grid, 1);
scErr = zeros(nSC, 1);
scRef = zeros(nSC, 1);
symErrPow = 0; symRefPow = 0;
hPow = 0; hCount = 0;
dcPow = 0; dcSigPow = 0;                 % removed IQ origin offset power, signal power
afEvm2 = zeros(0, 2);                     % Annex F: per-slot EVM^2, columns [EVM_l EVM_h]
afDc = 0; afSig = 0;

maxConst = opt.maxConstellationPoints;
constEq  = complex(zeros(0, 1, 'single'));
constRef = complex(zeros(0, 1, 'single'));

% Timing tracker: second-order loop, so a constant sample-clock offset (a
% timing ramp) is followed without lag. timingPos is where the signal sits
% relative to its nominal position; driftRate is its slope in samples per rx
% sample. Sign: positive = the signal arrives later and later, i.e. the rx
% sample clock runs faster than the tx clock (rate = +ppm*1e-6).
% Only the timing is tracked: the per-subcarrier frequency error of a sample
% clock offset (ppm * f, 9 Hz at the band edge of 10 MHz for 2 ppm) is not
% corrected, which limits EVM above about 10 ppm (3.5 % at 50 ppm, noise free).
timingPos   = timing0;    % estimated timing (samples) relative to the sync point
timingShift = timing0;    % integer part applied to the FFT window
driftRate   = 0;
pNomLast    = NaN;
k = 0;
rr = r0; mm = m0;
% How many PUSCH subframes fit in the received signal (for the progress line)
nExpect = 0;
[r2, m2] = deal(r0, m0);
while nExpect < maxSf && subframeStart(r2, m2) + timing0 + sfLen <= nRx
    nExpect = nExpect + (ref.sfActive(m2+1) && insideLoop(r2, m2));
    [r2, m2] = nextSubframe(r2, m2, nSfRef);
end
fprintf('Analyzing %s against %s: %d PUSCH subframes\n', ...
    ternary(isempty(rxFile), '<vector>', rxFile), refFiles.base, nExpect);
tLoop = tic;
curLoop = NaN;
while k < maxSf
    pNom = subframeStart(rr, mm);
    if rr ~= curLoop
        % A measured loop start already contains the timing drift up to there:
        % restart the timing estimate from it (the drift rate is kept).
        if ~isnan(curLoop) && loopMeasured(rr)
            timingPos = timing0;
            timingShift = timing0;
            pNomLast = NaN;
        end
        curLoop = rr;
    end
    if opt.trackTiming && ~isnan(pNomLast)
        timingPos = timingPos + driftRate * (pNom - pNomLast);   % predict across the gap
        timingShift = round(timingPos);
    end
    pNomLast = pNom;
    p = pNom + timingShift;
    if p + sfLen > nRx, break; end
    if ~ref.sfActive(mm+1) || p < 0 || ~insideLoop(rr, mm)
        [rr, mm] = nextSubframe(rr, mm, nSfRef);
        continue;
    end

    sfx = takeSubframe(x, p, sfLen, cfo, fs);
    out = processSubframe(ctx, sfx, mm, opt);
    if ~isempty(ctx.af)
        af = annexFSubframe(ctx, sfx, mm);
        afEvm2 = [afEvm2; af.evm2];       %#ok<AGROW>
        afDc  = afDc + af.dcPow;
        afSig = afSig + af.sigPow;
    end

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
    rec.carrierLeakagedBc(k) = 10*log10(out.dcPow / out.sigPow + eps);
    dcPow    = dcPow + out.dcPow;
    dcSigPow = dcSigPow + out.sigPow;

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
summary.evmMethod        = 'simple: ZF on DMRS estimate, PUSCH data REs, IQ offset removed (not TS 36.101 Annex F)';
summary.evmPct           = 100 * evmRms;
summary.evmdB            = 20*log10(evmRms);
summary.sinrdB           = -20*log10(evmRms);   % from the ZF EVM, so unbiased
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
    % Slope of the timing over rx samples: positive = rx sample clock faster than
    % the tx clock (the signal drifts later), negative = rx clock slower.
    summary.sampleClockOffsetPpm = 1e6 * c(1);
    summary.timingDriftSamples   = c(1) * (rec.rxSample(end) - rec.rxSample(1));
else
    summary.sampleClockOffsetPpm = NaN;
    summary.timingDriftSamples   = NaN;
end
summary.trackedFraction = mean(ok);
% Pauses in the transmission between loops (more than ~1 us off a seamless loop)
g = loops.gapSamples(isfinite(loops.gapSamples));
g = g(abs(g) > 16);
summary.nTxGaps  = numel(g);
summary.txGapMs  = 1e3 * g(:).' / fs;
summary.carrierLeakagedBc = 10*log10(dcPow / dcSigPow + eps);   % removed IQ origin offset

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
if ~isempty(ctx.af)
    results.annexF = annexFSummary(afEvm2, afDc, afSig, ctx.af);
end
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
    plotResults(results, x, refWave, gainTx, fs);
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

    function p = subframeStart(r, m)
        p = loopStart(r) + m * sfLen;
    end

    function s0 = loopStart(r)
        % rx sample of reference sample 0 in loop r; seamless outside the table
        j = r - loops.loop(1) + 1;
        if j < 1
            s0 = loops.start(1) + (r - loops.loop(1)) * refLen;
        elseif j > numel(loops.loop)
            s0 = loops.start(end) + (r - loops.loop(end)) * refLen;
        else
            s0 = loops.start(j);
        end
    end

    function ok = insideLoop(r, m)
        % false if the next loop starts before this subframe ends (samples lost)
        ok = subframeStart(r, m) + sfLen <= loopStart(r + 1);
    end

    function tf = loopMeasured(r)
        j = r - loops.loop(1) + 1;
        tf = j >= 1 && j <= numel(loops.loop) && ~strcmp(loops.how{j}, 'extrapolated');
    end
end

%% =====================================================================
function opt = defaultOptions()
% ---- Received signal ----
opt.rxSampleRate     = [];       % Hz; [] = the reference rate from the JSON. Otherwise resampled.
opt.skipMs           = 0;        % ignore the first ms of the received signal (e.g. canceller converging)
opt.maxSubframes     = [];       % stop after this many PUSCH subframes; [] = all available

% ---- Sync ----
opt.syncMethod       = 'auto';   % 'auto' (PRACH, then DMRS) | 'prach' | 'dmrs' | 'waveform' (known payload, lab only)
opt.syncOffset       = [];       % rx sample (0-based) where reference sample 0 sits; skips the search
opt.syncThresholddB  = 16;       % PRACH/waveform: correlation peak over its mean needed to trust the sync
opt.syncDmrsMs       = 20;       % received slice searched for the DMRS
opt.syncDmrsThresholddB = 20;    % DMRS: peak over the spread (standard deviation) of the correlation, 20*log10
opt.syncChunkMs      = 1;        % received slice correlated against the waveform (longer = more gain, less CFO tolerance)
opt.syncSubblockUs   = 125;      % if the coherent waveform correlation fails: sub-blocks combined non-coherently (CFO tolerant, ~+-4 kHz)
opt.resyncLoops      = true;     % re-sync on the PRACH at every loop of the reference: a pause in the TX between loops then costs no subframes and is reported (summary.txGapMs)
opt.checkReference   = true;     % error if the .json, .mat and .fc32 of the reference are not from the same run

% ---- CFO and timing tracking ----
opt.cfoCorrection    = true;     % estimate and remove carrier frequency offset
opt.cfoHz            = [];       % fixed CFO instead of estimating it (no tracking)
opt.cfoMaxHz         = 7500;     % search range of the coarse CFO
opt.cfoInitSubframes = 20;       % subframes averaged for the initial DMRS CFO estimate
opt.cfoLoopGain      = 0.05;     % per-subframe CFO tracking gain (0 = no tracking)
opt.trackTiming      = true;     % follow sample-clock drift
opt.timingKp         = 0.3;      % timing loop, proportional gain (per subframe)
opt.timingKi         = 0.05;     % timing loop, integral gain: learns the clock drift rate
opt.trackMaxEvmPct   = 50;       % freeze CFO/timing tracking on subframes worse than this

% ---- Receiver ----
opt.equalizer        = 'MMSE';   % 'MMSE' | 'ZF', for decoding (soft bits); EVM always uses ZF
opt.chanEstFreqWindow = 13;      % DMRS averaging over subcarriers (odd, or 0 = toolbox default)
opt.removeIqOffset   = true;     % estimate and remove the IQ origin (DC) offset per slot
opt.evmMode          = 'simple'; % 'simple' | 'annexF' (adds results.annexF, TS 36.101 Annex F)

% ---- Output ----
opt.maxConstellationPoints = 2e5; % equalized symbols kept for the constellation plot
opt.plot             = true;
opt.saveResults      = true;    % true = write <rx>_analysis.mat/.json next to the received file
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
assert(any(strcmpi(opt.syncMethod, {'auto', 'prach', 'dmrs', 'waveform'})), 'analyzeLteUplink:opt', ...
    'syncMethod must be ''auto'', ''prach'', ''dmrs'' or ''waveform''.');
assert(isNum(opt.syncDmrsMs) && opt.syncDmrsMs >= 1, 'analyzeLteUplink:opt', 'syncDmrsMs must be >= 1.');
assert(isempty(opt.syncOffset) || (isNum(opt.syncOffset) && opt.syncOffset == round(opt.syncOffset)), ...
    'analyzeLteUplink:opt', 'syncOffset must be [] or an integer sample index.');
assert(isempty(opt.cfoHz) || isNum(opt.cfoHz), 'analyzeLteUplink:opt', 'cfoHz must be [] or a number.');
assert(isNum(opt.syncChunkMs) && opt.syncChunkMs > 0, 'analyzeLteUplink:opt', 'syncChunkMs must be > 0.');
assert(any(strcmpi(opt.equalizer, {'MMSE', 'ZF'})), 'analyzeLteUplink:opt', ...
    'equalizer must be ''MMSE'' or ''ZF''.');
assert(isNum(opt.chanEstFreqWindow) && (opt.chanEstFreqWindow == 0 || mod(opt.chanEstFreqWindow, 2) == 1), ...
    'analyzeLteUplink:opt', 'chanEstFreqWindow must be 0 or odd.');
assert(any(strcmpi(opt.evmMode, {'simple', 'annexF'})), 'analyzeLteUplink:opt', ...
    'evmMode must be ''simple'' or ''annexF''.');
assert(isNum(opt.cfoMaxHz) && opt.cfoMaxHz > 0, 'analyzeLteUplink:opt', 'cfoMaxHz must be > 0.');
assert(isNum(opt.syncSubblockUs) && opt.syncSubblockUs > 0, 'analyzeLteUplink:opt', 'syncSubblockUs must be > 0.');
assert(isscalar(opt.resyncLoops) && (islogical(opt.resyncLoops) || isnumeric(opt.resyncLoops)), ...
    'analyzeLteUplink:opt', 'resyncLoops must be true or false.');
end

%% =====================================================================
function f = resolveReference(refName)
refName = strtrim(char(refName));   % a stray space from copy-paste would break the lookup
[d, b, e] = fileparts(refName);
if ~any(strcmpi(e, {'.fc32', '.json', '.mat', ''}))
    b = [b e];                    % a dot inside the name, not an extension
end
if isempty(d)
    here = fileparts(mfilename('fullpath'));
    cands = {fullfile(here, 'UL_generated'), fullfile(pwd, 'UL_generated'), pwd};
    d = '';
    for i = 1:numel(cands)
        if isfile(fullfile(cands{i}, [b '.json']))
            d = cands{i};
            break;
        end
    end
    assert(~isempty(d), 'analyzeLteUplink:ref', ...
        'Reference ''%s.json'' not found in:\n  %s', b, strjoin(cands, '\n  '));
end
f.base = b;
f.dir  = d;
f.json = fullfile(d, [b '.json']);
f.mat  = fullfile(d, [b '.mat']);
f.fc32 = fullfile(d, [b '.fc32']);
assert(isfile(f.json), 'analyzeLteUplink:ref', 'Missing ''%s''', f.json);
assert(isfile(f.mat), 'analyzeLteUplink:ref', ...
    'Missing ''%s''. Regenerate with genLteUplink and saveMat true.', f.mat);
end

function checkReferenceFiles(meta, ref, f)
% The .json, .mat and .fc32 must come from one genLteUplink run. A run that stops
% with an error (e.g. genLteUplink:verify) after writing the .fc32 leaves a new
% .fc32 next to the .json/.mat of an earlier run with the same name.
hint = 'Regenerate the reference with genLteUplink, or pass ''checkReference'', false to skip this check.';
if isfield(ref, 'meta')
    m = ref.meta;
    same = strcmp(char(m.generated), char(meta.generated)) && ...
        double(m.nSamples) == double(meta.nSamples) && ...
        abs(double(m.sampleRateHz) - double(meta.sampleRateHz)) <= 1e-6 * double(meta.sampleRateHz);
    if ~same
        error('analyzeLteUplink:staleRef', ...
            ['%s and %s are from different genLteUplink runs (generated %s / %s, %d / %d samples, ' ...
             '%.6g / %.6g Hz). %s'], f.json, f.mat, char(meta.generated), char(m.generated), ...
            double(meta.nSamples), double(m.nSamples), double(meta.sampleRateHz), double(m.sampleRateHz), hint);
    end
else
    warning('analyzeLteUplink:staleRef', '%s has no meta; cannot check that it matches %s.', f.mat, f.json);
end
if isfile(f.fc32)
    dFc = dir(f.fc32);
    dJs = dir(f.json);
    if dFc.bytes ~= 8 * double(meta.nSamples)
        error('analyzeLteUplink:staleRef', ...
            '%s holds %d samples but %s describes %d. %s', f.fc32, dFc.bytes / 8, f.json, ...
            double(meta.nSamples), hint);
    end
    % genLteUplink writes the .fc32 first and the .json last, so a .fc32 that is
    % clearly newer than the .json was written by a later (failed) run.
    if dFc.datenum > dJs.datenum + 60 / 86400
        error('analyzeLteUplink:staleRef', ...
            ['%s is newer than %s (%s vs %s): the .fc32 was rewritten by a run that did not ' ...
             'write the .json/.mat (e.g. genLteUplink:verify failed). %s'], f.fc32, f.json, ...
            dFc.date, dJs.date, hint);
    end
end
end

%% =====================================================================
function d = dmrsWaveform(ue, pusch, sfActive, sfLen)
% Time-domain PUSCH DMRS with nothing else, column k = subframe k-1 of a frame. They
% depend on the subframe but not on the frame. Zero where no frame has PUSCH.
ue.Shortened = 0;                      % SRS leave the DMRS unchanged
on = any(reshape(sfActive(:), 10, []), 2);
g = [];
for n = 0:9
    ue.NSubframe = n;
    gn = lteULResourceGrid(ue);
    if on(n+1)
        gn(ltePUSCHDRSIndices(ue, pusch)) = ltePUSCHDRS(ue, pusch);
    end
    g = [g, gn]; %#ok<AGROW>
end
d = reshape(lteSCFDMAModulate(ue, g), sfLen, 10);
end

function [offset, metricdB, ok] = syncDmrs(x, dmrsSf, refWave, skipSample, chunkLen, thrdB)
% Timing from the PUSCH DMRS. Every slot's DMRS is correlated with the received
% slice, and the correlation powers are added at the frame start each one implies
% (one DMRS symbol is only 67 us long, so this tolerates several kHz of CFO). That
% gives the timing modulo 10 ms. The frame within the loop, needed to compare bits
% with the right transport block, is the one whose known waveform fits best.
% metricdB: peak over the standard deviation of the correlation, 20*log10.
sfLen = size(dmrsSf, 1);
half  = sfLen / 2;
frLen = 10 * sfLen;
refLen = numel(refWave);
seg = double(x(skipSample+1 : min(numel(x), skipSample + chunkLen)));
nT  = numel(seg) - half + 1;
offset = skipSample;
metricdB = -Inf;
ok = false;
if nT < 1, return; end
d   = reshape(dmrsSf, half, 20);
nf  = 2^nextpow2(numel(seg) + half);
X   = fft(seg, nf);
t   = (0:nT-1).';
acc = zeros(frLen, 1);
for s = find(any(d, 1))
    c = abs(ifft(X .* conj(fft(d(:, s), nf)))).^2;
    acc = acc + accumarray(mod(t - (s-1)*half, frLen) + 1, c(1:nT), [frLen 1]);
end
[pk, i] = max(acc);
metricdB = 20*log10((pk - mean(acc)) / std(acc));
frameOff = i - 1;                      % a frame starts here in the slice, modulo 10 ms

nFr = refLen / frLen;
nB  = round(sfLen / 8);                % coherent over 125 us, so +-4 kHz of CFO is tolerated
nU  = floor(numel(seg) / nB) * nB;
score = zeros(nFr, 1);
for f = 1:nFr
    r = double(refWave(mod((0:nU-1).' - frameOff + (f-1)*frLen, refLen) + 1));
    score(f) = sum(abs(sum(reshape(seg(1:nU) .* conj(r), nB, []), 1)).^2);
end
[best, f] = max(score);
score(f) = -Inf;
offset = skipSample + frameOff - (f-1)*frLen;
if offset > skipSample                 % the loop that contains the start of the slice
    offset = offset - refLen;
end
ok = metricdB >= thrdB && best > 1.5 * max(score);
end

function lag = dmrsLag(x, dmrsSf, sfActive, offset, m1, maxLag, nMax)
% Timing error (samples, within +-maxLag) of a loop start, from the DMRS of up to nMax
% PUSCH subframes of that loop: first those from subframe m1 on, then those before it.
% Correlation powers of single DMRS symbols are added, so it does not need the CFO.
sfLen = size(dmrsSf, 1);
half  = sfLen / 2;
nf    = 2^nextpow2(half + 2 * maxLag);
acc   = zeros(2 * maxLag + 1, 1);
nSf   = numel(sfActive);
n = 0;
for m = [m1:nSf-1, m1-1:-1:0]
    p = offset + m * sfLen;
    if ~sfActive(m+1) || p - maxLag < 0 || p + sfLen + maxLag > numel(x), continue; end
    for s = 0:1
        seg = double(x(p + s*half - maxLag + (1:half + 2*maxLag)));
        c = abs(ifft(fft(seg, nf) .* conj(fft(dmrsSf(s*half + (1:half), mod(m, 10) + 1), nf)))).^2;
        acc = acc + c(1:2*maxLag+1);
    end
    n = n + 1;
    if n == nMax, break; end
end
lag = 0;
if n > 0
    [~, i] = max(acc);
    lag = i - 1 - maxLag;
end
end

function [L, refWave] = findLoopStarts(x, sync, opt, prach, cfo, dmrsSf, matFile, refWave, ...
    skipSample, refLen, sfLen, fs, nRx)
% Loop table. L.loop: consecutive loop indices (0 = the loop the sync found),
% L.start: rx sample (0-based) of reference sample 0 of that loop, L.how: 'sync',
% 'prach', 'dmrs', 'waveform' or 'extrapolated' (seamless from the loop before),
% L.gapSamples: start minus where a seamless loop would start (NaN if not measured),
% L.resynced: false = the single sync point is used for every loop (no PRACH in
% the reference, manual syncOffset, resyncLoops false, or no PRACH found).
L = struct('loop', 0, 'start', sync.offset, 'how', {{'sync'}}, 'gapSamples', NaN, ...
    'metricdB', sync.metricdB, 'resynced', false);
if ~opt.resyncLoops || isempty(prach) || strcmp(sync.method, 'manual')
    return;
end
thr = opt.syncThresholddB;
% with the CFO, which would otherwise move the peaks (see Coarse CFO)
w = prach.wave .* exp(2j * pi * cfo * (0:numel(prach.wave)-1).' / fs);
[P, Pm] = findPrachs(x, w, skipSample, refLen, thr);
P  = P(Pm >= thr);
Pm = Pm(Pm >= thr);
if isempty(P)
    return;
end
P = P - prach.start;                   % loop starts
anchors = P;
how = repmat({'prach'}, numel(P), 1);
met = Pm;
% Head: the samples before the first loop start belong to the loop before it,
% whose start is unknown if the TX paused in between.
if P(1) - skipSample >= sfLen
    if any(strcmp(sync.method, {'dmrs', 'waveform'}))
        h = sync.offset;
        hm = sync.metricdB;
        hOk = true;
        hHow = sync.method;
    else
        chunkLen = min(round(opt.syncDmrsMs * 1e-3 * fs), P(1) - skipSample);
        refWave = loadRefWaveform(matFile, refWave);
        [h, hm, hOk] = syncDmrs(x, dmrsSf, refWave, skipSample, chunkLen, opt.syncDmrsThresholddB);
        hHow = 'dmrs';
    end
    % A capture that starts inside a pause has no signal there: no head.
    if hOk && round((h - P(1)) / refLen) <= -1
        anchors = [h; anchors];
        how = [{hHow}; how];
        met = [hm; met];
    end
end
% Consecutive loop indices; a missing PRACH in between is filled in below.
idx = zeros(numel(anchors), 1);
for j = 2:numel(anchors)
    idx(j) = idx(j-1) + max(1, round((anchors(j) - anchors(j-1)) / refLen));
end
[~, j0] = min(abs(anchors - sync.offset));
idx = idx - idx(j0);
rLast = idx(end) + max(0, ceil((nRx - anchors(end)) / refLen));
r = (idx(1):rLast).';
n = numel(r);
L = struct('loop', r, 'start', zeros(n, 1), 'how', {repmat({'extrapolated'}, n, 1)}, ...
    'gapSamples', NaN(n, 1), 'metricdB', NaN(n, 1), 'resynced', true);
for i = 1:n
    j = find(idx == r(i), 1);
    if isempty(j)
        L.start(i) = L.start(i-1) + refLen;
    else
        L.start(i) = anchors(j);
        L.how{i} = how{j};
        L.metricdB(i) = met(j);
        if i > 1
            L.gapSamples(i) = anchors(j) - (L.start(i-1) + refLen);
        end
    end
end
end

function [pos, metdB] = findPrachs(x, w, skipSample, refLen, thrdB)
% All PRACHs in the received signal (0-based rx index of their first sample):
% matched-filter peaks over thrdB above the mean, at most one per half loop. If
% there is none, the highest peak, with its metdB below thrdB.
% A PRACH cut off by the start or end of the capture leaves a false peak 0.8 ms away
% (its cyclic prefix is a copy of its end). There only one end of w matches, whereas
% a true peak has both halves of w in it.
Lp = numel(w);
h1 = 1:floor(Lp/2);
h2 = h1(end)+1:Lp;
pos = zeros(0, 1);
metdB = zeros(0, 1);
seg = double(x(skipSample+1:end));
if numel(seg) < Lp
    pos = skipSample;
    metdB = -Inf;
    return;
end
c = abs(fftfilt(conj(flipud(w)), seg)).^2;
c(1:Lp-1) = 0;                         % filter not yet full
fl = mean(c(Lp:end));
half = floor(refLen / 2);
while true
    [pk, i] = max(c);
    m = 10*log10(pk / fl);
    if ~(m >= thrdB)
        if isempty(pos)
            pos = skipSample + (i - Lp);
            metdB = m;
        end
        break;
    end
    y  = seg(i-Lp+1 : i);
    ch = abs([w(h1)' * y(h1), w(h2)' * y(h2)]);
    if min(ch) < 0.4 * max(ch)
        c(max(1, i - 100):min(numel(c), i + 100)) = 0;      % false peak
        continue;
    end
    pos(end+1, 1) = skipSample + (i - Lp);   %#ok<AGROW>
    metdB(end+1, 1) = m;                     %#ok<AGROW>
    c(max(1, i - half):min(numel(c), i + half)) = 0;
end
[pos, o] = sort(pos);
metdB = metdB(o);
end

function [offset, metricdB] = syncWaveform(x, refWave, skipSample, chunkLen, refLen, nSub)
% Find where a slice of the received signal sits in the (looped) reference.
% Overlap-save cross-correlation against the whole reference. nSub > 1 splits
% the slice into nSub sub-blocks whose correlations are added in power
% (non-coherently): less gain, but a CFO up to ~1/(2*sub-block) is tolerated.
n1 = skipSample + 1;
n2 = min(numel(x), n1 + chunkLen - 1);
c  = double(x(n1:n2));
Lc = numel(c);
w  = [refWave(:); refWave(1:Lc-1)];    % cyclic extension so the slice may straddle the loop point
nBlk = 2^nextpow2(max(4 * Lc, 2^20));
step = nBlk - Lc + 1;
edges = round(linspace(0, Lc, nSub + 1));
C  = zeros(nBlk, nSub);
for q = 1:nSub
    cq = zeros(Lc, 1);
    cq(edges(q)+1 : edges(q+1)) = c(edges(q)+1 : edges(q+1));
    C(:, q) = conj(fft(cq, nBlk));
end
best = -Inf; bestLag = 0; sumPow = 0; nLag = 0;
for s = 1:step:refLen
    blk = double(w(s : min(numel(w), s + nBlk - 1)));
    F = fft(blk, nBlk);
    nValid = min(step, refLen - s + 1);
    r = zeros(nValid, 1);
    for q = 1:nSub
        rq = ifft(F .* C(:, q));
        r = r + abs(rq(1:nValid)).^2;
    end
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

function [cfo, rho] = waveformCfo(x, refWave, skipSample, chunkLen, offset, refLen, fs, maxHz)
% Reference-aided coarse CFO: z = rx .* conj(reference) is a tone at the CFO
% (times the channel); its spectral peak within +-maxHz, refined by parabolic
% interpolation. The slice is moved forward until the reference there carries
% signal (not a DTX subframe). rho is the CFO-compensated
% normalized correlation (0..1) at this offset, to compare candidate offsets.
refRms2 = mean(abs(double(refWave(refWave ~= 0))).^2);
cfo = 0;
rho = 0;
for s0 = skipSample : chunkLen : min(numel(x) - chunkLen, skipSample + refLen)
    ri = mod(s0 - offset + (0:chunkLen-1).', refLen) + 1;
    r  = double(refWave(ri));
    if mean(abs(r).^2) < 0.5 * refRms2
        continue;
    end
    z  = double(x(s0 + (1:chunkLen))) .* conj(r);
    cfo = toneHz(z, fs, maxHz);
    xc  = double(x(s0 + (1:chunkLen)));
    rho = abs(sum(z .* exp(-1j * 2 * pi * cfo * (0:chunkLen-1).' / fs))) / ...
        sqrt(sum(abs(xc).^2) * sum(abs(r).^2));
    return;
end
end

function cfo = prachCfo(x, pos, w, fs, maxHz)
% CFO from the PRACH w that starts at rx sample pos (0-based): rx .* conj(w) is a tone at
% the CFO. One sample of timing error costs about 85 Hz (root 1, 15.36 MS/s).
cfo = 0;
if pos < 0 || pos + numel(w) > numel(x), return; end
cfo = toneHz(double(x(pos + (1:numel(w)))) .* conj(w), fs, maxHz);
end

function f0 = toneHz(z, fs, maxHz)
% Frequency of the strongest tone in z within +-maxHz: FFT peak, parabolic interpolation.
nz = 2^nextpow2(16 * numel(z));
Z  = abs(fft(z, nz)).^2;
f  = (0:nz-1).' * fs / nz;
f(f >= fs/2) = f(f >= fs/2) - fs;
Z(abs(f) > maxHz) = 0;
[~, i] = max(Z);
im = mod(i - 2, nz) + 1;  ip = mod(i, nz) + 1;
den = Z(im) - 2 * Z(i) + Z(ip);
d = 0;
if den < 0, d = 0.5 * (Z(im) - Z(ip)) / den; end
f0 = f(i) + d * fs / nz;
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

% IQ origin (DC) offset, per slot (TS 36.101 6.5.2.1: removed before EVM)
[g, out.dcPow, out.sigPow] = removeIqOffset(ctx, g, m, sfx);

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
% ZF output for EVM, SINR and the constellation (unbiased); the selected
% equalizer only feeds the decoder.
zfRe = rxRe ./ hRe;
if strcmpi(opt.equalizer, 'ZF')
    eqRe = zfRe;
else
    eqRe = lteEqualizeMMSE(rxRe, hRe, max(nvar, 1e-12));
end
txRe = txGrid(ind);
out.hPow = mean(abs(hRe).^2);

% Frequency-domain error per subcarrier (before transform deprecoding)
[sc, ~] = ind2sub(size(g), ind);
e2 = abs(zfRe - txRe).^2;
out.scErr = accumarray(sc, e2, [size(g, 1) 1]);
out.scRef = accumarray(sc, abs(txRe).^2, [size(g, 1) 1]);

% Constellation-domain symbols (after the DFT despreading)
eqSym  = lteULDeprecode(zfRe, ctx.nPRB);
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
function [g, dcPow, sigPow] = removeIqOffset(ctx, g, m, sfx)
% IQ origin offset per slot: least-squares fit of a time-domain constant d,
% whose demodulated grid is d*ctx.dcGrid, jointly with a per-subcarrier channel
% that is constant over the slot (all transmitted REs of the reference are
% known). Removed if ctx.removeIq; dcPow/sigPow give the carrier leakage.
nSymSf = ctx.nSymSf;
nSlot  = nSymSf / 2;
half   = ctx.sfLen / 2;
txGrid = double(ctx.grid(:, m*nSymSf + (1:nSymSf)));
dcPow = 0;
sigPow = 0;
for s = 1:2
    cols = (s-1)*nSlot + (1:nSlot);
    d = estimateDc(g(:, cols), txGrid(:, cols), ctx.dcGrid(:, cols));
    if ctx.removeIq
        g(:, cols) = g(:, cols) - d * ctx.dcGrid(:, cols);
    end
    seg = sfx((s-1)*half + (1:half));
    dcPow  = dcPow + abs(d)^2;
    sigPow = sigPow + max(mean(abs(seg).^2) - abs(d)^2, eps);
end
end

function d = estimateDc(G, X, D)
% LS estimate of d in G = H(k).*X + d*D + noise, H(k) unknown per row (subcarrier):
% project the channel term out of every row, then fit d.
Ex = sum(abs(X).^2, 2);
on = Ex > 0;
Gp = G;
Dp = D;
Gp(on, :) = G(on, :) - (sum(conj(X(on, :)) .* G(on, :), 2) ./ Ex(on)) .* X(on, :);
Dp(on, :) = D(on, :) - (sum(conj(X(on, :)) .* D(on, :), 2) ./ Ex(on)) .* X(on, :);
d = sum(conj(Dp(:)) .* Gp(:)) / sum(abs(Dp(:)).^2);
end

%% =====================================================================
function af = annexFConfig(ue, fs, nSC)
% FFT window positions for the TS 36.101 Annex F EVM: for each SC-FDMA symbol the
% window W (Table F.5.3-1 normal CP / F.5.4-1 extended CP, scaled to this FFT
% size) is centred on the cyclic prefix; for the first symbol of a slot with
% normal CP the first 16 samples (at 30.72 MS/s, scaled) of the CP are excluded.
% start(l, 1) / start(l, 2) are the FFT start offsets into the CP for EVM_l / EVM_h,
% i.e. delta_c + alpha - floor(W/2) and delta_c + floor(W/2).
info = lteSCFDMAInfo(ue);
N  = double(info.Nfft);
cp = double(info.CyclicPrefixLengths(:)).';
nSym = numel(cp);
normalCP = ~isfield(ue, 'CyclicPrefixUL') || strcmpi(ue.CyclicPrefixUL, 'Normal');
nrbList = [6 15 25 50 75 100];
nfftNom = [128 256 512 1024 1536 2048];
if normalCP
    wNom = [5 12 32 66 102 136];
else
    wNom = [28 58 124 250 374 504];
end
i = find(nrbList == nSC / 12, 1);
assert(~isempty(i), 'analyzeLteUplink:annexF', 'No Annex F window length for %d RB.', nSC / 12);
W = round(wNom(i) * N / nfftNom(i));
excl0 = round(16 * fs / 30.72e6);
af = struct('N', N, 'cp', cp, 'nSym', nSym, 'nSC', nSC, 'W', W, 'fs', fs);
af.start = zeros(nSym, 2);
for l = 1:nSym
    excl = 0;
    if normalCP && cp(l) > min(cp)
        excl = excl0;                         % first symbol of the slot
    end
    ws = excl + floor((cp(l) - excl - W) / 2);
    af.start(l, :) = [ws, ws + W - 1];
end
af.symStart = [0, cumsum(cp(1:end-1) + N)];   % 0-based sample of each CP start
af.tSym = (af.symStart + cp) / fs;              % start of the useful part, s
af.k    = (0:nSC-1).' - nSC/2;                  % TS 36.211 5.6: frequency (k + 1/2)*15 kHz
af.bins = mod(af.k, N) + 1;
sfLen = af.symStart(end) + cp(end) + N;
af.D = {afDemod(af, ones(sfLen, 1), 1), afDemod(af, ones(sfLen, 1), 2)};
end

function G = afDemod(af, sfx, e)
% SC-FDMA demodulation with the FFT window at offset af.start(l, e) into the CP of
% symbol l: remove the half-subcarrier shift, FFT, and compensate the linear phase
% of the window offset (the exp(j*2*pi*f*dt) term of Annex F.4).
G = zeros(af.nSC, af.nSym);
n = (0:af.N-1).';
for l = 1:af.nSym
    so = af.start(l, e);
    dl = so - af.cp(l);                       % window start relative to the end of the CP
    seg = sfx(af.symStart(l) + so + (1:af.N));
    y = fft(seg .* exp(-1j * pi * (dl + n) / af.N));
    G(:, l) = y(af.bins) .* exp(-1j * 2 * pi * af.k * dl / af.N);
end
end

function out = annexFSubframe(ctx, sfx, m)
% TS 36.101 Annex F EVM of the PUSCH data in the two slots of subframe m, at both
% window extremities. Per slot: frequency offset (linear phase over the symbols),
% IQ origin offset, ZF coefficients time-averaged over the slot from the DMRS and
% data symbols (data-aided), equalization, transform deprecoding, EVM (F.2).
af = ctx.af;
ue = ueFor(ctx, m);
nSymSf = ctx.nSymSf;
nSlot  = nSymSf / 2;
half   = ctx.sfLen / 2;
X = double(ctx.grid(:, m*nSymSf + (1:nSymSf)));
dataMask = false(size(X));
dataMask(ltePUSCHIndices(ue, ctx.pusch)) = true;
eqMask = dataMask;
eqMask(ltePUSCHDRSIndices(ue, ctx.pusch)) = true;   % SRS symbol not used
out.evm2 = zeros(2, 2);                              % rows: slots, columns: [EVM_l EVM_h]
out.dcPow = 0;
out.sigPow = 0;
for e = 1:2
    G = afDemod(af, sfx, e);
    for s = 1:2
        cols = (s-1)*nSlot + (1:nSlot);
        Gs = G(:, cols);
        Xs = X(:, cols);
        Xm = Xs .* eqMask(:, cols);
        Dm = dataMask(:, cols);
        % frequency offset of the slot: slope of the common phase over the symbols
        H0 = sum(conj(Xm) .* Gs, 2) ./ max(sum(abs(Xm).^2, 2), eps);
        ph = angle(sum(conj(H0 .* Xm) .* Gs, 1));
        used = any(Xm ~= 0, 1);
        t  = af.tSym(cols);
        tc = t - mean(t(used));
        pf = polyfit(tc(used), unwrap(ph(used)), 1);
        Gs = Gs .* exp(-1j * pf(1) * tc);
        % IQ origin offset
        d  = estimateDc(Gs, Xs, af.D{e}(:, cols));
        Gs = Gs - d * af.D{e}(:, cols);
        % ZF equalizer from the slot average, then IDFT (transform deprecoding)
        H  = sum(conj(Xm) .* Gs, 2) ./ max(sum(abs(Xm).^2, 2), eps);
        Z  = Gs ./ H;
        z  = lteULDeprecode(Z(Dm), ctx.nPRB);
        i0 = lteULDeprecode(Xs(Dm), ctx.nPRB);
        out.evm2(s, e) = sum(abs(z - i0).^2) / sum(abs(i0).^2);
        if e == 1
            seg = sfx((s-1)*half + (1:half));
            out.dcPow  = out.dcPow + abs(d)^2;
            out.sigPow = out.sigPow + max(mean(abs(seg).^2) - abs(d)^2, eps);
        end
    end
end
end

function r = annexFSummary(evm2, dcPow, sigPow, af)
% Annex F.6: RMS of the per-slot EVM over 20 slots, separately at both window
% extremities, then the maximum. Reported over all analyzed slots and per
% complete group of 20 consecutive analyzed slots.
nSl = size(evm2, 1);
r = struct();
r.method = ['TS 36.101 Annex F: per-slot freq/IQ-offset removal, data-aided ZF over the slot, ' ...
    'EVM_l/EVM_h at the window W extremities, RMS over slots, max(EVM_l, EVM_h); no transient exclusion'];
r.windowW = af.W;
r.fftStartOffsets = af.start;            % per symbol: [EVM_l EVM_h] FFT start into the CP (samples)
r.nSlots = nSl;
r.evmLPct = 100 * sqrt(mean(evm2(:, 1)));
r.evmHPct = 100 * sqrt(mean(evm2(:, 2)));
r.evmPct  = max(r.evmLPct, r.evmHPct);
nG = floor(nSl / 20);
r.evmPer20SlotsPct = zeros(nG, 1);
for q = 1:nG
    rows = (q-1)*20 + (1:20);
    r.evmPer20SlotsPct(q) = 100 * sqrt(max(mean(evm2(rows, 1)), mean(evm2(rows, 2))));
end
r.evmWorst20SlotsPct = max([r.evmPer20SlotsPct; NaN]);
r.perSlotEvmPct = 100 * sqrt(evm2);      % columns [EVM_l EVM_h]
r.carrierLeakagedBc = 10*log10(dcPow / sigPow + eps);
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
if s.nTxGaps > 0
    fprintf('  TX gaps between loops: %s ms (re-synced on the next PRACH)\n', ...
        strjoin(compose('%.2f', s.txGapMs), ', '));
end
fprintf('  %d subframes (%.2f s) | rx peak %.1f dBFS, RMS %.1f dBFS\n', s.nSubframes, ...
    s.analyzedSec, r.rx.peakdBFS, r.rx.rmsdBFS);
fprintf('  EVM   %.2f%% (%.1f dB), median %.2f%%, worst subframe %.2f%%  ->  SINR %.1f dB\n', ...
    s.evmPct, s.evmdB, s.evmPctMedian, s.evmPctWorst, s.sinrdB);
fprintf('  raw BER   %.3e  (%d / %d bits, before decoding)\n', s.rawBER, s.rawBitErrors, s.rawBits);
fprintf('  coded BER %.3e  (%d / %d bits)\n', s.codedBER, s.codedBitErrors, s.codedBits);
fprintf('  BLER      %.3e  (%d / %d CRC fails)\n', s.BLER, s.nCrcFail, s.nSubframes);
fprintf('  carrier leakage (removed IQ offset) %.1f dBc\n', s.carrierLeakagedBc);
if isfield(r, 'annexF')
    a = r.annexF;
    fprintf('  Annex F EVM %.2f%% (EVM_l %.2f%%, EVM_h %.2f%%, W %d, %d slots, worst 20-slot %.2f%%)\n', ...
        a.evmPct, a.evmLPct, a.evmHPct, a.windowW, a.nSlots, a.evmWorst20SlotsPct);
end
fprintf('  %.1f s\n', r.elapsedSec);
end

%% =====================================================================
function plotResults(r, x, refWave, gainTx, fs)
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
nr = min(n, numel(refWave));
[pt, ft] = pwelch(double(refWave(1:nr)) / gainTx, hann(nfft), nfft/2, nfft, fs, 'centered');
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
