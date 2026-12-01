#ifndef CAPTURE_IPC_H
#define CAPTURE_IPC_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handle to the IPC capture connection. */
typedef struct CaptureIPC CaptureIPC;

/* Spawn the capture child process.
   binary_path: path to the elgato_capture binary.
   width, height, fps: camera parameters passed as command-line args.
   renderer_ctx: opaque pointer to the RenderContext for render_update() calls.
   Returns a handle on success, or NULL on failure. */
CaptureIPC* ipc_spawn_capture(const char* binary_path,
                               int width, int height, int fps,
                               void* renderer_ctx);

/* Stop the capture child process and clean up resources.
   Sends SIGTERM to the child and waits for it to exit. */
void ipc_stop_capture(CaptureIPC* ipc);

#ifdef __cplusplus
}
#endif

#endif /* CAPTURE_IPC_H */
