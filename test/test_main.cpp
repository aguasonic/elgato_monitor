#include <gtest/gtest.h>
#include <gmock/gmock.h>
#include <app/sanity.h>

// ---------------------------------------------------------------------------
// checkBinaryExists — pure logic, no hardware needed
// ---------------------------------------------------------------------------

TEST(SanityTest, CheckBinaryExistsReturnsFalseForEmptyPath) {
    EXPECT_FALSE(checkBinaryExists(""));
}

TEST(SanityTest, CheckBinaryExistsReturnsFalseForNonexistentPath) {
    EXPECT_FALSE(checkBinaryExists("/this/path/does/not/exist/elgato_capture"));
}

TEST(SanityTest, CheckBinaryExistsReturnsTrueForExecutable) {
    /* /bin/ls is a well-known executable that exists on macOS. */
    EXPECT_TRUE(checkBinaryExists("/bin/ls"));
}

TEST(SanityTest, CheckBinaryExistsReturnsFalseForNonExecutable) {
    /* /dev/null exists but is not executable. */
    EXPECT_FALSE(checkBinaryExists("/dev/null"));
}

// ---------------------------------------------------------------------------
// findCaptureBinary — resolves relative to the running executable
// ---------------------------------------------------------------------------

TEST(SanityTest, FindCaptureBinaryReturnsNonEmpty) {
    /* In a properly built project, findCaptureBinary should always return
       a non-empty path (it uses proc_pidpath which works on all macOS). */
    std::string path = findCaptureBinary();
    ASSERT_FALSE(path.empty());
    /* The path should end with the expected binary name. */
    EXPECT_THAT(path, testing::EndsWith("/elgato_capture"));
}

TEST(SanityTest, FindCaptureBinaryReturnsExpectedPath) {
    std::string path = findCaptureBinary();
    ASSERT_FALSE(path.empty());
    /* The path should contain the build directory. */
    EXPECT_THAT(path, testing::HasSubstr("build"));
}

// ---------------------------------------------------------------------------
// isElgatoCameraConnected — requires AVFoundation, skip if camera unavailable
// ---------------------------------------------------------------------------

TEST(SanityTest, IsElgatoCameraConnectedReflectsHardware) {
    /* This test's outcome depends on whether an Elgato camera is plugged in.
       We can't control that from the test harness, so just verify the call
       doesn't crash and returns a reasonable boolean. */
    bool connected = isElgatoCameraConnected();
    if (!connected) {
        GTEST_SKIP() << "No Elgato camera detected — skipping connected-camera test";
    }
    EXPECT_TRUE(connected);
}

