// Root object: discovers the store and every signed-in account, runs a sync
// engine + inbox per account, and wires notifications, windows, and the
// login-item registration together.

import AppKit
import Foundation
import Observation
import ServiceManagement
import SwiftUI
import os

private let appLog = Logger(subsystem: "sh.allman.mac", category: "app")

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()
    static let currentAccountKey = "currentAccountId"

    let reader: StoreReader
    let notifier = Notifier()
    /// Saved replies, shared by every account.
    let snippets = SnippetStore()
    /// Voice note transcripts (on-device), shared by every account.
    let transcripts = TranscriptStore()

    /// One session per account directory in the store, in slug order.
    private(set) var sessions: [AccountSession] = []
    /// Which account the inbox window and the panel header show.
    private(set) var currentId: String?
    private(set) var binaryURL: URL?
    private(set) var storeURL: URL
    /// `allman login` for a brand-new account is running (browser window open).
    private(set) var isAddingAccount = false

    /// Stand-ins while no account exists, so views never special-case nil.
    private let idleEngine = SyncEngine()
    private let idleInbox: InboxModel
    private let idleNetwork: NetworkModel

    /// Set by the AppKit controllers so model code can open windows.
    var openInboxWindow: (() -> Void)?
    /// SwiftUI's `openWindow(id: "inbox")`, captured by the window while it is up so AppKit can
    /// bring the scene back after ⌘W without a LaunchServices round trip.
    var openInboxScene: (() -> Void)?
    var closePanel: (() -> Void)?
    /// Dev snapshots only: show every bubble's timestamp as if hovered.
    var debugShowTimes = false
    /// Which experience the main window shows. Messenger is the default.
    enum Experience: String, CaseIterable, Identifiable {
        case messenger, network, insights, settings
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var symbol: String {
            switch self {
            case .messenger: return "bubble.left.and.bubble.right"
            case .network: return "person.2"
            case .insights: return "chart.bar.xaxis"
            case .settings: return "gearshape"
            }
        }
    }
    var experience: Experience = .messenger
    var settingsSection: SettingsSection = .accounts

    /// The contact inspector beside the thread (⌥⌘I). Remembered across launches.
    static let inspectorKey = "inspectorVisible"
    var inspectorVisible: Bool = UserDefaults.standard.bool(forKey: AppModel.inspectorKey) {
        didSet { UserDefaults.standard.set(inspectorVisible, forKey: Self.inspectorKey) }
    }

    /// Checks and the XCTest host run quietly: never activate the app or take key status,
    /// so a test run doesn't pull the person's focus (one window appears, behind their work).
    static let quiet: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["ALLMAN_UICHECK_OUT"].map { !$0.isEmpty } == true || env["XCTestConfigurationFilePath"] != nil
    }()
    private func activate() { if !Self.quiet { NSApp.activate(ignoringOtherApps: true) } }

    /// New message from anywhere: the messenger, sidebar open, people search ready.
    func startNewMessage() {
        experience = .messenger
        if isSidebarCollapsed { toggleSidebar() }
        inbox.composing = true
        openInboxWindow?()
    }

    /// Insights: which account and which window of time.
    var insightsAccountId: String?
    var insightsRange: InsightsRange = .month
    var insightsCustomDays = 14
    var insightsSession: AccountSession? { sessions.first { $0.id == insightsAccountId } ?? current }

    /// True while the contact panel slides: the thread re-lays out without animations
    /// of its own (text and bubbles then move together, driven by the panel's width).
    var panelAnimating = false

    /// Slide the inspector in or out (every toggle goes through here so it animates).
    func toggleInspector() {
        panelAnimating = true
        withAnimation(.easeInOut(duration: 0.25)) { inspectorVisible.toggle() }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            panelAnimating = false
        }
    }

    /// Sidebar collapsed, remembered per experience; Settings never collapses.
    static let sidebarKey = "sidebarCollapsedByExperience"
    private(set) var sidebarCollapsed: [String: Bool] = (UserDefaults.standard.dictionary(forKey: AppModel.sidebarKey) as? [String: Bool]) ?? [:]
    var isSidebarCollapsed: Bool { experience != .settings && (sidebarCollapsed[experience.rawValue] ?? false) }
    var canCollapseSidebar: Bool { experience != .settings }
    /// Checks only: start every page expanded (the preference domain is shared with the real app).
    func resetSidebarState() { sidebarCollapsed = [:]; UserDefaults.standard.set(sidebarCollapsed, forKey: Self.sidebarKey) }
    func toggleSidebar() {
        guard canCollapseSidebar else { return }
        withAnimation(.easeInOut(duration: 0.25)) { sidebarCollapsed[experience.rawValue] = !isSidebarCollapsed }
        UserDefaults.standard.set(sidebarCollapsed, forKey: Self.sidebarKey)
    }

    private var lastNotifiedAt: [String: Int64] = [:]
    private var loginProc: AllmanProcess?
    private var profileRefreshed: Set<String> = []

    // MARK: Current-account conveniences

    var current: AccountSession? { sessions.first { $0.id == currentId } ?? sessions.first }
    var account: Account? { current?.account }
    var accounts: [Account] { sessions.map(\.account) }
    var inbox: InboxModel { current?.inbox ?? idleInbox }
    var engine: SyncEngine { current?.engine ?? idleEngine }
    var network: NetworkModel { current?.network ?? idleNetwork }
    var accountDisplayName: String { current?.displayName ?? "Allman" }

    /// The menu bar glyph summarizes every account: attention first, then the weakest link.
    var overallStatus: SyncEngine.Status {
        guard !sessions.isEmpty else { return idleEngine.status }
        let statuses = sessions.map(\.engine.status)
        if let s = statuses.first(where: \.needsAttention) { return s }
        if let s = statuses.first(where: { if case .offline = $0 { return true } else { return false } }) { return s }
        if let s = statuses.first(where: { !$0.isHealthy }) { return s }
        return .live
    }
    var isAnySyncing: Bool { sessions.contains { $0.engine.isSyncing } }
    var totalUnread: Int { sessions.reduce(0) { $0 + $1.inbox.unreadCount } }

    init() {
        let store = StorePaths.storeURL
        storeURL = store
        reader = StoreReader(storeURL: store)
        idleInbox = InboxModel(reader: reader, readState: ReadState())
        idleNetwork = NetworkModel(reader: reader)
        currentId = UserDefaults.standard.string(forKey: Self.currentAccountKey)
        notifier.onOpenConversation = { [weak self] accountId, convId in
            self?.openInbox(accountId: accountId, convId: convId.isEmpty ? nil : convId)
        }
        notifier.onReply = { [weak self] accountId, convId, text in
            Task { @MainActor [weak self] in
                guard let self, let session = self.session(accountId) else { return }
                let ok = await session.inbox.send(text, to: convId)
                if !ok { self.notifier.notifyError(title: "Reply not sent", body: session.inbox.composerError ?? "allman send failed") }
            }
        }
        idleEngine.onLoginFinished = { [weak self] ok in if ok { Task { await self?.bootstrap() } } }
    }

    private func session(_ accountId: String?) -> AccountSession? {
        if let accountId, let s = sessions.first(where: { $0.id == accountId }) { return s }
        return current
    }

    // MARK: Bootstrap

    func bootstrap() async {
        ChildRegistry.shared.reapOrphans()
        notifier.setup()
        storeURL = StorePaths.storeURL
        binaryURL = AllmanBinary.resolve()
        refreshAccounts()

        guard !sessions.isEmpty else {
            if binaryURL == nil { idleEngine.markNeedsLogin(reason: nil) }
            idleEngine.markNeedsLogin(reason: "No LinkedIn account in \(storeURL.path)")
            return
        }
        for session in sessions { await start(session) }
    }

    private func start(_ session: AccountSession) async {
        let acct = session.account
        await session.inbox.attach(account: acct, context: session.context)
        session.network.attach(account: acct, context: session.context, inbox: session.inbox)
        session.engine.configure(storeURL: storeURL, account: acct.slug, initialLastSync: acct.auth.lastSyncDate)

        guard acct.auth.isAuthenticated else {
            session.engine.markNeedsLogin(reason: "@\(acct.slug) is signed out")
            return
        }
        // Cookies can be expired even when AUTH.json says authenticated.
        if await cookiesValid(for: session) == false {
            session.engine.markNeedsLogin(reason: "LinkedIn session for @\(acct.slug) expired")
            return
        }
        session.engine.start()
        refreshProfile(session)
    }

    /// Reconcile sessions with the account directories on disk, keeping live ones.
    func refreshAccounts() {
        let found = reader.discoverAccounts()
        var next: [AccountSession] = []
        for acct in found {
            if let existing = sessions.first(where: { $0.id == acct.profileId }) {
                existing.update(account: acct)
                next.append(existing)
            } else {
                next.append(AccountSession(account: acct, reader: reader, storeURL: storeURL))
                appLog.notice("account discovered @\(acct.slug, privacy: .public)")
            }
        }
        for gone in sessions where !next.contains(where: { $0.id == gone.id }) {
            gone.engine.stop()
            gone.inbox.detach()
            gone.network.detach()
        }
        sessions = next
        wire()
        if currentId == nil || !sessions.contains(where: { $0.id == currentId }) {
            // Honour the legacy slug override once, then fall back to the first account.
            let preferred = StorePaths.preferredAccountSlug
            currentId = sessions.first { $0.slug == preferred || $0.id == preferred }?.id ?? sessions.first?.id
            if let currentId { UserDefaults.standard.set(currentId, forKey: Self.currentAccountKey) }
        }
    }

    private func wire() {
        for session in sessions {
            let id = session.id
            session.engine.onListenEvent = { [weak self] ev in self?.handleListen(ev, accountId: id) }
            session.engine.onSyncFinished = { [weak self] _ in self?.refreshAccountAuth(accountId: id) }
            session.engine.onLoginFinished = { [weak self] ok in if ok { Task { await self?.bootstrap() } } }
            session.inbox.onNewInbound = { [weak self] fresh in self?.notifyFromStore(fresh, accountId: id) }
            session.inbox.onReminderDue = { [weak self] snap, snooze in
                let body = snooze.note ?? (snooze.hidden ? "Back in your inbox — you snoozed this thread." : "You asked to come back to this thread.")
                self?.notifier.notifyMessage(accountId: id, convId: snap.record.convId, sender: "Reminder · \(snap.record.displayName)", body: body, urn: "reminder:\(snap.record.convId):\(Int(snooze.until.timeIntervalSince1970))")
            }
        }
    }

    /// Re-read AUTH.json (lastSyncAt moves with every heartbeat/sync; whoami fills the profile).
    func refreshAccountAuth(accountId: String? = nil) {
        for session in sessions where accountId == nil || session.id == accountId {
            guard let auth = reader.readAuth(accountDir: session.account.dir) else { continue }
            let a = session.account
            session.update(account: Account(profileId: a.profileId, slug: a.slug, dir: a.dir, auth: auth))
        }
    }
    func refreshAccountAuth() { refreshAccountAuth(accountId: nil) }

    /// `allman whoami --refresh` once per launch: AUTH.json gets name, headline and
    /// photo (login's browser capture usually leaves them null; the photo URL expires).
    private func refreshProfile(_ session: AccountSession) {
        guard !profileRefreshed.contains(session.id) else { return }
        profileRefreshed.insert(session.id)
        let id = session.id
        Task { @MainActor [weak self] in
            do {
                _ = try await AllmanRunner.run(["whoami", "--refresh", "--json"], context: session.context, timeout: 45)
                self?.refreshAccountAuth(accountId: id)
            } catch let err as AllmanError where err.stderr.contains("unknown command") {
                appLog.notice("allman whoami unavailable (old CLI)")
            } catch {
                appLog.notice("whoami failed for \(session.slug, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func select(accountId: String) {
        guard sessions.contains(where: { $0.id == accountId }), accountId != currentId else { return }
        currentId = accountId
        UserDefaults.standard.set(accountId, forKey: Self.currentAccountKey)
    }

    func restart() {
        for s in sessions { s.engine.stop(); s.inbox.detach() }
        sessions = []
        Task { await bootstrap() }
    }

    func stopAll() {
        for s in sessions { s.engine.stop() }
        idleEngine.stop()
    }

    private struct StatusRow: Decodable {
        let profileId: String?
        let cookiesValid: Bool?
    }

    private func cookiesValid(for session: AccountSession) async -> Bool? {
        guard binaryURL != nil else { return nil }
        do {
            let rows = try await AllmanRunner.runJSON(["status", "--json"], as: [StatusRow].self, context: session.context, timeout: 20)
            return rows.first { $0.profileId == session.id }?.cookiesValid
        } catch {
            return nil // can't tell; let listen/sync surface a real auth failure
        }
    }

    // MARK: Accounts: add / sign out

    /// Another account here uses a proxy, so adding one without a proxy is worth
    /// a moment's thought: this sign-in and the account's traffic go direct.
    private func confirmAddWithoutProxy(proxied names: [String]) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Add this account without a proxy?"
        alert.informativeText = "\(names.joined(separator: ", ")) \(names.count == 1 ? "uses" : "use") a proxy. The new account will sign in and connect directly. "
            + "To give it a proxy, use Settings → Accounts → Options….\n\n"
            + "Don't use this to sign back in to an account that has a proxy: it would sign in directly and remove that proxy. Use the account's Sign In button instead."
        alert.addButton(withTitle: "Sign In Without Proxy")
        alert.addButton(withTitle: "Cancel")
        activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func displayName(forProfileId id: String) -> String {
        sessions.first { $0.id == id }.map { "@\($0.slug)" } ?? id
    }

    /// `allman login` with no account: the browser sign-in creates a new store
    /// directory, and bootstrap picks it up. Existing accounts keep syncing.
    /// The new account's proxy choice is always explicit (see AddAccountLogin).
    func addAccount(proxy: String? = nil, captureSalesNav: Bool = true) {
        guard loginProc == nil else { return }
        guard let bin = AllmanBinary.resolve() else { idleEngine.markNeedsLogin(reason: nil); return }
        let proxiesBefore = AddAccountLogin.savedProxies(in: storeURL)
        let args = AddAccountLogin.arguments(proxy: proxy, captureSalesNav: captureSalesNav, storeHasProxiedAccount: !proxiesBefore.isEmpty)
        let withoutProxy = args.contains("--no-proxy")
        if withoutProxy, !Self.quiet, !confirmAddWithoutProxy(proxied: proxiesBefore.keys.map(displayName(forProfileId:)).sorted()) { return }
        isAddingAccount = true
        let proc = AllmanProcess(binary: bin, arguments: args, storeURL: storeURL, account: nil)
        loginProc = proc
        let before = Set(sessions.map(\.id))
        proc.onExit = { [weak self] code, stderr in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loginProc = nil
                self.isAddingAccount = false
                if code == 0 {
                    await self.bootstrap()
                    // `--no-proxy` clears the saved proxy of whoever signed in. If that
                    // was an existing proxied account, say so: it now connects directly.
                    if withoutProxy {
                        let after = AddAccountLogin.savedProxies(in: self.storeURL)
                        for (id, proxy) in proxiesBefore.sorted(by: { $0.key < $1.key }) where after[id] == nil {
                            self.engine.logExternal(ActivityItem(.warning, "\(self.displayName(forProfileId: id)) no longer uses its proxy",
                                                                 detail: "It was signed in through Add Account without one. To restore \(proxy), run allman login --account … --proxy …"))
                        }
                    }
                    if let added = self.sessions.first(where: { !before.contains($0.id) }) {
                        self.select(accountId: added.id)
                        self.engine.logExternal(ActivityItem(.auth, "Added @\(added.slug)"))
                    }
                } else {
                    let detail = stderr.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) }
                    self.engine.logExternal(ActivityItem(.error, "Adding an account did not complete", detail: detail))
                }
            }
        }
        do { try proc.start() } catch {
            loginProc = nil
            isAddingAccount = false
            engine.logExternal(ActivityItem(.error, "Could not launch sign-in", detail: error.localizedDescription))
        }
    }

    /// `allman logout --account <slug>`: clears the cookies; the directory and
    /// its history stay, and the account shows as signed out until re-authenticated.
    func signOut(_ session: AccountSession) {
        session.engine.stop()
        Task { @MainActor in
            do {
                _ = try await AllmanRunner.run(["logout"], context: session.context, timeout: 30)
            } catch {
                session.engine.logExternal(ActivityItem(.error, "Sign out failed", detail: error.localizedDescription))
            }
            refreshAccountAuth(accountId: session.id)
            session.engine.markNeedsLogin(reason: "@\(session.slug) signed out")
        }
    }

    // MARK: Windows

    func openInbox(convId: String?) { openInbox(accountId: nil, convId: convId) }

    func openInbox(accountId: String?, convId: String?) {
        if let accountId { select(accountId: accountId) }
        if let convId { experience = .messenger; inbox.select(convId, reveal: true) }
        closePanel?()
        activate()
        openInboxWindow?()
    }

    func openSettings() { show(.settings) }

    // MARK: Export

    /// Every conversation (plus labels and notes) as CSV, via a save panel.
    func exportConversationsCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "allman-conversations-\(current?.slug ?? "export").csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let inbox = self.inbox
        let csv = Exporter.conversationsCSV(inbox.snapshots, organizer: inbox.organizer) { inbox.connection(for: $0) }
        do { try csv.write(to: url, atomically: true, encoding: .utf8); inbox.toast = "Exported \(inbox.snapshots.count) conversations" }
        catch { inbox.toast = "Export failed: \(error.localizedDescription)" }
    }

    /// The open thread as Markdown.
    func exportThreadMarkdown() {
        guard let snap = inbox.selected, let dir = inbox.accountDir else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(snap.record.slug ?? snap.record.convId).md"
        panel.allowedContentTypes = [.plainText]
        activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let msgs = inbox.messages[snap.record.convId] ?? reader.readMessages(accountDir: dir, convId: snap.record.convId)
        let md = Exporter.threadMarkdown(snap, messages: msgs, organizer: inbox.organizer, connection: inbox.connection(for: snap.record), me: current?.displayName ?? "Me")
        do { try md.write(to: url, atomically: true, encoding: .utf8); inbox.toast = "Exported thread with \(snap.record.displayName)" }
        catch { inbox.toast = "Export failed: \(error.localizedDescription)" }
    }

    /// Show an experience in the main window (opening it if needed).
    func show(_ experience: Experience) {
        self.experience = experience
        closePanel?()
        activate()
        openInboxWindow?()
    }

    func openNetwork() { show(.network) }

    // MARK: Notifications

    private func handleListen(_ ev: ListenEvent, accountId: String) {
        guard let session = sessions.first(where: { $0.id == accountId }) else { return }
        let inbox = session.inbox
        if ev.event == "read_receipt" {
            // listen already updated RECORD.json when the receipt was ours; FSEvents reloads it.
            return
        }
        if ev.event == "reaction" {
            // The CLI updates the stored message when it can resolve the thread; the
            // open thread is also re-pulled so a reaction removed on linkedin.com disappears here.
            if let sel = inbox.selectedConvId { inbox.refreshRecent(sel, force: true) }
            return
        }
        guard ev.event == "message.received", ev.message?.isFromMe != true else { return }
        guard let convId = ev.conversation?.convId else { return }
        let urn = ev.message?.urn ?? "\(convId):\(Int(ev.timestamp ?? 0))"
        let bare = StoreReader.bareMessageId(urn)
        guard !inbox.readState.hasNotified(bare) else { return }
        // Don't notify about a thread the user is looking at right now.
        if session.id == currentId, inbox.isWindowFocused, inbox.selectedConvId == convId { return }
        inbox.readState.rememberNotified(bare)
        inbox.readState.save()
        lastNotifiedAt[convId] = Int64(ev.timestamp ?? Date().timeIntervalSince1970 * 1000)
        let sender = ev.from?.name ?? ev.conversation?.name ?? "LinkedIn"
        notifier.notifyMessage(accountId: accountId, convId: convId, sender: sender, body: ev.message?.body ?? "", urn: bare)
    }

    /// Messages that landed via sync (missed while offline/asleep) rather than listen.
    private func notifyFromStore(_ fresh: [(ConversationSnapshot, Message)], accountId: String) {
        guard let session = sessions.first(where: { $0.id == accountId }) else { return }
        let inbox = session.inbox
        var pending: [(ConversationSnapshot, Message)] = []
        for (snap, msg) in fresh {
            let bare = StoreReader.bareMessageId(msg.urn)
            if inbox.readState.hasNotified(bare) { continue }
            if let t = lastNotifiedAt[snap.record.convId], abs(t - msg.timestamp) < 3000 { continue }
            if session.id == currentId, inbox.isWindowFocused, inbox.selectedConvId == snap.record.convId { continue }
            pending.append((snap, msg))
        }
        guard !pending.isEmpty else { return }
        for (_, msg) in pending { inbox.readState.rememberNotified(StoreReader.bareMessageId(msg.urn)) }
        inbox.readState.save()
        if pending.count > 3 {
            notifier.notifySummary(count: pending.count, convCount: Set(pending.map { $0.0.record.convId }).count)
        } else {
            for (snap, msg) in pending {
                lastNotifiedAt[snap.record.convId] = msg.timestamp
                notifier.notifyMessage(accountId: accountId, convId: snap.record.convId, sender: snap.record.displayName, body: msg.previewText, urn: StoreReader.bareMessageId(msg.urn))
            }
        }
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                engine.logExternal(ActivityItem(.warning, "Couldn't change Launch at Login", detail: error.localizedDescription))
            }
        }
    }
}

extension SyncEngine {
    /// Lets other components drop a line into the activity trail.
    func logExternal(_ item: ActivityItem) {
        // `log` is private(set); route through a tiny internal mutation.
        appendToLog(item)
    }
}
