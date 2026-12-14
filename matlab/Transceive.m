function varargout = Transceive(varargin)
%TRANSCEIVE Transmit an IQ file with a USRP, receive into an IQ file, or both at once.
%   Like GNU Radio's File Source -> USRP Sink and USRP Source -> File Sink.
%
%   Transmit (loops the file until Ctrl+C, like a File Source with Repeat = Yes)
%     Transceive('tx', 'merged.iq', 'fs', 23.04e6, 'fc', 500e6, 'txGain', 10)
%
%   Receive 1 s into a file
%     Transceive('rx', 'capture.iq', 'fs', 23.04e6, 'fc', 500e6, 'rxGain', 20, 'duration', 1)
%
%   Both at once on one radio: TX loops in the background while RX records
%     Transceive('tx', 'merged.iq', 'rx', 'capture.iq', 'fs', 23.04e6, 'fc', 500e6, ...
%                'rxChannel', 2, 'duration', 2)
%
%   info = Transceive(...)   returns sample counts, overruns and underruns.
%
%   Options (name/value, names not case-sensitive)
%     Radio
%       'platform'     'X310'            'X300', 'X310', 'N310', 'N320/N321', 'B200', 'B210', ...
%       'address'      '192.168.10.2'    IP address (serial number for B200/B210)
%       'masterClock'  184.32e6          fs must divide it: 184.32e6 gives every LTE rate
%       'clockSource'  'Internal'        'External' = 10 MHz on REF IN
%       'fs'           (required)        sample rate in Hz, for TX and RX
%       'fc'           (required)        centre frequency in Hz, for TX and RX
%     Transmit
%       'tx'           ''                IQ file to transmit
%       'txGain'       0                 dB
%       'txChannel'    1                 1 = RF0 (slot A), 2 = RF1 (slot B); always the TX/RX port
%       'scale'        1                 multiply the samples before sending
%       'offset'       0                 first sample of the file to send
%       'nSamples'     []                samples to send; [] = to the end of the file
%       'loop'         true              true: repeat without gaps (transmitRepeat).
%                                        false: send the file once, streamed in frames.
%     Receive
%       'rx'           ''                IQ file to write (overwritten)
%       'rxGain'       0                 dB
%       'rxChannel'    1                 1 = RF0, 2 = RF1
%       'rxAntenna'    'RX2'             'RX2' or 'TX/RX'
%       'burst'        false             true: gapless capture held in memory, then written.
%                                        false: stream to the file (long recordings, may overrun)
%     Both
%       'duration'     Inf               seconds. Required for RX. TX with Inf runs until Ctrl+C.
%       'samplesPerFrame'  []            samples per radio call; [] = 10 ms
%
%   File format: I0 Q0 I1 Q1 ... float32 little-endian (GNU Radio complex, .iq, .fc32).
%   Transmitted samples must stay within full scale 1.0, otherwise the radio clips them.
%
%   Stop with Ctrl+C: transmission stops, the radio is released and the RX file keeps
%   what was recorded so far.
%
%   Needs the Communications Toolbox Support Package for USRP Radio. Only one program
%   can hold the radio, so close GNU Radio first.

o = parseOptions(varargin{:});
doTx = ~isempty(o.tx);
doRx = ~isempty(o.rx);

fac = round(o.masterclock / o.fs);
info = struct('fs', o.fs, 'fc', o.fc, 'txSamples', 0, 'underruns', 0, ...
    'rxSamples', 0, 'overruns', 0, 'rxFile', o.rx);

% ---------------- Radio ----------------
if any(strcmpi(o.platform, {'B200', 'B210'}))
    dev = {'Platform', o.platform, 'SerialNum', char(o.address)};
else
    dev = {'Platform', o.platform, 'IPAddress', char(o.address)};
end
st = findsdru(char(o.address));
if isempty(st) || ~strcmpi(st(1).Status, 'Success')
    s = 'not found';
    if ~isempty(st), s = st(1).Status; end
    error('Transceive:radio', ['USRP %s: %s. Check the cable and subnet, and that no other ' ...
        'program (GNU Radio, uhd_*) holds the radio.'], o.address, s);
end
dev = [dev, {'CenterFrequency', o.fc, 'MasterClockRate', o.masterclock, ...
    'ClockSource', o.clocksource}];

txObj = [];
rxObj = [];
fidRx = -1;
cleaner = onCleanup(@() shutdown());

fprintf('USRP %s %s: fc %.3f MHz, fs %.3f MS/s (clock %.2f MHz / %d)\n', ...
    o.platform, o.address, o.fc/1e6, o.fs/1e6, o.masterclock/1e6, fac);

% ---------------- Transmit ----------------
if doTx
    n = o.nsamples;
    if isempty(n)
        n = numSamples(o.tx) - o.offset;
    end
    if n < 1 || o.offset + n > numSamples(o.tx)
        error('Transceive:tx', 'offset %d + nSamples %d is past the end of %s (%d samples).', ...
            o.offset, n, o.tx, numSamples(o.tx));
    end
    txObj = comm.SDRuTransmitter(dev{:}, 'InterpolationFactor', fac, ...
        'Gain', o.txgain, 'ChannelMapping', o.txchannel);
    fprintf('TX %s: %d samples (%.1f ms) from sample %d, gain %g dB, ch%d, %s\n', o.tx, n, ...
        1e3 * n / o.fs, o.offset, o.txgain, o.txchannel, ternary(o.loop, 'looping', 'once'));

    if o.loop
        if n > 50e6                        % ~400 MB in memory; transmitRepeat holds it all
            error('Transceive:tx', ['%d samples are too many to loop from memory. Loop a part ' ...
                'with ''nSamples'' (e.g. 10 LTE frames = %d), or send it once with ''loop'', false.'], ...
                n, round(0.1 * o.fs));
        end
        w = readIq(o.tx, o.offset, n) * o.scale;
        checkPeak(w);
        transmitRepeat(txObj, w);
        pause(1);
        if ~isTransmitting(txObj)
            error('Transceive:tx', 'transmitRepeat did not start.');
        end
        info.txSamples = n;
    else
        info = streamTx(info, n);            % RX is not allowed with loop = false
    end
end

% ---------------- Receive ----------------
if doRx
    nWant = round(o.duration * o.fs);
    rxArgs = {'DecimationFactor', fac, 'Gain', o.rxgain, 'ChannelMapping', o.rxchannel, ...
        'ReceiveAntennaPort', o.rxantenna, 'OutputDataType', 'single', ...
        'SamplesPerFrame', o.spf};
    if o.burst
        rxArgs = [rxArgs, {'EnableBurstMode', true, 'NumFramesInBurst', ceil(nWant / o.spf) + 1}];
    end
    rxObj = comm.SDRuReceiver(dev{:}, rxArgs{:});
    fprintf('RX %s: %.3f s (%d samples), gain %g dB, ch%d %s, %s\n', o.rx, o.duration, nWant, ...
        o.rxgain, o.rxchannel, o.rxantenna, ternary(o.burst, 'burst', 'streaming'));

    fidRx = fopen(o.rx, 'w', 'ieee-le');
    assert(fidRx > 0, 'Transceive:io', 'Cannot open %s for writing.', o.rx);
    if o.burst
        info = burstRx(info, nWant);
    else
        info = streamRx(info, nWant);
    end
end

% ---------------- Keep transmitting ----------------
if doTx && o.loop && ~doRx
    if isinf(o.duration)
        fprintf('Transmitting. Press Ctrl+C to stop.\n');
    end
    t = tic;
    while toc(t) < o.duration
        pause(0.2);
        if ~isTransmitting(txObj)
            error('Transceive:tx', 'Transmission stopped by itself.');
        end
    end
end

shutdown();
if doRx
    fprintf('RX done: %d samples written to %s, %d overruns\n', info.rxSamples, o.rx, info.overruns);
end
if nargout > 0
    varargout{1} = info;
end

    % -------- nested: send the file once, frame by frame --------
    function info = streamTx(info, n)
        fid = fopen(o.tx, 'r', 'ieee-le');
        assert(fid > 0, 'Transceive:io', 'Cannot open %s for reading.', o.tx);
        closeTx = onCleanup(@() fclose(fid));
        fseek(fid, 8 * o.offset, 'bof');
        left = n;
        while left > 0
            m = min(o.spf, left);
            r = fread(fid, [2 m], 'float32=>single');
            x = complex(r(1, :), r(2, :)).' * o.scale;
            checkPeak(x);
            if m < o.spf
                x(o.spf) = 0;              % the object needs a fixed frame size
            end
            under = txObj(x);
            info.underruns = info.underruns + double(under ~= 0);
            left = left - m;
        end
        info.txSamples = n;
        fprintf('TX done: %d samples, %d underruns\n', n, info.underruns);
    end

    % -------- nested: stream RX frames straight into the file --------
    function info = streamRx(info, nWant)
        rxObj();                           % first frame holds stale samples: drop it
        nEmpty = 0;
        while info.rxSamples < nWant
            [d, len, over] = rxObj();
            if len == 0
                nEmpty = nEmpty + 1;
                if nEmpty > 100
                    error('Transceive:rx', 'The radio returned no data 100 times in a row.');
                end
                continue;
            end
            nEmpty = 0;
            info.overruns = info.overruns + double(over ~= 0);
            m = min(double(len), nWant - info.rxSamples);
            fwrite(fidRx, [real(d(1:m)).'; imag(d(1:m)).'], 'float32');
            info.rxSamples = info.rxSamples + m;
        end
    end

    % -------- nested: one gapless burst, then write --------
    function info = burstRx(info, nWant)
        nFrames = ceil(nWant / o.spf);
        x = complex(zeros(nFrames * o.spf, 1, 'single'));
        rxObj();                           % first frame of the burst: drop it
        for k = 1:nFrames
            [d, len, over] = rxObj();
            info.overruns = info.overruns + double(over ~= 0);
            x((k-1) * o.spf + (1:len)) = d(1:len);
        end
        x = x(1:nWant);
        fwrite(fidRx, [real(x).'; imag(x).'], 'float32');
        info.rxSamples = nWant;
    end

    % -------- nested: stop TX, release the radio, close the file --------
    function shutdown()
        if ~isempty(txObj)
            try
                if isTransmitting(txObj)
                    stopTransmission(txObj);
                    fprintf('TX stopped\n');
                end
            catch
            end
            release(txObj);
            txObj = [];
        end
        if ~isempty(rxObj), release(rxObj); rxObj = []; end
        if fidRx > 0, fclose(fidRx); fidRx = -1; end
    end
end

%% =====================================================================
function o = parseOptions(varargin)
p = inputParser;
p.FunctionName = 'Transceive';
isText = @(v) ischar(v) || isstring(v);
p.addParameter('platform', 'X310', isText);
p.addParameter('address', '192.168.10.2', isText);
p.addParameter('masterClock', 184.32e6, @(v) isscalar(v) && v > 0);
p.addParameter('clockSource', 'Internal', isText);
p.addParameter('fs', [], @(v) isscalar(v) && v > 0);
p.addParameter('fc', [], @(v) isscalar(v) && v > 0);
p.addParameter('tx', '', isText);
p.addParameter('txGain', 0, @(v) isscalar(v) && v >= 0);
p.addParameter('txChannel', 1, @(v) isscalar(v) && any(v == [1 2]));
p.addParameter('scale', 1, @(v) isscalar(v));
p.addParameter('offset', 0, @(v) isscalar(v) && v >= 0 && v == round(v));
p.addParameter('nSamples', [], @(v) isempty(v) || (isscalar(v) && v >= 1 && v == round(v)));
p.addParameter('loop', true, @(v) isscalar(v) && (islogical(v) || isnumeric(v)));
p.addParameter('rx', '', isText);
p.addParameter('rxGain', 0, @(v) isscalar(v) && v >= 0);
p.addParameter('rxChannel', 1, @(v) isscalar(v) && any(v == [1 2]));
p.addParameter('rxAntenna', 'RX2', @(v) any(strcmpi(v, {'RX2', 'TX/RX'})));
p.addParameter('burst', false, @(v) isscalar(v) && (islogical(v) || isnumeric(v)));
p.addParameter('duration', Inf, @(v) isscalar(v) && v > 0);
p.addParameter('samplesPerFrame', [], @(v) isempty(v) || (isscalar(v) && v >= 1 && v == round(v)));
p.parse(varargin{:});
r = p.Results;

% lower-case field names, so the code does not depend on how the caller spelled them
o = struct();
f = fieldnames(r);
for i = 1:numel(f)
    o.(lower(f{i})) = r.(f{i});
end
o.tx = char(o.tx);  o.rx = char(o.rx);
o.address = char(o.address);  o.platform = char(o.platform);
o.loop = logical(o.loop);  o.burst = logical(o.burst);
o.spf = o.samplesperframe;
if isempty(o.spf)
    o.spf = round(10e-3 * o.fs);
end

if isempty(o.tx) && isempty(o.rx)
    error('Transceive:args', 'Give a file to transmit (''tx'', file), to receive into (''rx'', file), or both.');
end
if isempty(o.fs) || isempty(o.fc)
    error('Transceive:args', '''fs'' (sample rate) and ''fc'' (centre frequency) are required.');
end
f = o.masterclock / o.fs;
if abs(f - round(f)) > 1e-9
    error('Transceive:fs', ['fs %.4f MS/s does not divide the master clock %.2f MHz. ' ...
        'Use ''masterClock'' 184.32e6 for LTE rates or 200e6 for 1, 2, 5, 10, 20, 25 MS/s.'], ...
        o.fs/1e6, o.masterclock/1e6);
end
if ~isempty(o.rx) && isinf(o.duration)
    error('Transceive:args', 'Receiving needs ''duration'' in seconds.');
end
if ~isempty(o.rx) && ~isempty(o.tx) && ~o.loop
    error('Transceive:args', 'TX and RX together needs ''loop'', true (TX runs in the background).');
end
if ~isempty(o.tx) && ~isfile(o.tx)
    error('Transceive:io', 'File not found: %s', o.tx);
end
if ~isempty(o.rx) && ~isempty(o.tx) && strcmp(o.rx, o.tx)
    error('Transceive:args', 'The RX file would overwrite the TX file.');
end
end

function n = numSamples(fname)
d = dir(fname);
n = floor(d.bytes / 8);                    % 8 bytes per complex float32 sample
end

function x = readIq(fname, offset, n)
fid = fopen(fname, 'r', 'ieee-le');
assert(fid > 0, 'Transceive:io', 'Cannot open %s for reading.', fname);
closer = onCleanup(@() fclose(fid));
fseek(fid, 8 * offset, 'bof');
r = fread(fid, [2 n], 'float32=>single');
x = complex(r(1, :), r(2, :)).';
end

function checkPeak(x)
pk = max(abs(x));
if pk > 1
    error('Transceive:clip', ['Peak %.3f is above full scale 1.0 and would be clipped. ' ...
        'Lower ''scale'' (e.g. %.3g).'], pk, 0.9 / pk);
end
end

function s = ternary(c, a, b)
if c, s = a; else, s = b; end
end
