import Foundation
import Observation
import UIKit

/// Syncing your library through Google Drive, as Settings shows it. Syncs
/// when Pearl Forge opens or comes back, a few seconds after each change,
/// when you pull down in History or Reading, and when you leave the app.
@MainActor
@Observable
final class DriveSync {
    private(set) var isLinked = GoogleTokens.shared.isLinked
    private(set) var isLinking = false
    private(set) var isSyncing = false
    /// "Syncing 3 of 40 recordings…" while it runs.
    private(set) var progress: String?
    private(set) var problem: String?
    private(set) var lastSynced: Date? = UserDefaults.standard.object(forKey: lastSyncedKey) as? Date
    private(set) var accountName: String? = UserDefaults.standard.string(forKey: accountKey)
    private(set) var lastReport: SyncReport?

    var isAvailable: Bool { GoogleDrive.clientID != nil }

    private let library: RecordingLibrary
    @ObservationIgnored private let signIn = GoogleSignIn()
    @ObservationIgnored private var syncAgain = false
    @ObservationIgnored private var scheduled: Task<Void, Never>?

    private static let lastSyncedKey = "driveLastSynced"
    private static let accountKey = "driveAccountName"

    /// What the sync remembers about both sides (never your recordings).
    nonisolated static var stateFolder: URL {
        URL.applicationSupportDirectory.appending(path: "DriveSync", directoryHint: .isDirectory)
    }

    init(library: RecordingLibrary) {
        self.library = library
        library.onLocalChange = { [weak self] in self?.syncSoon() }
        library.syncNow = { [weak self] in await self?.sync() }
    }

    // MARK: Linking

    func link() async {
        problem = nil
        isLinking = true
        defer { isLinking = false }
        do {
            try await signIn.link()
            isLinked = true
            accountName = try? await client.accountName()
            UserDefaults.standard.set(accountName, forKey: Self.accountKey)
            await sync()
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }

    /// Stops syncing. Your recordings stay on this device and in Drive.
    func unlink() async {
        scheduled?.cancel()
        await GoogleTokens.shared.signOut()
        try? FileManager.default.removeItem(at: Self.stateFolder)
        UserDefaults.standard.removeObject(forKey: Self.lastSyncedKey)
        UserDefaults.standard.removeObject(forKey: Self.accountKey)
        isLinked = false
        lastSynced = nil
        accountName = nil
        lastReport = nil
        problem = nil
    }

    // MARK: Syncing

    /// Syncs a few seconds after a change, so a burst of changes syncs once.
    func syncSoon() {
        guard isLinked else { return }
        scheduled?.cancel()
        scheduled = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await sync()
        }
    }

    func sync() async {
        guard isLinked, isAvailable else { return }
        guard !isSyncing else {
            syncAgain = true
            return
        }
        guard !library.isMoving else { return }
        isSyncing = true
        problem = nil
        // Keeps going for a little while if you leave Pearl Forge mid-sync.
        let background = UIApplication.shared.beginBackgroundTask(withName: "Sync with Google Drive")
        defer {
            UIApplication.shared.endBackgroundTask(background)
            isSyncing = false
            progress = nil
        }
        repeat {
            syncAgain = false
            let library = self.library
            let model = self
            let engine = LibrarySync(
                root: library.root, stateFolder: Self.stateFolder, drive: client,
                onChange: { name in await library.reload(name) },
                progress: { text in await model.show(text) })
            do {
                let report = try await engine.run()
                lastReport = report
                lastSynced = Date()
                UserDefaults.standard.set(lastSynced, forKey: Self.lastSyncedKey)
                if let (name, reason) = report.failed.first.map({ ($0.key, $0.value) }) {
                    let title = library.entry(name)?.displayTitle ?? name
                    problem = report.failed.count == 1
                        ? "“\(title)” didn't sync: \(reason)"
                        : "\(report.failed.count) recordings didn't sync, including “\(title)”: \(reason)"
                }
            } catch let error as GoogleAuthError where error.signedOut {
                isLinked = GoogleTokens.shared.isLinked
                problem = error.localizedDescription
                return
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .notConnectedToInternet {
                problem = "No internet connection; Pearl Forge will sync when you're back online."
                return
            } catch {
                problem = error.localizedDescription
                return
            }
        } while syncAgain
    }

    private func show(_ text: String) {
        progress = text
    }

    private var client: DriveClient {
        DriveClient { refresh in try await GoogleTokens.shared.token(refresh: refresh) }
    }
}
