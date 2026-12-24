#ifndef PULSE_DVT_H
#define PULSE_DVT_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

// Values with no sample are NaN. Status codes are documented in README.md.
typedef struct {
    double fps, low1, low5, jitter, frame_ms, watts, amps, volts;
    uint64_t sequence;
    int32_t stage, error, detail, source, power, warning;
} PulseSnapshot;

// All inputs are borrowed only for the duration of the call.
// One process-wide session, controlled serially from the main thread.
int32_t pulse_validate(const char *path);
int32_t pulse_start(const char *path, const char *address, uint16_t port,
                    const uint8_t *archive, size_t length, double ns_per_tick);
int32_t pulse_mock(void);
PulseSnapshot pulse_snapshot(void);
// Read before pulse_stop. Writes a NUL-terminated ASCII description when capacity > 0.
void pulse_tcp_error(char *buffer, size_t capacity);
void pulse_stop(void);
#ifdef __cplusplus
}
#endif
#endif
