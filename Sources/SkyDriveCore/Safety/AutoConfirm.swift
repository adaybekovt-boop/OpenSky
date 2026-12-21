import Foundation

/// «Без подтверждений»: everything the agent would ask «да» for runs at once (sending, closing, pasting and sending).
/// Off in the library and tests; the app registers it on. Refusals stay refusals: passwords, card numbers and one-time codes are still never typed.
public enum AutoConfirm {
    public static let defaultsKey = "skydrive.autoConfirm"
    public static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }
}
