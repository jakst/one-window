import Foundation

enum SwitcherLayout: String {
    case horizontal
    case vertical
}

final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard
    private let cmdTabKey = "interceptCmdTab"
    private let dockClicksKey = "interceptDockClicks"
    private let showAllWindowsKey = "showAllWindowsInSwitcher"
    private let switcherLayoutKey = "switcherLayout"
    private let showMenuBarIconKey = "showMenuBarIcon"
    private let preventFocusStealingKey = "preventFocusStealing"
    private let hideAutomatedBrowsersKey = "hideAutomatedBrowsers"

    private init() {
        defaults.register(defaults: [
            cmdTabKey: true,
            dockClicksKey: true,
            showAllWindowsKey: true,
            switcherLayoutKey: SwitcherLayout.horizontal.rawValue,
            showMenuBarIconKey: false,
            preventFocusStealingKey: true,
            hideAutomatedBrowsersKey: true
        ])
    }

    var interceptCmdTab: Bool {
        get { defaults.bool(forKey: cmdTabKey) }
        set { defaults.set(newValue, forKey: cmdTabKey) }
    }

    var interceptDockClicks: Bool {
        get { defaults.bool(forKey: dockClicksKey) }
        set { defaults.set(newValue, forKey: dockClicksKey) }
    }

    var showAllWindowsInSwitcher: Bool {
        get { defaults.bool(forKey: showAllWindowsKey) }
        set { defaults.set(newValue, forKey: showAllWindowsKey) }
    }

    var switcherLayout: SwitcherLayout {
        get {
            if let raw = defaults.string(forKey: switcherLayoutKey),
               let layout = SwitcherLayout(rawValue: raw) {
                return layout
            }
            return .horizontal
        }
        set {
            defaults.set(newValue.rawValue, forKey: switcherLayoutKey)
        }
    }

    var showMenuBarIcon: Bool {
        get { defaults.bool(forKey: showMenuBarIconKey) }
        set { defaults.set(newValue, forKey: showMenuBarIconKey) }
    }

    var preventFocusStealing: Bool {
        get { defaults.bool(forKey: preventFocusStealingKey) }
        set { defaults.set(newValue, forKey: preventFocusStealingKey) }
    }

    var hideAutomatedBrowsers: Bool {
        get { defaults.bool(forKey: hideAutomatedBrowsersKey) }
        set { defaults.set(newValue, forKey: hideAutomatedBrowsersKey) }
    }
}
