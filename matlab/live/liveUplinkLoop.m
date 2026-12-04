function hist = liveUplinkLoop(link, refBase, opts, anaOpts)
%LIVEUPLINKLOOP Near-real-time capture-and-analyze loop.
%   Repeats: capture a snapshot on RF1 -> analyzeLteUplink -> update a
%   dashboard. The uplink must already be transmitting (link.startTx).
%   Stops when the dashboard is closed, after opts.maxSnapshots, or on Ctrl-C.
%
%   hist = liveUplinkLoop(link, refBase, opts, anaOpts)
%     link     X310Link or SimLink (open, transmitting)
%     refBase  reference base path (genLteUplink output, without extension)
%     opts     .snapshotMs   captured length per snapshot (ms)
%              .maxSnapshots stop after this many (Inf = until the figure is closed)
%              .pauseSec     extra wait between snapshots
%              .recordDir    '' = keep nothing; otherwise each snapshot is saved
%                            there as .fc32 + .json for later offline analysis
%              .recordOverwrite true (default) = delete the snap_* files of earlier
%                            runs in recordDir at the start, so it holds only this run
%              .quiet        true = one line per snapshot instead of the full report
%     anaOpts  struct of analyzeLteUplink options (plot/saveResults are forced off)
%
%   Analysis takes ~50 ms of CPU per 1 ms subframe, so a 40 ms snapshot
%   refreshes every ~2-3 s. Every snapshot is analyzed independently (its own
%   sync and CFO): separate captures do not share timing, so syncOffset/cfoHz
%   from one cannot be reused for the next.

fs = link.SampleRate;
nSamp = round(opts.snapshotMs * 1e-3 * fs);
anaOpts.plot = false;
anaOpts.saveResults = false;
anaArgs = [fieldnames(anaOpts).'; struct2cell(anaOpts).'];
anaArgs = anaArgs(:).';

if ~isempty(opts.recordDir)
    if ~isfolder(opts.recordDir)
        mkdir(opts.recordDir);
    elseif ~isfield(opts, 'recordOverwrite') || opts.recordOverwrite
        old = dir(fullfile(opts.recordDir, 'snap_*'));   % only our own files
        old = old(~[old.isdir]);
        for i = 1:numel(old)
            delete(fullfile(old(i).folder, old(i).name));
        end
        if ~isempty(old)
            fprintf('Deleted %d snapshot files of an earlier run in %s\n', numel(old), opts.recordDir);
        end
    end
end

hist = struct('k', {}, 'time', {}, 'status', {}, 'evmPct', {}, 'sinrdB', {}, ...
    'rawBER', {}, 'BLER', {}, 'nSubframes', {}, 'nCrcFail', {}, 'leakagedBc', {}, ...
    'cfoHz', {}, 'syncMethod', {}, 'syncdB', {}, 'txGapMs', {}, 'rxRmsdBFS', {}, 'rxPeakdBFS', {}, 'file', {});
D = createDashboard(fs);
tot = struct('sf', 0, 'crc', 0);

k = 0;
while isvalid(D.fig) && k < opts.maxSnapshots
    k = k + 1;
    r = [];
    h = struct('k', k, 'time', datetime('now'), 'status', "", 'evmPct', NaN, 'sinrdB', NaN, ...
        'rawBER', NaN, 'BLER', NaN, 'nSubframes', 0, 'nCrcFail', 0, 'leakagedBc', NaN, ...
        'cfoHz', NaN, 'syncMethod', "", 'syncdB', NaN, 'txGapMs', [], 'rxRmsdBFS', NaN, 'rxPeakdBFS', NaN, 'file', "");

    [x, ok, info] = link.capture(nSamp);
    h.time = info.time;
    h.rxRmsdBFS  = 10*log10(mean(abs(double(x)).^2) + eps);
    h.rxPeakdBFS = 20*log10(double(max(abs(x))) + eps);

    if ~ok
        h.status = sprintf("dropped samples (%d overruns, %d short frames): snapshot skipped", ...
            info.overruns, info.shortFrames);
    else
        if ~isempty(opts.recordDir)
            h.file = string(saveSnapshot(opts.recordDir, k, x, fs, info, refBase, link));
        end
        try
            if opts.quiet
                txt = evalc('r = analyzeLteUplink(refBase, x, ''rxSampleRate'', fs, anaArgs{:});'); %#ok<NASGU>
            else
                r = analyzeLteUplink(refBase, x, 'rxSampleRate', fs, anaArgs{:});
            end
            s = r.summary;
            h.status     = "ok";
            h.evmPct     = s.evmPct;
            h.sinrdB     = s.sinrdB;
            h.rawBER     = s.rawBER;
            h.BLER       = s.BLER;
            h.nSubframes = s.nSubframes;
            h.nCrcFail   = s.nCrcFail;
            h.leakagedBc = s.carrierLeakagedBc;
            h.cfoHz      = s.cfoHz;
            h.syncMethod = string(r.sync.method);
            if isfield(r.sync, 'metricdB'), h.syncdB = r.sync.metricdB; end
            h.txGapMs    = s.txGapMs;             % pauses of the TX between loops (re-synced)
            tot.sf  = tot.sf + s.nSubframes;
            tot.crc = tot.crc + s.nCrcFail;
        catch e
            if strcmp(e.identifier, 'analyzeLteUplink:sync')
                h.status = "no sync (uplink buried: canceller off, or TX/RX gain too low)";
            else
                h.status = "analysis error: " + string(e.message);
            end
        end
    end

    hist(end+1) = h; %#ok<AGROW>
    fprintf('[%3d] %s | rx %.1f dBFS rms, %.1f peak | ', k, char(h.time, 'HH:mm:ss'), h.rxRmsdBFS, h.rxPeakdBFS);
    if h.status == "ok"
        fprintf('EVM %.2f%% SINR %.1f dB rawBER %.2e BLER %d/%d leak %.1f dBc CFO %.0f Hz (%s)\n', ...
            h.evmPct, h.sinrdB, h.rawBER, h.nCrcFail, h.nSubframes, h.leakagedBc, h.cfoHz, h.syncMethod);
        if ~isempty(h.txGapMs)
            fprintf('      TX gap of %s ms between loops (re-synced, not counted in EVM/BLER)\n', ...
                strjoin(compose('%.2f', h.txGapMs), ', '));
        end
    else
        fprintf('%s\n', h.status);
    end
    if h.rxPeakdBFS > -1
        fprintf('      RX near full scale: lower rxGain or add attenuation\n');
    end

    if isvalid(D.fig)
        updateDashboard(D, hist, r, x, fs, tot);
    end
    if opts.pauseSec > 0, pause(opts.pauseSec); end
end
end

%% =====================================================================
function f = saveSnapshot(dirName, k, x, fs, info, refBase, link)
stamp = char(info.time, 'yyyyMMdd_HHmmss');
f = fullfile(dirName, sprintf('snap_%s_%04d.fc32', stamp, k));
fid = fopen(f, 'w', 'ieee-le');
assert(fid > 0, 'liveUplinkLoop:io', 'Cannot write %s', f);
fwrite(fid, [real(x(:)).'; imag(x(:)).'], 'float32');
fclose(fid);
m = struct('file', f, 'reference', refBase, 'sampleRateHz', fs, 'nSamples', numel(x), ...
    'time', char(info.time, 'yyyy-MM-dd HH:mm:ss.SSS'), 'overruns', info.overruns);
if isprop(link, 'Cfg'), m.radio = link.Cfg; end
fid = fopen(strrep(f, '.fc32', '.json'), 'w');
fprintf(fid, '%s\n', jsonencode(m, 'PrettyPrint', true));
fclose(fid);
end

%% =====================================================================
function D = createDashboard(fs)
D.fig = figure('Name', 'Live LTE uplink after cancellation', 'NumberTitle', 'off');
tl = tiledlayout(D.fig, 2, 2, 'TileSpacing', 'compact');
D.title = title(tl, 'waiting for the first snapshot');

D.ax1 = nexttile(tl);
yyaxis(D.ax1, 'left');
D.evm = plot(D.ax1, NaN, NaN, 'o-');
ylabel(D.ax1, 'EVM (%)');
yyaxis(D.ax1, 'right');
D.sinr = plot(D.ax1, NaN, NaN, 's-');
ylabel(D.ax1, 'SINR (dB)');
xlabel(D.ax1, 'snapshot');
grid(D.ax1, 'on');
title(D.ax1, 'EVM and SINR');

D.ax2 = nexttile(tl);
D.ber  = semilogy(D.ax2, NaN, NaN, 'o-');
hold(D.ax2, 'on');
D.bler = semilogy(D.ax2, NaN, NaN, 's-');
hold(D.ax2, 'off');
legend(D.ax2, {'raw BER', 'BLER'}, 'Location', 'southwest');
xlabel(D.ax2, 'snapshot');
grid(D.ax2, 'on');
ylim(D.ax2, [1e-6 1]);
title(D.ax2, 'raw BER and BLER (0 not shown)');

D.ax3 = nexttile(tl);
D.const = plot(D.ax3, NaN, NaN, '.', 'MarkerSize', 4);
axis(D.ax3, 'equal');
axis(D.ax3, [-1.6 1.6 -1.6 1.6]);
grid(D.ax3, 'on');
title(D.ax3, 'constellation (latest, ZF)');

D.ax4 = nexttile(tl);
D.psd = plot(D.ax4, NaN, NaN);
grid(D.ax4, 'on');
xlabel(D.ax4, 'baseband frequency (MHz)');
ylabel(D.ax4, 'PSD (dB/Hz)');
xlim(D.ax4, [-fs/2 fs/2] / 1e6);
title(D.ax4, 'RF1 spectrum (latest)');
drawnow;
end

function updateDashboard(D, hist, r, x, fs, tot)
k = [hist.k];
set(D.evm,  'XData', k, 'YData', [hist.evmPct]);
set(D.sinr, 'XData', k, 'YData', [hist.sinrdB]);
ber = [hist.rawBER];   ber(ber <= 0) = NaN;
bl  = [hist.BLER];     bl(bl <= 0) = NaN;
set(D.ber,  'XData', k, 'YData', ber);
set(D.bler, 'XData', k, 'YData', bl);
if ~isempty(r) && ~isempty(r.constellation.equalized)
    c = r.constellation.equalized;
    c = c(1:max(1, floor(numel(c)/5000)):end);
    set(D.const, 'XData', real(c), 'YData', imag(c));
else
    set(D.const, 'XData', NaN, 'YData', NaN);   % no stale constellation from an older snapshot
end
nfft = 2048;
if numel(x) >= nfft
    [p, f] = pwelch(double(x), hann(nfft), nfft/2, nfft, fs, 'centered');
    set(D.psd, 'XData', f/1e6, 'YData', 10*log10(p + eps));
end
h = hist(end);
if h.status == "ok"
    s = sprintf('#%d  EVM %.2f%%  SINR %.1f dB  BLER %d/%d  |  total BLER %d/%d', ...
        h.k, h.evmPct, h.sinrdB, h.nCrcFail, h.nSubframes, tot.crc, tot.sf);
else
    s = sprintf('#%d  %s', h.k, h.status);
end
D.title.String = s;
drawnow limitrate;
end
