# The Video Rendering Shutdown Saga — Complete Post-Mortem

**Project:** elgato_monitor (Cocoa/Metal NV12 camera viewer)
**Date:** 2026-11-01
**Sessions:** 16–27

This document records the complete investigation and resolution of the SIGINT (Ctrl+C) shutdown issue. The shutdown signal chain had **three compounding bugs**, each hiding the others. Fixing any single one was insufficient — all three had to be fixed simultaneously.

---

## The Three Bugs

### Bug 1: Signal Interrupts the Cocoa Run Loop (SA_RESTART)

**Symptom:** After sending SIGINT to the process, the app continued running. Timer messages stopped appearing in logs. The run loop appeared frozen.

**Root cause:** `sigaction()` was called with `sa_flags = 0` (no `SA_RESTART`). On macOS, when a signal is delivered, any interrupted syscall (like `select()`, `poll()`, `kevent()`) returns `EINTR`. The Cocoa run loop internally uses `select()`/`poll()` to wait for events. When the signal interrupted this syscall, the run loop's internal wait returned with an error and never recovered. The timer stopped firing, so the shutdown flag was never checked.

**Why it was hard to find:** The signal handler itself was correct (atomic CAS only). The timer code was correct. The problem was that the signal delivery itself broke the run loop's internal mechanics. Without diagnostic logging, there was no evidence the signal was even received.

**Fix:** Changed `sa_flags` from `0` to `SA_RESTART` in `main.mm`:

```c
struct sigaction sa;
sa.sa_handler = signal_handler;
sigemptyset(&sa.sa_mask);
sa.sa_flags = SA_RESTART;  // CRITICAL: keep the run loop alive after signal
```

With `SA_RESTART`, the interrupted syscall is automatically restarted by the kernel after the signal handler returns. The run loop's `select()`/`poll()` transparently continues as if nothing happened.

**Key learning:** `SA_RESTART` is **mandatory** on macOS when using signals alongside any event loop (Cocoa run loop, libuv, epoll, etc.). Without it, the signal will break the event loop's internal syscalls.

---

### Bug 2: dispatch_sync Deadlock in render_stop()

**Symptom:** After the SA_RESTART fix, the timer fired and shutdown was triggered, but the app hung. The log showed "render_stop returned" but never showed "[NSApp stop:nil]".

**Root cause:** `render_stop()` was called from the timer callback (main thread) and used `dispatch_sync` on the serial render queue to drain pending work. If a `renderFrame` block was currently executing on the render queue, and that block's `completedHandler` dispatched back to the same queue via `dispatch_async`, the `dispatch_sync` would wait forever — the serial queue was blocked by the in-flight block and couldn't process the sync call.

The `dispatch_async` + semaphore variant also deadlocked for the same reason: the semaphore signal block couldn't execute because the queue was blocked by the in-flight render block whose `completedHandler` had already dispatched to the queue.

**Why it was hard to find:** The deadlock was intermittent — it only occurred when a render block happened to be executing at the moment the timer fired. In testing, it sometimes appeared to work, giving false confidence.

**Fix:** Removed the drain from `render_stop()` entirely. The timer's job is only to set the shutdown flag and stop the run loop. The actual queue drain happens in `render_destroy()`, which runs **after** `[NSApp run]` returns (i.e., after the run loop has already exited and no render blocks can fire).

**Key learning:** Never use `dispatch_sync` (or `dispatch_async` + semaphore) to drain a serial queue from a thread that might have in-flight work on that queue. The drain must happen from a context where the queue is guaranteed idle.

---

### Bug 3: [NSApp stop:nil] Does Not Work From Timer Callbacks

**Symptom:** After fixing the deadlock, `render_stop()` returned cleanly, `CFRunLoopStop` was called and returned, `[NSApp stop:nil]` was called and returned — but the app continued running. The run loop did not exit.

**Root cause:** Apple's documentation for `[NSApplication stop:]` explicitly states:

> "calling this method from a timer or run-loop observer routine wouldn't stop the run loop because they don't result in the posting of an NSEvent object."

The `stop:` method sets an internal flag that is only checked **after processing an NSEvent**. Timer callbacks do NOT post NSEvent objects — they are processed as timer sources, not event sources. Therefore the stop flag is never checked.

`CFRunLoopStop` also failed from timer callbacks: it sets a flag checked between run loop iterations, but the repeating timer re-fired before the check, re-entering the run loop.

**Approaches that failed:**
- `[NSApp stop:nil]` directly from timer — Apple docs say it won't work
- `CFRunLoopStop` from timer — timer re-fires before the check
- `CFRunLoopStop` + `[NSApp stop:nil]` from timer — both are no-ops from timer context
- `performSelectorOnMainThread:waitUntilDone:NO` — synchronous when already on main thread, same problem
- CFMachPort — API complexity, callback signature mismatches, bridging issues

**Fix:** Use `dispatch_async` to the main queue from the timer:

```objc
dispatch_async(dispatch_get_main_queue(), ^{
    NSApplication* nsApp = [NSApplication sharedApplication];
    [nsApp stop:nil];  // Works! Block is a real event source.
});
```

The main queue IS serviced by the Cocoa run loop (it's how Cocoa events are dispatched). The block is processed as a real event source, so `[NSApp stop:nil]` works correctly.

**Why `dispatch_async` to the main queue works but didn't work for rendering:** The earlier sessions (16-19) found that `dispatch_async` to the main queue didn't work for rendering. That was because the rendering code tried to dispatch **from the IPC read thread** (a pthread, not a GCD thread) to the main queue. In the multi-process context, the main queue wasn't being serviced from non-main threads. But the **timer** fires on the main thread, and `dispatch_async` to the main queue from the main thread creates a work item that the run loop's next iteration processes as a real event. The key difference: the timer runs on the main thread where the run loop IS active.

**Key learnings:**
- `[NSApp stop:nil]` ONLY works from event handlers (button clicks, menu items, etc.)
- It does NOT work from timer callbacks, run loop observers, or CFMachPort callbacks
- `dispatch_async` to the main queue creates a real event source that the run loop processes
- The main queue IS serviced by `[NSApp run]` — the earlier "dispatch_async doesn't work" finding was specific to dispatching from non-main threads in the multi-process context

---

## Final Working Signal Chain Architecture (Session 27)

```
SIGINT ──► GCD dispatch_source (main queue) ──► [NSApp terminate:nil]
SIGTERM ──► GCD dispatch_source (main queue) ──► [NSApp terminate:nil]
SIGHUP ───► GCD dispatch_source (main queue) ──► [NSApp terminate:nil]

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
                render_destroy() — full cleanup (see SHUTDOWN_PATH.md)
                return 0 — clean exit
```

---

## Key Design Decisions (Permanent)

1. **Use GCD `dispatch_source` for signals** — Apple's recommended approach. Creates a signal source on the main queue that fires as a real event source, so `[NSApp terminate:nil]` works correctly.

2. **`signal(SIG_IGN)` to suppress default behavior** — mandatory when using GCD dispatch sources, so the signal isn't consumed by the default Unix handler.

3. **`[NSApp terminate:nil]` is the correct shutdown method** — `stop:` only exits the run loop. `terminate:` triggers the full Cocoa shutdown sequence including `applicationWillTerminate`.

4. **`std::atomic` cannot be an ObjC `@property`** (not copyable) or `__weak` (MRC mode). Use raw ivar + accessor.

5. **`std::atomic` cannot be `#include`d in headers used by .mm files** (breaks compilation). Use `void*` in C API, cast internally.

6. **Never drain a serial dispatch queue from a context where work may be in-flight** on that queue (deadlock).

7. **`dispatch_async` to main queue + `terminate:` works from timer callbacks** — for the window-close path where signals aren't involved.

---

## Files Modified (Session 27)

- `src/app/main.mm` — GCD `dispatch_source` for signals, `signal(SIG_IGN)`, `[NSApp terminate:nil]`
- `src/render/renderer.mm` — `dispatch_async` + `[NSApp terminate:nil]` in keepAliveTick, diagnostic logging removed
- `include/render/renderer.h` — removed `render_set_signal_count_ptr`
- `docs/shutdown_cocoa_app.swift` — Apple's reference example (added)
- `docs/SHUTDOWN_PATH.md` — updated to reflect new architecture
- `docs/SHUTDOWN_SAGA.md` — added Session 27 resolution

---

## Timeline

| Session | What Happened |
|---------|--------------|
| 22 | Timer-based shutdown implemented. `[NSApp stop:nil]` called from timer. |
| 23 | SIGINT tested — nothing happened. |
| 24 | Clean shutdown without `_exit(0)` implemented. |
| 25 | `sigaction()` with `SA_RESTART` applied. Window close verified. SIGINT still pending. |
| 26 | **Bug hunt:** Added diagnostic logging. Found signal reached process (SA_RESTART worked). Found `dispatch_sync` deadlock in `render_stop()` (fixed by removing drain). Found `[NSApp stop:nil]` from timer is a no-op (Apple docs confirmed). Tried `CFRunLoopStop` — timer re-fires. Tried `performSelectorOnMainThread` — synchronous on main thread. **Final fix:** `dispatch_async` to main queue from timer. SIGINT verified working. |
| 27 | **Regression:** Session 26's `dispatch_async` + `stop:nil` fix stopped working. Rewrote with sigwait/signal_compat hybrid — also failed. Tested `CFRunLoopStop`, `performSelector:afterDelay:`, `dispatch_async` + `stop:nil` — all failed from timer callbacks. **Root cause:** Apple's `shutdown_cocoa_app.swift` example shows the correct approach: `dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL)` on the main queue, calling `[NSApp terminate:nil]`. Rewrote signal handling to use GCD dispatch sources. All four paths (SIGINT, SIGTERM, SIGHUP, Window X) verified working. |

---

## Session 27: The Final Fix

The Session 26 fix (`dispatch_async` + `[NSApp stop:nil]` from timer) appeared to work during that session but failed in Session 27 testing. A rewrite using sigwait/signal_compat hybrid also failed. Extensive testing showed that `[NSApp stop:nil]`, `CFRunLoopStop`, `performSelector:afterDelay:`, and `dispatch_async` all failed to stop the run loop from timer callbacks on this system.

The breakthrough came from Apple's own `shutdown_cocoa_app.swift` example, which uses a completely different approach:

1. **`signal(SIG_IGN)`** — suppress the default Unix kill behavior
2. **`dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL)`** on the main queue — creates a GCD signal source that fires as a real event source
3. **`[NSApp terminate:nil]`** — properly shuts down the Cocoa application (not just `stop:`)

The GCD dispatch source fires on the main queue as a real event source, so `[NSApp terminate:nil]` works correctly. For the window-close path (which doesn't use signals), the keep-alive timer uses `dispatch_async` + `[NSApp terminate:nil]`.

**Key insight:** `terminate:` is the correct Cocoa shutdown method. `stop:` only exits the run loop. The previous sessions were using `stop:` which doesn't trigger the full shutdown sequence.