// capture_ipc.mm — Parent-side IPC layer for the capture child process
//
// Forks the elgato_capture binary, reads raw NV12 frames from the pipe,
// reconstructs CVPixelBuffers, and feeds them to the renderer.

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include "config/constants.h"
#import "capture/capture_ipc.h"
#import "render/renderer.h"

#include <arpa/inet.h>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <pthread.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <vector>

/* Protocol: each frame is [4 bytes big-endian length][raw NV12 bytes].
   NV12 layout: Y plane (rowBytes x height) followed by UV plane (rowBytes x height/2). */
static constexpr int kHeaderSize = 4;

/* IPC state — managed by the read thread. */
struct CaptureIPC {
    pid_t         childPid;         // Child process PID
    int           readFd;           // Pipe read end
    pthread_t     readThread;       // Read thread
    RenderContext* renderer;        // Renderer context for render_update()
    int           width;
    int           height;
    bool          running;          // Read thread active flag
};

/* Read rows directly from a non-blocking pipe into a destination buffer with
   a given stride. The source data in the pipe has stride=rowBytes (no padding).
   This handles partial reads by looping until the full row is read.
   Returns false on pipe error or EOF. */
static bool readRowsFromPipe(int fd, uint8_t* dest,
                              size_t dstRowBytes, size_t rowBytes,
                              int numRows) {
    for (int row = 0; row < numRows; row++) {
        uint8_t* dstRow = dest + row * dstRowBytes;
        size_t bytesRead = 0;
        while (bytesRead < rowBytes) {
            ssize_t n = read(fd, dstRow + bytesRead, rowBytes - bytesRead);
            if (n < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    struct timespec ts = {0, kPipeRetryNanosleepNs};
                    nanosleep(&ts, nullptr);
                    continue;
                }
                return false; // Pipe error
            }
            if (n == 0) {
                return false; // EOF
            }
            bytesRead += n;
        }
    }
    return true;
}

/* Read NV12 data directly from a non-blocking pipe into a pixel buffer.
   TRUE ZERO-COPY: data goes straight from pipe into the buffer's planes,
   with no intermediate buffer. Handles stride differences row by row.
   The buffer must be locked before calling this function. */
static bool readPipeIntoBuffer(int fd, CVPixelBufferRef pixelBuffer,
                                int width, int height) {
    if (!pixelBuffer) return false;

    uint8_t* dstY = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
    size_t dstYRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);

    /* Read Y plane: height rows × width bytes */
    if (!readRowsFromPipe(fd, dstY, dstYRowBytes, width, height)) {
        return false;
    }

    /* Read UV plane: height/2 rows × width bytes */
    uint8_t* dstUV = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
    size_t dstUvRowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    int uvHeight = height / 2;
    if (!readRowsFromPipe(fd, dstUV, dstUvRowBytes, width, uvHeight)) {
        return false;
    }

    return true;
}

static int g_ipcFrameCount = 0;

/* Read thread — continuously reads frames from the pipe and feeds them to the renderer.
   The pipe is non-blocking, so EAGAIN/EWOULDBLOCK must be handled by retrying.
   TRUE ZERO-COPY: reads directly from pipe into pixel buffer planes, no intermediate buffer.
   The entire loop body is wrapped in try/catch because we mix C pipe I/O with ObjC
   operations (MetalTextureSlot, CVPixelBuffer) that can throw exceptions. Without this,
   an uncaught exception in the read thread would terminate the process. */
static void* readThreadFunc(void* arg) {
    CaptureIPC* ipc = static_cast<CaptureIPC*>(arg);
    uint8_t header[kHeaderSize];

    while (ipc->running) {
        try {
            /* Read the 4-byte header (big-endian length). */
            ssize_t n = read(ipc->readFd, header, kHeaderSize);
            if (n < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    /* No data yet — wait a bit and retry. */
                    struct timespec ts = {0, 10000000}; // 10ms
                    nanosleep(&ts, nullptr);
                    continue;
                }
                /* Real error — pipe closed or broken. */
                fprintf(stderr, "[ipc] Read thread: pipe error: %s\n", strerror(errno));
                break;
            }
            if (n == 0) {
                /* Pipe closed — child exited. */
                fprintf(stderr, "[ipc] Read thread: pipe closed (child exited)\n");
                break;
            }
            if (n < kHeaderSize) {
                /* Partial header — skip and retry. */
                continue;
            }

            uint32_t payloadLen = ntohl(*reinterpret_cast<uint32_t*>(header));

            g_ipcFrameCount++;
            if (g_ipcFrameCount <= 5 || g_ipcFrameCount % kLogIntervalFrames == 0) {
                fprintf(stderr, "[ipc] Frame #%d: read header, payload=%u bytes\n",
                        g_ipcFrameCount, payloadLen);
            }

            /* Get a slot from the pool. If the pool is exhausted, drop the frame.
               NOTE: We must drop the data if the pool is exhausted — but we've already
               read the header. We need to skip the payload bytes in the pipe. */
            MetalTextureSlot* slot = render_dequeue_buffer(ipc->renderer);
            if (!slot) {
                fprintf(stderr, "[ipc] Frame #%d: pool exhausted, dropping frame\n", g_ipcFrameCount);
                /* Skip the payload bytes in the pipe. */
                size_t skipped = 0;
                while (skipped < payloadLen) {
                    ssize_t nr = read(ipc->readFd, header, kHeaderSize);
                    if (nr <= 0) break;
                    skipped += nr;
                }
                continue;
            }

            /* Access the pixel buffer from the slot via the C API. */
            CVPixelBufferRef pixelBuffer = render_slot_pixel_buffer(slot);

            /* Lock the buffer for writing. */
            CVPixelBufferLockBaseAddress(pixelBuffer, 0);

            /* TRUE ZERO-COPY: read directly from pipe into the buffer's planes. */
            if (!readPipeIntoBuffer(ipc->readFd, pixelBuffer, ipc->width, ipc->height)) {
                fprintf(stderr, "[ipc] Frame #%d: pipe read failed\n", g_ipcFrameCount);
                CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
                render_enqueue_buffer(ipc->renderer, slot);
                goto done;
            }

            CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

            if (g_ipcFrameCount <= 5 || g_ipcFrameCount % kLogIntervalFrames == 0) {
                fprintf(stderr, "[ipc] Frame #%d: zero-copy read complete\n", g_ipcFrameCount);
            }

            /* Send slot to renderer. Dispatches directly to render queue. */
            render_update(ipc->renderer, slot);
        } catch (...) {
            /* Catch any exception from ObjC operations (MetalTextureSlot, CVPixelBuffer,
               render_update dispatch). Log and exit the thread to prevent process crash. */
            fprintf(stderr, "[ipc] Read thread: uncaught exception, exiting\n");
            break;
        }
    }

done:
    fprintf(stderr, "[ipc] Read thread exiting. Total frames received: %d\n", g_ipcFrameCount);
    ipc->running = false;
    return nullptr;
}

extern "C" {

CaptureIPC* ipc_spawn_capture(const char* binary_path,
                               int width, int height, int fps,
                               void* renderer_ctx) {
    if (!binary_path || !renderer_ctx) {
        return nullptr;
    }

    auto* ipc = new CaptureIPC{};
    ipc->childPid = -1;
    ipc->readFd = -1;
    ipc->renderer = static_cast<RenderContext*>(renderer_ctx);
    ipc->width = width;
    ipc->height = height;
    ipc->running = false;

    /* Create a pipe for stdout communication. */
    int pipeFd[2];
    if (pipe(pipeFd) != 0) {
        fprintf(stderr, "[ipc] pipe() failed: %s\n", strerror(errno));
        delete ipc;
        return nullptr;
    }

    /* Fork the child process. */
    pid_t pid = fork();
    if (pid < 0) {
        fprintf(stderr, "[ipc] fork() failed: %s\n", strerror(errno));
        close(pipeFd[0]);
        close(pipeFd[1]);
        delete ipc;
        return nullptr;
    }

    if (pid == 0) {
        /* Child process — replace with elgato_capture. */
        close(pipeFd[0]);  // Close read end

        /* Redirect stdout to the pipe write end. */
        if (dup2(pipeFd[1], STDOUT_FILENO) != STDOUT_FILENO) {
            fprintf(stderr, "[capture] dup2() failed: %s\n", strerror(errno));
            _exit(1);
        }
        close(pipeFd[1]);  // Close original fd (dup2 created a copy)

        /* Build argument list. */
        char widthStr[16];
        char heightStr[16];
        char fpsStr[16];
        snprintf(widthStr, sizeof(widthStr), "%d", width);
        snprintf(heightStr, sizeof(heightStr), "%d", height);
        snprintf(fpsStr, sizeof(fpsStr), "%d", fps);

        const char* argv[] = {
            binary_path,
            "--width", widthStr,
            "--height", heightStr,
            "--fps", fpsStr,
            nullptr
        };

        /* Execute the capture binary. */
        execvp(binary_path, const_cast<char**>(argv));

        /* If execvp returns, it failed. */
        fprintf(stderr, "[capture] execvp(%s) failed: %s\n", binary_path, strerror(errno));
        _exit(1);
    }

    /* Parent process. */
    close(pipeFd[1]);  // Close write end — child owns it
    ipc->childPid = pid;
    ipc->readFd = pipeFd[0];

    /* Set the read end to non-blocking so we can close it cleanly. */
    int flags = fcntl(ipc->readFd, F_GETFL, 0);
    fcntl(ipc->readFd, F_SETFL, flags | O_NONBLOCK);

    /* Increase the pipe buffer size to reduce syscalls. Default is ~16KB on macOS.
       Each frame is ~3MB (1920x1080 NV12). A 3MB buffer holds exactly one frame,
       allowing the capture process to write a full frame without blocking. */
    #ifdef F_SETPIPE_SZ
    fcntl(ipc->readFd, F_SETPIPE_SZ, kPipeBufferSize);
    #endif

    /* Start the read thread. */
    ipc->running = true;
    if (pthread_create(&ipc->readThread, nullptr, readThreadFunc, ipc) != 0) {
        fprintf(stderr, "[ipc] pthread_create() failed: %s\n", strerror(errno));
        close(ipc->readFd);
        kill(pid, SIGTERM);
        waitpid(pid, nullptr, 0);
        delete ipc;
        return nullptr;
    }

    /* Do NOT detach the thread — we need to join it during shutdown.
       The thread will exit cleanly when the pipe is closed or running=false. */

    fprintf(stderr, "[ipc] Capture process spawned (PID %d)\n", pid);
    return ipc;
}

void ipc_stop_capture(CaptureIPC* ipc) {
    if (!ipc) return;

    if (ipc->childPid > 0) {
        fprintf(stderr, "[ipc] Sending SIGTERM to capture process (PID %d)...\n", ipc->childPid);
        kill(ipc->childPid, SIGTERM);

        /* Wait for the child to exit with a timeout. If the child doesn't exit
           within 5 seconds, escalate to SIGKILL. This prevents an infinite hang
           if the child is stuck (e.g., blocked in a syscall). */
        int status;
        int waited = 0;
        int killed = 0;
        const int timeoutSec = 5;
        while (waited < timeoutSec) {
            pid_t result = waitpid(ipc->childPid, &status, WNOHANG);
            if (result > 0) {
                /* Child exited cleanly. */
                fprintf(stderr, "[ipc] Capture process exited (status %d)\n", status);
                break;
            }
            if (result < 0) {
                if (errno == ECHILD) {
                    /* Child already gone. */
                    break;
                }
                /* Other error — unexpected. */
                fprintf(stderr, "[ipc] waitpid error: %s\n", strerror(errno));
                break;
            }
            /* result == 0: child still running. Wait a bit and retry. */
            usleep(100000); // 100ms
            waited++;
        }
        if (waited >= timeoutSec && !killed) {
            /* Timeout — force kill. */
            fprintf(stderr, "[ipc] Capture process did not exit in %ds, sending SIGKILL\n", timeoutSec);
            kill(ipc->childPid, SIGKILL);
            waited = 0;
            while (waited < timeoutSec) {
                pid_t result = waitpid(ipc->childPid, &status, WNOHANG);
                if (result > 0 || result < 0) break;
                usleep(100000);
                waited++;
            }
            fprintf(stderr, "[ipc] Capture process force-killed\n");
        }
        ipc->childPid = -1;
    }

    /* Close the read end — this will unblock the read thread if it's waiting
       on a read() call. The thread will see EOF (read returns 0) and exit. */
    if (ipc->readFd >= 0) {
        close(ipc->readFd);
        ipc->readFd = -1;
    }

    ipc->running = false;

    /* Join the read thread before deleting the IPC struct.
       The thread exits when the pipe is closed (EOF on read).
       Without this join, the thread may still be executing and
       accessing the ipc struct when we delete it — segfault. */
    if (ipc->readThread != 0) {
        pthread_join(ipc->readThread, nullptr);
        ipc->readThread = 0;
        fprintf(stderr, "[ipc] Read thread joined\n");
    }

    delete ipc;
    fprintf(stderr, "[ipc] IPC struct deleted\n");
}

} // extern "C"
