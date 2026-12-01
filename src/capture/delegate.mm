#import "capture/delegate.h"

/* The delegate logic is embedded in camera.mm alongside the AVCaptureSession.
   This translation unit exists so the CMake build has a second .mm source
   for the capture library target. The actual callback registration is handled
   through the session struct in camera.mm. */

extern "C" {

/* The real implementation of capture_set_frame_callback lives in camera.mm.
   This file exists so CMake has a second .mm source for the capture target. */

} // extern "C"
