module ytdc.visualizer;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : msecs;
import std.algorithm : clamp;
import std.math : PI, pow, sin, sqrt;

private extern (C) {
    void* ytdc_audio_tap_open();
    int ytdc_audio_tap_read(void* handle, float* samples, size_t count);
    void ytdc_audio_tap_close(void* handle);
}

/// Real-time PipeWire/PulseAudio monitor capture + smoothed Xbox-style waveform buffer.
final class AudioVisualizer {
    enum size_t CAPTURE_SAMPLES = 512;
    enum size_t WAVE_POINTS = 96;

    private Mutex _mutex;
    private Thread _thread;
    private bool _running = false;
    private float[WAVE_POINTS] _points = 0.0f;
    private double _rms = 0.0;
    private double _phase = 0.0;

    this() {
        _mutex = new Mutex();
    }

    void start() {
        synchronized (_mutex) {
            if (_running)
                return;
            _running = true;
        }
        _thread = new Thread(&captureLoop);
        _thread.isDaemon = true;
        _thread.start();
    }

    void stop() {
        synchronized (_mutex) {
            _running = false;
        }
        if (_thread !is null) {
            try {
                _thread.join(false);
            } catch (Exception) {
            }
            _thread = null;
        }
    }

    /// Processes a raw mono PCM buffer into smoothed, zero-crossing-aligned, edge-tapered waveform points.
    void processFrame(const(float)[] raw) {
        if (raw.length < WAVE_POINTS)
            return;

        // Remove DC offset and compute RMS energy.
        double sum = 0.0;
        double sumSq = 0.0;
        foreach (s; raw) {
            sum += s;
            sumSq += cast(double) s * cast(double) s;
        }
        float mean = cast(float)(sum / raw.length);
        double rms = sqrt(sumSq / raw.length);

        // Stabilize horizontal jitter by starting near an upward zero crossing in the first third.
        size_t startIdx = 0;
        size_t searchLimit = raw.length / 3;
        for (size_t i = 1; i < searchLimit; ++i) {
            float prev = raw[i - 1] - mean;
            float cur = raw[i] - mean;
            if (prev <= 0.0f && cur > 0.0f) {
                startIdx = i;
                break;
            }
        }

        size_t span = raw.length - startIdx;
        if (span < WAVE_POINTS)
            startIdx = 0;

        float[WAVE_POINTS] nextPts;
        size_t stepLen = (raw.length - startIdx) / WAVE_POINTS;
        if (stepLen == 0)
            stepLen = 1;

        foreach (i; 0 .. WAVE_POINTS) {
            size_t base = startIdx + i * stepLen;
            float avg = 0.0f;
            size_t count = 0;
            foreach (k; 0 .. stepLen) {
                if (base + k < raw.length) {
                    avg += (raw[base + k] - mean);
                    count++;
                }
            }
            float sample = count > 0 ? (avg / count) : 0.0f;

            // Smooth Hann-like edge taper so both ends melt gracefully into the horizon.
            double t = cast(double) i / cast(double)(WAVE_POINTS - 1);
            double s = sin(PI * t);
            double envelope = s > 0.0 ? pow(s, 1.15) : 0.0;
            // Soft saturation curve so loud hits feel organic without clipping flat.
            float scaled = cast(float)(sample * 2.6 * envelope);
            if (scaled > 1.0f)
                scaled = 1.0f - (0.3f / (scaled + 0.3f));
            else if (scaled < -1.0f)
                scaled = -1.0f + (0.3f / (-scaled + 0.3f));
            nextPts[i] = clamp(scaled, -1.0f, 1.0f);
        }

        synchronized (_mutex) {
            foreach (i; 0 .. WAVE_POINTS)
                _points[i] = _points[i] * 0.52f + nextPts[i] * 0.48f;
            _rms = _rms * 0.72 + clamp(rms * 3.5, 0.0, 1.0) * 0.28;
            _phase += 0.075 + _rms * 0.08;
        }
    }

    /// Gently decays waveform points toward silence when paused or stopped.
    void decayFrame() {
        synchronized (_mutex) {
            foreach (i; 0 .. WAVE_POINTS)
                _points[i] *= 0.84f;
            _rms *= 0.85;
            _phase += 0.035;
        }
    }

    /// Copies current waveform points, RMS energy, and plasma phase for Cairo drawing.
    void snapshot(ref float[WAVE_POINTS] outPoints, out double outRms, out double outPhase) {
        synchronized (_mutex) {
            outPoints = _points;
            outRms = _rms;
            outPhase = _phase;
        }
    }

    private bool isRunning() {
        synchronized (_mutex) {
            return _running;
        }
    }

    private void captureLoop() {
        float[CAPTURE_SAMPLES] buf;

        while (isRunning()) {
            auto handle = ytdc_audio_tap_open();
            if (handle is null) {
                Thread.sleep(msecs(250));
                continue;
            }

            while (isRunning()) {
                if (ytdc_audio_tap_read(handle, buf.ptr, CAPTURE_SAMPLES) < 0)
                    break;
                processFrame(buf[]);
            }

            ytdc_audio_tap_close(handle);
            if (isRunning())
                Thread.sleep(msecs(200));
        }
    }
}
