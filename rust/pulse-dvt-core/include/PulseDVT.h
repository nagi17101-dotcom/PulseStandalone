#ifndef PULSE_DVT_H
#define PULSE_DVT_H
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

// Values with no sample are NaN. Status codes are documented in README.md.
typedef struct {
    double fps, low1, low5, jitter, frame_ms, watts, amps, volts;
    double battery_c, cpu, app_cpu, app_ram, gpu, renderer, tiler;
    // live_w estimates system_w between its readings, about 20 s apart.
    // input_w is what the phone draws from the charger.
    double live_w, live_error, system_w, input_w;
    // Estimated clocks (MHz), power (W) and temperatures. None of these has a sensor.
    double e_mhz, p_mhz, gpu_mhz, e_w, p_w, gpu_w, cpu_c, gpu_c;
    // Pulse itself, percent of all cores.
    double own_cpu;
    double core0, core1, core2, core3, core4, core5, core6, core7;
    uint64_t sequence, ticks, readings;
    int32_t stage, error, detail, source, power, warning, load, cores;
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
// UTF-8 name of the busiest app, or empty.
void pulse_app_name(char *buffer, size_t capacity);
// Move the frame times (ms) that arrived since the last call. Returns their number.
size_t pulse_frames(double *buffer, size_t capacity);
// Power calibration. Steps: 1 idle (starts over), 2 CPU load, 3 GPU load, 0 none. Then the
// number of settled gauge readings in this step, and three watts (everything else, CPU and GPU
// at full load). Returns 1 when the readings fit.
void pulse_calibrate(int32_t step);
int32_t pulse_calibration_count(void);
int32_t pulse_calibration(double *watts);
// Use these three watts to split the total. NULL restores the built-in figures.
void pulse_set_powers(const double *watts);
// true: every frame from the event stream. false: one average FPS from DVT Graphics.
void pulse_single_frames(bool enabled);
// One user app per line: bundle, name and 1 for games, separated by tabs. Empty until listed.
void pulse_apps(char *buffer, size_t capacity);
// Ask for the Home Screen icons of these bundles, one per line. Replaces earlier wishes.
void pulse_want_icons(const char *bundles);
// Take one received PNG and its bundle. Returns its size, 0 when none waits.
size_t pulse_icon(char *bundle, size_t length, uint8_t *buffer, size_t capacity);
// Open an app. 0 brings it to the front. 1 restarts it with an invisible Metal HUD that
// writes the game's own frame times. 2 also mirrors its system log to that output.
void pulse_launch(const char *bundle, int32_t mode);
// Frames of the opened game: 0 not requested, 1 waiting, 2 other output only,
// 3 times hidden by iOS, 4 received.
int32_t pulse_game_status(void);
// 0 none, 1 waiting, 2 started, -1 failed.
int32_t pulse_launch_status(void);
void pulse_stop(void);
#ifdef __cplusplus
}
#endif
#endif
