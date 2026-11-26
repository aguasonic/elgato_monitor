# Elgato Monitor

A low-latency real-time viewer for the **Elgato Facecam 4K USB camera** on macOS.

The application captures video from the camera at 1080p60, drops frames to 30fps, and renders them in a dedicated window using Metal for minimal latency. It is designed as a two-process pipeline to isolate the capture thread from the renderer and avoid signal-handling conflicts.

## Architecture

The app consists of two cooperating processes:

| Process | Role |
|---------|------|
| `elgato_monitor` (main app) | Cocoa/Metal renderer, window management, IPC reader, signal handling |
| `elgato_capture` (helper) | AVFoundation camera capture, writes raw NV12 frames to stdout |

**Data flow:**

1. `elgato_capture` runs an `AVCaptureSession` and writes NV12 frames to a Unix pipe.
2. The main app reads frames from the pipe via a dedicated IPC thread.
3. Frames are written into a ring-buffer pool (8 slots) of pre-allocated `CVPixelBuffer`s with Metal textures.
4. The Metal render queue converts NV12 to RGB using a BT.709 shader and presents frames on a `CAMetalLayer` at ~30fps.

The two-process design keeps the capture session isolated from the main app's run loop, enabling clean signal handling and shutdown.

## Requirements

- **macOS** with Metal support
- **Elgato Facecam 4K USB camera** connected via USB
- **CMake** ≥ 3.31
- **Xcode Command Line Tools** (for Apple frameworks: AppKit, Metal, AVFoundation, CoreMedia, CoreVideo, Foundation)
- Camera permission granted in **System Settings → Privacy & Security → Camera**

Optional (for building tests):
- **Google Test** (installed via `brew install googletest` or similar)

## Build

### Using Make

```bash
# Build the app (creates build/elgato_monitor.app)
make

# Build and run unit tests
make test

# Clean build artifacts
make clean
```

### Using CMake directly

```bash
# Configure and build
cmake -B build
cmake --build build

# With tests enabled
cmake -B build -DBUILD_TESTS=ON
cmake --build build
ctest --test-dir build
```

The build produces:
- `build/elgato_monitor.app` — the main application bundle (includes the `elgato_capture` helper and app icon)
- `build/elgato_capture` — the standalone capture helper (also copied into the app bundle)
- `build/elgato_tests` — unit test executable (only when `BUILD_TESTS=ON`)

Both binaries are automatically code-signed with hardened runtime and the required entitlements (camera access).

## Run

### From the app bundle

```bash
open build/elgato_monitor.app
```

### From the command line

```bash
./build/elgato_monitor.app/Contents/MacOS/elgato_monitor
```

### First run

On first launch, macOS will prompt you to grant camera access. You must allow permission for the app to function. If the prompt is missed, grant permission manually in **System Settings → Privacy & Security → Camera**.

### Exit

- Close the window, or
- Press `Ctrl+C` in the terminal

The app shuts down cleanly, stopping the capture process and releasing all resources.

## Project Structure

```
elgato_monitor/
├── CMakeLists.txt          # Top-level build configuration
├── Makefile                # Convenience wrapper for CMake
├── Info.plist              # App bundle metadata
├── entitlements.plist      # Hardened runtime entitlements (camera, network)
├── include/                # Shared headers
│   ├── app/                # Main entry point, sanity checks
│   ├── capture/            # Camera capture, IPC, delegate APIs
│   ├── config/             # Shared constants (resolution, fps, buffer sizes)
│   ├── hardware/           # Frame buffering and synchronization
│   └── render/             # Metal renderer API
├── src/
│   ├── app/                # main.mm, sanity checks, pipeline coordination
│   ├── capture/            # elgato_capture binary, IPC layer
│   ├── hardware/           # Hardware processor
│   └── render/             # Cocoa/Metal renderer
├── test/                   # Google Test unit tests
├── graphics/               # App icon (ElGato_Monitor.icns)
├── docs/                   # Internal development notes
└── scripts/                # Utility scripts
```

## Testing

Unit tests cover the sanity checks, hardware processor, capture delegate, renderer, and main pipeline logic.

```bash
make test
```

or

```bash
cmake -B build -DBUILD_TESTS=ON
cmake --build build
ctest --test-dir build
```
