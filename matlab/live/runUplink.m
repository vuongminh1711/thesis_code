function out = runUplink(cfg)
%RUNUPLINK Transmit the LTE uplink on X310 RF0 and receive after the canceller
%   on RF1, in one of three modes. Called by main.m; see there for cfg.
%
%   'live'    loop the uplink, then capture snapshots and analyze them as they
%             come in (liveUplinkLoop), until the dashboard is closed
%   'record'  loop the uplink, capture one long contiguous file for offline
%             analysis, then analyze it (thesis numbers come from these files)
%   'depth'   uplink OFF: RF1 power with the canceller off, then on
%             (cancellation depth of the downlink interference)
%
%   The transmitter is stopped and the radio released on return, on error
%   and on Ctrl-C (onCleanup).

here  = fileparts(mfilename('fullpath'));
ulDir = fullfile(here, '..', 'UL');
addpath(ulDir);

%% ---------------- Reference uplink ----------------
refBase = referenceBase(cfg, ulDir);
if ~cfg.regenerate && isfile([refBase '.mat']) && ~referenceMatches([refBase '.mat'], cfg.gen)
    % Not regenerated silently: earlier captures were made with the existing file
    error('runUplink:refMismatch', ['%s was built with other settings than cfg.gen. ' ...
        'Give the new settings their own cfg.refName, or set cfg.regenerate = true to overwrite it.'], refBase);
end
if cfg.regenerate || ~isfile([refBase '.mat'])
    fprintf('Generating reference %s\n', refBase);
    genLteUplink(cfg.gen, 'outFile', [refBase '.fc32'], 'plot', false);
end
S = load([refBase '.mat'], 'waveform', 'meta');
fs = double(S.meta.sampleRateHz);
fprintf('Reference %s: %.2f MS/s, loop %.1f ms\n', refBase, fs/1e6, 1e3*numel(S.waveform)/fs);

%% ---------------- Radio ----------------
switch lower(cfg.backend)
    case 'x310'
        rc = cfg.radio;
        rc.sampleRate = fs;
        link = X310Link(rc);
    case 'sim'
        sc = cfg.sim;
        sc.sampleRate = fs;
        link = SimLink(sc);
    otherwise
        error('runUplink:cfg', 'backend must be ''x310'' or ''sim''.');
end
cleanup = onCleanup(@() link.close());   % stops TX even on Ctrl-C/error
link.open();

out = struct('mode', cfg.mode, 'reference', refBase);
switch lower(cfg.mode)
    case 'live'
        link.startTx(S.waveform);
        out.history = liveUplinkLoop(link, refBase, cfg.live, cfg.analysis);

    case 'record'
        link.startTx(S.waveform);
        pause(cfg.record.settleSec);
        n = round(cfg.record.seconds * fs);
        fprintf('Recording %.2f s (%d samples) from RF1...\n', cfg.record.seconds, n);
        [x, ok, info] = link.capture(n);
        link.stopTx();
        if ~ok
            warning('runUplink:dropped', '%d overruns / %d short frames: the file has gaps.', ...
                info.overruns, info.shortFrames);
        end
        out.file = writeCapture(cfg.record.dir, cfg.record.name, x, fs, info, refBase, link);
        if cfg.record.analyze
            a = cfg.analysis;
            a.plot = true;
            args = [fieldnames(a).'; struct2cell(a).'];
            out.results = analyzeLteUplink(refBase, out.file, args{:});
        end

    case 'depth'
        link.stopTx();
        n = round(cfg.depth.ms * 1e-3 * fs);
        bw = double(S.meta.lte.NULRB) * 180e3;
        cfg.depth.prompt('Canceller OFF, downlink (AWG) ON. Press Enter...', link, false);
        pOff = bandPowerdBFS(captureChecked(link, n), fs, bw);
        cfg.depth.prompt('Canceller ON. Press Enter...', link, true);
        pOn  = bandPowerdBFS(captureChecked(link, n), fs, bw);
        out.depth = struct('offdBFS', pOff, 'ondBFS', pOn, 'depthdB', pOff - pOn, 'bandwidthHz', bw);
        fprintf('In-band (%.1f MHz) power: canceller off %.1f dBFS, on %.1f dBFS -> depth %.1f dB\n', ...
            bw/1e6, pOff, pOn, pOff - pOn);
        fprintf('  (meaningful only while the "on" level is above the RX noise floor: check with the AWG off)\n');

    otherwise
        error('runUplink:cfg', 'mode must be ''live'', ''record'' or ''depth''.');
end
end

%% =====================================================================
function base = referenceBase(cfg, ulDir)
% Same naming as genLteUplink's auto name, built from its defaults + cfg.gen
name = cfg.refName;
if isempty(name)
    g = genLteUplink('defaults');
    f = fieldnames(cfg.gen);
    for i = 1:numel(f), g.(f{i}) = cfg.gen.(f{i}); end
    name = sprintf('lte_ul_%dRB_prb%d-%d_mcs%d_%dfr', g.NULRB, g.prbStart, ...
        g.prbStart + g.nPRB - 1, g.mcs, g.nFrames);
end
name = char(name);
[d, b, e] = fileparts(name);
if any(strcmpi(e, {'.fc32', '.json', '.mat'})), name = fullfile(d, b); end
if isempty(d)
    base = fullfile(ulDir, 'UL generated', name);   % plain name: the generator's folder
else
    base = name;                                    % a path: used as is
end
end

function tf = referenceMatches(matFile, gen)
% true if every field of cfg.gen equals what the stored reference was built with
S = load(matFile, 'cfg');
tf = isfield(S, 'cfg');
if ~tf, return; end
names = fieldnames(S.cfg);
f = fieldnames(gen);
for i = 1:numel(f)
    k = find(strcmpi(names, f{i}), 1);            % genLteUplink names are case-insensitive
    if isempty(k), tf = false; return; end
    stored = S.cfg.(names{k});
    want   = gen.(f{i});
    same = isequal(stored, want) || ...
        ((ischar(stored) || isstring(stored)) && (ischar(want) || isstring(want)) && strcmpi(stored, want));
    if ~same, tf = false; return; end
end
end

function x = captureChecked(link, n)
[x, ok, info] = link.capture(n);
if ~ok
    warning('runUplink:dropped', 'Capture dropped samples (%d overruns): power estimate may be off.', info.overruns);
end
end

function f = writeCapture(dirName, name, x, fs, info, refBase, link)
if ~isfolder(dirName), mkdir(dirName); end
if isempty(name)
    name = ['rx_' char(info.time, 'yyyyMMdd_HHmmss')];
end
f = fullfile(dirName, [name '.fc32']);
fid = fopen(f, 'w', 'ieee-le');
assert(fid > 0, 'runUplink:io', 'Cannot write %s', f);
fwrite(fid, [real(x(:)).'; imag(x(:)).'], 'float32');
fclose(fid);
m = struct('file', f, 'reference', refBase, 'sampleRateHz', fs, 'nSamples', numel(x), ...
    'time', char(info.time, 'yyyy-MM-dd HH:mm:ss.SSS'), 'overruns', info.overruns, ...
    'shortFrames', info.shortFrames);
if isprop(link, 'Cfg'), m.radio = link.Cfg; end
fid = fopen(fullfile(dirName, [name '.json']), 'w');
fprintf(fid, '%s\n', jsonencode(m, 'PrettyPrint', true));
fclose(fid);
fprintf('Saved %s (+ .json)\n', f);
end

function p = bandPowerdBFS(x, fs, bw)
n = numel(x);
X = fftshift(fft(double(x(:))));
f = ((0:n-1).' - floor(n/2)) * fs / n;
p = 10*log10(sum(abs(X(abs(f) <= bw/2)).^2) / n^2 + eps);
end
