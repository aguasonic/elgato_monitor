#ifndef APP_SANITY_H
#define APP_SANITY_H

/* Pre-flight sanity checks for required dependencies.
   These functions are called early in main() before any initialization,
   so the app fails fast with a clear message if a dependency is missing. */

#include <string>

/* Locate the elgato_capture binary relative to the current executable.
   Returns the full path, or an empty string if the executable path cannot
   be determined. */
std::string findCaptureBinary();

/* Check whether a binary at the given path exists and is executable.
   Returns true if the binary is available, false otherwise. */
bool checkBinaryExists(const std::string& path);

/* Check whether an Elgato Facecam is currently connected and discoverable.
   Probes the device list without requesting permission.
   Returns true if a matching camera device is found. */
bool isElgatoCameraConnected();

#endif /* APP_SANITY_H */
