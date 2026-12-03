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
refBase = selectReference(cfg, ulDir);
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
function base = selectReference(cfg, ulDir)
% 1. cfg.refName set: that file, used as is. Missing -> error.
% 2. cfg.refName empty: a reference in 'UL generated/' (or cfg.refDir) built with exactly the
%    settings of cfg.gen (+ genLteUplink defaults for the rest) by the current
%    genLteUplink.m is reused; otherwise one is generated. Its name follows from
%    the settings, so the same settings always map to the same file, which is
%    overwritten when it is outdated.
genDir = fullfile(ulDir, 'UL generated');
if isfield(cfg, 'refDir') && ~isempty(cfg.refDir), genDir = char(cfg.refDir); end   % optional other folder

if ~isempty(cfg.refName)
    name = char(cfg.refName);
    [d, b, e] = fileparts(name);
    if any(strcmpi(e, {'.fc32', '.json', '.mat'})), name = fullfile(d, b); end
    if isempty(d)
        base = fullfile(genDir, name);              % plain name: the generator's folder
    else
        base = name;                                % a path: used as is
    end
    missing = {};
    for x = {'.mat', '.json'}
        if ~isfile([base x{1}]), missing{end+1} = x{1}; end %#ok<AGROW>
    end
    if ~isempty(missing)
        error('runUplink:refNotFound', ['Reference %s not found (missing %s). Check cfg.refName, ' ...
            'or set cfg.refName = '''' to use cfg.gen.'], base, strjoin(missing, ', '));
    end
    fprintf('Reference (cfg.refName): %s\n', base);
    return;
end

want = fullGenConfig(cfg.gen);
base = fullfile(genDir, referenceName(want));

genTime = dir(which('genLteUplink')).datenum;
hit = findReference(genDir, want, genTime);
if ~isempty(hit)
    base = hit;
    fprintf('Reference (cfg.gen, existing): %s\n', base);
    return;
end

if isfile([base '.mat'])
    fprintf('Reference (cfg.gen): %s is outdated or was built differently: overwriting\n', base);
else
    fprintf('Reference (cfg.gen): generating %s\n', base);
end
genLteUplink(want, 'outFile', [base '.fc32'], 'plot', false);
end

function g = fullGenConfig(gen)
% genLteUplink defaults overridden by cfg.gen (parameter names are case-insensitive)
g = genLteUplink('defaults');
names = fieldnames(g);
f = fieldnames(gen);
for i = 1:numel(f)
    k = find(strcmpi(names, f{i}), 1);
    if isempty(k)
        error('runUplink:cfg', 'cfg.gen.%s is not a genLteUplink parameter. Valid: %s', ...
            f{i}, strjoin(names.', ', '));
    end
    g.(names{k}) = gen.(f{i});
end
g.outFile = '';
end

function name = referenceName(g)
% genLteUplink's auto name, plus a tag of the other settings that differ from
% the defaults, so different signals never share a file name.
name = sprintf('lte_ul_%dRB_prb%d-%d_mcs%d_%dfr', g.NULRB, g.prbStart, ...
    g.prbStart + g.nPRB - 1, g.mcs, g.nFrames);
d = genLteUplink('defaults');
extra = struct();
for f = setdiff(signalFields(d), {'NULRB', 'prbStart', 'nPRB', 'mcs', 'nFrames'}, 'stable')
    if ~sameValue(g.(f{1}), d.(f{1}))
        extra.(f{1}) = g.(f{1});
    end
end
if ~isempty(fieldnames(extra))
    name = sprintf('%s_%s', name, shortHash(jsonencode(extra)));
end
end

function hit = findReference(genDir, want, genTime)
% newest .mat in genDir made by the current generator with the same signal settings
hit = '';
if ~isfolder(genDir), return; end
files = dir(fullfile(genDir, '*.mat'));
files = files([files.datenum] >= genTime);          % older files: the generator changed since
[~, order] = sort([files.datenum], 'descend');
for f = files(order).'
    p = fullfile(f.folder, f.name);
    base = p(1:end-4);
    if ~isfile([base '.json']), continue; end
    vars = who('-file', p);
    if ~ismember('cfg', vars) || ~ismember('waveform', vars), continue; end
    S = load(p, 'cfg');
    if sameSignal(S.cfg, want)
        hit = base;
        return;
    end
end
end

function tf = sameSignal(a, b)
for f = signalFields(b)
    if ~isfield(a, f{1}) || ~sameValue(a.(f{1}), b.(f{1}))
        tf = false;
        return;
    end
end
tf = true;
end

function f = signalFields(g)
% genLteUplink parameters that change the waveform (not output or check options)
f = setdiff(fieldnames(g).', {'outFile', 'saveJson', 'saveMat', 'verify', 'plot', 'centerFreqHz'}, 'stable');
end

function tf = sameValue(a, b)
if (ischar(a) || isstring(a)) && (ischar(b) || isstring(b))
    tf = strcmpi(a, b);
elseif isempty(a) && isempty(b)
    tf = true;
else
    tf = (isnumeric(a) || islogical(a)) && (isnumeric(b) || islogical(b)) && isequal(double(a), double(b));
end
end

function h = shortHash(s)
% FNV-1a, 32 bit, as 8 hex digits: a stable tag for a settings string
h = uint64(2166136261);
for c = double(char(s))
    h = mod(bitxor(h, uint64(c)) * uint64(16777619), uint64(2^32));
end
h = lower(dec2hex(h, 8));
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
