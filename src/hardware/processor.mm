#import "hardware/processor.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <atomic>
#include <cstdlib>

/* Hardware processor — frame buffer between capture and render threads.
   Since the camera outputs NV12 and SDL3 can render NV12 directly,
   no pixel format conversion is needed. This subsystem simply manages
   the latest frame with atomic swap for thread safety. */
struct HardwareProcessor {
    int                      width;
    int                      height;
    std::atomic<CVPixelBufferRef> latestFrame{nullptr};
};

// ---------------------------------------------------------------------------
// C API implementation
// ---------------------------------------------------------------------------
extern "C" {

HardwareProcessor* hardware_init(int width, int height) {
    auto* proc = new HardwareProcessor{};
    proc->width = width;
    proc->height = height;
    return proc;
}

void hardware_submit_frame(HardwareProcessor* proc, CVPixelBufferRef nv12Frame) {
    if (!proc || !nv12Frame) {
        return;
    }

    /* Retain the incoming frame — we take ownership. */
    CFRetain(nv12Frame);

    /* Atomically swap in the new frame, releasing the old one. */
    CVPixelBufferRef oldFrame = proc->latestFrame.exchange(nv12Frame);
    if (oldFrame) {
        CFRelease(oldFrame);
    }
}

CVPixelBufferRef hardware_acquire_frame(HardwareProcessor* proc) {
    if (!proc) {
        return nullptr;
    }

    /* Grab the current frame pointer atomically. */
    CVPixelBufferRef frame = proc->latestFrame.load();
    if (!frame) {
        return nullptr;
    }

    /* Retain for the caller — they must CFRelease when done. */
    CFRetain(frame);
    return frame;
}

void hardware_destroy(HardwareProcessor* proc) {
    if (!proc) return;
    CVPixelBufferRef frame = proc->latestFrame.load();
    if (frame) {
        CFRelease(frame);
    }
    delete proc;
}

} // extern "C"
