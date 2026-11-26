#include "app/main.h"
#include "app/sanity.h"
#include "config/constants.h"
#include "capture/capture_ipc.h"
#include "render/renderer.h"

#import <AppKit/AppKit.h>

#include <atomic>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <string>

/* ---------------------------------------------------------------------------
 * Signal handling via GCD dispatch_source — the Cocoa-recommended approach.
 *
 * The pattern (from Apple's shutdown_cocoa_app.swift example):
 *   1. signal(SIG_IGN) to suppress the default Unix kill behavior
 *   2. dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL) on the main queue
 *   3. Event handler calls [NSApp terminate:nil]
 *   4. dispatch_resume to activate
 *
 * The dispatch source runs on the main queue, so the event handler fires as
 * a real event source — [NSApp terminate:nil] works correctly.
 * --------------------------------------------------------------------------- */
static std::atomic<bool> g_shutdownRequested{false};
static RenderContext* g_renderer = nullptr;
static void* g_app = nullptr;
static CaptureIPC* g_captureIPC = nullptr;

/* GCD signal sources — one per signal. Kept alive for the lifetime of the app. */
static dispatch_source_t g_sigintSource = nullptr;
static dispatch_source_t g_sighupSource = nullptr;
static dispatch_source_t g_sigtermSource = nullptr;

static void install_signal_handlers() {
    /* Set up GCD signal sources on the main queue for each shutdown signal.
       The event handler fires on the main queue as a real event source,
       so [NSApp terminate:nil] works correctly. */
    auto setupSignal = [](int sig) -> dispatch_source_t {
        /* Suppress the default Unix signal behavior (process termination). */
        signal(sig, SIG_IGN);

        dispatch_source_t source = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());
        if (!source) return nullptr;

        dispatch_source_set_event_handler(source, ^{
            g_shutdownRequested.store(true, std::memory_order_release);
            fprintf(stderr, "[signal] Received signal %d, terminating\n", sig);
            NSApplication* nsApp = [NSApplication sharedApplication];
            [nsApp terminate:nil];
        });

        dispatch_resume(source);
        return source;
    };

    g_sigintSource = setupSignal(SIGINT);
    g_sighupSource = setupSignal(SIGHUP);
    g_sigtermSource = setupSignal(SIGTERM);
}

/* Application configuration — use shared constants. */
static constexpr int kFrameWidth  = kDefaultFrameWidth;
static constexpr int kFrameHeight = kDefaultFrameHeight;
static constexpr int kFrameRate   = kTargetFps;

int main(int argc, char* argv[]) {
    @autoreleasepool {
        /* Sanity check: verify the required elgato_capture helper binary is present
           before doing any initialization. This avoids wasting time setting up the
           renderer only to fail because a dependency is missing. */
        std::string captureBinary = findCaptureBinary();
        if (captureBinary.empty()) {
            fprintf(stderr, "ERROR: Could not determine path to elgato_capture binary.\n");
            fprintf(stderr, "       The elgato_capture helper is required but was not found.\n");
            fprintf(stderr, "       Rebuild the project (run cmake --build .) to generate it.\n");
            return 1;
        }
        if (!checkBinaryExists(captureBinary)) {
            fprintf(stderr, "ERROR: elgato_capture binary not found at: %s\n", captureBinary.c_str());
            fprintf(stderr, "       This helper binary is required to capture video frames.\n");
            fprintf(stderr, "       Rebuild the project (run cmake --build .) to generate it.\n");
            return 1;
        }

        /* Check that the Elgato camera is physically connected. */
        if (!isElgatoCameraConnected()) {
            fprintf(stderr, "ERROR: Elgato Facecam 4K camera not detected.\n");
            fprintf(stderr, "       Connect the camera and try again.\n");
            return 1;
        }

        printf("El Gato Camera Monitor -- Elgato Facecam 4K viewer\n");
        printf("Resolution: %dx%d @ %dfps\n", kFrameWidth, kFrameHeight, kFrameRate);

        /* Initialize the Cocoa/Metal renderer. */
        auto* renderer = render_init("Elgato Facecam 4K", kFrameWidth, kFrameHeight);
        if (!renderer) {
            fprintf(stderr, "Failed to initialize renderer.\n");
            return 1;
        }

        printf("Capture binary: %s\n", captureBinary.c_str());

        /* Spawn the capture child process. */
        g_captureIPC = ipc_spawn_capture(captureBinary.c_str(),
                                          kFrameWidth, kFrameHeight, kFrameRate,
                                          renderer);
        if (!g_captureIPC) {
            fprintf(stderr, "Failed to spawn capture process.\n");
            fprintf(stderr, "Is the Elgato Facecam 4K connected?\n");
            render_destroy(renderer);
            return 1;
        }

        /* Get the shared NSApplication instance. */
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app activateIgnoringOtherApps:YES]; /* deprecated in macOS 12+, but still functional */

        /* Set the custom dock icon. Loading the ICNS from the app bundle's Resources
           directory and explicitly setting it on NSApp. Info.plist's CFBundleIconName
           alone is unreliable — macOS may ignore it depending on how the app is launched
           (e.g., from a build directory, via `open`, or without a proper signing identity). */
        NSString* iconPath = [[NSBundle mainBundle] pathForResource:@"ElGato_Monitor" ofType:@"icns"];
        if (iconPath) {
            NSImage* appIcon = [[NSImage alloc] initWithContentsOfFile:iconPath];
            if (appIcon) {
                [app setApplicationIconImage:appIcon];
                [appIcon release];
            }
        }

        /* Tell the renderer about our global shutdown flag so the keep-alive
           timer can check it. The signal handler sets this atomic (CAS only,
           no function calls). The timer detects it and triggers shutdown. */
        render_set_shutdown_flag_ptr(&g_shutdownRequested);

        g_renderer = renderer;
        g_app = (void*)app;

        printf("Capture started. Close the window or press Ctrl+C to exit.\n");
        fprintf(stderr, "App PID: %d\n", getpid());

        /* CRITICAL: Install signal handlers as the VERY LAST step before
           [NSApp run]. Cocoa masks SIGINT in the main thread's signal mask.
           Installing here ensures the unmask + handler are set up right as
           the run loop starts, with no gap where an unmasked signal could
           kill the process. */
        install_signal_handlers();

        /* Enter the Cocoa event loop. MTKView auto-renders on V-Sync.
           The IPC read thread feeds frames to the renderer asynchronously.
           Signal handler dispatches render_stop() to exit the loop. */
        render_start((void*)app, renderer);

        /* Shutdown — triggered by signal or window close. */
        printf("Shutting down...\n");
        fflush(stdout);
        ipc_stop_capture(g_captureIPC);
        g_captureIPC = nullptr;
        render_destroy(renderer);
        g_renderer = nullptr;
    }

    return 0;
}
