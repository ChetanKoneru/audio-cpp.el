/* audio-cpp-mic.c -- Optional microphone capture helper for audio-cpp.el.
 * Copyright (C) 2026 audio-cpp.el contributors.
 * SPDX-License-Identifier: GPL-3.0-or-later
 * Assisted-by: Codex:GPT-6
 *
 * Compile on macOS:
 *   cc -std=c99 -O2 audio-cpp-mic.c -o audio-cpp-mic -pthread -lm
 * Compile on Linux:
 *   cc -std=c99 -O2 audio-cpp-mic.c -o audio-cpp-mic -pthread -lm -ldl
 *
 * The callback only copies native-endian S16 frames into a single-producer,
 * single-consumer ring buffer. The main thread performs all file/pipe I/O.
 * SIGINT or SIGTERM stops capture, drains the ring, and finalizes the WAV.
 * No audio device is opened by --help or argument validation.
 */

#define _POSIX_C_SOURCE 200809L
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE 1
#endif
#define MA_NO_DECODING
#define MA_NO_ENGINE
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MINIAUDIO_IMPLEMENTATION
#if defined(__clang__) || defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#endif
#include "miniaudio.h"
#if defined(__clang__) || defined(__GNUC__)
#pragma GCC diagnostic pop
#endif

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    ma_uint32 rate;
    ma_uint32 channels;
    ma_uint32 buffer_seconds;
    ma_uint32 index;
    int has_index;
    int list;
    const char *name;
    const char *output;
    double timeout;
} options;

typedef struct {
    ma_pcm_rb ring;
    ma_atomic_uint32 overflow;
    ma_uint32 channels;
} capture_state;

typedef struct {
    FILE *file;
    int failed;
} output_state;

static volatile sig_atomic_t stop_requested = 0;

static void stop_capture(int signal_number)
{
    (void)signal_number;
    stop_requested = 1;
}

static void usage(FILE *stream)
{
    fputs("Usage: audio-cpp-mic [--list] [--device INDEX | --device-name NAME]\n"
          "       [--rate HZ] [--channels N] [--buffer-seconds N]\n"
          "       [--timeout SECONDS] [--output FILE]\n"
          "Capture S16LE PCM to stdout, or WAV audio to FILE.\n"
          "Defaults: OS capture device, 16000 Hz, mono, 10 s buffer.\n"
          "Stop with SIGINT/SIGTERM; --buffer-seconds accepts 1 through 60.\n"
          "--list prints a JSON array of capture devices without recording.\n",
          stream);
}

static int parse_uint(const char *text, ma_uint32 minimum, ma_uint32 maximum,
                      ma_uint32 *value)
{
    char *end;
    unsigned long number;
    if (!text[0] || strspn(text, "0123456789") != strlen(text)) return 0;
    errno = 0;
    number = strtoul(text, &end, 10);
    if (errno || *end || number < minimum || number > maximum) return 0;
    *value = (ma_uint32)number;
    return 1;
}

/* Return 1 for capture/list, 0 for help, and -1 for invalid arguments. */
static int parse_options(int argc, char **argv, options *opts)
{
    int i;
    memset(opts, 0, sizeof(*opts));
    opts->rate = 16000;
    opts->channels = 1;
    opts->buffer_seconds = 10;
    for (i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        const char *value;
        if (!strcmp(arg, "--help")) {
            usage(stdout);
            return 0;
        }
        if (!strcmp(arg, "--list")) {
            opts->list = 1;
            continue;
        }
        if (strcmp(arg, "--device") && strcmp(arg, "--device-name") &&
            strcmp(arg, "--rate") && strcmp(arg, "--channels") &&
            strcmp(arg, "--buffer-seconds") &&
            strcmp(arg, "--timeout") && strcmp(arg, "--output")) {
            fprintf(stderr, "Unknown option: %s\n", arg);
            return -1;
        }
        if (++i == argc || !argv[i][0]) {
            fprintf(stderr, "Missing value for %s\n", arg);
            return -1;
        }
        value = argv[i];
        if (!strcmp(arg, "--device")) {
            if (opts->has_index || opts->name ||
                !parse_uint(value, 0, UINT32_MAX, &opts->index)) goto invalid;
            opts->has_index = 1;
        } else if (!strcmp(arg, "--device-name")) {
            if (opts->has_index || opts->name) goto invalid;
            opts->name = value;
        } else if (!strcmp(arg, "--rate")) {
            if (!parse_uint(value, 8000, 384000, &opts->rate)) goto invalid;
        } else if (!strcmp(arg, "--channels")) {
            if (!parse_uint(value, 1, 32, &opts->channels)) goto invalid;
        } else if (!strcmp(arg, "--buffer-seconds")) {
            if (!parse_uint(value, 1, 60, &opts->buffer_seconds)) goto invalid;
        } else if (!strcmp(arg, "--timeout")) {
            char *end;
            errno = 0;
            opts->timeout = strtod(value, &end);
            if (errno || *end || !isfinite(opts->timeout) || opts->timeout <= 0)
                goto invalid;
        } else {
            if (opts->output) goto invalid;
            opts->output = value;
        }
        continue;
invalid:
        fprintf(stderr, "Invalid value for %s: %s\n", arg, value);
        return -1;
    }
    if (opts->list && (opts->has_index || opts->name || opts->output)) {
        fputs("--list cannot be combined with device selection or output.\n", stderr);
        return -1;
    }
    return 1;
}

static int json_string(FILE *stream, const char *text)
{
    const unsigned char *p = (const unsigned char *)text;
    if (fputc('"', stream) == EOF) return 0;
    for (; *p; ++p) {
        if (*p == '"' || *p == '\\') {
            if (fputc('\\', stream) == EOF || fputc(*p, stream) == EOF) return 0;
        } else if (*p < 0x20) {
            if (fprintf(stream, "\\u%04x", *p) < 0) return 0;
        } else if (fputc(*p, stream) == EOF) return 0;
    }
    return fputc('"', stream) != EOF;
}

static int list_devices(const ma_device_info *devices, ma_uint32 count)
{
    ma_uint32 i;
    if (fputs("[", stdout) == EOF) return 0;
    for (i = 0; i < count; ++i) {
        if (fprintf(stdout, "%s{\"index\":%u,\"name\":", i ? "," : "", i) < 0 ||
            !json_string(stdout, devices[i].name) ||
            fprintf(stdout, ",\"default\":%s}", devices[i].isDefault ? "true" : "false") < 0)
            return 0;
    }
    return fputs("]\n", stdout) != EOF && fflush(stdout) == 0;
}

static void data_callback(ma_device *device, void *output, const void *input,
                          ma_uint32 frame_count)
{
    capture_state *state = (capture_state *)device->pUserData;
    const unsigned char *source = (const unsigned char *)input;
    size_t frame_bytes = sizeof(ma_int16) * state->channels;
    (void)output;
    while (frame_count && !ma_atomic_uint32_get(&state->overflow)) {
        ma_uint32 frames = frame_count;
        void *target;
        if (ma_pcm_rb_acquire_write(&state->ring, &frames, &target) != MA_SUCCESS || !frames) {
            ma_atomic_uint32_set(&state->overflow, 1);
            return;
        }
        if (source) {
            memcpy(target, source, (size_t)frames * frame_bytes);
            source += (size_t)frames * frame_bytes;
        } else {
            memset(target, 0, (size_t)frames * frame_bytes);
        }
        if (ma_pcm_rb_commit_write(&state->ring, frames) != MA_SUCCESS) {
            ma_atomic_uint32_set(&state->overflow, 1);
            return;
        }
        frame_count -= frames;
    }
}

/* A stop signal can interrupt an output syscall after a partial transfer. */
static int write_bytes(FILE *stream, const void *buffer, size_t bytes,
                        size_t *written)
{
    const unsigned char *cursor = (const unsigned char *)buffer;
    size_t total = 0;
    while (total < bytes) {
        size_t actual;
        errno = 0;
        actual = fwrite(cursor + total, 1, bytes - total, stream);
        total += actual;
        if (total == bytes) break;
        if (ferror(stream)) {
            if (errno == EINTR) {
                clearerr(stream);
                continue;
            }
            break;
        }
        if (!actual) break;
    }
    if (written) *written = total;
    return total == bytes;
}

static int flush_output(FILE *stream)
{
    for (;;) {
        errno = 0;
        if (!fflush(stream)) return 1;
        if (errno != EINTR) return 0;
        clearerr(stream);
    }
}

/* Explicit byte order keeps the pipe S16LE on big-endian hosts too. */
static int write_raw(FILE *stream, const ma_int16 *samples, size_t count)
{
    unsigned char bytes[8192];
    while (count) {
        size_t i, n = count < sizeof(bytes) / 2 ? count : sizeof(bytes) / 2;
        for (i = 0; i < n; ++i) {
            ma_uint16 sample = (ma_uint16)samples[i];
            bytes[2 * i] = (unsigned char)sample;
            bytes[2 * i + 1] = (unsigned char)(sample >> 8);
        }
        if (!write_bytes(stream, bytes, 2 * n, NULL)) return 0;
        samples += n;
        count -= n;
    }
    return 1;
}

static ma_result encoder_write(ma_encoder *encoder, const void *buffer,
                                size_t bytes, size_t *written)
{
    output_state *output = (output_state *)encoder->pUserData;
    if (!write_bytes(output->file, buffer, bytes, written)) {
        output->failed = 1;
        return MA_IO_ERROR;
    }
    return MA_SUCCESS;
}

static ma_result encoder_seek(ma_encoder *encoder, ma_int64 offset,
                               ma_seek_origin origin)
{
    output_state *output = (output_state *)encoder->pUserData;
    int whence = origin == ma_seek_origin_start ? SEEK_SET :
                 origin == ma_seek_origin_end ? SEEK_END : SEEK_CUR;
    if (offset > LONG_MAX || offset < LONG_MIN ||
        fseek(output->file, (long)offset, whence)) {
        output->failed = 1;
        return MA_IO_ERROR;
    }
    return MA_SUCCESS;
}

static int drain_audio(capture_state *state, ma_encoder *encoder, int stop_on_signal)
{
    for (;;) {
        ma_uint32 frames = 2048;
        void *buffer;
        if (stop_on_signal && stop_requested) return 1;
        if (ma_pcm_rb_acquire_read(&state->ring, &frames, &buffer) != MA_SUCCESS)
            return 0;
        if (!frames) return encoder || flush_output(stdout);
        if (encoder) {
            ma_uint64 written;
            if (ma_encoder_write_pcm_frames(encoder, buffer, frames, &written) != MA_SUCCESS ||
                written != frames) return 0;
        } else if (!write_raw(stdout, (const ma_int16 *)buffer,
                              (size_t)frames * state->channels)) return 0;
        if (ma_pcm_rb_commit_read(&state->ring, frames) != MA_SUCCESS) return 0;
    }
}

static double monotonic_seconds(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return -1;
    return (double)now.tv_sec + (double)now.tv_nsec / 1000000000.0;
}

int main(int argc, char **argv)
{
    options opts;
    ma_context context;
    ma_device_info *devices;
    ma_uint32 count, i, chosen = 0, matches = 0;
    ma_device device;
    ma_device_config config;
    capture_state state;
    output_state output = {NULL, 0};
    ma_encoder encoder;
    ma_encoder *active_encoder = NULL;
    int parsed, status = 1, ring_ready = 0, device_ready = 0, started = 0;
    double start;
    struct sigaction action;
    struct timespec pause = {0, 10000000};

    parsed = parse_options(argc, argv, &opts);
    if (parsed <= 0) return parsed ? 2 : 0;
    stop_requested = 0;
    memset(&action, 0, sizeof(action));
    action.sa_handler = stop_capture;
    action.sa_flags = SA_RESTART;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGINT, &action, NULL) || sigaction(SIGTERM, &action, NULL) ||
        signal(SIGPIPE, SIG_IGN) == SIG_ERR) {
        perror("Unable to install signal handlers");
        return 1;
    }
#ifdef AUDIO_CPP_MIC_TEST_NULL
    /* This compile-time switch is used only by hardware-free tests. */
    {
        ma_backend backend = ma_backend_null;
        if (ma_context_init(&backend, 1, NULL, &context) != MA_SUCCESS) {
            fputs("Failed to initialize test audio context.\n", stderr);
            return 1;
        }
    }
#else
    if (ma_context_init(NULL, 0, NULL, &context) != MA_SUCCESS) {
        fputs("Failed to initialize audio context.\n", stderr);
        return 1;
    }
    if (context.backend == ma_backend_null) {
        fputs("No native audio backend is available.\n", stderr);
        ma_context_uninit(&context);
        return 1;
    }
#endif
    if (ma_context_get_devices(&context, NULL, NULL, &devices, &count) != MA_SUCCESS) {
        fputs("Failed to enumerate capture devices.\n", stderr);
        goto context_done;
    }
    if (opts.list) {
        status = list_devices(devices, count) ? 0 : 1;
        if (status) fputs("Failed to write device list.\n", stderr);
        goto context_done;
    }
    if (opts.has_index && opts.index >= count) {
        fprintf(stderr, "Capture device index %u is out of range (%u devices).\n", opts.index, count);
        goto context_done;
    }
    if (opts.name) {
        for (i = 0; i < count; ++i) {
            if (!strcmp(opts.name, devices[i].name)) {
                chosen = i;
                ++matches;
            }
        }
        if (matches != 1) {
            fprintf(stderr, "Device name must match exactly one microphone (%u matches): %s\n",
                    matches, opts.name);
            goto context_done;
        }
    } else if (opts.has_index) chosen = opts.index;

    memset(&state, 0, sizeof(state));
    state.channels = opts.channels;
    if (ma_pcm_rb_init(ma_format_s16, opts.channels, opts.rate * opts.buffer_seconds,
                       NULL, NULL,
                       &state.ring) != MA_SUCCESS) {
        fputs("Failed to allocate capture ring buffer.\n", stderr);
        goto context_done;
    }
    ring_ready = 1;
    config = ma_device_config_init(ma_device_type_capture);
    if (opts.has_index || opts.name) config.capture.pDeviceID = &devices[chosen].id;
    config.capture.format = ma_format_s16;
    config.capture.channels = opts.channels;
    config.sampleRate = opts.rate;
    config.dataCallback = data_callback;
    config.pUserData = &state;
    if (ma_device_init(&context, &config, &device) != MA_SUCCESS) {
        fputs("Failed to initialize capture device.\n", stderr);
        goto capture_done;
    }
    device_ready = 1;
    if (opts.output) {
        int descriptor;
        ma_encoder_config encoding = ma_encoder_config_init(ma_encoding_format_wav,
                                         ma_format_s16, opts.channels, opts.rate);
        /* Keep newly created recordings private and do not follow symlinks. */
        descriptor = open(opts.output, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
        if (descriptor >= 0) {
            output.file = fdopen(descriptor, "wb");
            if (!output.file) close(descriptor);
        }
        if (!output.file || ma_encoder_init(encoder_write, encoder_seek, &output,
                                           &encoding, &encoder) != MA_SUCCESS) {
            fputs("Failed to open WAV output.\n", stderr);
            goto capture_done;
        }
        active_encoder = &encoder;
    }
    start = monotonic_seconds();
    if (start < 0) {
        fputs("Failed to read monotonic clock.\n", stderr);
        goto capture_done;
    }
    if (ma_device_start(&device) != MA_SUCCESS) {
        fputs("Failed to start capture device.\n", stderr);
        goto capture_done;
    }
    started = 1;
    fputs("Capturing audio; send SIGINT or SIGTERM to stop.\n", stderr);
    status = 0;
    while (!stop_requested) {
        double now = monotonic_seconds();
        if (now < 0) {
            fputs("Failed to read monotonic clock.\n", stderr);
            status = 1;
            break;
        }
        if (opts.timeout > 0 && now - start >= opts.timeout) break;
        if (ma_atomic_uint32_get(&state.overflow)) {
            fputs("Capture overflow: audio consumer is too slow.\n", stderr);
            status = 1;
            break;
        }
        if (!drain_audio(&state, active_encoder, 1)) {
            fputs("Failed to write captured audio.\n", stderr);
            status = 1;
            break;
        }
        nanosleep(&pause, NULL);
    }
capture_done:
    if (started && ma_device_stop(&device) != MA_SUCCESS) {
        fputs("Failed to stop capture device.\n", stderr);
        status = 1;
    }
    if (device_ready) ma_device_uninit(&device);
    if (started && !status && !drain_audio(&state, active_encoder, 0)) {
        fputs("Failed to drain captured audio.\n", stderr);
        status = 1;
    }
    if (started && ma_atomic_uint32_get(&state.overflow)) {
        fputs("Capture overflow: audio consumer is too slow.\n", stderr);
        status = 1;
    }
    if (active_encoder) ma_encoder_uninit(active_encoder);
    if (output.file) {
        if (!flush_output(output.file)) output.failed = 1;
        if (fclose(output.file)) output.failed = 1;
        if (output.failed) {
            fputs("Failed to finalize WAV output.\n", stderr);
            status = 1;
        }
    }
    if (ring_ready) ma_pcm_rb_uninit(&state.ring);
context_done:
    ma_context_uninit(&context);
    return status;
}
