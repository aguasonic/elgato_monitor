#import "render/renderer.h"
#include "config/constants.h"

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <dispatch/dispatch.h>
#include <format>
#include <string>

/* MetalTextureSlot — pairs a pre-allocated CVPixelBuffer with its pre-created
   Metal textures. The IOSurface backing is shared between the pixel buffer and
   the Metal textures, so writing NV12 data into the buffer is immediately visible
   to the GPU. Textures are created once at init and reused every frame, eliminating
   per-frame CVMetalTextureCacheCreateTextureFromImage calls (~1-2ms saved/frame).
   Mirrors the Glass player's RenderBuffer pattern (ViewLayer.swift line 96-101). */
@interface MetalTextureSlot : NSObject
@property (nonatomic) CVPixelBufferRef pixelBuffer;
@property (nonatomic, strong) id<MTLTexture> yTexture;      /* Pre-created Y plane texture (R8Unorm) */
@property (nonatomic, strong) id<MTLTexture> uvTexture;     /* Pre-created UV plane texture (RG8Unorm) */
- (instancetype)initWithPixelBuffer:(CVPixelBufferRef)buf
                        yTexture:(id<MTLTexture>)yTex
                       uvTexture:(id<MTLTexture>)uvTex;
@end

@implementation MetalTextureSlot

- (instancetype)initWithPixelBuffer:(CVPixelBufferRef)buf
                          yTexture:(id<MTLTexture>)yTex
                         uvTexture:(id<MTLTexture>)uvTex {
    self = [super init];
    if (self) {
        _pixelBuffer = CVPixelBufferRetain(buf);
        _yTexture = yTex;
        _uvTexture = uvTex;
    }
    return self;
}

- (void)dealloc {
    if (_pixelBuffer) {
        CVPixelBufferRelease(_pixelBuffer);
        _pixelBuffer = nullptr;
    }
    [super dealloc];
}

@end

/* ElgatoBufferPool — pre-allocates a fixed number of IOSurface-backed CVPixelBuffers
   with pre-created Metal textures. Buffers are allocated once at init and never
   released until pool destruction, eliminating per-frame allocation AND per-frame
   texture creation. Thread-safe: IPC thread dequeues, render queue enqueues after
   rendering. Named ElgatoBufferPool to avoid collision with system framework's
   PixelBufferPool class. */
@interface ElgatoBufferPool : NSObject {
    NSLock*               _lock;
    NSMutableArray*       _available;   /* Array of MetalTextureSlot */
    NSMutableArray*       _all;         /* Array of MetalTextureSlot */
    std::atomic<bool>     _destroyed;   /* Set true when pool is destroyed (raw ivar, not @property) */
}
- (instancetype)initWithWidth:(int)width height:(int)height poolSize:(int)count
                  textureCache:(CVMetalTextureCacheRef)cache device:(id<MTLDevice>)device;
- (MetalTextureSlot*)dequeue;
- (void)enqueueSlot:(MetalTextureSlot*)slot;
- (void)destroy;
- (bool)isDestroyed;
@end

@implementation ElgatoBufferPool

- (instancetype)initWithWidth:(int)width height:(int)height poolSize:(int)count
                  textureCache:(CVMetalTextureCacheRef)cache device:(id<MTLDevice>)device {
    self = [super init];
    if (self) {
        _destroyed = false;
        _lock = [[NSLock alloc] init];
        _available = [[NSMutableArray alloc] initWithCapacity:count];
        _all = [[NSMutableArray alloc] initWithCapacity:count];

        for (int i = 0; i < count; i++) {
            /* Create an NV12 pixel buffer with IOSurface backing. */
            CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
                kCFAllocatorDefault, 4,
                &kCFCopyStringDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks);

            int32_t pixFmt = (int32_t)kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
            int32_t w = width;
            int32_t h = height;

            CFDictionarySetValue(attrs, kCVPixelBufferPixelFormatTypeKey,
                CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixFmt));
            CFDictionarySetValue(attrs, kCVPixelBufferWidthKey,
                CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &w));
            CFDictionarySetValue(attrs, kCVPixelBufferHeightKey,
                CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &h));
            CFDictionarySetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey,
                (__bridge id)[NSDictionary dictionary]);

            CVPixelBufferRef pixelBuffer = nullptr;
            CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                                   kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                   attrs, &pixelBuffer);
            CFRelease(attrs);

            if (status != kCVReturnSuccess || !pixelBuffer) {
                fprintf(stderr, "ElgatoBufferPool: failed to create buffer %d/%d\n", i, count);
                continue;
            }

            /* Pre-create Metal textures from the IOSurface-backed pixel buffer.
               These textures wrap the same IOSurface memory — writing NV12 data
               into the pixel buffer is immediately visible to the GPU. Created
               once here, reused every frame. Mirrors Glass player's IOSurface
               texture pre-creation (ViewLayer.swift line 560-585). */
            size_t yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0);
            size_t yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);

            CVMetalTextureRef yTextureRef = nullptr;
            OSStatus yStatus = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nullptr,
                MTLPixelFormatR8Unorm, yWidth, yHeight, 0, &yTextureRef);

            size_t uvWidth = yWidth / 2;
            size_t uvHeight = yHeight / 2;
            CVMetalTextureRef uvTextureRef = nullptr;
            OSStatus uvStatus = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pixelBuffer, nullptr,
                MTLPixelFormatRG8Unorm, uvWidth, uvHeight, 1, &uvTextureRef);

            if (yStatus != kCVReturnSuccess || uvStatus != kCVReturnSuccess ||
                !yTextureRef || !uvTextureRef) {
                fprintf(stderr, "ElgatoBufferPool: texture creation failed for buffer %d/%d (y=%d, uv=%d)\n",
                        i, count, (int)yStatus, (int)uvStatus);
                if (yTextureRef) CFRelease(yTextureRef);
                if (uvTextureRef) CFRelease(uvTextureRef);
                CVPixelBufferRelease(pixelBuffer);
                continue;
            }

            id<MTLTexture> yMTL = CVMetalTextureGetTexture(yTextureRef);
            id<MTLTexture> uvMTL = CVMetalTextureGetTexture(uvTextureRef);
            CFRelease(yTextureRef);
            CFRelease(uvTextureRef);

            if (!yMTL || !uvMTL) {
                fprintf(stderr, "ElgatoBufferPool: Metal texture is null for buffer %d/%d\n", i, count);
                CVPixelBufferRelease(pixelBuffer);
                continue;
            }

            MetalTextureSlot* slot = [[MetalTextureSlot alloc]
                initWithPixelBuffer:pixelBuffer yTexture:yMTL uvTexture:uvMTL];
            [_available addObject:slot];
            [_all addObject:slot];
        }
        fprintf(stderr, "ElgatoBufferPool: created %d/%d buffers with pre-created textures\n",
                (int)_available.count, count);
    }
    return self;
}

- (MetalTextureSlot*)dequeue {
    [_lock lock];
    MetalTextureSlot* slot = nil;
    if (_available.count > 0) {
        slot = [_available firstObject];
        [_available removeObjectAtIndex:0];
    }
    [_lock unlock];
    return slot;
}

- (void)enqueueSlot:(MetalTextureSlot*)slot {
    if (!slot) return;
    [_lock lock];
    [_available addObject:slot];
    [_lock unlock];
}

- (void)destroy {
    /* Mark as destroyed BEFORE clearing arrays. The completedHandler blocks
       check this flag (via the pool pointer) to decide whether to enqueue.
       This is an MRC-compatible alternative to __weak — the pool is retained
       by the block, but we check the atomic flag before accessing internal state. */
    _destroyed.store(true, std::memory_order_release);

    /* Now clear the arrays. The atomic flag above ensures any in-flight
       completedHandler blocks will see destroyed=true and skip the enqueue. */
    [_lock lock];
    for (MetalTextureSlot* slot in _all) {
        /* Textures are released by the NSObject dealloc automatically.
           Pixel buffer is released by MetalTextureSlot dealloc. */
    }
    [_all removeAllObjects];
    [_available removeAllObjects];
    [_lock unlock];
}

- (bool)isDestroyed {
    return _destroyed.load(std::memory_order_acquire);
}

@end

/* Renderer context — NSView + CAMetalLayer Metal renderer for NV12 display.
   Follows the IINA/Glass-player pattern:
   - Plain NSView hosting a CAMetalLayer (layer set before wantsLayer)
   - IPC thread dispatches render work directly to a serial render queue
   - Pre-created Metal textures from pooled IOSurface buffers (zero texture creation)
   - Manual nextDrawable/present bypasses MTKView's broken mechanism */
struct RenderContext {
    NSView*            view;           /* Plain NSView hosting the Metal layer */
    CAMetalLayer*      metalLayer;     /* CAMetalLayer for Metal rendering */
    NSWindow*          window;
    id<MTLDevice>      device;
    id<MTLCommandQueue> commandQueue;
    id<MTLLibrary>     defaultLibrary;
    id<MTLRenderPipelineState> pipelineState;
    CVMetalTextureCacheRef textureCache;
    int                width;
    int                height;
    bool               shouldClose;      /* set by window close button */
    bool               shutdownFlag;     /* set by render_stop() from signal handler */
    id                 windowDelegate;   /* WindowDelegate, kept as id */
    id                 timerTarget;      /* TimerTarget for keep-alive NSTimer (with shutdown check) */
    id                 keepAliveTimer;   /* NSTimer to keep [NSApp run] alive */
    ElgatoBufferPool*  bufferPool;       /* Ring buffer pool: pixel buffers + pre-created textures */
    std::atomic<MetalTextureSlot*>* nextSlot;  /* Atomic slot pointer for thread-safe swap */
    std::atomic<bool>  renderPending;    /* true when a render dispatch is pending on the queue */
    dispatch_queue_t     renderQueue;    /* Serial queue for Metal rendering (Glass player pattern) */
    dispatch_group_t     renderGroup;    /* Tracks in-flight render work for reliable shutdown */
};

/* Timer target — provides a no-op selector for the keep-alive NSTimer.
   Using target/selector instead of block-based timer avoids manual-RC crashes.
   The shutdownFlag is a reference to g_shutdownRequested in main.mm, set by
   the signal handler (which only does an atomic CAS — no function calls). */
@interface TimerTarget : NSObject
@property (nonatomic, assign) RenderContext* ctx;
@property (nonatomic, assign) std::atomic<bool>* shutdownFlag;  /* Pointer to g_shutdownRequested */
@end

/* Forward declarations for static globals defined later in the file.
   These pointers are set from main.mm and used by the TimerTarget. */
extern "C" {
    /* Forward references — actual definitions are below, after the shader source. */
}

@implementation TimerTarget

- (void)keepAliveTick:(NSTimer*)timer {
    (void)timer;
    @try {
        /* Single shutdown gate: check both the signal flag (SIGINT/SIGTERM/SIGHUP)
           and the window-close flag. Whichever triggered first wins. The timer is
           the only code path that exits the run loop. */
        bool signalShutdown = self.shutdownFlag && self.shutdownFlag->load(std::memory_order_acquire);
        bool windowClose = self.ctx && self.ctx->shouldClose;
        if (signalShutdown || windowClose) {
            if (self.ctx) {
                self.ctx->shutdownFlag = true;
                render_stop(nullptr, self.ctx);
            }
            /* Timer callbacks don't post NSEvent objects, so [NSApp stop:nil] and
               CFRunLoopStop don't work from here. Use dispatch_async to the main
               queue to create a real event source, then call [NSApp terminate:nil]
               to properly shut down the application. terminate: triggers
               applicationWillTerminate and exits the run loop cleanly. */
            dispatch_async(dispatch_get_main_queue(), ^{
                NSApplication* nsApp = [NSApplication sharedApplication];
                [nsApp terminate:nil];
            });
        }
    } @catch (NSException *ex) {
        fprintf(stderr, "keepAliveTick: exception: %s — %s\n",
                [[ex name] UTF8String], [[ex reason] UTF8String]);
    }
}

@end

/* Window delegate — handles the close button. */
@interface WindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) RenderContext* ctx;
@end

@implementation WindowDelegate

- (void)windowWillClose:(NSNotification*)notification {
    @try {
        if (self.ctx) {
            /* Set the shouldClose flag. The keep-alive timer checks this flag
               (alongside the signal flag) and handles the run loop exit via
               dispatch_async + [NSApp stop:nil]. No direct run loop manipulation
               needed here — the timer is the single shutdown path. */
            self.ctx->shouldClose = true;
        }
    } @catch (NSException *ex) {
        fprintf(stderr, "windowWillClose: exception: %s — %s\n",
                [[ex name] UTF8String], [[ex reason] UTF8String]);
    }
}

@end

/* Metal shader source — NV12 to BGRA blit (two-plane: Y + UV).
   Coefficients come from named constants in config/constants.h.
   Lazy-initialized to avoid static init order issues in test environments. */
static std::string getShaderSource() {
    /* Use placeholder tokens that won't conflict with Metal syntax,
       then replace them with the actual values from our named constants. */
    static std::string source = []() {
        std::string s = R"shader(
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut vertex_func(uint vertexID [[vertex_id]]) {
    float4 positions[6] = {
        float4(-1.0f, -1.0f, 0.0f, 1.0f),
        float4( 1.0f, -1.0f, 0.0f, 1.0f),
        float4(-1.0f,  1.0f, 0.0f, 1.0f),
        float4( 1.0f, -1.0f, 0.0f, 1.0f),
        float4( 1.0f,  1.0f, 0.0f, 1.0f),
        float4(-1.0f,  1.0f, 0.0f, 1.0f),
    };
    float2 uvs[6] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 1.0f),
        float2(1.0f, 0.0f),
        float2(0.0f, 0.0f),
    };
    VertexOut out;
    out.position = positions[vertexID];
    out.uv = uvs[vertexID];
    return out;
}

fragment float4 fragment_func_nv12(VertexOut in [[stage_in]],
                                   texture2d<float> yTex [[texture(0)]],
                                   texture2d<float> uvTex [[texture(1)]]) {
    constexpr sampler texSampler(mag_filter::linear, min_filter::linear);

    float y = yTex.sample(texSampler, in.uv).r;
    float2 uv = uvTex.sample(texSampler, in.uv).rg;

    /* !!! DO NOT CHANGE THIS CODE — verified working in Session 18 !!!
       NV12 interleaved plane is CbCr (U,V) order, but the Elgato Facecam 4K
       outputs with channels swapped: R channel contains Cr (red-difference, V)
       and G channel contains Cb (blue-difference, U). The camera outputs
       full-range data (Y 0-255, UV 0-255). Texture values are [0.0, 1.0] directly.
       Subtract __UV_CENTER__ to center UV around zero. */
    float yf = y;
    float u = uv.y - __UV_CENTER__;  /* G channel is Cb (blue-difference) */
    float v = uv.x - __UV_CENTER__;  /* R channel is Cr (red-difference) */

    /* !!! DO NOT CHANGE THIS CODE — verified working in Session 18 !!!
       Full-range BT.709 Y'CbCr to RGB conversion matrix. */
    float r = yf + __BT709_R__ * v;
    float g = yf - __BT709_G_Cr__ * v - __BT709_G_Cb__ * u;
    float b = yf + __BT709_B__ * u;

    return float4(b, g, r, 1.0f);
}
)shader";
        /* Replace placeholder tokens with values from named constants. */
        std::string uvCenter = std::format("{:.10g}f", kUvCenterOffset);
        std::string btR = std::format("{:.10g}f", kBT709_R_Cr);
        std::string btGCb = std::format("{:.10g}f", kBT709_G_Cb);
        std::string btGCr = std::format("{:.10g}f", kBT709_G_Cr);
        std::string btB = std::format("{:.10g}f", kBT709_B_Cb);

        size_t pos;
        while ((pos = s.find("__UV_CENTER__")) != std::string::npos)
            s.replace(pos, 13, uvCenter);
        while ((pos = s.find("__BT709_R__")) != std::string::npos)
            s.replace(pos, 11, btR);
        while ((pos = s.find("__BT709_G_Cr__")) != std::string::npos)
            s.replace(pos, 14, btGCr);
        while ((pos = s.find("__BT709_G_Cb__")) != std::string::npos)
            s.replace(pos, 14, btGCb);
        while ((pos = s.find("__BT709_B__")) != std::string::npos)
            s.replace(pos, 11, btB);
        return s;
    }();
    return source;
}

/* Frame counter and drawable miss tracking. */
static int g_frameCount = 0;
static int g_drawableMissCount = 0;

/* Pointer to the global shutdown flag in main.mm (g_shutdownRequested).
   Set by render_set_shutdown_flag_ptr() during init. The signal handler
   sets this atomic (CAS only, no function calls). The keep-alive timer
   checks it to trigger shutdown. */
static std::atomic<bool>* g_shutdownFlagRef = nullptr;


/* renderFrame — called on the renderQueue (serial dispatch queue).
   Uses pre-created Metal textures from the MetalTextureSlot, eliminating
   per-frame texture creation. Mirrors Glass player's renderFrame pattern
   (ViewLayer.swift line 741-788). The group parameter is captured from
   enqueue_frame's dispatch_group_enter; it must be left on ALL exit paths
   to avoid deadlocking render_destroy's dispatch_group_wait.
   The entire function is wrapped in @try/@catch because all Metal/ObjC calls
   can throw. An uncaught exception on this queue would crash the process. */
static void renderFrame(RenderContext* ctx, dispatch_group_t group) {
    @try {
        /* Clear the pending flag so the IPC thread can dispatch the next frame.
           Do this FIRST so the queue isn't blocked while we render. */
        ctx->renderPending.store(false);

        if (!ctx || ctx->shouldClose || ctx->shutdownFlag) {
            if (group) dispatch_group_leave(group);
            return;
        }
        if (!ctx->metalLayer || !ctx->commandQueue || !ctx->pipelineState) {
            if (group) dispatch_group_leave(group);
            return;
        }

        /* Atomically consume the latest slot from the IPC thread. */
        MetalTextureSlot* slot = ctx->nextSlot->exchange(nullptr);
        if (!slot) {
            if (group) dispatch_group_leave(group);
            return;  /* No new frame */
        }

        /* Get the next drawable from the CAMetalLayer.
           Called on the render queue (not main thread) — CAMetalLayer.nextDrawable
           is thread-safe. Glass player does the same (ViewLayer.swift line 865). */
        id<CAMetalDrawable> drawable = [ctx->metalLayer nextDrawable];
        if (!drawable) {
            g_drawableMissCount++;
            if (g_drawableMissCount <= kInitialMissLogCount || g_drawableMissCount % kLogIntervalFrames == 0) {
                fprintf(stderr, "renderFrame: nextDrawable returned nil (miss #%d)\n", g_drawableMissCount);
            }
            [ctx->bufferPool enqueueSlot:slot];
            if (group) dispatch_group_leave(group);
            return;
        }
        g_drawableMissCount = 0;  /* Reset on success */

        /* Use pre-created Metal textures from the slot — zero texture creation overhead.
           The textures wrap the IOSurface memory that the IPC thread filled with NV12 data. */
        id<MTLTexture> yMTL = slot.yTexture;
        id<MTLTexture> uvMTL = slot.uvTexture;

        /* Create command buffer and render pass. Reuse a pre-allocated descriptor.
           Only the drawable.texture changes per frame. */
        id<MTLCommandBuffer> commandBuffer = [ctx->commandQueue commandBuffer];
        MTLRenderPassDescriptor* renderPassDescriptor = [[MTLRenderPassDescriptor alloc] init];
        renderPassDescriptor.colorAttachments[0].texture = drawable.texture;
        renderPassDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
        renderPassDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);

        id<MTLRenderCommandEncoder> renderEncoder =
            [commandBuffer renderCommandEncoderWithDescriptor:renderPassDescriptor];

        [renderEncoder setRenderPipelineState:ctx->pipelineState];
        [renderEncoder setFragmentTexture:yMTL atIndex:0];
        [renderEncoder setFragmentTexture:uvMTL atIndex:1];
        [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        [renderEncoder endEncoding];

        /* Present the drawable. */
        [commandBuffer presentDrawable:drawable];

        /* Return the slot to the pool after the command buffer completes, so the
           IPC thread can reuse the buffer for the next frame.
           CRITICAL: The outer block must NOT capture `ctx` (raw C++ pointer).
           The commandQueue retains this block; when the @autoreleasepool drains on
           exit, it releases the commandQueue, which deallocates the block — if the
           block captured ctx, it would access freed memory and segfault.
           Instead, capture only ObjC objects (pool, slot) and the GCD queue.
           The pool has an atomic `destroyed` flag checked before enqueue.
           Note: we cannot use __weak (MRC mode), so the block retains the pool.
           This is safe because render_destroy drains the render queue and destroys
           the pool before the @autoreleasepool drains. */
        ElgatoBufferPool* pool = ctx->bufferPool;
        dispatch_queue_t rq = ctx->renderQueue;
        [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull buf) {
            (void)buf;
            @try {
                /* Inner block on the render queue. Captures ObjC objects (pool, slot)
                   and the GCD queue (rq). No raw C++ pointers. */
                dispatch_async(rq, ^{
                    @try {
                        if (![pool isDestroyed]) {
                            [pool enqueueSlot:slot];
                        }
                        /* Leave the group to signal this frame's lifecycle is complete.
                           This unblocks render_destroy's dispatch_group_wait. */
                        if (group) {
                            dispatch_group_leave(group);
                        }
                    } @catch (NSException *ex) {
                        fprintf(stderr, "renderFrame completedHandler inner: exception: %s — %s\n",
                                [[ex name] UTF8String], [[ex reason] UTF8String]);
                        /* CRITICAL: must leave group even on exception */
                        if (group) dispatch_group_leave(group);
                    }
                });
            } @catch (NSException *ex) {
                fprintf(stderr, "renderFrame completedHandler outer: exception: %s — %s\n",
                        [[ex name] UTF8String], [[ex reason] UTF8String]);
            }
        }];

        [commandBuffer commit];

        g_frameCount++;
        if (g_frameCount <= kInitialMissLogCount || g_frameCount % kLogIntervalFrames == 0) {
            fprintf(stderr, "renderFrame: frame #%d rendered\n", g_frameCount);
        }
    } @catch (NSException *ex) {
        fprintf(stderr, "renderFrame: exception: %s — %s\n",
                [[ex name] UTF8String], [[ex reason] UTF8String]);
        /* CRITICAL: must leave group on exception to avoid deadlocking render_destroy */
        if (group) dispatch_group_leave(group);
    }
}

/* Enqueue a frame for rendering. Called from the IPC read thread.
   Atomically swaps the new slot pointer. Any previously unrendered slot
   is returned to the pool for reuse. Directly dispatches renderFrame to
   the serial render queue (Glass player pattern) — no timer polling needed.
   The slot is owned by the pool — no retain/release here. */
static void enqueue_frame(RenderContext* ctx, MetalTextureSlot* slot) {
    if (!ctx || !slot) {
        if (slot && ctx->bufferPool) {
            [ctx->bufferPool enqueueSlot:slot];
        }
        return;
    }

    /* Atomically swap in the new slot. If a previous frame hasn't been
       rendered yet, return it to the pool — we only display the latest. */
    MetalTextureSlot* oldSlot = ctx->nextSlot->exchange(slot);
    if (oldSlot) {
        [ctx->bufferPool enqueueSlot:oldSlot];
    }

    /* Only dispatch to the render queue if no render is already pending.
       This prevents flooding the serial queue with redundant dispatches.
       The atomic swap above ensures we always have the latest frame.
       renderFrame clears the flag at the start, allowing the next dispatch.
       At 30fps on a machine with 40 GPU cores, each frame renders in a
       few milliseconds — no timer pacing needed. */
    bool wasPending = ctx->renderPending.exchange(true);
    if (!wasPending && ctx->renderQueue) {
        /* Enter the group BEFORE dispatching. The matching leave happens in
           renderFrame (on early returns) or in the completedHandler's inner block
           (on the normal path). This ensures render_destroy waits for the entire
           frame lifecycle — no timeout guessing. */
        dispatch_group_enter(ctx->renderGroup);
        dispatch_group_t group = ctx->renderGroup;
        dispatch_async(ctx->renderQueue, ^{
            renderFrame(ctx, group);
        });
    }
}

extern "C" {

/* Dequeue a slot from the pool for the IPC thread to fill with data.
   Returns the MetalTextureSlot containing both the pixel buffer and pre-created
   Metal textures. Returns nullptr if the pool is exhausted (caller should drop
   the frame). */
MetalTextureSlot* render_dequeue_buffer(RenderContext* ctx) {
    if (!ctx || !ctx->bufferPool) return nullptr;
    return [ctx->bufferPool dequeue];
}

/* Return a slot to the pool after rendering. */
void render_enqueue_buffer(RenderContext* ctx, MetalTextureSlot* slot) {
    if (!ctx || !ctx->bufferPool || !slot) return;
    [ctx->bufferPool enqueueSlot:slot];
}

/* Get the CVPixelBufferRef from a slot. Used by the IPC layer to access
   the pixel buffer for writing NV12 data. */
CVPixelBufferRef render_slot_pixel_buffer(MetalTextureSlot* slot) {
    if (!slot) return nullptr;
    return slot.pixelBuffer;
}

RenderContext* render_init(const char* title, int width, int height) {
    auto* ctx = new RenderContext{};
    ctx->width = width;
    ctx->height = height;
    ctx->shouldClose = false;
    ctx->shutdownFlag = false;
    ctx->textureCache = nullptr;
    ctx->timerTarget = nil;
    ctx->keepAliveTimer = nil;
    ctx->bufferPool = nil;
    ctx->nextSlot = new std::atomic<MetalTextureSlot*>(nullptr);
    ctx->renderPending = false;
    ctx->renderQueue = nullptr;
    ctx->renderGroup = nullptr;

    /* Get default Metal device. */
    ctx->device = MTLCreateSystemDefaultDevice();
    if (!ctx->device) {
        fprintf(stderr, "Metal device not available.\n");
        delete ctx->nextSlot;
        delete ctx;
        return nullptr;
    }

    /* Create command queue. */
    ctx->commandQueue = [ctx->device newCommandQueue];
    if (!ctx->commandQueue) {
        fprintf(stderr, "Failed to create Metal command queue.\n");
        delete ctx->nextSlot;
        delete ctx;
        return nullptr;
    }

    /* Compile shader library. */
    NSError* compileError = nil;
    ctx->defaultLibrary = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:getShaderSource().c_str()]
                                                      options:nil
                                                       error:&compileError];
    if (!ctx->defaultLibrary) {
        fprintf(stderr, "Failed to compile Metal shader.\n");
        if (compileError) {
            fprintf(stderr, "  Metal compiler error: %s\n", [compileError.localizedDescription UTF8String]);
            if (compileError.userInfo) {
                fprintf(stderr, "  Info: %s\n", [compileError.userInfo.description UTF8String]);
            }
        }
        delete ctx->nextSlot;
        delete ctx;
        return nullptr;
    }

    /* Create render pipeline state. */
    id<MTLFunction> vertexFunc = [ctx->defaultLibrary newFunctionWithName:@"vertex_func"];
    id<MTLFunction> fragmentFunc = [ctx->defaultLibrary newFunctionWithName:@"fragment_func_nv12"];

    MTLRenderPipelineDescriptor* pipelineDesc = [[MTLRenderPipelineDescriptor alloc] init];
    pipelineDesc.vertexFunction = vertexFunc;
    pipelineDesc.fragmentFunction = fragmentFunc;
    pipelineDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

    ctx->pipelineState = [ctx->device newRenderPipelineStateWithDescriptor:pipelineDesc
                                                                      error:nil];
    if (!ctx->pipelineState) {
        fprintf(stderr, "Failed to create render pipeline state.\n");
        delete ctx->nextSlot;
        delete ctx;
        return nullptr;
    }

    /* Create Metal texture cache. */
    OSStatus status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr,
                                                  ctx->device, nullptr,
                                                  &ctx->textureCache);
    if (status != kCVReturnSuccess) {
        fprintf(stderr, "Failed to create Metal texture cache: %d\n", (int)status);
        delete ctx->nextSlot;
        delete ctx;
        return nullptr;
    }

    /* Create the buffer pool with pre-created Metal textures.
       Pool size of kBufferPoolSize provides headroom for the direct-dispatch pipeline:
       IPC thread fills one buffer while the render queue processes another,
       with spares for transient GPU stalls. ~24MB total memory cost. */
    ctx->bufferPool = [[ElgatoBufferPool alloc] initWithWidth:width
                                                        height:height
                                                      poolSize:kBufferPoolSize
                                                  textureCache:ctx->textureCache
                                                        device:ctx->device];

    /* Create a plain NSView hosting a CAMetalLayer (IINA pattern).
       Set layer BEFORE wantsLayer to make this a layer-hosting view
       where we own the layer, not AppKit. */
    NSRect frame = NSMakeRect(0, 0, width, height);
    NSView* view = [[NSView alloc] initWithFrame:frame];

    /* Create and configure the CAMetalLayer. Use alloc/init instead of
       [CAMetalLayer layer] to avoid the autorelease — the autoreleased reference
       would live in main's @autoreleasepool and outlive our destroy sequence,
       causing a double-release crash when the pool drains after render_destroy. */
    CAMetalLayer* metalLayer = [[CAMetalLayer alloc] init];
    metalLayer.device = ctx->device;
    metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    metalLayer.framebufferOnly = NO;
    metalLayer.drawsAsynchronously = YES;
    /* Allow nextDrawable to timeout instead of blocking the render queue. */
    metalLayer.allowsNextDrawableTimeout = YES;
    /* Set drawable pool to kMaxDrawableCount (max allowed by system) so there's always
       a drawable available for in-flight frames. Default is 2. */
    metalLayer.maximumDrawableCount = kMaxDrawableCount;

    /* IINA pattern: set layer BEFORE wantsLayer. */
    view.layer = metalLayer;
    view.wantsLayer = YES;

    ctx->view = view;
    ctx->metalLayer = metalLayer;

    /* Create a dedicated serial queue for Metal rendering (Glass player pattern).
       All nextDrawable/present/texture creation happens here so blocking calls
       don't stall the main thread/run loop. Created after Metal init succeeds
       to avoid leaks on failure paths. */
    dispatch_queue_attr_t queueAttr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    ctx->renderQueue = dispatch_queue_create("com.elgato.metal-render", queueAttr);

    /* Create a dispatch group to track in-flight render work. This enables
       reliable shutdown: wait until all in-flight frames (including completedHandler
       callbacks) have finished, with no timeout guessing. */
    ctx->renderGroup = dispatch_group_create();

    /* Create Cocoa window with NSView as content. */
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                               NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    NSWindow* window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [window setContentView:view];

    /* Set up window delegate for close button handling. */
    WindowDelegate* delegate = [[WindowDelegate alloc] init];
    delegate.ctx = ctx;
    ctx->windowDelegate = delegate;
    [window setDelegate:delegate];

    NSString* nsTitle = [NSString stringWithUTF8String:title];
    [window setTitle:nsTitle];
    [window center];
    [window makeKeyAndOrderFront:nil];
    [window setAcceptsMouseMovedEvents:YES];

    ctx->window = window;

    return ctx;
}

/* Public API: render an NV12 frame. The slot must come from render_dequeue_buffer()
   and is owned by the pool — do NOT release it after calling this function.
   Dispatches rendering directly to the render queue (Glass player pattern). */
void render_update(RenderContext* ctx, MetalTextureSlot* slot) {
    if (!ctx || !slot) {
        if (slot && ctx->bufferPool) {
            [ctx->bufferPool enqueueSlot:slot];
        }
        return;
    }
    enqueue_frame(ctx, slot);
}

void render_start(void* app, RenderContext* ctx) {
    if (!ctx || !app) {
        fprintf(stderr, "render_start: skipped (ctx=%p, app=%p)\n", (void*)ctx, app);
        return;
    }

    ctx->shutdownFlag = false;

    /* Use [NSApp run] to drive the event loop. The keep-alive timer prevents
       [NSApp run] from exiting prematurely and checks the shutdown flag each
       tick to trigger a clean exit on the main thread. */
    NSRunLoop* runLoop = [NSRunLoop currentRunLoop];
    NSApplication* nsApp = (NSApplication*)app;

    /* Create a TimerTarget that checks shutdownFlag and triggers shutdown.
       When the signal handler sets the flag, the timer detects it and uses
       dispatch_async to the main queue to call [NSApp stop:nil]. The main
       queue IS serviced by the run loop (it's how Cocoa events are dispatched),
       so the block will be processed as a real event source. */
    TimerTarget* timerTarget = [[TimerTarget alloc] init];
    timerTarget.ctx = ctx;
    timerTarget.shutdownFlag = g_shutdownFlagRef;
    ctx->timerTarget = timerTarget;

    ctx->keepAliveTimer = [NSTimer timerWithTimeInterval:kKeepAliveInterval
        target:timerTarget
        selector:@selector(keepAliveTick:)
        userInfo:nil
        repeats:YES];
    [runLoop addTimer:ctx->keepAliveTimer forMode:NSDefaultRunLoopMode];
    [runLoop addTimer:ctx->keepAliveTimer forMode:NSRunLoopCommonModes];

    /* No render timer needed — IPC thread dispatches directly to the render
       queue when frames arrive (Glass player pattern). The render queue is
       serviced by libdispatch worker threads, not the main run loop. */

    fprintf(stderr, "render_start: entering [NSApp run]\n");

    [nsApp run];

    fprintf(stderr, "render_start: [NSApp run] returned\n");
}

void render_stop(void* app, RenderContext* ctx) {
    if (!ctx) return;

    /* Set the shutdown flag. */
    ctx->shutdownFlag = true;

    /* Invalidate the keep-alive timer and release it. */
    if (ctx->keepAliveTimer) {
        [(NSTimer*)ctx->keepAliveTimer invalidate];
        [ctx->keepAliveTimer release];
        ctx->keepAliveTimer = nil;
    }

    /* Release the timer target. */
    if (ctx->timerTarget) {
        [ctx->timerTarget release];
        ctx->timerTarget = nil;
    }
}

/* Store a pointer to the global shutdown flag (g_shutdownRequested in main.mm)
   so the keep-alive timer can check it. Called from main.mm after render_init,
   before render_start. The signal handler sets this atomic (CAS only, no
   function calls). The timer detects it and triggers the full shutdown. */
void render_set_shutdown_flag_ptr(void* flag) {
    g_shutdownFlagRef = static_cast<std::atomic<bool>*>(flag);
}


void render_destroy(RenderContext* ctx) {
    if (!ctx) return;
    fprintf(stderr, "render_destroy: start\n");

    @try {
        /* Set shutdown flag so any in-flight completed handlers skip pool access. */
        ctx->shutdownFlag = true;

        /* Wait for all in-flight render work to complete using a dispatch group.
           Each frame lifecycle (enqueue → render → GPU → completedHandler → pool return)
           is tracked with a group enter/leave pair. The group wait blocks until
           every in-flight frame has fully completed. A 10-second safety timeout
           prevents an infinite hang if an enter/leave pair is unbalanced. */
        if (ctx->renderGroup) {
            fprintf(stderr, "render_destroy: group wait...\n");
            long result = dispatch_group_wait(ctx->renderGroup,
                dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
            if (result != 0)
                fprintf(stderr, "render_destroy: group wait TIMED OUT\n");
            fprintf(stderr, "render_destroy: group wait done\n");
        }

        /* Wait for all GPU command buffers to finish. The group wait above ensures
           all renderFrame blocks have committed their command buffers. The GPU fence
           is a final safety net — it blocks until the GPU has physically finished. */
        if (ctx->commandQueue) {
            fprintf(stderr, "render_destroy: fence...\n");
            id<MTLCommandBuffer> fence = [ctx->commandQueue commandBuffer];
            if (fence) {
                [fence commit];
                [fence waitUntilCompleted];
            }
            fprintf(stderr, "render_destroy: fence done\n");
        }

        /* Return any pending slot in the atomic pointer to the pool. */
        if (ctx->nextSlot) {
            MetalTextureSlot* oldSlot = ctx->nextSlot->exchange(nullptr);
            if (oldSlot && ctx->bufferPool) {
                [ctx->bufferPool enqueueSlot:oldSlot];
            }
            delete ctx->nextSlot;
        }

        /* render_stop may have already released the timer and timerTarget. */
        if (ctx->keepAliveTimer) {
            [(NSTimer*)ctx->keepAliveTimer invalidate];
            [ctx->keepAliveTimer release];
            ctx->keepAliveTimer = nil;
        }
        if (ctx->timerTarget) {
            ((TimerTarget*)ctx->timerTarget).ctx = nullptr;
            [ctx->timerTarget release];
            ctx->timerTarget = nil;
        }

        /* CRITICAL: orderOut BEFORE releasing the delegate. */
        if (ctx->window) {
            [ctx->window orderOut:nil];
        }
        if (ctx->window) {
            ctx->window.delegate = nil;
        }
        if (ctx->windowDelegate) {
            ((WindowDelegate*)ctx->windowDelegate).ctx = nullptr;
            [ctx->windowDelegate release];
            ctx->windowDelegate = nil;
        }

        /* Nil out the commandQueue. */
        ctx->commandQueue = nil;

        /* Destroy the buffer pool. */
        if (ctx->bufferPool) {
            [ctx->bufferPool destroy];
            [ctx->bufferPool release];
            ctx->bufferPool = nil;
        }

        /* Release the texture cache. */
        if (ctx->textureCache) {
            CFRelease(ctx->textureCache);
            ctx->textureCache = nullptr;
        }

        /* Release the render queue. */
        if (ctx->renderQueue) {
            dispatch_release(ctx->renderQueue);
            ctx->renderQueue = nullptr;
        }

        /* Release the render group. */
        if (ctx->renderGroup) {
            dispatch_release(ctx->renderGroup);
            ctx->renderGroup = nullptr;
        }

        /* Nil out remaining ObjC references. Don't release — complex cross-refs.
           The @autoreleasepool drain after render_destroy handles the actual releases. */
        ctx->window = nil;
        ctx->view = nil;
        ctx->metalLayer = nil;
        ctx->device = nil;
        ctx->defaultLibrary = nil;
        ctx->pipelineState = nil;
    } @catch (NSException *ex) {
        fprintf(stderr, "render_destroy: exception during cleanup: %s — %s\n",
                [[ex name] UTF8String], [[ex reason] UTF8String]);
    }

    fprintf(stderr, "render_destroy: deleting ctx\n");
    delete ctx;
    fprintf(stderr, "render_destroy: done\n");
}

} // extern "C"
