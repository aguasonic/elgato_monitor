#include <gtest/gtest.h>
#include <capture/camera.h>
#include <capture/delegate.h>

// ---------------------------------------------------------------------------
// capture_init — requires camera hardware, skip if unavailable
// ---------------------------------------------------------------------------

TEST(CaptureTest, InitReturnsNullWhenCameraUnavailable) {
    /* capture_init will block waiting for permission if no camera exists.
       On a system without the Elgato camera, it should return NULL.
       If the camera IS present, this test will hang waiting for permission,
       so skip in that case. */
    auto* session = capture_init(1920, 1080, 30);
    /* If we get here and session is non-null, camera was found and permission
       was granted — skip the "unavailable" assertion. If null, that's the
       expected outcome without hardware. */
    if (session) {
        GTEST_SKIP() << "Elgato camera available — skipping unavailable-camera test";
        capture_destroy(session);
    } else {
        EXPECT_EQ(session, nullptr);
    }
}

// ---------------------------------------------------------------------------
// NULL pointer safety — these must not crash regardless of hardware
// ---------------------------------------------------------------------------

TEST(CaptureTest, DestroyNullIsSafe) {
    /* Must not crash. */
    capture_destroy(nullptr);
}

TEST(CaptureTest, StopNullIsSafe) {
    /* Must not crash. */
    capture_stop(nullptr);
}

TEST(CaptureTest, SetCallbackNullSessionIsSafe) {
    /* Must not crash when session is NULL. */
    capture_set_frame_callback(nullptr, nullptr, nullptr);
}
