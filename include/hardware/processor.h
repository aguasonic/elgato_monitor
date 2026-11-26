#ifndef HARDWARE_PROCESSOR_H
#define HARDWARE_PROCESSOR_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
#include <CoreVideo/CVPixelBuffer.h>
extern "C" {
#endif

/* Opaque handle to the hardware processor. */
typedef struct HardwareProcessor HardwareProcessor;

/* Initialize the hardware processor.
   The camera outputs NV12 which renders directly to SDL3 via
   SDL_UpdateNV12Texture — no pixel format conversion is needed.
   This subsystem handles frame buffering and synchronization between
   the capture callback thread and the render thread.
   width/height: expected frame dimensions from the camera.
   Returns a processor handle on success, or NULL on failure. */
HardwareProcessor* hardware_init(int width, int height);

/* Submit a new NV12 frame from the camera capture callback.
   The processor retains the buffer. The previous latest frame (if any)
   is replaced. The caller must NOT release the buffer after calling this. */
#ifdef __cplusplus
void hardware_submit_frame(HardwareProcessor* proc, CVPixelBufferRef nv12Frame);
CVPixelBufferRef hardware_acquire_frame(HardwareProcessor* proc);
#else
void hardware_submit_frame(HardwareProcessor* proc, void* nv12Frame);
void* hardware_acquire_frame(HardwareProcessor* proc);
#endif

/* Release all resources held by the hardware processor. */
void hardware_destroy(HardwareProcessor* proc);

#ifdef __cplusplus
}
#endif

#endif /* HARDWARE_PROCESSOR_H */
