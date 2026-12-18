import Foundation

/// Bundle-level identity. The release build is `com.mousse.app`; the dev build
/// (`MOUSSE_DEV=1` in `build-app.sh`) is `com.mousse.app.dev` and gets its own data directory so
/// the two can run side by side without sharing config or the command socket.
enum AppIdentity {
    static let releaseBundleID = "com.mousse.app"
    static let devBundleID = "com.mousse.app.dev"

    static var bundleID: String {
        Bundle.main.bundleIdentifier ?? releaseBundleID
    }

    static var isDev: Bool { bundleID == devBundleID }

    /// Folder under Application Support. Kept separate per channel: a dev run must never read or
    /// overwrite the real app's config, and its socket must not collide with a running release.
    static var dataDirectoryName: String {
        isDev ? "Mousse Dev" : "Mousse"
    }
}
