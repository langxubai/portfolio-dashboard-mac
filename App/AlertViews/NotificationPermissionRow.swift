import SwiftUI

struct NotificationPermissionRow: View {
    @EnvironmentObject private var monitor: MonitorController
    @Environment(\.scenePhase) private var phase

    private var title: String {
        if let request = monitor.pendingPermission {
            return request.action == .authorize ? "等待系统确认…" : "正在读取…"
        }
        if let permission = monitor.permission { return permission.title }
        switch monitor.status.notificationsAllowed {
        case true: return "上次检查已允许"
        case false: return "上次检查未授权"
        case nil: return "尚未检查"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label("价格提醒通知", systemImage: "bell")
                Text(title).font(.callout)
                    .foregroundStyle(monitor.notificationsAllowed == false ? Color.orange : Color.secondary)
                Spacer(minLength: 4)
                if monitor.pendingPermission != nil { ProgressView().controlSize(.small) }
                if monitor.permissionIssue != nil ||
                    (monitor.permission == nil && monitor.status.notificationsAllowed == false &&
                     monitor.pendingPermission?.action == .inspect) {
                    Button("打开通知设置") { monitor.openNotificationSettings() }
                        .disabled(monitor.processing)
                } else {
                    Button(monitor.permission?.buttonTitle ?? "授权通知") { monitor.authorizeNotifications() }
                        .buttonStyle(.borderedProminent)
                        .disabled(monitor.pendingPermission != nil || monitor.processing)
                }
                Button { monitor.refreshPermission(userInitiated: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("重新读取通知权限").accessibilityLabel("重新读取通知权限")
                    .disabled(monitor.pendingPermission != nil || monitor.processing)
            }
            if let issue = monitor.permissionIssue {
                Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if monitor.permission == .denied {
                Text("请在「系统设置 → 通知 → Finance Board 价格提醒」中打开「允许通知」。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { monitor.refreshPermission() }
        .onChange(of: phase) { _, value in
            if value == .active { monitor.refreshPermission() }
        }
    }
}
