import Foundation
import IntakeKit
import XCTest

// The package test host has no app Keychain entitlement. Use process-local
// tokens; the model, SQLite profiles, HTTP transport, and server are real.
@MainActor enum DeviceSession {
  private static var tokens: [String: String] = [:]
  static func load(_ key: String) throws -> String? { tokens[key] }
  static func set(_ key: String, _ token: String?) throws { tokens[key] = token }
}

@MainActor final class AccountFlowTests: XCTestCase {
  private func idle(_ model: JournalModel) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while model.busy && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(model.busy, model.message ?? "An account action did not settle")
  }

  func testAccountSwitchPreservesJournalAndConfirmedDeleteInterruptsSync() async throws {
    guard let origin = ProcessInfo.processInfo.environment["INTAKE_INTEROP_ORIGIN"],
      URL(string: origin)?.host == "127.0.0.1"
    else { throw XCTSkip("Requires the disposable loopback backend.") }
    let tag = UUID().uuidString
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(tag)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: tag))
    defer {
      try? FileManager.default.removeItem(at: dir)
      defaults.removePersistentDomain(forName: tag)
    }
    let m = JournalModel(directory: dir, defaults: defaults)
    let user = "local-" + tag
    let other = "other-" + tag
    let password = UUID().uuidString
    let note = Record(
      .day, id: JournalTime.dayID("2026-11-28"),
      data: [
        "date": .string("2026-11-28"), "note": .string("Original offline page"),
        "zero": .bool(false),
      ])
    m.edit(note)
    m.authenticate(origin, user, password, signup: true)
    try await idle(m)
    XCTAssertNotNil(m.candidate)
    XCTAssertNil(m.state.binding)
    m.approveMerge()
    try await idle(m)
    let personal = try XCTUnwrap(m.state.binding, m.message ?? "")
    let original = m.scope
    let server = try Server(origin)
    let (_, token) = try await server.authenticate(
      username: user, password: password, signup: false, timezone: "UTC")
    let uploaded = try await server.snapshot(token: token, account: personal.account)
    XCTAssertEqual(uploaded.0.first(where: { $0.id == note.id })?.data, note.data)
    m.signout()
    try await idle(m)
    m.authenticate(origin, other, password, signup: true)
    try await idle(m)
    XCTAssertEqual(m.scope, original, "Signing in must not silently switch visible journals")
    XCTAssertNotNil(m.candidate)
    guard m.candidate != nil else { return }
    m.approveMerge()
    try await idle(m)
    let alternate = try XCTUnwrap(m.state.binding)
    XCTAssertNotEqual(m.scope, original)
    XCTAssertNil(m.state.records[note.id])
    let alternateSession = try await server.authenticate(
      username: other, password: password, signup: false, timezone: "UTC")
    let separate = try await server.snapshot(token: alternateSession.1, account: alternate.account)
    XCTAssertTrue(separate.0.isEmpty)
    let sync = try XCTUnwrap(m.trigger())
    XCTAssertTrue(m.busy)
    m.deleteAccount(expected: alternate)
    _ = await sync.value
    try await idle(m)
    XCTAssertFalse(m.signedIn, "A confirmed delete must not be dropped by background sync")
    XCTAssertNil(m.state.binding)
    do {
      _ = try await server.authenticate(
        username: other, password: password, signup: false, timezone: "UTC")
      XCTFail("Deleted credentials still work")
    } catch ServerError.invalidCredentials {}
    m.message = nil
    m.authenticate(origin, user, password, signup: false)
    try await idle(m)
    XCTAssertEqual(m.scope, original)
    XCTAssertEqual(m.state.records[note.id]?.data, note.data)
  }
}
