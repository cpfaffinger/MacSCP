import Foundation

/// Central runtime and compile-time capability flags distinguishing Mac App Store (sandboxed)
/// builds from Direct Download (Developer ID / GitHub) builds.
public enum AppDistribution {
    /// True when compiled with `-DAPP_STORE` for Mac App Store distribution.
    public static var isAppStoreBuild: Bool {
        #if APP_STORE
        return true
        #else
        return false
        #endif
    }

    /// True when currently running inside the macOS App Sandbox container.
    public static var isSandboxed: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    /// Mac App Store Guideline 2.5.2 forbids external self-updaters; updates are delivered by the App Store.
    public static var supportsSelfUpdater: Bool {
        !isAppStoreBuild
    }

    /// Connecting to external `SSH_AUTH_SOCK` Unix sockets is blocked inside the macOS App Sandbox.
    /// The built-in in-memory MacSCP Key Agent works in both sandboxed and unsandboxed builds.
    public static var supportsSystemSSHAgent: Bool {
        !isAppStoreBuild && !isSandboxed
    }

    /// Listening on an external Unix domain socket for third-party CLI tools is only applicable outside MAS sandbox.
    public static var supportsExternalAgentSocket: Bool {
        !isAppStoreBuild && !isSandboxed
    }

    /// Human-readable distribution channel label for diagnostics & About info.
    public static var channelDescription: String {
        if isAppStoreBuild { return "Mac App Store (Sandboxed)" }
        if isSandboxed { return "Sandboxed" }
        return "Direct Distribution"
    }
}
