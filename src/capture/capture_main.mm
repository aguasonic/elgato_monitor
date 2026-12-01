// capture_main.mm — Standalone capture process entry point
//
// This is a separate OS process that runs AVCaptureSession isolated from the
// parent renderer. It has no Go runtime, no signal handler interference, so
// AVFoundation's XPC communication works correctly.
//
// Protocol (writes to stdout):
//   Each frame: [4 bytes length (big-endian)][raw NV12 bytes]
//   NV12 layout: Y plane (width x height) followed by UV plane (width x height/2),
//   using each plane's rowBytes for stride.
//
// Shutdown: Receives SIGTERM, stops session, exits cleanly.

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include "config/constants.h"
#import <csignal>
#import <unistd.h>
#import <arpa/inet.h>
#import <cstdio>
#import <cstdlib>

// Forward declaration
@class CaptureDelegate;

/* Capture session wrapper. */
struct CaptureSession {
    AVCaptureSession*         session;
    AVCaptureDevice*          device;
    AVCaptureDeviceInput*     deviceInput;
    AVCaptureVideoDataOutput* videoOutput;
    CaptureDelegate*          delegate;
    dispatch_queue_t          queue;
    int                       width;
    int                       height;
};

/* AVCaptureVideoDataOutputSampleBufferDelegate — extracts raw NV12 and writes to stdout. */
@interface CaptureDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, assign) int width;
@property (nonatomic, assign) int height;
@end

@implementation CaptureDelegate

// Frame dropping to enforce 30 fps output when camera delivers 60 fps.
// The macOS UVC driver ignores activeVideoMin/MaxFrameDuration for the
// Elgato Facecam 4K and delivers at 60 fps regardless. We drop every
// other frame in the delegate to achieve 30 fps output.
static uint64_t g_frameIndex = 0;
static int g_captureFrameCount = 0;

- (void)captureOutput:(AVCaptureOutput*)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection*)connection {

    g_captureFrameCount++;
    if (g_captureFrameCount <= 5 || g_captureFrameCount % kLogIntervalFrames == 0) {
        fprintf(stderr, "[capture] Frame #%d callback entered\n", g_captureFrameCount);
    }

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

    /* Extract raw NV12 bytes from the pixel buffer.
       NV12 has two planes: Y (full res) and UV (half res, interleaved).
       We write each plane's data using the actual rowBytes (stride). */

    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    uint8_t* yPlane = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
    size_t yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    size_t ySize = yRowBytes * self.height;

    uint8_t* uvPlane = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
    size_t uvRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    size_t uvSize = uvRowBytes * (self.height / 2);

    size_t totalSize = ySize + uvSize;

    /* Build header: 4 bytes big-endian length */
    uint32_t lengthBE = htonl((uint32_t)totalSize);

    /* Write header */
    ssize_t written = write(STDOUT_FILENO, &lengthBE, 4);
    if (written != 4) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        fprintf(stderr, "[capture] Frame #%d: header write failed: %s (written=%zd)\n",
                g_captureFrameCount, strerror(errno), written);
        return;
    }

    /* Write Y plane */
    written = write(STDOUT_FILENO, yPlane, ySize);
    if ((size_t)written != ySize) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        fprintf(stderr, "[capture] Frame #%d: Y plane write failed: %s (written=%zd, expected=%zu)\n",
                g_captureFrameCount, strerror(errno), written, ySize);
        return;
    }

    /* Write UV plane */
    written = write(STDOUT_FILENO, uvPlane, uvSize);
    if ((size_t)written != uvSize) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        fprintf(stderr, "[capture] Frame #%d: UV plane write failed: %s (written=%zd, expected=%zu)\n",
                g_captureFrameCount, strerror(errno), written, uvSize);
        return;
    }

    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    if (g_captureFrameCount <= 5 || g_captureFrameCount % kLogIntervalFrames == 0) {
        fprintf(stderr, "[capture] Frame #%d written to pipe (%zu bytes)\n",
                g_captureFrameCount, totalSize);
    }
}

@end

// Global shutdown flag
static volatile sig_atomic_t g_shutdownRequested = 0;
static CaptureSession* g_session = nullptr;

static void signalHandler(int signum) {
    if (signum == SIGTERM || signum == SIGINT) {
        g_shutdownRequested = 1;
    }
}

/* Initialize capture session — same logic as camera.mm's capture_init. */
static CaptureSession* initCaptureSession(int width, int height, int fps) {
    auto* session = new CaptureSession{};
    session->width = width;
    session->height = height;

    /* Request camera access permission. */
    __block bool accessGranted = false;
    dispatch_semaphore_t accessSem = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(bool granted) {
        accessGranted = granted;
        dispatch_semaphore_signal(accessSem);
    }];
    long accessResult = dispatch_semaphore_wait(accessSem, dispatch_time(DISPATCH_TIME_NOW, kCameraAccessTimeoutSec * NSEC_PER_SEC));
    if (accessResult != 0) {
        fprintf(stderr, "[capture] Camera access: timed out\n");
    }
    if (!accessGranted) {
        fprintf(stderr, "[capture] Camera access DENIED\n");
        delete session;
        return nullptr;
    }
    fprintf(stderr, "[capture] Camera access GRANTED\n");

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
        fprintf(stderr, "[capture] Elgato Facecam 4K not found\n");
        delete session;
        return nullptr;
    }
    fprintf(stderr, "[capture] Found camera: %s\n", [[session->device localizedName] UTF8String]);

    /* Create and add input FIRST. */
    NSError* error = nil;
    session->deviceInput = [AVCaptureDeviceInput deviceInputWithDevice:session->device error:&error];
    if (!session->deviceInput || error) {
        fprintf(stderr, "[capture] Device input failed: %s\n", [[error localizedDescription] UTF8String]);
        delete session;
        return nullptr;
    }

    if (![session->session canAddInput:session->deviceInput]) {
        fprintf(stderr, "[capture] Cannot add device input\n");
        delete session;
        return nullptr;
    }
    [session->session addInput:session->deviceInput];

    /* Create video output with NV12 pixel format. */
    session->videoOutput = [[AVCaptureVideoDataOutput alloc] init];
    session->videoOutput.videoSettings =
        @{(id)kCVPixelBufferPixelFormatTypeKey:
          @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    session->videoOutput.alwaysDiscardsLateVideoFrames = NO;

    /* Create delegate and dispatch queue. */
    session->delegate = [[CaptureDelegate alloc] init];
    session->delegate.width = width;
    session->delegate.height = height;
    session->queue = dispatch_queue_create("com.elgato.capture", nullptr);

    [session->videoOutput setSampleBufferDelegate:session->delegate
                                          queue:session->queue];

    if (![session->session canAddOutput:session->videoOutput]) {
        fprintf(stderr, "[capture] Cannot add video output\n");
        delete session;
        return nullptr;
    }
    [session->session addOutput:session->videoOutput];

    /* Configure device AFTER adding to session — same pattern as camera.mm. */
    [session->session beginConfiguration];

    NSError* configError = nil;
    if ([session->device lockForConfiguration:&configError]) {
        OSType desiredPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        AVCaptureDeviceFormat* selectedFormat = nil;

        for (AVCaptureDeviceFormat* fmt in session->device.formats) {
            CMVideoFormatDescriptionRef formatDesc = fmt.formatDescription;
            if (!formatDesc) continue;
            CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(formatDesc);
            OSType pixelFormat = CMFormatDescriptionGetMediaSubType(formatDesc);
            if (pixelFormat == desiredPixelFormat && dims.width == width && dims.height == height) {
                selectedFormat = fmt;
                fprintf(stderr, "[capture] Found NV12 format at %dx%d\n", (int)dims.width, (int)dims.height);
                break;
            }
        }

        if (!selectedFormat) {
            for (AVCaptureDeviceFormat* fmt in session->device.formats) {
                CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription);
                if (dims.width == width && dims.height == height) {
                    selectedFormat = fmt;
                    fprintf(stderr, "[capture] WARNING: No NV12 format, using fallback\n");
                    break;
                }
            }
        }

        if (selectedFormat) {
            session->device.activeFormat = selectedFormat;

            CMTime targetDur = CMTimeMake(1, fps);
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
            fprintf(stderr, "[capture] Camera configured: %dx%d @ %.1f fps\n", width, height, actualFps);
        }

        [session->device unlockForConfiguration];
    }

    [session->session commitConfiguration];

    return session;
}

int main(int argc, char* argv[]) {
    @autoreleasepool {
        @try {
            int width = 1920;
            int height = 1080;
            int fps = 30;

            /* Parse command line arguments: --width=W --height=H --fps=F */
            for (int i = 1; i < argc; i++) {
                if (strncmp(argv[i], "--width=", 8) == 0) {
                    width = atoi(argv[i] + 8);
                } else if (strncmp(argv[i], "--height=", 9) == 0) {
                    height = atoi(argv[i] + 9);
                } else if (strncmp(argv[i], "--fps=", 6) == 0) {
                    fps = atoi(argv[i] + 6);
                }
            }

            fprintf(stderr, "[capture] Starting capture process: %dx%d @ %dfps\n", width, height, fps);

            /* Install signal handler for clean shutdown. Use sigaction for
               reliable signal handling on macOS — signal() resets to SIG_DFL
               after each delivery, causing subsequent signals to terminate
               the process. */
            struct sigaction sa;
            sa.sa_handler = signalHandler;
            sigemptyset(&sa.sa_mask);
            sa.sa_flags = 0;
            sigaction(SIGTERM, &sa, nullptr);
            sigaction(SIGINT, &sa, nullptr);

            /* Initialize capture session. */
            g_session = initCaptureSession(width, height, fps);
            if (!g_session) {
                fprintf(stderr, "[capture] Failed to initialize capture session\n");
                return 1;
            }

            /* Start the session. */
            [g_session->session startRunning];
            fprintf(stderr, "[capture] Capture session started\n");

            /* Run the main run loop until shutdown is requested.
               AVFoundation needs the run loop to deliver frames.
               We poll the shutdown flag by running the loop in short intervals. */
            while (!g_shutdownRequested) {
                NSDate* nextFire = [NSDate dateWithTimeIntervalSinceNow:kRunLoopPollInterval];
                [[NSRunLoop currentRunLoop] runUntilDate:nextFire];
            }

            /* Shutdown. */
            fprintf(stderr, "[capture] Shutting down...\n");
            [g_session->session stopRunning];

            delete g_session;
            fprintf(stderr, "[capture] Exit.\n");
        } @catch (NSException *ex) {
            fprintf(stderr, "[capture] Exception: %s — %s\n",
                    [[ex name] UTF8String], [[ex reason] UTF8String]);
            if (g_session) {
                [g_session->session stopRunning];
                delete g_session;
            }
            return 1;
        }
    }
    return 0;
}
