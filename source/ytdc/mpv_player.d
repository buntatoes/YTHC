module ytdc.mpv_player;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : clamp;
import std.conv : to;
import std.file : exists, remove, tempDir;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.process : Config, environment, Pid, ProcessException, spawnProcess, tryWait, wait, kill;
import std.socket : AddressFamily, Socket, SocketShutdown, SocketType, UnixAddress;
import std.stdio : File;
import std.string : indexOf;
import ytdc.models : PlaybackState;
import ytdc.platform : mpvCommand, mpvEnvironment;

/// Controls an idle background mpv process over its UNIX socket JSON IPC protocol.
final class MpvPlayer {
    private string _socketPath;
    private bool _spawnProcess;
    private Pid _pid;
    private bool _hasPid = false;
    private Socket _socket;
    private Thread _readerThread;
    private Mutex _writeMutex;
    private Mutex _stateMutex;
    private long _requestId = 0;
    private bool _running = false;

    private PlaybackState _state = PlaybackState.stopped;
    private double _volume = 80.0;
    private double _position = 0.0;
    private double _duration = 0.0;
    private bool _suppressNextEof = false;

    void delegate(PlaybackState) onStateChange;
    void delegate(double, double) onTimeUpdate;
    void delegate() onTrackEnd;
    void delegate(string) onError;

    this(string socketPath = "", bool spawnProcess = true) {
        _socketPath = socketPath.length > 0 ? socketPath : defaultSocketPath();
        _spawnProcess = spawnProcess;
        _writeMutex = new Mutex();
        _stateMutex = new Mutex();
    }

    @property string socketPath() const {
        return _socketPath;
    }

    @property PlaybackState state() {
        synchronized (_stateMutex) {
            return _state;
        }
    }

    @property double volume() {
        synchronized (_stateMutex) {
            return _volume;
        }
    }

    @property double position() {
        synchronized (_stateMutex) {
            return _position;
        }
    }

    @property double duration() {
        synchronized (_stateMutex) {
            return _duration;
        }
    }

    void start() {
        synchronized (_stateMutex) {
            if (_running)
                return;
        }

        if (_spawnProcess && exists(_socketPath))
            remove(_socketPath);

        if (_spawnProcess)
            spawnMpv();

        connectSocket();

        synchronized (_stateMutex) {
            _running = true;
        }

        startReaderThread();
        observeProperties();
        setVolume(volume());
    }

    void loadUrl(string url) {
        ensureStarted();
        synchronized (_stateMutex) {
            _suppressNextEof = (_state != PlaybackState.stopped);
            _position = 0.0;
            _duration = 0.0;
        }
        sendCommand(JSONValue([JSONValue("loadfile"), JSONValue(url), JSONValue("replace")]));
        sendCommand(JSONValue([JSONValue("set_property"), JSONValue("pause"), JSONValue(false)]));
        updateState(PlaybackState.playing);
    }

    void pause() {
        if (!isRunning())
            return;
        sendCommand(JSONValue([JSONValue("set_property"), JSONValue("pause"), JSONValue(true)]));
        updateState(PlaybackState.paused);
    }

    void resume() {
        if (!isRunning())
            return;
        sendCommand(JSONValue([JSONValue("set_property"), JSONValue("pause"), JSONValue(false)]));
        updateState(PlaybackState.playing);
    }

    void togglePause() {
        if (!isRunning())
            return;
        auto cur = state();
        if (cur == PlaybackState.paused)
            resume();
        else if (cur == PlaybackState.playing)
            pause();
    }

    void stop() {
        if (!isRunning())
            return;
        synchronized (_stateMutex) {
            _suppressNextEof = (_state != PlaybackState.stopped);
            _position = 0.0;
            _duration = 0.0;
        }
        sendCommand(JSONValue([JSONValue("stop")]));
        updateState(PlaybackState.stopped);
    }

    void seek(double secondsPos) {
        if (!isRunning())
            return;
        sendCommand(JSONValue([JSONValue("seek"), JSONValue(secondsPos), JSONValue("absolute")]));
    }

    void setVolume(double percent) {
        auto clamped = clamp(percent, 0.0, 150.0);
        synchronized (_stateMutex) {
            _volume = clamped;
        }
        if (isRunning())
            sendCommand(JSONValue([JSONValue("set_property"), JSONValue("volume"), JSONValue(clamped)]));
    }

    void shutdown() {
        synchronized (_stateMutex) {
            _running = false;
        }

        try {
            if (_socket !is null)
                sendCommand(JSONValue([JSONValue("quit")]));
        } catch (Exception) {
        }

        if (_socket !is null) {
            try {
                _socket.shutdown(SocketShutdown.BOTH);
            } catch (Exception) {
            }
            try {
                _socket.close();
            } catch (Exception) {
            }
            _socket = null;
        }

        if (_readerThread !is null) {
            try {
                _readerThread.join(false);
            } catch (Exception) {
            }
            _readerThread = null;
        }

        if (_hasPid && _pid !is null) {
            try {
                auto status = tryWait(_pid);
                if (!status.terminated) {
                    kill(_pid);
                    wait(_pid);
                }
            } catch (Exception) {
            }
            _hasPid = false;
            _pid = null;
        }

        if (_spawnProcess && exists(_socketPath)) {
            try {
                remove(_socketPath);
            } catch (Exception) {
            }
        }
    }

    /// Processes a single JSON IPC line from mpv. Exposed for deterministic unit testing.
    void handleIpcMessage(string line) {
        JSONValue msg;
        try {
            msg = parseJSON(line);
        } catch (JSONException) {
            return;
        }

        if (msg.type != JSONType.object)
            return;

        auto evPtr = "event" in msg;
        if (evPtr is null || evPtr.type != JSONType.string)
            return;

        switch (evPtr.str) {
            case "property-change": {
                auto namePtr = "name" in msg;
                auto dataPtr = "data" in msg;
                if (namePtr !is null && namePtr.type == JSONType.string && dataPtr !is null)
                    handlePropertyChange(namePtr.str, *dataPtr);
                break;
            }
            case "end-file": {
                auto reasonPtr = "reason" in msg;
                auto reason = (reasonPtr !is null && reasonPtr.type == JSONType.string) ? reasonPtr.str : "";
                handleEndFile(reason);
                break;
            }
            default:
                break;
        }
    }

    private bool isRunning() {
        synchronized (_stateMutex) {
            return _running;
        }
    }

    private void ensureStarted() {
        if (!isRunning())
            start();
    }

    private static string defaultSocketPath() {
        import core.sys.posix.unistd : getpid;
        import std.random : uniform;

        auto runtimeDir = environment.get("XDG_RUNTIME_DIR", "");
        auto base = (runtimeDir.length > 0 && exists(runtimeDir)) ? runtimeDir : tempDir();
        return buildPath(base, format("ytdc-mpv-%d-%08x.sock", getpid(), uniform(0, uint.max)));
    }

    private void spawnMpv() {
        auto devNullIn = File("/dev/null", "r");
        auto devNullOut = File("/dev/null", "w");
        auto devNullErr = File("/dev/null", "w");
        _pid = spawnProcess(
            mpvCommand(_socketPath),
            devNullIn,
            devNullOut,
            devNullErr,
            mpvEnvironment(),
            Config.none
        );
        _hasPid = true;
    }

    private void connectSocket() {
        auto deadline = MonoTime.currTime + seconds(5);
        while (true) {
            try {
                auto sock = new Socket(AddressFamily.UNIX, SocketType.STREAM);
                sock.connect(new UnixAddress(_socketPath));
                _socket = sock;
                return;
            } catch (Exception) {
                if (MonoTime.currTime > deadline)
                    throw new Exception("Timed out waiting for mpv IPC socket at " ~ _socketPath);
                Thread.sleep(msecs(40));
            }
        }
    }

    private void observeProperties() {
        sendCommand(JSONValue([JSONValue("observe_property"), JSONValue(1), JSONValue("time-pos")]));
        sendCommand(JSONValue([JSONValue("observe_property"), JSONValue(2), JSONValue("duration")]));
        sendCommand(JSONValue([JSONValue("observe_property"), JSONValue(3), JSONValue("pause")]));
    }

    private void sendCommand(JSONValue commandArray) {
        if (_socket is null)
            return;

        string payload;
        synchronized (_writeMutex) {
            _requestId++;
            auto obj = JSONValue([
                "command": commandArray,
                "request_id": JSONValue(_requestId),
            ]);
            payload = obj.toString() ~ "\n";
        }

        try {
            synchronized (_writeMutex) {
                if (_socket !is null)
                    _socket.send(cast(const(void)[]) payload);
            }
        } catch (Exception e) {
            if (onError !is null)
                onError("mpv IPC write failed: " ~ e.msg);
        }
    }

    private void startReaderThread() {
        _readerThread = new Thread(&readerLoop);
        _readerThread.isDaemon = true;
        _readerThread.start();
    }

    private void readerLoop() {
        string buffer;
        ubyte[4096] chunk;

        while (isRunning() && _socket !is null) {
            ptrdiff_t n = 0;
            try {
                n = _socket.receive(chunk);
            } catch (Exception) {
                break;
            }
            if (n <= 0)
                break;

            buffer ~= cast(string) chunk[0 .. n];
            while (true) {
                auto nl = buffer.indexOf('\n');
                if (nl < 0)
                    break;
                auto line = buffer[0 .. nl];
                buffer = buffer[nl + 1 .. $];
                if (line.length > 0)
                    handleIpcMessage(line);
            }
        }
    }

    private void handlePropertyChange(string name, const JSONValue value) {
        switch (name) {
            case "time-pos": {
                double pos;
                if (!asDouble(value, pos))
                    return;
                double dur;
                synchronized (_stateMutex) {
                    _position = pos;
                    dur = _duration;
                }
                if (onTimeUpdate !is null)
                    onTimeUpdate(pos, dur);
                break;
            }
            case "duration": {
                double dur;
                if (!asDouble(value, dur))
                    return;
                double pos;
                synchronized (_stateMutex) {
                    _duration = dur;
                    pos = _position;
                }
                if (onTimeUpdate !is null)
                    onTimeUpdate(pos, dur);
                break;
            }
            case "pause": {
                if (value.type != JSONType.true_ && value.type != JSONType.false_)
                    return;
                bool isPaused = (value.type == JSONType.true_);
                bool changed = false;
                PlaybackState nextState = PlaybackState.stopped;
                synchronized (_stateMutex) {
                    if (_state != PlaybackState.stopped) {
                        nextState = isPaused ? PlaybackState.paused : PlaybackState.playing;
                        if (_state != nextState) {
                            _state = nextState;
                            changed = true;
                        }
                    }
                }
                if (changed && onStateChange !is null)
                    onStateChange(nextState);
                break;
            }
            default:
                break;
        }
    }

    private void handleEndFile(string reason) {
        bool suppressed = false;
        synchronized (_stateMutex) {
            suppressed = _suppressNextEof;
            _suppressNextEof = false;
        }
        if (suppressed)
            return;

        if (reason == "eof") {
            updateState(PlaybackState.stopped);
            if (onTrackEnd !is null)
                onTrackEnd();
        } else if (reason == "error") {
            updateState(PlaybackState.stopped);
            if (onError !is null)
                onError("mpv failed to play the resolved stream");
        }
    }

    private void updateState(PlaybackState nextState) {
        bool changed = false;
        synchronized (_stateMutex) {
            if (_state != nextState) {
                _state = nextState;
                changed = true;
            }
        }
        if (changed && onStateChange !is null)
            onStateChange(nextState);
    }

    private static bool asDouble(const JSONValue val, out double outVal) {
        if (val.type == JSONType.float_) {
            outVal = val.floating;
            return true;
        }
        if (val.type == JSONType.integer) {
            outVal = cast(double) val.integer;
            return true;
        }
        if (val.type == JSONType.uinteger) {
            outVal = cast(double) val.uinteger;
            return true;
        }
        return false;
    }
}
