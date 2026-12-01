# ---------------------------------------------------------------------------
# Unit tests — Google Test
# ---------------------------------------------------------------------------

find_package(GTest REQUIRED)

add_executable(elgato_tests
    main.cpp
    test_helpers.mm
    test_capture.cpp
    test_render.mm
    test_main.cpp
)

target_link_libraries(elgato_tests PRIVATE
    elgato_headers
    sanity_lib
    capture_lib
    render_lib
    GTest::gtest
    GTest::gtest_main
    GTest::gmock
)


add_test(NAME elgato_tests COMMAND elgato_tests)
