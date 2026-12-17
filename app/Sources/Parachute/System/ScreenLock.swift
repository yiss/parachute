import CoreGraphics

enum ScreenLock {
    /// True while the login window / lock screen is up: input would go to the password field.
    static var isLocked: Bool {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (d?["CGSSessionScreenIsLocked"] as? Bool) ?? ((d?["CGSSessionScreenIsLocked"] as? Int) == 1)
    }
}
