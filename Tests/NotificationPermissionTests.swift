import Foundation
import XCTest
@testable import FinanceCore

final class NotificationPermissionTests: XCTestCase {
    func testPassiveInspectionNeverStartsAnAppAndRunningHelperIsReused() {
        let inspect = PermissionRequest(.inspect)
        XCTAssertEqual(inspect.route(running: false, userInitiated: false), .skip)
        XCTAssertEqual(inspect.route(running: false, userInitiated: true), .oneShot)
        XCTAssertEqual(inspect.route(running: true, userInitiated: false), .existingHelper)
        let authorize = PermissionRequest(.authorize)
        XCTAssertEqual(authorize.route(running: false, userInitiated: true), .oneShot)
        XCTAssertEqual(authorize.route(running: true, userInitiated: true), .existingHelper)
    }

    func testInspectionAndAuthorizationUseDifferentRoutes() throws {
        for action in [PermissionRequest.Action.inspect, .authorize] {
            let request = PermissionRequest(action)
            XCTAssertEqual(PermissionRequest(arguments: request.arguments), request)
            let signal = Notification(name: request.signal, object: request.id.uuidString)
            XCTAssertEqual(PermissionRequest(signal: signal), request)
            XCTAssertEqual(request.arguments.count, 2)
            XCTAssertNotEqual(request.signal, MonitorStore.checkRequested)
            XCTAssertNotEqual(request.signal, MonitorStore.settingsChanged)
        }
        XCTAssertNotEqual(PermissionRequest(.inspect).signal, PermissionRequest(.authorize).signal)
    }

    func testInvalidCommandsCannotRequestPermission() {
        let request = PermissionRequest(.authorize)
        for args in [[], ["--read-alerts"], [request.action.rawValue], [request.action.rawValue, "bad"],
                     ["other", request.id.uuidString], request.arguments + ["extra"]] {
            XCTAssertNil(PermissionRequest(arguments: args))
        }
        XCTAssertNil(PermissionRequest(signal: .init(name: request.signal)))
        XCTAssertNil(PermissionRequest(signal: .init(name: MonitorStore.checkRequested, object: request.id.uuidString)))
    }

    func testOnlyTheOutstandingRequestAcceptsTheReply() {
        let request = PermissionRequest(.inspect)
        for state in [NotificationPermission.allowed, .denied, .notDetermined, .unavailable] {
            let reply = Notification(name: PermissionRequest.replySignal, object: request.id.uuidString,
                                     userInfo: ["state": state.rawValue, "prompted": false])
            XCTAssertEqual(request.result(reply), state)
            XCTAssertNil(PermissionRequest(.inspect).result(reply))
        }
        XCTAssertNil(request.result(.init(name: PermissionRequest.replySignal, object: request.id.uuidString,
                                          userInfo: ["state": "invalid"])))
        XCTAssertNil(request.result(.init(name: request.signal, object: request.id.uuidString,
                                          userInfo: ["state": "allowed"])))
    }

    func testOnlyAPreviouslyDeniedExplicitRequestCanOpenSettings() {
        let request = PermissionRequest(.authorize)
        XCTAssertTrue(request.shouldOpenSettings(for: .denied, prompted: false))
        XCTAssertFalse(request.shouldOpenSettings(for: .denied, prompted: true))
        XCTAssertFalse(PermissionRequest(.inspect).shouldOpenSettings(for: .denied, prompted: false))
        for state in [NotificationPermission.allowed, .notDetermined, .unavailable] {
            XCTAssertFalse(request.shouldOpenSettings(for: state, prompted: false))
        }
        XCTAssertFalse(NotificationPermission.notDetermined.opensSettings)
        XCTAssertTrue(NotificationPermission.denied.opensSettings)
        XCTAssertTrue(NotificationPermission.allowed.opensSettings)
    }
}
