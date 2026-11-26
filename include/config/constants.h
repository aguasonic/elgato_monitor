#ifndef CONFIG_CONSTANTS_H
#define CONFIG_CONSTANTS_H

#include <stdint.h>

/* Shared manifest constants for the elgato_monitor application.
   Centralized here to avoid "magic numbers" scattered across source files. */

/* ---------------------------------------------------------------------------
 * Application defaults
 * --------------------------------------------------------------------------- */

/* Default camera resolution. */
static constexpr int kDefaultFrameWidth  = 1920;
static constexpr int kDefaultFrameHeight = 1080;

/* Target output frame rate. The camera delivers 60fps; we drop frames to 30. */
static constexpr int kTargetFps           = 30;

/* ---------------------------------------------------------------------------
 * Frame rate dropping
 * --------------------------------------------------------------------------- */

/* When the camera delivers 60fps, drop every Nth frame to achieve kTargetFps.
   2 = pass every 2nd frame (60 → 30 fps). */
static constexpr uint64_t kFpsDropDivisor = 2;

/* ---------------------------------------------------------------------------
 * Renderer configuration
 * --------------------------------------------------------------------------- */

/* Buffer pool depth. Provides headroom for the direct-dispatch pipeline:
   IPC thread fills one buffer while the render queue processes another,
   with spares for transient GPU stalls. ~24MB total memory cost. */
static constexpr int kBufferPoolSize = 8;

/* Maximum drawable count for CAMetalLayer. System only allows [2, 3].
   Value of 3 ensures drawables are available for in-flight frames. */
static constexpr int kMaxDrawableCount = 3;

/* Keep-alive timer interval in seconds. Fires periodically to keep
   [NSApp run] alive and check the shutdown flag. 250ms ensures snappy
   signal response (worst-case ~250ms latency from signal to shutdown). */
static constexpr double kKeepAliveInterval = 0.25;

/* Semaphore timeout in seconds for draining the render queue during
   shutdown. Allows time for in-flight render work to complete. */
static constexpr int kRenderQueueDrainTimeoutSec = 5;

/* Frame count threshold for log messages. Log the first N frames, then
   log every Nth frame thereafter to reduce log noise. */
static constexpr int kLogIntervalFrames = 60;

/* Number of initial drawable misses to log before suppressing. */
static constexpr int kInitialMissLogCount = 3;

/* ---------------------------------------------------------------------------
 * IPC configuration
 * --------------------------------------------------------------------------- */

/* Pipe buffer size in bytes. Sized to hold exactly one frame (~3MB for
   1920x1080 NV12), allowing the capture process to write a full frame
   without blocking. */
static constexpr int kPipeBufferSize = 3 * 1024 * 1024;

/* Nanosleep interval in nanoseconds when the pipe has no data (EAGAIN).
   10ms retry delay to avoid busy-waiting. */
static constexpr long kPipeRetryNanosleepNs = 10000000;

/* ---------------------------------------------------------------------------
 * Camera access timeout
 * --------------------------------------------------------------------------- */

/* Timeout in seconds for waiting for camera permission from the system. */
static constexpr int kCameraAccessTimeoutSec = 10;

/* ---------------------------------------------------------------------------
 * Frame rate matching tolerance
 * --------------------------------------------------------------------------- */

/* Maximum difference between a format's mid-range frame rate and the target
   fps for it to be considered a match. Used when selecting the device format. */
static constexpr double kFrameRateMatchTolerance = 1.0;

/* ---------------------------------------------------------------------------
 * Run loop polling interval
 * --------------------------------------------------------------------------- */

/* Interval in seconds for the capture process's run loop polling cycle.
   The capture process runs the run loop in short intervals to check the
   shutdown flag. */
static constexpr double kRunLoopPollInterval = 1.0;

/* ---------------------------------------------------------------------------
 * UV centering offset (Metal shader, via std::format)
 * --------------------------------------------------------------------------- */

/* UV values are in [0.0, 1.0] range; subtract 0.5 to center around zero
   for the BT.709 Y'CbCr → RGB conversion. Used via std::format to embed
   in the Metal shader source string. */
static constexpr float kUvCenterOffset = 0.5f;

/* ---------------------------------------------------------------------------
 * BT.709 full-range Y'CbCr → RGB conversion coefficients (via std::format)
 * ---------------------------------------------------------------------------
 * Used via std::format to embed in the Metal shader source string.
 * --------------------------------------------------------------------------- */

/* R = Y + 1.402 × (Cr − 0.5) */
static constexpr float kBT709_R_Cr = 1.402f;
/* G = Y − 0.344 × (Cr − 0.5) − 0.714 × (Cb − 0.5) */
static constexpr float kBT709_G_Cr = 0.344f;
static constexpr float kBT709_G_Cb = 0.714f;
/* B = Y + 1.772 × (Cb − 0.5) */
static constexpr float kBT709_B_Cb = 1.772f;

/* ---------------------------------------------------------------------------
 * Resolution thresholds for session preset selection
 * --------------------------------------------------------------------------- */

/* Width thresholds for choosing AVCaptureSession presets. */
static constexpr int kPreset1080pMinWidth = 1920;
static constexpr int kPreset720pMinWidth  = 1280;

#endif /* CONFIG_CONSTANTS_H */
