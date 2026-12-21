import Foundation

/// «Без подтверждений» only skips optional reviews of reversible actions.
/// It never authorizes sends, irreversible actions or untrusted data leaving the device.
public enum AutoConfirm {
    public static let defaultsKey = "skydrive.autoConfirm"
    public static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }
}
