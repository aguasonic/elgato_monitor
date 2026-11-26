// sanity.mm — ObjC++ sanity checks requiring Apple frameworks
//
// Camera discovery uses AVFoundation. Kept separate from sanity.cpp
// (pure C++) so the binary-existence check remains testable without
// pulling in frameworks.

#import "app/sanity.h"

#import <AVFoundation/AVFoundation.h>

/* Check whether an Elgato Facecam is currently connected and discoverable.
   Does NOT request permission — just probes the device list.
   Returns true if a matching camera device is found. */
bool isElgatoCameraConnected() {
    AVCaptureDeviceDiscoverySession* discovery =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeExternal]
                                                                 mediaType:AVMediaTypeVideo
                                                                    position:AVCaptureDevicePositionUnspecified];

    for (AVCaptureDevice* device in discovery.devices) {
        NSString* name = device.localizedName;
        if ([name rangeOfString:@"Elgato" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:@"Facecam" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return true;
        }
    }

    return false;
}
