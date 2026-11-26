#ifndef RENDER_RENDERER_H
#define RENDER_RENDERER_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
#include <CoreVideo/CVPixelBuffer.h>
extern "C" {
#endif

/* Opaque handle to the Cocoa/Metal renderer. */
typedef struct RenderContext RenderContext;


/* Initialize the Cocoa/Metal renderer.
   Creates an NSWindow with a CAMetalLayer and an NV12 Metal texture.
   title: window title string.
   width/height: window dimensions.
   Returns a renderer handle on success, or NULL on failure. */
RenderContext* render_init(const char* title, int width, int height);

/* MetalTextureSlot is an Objective-C class defined in renderer.mm.
   In Objective-C++ (.mm) files, the @interface is visible directly.
   In pure C files, use void* for the opaque handle. */
#ifdef __OBJC__
@class MetalTextureSlot;
#endif

/* Update the display with an NV12 frame slot from the camera.
   Called from the IPC read thread (not the main thread).
   The slot is dispatched to the render queue for immediate rendering.
   The slot must come from render_dequeue_buffer() and is owned by the
   internal pool — do NOT release it after calling this function. */
#ifdef __OBJC__
void render_update(RenderContext* ctx, MetalTextureSlot* slot);
#else
void render_update(RenderContext* ctx, void* slot);
#endif

/* Dequeue a slot from the internal ring buffer pool.
   Called from the IPC read thread to get a pre-allocated buffer for
   writing frame data into. The slot contains both the pixel buffer
   and pre-created Metal textures. Returns NULL if the pool is exhausted
   (caller should drop the frame rather than blocking).
   The returned slot is owned by the pool — do NOT release it. */
#ifdef __OBJC__
MetalTextureSlot* render_dequeue_buffer(RenderContext* ctx);
#else
void* render_dequeue_buffer(RenderContext* ctx);
#endif

/* Return a slot to the internal ring buffer pool after rendering.
   Called from the render queue after the Metal command buffer completes.
   The slot is NOT released — it's recycled. */
#ifdef __OBJC__
void render_enqueue_buffer(RenderContext* ctx, MetalTextureSlot* slot);
#else
void render_enqueue_buffer(RenderContext* ctx, void* slot);
#endif

/* Get the CVPixelBufferRef from a slot. Used by the IPC layer to access
   the pixel buffer for writing NV12 data. Returns NULL if slot is NULL. */
#ifdef __OBJC__
CVPixelBufferRef render_slot_pixel_buffer(MetalTextureSlot* slot);
#else
void* render_slot_pixel_buffer(void* slot);
#endif

/* Start the manual render loop.
   Runs on the main thread, processing Cocoa events and rendering frames
   at ~30fps using a timed run loop. Loop exits when the window is closed
   or the signal handler sets the shutdown flag.
   app: the NSApplication* cast to void* (from main.mm). */
#ifdef __cplusplus
void render_start(void* app, RenderContext* ctx);
#endif

/* Stop the render loop from another thread (e.g., signal handler).
   Sets the shutdown flag so the render loop exits its next iteration.
   app: the NSApplication* cast to void* (from main.mm). */
#ifdef __cplusplus
void render_stop(void* app, RenderContext* ctx);
#endif

/* Store a pointer to the global shutdown flag (g_shutdownRequested in
   main.mm) so the keep-alive timer can check it. Called from main.mm after
   render_init, before render_start. The signal handler sets this atomic
   (CAS only, no function calls). The timer detects it and triggers shutdown.
   Uses void* to avoid depending on <atomic> in the header. */
#ifdef __cplusplus
void render_set_shutdown_flag_ptr(void* flag);
#endif

/* Release all Cocoa/Metal resources. */
void render_destroy(RenderContext* ctx);

#ifdef __cplusplus
}
#endif

#endif /* RENDER_RENDERER_H */
