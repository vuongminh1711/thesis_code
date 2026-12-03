classdef SimLink < handle
%SIMLINK Stand-in for X310Link with no hardware: "transmits" the looped
%   waveform and returns snapshots with delay, CFO, noise, residual
%   interference and a DC offset. Same methods as X310Link, so main.m and
%   liveUplinkLoop can be tested end to end on a PC without a radio.
%
%   The loop position advances with wall-clock time, like a real playback,
%   so consecutive snapshots start at unrelated points of the reference.

    properties (SetAccess = private)
        Cfg
        SampleRate
        Transmitting = false
        Wave = []
        Rms = 1
        T0
        Phase0
    end
    properties
        CancellerOn = true     % depth mode toggles this
    end

    methods
        function obj = SimLink(cfg)
            if nargin < 1, cfg = struct(); end
            c = SimLink.defaultConfig();
            f = fieldnames(cfg);
            for i = 1:numel(f), c.(f{i}) = cfg.(f{i}); end
            obj.Cfg = c;
            obj.SampleRate = c.sampleRate;
        end

        function open(obj)
            fprintf('Simulated radio: CFO %g Hz, SNR %g dB, residual interference %g dB (canceller off: %g dB), DC %g dBc\n', ...
                obj.Cfg.cfoHz, obj.Cfg.snrdB, obj.Cfg.interferencedB, obj.Cfg.interferenceOffdB, obj.Cfg.dcdBc);
        end

        function startTx(obj, waveform)
            obj.Wave = single(waveform(:));
            on = obj.Wave(obj.Wave ~= 0);
            obj.Rms = sqrt(mean(abs(double(on)).^2));
            obj.T0 = tic;
            obj.Phase0 = randi(numel(obj.Wave)) - 1;
            obj.Transmitting = true;
        end

        function stopTx(obj)
            obj.Transmitting = false;
        end

        function [x, ok, info] = capture(obj, nSamples)
            c = obj.Cfg;
            fs = obj.SampleRate;
            n = (0:nSamples-1).';
            if obj.Transmitting
                L = numel(obj.Wave);
                p0 = mod(obj.Phase0 + round(toc(obj.T0) * fs), L);
                s = obj.Wave(mod(p0 + n, L) + 1);
            else
                s = complex(zeros(nSamples, 1, 'single'));
            end
            r = obj.Rms;
            s = s .* single(exp(1j * (2*pi*c.cfoHz*n/fs + 2*pi*rand)));
            noise = (randn(nSamples, 1) + 1j*randn(nSamples, 1)) / sqrt(2);
            if obj.CancellerOn, idB = c.interferencedB; else, idB = c.interferenceOffdB; end
            % residual interference: white within the LTE band (stand-in for the leftover DL)
            interf = lowpassNoise(nSamples, 4.5e6 / (fs/2)) * 10^(idB/20);
            x = s + single(r * (noise * 10^(-c.snrdB/20) + interf + 10^(c.dcdBc/20)));
            x = x * single(c.rxScale);
            ok = rand >= c.dropProb;                 % emulate an overrun now and then
            info = struct('time', datetime('now'), 'nSamples', nSamples, 'overruns', double(~ok), 'shortFrames', 0);
        end

        function close(obj)
            obj.stopTx();
        end
    end

    methods (Static)
        function c = defaultConfig()
            c.sampleRate        = 15.36e6;
            c.cfoHz             = 350;
            c.snrdB             = 30;     % thermal noise, relative to the SOI
            c.interferencedB    = -20;    % residual interference with the canceller on, relative to the SOI
            c.interferenceOffdB = 30;     % interference with the canceller off
            c.dcdBc             = -30;
            c.rxScale           = 0.3;
            c.dropProb          = 0;      % probability that a snapshot reports dropped samples
        end
    end
end

function v = lowpassNoise(n, wn)
% complex Gaussian noise, unit power, confined to |f| < wn*fs/2
N = 2^nextpow2(n);
X = (randn(N, 1) + 1j*randn(N, 1)) / sqrt(2);
k = [0:N/2-1, -N/2:-1].' / (N/2);
X(abs(k) >= wn) = 0;
v = ifft(X) * N / sqrt(max(1, nnz(abs(k) < wn)));
v = v(1:n);
end
