module ytdc.queue;

import core.sync.mutex : Mutex;
import std.algorithm : min;
import std.random : Random, unpredictableSeed, uniform;
import ytdc.models;

/// Thread-safe playback queue supporting sequential, shuffled, repeat-all, and repeat-one navigation.
final class PlaybackQueue {
    private Mutex _mutex;
    private Track[] _tracks;
    private Track[] _originalOrder;
    private ptrdiff_t _currentIndex = -1;
    private RepeatMode _repeatMode = RepeatMode.none;
    private bool _shuffled = false;
    private Random _rng;

    this(const(Track)[] initialTracks = [], uint seed = 0) {
        _mutex = new Mutex();
        _rng = Random(seed != 0 ? seed : unpredictableSeed);
        if (initialTracks.length > 0) {
            _tracks = initialTracks.dup;
            _originalOrder = initialTracks.dup;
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

    bool shuffle() {
        synchronized (_mutex) {
            return _shuffled;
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
            _originalOrder ~= track;
            if (_shuffled && _tracks.length > cast(size_t) (_currentIndex + 1)) {
                size_t lo = cast(size_t) (_currentIndex + 1);
                size_t pos = uniform(lo, _tracks.length + 1, _rng);
                _tracks = _tracks[0 .. pos] ~ track ~ _tracks[pos .. $];
                return pos;
            }
            _tracks ~= track;
            if (_currentIndex < 0)
                _currentIndex = 0;
            return _tracks.length - 1;
        }
    }

    Track replaceAndPlay(Track track) {
        synchronized (_mutex) {
            _tracks = [track];
            _originalOrder = [track];
            _currentIndex = 0;
            return track;
        }
    }

    void replaceAll(const(Track)[] newTracks, ptrdiff_t startIndex = 0) {
        synchronized (_mutex) {
            _originalOrder = newTracks.dup;
            _tracks = newTracks.dup;
            if (_tracks.length == 0) {
                _currentIndex = -1;
                return;
            }

            if (_shuffled) {
                if (startIndex > 0 && startIndex < cast(ptrdiff_t) _tracks.length) {
                    _currentIndex = startIndex;
                    applyShuffleLocked(true);
                } else {
                    _currentIndex = -1;
                    applyShuffleLocked(false);
                    _currentIndex = 0;
                }
                return;
            }

            if (startIndex >= 0 && startIndex < cast(ptrdiff_t) _tracks.length) {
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
            removeFirstMatching(_originalOrder, removed);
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

    bool replaceTrackById(string oldId, Track replacement) {
        if (oldId.length == 0)
            return false;
        synchronized (_mutex) {
            bool updated = false;
            foreach (ref t; _tracks) {
                if (t.id == oldId) {
                    t = replacement;
                    updated = true;
                }
            }
            foreach (ref t; _originalOrder) {
                if (t.id == oldId)
                    t = replacement;
            }
            return updated;
        }
    }

    void clear() {
        synchronized (_mutex) {
            _tracks.length = 0;
            _originalOrder.length = 0;
            _currentIndex = -1;
        }
    }

    bool toggleShuffle() {
        synchronized (_mutex) {
            return setShuffleLocked(!_shuffled);
        }
    }

    bool setShuffle(bool enabled) {
        synchronized (_mutex) {
            return setShuffleLocked(enabled);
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

    private bool setShuffleLocked(bool enabled) {
        if (enabled == _shuffled)
            return _shuffled;

        if (enabled) {
            _originalOrder = _tracks.dup;
            bool keepCurrent = (_currentIndex >= 0 && _currentIndex < cast(ptrdiff_t) _tracks.length);
            applyShuffleLocked(keepCurrent);
            _shuffled = true;
            return true;
        }

        string activeId;
        bool hasActive = (_currentIndex >= 0 && _currentIndex < cast(ptrdiff_t) _tracks.length);
        if (hasActive)
            activeId = _tracks[_currentIndex].id;

        _tracks = _originalOrder.dup;
        _originalOrder.length = 0;
        _shuffled = false;

        if (_tracks.length == 0) {
            _currentIndex = -1;
        } else if (hasActive) {
            ptrdiff_t found = 0;
            foreach (i, ref t; _tracks) {
                if (t.id == activeId) {
                    found = cast(ptrdiff_t) i;
                    break;
                }
            }
            _currentIndex = found;
        } else if (_currentIndex >= cast(ptrdiff_t) _tracks.length) {
            _currentIndex = 0;
        }
        return false;
    }

    private void applyShuffleLocked(bool keepCurrentFirst) {
        if (_tracks.length <= 1) {
            if (_tracks.length == 1 && keepCurrentFirst)
                _currentIndex = 0;
            return;
        }

        size_t startIdx = 0;
        if (keepCurrentFirst && _currentIndex >= 0 && _currentIndex < cast(ptrdiff_t) _tracks.length) {
            if (_currentIndex != 0) {
                auto tmp = _tracks[0];
                _tracks[0] = _tracks[_currentIndex];
                _tracks[_currentIndex] = tmp;
            }
            _currentIndex = 0;
            startIdx = 1;
        }

        if (_tracks.length <= startIdx + 1)
            return;

        for (size_t i = _tracks.length - 1; i > startIdx; i--) {
            size_t j = uniform(startIdx, i + 1, _rng);
            auto tmp = _tracks[i];
            _tracks[i] = _tracks[j];
            _tracks[j] = tmp;
        }
    }

    private static void removeFirstMatching(ref Track[] list, const Track target) {
        foreach (i, ref item; list) {
            if (item.id == target.id && item.title == target.title) {
                list = list[0 .. i] ~ list[i + 1 .. $];
                return;
            }
        }
    }
}
