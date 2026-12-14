function merged = merge_data(file1, file2, outFile, varargin)
%MERGE_DATA Add two complex-float32 IQ files into one IQ file.
%
%   merge_data(file1, file2, outFile)
%   merge_data(file1, file2, outFile, 'fs1', 23.04e6, 'fs2', 15.36e6, 'ratiodB', -20)
%   merged = merge_data(...)              % also return the merged samples
%
%   The output has the sample rate of file1. If fs2 differs from fs1, file2 is
%   resampled to fs1 first. The output is as long as the shorter input.
%
%   Options (name/value)
%     'fs1', 'fs2'  sample rates of file1 and file2 in Hz. Default: equal (no resampling).
%     'ratiodB'     power of file2 relative to file1 in dB, e.g. -20 for SIR = -20 dB
%                   when file1 is the interference. file1 is left as it is and only
%                   file2 is scaled. Default []: add both as they are.
%     'nSamples'    number of output samples. Default []: as many as both files give.
%
%   File format (in and out): I0 Q0 I1 Q1 ... float32 little-endian, as GNU Radio
%   complex64 / .fc32 / .iq files.

p = inputParser;
p.addParameter('fs1', [], @(v) isempty(v) || (isscalar(v) && v > 0));
p.addParameter('fs2', [], @(v) isempty(v) || (isscalar(v) && v > 0));
p.addParameter('ratiodB', [], @(v) isempty(v) || (isscalar(v) && isreal(v)));
p.addParameter('nSamples', [], @(v) isempty(v) || (isscalar(v) && v >= 1 && v == round(v)));
p.parse(varargin{:});
o = p.Results;
if isempty(o.fs1) ~= isempty(o.fs2)
    error('merge_data:fs', 'Give both fs1 and fs2, or neither.');
end

% Rate ratio fs1/fs2 = up/down; 1/1 when the rates are equal or not given.
up = 1; down = 1;
if ~isempty(o.fs1) && o.fs1 ~= o.fs2
    [up, down] = rat(o.fs1 / o.fs2, 1e-9);
end

% Output length: the shorter input (after resampling), capped by nSamples.
n1 = numSamples(file1);
n2 = numSamples(file2);
n = min(n1, floor(n2 * up / down));
if ~isempty(o.nSamples)
    if o.nSamples > n
        error('merge_data:len', 'nSamples = %d, but the inputs give only %d samples.', o.nSamples, n);
    end
    n = o.nSamples;
end

x1 = readIq(file1, n);
x2 = readIq(file2, min(n2, ceil(n * down / up) + 1));
if up ~= down
    x2 = resample(double(x2), up, down);
end
x2 = single(x2(1:n));

if ~isempty(o.ratiodB)
    x2 = x2 * sqrt(mean(abs(x1).^2) / mean(abs(x2).^2) * 10^(o.ratiodB / 10));
end

merged = x1 + x2;
writeIq(outFile, merged);

peak = max(abs(merged));
fprintf('Merged %s + %s -> %s\n', file1, file2, outFile);
fprintf('  %d samples', n);
if ~isempty(o.fs1)
    fprintf(' (%.1f ms at %.3f MS/s)', 1e3 * n / o.fs1, o.fs1 / 1e6);
end
if up ~= down
    fprintf(', file2 resampled by %d/%d', up, down);
end
fprintf('\n  file2/file1 power %.1f dB, peak %.3f\n', ...
    10 * log10(mean(abs(x2).^2) / mean(abs(x1).^2)), peak);
if peak > 1
    warning('merge_data:clip', 'Peak %.3f is above full scale 1.0; the radio will clip it.', peak);
end

if nargout == 0
    clear merged
end
end

%% ---------------------------------------------------------------------
function n = numSamples(fname)
d = dir(fname);
if isempty(d)
    error('merge_data:io', 'File not found: %s', fname);
end
n = floor(d.bytes / 8);                    % 8 bytes per complex sample
end

function x = readIq(fname, n)
fid = fopen(fname, 'r', 'ieee-le');
assert(fid > 0, 'merge_data:io', 'Cannot open %s for reading.', fname);
closer = onCleanup(@() fclose(fid));
r = fread(fid, [2 n], 'float32=>single');
x = complex(r(1, :), r(2, :)).';
end

function writeIq(fname, x)
fid = fopen(fname, 'w', 'ieee-le');
assert(fid > 0, 'merge_data:io', 'Cannot open %s for writing.', fname);
closer = onCleanup(@() fclose(fid));
cnt = fwrite(fid, [real(x(:)).'; imag(x(:)).'], 'float32');
assert(cnt == 2 * numel(x), 'merge_data:io', 'Short write to %s.', fname);
end
