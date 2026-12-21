import Foundation

/// «~/Library/Application Support»: where SkyDrive keeps what it stores. The system always has one; if it ever
/// answered with nothing, the same path is built by hand rather than stopping the app.
public enum SupportDirectory {
    public static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
    }
}
