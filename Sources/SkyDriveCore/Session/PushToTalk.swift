import Foundation

/// Push-to-talk: hold the hotkey to speak, let go to run. Off by default; the setting lives in UserDefaults.
public enum PushToTalk {
    public static let defaultsKey = "skydrive.pushToTalk"

    public static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }
}
