cmake_minimum_required(VERSION 3.31)
project(elgato_monitor LANGUAGES C CXX OBJCXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# ---------------------------------------------------------------------------
# Shared header include path — all subsystems use include/
# ---------------------------------------------------------------------------
add_library(elgato_headers INTERFACE)
target_include_directories(elgato_headers INTERFACE ${CMAKE_SOURCE_DIR}/include)

# ---------------------------------------------------------------------------
# Subsystem libraries
# ---------------------------------------------------------------------------
add_subdirectory(src/capture)
add_subdirectory(src/hardware)
add_subdirectory(src/render)
add_subdirectory(src/app)

# ---------------------------------------------------------------------------
# The executable target is defined in src/app/CMakeLists.txt
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Optional unit tests — enable with -DBUILD_TESTS=ON
# enable_testing() must be at the top level so ctest discovers subdirectory tests
# ---------------------------------------------------------------------------
option(BUILD_TESTS "Build unit tests with Google Test" OFF)
if(BUILD_TESTS)
    enable_testing()
    add_subdirectory(test)
endif()


