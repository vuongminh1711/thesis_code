classdef X310Link < handle
%X310LINK One USRP X310: RF0 transmits the UE uplink (SOI) on a loop, RF1
%   receives the signal after the canceller.
%
%   Both directions must live in one program, because only one process can
%   open the X310. Transmission uses transmitRepeat (R2026a+, Wireless
%   Testbench Support Package for NI USRP Radios), which loops the waveform
%   in the background while the same radio receives. The radio must run the
%   default Ettus FPGA image (sdruload) at the UHD version MATLAB ships.
%
%   link = X310Link(cfg)      cfg fields: see defaultConfig below
%   link.open()               find the radio, create TX and RX objects
%   link.startTx(waveform)    loop the waveform on RF0 until stopTx/close
%   [x, ok, info] = link.capture(nSamples)   contiguous snapshot from RF1
%   link.stopTx()
%   link.close()              stop TX, release both objects (also on delete)
%
%   UNTESTED ON HARDWARE: the radio calls follow the R2026a documentation
%   of comm.SDRuTransmitter/transmitRepeat and comm.SDRuReceiver.

    properties (SetAccess = private)
        Cfg
        Tx = []
        Rx = []
        SampleRate
        Transmitting = false
    end

    methods
        function obj = X310Link(cfg)
            if nargin < 1, cfg = struct(); end
            obj.Cfg = mergeStruct(X310Link.defaultConfig(), cfg);
            c = obj.Cfg;
            assert(~isempty(c.sampleRate), 'X310Link:cfg', 'cfg.sampleRate is required.');
            f = c.masterClockRate / c.sampleRate;
            assert(abs(f - round(f)) < 1e-9 && f >= 1, 'X310Link:cfg', ...
                ['Master clock %.2f MHz is not an integer multiple of %.3f MS/s. ' ...
                 'Use 184.32e6 for the LTE rates (15.36 MS/s -> factor 12).'], ...
                c.masterClockRate/1e6, c.sampleRate/1e6);
            obj.SampleRate = c.sampleRate;
            if isempty(c.samplesPerFrame)                     % 1 ms at whatever rate the reference uses
                obj.Cfg.samplesPerFrame = round(1e-3 * c.sampleRate);
            end
            if c.sampleRate > 20e6
                warning('X310Link:rate', ['%.2f MS/s in both directions (75/100 RB) needs the 10 GbE ' ...
                    'port; 1 GbE carries about 25 MS/s of int16 IQ in total per direction.'], c.sampleRate/1e6);
            end
        end

        function open(obj)
            c = obj.Cfg;
            st = findsdru(string(c.ipAddress), StatusOnly=false);
            if ~strcmpi(st.Status, 'Success')
                error('X310Link:notFound', ['X310 at %s not ready (status "%s"). Check the IP/subnet, ' ...
                    'that no other program (GNU Radio, uhd_*) holds the radio, and the FPGA image ' ...
                    '(sdruload(''Device'',''x310'',''IPAddress'',''%s'')).'], ...
                    c.ipAddress, st.Status, c.ipAddress);
            end
            f = round(c.masterClockRate / c.sampleRate);
            common = {'Platform', 'X310', 'IPAddress', char(c.ipAddress), ...
                'CenterFrequency', c.centerFreqHz, 'MasterClockRate', c.masterClockRate, ...
                'ClockSource', c.clockSource, 'PPSSource', c.ppsSource};
            obj.Tx = comm.SDRuTransmitter(common{:}, ...
                'ChannelMapping', c.txChannel, 'Gain', c.txGain, 'InterpolationFactor', f);
            obj.Rx = comm.SDRuReceiver(common{:}, ...
                'ChannelMapping', c.rxChannel, 'Gain', c.rxGain, 'DecimationFactor', f, ...
                'ReceiveAntennaPort', c.rxAntennaPort, 'OutputDataType', 'single', ...
                'SamplesPerFrame', c.samplesPerFrame, ...
                'EnableBurstMode', true, 'NumFramesInBurst', 1);
            fprintf('X310 %s: TX ch%d (RF0) gain %g dB, RX ch%d (RF1, %s) gain %g dB, fc %.3f MHz, %.2f MS/s, ref %s\n', ...
                c.ipAddress, c.txChannel, c.txGain, c.rxChannel, c.rxAntennaPort, c.rxGain, ...
                c.centerFreqHz/1e6, obj.SampleRate/1e6, c.clockSource);
        end

        function startTx(obj, waveform)
            assert(~isempty(obj.Tx), 'X310Link:state', 'Call open() first.');
            w = waveform(:);
            assert(max(abs(w)) <= 1, 'X310Link:tx', 'Waveform exceeds full scale 1.0.');
            transmitRepeat(obj.Tx, w);
            obj.Transmitting = true;
            pause(obj.Cfg.txSettleSec);
            if ~isTransmitting(obj.Tx)
                obj.Transmitting = false;
                error('X310Link:tx', 'transmitRepeat did not start.');
            end
            fprintf('TX looping %d samples (%.1f ms) on RF0\n', numel(w), 1e3*numel(w)/obj.SampleRate);
        end

        function stopTx(obj)
            if obj.Transmitting && ~isempty(obj.Tx)
                stopTransmission(obj.Tx);
                fprintf('TX stopped\n');
            end
            obj.Transmitting = false;
        end

        function [x, ok, info] = capture(obj, nSamples)
            % Contiguous snapshot via burst mode. The first cfg.flushFrames frames of
            % each burst are discarded (stale or settling samples). ok = false if any
            % frame overran or came back short: such a snapshot has a gap and must
            % not be analyzed (it breaks timing and gives a misleading EVM).
            assert(~isempty(obj.Rx), 'X310Link:state', 'Call open() first.');
            spf   = obj.Cfg.samplesPerFrame;
            nKeep = ceil(nSamples / spf);
            nBurst = nKeep + obj.Cfg.flushFrames;
            if obj.Rx.NumFramesInBurst ~= nBurst        % nontunable: release to change it
                release(obj.Rx);
                obj.Rx.NumFramesInBurst = nBurst;
            end
            x = complex(zeros(nKeep * spf, 1, 'single'));
            nOver = 0;
            nShort = 0;
            t0 = datetime('now');
            for k = 1:nBurst
                [d, len, over] = obj.Rx();
                if k <= obj.Cfg.flushFrames, continue; end
                nOver  = nOver + double(over ~= 0);
                nShort = nShort + double(len < spf);
                m = k - obj.Cfg.flushFrames;
                x((m-1)*spf + (1:len)) = d(1:len);
            end
            x = x(1:nSamples);
            ok = nOver == 0 && nShort == 0;
            info = struct('time', t0, 'nSamples', nSamples, 'overruns', nOver, 'shortFrames', nShort);
        end

        function close(obj)
            obj.stopTx();
            if ~isempty(obj.Rx), release(obj.Rx); obj.Rx = []; end
            if ~isempty(obj.Tx), release(obj.Tx); obj.Tx = []; end
        end

        function delete(obj)
            try
                obj.close();
            catch
            end
        end
    end

    methods (Static)
        function c = defaultConfig()
            c.ipAddress       = "192.168.10.2";
            c.centerFreqHz    = 763e6;      % IBFD: same frequency as the AWG downlink
            c.sampleRate      = [];         % from the reference JSON (15.36e6 for 50 RB)
            c.masterClockRate = 184.32e6;   % 184.32e6 / 12 = 15.36 MS/s; 200e6 does not divide to LTE rates
            c.clockSource     = 'Internal'; % 'External' = 10 MHz on REF IN (share it with the AWG)
            c.ppsSource       = 'Internal';
            c.txChannel       = 1;          % RF0 (daughterboard slot A), TX/RX port
            c.rxChannel       = 2;          % RF1 (daughterboard slot B)
            c.rxAntennaPort   = 'RX2';      % 'RX2' | 'TX/RX'
            c.txGain          = 10;         % dB; start low, raise while watching RX headroom
            c.rxGain          = 15;         % dB
            c.samplesPerFrame = [];         % [] = 1 ms at the reference rate (15360 at 15.36 MS/s)
            c.flushFrames     = 1;          % frames discarded at the start of each burst
            c.txSettleSec     = 0.5;
        end
    end
end

function s = mergeStruct(s, o)
f = fieldnames(o);
for i = 1:numel(f)
    s.(f{i}) = o.(f{i});
end
end
