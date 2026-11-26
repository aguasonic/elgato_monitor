#include <gtest/gtest.h>
#include <hardware/processor.h>
#include <thread>
#include <atomic>

#include <CoreVideo/CVPixelBuffer.h>

/* Synthetic buffer helper (implemented in test_helpers.mm). */
extern "C" CVPixelBufferRef create_synthetic_nv12_buffer(int width, int height);

// ---------------------------------------------------------------------------
// hardware_init
// ---------------------------------------------------------------------------

TEST(HardwareTest, InitReturnsNonNull) {
    auto* proc = hardware_init(1920, 1080);
    ASSERT_NE(proc, nullptr);
    hardware_destroy(proc);
}

TEST(HardwareTest, InitStoresDimensions) {
    auto* proc = hardware_init(1280, 720);
    ASSERT_NE(proc, nullptr);
    /* Dimensions are internal; verify via submit/acquire round-trip. */
    CVPixelBufferRef buf = create_synthetic_nv12_buffer(1280, 720);
    ASSERT_NE(buf, nullptr);
    hardware_submit_frame(proc, buf);
    CVPixelBufferRef acquired = hardware_acquire_frame(proc);
    ASSERT_NE(acquired, nullptr);
    EXPECT_EQ(CVPixelBufferGetWidth(acquired), 1280);
    EXPECT_EQ(CVPixelBufferGetHeight(acquired), 720);
    CFRelease(acquired);
    CFRelease(buf);
    hardware_destroy(proc);
}

// ---------------------------------------------------------------------------
// hardware_acquire_frame on empty
// ---------------------------------------------------------------------------

TEST(HardwareTest, AcquireEmptyReturnsNull) {
    auto* proc = hardware_init(1920, 1080);
    CVPixelBufferRef frame = hardware_acquire_frame(proc);
    ASSERT_EQ(frame, nullptr);
    hardware_destroy(proc);
}

// ---------------------------------------------------------------------------
// Submit then acquire
// ---------------------------------------------------------------------------

TEST(HardwareTest, SubmitThenAcquire) {
    auto* proc = hardware_init(1920, 1080);
    CVPixelBufferRef buf = create_synthetic_nv12_buffer(1920, 1080);
    ASSERT_NE(buf, nullptr);

    hardware_submit_frame(proc, buf);
    CVPixelBufferRef acquired = hardware_acquire_frame(proc);

    ASSERT_NE(acquired, nullptr);
    EXPECT_EQ(acquired, buf);
    EXPECT_EQ(CVPixelBufferGetWidth(acquired), 1920);
    EXPECT_EQ(CVPixelBufferGetHeight(acquired), 1080);

    CFRelease(acquired);
    CFRelease(buf);
    hardware_destroy(proc);
}

// ---------------------------------------------------------------------------
// Submit replaces previous frame
// ---------------------------------------------------------------------------

TEST(HardwareTest, SubmitReplacesPrevious) {
    auto* proc = hardware_init(1920, 1080);
    CVPixelBufferRef bufA = create_synthetic_nv12_buffer(1920, 1080);
    CVPixelBufferRef bufB = create_synthetic_nv12_buffer(1920, 1080);
    ASSERT_NE(bufA, nullptr);
    ASSERT_NE(bufB, nullptr);
    EXPECT_NE(bufA, bufB);

    hardware_submit_frame(proc, bufA);
    hardware_submit_frame(proc, bufB);

    CVPixelBufferRef acquired = hardware_acquire_frame(proc);
    ASSERT_NE(acquired, nullptr);
    EXPECT_EQ(acquired, bufB);

    CFRelease(acquired);
    CFRelease(bufA);
    CFRelease(bufB);
    hardware_destroy(proc);
}

// ---------------------------------------------------------------------------
// Acquire retains the buffer
// ---------------------------------------------------------------------------

TEST(HardwareTest, AcquireRetainsBuffer) {
    auto* proc = hardware_init(1920, 1080);
    CVPixelBufferRef buf = create_synthetic_nv12_buffer(1920, 1080);
    ASSERT_NE(buf, nullptr);

    hardware_submit_frame(proc, buf);

    /* Acquire, release, acquire again — frame must still be there. */
    CVPixelBufferRef frame1 = hardware_acquire_frame(proc);
    ASSERT_NE(frame1, nullptr);
    CFRelease(frame1);

    CVPixelBufferRef frame2 = hardware_acquire_frame(proc);
    ASSERT_NE(frame2, nullptr);
    EXPECT_EQ(frame2, buf);

    CFRelease(frame2);
    CFRelease(buf);
    hardware_destroy(proc);
}

// ---------------------------------------------------------------------------
// Destroy releases held frame
// ---------------------------------------------------------------------------

TEST(HardwareTest, DestroyReleasesHeldFrame) {
    CVPixelBufferRef buf = create_synthetic_nv12_buffer(1920, 1080);
    ASSERT_NE(buf, nullptr);

    /* Initial retain count after creation = 1. */
    CFIndex initialRetain = CFGetRetainCount((CFTypeRef)buf);

    auto* proc = hardware_init(1920, 1080);
    hardware_submit_frame(proc, buf);
    /* After submit, processor retained it. Count should be 2. */
    EXPECT_GE(CFGetRetainCount((CFTypeRef)buf), initialRetain + 1);

    /* Destroy should release the processor's reference. */
    hardware_destroy(proc);
    /* Now back to the original count. */
    EXPECT_EQ(CFGetRetainCount((CFTypeRef)buf), initialRetain);

    CFRelease(buf);
}

// ---------------------------------------------------------------------------
// NULL pointer safety
// ---------------------------------------------------------------------------

TEST(HardwareTest, NullPointerSafety) {
    CVPixelBufferRef buf = create_synthetic_nv12_buffer(640, 480);
    ASSERT_NE(buf, nullptr);

    /* These must not crash. */
    hardware_submit_frame(nullptr, buf);
    CVPixelBufferRef result = hardware_acquire_frame(nullptr);
    EXPECT_EQ(result, nullptr);
    hardware_destroy(nullptr);

    CFRelease(buf);
}

// ---------------------------------------------------------------------------
// Concurrent submit and acquire
// ---------------------------------------------------------------------------

TEST(HardwareTest, ConcurrentSubmitAndAcquire) {
    auto* proc = hardware_init(1920, 1080);
    std::atomic<bool> done{false};
    std::atomic<int> acquiredCount{0};

    /* Submitter thread: rapidly submit frames. */
    auto submitter = [&]() {
        for (int i = 0; i < 1000 && !done.load(); ++i) {
            CVPixelBufferRef buf = create_synthetic_nv12_buffer(1920, 1080);
            if (buf) {
                hardware_submit_frame(proc, buf);
                /* We do NOT CFRelease — processor owns it. */
            }
        }
    };

    /* Acquirer thread: rapidly acquire and release frames. */
    auto acquirer = [&]() {
        while (!done.load()) {
            CVPixelBufferRef frame = hardware_acquire_frame(proc);
            if (frame) {
                acquiredCount.fetch_add(1);
                CFRelease(frame);
            }
        }
    };

    std::thread tSub(submitter);
    std::thread tAcq(acquirer);

    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    done.store(true);

    tSub.join();
    tAcq.join();

    /* Should have acquired at least some frames without crashing. */
    EXPECT_GT(acquiredCount.load(), 0);

    hardware_destroy(proc);
}
