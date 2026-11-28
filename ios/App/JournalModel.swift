import Foundation
import IntakeKit
import Network
import SwiftUI

@MainActor final class JournalModel: ObservableObject {
  @Published private(set) var state = JournalState()
  private(set) var display = JournalDisplay(JournalState())
  @Published private(set) var todayKey = JournalTime.day(.now, settings: IntakeKit.Settings())
  func updateToday() {
    let key = JournalTime.day(.now, settings: state.settings)
    if todayKey != key {
      todayKey = key
      undo = nil
    }
  }
  @Published private(set) var busy = false
  @Published private(set) var ready = false
  @Published private(set) var signedIn = false
  var canDeleteAccount: Bool {
    signedIn && state.connectionEnabled && foregroundTask == nil && !exporting
  }
  @Published private(set) var backupEnabled = true
  private let defaults: UserDefaults
  private let storageDirectory: URL?
  private let backupPolicy: DeviceBackupPolicy
  @Published private var presence = ServerPresence()
  var cloudConnected: Bool? {
    guard signedIn, let binding = state.binding else { return nil }
    return state.connectionEnabled
      && presence.connected(server: binding.key, signedIn: true) == true
  }
  var canToggleConnection: Bool {
    signedIn && state.binding != nil && state.deletionChoice == nil && foregroundTask == nil
      && !exporting
  }
  var connectionBadge: ServerPresence.Badge? {
    presence.badge(server: state.binding?.key, signedIn: signedIn)
  }
  @Published var message: String?
  @Published var syncStatus = ""
  @Published var candidate: Candidate?
  @Published var undo: Record?
  var scope: String { (journal?.profile ?? "") + "|" + (state.binding?.key ?? "local") }
  struct Candidate: Identifiable {
    let id = UUID()
    let server: Server, profile: Profile, token: String, signup: Bool
    func switchesAccount(from binding: IntakeKit.Binding?) -> Bool {
      guard let binding else { return false }
      return binding.origin != server.origin.absoluteString || binding.account != profile.id
    }
  }
  private var file: URL?
  private var journal: Journal?
  private let network = NWPathMonitor()
  private var retry: Task<Void, Never>?, delay = 2
  private var syncTask: Task<Bool, Never>?
  private var foregroundTask: Task<Void, Never>?
  @Published private var exporting = false
  private var active = true, resync = false

  init(directory: URL? = nil, defaults: UserDefaults = .standard) {
    self.storageDirectory = directory
    self.defaults = defaults
    self.backupPolicy = DeviceBackupPolicy(defaults: defaults)
    open()
    network.pathUpdateHandler = { [weak self] path in
      let offline = path.status == .unsatisfied
      Task { @MainActor in
        guard let self else { return }
        self.presence.networkChanged(offline: offline)
        if !offline { self.trigger() }
      }
    }
    network.start(queue: DispatchQueue(label: "Intake.connectivity"))
  }
  func open() {
    do {
      let fm = FileManager.default
      let dir =
        try storageDirectory
        ?? fm.url(
          for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Journal", isDirectory: true)
      try fm.createDirectory(
        at: dir, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.complete])
      try backupPolicy.apply(to: dir)
      backupEnabled = backupPolicy.enabled
      let url = dir.appendingPathComponent("intake.sqlite3")
      file = url
      journal = try Journal(
        file: url, profile: defaults.string(forKey: "activeJournal") ?? "local")
      try refresh()
      ready = true
    } catch { message = error.localizedDescription }
  }
  func setBackupEnabled(_ enabled: Bool) {
    guard let file else { return }
    do {
      try backupPolicy.setEnabled(enabled, directory: file.deletingLastPathComponent())
      backupEnabled = enabled
    } catch { message = error.localizedDescription }
  }
  func setKeepLocalCopy(_ enabled: Bool) {
    guard let journal else { return }
    do {
      try journal.setKeepLocalCopy(enabled)
      try refresh()
    } catch { message = error.localizedDescription }
  }
  private func refresh(rebuildDisplay: Bool = false) throws {
    guard let journal else { throw Problem.message("Journal is unavailable.") }
    let updated = try journal.read()
    if rebuildDisplay || state.settings != updated.settings || state.records != updated.records {
      display = JournalDisplay(updated)
    }
    state = updated
    updateToday()
    if let b = state.binding {
      signedIn = try DeviceSession.load(b.key) != nil
    } else {
      signedIn = false
    }
  }
  func lifecycle(_ foreground: Bool) {
    active = foreground
    if foreground {
      presence.invalidate()
      if !ready { open() } else { updateToday() }
      trigger()
    } else {
      retry?.cancel()
    }
  }
  private func foregroundWork(
    interruptSync: Bool = false, _ work: @escaping () async throws -> Void
  ) {
    guard foregroundTask == nil, !busy || (interruptSync && syncTask != nil) else {
      message = "Another operation is in progress. Try again when it finishes."
      return
    }
    let interrupted = interruptSync ? syncTask : nil
    if interruptSync {
      retry?.cancel()
      resync = false
      interrupted?.cancel()
    }
    busy = true
    foregroundTask = Task {
      defer {
        foregroundTask = nil
        busy = false
        if resync {
          resync = false
          trigger()
        }
      }
      do {
        if let interrupted { _ = await interrupted.value }
        if interruptSync && !active {
          throw Problem.message("Return to the app and confirm the action again.")
        }
        try await work()
        try refresh()
      } catch { message = error.localizedDescription }
    }
  }
  func edit(_ row: Record) { change { try $0.put(row) } }
  func remove(_ r: Record) {
    var row = r
    row.deleted = true
    if change({ try $0.put(row) }) { undo = r }
  }
  func purge(_ id: String) { if change({ try $0.purge(id) }) { undo = nil } }
  @discardableResult func change(_ work: (Journal) throws -> Void) -> Bool {
    do {
      guard let journal else { throw Problem.message("Journal unavailable.") }
      try work(journal)
      try refresh()
      trigger()
      return true
    } catch {
      message = error.localizedDescription
      return false
    }
  }
  func authenticate(_ address: String, _ name: String, _ password: String, signup: Bool) {
    foregroundWork {
      let server = try await Server.discover(address, purpose: signup ? .signup : .login)
      let (profile, token) = try await server.authenticate(
        username: name, password: password, signup: signup, timezone: self.state.settings.timezone)
      let c = Candidate(server: server, profile: profile, token: token, signup: signup)
      if c.switchesAccount(from: self.state.binding)
        || (self.state.binding == nil && self.state.hasLocalData)
      {
        self.candidate = c
      } else {
        try await self.link(c)
      }
    }
  }
  private func link(_ c: Candidate) async throws {
    guard let file, var target = journal else { throw Problem.message("Journal unavailable.") }
    let binding = IntakeKit.Binding(
      origin: c.server.origin.absoluteString, account: c.profile.id, username: c.profile.username,
      discoveryOrigin: c.server.savedOrigin == c.server.origin
        ? nil : c.server.savedOrigin.absoluteString)
    if state.binding?.key != binding.key {
      var found: Journal?
      for id in try target.profiles() {
        let other = try Journal(file: file, profile: id)
        if try other.read().binding?.key == binding.key {
          found = other
          break
        }
      }
      if let found {
        target = found
      } else if state.binding != nil {
        target = try Journal(file: file, profile: UUID().uuidString)
      }
    }
    if let source = journal, source.profile != target.profile, state.binding == nil,
      state.hasLocalData
    {
      guard approvedPopulatedLink else {
        candidate = c
        return
      }
      let (rows, cursor) = try await c.server.snapshot(token: c.token, account: c.profile.id)
      guard let previous = try target.read().binding, previous.key == binding.key else {
        throw ServerError.wrongAccount
      }
      try target.link(
        previous, remote: rows, cursor: cursor, settings: c.profile.settings, recovering: true)
      try target.absorb(local: source.profile)
    }
    if try target.read().binding == nil {
      let (rows, cursor) = try await c.server.snapshot(token: c.token, account: c.profile.id)
      // The journal may have received its first edit while the download was running.
      if target.profile == journal?.profile, candidate == nil, !approvedPopulatedLink,
        try target.read().hasLocalData
      {
        candidate = c
        return
      }
      let local = try target.read()
      var settings = c.profile.settings
      if c.signup, local.customized, settings != local.settings {
        settings = local.settings
        try await c.server.settings(settings, token: c.token, account: c.profile.id)
      }
      try DeviceSession.set(binding.key, c.token)
      try target.link(
        binding, remote: rows, cursor: cursor, settings: settings, newAccount: c.signup)
    } else {
      try DeviceSession.set(binding.key, c.token)
      let linked = try target.read()
      if linked.binding != binding || !linked.connectionEnabled {
        try target.rememberRoute(binding)
      }
    }
    journal = target
    defaults.set(target.profile, forKey: "activeJournal")
    undo = nil
    syncStatus = ""
    try refresh()
    resync = true
  }
  private var approvedPopulatedLink = false
  func toggleConnection() {
    guard canToggleConnection, let b = state.binding, let journal else { return }
    do {
      if cloudConnected == true {
        try journal.setConnectionPaused(true, for: b)
        retry?.cancel()
        resync = false
        syncTask?.cancel()
        presence.invalidate()
        syncStatus = "Disconnected"
        try refresh()
      } else {
        if !state.connectionEnabled {
          try journal.setConnectionPaused(false, for: b)
          try refresh()
        }
        // A gray cloud can also mean the server is unreachable. Tapping it
        // retries the connection, respecting the server's cooldown.
        if syncTask == nil || syncTask?.isCancelled == true { trigger() }
      }
    } catch { message = error.localizedDescription }
  }
  func approveMerge() {
    guard !busy, let c = candidate else { return }
    candidate = nil
    foregroundWork {
      self.approvedPopulatedLink = true
      defer { self.approvedPopulatedLink = false }
      try await self.link(c)
    }
  }
  /// The refresh gesture joins the same task as automatic sync so its spinner
  /// covers the final change page and any queued writes.
  func pullToSync() async -> Bool {
    let requestedScope = scope
    // Refresh the local projection first, even offline or during a server cooldown.
    // Only derived data is discarded; pending records and the sync cursor stay intact.
    updateToday()
    do { try refresh(rebuildDisplay: true) } catch {
      message = error.localizedDescription
      return false
    }
    defer { updateToday() }
    guard state.connectionEnabled else { return false }
    if let foregroundTask { await foregroundTask.value }
    guard requestedScope == scope, !Task.isCancelled else { return false }
    guard let task = syncTask ?? trigger() else { return false }
    let completed = await task.value
    return completed && requestedScope == scope && !Task.isCancelled
  }
  @discardableResult func trigger() -> Task<Bool, Never>? {
    guard active, signedIn, state.connectionEnabled, candidate == nil, state.deletionChoice == nil,
      let journal,
      let b = state.binding
    else { return nil }
    if !state.maySync(at: .now), let until = state.retryAfter {
      scheduleRetry(until.timeIntervalSinceNow)
      return nil
    }
    if busy {
      resync = true
      return syncTask
    }
    retry?.cancel()
    busy = true
    let generation = presence.generation
    let task = Task {
      var wait: Int?
      var completed = false
      var reload = false
      do {
        try Task.checkCancellation()
        guard let token = try DeviceSession.load(b.key) else {
          throw ServerError.response(401, nil)
        }
        let server = try await Server.resume(b)
        let profile = try await server.me(token, account: b.account)
        try Task.checkCancellation()
        presence.report(server: b.key, generation: generation, reachable: true)
        if state.settingsConflict == nil && state.settings != profile.settings {
          try journal.preferences(profile.settings)
          reload = true
        }
        syncStatus = "Syncing…"
        var firstPage = true
        while active {
          try Task.checkCancellation()
          // A caught-up phone only needs an empty pull. Avoid decoding and
          // rewriting its entire SQLite snapshot for a heartbeat with no changes.
          let emptyPull = firstPage && state.caughtUp
          firstPage = false
          let old = emptyPull ? state : try journal.read()
          if let id = old.purges.first {
            try await server.deleteItem(id, token: token, account: b.account)
            try Task.checkCancellation()
            try journal.acknowledgePurge(id)
            reload = true
            continue
          }
          let ops = emptyPull ? [] : try journal.batch()
          do {
            let body =
              emptyPull
              ? Data("{\"operations\":[],\"cursor\":\(old.cursor)}".utf8)
              : try journal.requestBody(ops)
            let page = try await server.pull(body, token: token, account: b.account)
            try Task.checkCancellation()
            guard Set(page.results.map(\.id)) == Set(ops.map(\.id)),
              !page.has_more || page.cursor > old.cursor
            else { throw ServerError.invalid }
            if emptyPull, page.changes.isEmpty, !page.has_more, page.cursor == old.cursor {
              if state.caughtUp {
                completed = true
                break
              }
              // A local edit arrived during the network request. Drain it normally.
              continue
            }
            try journal.accept(page)
            reload = true
            if try !page.has_more && journal.batch().isEmpty && journal.read().purges.isEmpty {
              completed = true
              break
            }
          } catch ServerError.cursorReset {
            try Task.checkCancellation()
            let (rows, cursor) = try await server.snapshot(token: token, account: b.account)
            try Task.checkCancellation()
            try journal.link(
              b, remote: rows, cursor: cursor, settings: profile.settings, recovering: true)
            reload = true
          }
        }
        if reload {
          try refresh()
          reload = false
        }
        completed = completed && !state.incomplete
        syncStatus = completed ? "Synced" : "Sync incomplete"
        delay = 2
      } catch  where Task.isCancelled {
        completed = false
      } catch ServerError.response(401, _), ServerError.wrongAccount {
        completed = false
        try? DeviceSession.set(b.key, nil)
        signedIn = false
        syncStatus = "Sign in to sync"
      } catch {
        completed = false
        syncStatus = error.localizedDescription
        if error is URLError {
          presence.report(server: b.key, generation: generation, reachable: false)
        } else if case ServerError.response(500...599, _) = error {
          presence.report(server: b.key, generation: generation, reachable: false)
        }
        if case ServerError.response(429, let seconds) = error {
          wait = seconds ?? 60
          try? journal.postpone(until: Date().addingTimeInterval(Double(max(1, wait ?? 60))))
          reload = true
        } else {
          wait = delay
          delay = min(120, delay * 2)
        }
      }
      if active && !Task.isCancelled { presence.finishedSync(server: b.key, succeeded: completed) }
      syncTask = nil
      busy = foregroundTask != nil
      if reload { try? refresh() }
      if let wait, active, state.connectionEnabled {
        resync = false
        scheduleRetry(Double(wait))
      } else if resync {
        resync = false
        trigger()
      }
      return completed && active
    }
    syncTask = task
    return task
  }
  /// Refresh the idle connection while the app is active.
  /// Failed connections already use the sync worker's retry schedule.
  func refreshIdleConnection() {
    if active, !busy, state.connectionEnabled,
      connectionBadge == .connected || connectionBadge == .syncFailed,
      syncStatus == "Synced" || syncStatus == "Sync incomplete"
    {
      trigger()
    }
  }
  private func scheduleRetry(_ seconds: Double) {
    retry?.cancel()
    retry = Task {
      try? await Task.sleep(for: .seconds(max(1, min(seconds, 86400))))
      if !Task.isCancelled { self.trigger() }
    }
  }
  func signout() {
    guard let b = state.binding else { return }
    foregroundWork {
      let token = try DeviceSession.load(b.key)
      try DeviceSession.set(b.key, nil)
      self.signedIn = false
      self.syncStatus = "Signed out"
      if let token { try? await Server(b.origin).logout(token: token, account: b.account) }
    }
  }
  func deleteAccount(expected b: IntakeKit.Binding) {
    guard canDeleteAccount, state.binding == b, let journal else {
      message = "Sign in and connect to the server to delete this account."
      return
    }
    let keepLocal = state.keepLocalCopy
    foregroundWork(interruptSync: true) {
      guard let token = try DeviceSession.load(b.key) else {
        throw Problem.message("Sign in to delete this server account.")
      }
      let server = try await Server.resume(b)
      guard try await server.canDelete() else {
        throw Problem.message("Update this Intake server to enable account deletion.")
      }
      _ = try await server.me(token, account: b.account)
      guard self.active, self.state.binding == b else {
        throw Problem.message("Return to this account and confirm deletion again.")
      }
      try journal.deletionAttempt(keepLocal: keepLocal)
      try self.refresh()
      try await server.deleteAccount(token: token, account: b.account)
      try journal.disconnectAfterDeletion(keepLocal: keepLocal)
      try self.refresh()
      self.undo = nil
      self.syncStatus = "Server account deleted"
      try DeviceSession.set(b.key, nil)
      self.message =
        keepLocal
        ? "Server account deleted. You’re signed out. Your journal is still on this iPhone."
        : "Server account deleted. You’re signed out and its journal was removed from this iPhone."
    }
  }
  func finishOnPhone(keepLocal: Bool) {
    guard let b = state.binding, state.deletionChoice != nil, let journal else { return }
    foregroundWork {
      try journal.disconnectAfterDeletion(keepLocal: keepLocal)
      try DeviceSession.set(b.key, nil)
      self.undo = nil
      self.syncStatus = ""
    }
  }
  func updateSettings(_ p: IntakeKit.Settings) {
    guard let journal else { return }
    if let b = state.binding {
      guard state.connectionEnabled else {
        message = "Reconnect to update server settings."
        return
      }
      foregroundWork {
        guard let token = try DeviceSession.load(b.key) else {
          throw Problem.message("Sign in to update this account's settings.")
        }
        try await Server.resume(b).settings(p, token: token, account: b.account)
        try journal.preferences(p)
      }
    } else {
      change { try $0.preferences(p) }
    }
  }
  func xls() async throws -> Data {
    guard state.connectionEnabled, let b = state.binding, let token = try DeviceSession.load(b.key)
    else {
      throw Problem.message("Connect to a server for Excel export.")
    }
    guard !exporting else { throw Problem.message("An export is already in progress.") }
    exporting = true
    defer { exporting = false }
    return try await Server.resume(b).spreadsheet(
      Transfer.export(state), token: token, account: b.account)
  }
}
