/**


To shut down a Cocoa application cleanly on macOS after receiving a Unix signal (like SIGINT or SIGTERM), you must catch the signal using a safe mechanism and call NSApp.terminate(_:) on the main thread.
Directly calling AppKit code from a standard Unix signal handler is unsafe because signal handlers are asynchronous and can execute on any thread, leading to undefined behavior or crashes.
Here is a complete, modern Swift example using a dispatch signal source, which safely bridges the Unix signal into the Grand Central Dispatch (GCD) main queue.


Why this approach is required

• Thread Safety: Standard Unix signal handlers run outside the regular thread lifecycle. AppKit and Cocoa frameworks are strictly not thread-safe and require all UI or lifecycle modifications (like termination) to happen on the main thread.

• GCD Dispatch Sources: Utilizing DispatchSource.makeSignalSource forces the signal's event handler block to execute as a synchronized event on the specified queue (.main).

• Graceful Termination: Calling NSApp.terminate(_:) ensures that your application goes through the entire standard lifecycle lifecycle. This allows your windows to save state, prompts users to save unsaved documents if applicable, and triggers applicationWillTerminate(_:).


*/


import Cocoa
import Foundation

class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    private var signalSource: DispatchQueueSourceSignal?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // 1. Create a window so it runs as a standard UI app
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
            styleMask: [.titled, .closable, .miniaturized, .resizable],
            backing: .buffered, defer: false)
        window.center()
        window.title = "Signal Shutdown Example"
        window.makeKeyAndOrderFront(nil)
        
        // 2. Setup safe signal handling
        setupSignalHandler(signal: SIGTERM)
        setupSignalHandler(signal: SIGINT)
    }

    private func setupSignalHandler(signal: Int32) {
        // Ignore the default Unix behavior for this signal so our app doesn't instantly crash
        Darwin.signal(signal, SIG_IGN)
        
        // Create a GCD signal source bound to the main queue
        let source = DispatchSource.makeSignalSource(signal: signal, queue: .main)
        
        source.setEventHandler { [weak self] in
            print("Received signal \(signal). Terminating application cleanly...")
            
            // NSApp.terminate performs standard cleanup and calls applicationShouldTerminate(_:)
            NSApp.terminate(nil)
        }
        
        source.resume()
        
        // Keep a strong reference to the source so it isn't deallocated
        self.signalSource = source
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        // Perform your application-specific cleanup here
        print("Application is shutting down now.")
    }
}

// --- Main Entry Point ---
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()



