import Foundation

/// The App Group used to share data with the share extension. Debug builds use
/// a separate group so debug and production never share data.
public enum WallabagAppGroup {
    public static var identifier: String {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        return bundleIdentifier.contains(".debug")
            ? "group.com.duoyun.wallino-reader.debug"
            : "group.com.duoyun.wallino-reader"
    }
}

public enum WallabagUserDefaults {
    @Setting("host", defaultValue: "")
    public static var host: String

    @Setting("clientId", defaultValue: "")
    public static var clientId: String

    @Setting("clientSecret", defaultValue: "")
    public static var clientSecret: String

    @Setting("username", defaultValue: "")
    public static var login: String

    @Password()
    public static var password: String

    @Setting("registred", defaultValue: false)
    public static var registred: Bool

    @Setting("accessToken", defaultValue: nil)
    public static var accessToken: String?

    @Setting("refreshToken", defaultValue: nil)
    public static var refreshToken: String?

    @Setting("expiresIn", defaultValue: nil)
    public static var expiresIn: Int?

    @Setting("previousPasteBoardUrl", defaultValue: "")
    public static var previousPasteBoardUrl: String

    @GeneralSetting("justifyArticle", defaultValue: true)
    public static var justifyArticle: Bool

    @GeneralSetting("defaultMode", defaultValue: "allArticles")
    public static var defaultMode: String

    @Setting("webFontSizePercent", defaultValue: 100)
    public static var webFontSizePercent: Double

    @GeneralSetting("showImageInList", defaultValue: true)
    public static var showImageInList: Bool

    @GeneralSetting("itemPerPageDuringSync", defaultValue: 50)
    public static var itemPerPageDuringSync: Int

    @GeneralSetting("theme", defaultValue: "auto")
    public static var theme: String

    @GeneralSetting("lightTheme", defaultValue: "light")
    public static var lightTheme: String

    /// Whether new entries should be tagged automatically by Apple Intelligence.
    /// Stored in the App Group so the share extension can read it too.
    @Setting("autoTagNewEntry", defaultValue: true)
    public static var autoTagNewEntry: Bool

    /// Entry ids that were added without tags and still need auto-tagging once
    /// the main app is opened. Shared between the app and the share extension.
    @Setting("pendingAutoTagEntryIds", defaultValue: [])
    public static var pendingAutoTagEntryIds: [Int]

    /// Entry ids whose article content should be fetched on the device when the
    /// main app is opened. Written by the share extension before it repairs an
    /// entry, so a terminated extension does not leave a broken entry behind.
    @Setting("pendingContentRepairEntryIds", defaultValue: [])
    public static var pendingContentRepairEntryIds: [Int]

    /// Marks an entry as needing a device-side content repair. Call this before
    /// attempting the repair and clear it once the entry is fixed or deleted.
    public static func enqueueContentRepair(_ id: Int) {
        var pending = pendingContentRepairEntryIds
        guard !pending.contains(id) else { return }
        pending.append(id)
        pendingContentRepairEntryIds = pending
    }

    public static func removeContentRepair(_ id: Int) {
        var pending = pendingContentRepairEntryIds
        pending.removeAll { $0 == id }
        pendingContentRepairEntryIds = pending
    }
}
