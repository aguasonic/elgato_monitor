#ifndef CAPTURE_CAMERA_H
#define CAPTURE_CAMERA_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handle to the capture session. */
typedef struct CaptureSession CaptureSession;

/* Initialize a capture session for the Elgato Facecam 4K USB camera.
   Returns a session handle on success, or NULL if the camera is not found. */
CaptureSession* capture_init(int width, int height, int fps);

/* Start capturing frames. The delegate will begin receiving buffers. */
void capture_start(CaptureSession* session);

/* Stop capturing frames and drain pending buffers. */
void capture_stop(CaptureSession* session);

/* Release all resources held by the capture session. */
void capture_destroy(CaptureSession* session);

#ifdef __cplusplus
}
#endif

#endif /* CAPTURE_CAMERA_H */
