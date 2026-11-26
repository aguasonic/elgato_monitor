#include <gtest/gtest.h>
#include <render/renderer.h>

#include <Metal/Metal.h>
#include <AppKit/AppKit.h>

// ---------------------------------------------------------------------------
// render_destroy NULL safety — must not crash
// ---------------------------------------------------------------------------

TEST(RenderTest, DestroyNullIsSafe) {
    /* Must not crash. */
    render_destroy(nullptr);
}

// ---------------------------------------------------------------------------
// render_init — requires Metal device, skip if unavailable
// ---------------------------------------------------------------------------

TEST(RenderTest, InitReturnsNonNull) {
    /* Check if Metal is available before trying to init. */
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) {
        GTEST_SKIP() << "Metal not available — skipping render init test";
    }

    /* Initialize NSApplication for window creation in test environment. */
    [NSApplication sharedApplication];

    @try {
        auto* ctx = render_init("Test Window", 640, 480);
        ASSERT_NE(ctx, nullptr);

        /* Clean up. */
        render_destroy(ctx);
    } @catch (NSException* e) {
        GTEST_SKIP() << "Window creation failed in test environment: "
                     << [e.reason UTF8String];
    }
}

// ---------------------------------------------------------------------------
// render_stop NULL safety — must not crash
// ---------------------------------------------------------------------------

TEST(RenderTest, StopNullIsSafe) {
    /* Must not crash. */
    render_stop(nullptr, nullptr);
}

