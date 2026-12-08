import Foundation

/// Only the signed menu-bar helper knows the authorization of the notification sender.
enum NotificationPermission: String {
    case notDetermined, denied, allowed, unavailable

    var title: String {
        switch self {
        case .notDetermined: "尚未申请"
        case .denied: "已关闭"
        case .allowed: "已允许"
        case .unavailable: "暂时无法读取"
        }
    }

    var opensSettings: Bool { self == .denied || self == .allowed }
    var buttonTitle: String {
        switch self {
        case .allowed: "管理通知"
        case .denied: "打开通知设置"
        case .notDetermined, .unavailable: "授权通知"
        }
    }
}

/// A short-lived request, with no ledger identifiers or alert details. A passive
/// status check must never be interpreted as consent to ask for permission.
struct PermissionRequest: Equatable {
    enum Action: String {
        case inspect = "--inspect-notification-permission"
        case authorize = "--request-notification-permission"
    }

    enum Route { case existingHelper, oneShot, skip }

    func route(running: Bool, userInitiated: Bool) -> Route {
        if running { return .existingHelper }
        return userInitiated ? .oneShot : .skip
    }

    static let inspectSignal = Notification.Name("dev.financeboard.mac.monitor.permission.inspect")
    static let authorizeSignal = Notification.Name("dev.financeboard.mac.monitor.permission.authorize")
    static let replySignal = Notification.Name("dev.financeboard.mac.monitor.permission.reply")

    let action: Action
    let id: UUID
    var arguments: [String] { [action.rawValue, id.uuidString] }
    var signal: Notification.Name { action == .authorize ? Self.authorizeSignal : Self.inspectSignal }

    init(_ action: Action, id: UUID = UUID()) {
        self.action = action
        self.id = id
    }

    init?(arguments: [String]) {
        guard arguments.count == 2, let action = Action(rawValue: arguments[0]),
              let id = UUID(uuidString: arguments[1]) else { return nil }
        self.init(action, id: id)
    }

    init?(signal: Notification) {
        guard let object = signal.object as? String, let id = UUID(uuidString: object) else { return nil }
        switch signal.name {
        case Self.inspectSignal: self.init(.inspect, id: id)
        case Self.authorizeSignal: self.init(.authorize, id: id)
        default: return nil
        }
    }

    func result(_ note: Notification) -> NotificationPermission? {
        guard note.name == Self.replySignal, note.object as? String == id.uuidString,
              let value = note.userInfo?["state"] as? String else { return nil }
        return NotificationPermission(rawValue: value)
    }

    func shouldOpenSettings(for result: NotificationPermission, prompted: Bool) -> Bool {
        action == .authorize && result == .denied && !prompted
    }
}
