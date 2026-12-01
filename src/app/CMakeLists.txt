# ---------------------------------------------------------------------------
# App subsystem — main entry point and pipeline coordination
# ---------------------------------------------------------------------------

# sanity_lib — pre-flight checks. Two source files:
#   sanity.cpp  — pure C++ (binary existence check, testable without frameworks)
#   sanity.mm   — ObjC++ (camera discovery via AVFoundation)
add_library(sanity_lib
    sanity.cpp
    sanity.mm
)
target_link_libraries(sanity_lib PUBLIC
    elgato_headers
    ${AVFOUNDATION_FRAMEWORK}
)

# elgato_monitor executable
add_executable(elgato_monitor
    main.mm
)

target_link_libraries(elgato_monitor PRIVATE
    elgato_headers
    sanity_lib
    capture_ipc
    render_lib
)

# Bundle resources into the macOS app bundle
set_target_properties(elgato_monitor PROPERTIES
    MACOSX_BUNDLE TRUE
    MACOSX_BUNDLE_INFO_PLIST ${CMAKE_SOURCE_DIR}/Info.plist
)

# Determine the app bundle's Resources directory.
# $<TARGET_FILE_DIR> gives Contents/MacOS/, so ../ goes up to Contents/,
# then Resources/ is the sibling directory of MacOS/ under Contents/.
set(APP_RESOURCES_DIR "$<TARGET_FILE_DIR:elgato_monitor>/../Resources")

# Copy ICNS icon into the bundle's Resources directory.
add_custom_command(TARGET elgato_monitor POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "${APP_RESOURCES_DIR}"
    COMMAND ${CMAKE_COMMAND} -E copy
        ${CMAKE_SOURCE_DIR}/graphics/ElGato_Monitor.icns
        "${APP_RESOURCES_DIR}"
    COMMENT "Copying app icon into bundle"
)

# Copy elgato_capture into the app bundle's MacOS directory so main.mm can find it.
add_custom_command(TARGET elgato_monitor POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy
        $<TARGET_FILE:elgato_capture>
        $<TARGET_FILE_DIR:elgato_monitor>
    COMMENT "Copying elgato_capture into app bundle"
)

# Code-sign the entire app bundle with hardened runtime and entitlements.
# MUST be the LAST POST_BUILD step — any file added after signing invalidates
# the signature, and macOS will refuse to recognize bundle resources (including
# the custom dock icon). --deep also signs nested binaries (elgato_capture).
add_custom_command(TARGET elgato_monitor POST_BUILD
    COMMAND /usr/bin/codesign --force --deep --sign -
        --entitlements ${CMAKE_SOURCE_DIR}/entitlements.plist
        --options runtime
        $<TARGET_BUNDLE_DIR:elgato_monitor>
    COMMENT "Code-signing elgato_monitor.app bundle with hardened runtime and entitlements"
)

