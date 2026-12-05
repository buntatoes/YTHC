module ytdc.queue;

import core.sync.mutex : Mutex;
import std.algorithm : min;
import ytdc.models;

/// Thread-safe playback queue supporting sequential, repeat-all, and repeat-one navigation.
final class PlaybackQueue {
    private Mutex _mutex;
    private Track[] _tracks;
    private ptrdiff_t _currentIndex = -1;
    private RepeatMode _repeatMode = RepeatMode.none;

    this(const(Track)[] initialTracks = []) {
        _mutex = new Mutex();
        if (initialTracks.length > 0) {
            _tracks = initialTracks.dup;
            _currentIndex = 0;
        }
    }

    Track[] tracks() {
        synchronized (_mutex) {
            return _tracks.dup;
        }
    }

    bool empty() {
        synchronized (_mutex) {
            return _tracks.length == 0;
        }
    }

    size_t size() {
        synchronized (_mutex) {
            return _tracks.length;
        }
    }

    ptrdiff_t currentIndex() {
        synchronized (_mutex) {
            return _currentIndex;
        }
    }

    RepeatMode repeatMode() {
        synchronized (_mutex) {
            return _repeatMode;
        }
    }

    bool hasCurrentTrack() {
        synchronized (_mutex) {
            return _currentIndex >= 0 && _currentIndex < cast(ptrdiff_t) _tracks.length;
        }
    }

    bool currentTrack(out Track track) {
        synchronized (_mutex) {
            if (_currentIndex < 0 || _currentIndex >= cast(ptrdiff_t) _tracks.length)
                return false;
            track = _tracks[_currentIndex];
            return true;
        }
    }

    size_t append(Track track) {
        synchronized (_mutex) {
            _tracks ~= track;
            if (_currentIndex < 0)
                _currentIndex = 0;
            return _tracks.length - 1;
        }
    }

    Track replaceAndPlay(Track track) {
        synchronized (_mutex) {
            _tracks = [track];
            _currentIndex = 0;
            return track;
        }
    }

    void replaceAll(const(Track)[] newTracks, ptrdiff_t startIndex = 0) {
        synchronized (_mutex) {
            _tracks = newTracks.dup;
            if (_tracks.length == 0) {
                _currentIndex = -1;
            } else if (startIndex >= 0 && startIndex < cast(ptrdiff_t) _tracks.length) {
                _currentIndex = startIndex;
            } else {
                _currentIndex = 0;
            }
        }
    }

    bool playAt(ptrdiff_t index, out Track track) {
        synchronized (_mutex) {
            if (index < 0 || index >= cast(ptrdiff_t) _tracks.length)
                return false;
            _currentIndex = index;
            track = _tracks[_currentIndex];
            return true;
        }
    }

    bool nextTrack(bool manual, out Track track) {
        synchronized (_mutex) {
            if (_tracks.length == 0)
                return false;

            if (_currentIndex < 0) {
                _currentIndex = 0;
                track = _tracks[_currentIndex];
                return true;
            }

            if (_repeatMode == RepeatMode.one && !manual) {
                track = _tracks[_currentIndex];
                return true;
            }

            auto nextIdx = _currentIndex + 1;
            if (nextIdx < cast(ptrdiff_t) _tracks.length) {
                _currentIndex = nextIdx;
                track = _tracks[_currentIndex];
                return true;
            }

            if (_repeatMode == RepeatMode.all) {
                _currentIndex = 0;
                track = _tracks[_currentIndex];
                return true;
            }

            return false;
        }
    }

    bool previousTrack(out Track track) {
        synchronized (_mutex) {
            if (_tracks.length == 0)
                return false;

            if (_currentIndex < 0) {
                _currentIndex = 0;
                track = _tracks[_currentIndex];
                return true;
            }

            auto prevIdx = _currentIndex - 1;
            if (prevIdx >= 0) {
                _currentIndex = prevIdx;
                track = _tracks[_currentIndex];
                return true;
            }

            if (_repeatMode == RepeatMode.all) {
                _currentIndex = cast(ptrdiff_t) _tracks.length - 1;
                track = _tracks[_currentIndex];
                return true;
            }

            track = _tracks[0];
            return true;
        }
    }

    bool removeAt(ptrdiff_t index, out Track removed) {
        synchronized (_mutex) {
            if (index < 0 || index >= cast(ptrdiff_t) _tracks.length)
                return false;

            removed = _tracks[index];
            _tracks = _tracks[0 .. index] ~ _tracks[index + 1 .. $];
            if (_tracks.length == 0) {
                _currentIndex = -1;
            } else if (_currentIndex >= 0 && index < _currentIndex) {
                _currentIndex -= 1;
            } else if (_currentIndex >= 0 && index == _currentIndex) {
                _currentIndex = min(_currentIndex, cast(ptrdiff_t) _tracks.length - 1);
            }
            return true;
        }
    }

    void clear() {
        synchronized (_mutex) {
            _tracks.length = 0;
            _currentIndex = -1;
        }
    }

    RepeatMode cycleRepeatMode() {
        synchronized (_mutex) {
            final switch (_repeatMode) {
                case RepeatMode.none:
                    _repeatMode = RepeatMode.all;
                    break;
                case RepeatMode.all:
                    _repeatMode = RepeatMode.one;
                    break;
                case RepeatMode.one:
                    _repeatMode = RepeatMode.none;
                    break;
            }
            return _repeatMode;
        }
    }
}
