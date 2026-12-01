#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <cstdint>

/* Helper to create a synthetic NV12 CVPixelBuffer for testing.
   The buffer contains zeros — sufficient for testing the frame buffer's
   atomic swap and retain/release semantics without needing a camera. */
extern "C" CVPixelBufferRef create_synthetic_nv12_buffer(int width, int height) {
    NSDictionary* attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };

    CVPixelBufferRef buffer = nullptr;
    CVReturn status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        (__bridge CFDictionaryRef)attrs,
        &buffer
    );

    if (status != kCVReturnSuccess) {
        return nullptr;
    }

    return buffer;
}
