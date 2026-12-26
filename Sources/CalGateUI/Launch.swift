import CalGateCore

/// What the app does when it starts, apart from the windows and alerts themselves.
public enum Launch {
    /// The page the window starts on, and whether it opens by itself. At login cal-gate stays in the menu bar, also when
    /// the setup is not finished.
    public static func window(atLogin: Bool, ready: Bool, setup: GateTab) -> (tab: GateTab, opens: Bool) {
        (ready ? .pending : setup, !atLogin)
    }

    /// Why a second copy does not start, nil when it is the same copy opened again.
    public static func otherCopy(path: String, mine: String, version: String) -> String? {
        guard path != mine else { return nil }
        return "It runs from \(path). To use the copy you just opened (\(version)), quit the other one from its menu bar icon, then open this one again."
    }

    /// True outside the Applications folders, also where macOS runs a downloaded app from a temporary place. Updates and
    /// launch at login need a place that stays.
    public static func isMisplaced(_ path: String, home: String) -> Bool {
        path.contains("/AppTranslocation/") || !["/Applications/", home + "/Applications/"].contains(where: path.hasPrefix)
    }
}

/// Tells once that something is different from the last time.
public struct LastSeen<Value: Equatable> {
    private var value: Value
    public init(_ value: Value) { self.value = value }
    public mutating func differs(_ new: Value) -> Bool {
        defer { value = new }
        return new != value
    }
}

/// What to say about the access macOS gives cal-gate.
public enum AccessHelp {
    /// Shown above every page, so only when cal-gate can use nothing: allowing only one of the two is a choice.
    public static func problem(calendars: HostStatus.Access, reminders: HostStatus.Access) -> String? {
        guard calendars != .allowed, reminders != .allowed, calendars == .denied || reminders == .denied else { return nil }
        return "cal-gate has no Calendars or Reminders access. See Settings."
    }

    /// What to turn on in System Settings, nil when nothing was refused. Being allowed only to add events counts as refused.
    static func steps(calendars: HostStatus.Access, reminders: HostStatus.Access) -> String? {
        switch (calendars == .denied, reminders == .denied) {
        case (true, true): return "Under Privacy & Security, choose Full Access for cal-gate in Calendars and turn it on in Reminders."
        case (true, false): return "Under Privacy & Security > Calendars, choose Full Access for cal-gate."
        case (false, true): return "Under Privacy & Security > Reminders, turn cal-gate on."
        case (false, false): return nil
        }
    }

    /// The page of System Settings to open.
    public static func settingsPage(calendars: HostStatus.Access, reminders: HostStatus.Access) -> String {
        calendars != .denied && reminders == .denied ? "Privacy_Reminders" : "Privacy_Calendars"
    }
}
