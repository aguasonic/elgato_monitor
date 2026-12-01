#ifndef CAPTURE_DELEGATE_H
#define CAPTURE_DELEGATE_H

#include <stdint.h>

#ifdef __cplusplus
#include <CoreVideo/CVPixelBuffer.h>
extern "C" {
#endif

/* Callback invoked when a new pixel buffer is available from the camera.
   The buffer is retained for the caller; the caller must release it. */
#ifdef __cplusplus
typedef void (*FrameAvailableCallback)(CVPixelBufferRef pixelBuffer, void* userData);
#else
typedef void (*FrameAvailableCallback)(void* pixelBuffer, void* userData);
#endif

/* Register a callback to receive frames from the capture session.
   The session handle is required so the callback is wired to the correct session. */
void capture_set_frame_callback(void* session, FrameAvailableCallback cb, void* userData);

#ifdef __cplusplus
}
#endif

#endif /* CAPTURE_DELEGATE_H */
