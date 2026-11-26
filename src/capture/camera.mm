#import "capture/camera.h"
#import "capture/delegate.h"

#include "config/constants.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <cstring>

// Forward declaration of the delegate class
@class CaptureDelegate;

/* Capture session wrapper — bridges C API to Objective-C objects. */
struct CaptureSession {
    AVCaptureSession*   session;
    AVCaptureDevice*    device;
    AVCaptureDeviceInput* deviceInput;
    AVCaptureVideoDataOutput* videoOutput;
    CaptureDelegate*    delegate;
    dispatch_queue_t    queue;
    FrameAvailableCallback frameCallback;
    void*               userData;
};

/* AVCaptureVideoDataOutputSampleBufferDelegate implementation. */
@interface CaptureDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, assign) FrameAvailableCallback frameCallback;
@property (nonatomic, assign) void* userData;
@end

@implementation CaptureDelegate

// Frame dropping to enforce 30 fps output when camera delivers 60 fps.
// The macOS UVC driver ignores activeVideoMin/MaxFrameDuration for the
// Elgato Facecam 4K and delivers at 60 fps regardless. We drop every
// other frame in the delegate to achieve 30 fps output.
static uint64_t g_frameIndex = 0;

- (void)captureOutput:(AVCaptureOutput*)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection*)connection {

    // Frame dropping: enforce 30 fps output when camera delivers 60 fps.
    g_frameIndex++;
    if (g_frameIndex % kFpsDropDivisor) {
        // Skip this frame — drop it
        return;
    }

    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) {
        return;
    }

    /* Retain the pixel buffer for the callback. */
    CFRetain(pixelBuffer);

    if (self.frameCallback) {
        self.frameCallback(pixelBuffer, self.userData);
    }
}

@end

// ---------------------------------------------------------------------------
// C API implementation
// ---------------------------------------------------------------------------
extern "C" {

CaptureSession* capture_init(int width, int height, int fps) {
    auto* session = new CaptureSession{};
    session->frameCallback = nullptr;
    session->userData = nullptr;

    /* CRITICAL: Request camera access permission before using the camera. */
    __block bool accessGranted = false;
    dispatch_semaphore_t accessSem = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(bool granted) {
        accessGranted = granted;
        dispatch_semaphore_signal(accessSem);
    }];
    long accessResult = dispatch_semaphore_wait(accessSem, dispatch_time(DISPATCH_TIME_NOW, kCameraAccessTimeoutSec * NSEC_PER_SEC));
    if (accessResult != 0) {
        NSLog(@"Camera access: timed out waiting for permission response");
    }
    if (!accessGranted) {
        NSLog(@"Camera access DENIED — frames will not be delivered");
        delete session;
        return nullptr;
    }
    NSLog(@"Camera access GRANTED");

    /* Create session and set preset. Use the C constants (AVCaptureSessionPreset*)
       rather than NSString literals — on macOS 27+ (Tundra), the NSString preset
       strings (e.g., "hd1920x1080") are no longer supported for external USB
       cameras, but the C constants still work. */
    session->session = [[AVCaptureSession alloc] init];
    if (width >= kPreset1080pMinWidth) {
        session->session.sessionPreset = AVCaptureSessionPreset1920x1080;
    } else if (width >= kPreset720pMinWidth) {
        session->session.sessionPreset = AVCaptureSessionPreset1280x720;
    } else {
        session->session.sessionPreset = AVCaptureSessionPresetMedium;
    }

    /* Find the Elgato Facecam 4K by device name. */
    AVCaptureDeviceDiscoverySession* discovery =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeExternal]
                                                                 mediaType:AVMediaTypeVideo
                                                                    position:AVCaptureDevicePositionUnspecified];

    session->device = nil;
    for (AVCaptureDevice* device in discovery.devices) {
        NSString* name = device.localizedName;
        if ([name rangeOfString:@"Elgato" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:@"Facecam" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            session->device = device;
            break;
        }
    }

    if (!session->device) {
        NSLog(@"ERROR: Elgato Facecam 4K not found");
        delete session;
        return nullptr;
    }
    NSLog(@"Found camera: %@", session->device.localizedName);

    /* Create and add input FIRST. Frame rate ranges are only available
       after the device is added to a session with a preset. */
    NSError* error = nil;
    session->deviceInput = [AVCaptureDeviceInput deviceInputWithDevice:session->device error:&error];
    if (!session->deviceInput || error) {
        NSLog(@"ERROR: Device input failed: %@", error.localizedDescription);
        delete session;
        return nullptr;
    }

    if (![session->session canAddInput:session->deviceInput]) {
        NSLog(@"ERROR: Cannot add device input");
        delete session;
        return nullptr;
    }
    [session->session addInput:session->deviceInput];

    /* Create video output with NV12 pixel format. The Elgato Facecam 4K
       natively supports NV12 at 1920x1080, which matches our Metal renderer. */
    session->videoOutput = [[AVCaptureVideoDataOutput alloc] init];
    session->videoOutput.videoSettings =
        @{(id)kCVPixelBufferPixelFormatTypeKey:
          @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    /* CRITICAL: alwaysDiscardsLateVideoFrames must be NO. Setting it to YES
       can cause frames to be discarded because the camera's presentation
       timestamps are considered "late" by AVFoundation. */
    session->videoOutput.alwaysDiscardsLateVideoFrames = NO;

    /* Create delegate and dispatch queue. */
    session->delegate = [[CaptureDelegate alloc] init];
    session->queue = dispatch_queue_create("com.ull_sdl3.capture", nullptr);

    [session->videoOutput setSampleBufferDelegate:session->delegate
                                          queue:session->queue];

    if (![session->session canAddOutput:session->videoOutput]) {
        NSLog(@"ERROR: Cannot add video output");
        delete session;
        return nullptr;
    }
    [session->session addOutput:session->videoOutput];

    /* CRITICAL: Configure the device AFTER adding it to the session.
       Frame rate ranges are only available after the device is part of a session.
       Use beginConfiguration/commitConfiguration to batch changes and prevent
       the session preset from re-applying its own frame rate settings.
       Pattern from the proven capture_helper.mm. */
    [session->session beginConfiguration];

    NSError* configError = nil;
    if ([session->device lockForConfiguration:&configError]) {
        /* Find the NV12 format at the requested resolution. */
        OSType desiredPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        AVCaptureDeviceFormat* selectedFormat = nil;

        for (AVCaptureDeviceFormat* fmt in session->device.formats) {
            CMVideoFormatDescriptionRef formatDesc = fmt.formatDescription;
            if (!formatDesc) continue;
            CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(formatDesc);
            OSType pixelFormat = CMFormatDescriptionGetMediaSubType(formatDesc);
            if (pixelFormat == desiredPixelFormat && dims.width == width && dims.height == height) {
                selectedFormat = fmt;
                NSLog(@"Found NV12 format at %dx%d (exact match)", dims.width, dims.height);
                break;
            }
        }

        if (!selectedFormat) {
            /* Fallback: find any format at the requested resolution. */
            for (AVCaptureDeviceFormat* fmt in session->device.formats) {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription);
                if (dims.width == width && dims.height == height) {
                    selectedFormat = fmt;
                    NSLog(@"WARNING: No NV12 format at %dx%d, using fallback format", dims.width, dims.height);
                    break;
                }
            }
        }

        if (selectedFormat) {
            session->device.activeFormat = selectedFormat;

            /* Force frame rate using the EXACT duration from the matching range.
               AVFoundation rejects approximate values (e.g., CMTime(1,30) vs
               CMTime(1000000,30000030) are different fractions).
               Pattern from capture_helper.mm. */
            CMTime targetDur = CMTimeMake(1, fps); // fallback if no ranges
            bool foundExactRange = false;

            for (AVFrameRateRange* range in selectedFormat.videoSupportedFrameRateRanges) {
                double midRate = (range.minFrameRate + range.maxFrameRate) / 2.0;
                double diff = fabs(midRate - (double)fps);
                if (diff < kFrameRateMatchTolerance) {
                    targetDur = range.minFrameDuration;
                    foundExactRange = true;
                    break;
                }
            }

            session->device.activeVideoMinFrameDuration = targetDur;
            session->device.activeVideoMaxFrameDuration = targetDur;

            double actualFps = (targetDur.timescale != 0 && targetDur.value != 0) ?
                (double)targetDur.timescale / (double)targetDur.value : 0.0;
            if (foundExactRange) {
                NSLog(@"Camera configured: %dx%d @ %.4f fps (locked to range duration %lld/%d)",
                      width, height, actualFps, targetDur.value, (int)targetDur.timescale);
            } else {
                NSLog(@"Camera configured: %dx%d @ %.4f fps (CMTime(1,%d) fallback)",
                      width, height, actualFps, fps);
            }
        }

        [session->device unlockForConfiguration];
    } else {
        NSLog(@"WARNING: Failed to lock camera for configuration: %@",
              configError ? configError.localizedDescription : @"unknown");
    }

    [session->session commitConfiguration];

    return session;
}

void capture_set_frame_callback(void* session, FrameAvailableCallback cb, void* userData) {
    if (!session) return;
    auto* s = static_cast<CaptureSession*>(session);
    s->frameCallback = cb;
    s->userData = userData;
}

void capture_start(CaptureSession* session) {
    if (!session) return;
    session->delegate.frameCallback = session->frameCallback;
    session->delegate.userData = session->userData;
    [session->session startRunning];
    NSLog(@"Capture started");
}

void capture_stop(CaptureSession* session) {
    if (!session) return;
    [session->session stopRunning];
    NSLog(@"Capture stopped");
}

void capture_destroy(CaptureSession* session) {
    if (!session) return;
    capture_stop(session);
    /* Objects are released by ARC when the struct is freed. */
    delete session;
}

} // extern "C"
