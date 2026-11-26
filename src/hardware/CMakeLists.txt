# ---------------------------------------------------------------------------
# Hardware subsystem — atomic frame buffer (NV12, no conversion)
# ---------------------------------------------------------------------------

find_library(COREVIDEO_FRAMEWORK CoreVideo REQUIRED)

add_library(hardware_lib STATIC
    processor.mm
)

target_link_libraries(hardware_lib PUBLIC
    elgato_headers
    ${COREVIDEO_FRAMEWORK}
)

