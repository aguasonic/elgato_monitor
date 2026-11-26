# Graceful Shutdown Path

**Date:** 2026-11-01
**Status:** All four shutdown triggers (SIGINT, SIGTERM, SIGHUP, window close) work correctly via GCD dispatch_source and keep-alive timer.

---

## Unified Shutdown Architecture

Signal triggers (SIGINT, SIGTERM, SIGHUP) use GCD `dispatch_source` on the main queue.
Window close uses the keep-alive timer. Both paths call `[NSApp terminate:nil]`.

```
SIGINT (Ctrl+C) ──► GCD dispatch_source (main queue) ──► [NSApp terminate:nil]
SIGTERM ───────────► GCD dispatch_source (main queue) ──► [NSApp terminate:nil]
SIGHUP ────────────► GCD dispatch_source (main queue) ──► [NSApp terminate:nil]

Window X ──► windowWillClose: ──► ctx->shouldClose = true
                                ▼
              TimerTarget.keepAliveTick: (fires every 250ms on main thread)
              checks ctx->shouldClose
                                │
              If true:
                1. ctx->shutdownFlag = true
                2. render_stop() — releases timers, NO queue drain
                3. dispatch_async(main_queue, ^{
                     [NSApp terminate:nil];  // Real event source.
                   })
                                │
                                ▼
              NSApplication terminates — applicationWillTerminate fires
                                │
                                ▼
              main.mm shutdown sequence (after [NSApp run] returns):
                "Shutting down..."
                ipc_stop_capture() — SIGTERM child, join read thread
                render_destroy() — full cleanup (see below)
                return 0 — clean exit
```

---

## Signal Handler Design

**File:** `src/app/main.mm`

Uses Apple's recommended GCD `dispatch_source` pattern (from `shutdown_cocoa_app.swift`):

```cpp
static void install_signal_handlers() {
    auto setupSignal = [](int sig) -> dispatch_source_t {
        signal(sig, SIG_IGN);  // Suppress default Unix kill behavior

        dispatch_source_t source = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());

        dispatch_source_set_event_handler(source, ^{
            g_shutdownRequested.store(true, std::memory_order_release);
            NSApplication* nsApp = [NSApplication sharedApplication];
            [nsApp terminate:nil];  // Proper Cocoa shutdown.
        });

        dispatch_resume(source);
        return source;
    };

    g_sigintSource = setupSignal(SIGINT);
    g_sighupSource = setupSignal(SIGHUP);
    g_sigtermSource = setupSignal(SIGTERM);
}
```

Key design decisions:
- `signal(SIG_IGN)` suppresses the default Unix signal behavior (process termination)
- `dispatch_source_create` on the main queue fires the event handler as a **real event source**
- `[NSApp terminate:nil]` works correctly because the dispatch source is an event handler
- The capture child installs its own `sigaction` for SIGTERM after fork (overrides inherited SIG_IGN)

Signals handled: SIGINT, SIGHUP, SIGTERM.

---

## Window Close Design

**File:** `src/render/renderer.mm`, `WindowDelegate`

`windowWillClose:` sets `ctx->shouldClose = true`. No direct run loop manipulation. The keep-alive timer detects this flag on the next tick.

---

## Timer As Shutdown Gate (Window Close Path)

**File:** `src/render/renderer.mm`, `TimerTarget`

The keep-alive timer fires every 250ms on the main thread. It checks the window-close flag:

```objc
- (void)keepAliveTick:(NSTimer*)timer {
    bool signalShutdown = self.shutdownFlag && self.shutdownFlag->load(...);
    bool windowClose = self.ctx && self.ctx->shouldClose;
    if (signalShutdown || windowClose) {
        if (self.ctx) {
            self.ctx->shutdownFlag = true;
            render_stop(nullptr, self.ctx);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSApplication sharedApplication] terminate:nil];
        });
    }
}
```

Key design decisions:
- `shutdownFlag` property is a pointer to `g_shutdownRequested` in `main.mm` (passed via `render_set_shutdown_flag_ptr()`)
- `dispatch_async` to the main queue creates a **real event source** that `[NSApp terminate:nil]` can act on
- `terminate:` is used (not `stop:`) — `terminate:` properly shuts down the application, `stop:` only exits the run loop
- `stop:`, `CFRunLoopStop`, and direct `terminate:` all failed from timer callbacks — only `dispatch_async` + `terminate:` works

---

## render_stop()

**File:** `src/render/renderer.mm`

Called from the timer callback. Sets `shutdownFlag`, invalidates and releases the keep-alive timer and timer target. **Does NOT drain the render queue** — that would deadlock if a render block is in-flight (its `completedHandler` dispatches back to the same queue).

---

## render_destroy() — Full Cleanup Sequence

**File:** `src/render/renderer.mm`

Called from `main.mm` after `[NSApp run]` returns. The run loop is stopped, no timer is firing.

### Step 1: Set shutdown flag
```
ctx->shutdownFlag = true;
```
Informs any in-flight `renderFrame` blocks to bail out early.

### Step 2: First render queue drain
```
dispatch_async(renderQueue, ^{ dispatch_semaphore_signal(sem); });
dispatch_semaphore_wait(sem, timeout);
```
Waits for all pending `renderFrame` blocks to finish executing. Uses async+semaphore (not `dispatch_sync`) to avoid deadlock: if a `renderFrame` block's `completedHandler` has already dispatched back to the queue, a sync call would deadlock.

### Step 3: GPU fence
```
id<MTLCommandBuffer> fence = [commandQueue commandBuffer];
[fence commit];
[fence waitUntilCompleted];
```
Waits for all GPU command buffers to finish executing. **This is what triggers the `completedHandler` callbacks** — they fire synchronously during `waitUntilCompleted`. Each `completedHandler` dispatches back to the render queue via `dispatch_async(rq, ^{ ... })`.

### Step 4: Second render queue drain (CRITICAL)
```
dispatch_async(renderQueue, ^{ dispatch_semaphore_signal(sem2); });
dispatch_semaphore_wait(sem2, timeout);
```
**Added to fix the window-close SIGSEGV.** The `completedHandler` callbacks from Step 3 dispatched work back to the render queue during `waitUntilCompleted`. This second drain waits for those dispatched blocks to finish executing. Without it, the pool is destroyed and the queue is released while those blocks are still queued — causing a segfault when they fire on a freed queue.

### Step 5: Return pending slot to pool
```
MetalTextureSlot* oldSlot = ctx->nextSlot->exchange(nullptr);
if (oldSlot) [bufferPool enqueueSlot:oldSlot];
delete ctx->nextSlot;
```

### Step 6: Release timers and delegates
- Invalidate and release `keepAliveTimer` (if `render_stop` didn't already)
- Nil `window.delegate`
- Nil `windowDelegate.ctx`, then release `windowDelegate`
- Nil `timerTarget.ctx`, then release `timerTarget` (if `render_stop` didn't already)

### Step 7: Order window out
```
[ctx->window orderOut:nil];
```
Hides the window synchronously.

### Step 8: Nil commandQueue
```
ctx->commandQueue = nil;
```
Do not release — the `completedHandler` blocks retained references to objects held by the queue. The GPU fence ensures all handlers have fired. Niling breaks the reference without triggering a release cascade.

### Step 9: Destroy buffer pool
```
[ctx->bufferPool destroy];   // Sets _destroyed = true, clears arrays
[ctx->bufferPool release];   // Releases pool and all MetalTextureSlots
ctx->bufferPool = nil;
```
`destroy()` sets the atomic `_destroyed` flag before clearing arrays. Any late-arriving `completedHandler` checks `[pool isDestroyed]` and skips the enqueue.

### Step 10: Release remaining resources
- `CFRelease(textureCache)`
- `dispatch_release(renderQueue)` — safe now that the second drain completed
- Nil `window`, `view`, `metalLayer`, `device`, `defaultLibrary`, `pipelineState`
- `delete ctx`

---

## completedHandler Safety

**File:** `src/render/renderer.mm`, `renderFrame()`

The `completedHandler` block captures **only ObjC objects** (`pool`, `slot`) and the GCD queue (`rq`). It never captures `ctx` (raw C++ pointer).

```objc
ElgatoBufferPool* pool = ctx->bufferPool;
dispatch_queue_t rq = ctx->renderQueue;
[commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
    dispatch_async(rq, ^{
        if (![pool isDestroyed]) {
            [pool enqueueSlot:slot];
        }
    });
}];
```

The pool is retained by the block. The `isDestroyed` atomic flag (raw ivar, not `@property`) guards against late enqueues. The second drain in `render_destroy` ensures all these blocks have executed before the pool is destroyed.

---

## Key Design Decisions

1. **Use GCD `dispatch_source` for signals** — Apple's recommended approach (from `shutdown_cocoa_app.swift`). Creates a signal source on the main queue that fires as a real event source, so `[NSApp terminate:nil]` works correctly. Do NOT use `sigaction()` — the handler would run on the signal thread, not the main queue, and `[NSApp terminate:nil]` would fail.
2. **`signal(SIG_IGN)` to suppress default behavior** — mandatory when using GCD dispatch sources, so the signal isn't consumed by the default Unix handler. The capture child installs its own `sigaction` for SIGTERM after fork (overrides inherited SIG_IGN).
3. **`[NSApp terminate:nil]` is the correct shutdown method** — `terminate:` triggers the full Cocoa shutdown sequence including `applicationWillTerminate`. `stop:` only exits the run loop and does NOT trigger `applicationWillTerminate`.
4. **Signals and window close use separate paths** — signals fire directly through GCD dispatch sources on the main queue (bypassing the timer). Window close sets `ctx->shouldClose`, which is detected by the keep-alive timer on the next tick.
5. **`dispatch_async` to the main queue + `terminate:` works from timer callbacks** — required for the window-close path where signals aren't involved.
6. **`std::atomic` cannot be an ObjC `@property`** (not copyable) or `__weak` (MRC mode). Use raw ivar + accessor.
7. **`std::atomic` cannot be `#include`d in headers used by .mm files** (breaks compilation). Use `void*` in the C API, cast internally.
8. **Never drain a serial dispatch queue from a context where work may be in-flight** on that queue (deadlock).
9. **Two drains are required in `render_destroy`** — one before the GPU fence (for `renderFrame` blocks), one after (for `completedHandler` callbacks).
