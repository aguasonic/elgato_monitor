# Makefile for elgato_monitor (CMake-based project)
#
# Targets:
#   all     - Configure and build the project (default)
#   clean   - Remove all build artifacts (the build directory)
#   test    - Build and run unit tests
#
# Build options (passed to CMake):
#   BUILD_TESTS=ON  - Enable unit tests

CMAKE ?= cmake
BUILD_DIR ?= build

.PHONY: all clean test

all:
	$(CMAKE) -B $(BUILD_DIR)
	$(CMAKE) --build $(BUILD_DIR)

clean:
	rm -rf $(BUILD_DIR)

test:
	$(CMAKE) -B $(BUILD_DIR) -DBUILD_TESTS=ON
	$(CMAKE) --build $(BUILD_DIR)
	$(CMAKE) --build $(BUILD_DIR) --target test
