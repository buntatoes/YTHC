#include <pulse/simple.h>
#include <pulse/error.h>
#include <stdint.h>
#include <stddef.h>

void *ythc_audio_tap_open(void) {
    static const pa_sample_spec ss = {
        .format = PA_SAMPLE_FLOAT32LE,
        .rate = 44100,
        .channels = 1
    };
    static const pa_buffer_attr attr = {
        .maxlength = (uint32_t)-1,
        .tlength = (uint32_t)-1,
        .prebuf = (uint32_t)-1,
        .minreq = (uint32_t)-1,
        .fragsize = (uint32_t)(512 * sizeof(float))
    };
    int err = 0;
    return pa_simple_new(
        NULL,
        "ythc",
        PA_STREAM_RECORD,
        "@DEFAULT_MONITOR@",
        "visualizer",
        &ss,
        NULL,
        &attr,
        &err
    );
}

int ythc_audio_tap_read(void *handle, float *samples, size_t count) {
    if (!handle || !samples || count == 0)
        return -1;
    int err = 0;
    return pa_simple_read((pa_simple *)handle, samples, count * sizeof(float), &err);
}

void ythc_audio_tap_close(void *handle) {
    if (handle)
        pa_simple_free((pa_simple *)handle);
}
