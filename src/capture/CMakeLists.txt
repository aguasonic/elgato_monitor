# ---------------------------------------------------------------------------
# Capture subsystem — AVFoundation camera input + IPC layer
# ---------------------------------------------------------------------------

find_library(AVFOUNDATION_FRAMEWORK AVFoundation REQUIRED)
find_library(COREMEDIA_FRAMEWORK CoreMedia REQUIRED)
find_library(COREVIDEO_FRAMEWORK CoreVideo REQUIRED)
find_library(FOUNDATION_FRAMEWORK Foundation REQUIRED)
find_library(METAL_FRAMEWORK Metal REQUIRED)

# ---------------------------------------------------------------------------
# elgato_capture — standalone capture process binary
# Runs AVCaptureSession in isolation (no Go runtime, no signal handler interference)
# Writes raw NV12 frames to stdout via the pipe protocol
# ---------------------------------------------------------------------------
add_executable(elgato_capture
    capture_main.mm
)

target_link_libraries(elgato_capture PRIVATE
    elgato_headers
    ${AVFOUNDATION_FRAMEWORK}
    ${COREMEDIA_FRAMEWORK}
    ${COREVIDEO_FRAMEWORK}
    ${FOUNDATION_FRAMEWORK}
)

# Code-sign the capture binary (required for camera access on macOS 27+)
add_custom_command(TARGET elgato_capture POST_BUILD
    COMMAND /usr/bin/codesign --force --sign -
        --entitlements ${CMAKE_SOURCE_DIR}/entitlements.plist
        --options runtime
        $<TARGET_FILE:elgato_capture>
    COMMENT "Code-signing elgato_capture with hardened runtime and entitlements"
)

# ---------------------------------------------------------------------------
# capture_ipc — parent-side IPC layer (fork/exec, pipe reading, CVPixelBuffer)
# Linked into elgato_monitor
# ---------------------------------------------------------------------------
add_library(capture_ipc STATIC
    capture_ipc.mm
)

target_link_libraries(capture_ipc PUBLIC
    elgato_headers
    ${COREMEDIA_FRAMEWORK}
    ${COREVIDEO_FRAMEWORK}
    ${FOUNDATION_FRAMEWORK}
    ${METAL_FRAMEWORK}
)

# ---------------------------------------------------------------------------
# capture_lib — legacy C API (camera.mm, delegate.mm) kept for unit tests only.
# The main app no longer uses this; it uses capture_ipc instead.
# ---------------------------------------------------------------------------
add_library(capture_lib STATIC
    camera.mm
    delegate.mm
)

target_link_libraries(capture_lib PUBLIC
    elgato_headers
    ${AVFOUNDATION_FRAMEWORK}
    ${COREMEDIA_FRAMEWORK}
)

