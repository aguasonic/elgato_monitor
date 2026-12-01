// sanity.cpp — Pre-flight checks for required dependencies
//
// Pure C++ (not ObjC++) so this module can be unit tested without
// pulling in AppKit/Foundation frameworks.

#include "app/sanity.h"

#include <cstdio>
#include <libproc.h>
#include <string>
#include <unistd.h>

std::string findCaptureBinary() {
    /* Get the path of the current executable. */
    char exePath[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(getpid(), exePath, sizeof(exePath)) <= 0) {
        return "";
    }

    /* The capture binary is in the same directory as the main binary.
       For macOS bundles, the structure is:
       elgato_monitor.app/Contents/MacOS/elgato_monitor
       We place elgato_capture in the same MacOS directory. */
    std::string path(exePath);
    size_t lastSlash = path.rfind('/');
    if (lastSlash == std::string::npos) {
        return "";
    }
    std::string dir = path.substr(0, lastSlash);
    return dir + "/elgato_capture";
}

bool checkBinaryExists(const std::string& path) {
    if (path.empty()) {
        return false;
    }
    return access(path.c_str(), F_OK | X_OK) == 0;
}
