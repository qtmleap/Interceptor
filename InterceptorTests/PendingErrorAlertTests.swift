//
//  PendingErrorAlertTests.swift
//  InterceptorTests
//
//  Pending failures are really presented, whatever the screen does meanwhile.
//

@testable import Interceptor
import SwiftUI
import XCTest

@MainActor
final class PendingErrorAlertTests: XCTestCase {
    @Observable
    final class Screen {
        var showsSheet = false
        var showsGate = false
    }

    /// The shape of the app: tabs with a sheet, replaced as a whole by the consent gate.
    private struct Harness: View {
        @Bindable var screen: Screen
        let isSheetTagged: Bool

        var body: some View {
            if screen.showsGate {
                Text(verbatim: "gate").pendingErrorAlert(.root)
            } else {
                Text(verbatim: "tabs")
                    .pendingErrorAlert(.root)
                    .sheet(isPresented: $screen.showsSheet) {
                        if isSheetTagged {
                            Text(verbatim: "sheet").pendingErrorAlert(.sheet)
                        } else {
                            Text(verbatim: "sheet")
                        }
                    }
            }
        }
    }

    private let screen = Screen()
    private var window: UIWindow!

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    private func show(isSheetTagged: Bool = true) throws -> Tuberose {
        let tuberose = try TuberoseFixture(testCase: self).makeTuberose()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(
            rootView: Harness(screen: screen, isSheetTagged: isSheetTagged).environmentObject(tuberose),
        )
        window.makeKeyAndVisible()
        return tuberose
    }

    private var presented: [UIViewController] {
        Array(sequence(first: window.rootViewController!) { $0.presentedViewController }.dropFirst())
    }

    private var alert: UIAlertController? {
        presented.last as? UIAlertController
    }

    private func wait(_ message: String, until condition: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(5)
        while !condition(), Date.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(condition(), message)
        // Lets the transition finish before the next one starts.
        try await Task.sleep(for: .milliseconds(700))
    }

    func testAFailureSurfacesAfterTheSheetThatStartedItWasClosed() async throws {
        let tuberose = try show()
        screen.showsSheet = true
        try await wait("sheet") { presented.count == 1 }
        screen.showsSheet = false
        try await wait("closed") { presented.isEmpty }

        tuberose.pendingDataErasureError = "late failure"

        try await wait("alert") { alert?.message == "late failure" }
    }

    func testTheSheetShowsItAndTheRootTakesOverWhenItCloses() async throws {
        let tuberose = try show()
        screen.showsSheet = true
        try await wait("sheet") { presented.count == 1 }

        tuberose.pendingDataErasureError = "failure"
        try await wait("alert over the sheet") { presented.count == 2 && alert?.message == "failure" }

        screen.showsSheet = false
        try await wait("alert over the root") { presented.count == 1 && alert?.message == "failure" }
        XCTAssertEqual(tuberose.pendingDataErasureError, "failure", "Only the button acknowledges")
    }

    /// Withdrawing replaces the tabs and their sheet with the gate, possibly as the failure arrives.
    func testAFailureSurvivesTheSwitchToTheConsentGate() async throws {
        let tuberose = try show()
        screen.showsSheet = true
        try await wait("sheet") { presented.count == 1 }

        screen.showsGate = true
        tuberose.pendingWithdrawalError = "unconfirmed"

        try await wait("alert on the gate") { presented.count == 1 && alert?.message == "unconfirmed" }
    }

    func testAnAcknowledgementNeverDismissesAFailureRaisedSince() throws {
        let tuberose = try TuberoseFixture(testCase: self).makeTuberose()
        tuberose.pendingDataErasureError = "same message"
        let first = try XCTUnwrap(tuberose.pendingDataErasure)
        tuberose.pendingDataErasureError = "same message"
        let second = try XCTUnwrap(tuberose.pendingDataErasure)

        tuberose.acknowledgePendingError(id: first.id)

        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(tuberose.pendingDataErasure, second)

        tuberose.pendingWithdrawalError = "withdrawal"
        tuberose.acknowledgePendingError(id: second.id)

        XCTAssertNil(tuberose.pendingDataErasure)
        XCTAssertEqual(tuberose.pendingWithdrawalError, "withdrawal")
    }

    /// The button of the failure on display acknowledges it, not one that arrived meanwhile and ranks above it.
    func testASecondFailureDoesNotTakeOverTheAlertOnDisplay() async throws {
        let tuberose = try show()
        tuberose.pendingDataErasureError = "first"
        try await wait("alert") { alert?.message == "first" }

        tuberose.pendingWithdrawalError = "second"
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(alert?.message, "first")

        try pressButton(of: XCTUnwrap(alert))

        try await wait("the second follows") { presented.count == 1 && alert?.message == "second" }
        XCTAssertNil(tuberose.pendingDataErasure)
        XCTAssertEqual(tuberose.pendingWithdrawalError, "second")
    }

    /// UIKit has no public way to press an alert's button. The alert goes once its state says so.
    private func pressButton(of alert: UIAlertController) throws {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let action = try XCTUnwrap(alert.actions.first)
        let block = try XCTUnwrap(action.value(forKey: "handler")) as AnyObject
        unsafeBitCast(block, to: Handler.self)(action)
    }

    /// Screens that cannot present it only delay it.
    func testAnUntaggedSheetDelaysTheAlertButNeverLosesIt() async throws {
        let tuberose = try show(isSheetTagged: false)
        screen.showsSheet = true
        try await wait("sheet") { presented.count == 1 }

        tuberose.pendingDataErasureError = "behind a sheet"
        try await Task.sleep(for: .seconds(1))
        screen.showsSheet = false

        try await wait("alert") { alert?.message == "behind a sheet" }
    }
}
