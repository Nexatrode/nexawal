import Foundation
import SwiftUI
import UIKit
import MoneroWalletCoreFFI
import Combine
import CryptoKit
import NexaWalLogic

// Receive subaddresses (account 0)
typealias ReceiveSubaddressEntry = StoredSubaddressEntry

@MainActor
class WalletViewModel: ObservableObject {
    // MARK: - Published properties

    @Published var mnemonic: String = ""
    @Published var walletAddress: String = ""
    @Published var totalBalance: UInt64 = 0
    @Published var unlockedBalance: UInt64 = 0

    // Transaction history (transfer-level)
    @Published var transfers: [WalletCoreFFIClient.Transfer] = []
    @Published private(set) var totalHistoryCount = 0
    @Published private(set) var pendingHistoryCount = 0
    @Published private(set) var historyRevision: String?
    var historyWalletId: String { walletId }
    @Published private(set) var historySession = UUID()

    // Receive subaddresses (account 0)
    @Published var receiveSubaddresses: [ReceiveSubaddressEntry] = []
    @Published var selectedReceiveSubaddressIndex: UInt32 = 0

    @Published var isLoading: Bool = false
    @Published var isRefreshing: Bool = false
    @Published var isWalletOpen: Bool = false
    /// True after a stored wallet has passed Keychain/device authentication, even if native
    /// wallet restoration is still queued behind another WalletManager operation.
    @Published private(set) var hasAuthenticatedStoredWallet: Bool = false
    /// Keep the tab tree alive behind the lock screen so an in-flight view task can finish.
    @Published private(set) var retainsWalletShell: Bool = false
    /// True while launch / unlock is probing Keychain (Face ID). Avoids flashing Create/Import.
    @Published var isRestoringSession: Bool
    /// True when a stored wallet exists and unlock was cancelled/failed — prefer Unlock over Create/Import.
    @Published var needsUnlock: Bool = false
    @Published var errorMessage: String?
    @Published private(set) var nodeContact = NodeContactState()
    /// True when the most recent refresh failure was a sync stall (no scan progress for an
    /// extended period, even after falling back to a safer sequential scan) rather than a
    /// generic node-unreachable/connection error. Mirrors the Android "Refresh stalled" signal.
    @Published var syncStalled: Bool = false

    // Keep a handle to the in-flight refresh so the UI can cancel it explicitly.
    private var refreshTask: Task<Void, Never>?

    /// Short iOS background execution window while a refresh is in flight (app switch / lock).
    /// iOS typically grants ~30s; we use it to keep scanning instead of only snapshotting.
    private var syncBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    /// Periodic tip probe + auto-resume while the app is in the foreground.
    private var catchUpTask: Task<Void, Never>?
    private var resumeInProgress = false
    private let catchUpIntervalNanoseconds: UInt64 = 60_000_000_000

    @Published var biometricsEnabled: Bool = false
    @Published var restoreHeight: UInt64 = 0
    @Published var lastScannedHeight: UInt64 = 0
    @Published var chainHeight: UInt64 = 0
    @Published var chainTime: UInt64 = 0
    @Published var scanBlocksPerSecond: Double = 0.0
    /// Trailing-window rate (~30s) so mid-sync stalls are visible alongside the session average.
    @Published var scanBlocksPerSecondRecent: Double = 0.0
    @Published var balanceIsStaleWhileSyncing: Bool = false

    // MARK: - Dependencies

    private let walletManager = WalletManager.shared
    private let storage = WalletStorage.shared

    // While syncing, periodically refresh transfer history so pending/outgoing and new incoming
    // appear without requiring a manual refresh.
    private var lastTransfersPollAt: Date?
    private let transfersPollInterval: TimeInterval = 10.0

    // NexaWal currently supports a single active wallet.
    // We keep the walletId constant and *only* clear persisted data/cache via an explicit replace flow.
    private let walletId = "main_wallet"

    private var storedMetadata: StoredWalletMetadata?
    private var isMainnet: Bool = true
    var explorerMainnet: Bool { isMainnet }
    private var syncStatusPollTask: Task<Void, Never>?
    private var syncPollGeneration = UUID()
    private var balanceSnapshotEpoch = WalletSnapshotEpoch()
    private var isManualRescanInProgress: Bool = false
    private var lastPollingStatus: (chainHeight: UInt64, lastScanned: UInt64)?
    private var didRewindEmptyHistory = false
    private var lastPollingUpdate: Date?
    /// Session-average throughput: blocks scanned since refresh start / wall time since first progress.
    /// Not a burst/instant rate — avoids spikes when a large get_blocks batch lands at once.
    private var scanRateSessionStart: Date?
    private var scanRateSessionScanned: UInt64?
    private var lastScanProgressAt: Date?
    private struct ScanRateSample {
        let at: Date
        let scanned: UInt64
    }
    private var scanRateRecentSamples: [ScanRateSample] = []
    private let scanRateRecentWindow: TimeInterval = 30.0
    private var pendingSyncPollRestart: Bool = false
    private let pollingStagnationInterval: TimeInterval = 5.0
    private var needsRefreshRetryOnNextActive: Bool = false
    /// Invalidates an unlock that finishes after the protected app was backgrounded.
    private var backgroundLockRequested = false
    private var idleLockTask: Task<Void, Never>?
    private let protectedIdleTimeoutNanoseconds: UInt64 = 5 * 60 * 1_000_000_000

    // Single-wallet behavior: track the seed we last opened to avoid accidental destructive operations.
    // NOTE: This is a privacy-preserving fingerprint (SHA256 of normalized mnemonic), not the mnemonic itself.
    private var lastOpenedMnemonicFingerprint: String?

    // While syncing, periodically refresh balance so the UI reflects incoming funds without requiring a manual refresh.
    private var lastBalancePollAt: Date?
    private let balancePollInterval: TimeInterval = 10.0

    // MARK: - Computed flags

    private var hasObservedNetworkTip: Bool {
        chainHeight > restoreHeight || chainTime > 0
    }

    /// UI-facing tip observation (same rule as sync honesty).
    var hasObservedNetworkTipForUI: Bool { hasObservedNetworkTip }

    /// The app shell may be shown after authentication while native wallet work is still queued.
    var showsAuthenticatedShell: Bool { isWalletOpen || hasAuthenticatedStoredWallet }

    /// Wallet-dependent controls remain gated until the native wallet session is ready.
    var walletActionsReady: Bool { isWalletOpen && !isRestoringSession }

    var syncProgress: Double {
        let tol: UInt64 = 3
        guard hasObservedNetworkTip else {
            return 0.0
        }
        // Consider near-tip within tolerance as fully synced
        if chainHeight > 0 && lastScannedHeight + tol >= chainHeight {
            return 1.0
        }

        guard chainHeight > restoreHeight else {
            return 0.0
        }

        let clampedScanned = min(lastScannedHeight, chainHeight)
        let workSpan = chainHeight - restoreHeight
        guard workSpan > 0 else { return 0.0 }

        let completed = clampedScanned > restoreHeight ? (clampedScanned - restoreHeight) : 0
        return min(1.0, Double(completed) / Double(workSpan))
    }

    var remainingBlocks: UInt64 {
        guard hasObservedNetworkTip else {
            return 0
        }
        let tol: UInt64 = 3
        let diff = chainHeight > lastScannedHeight ? (chainHeight - lastScannedHeight) : 0
        // Hide tiny residual near tip
        return diff > tol ? diff : 0
    }

    /// Wait for a sustained scan and suppress an ETA during pauses or large rate swings.
    func remainingScanTime(at now: Date) -> TimeInterval? {
        guard isRefreshing, !syncStalled, remainingBlocks > 0,
              let start = scanRateSessionStart, now.timeIntervalSince(start) >= 15,
              let last = lastScanProgressAt, now.timeIntervalSince(last) < 15,
              scanBlocksPerSecond > 0, scanBlocksPerSecondRecent > 0,
              (0.5...2.0).contains(scanBlocksPerSecondRecent / scanBlocksPerSecond) else { return nil }
        let estimate = Double(remainingBlocks) / ((scanBlocksPerSecond + scanBlocksPerSecondRecent) / 2)
        return (30...604800).contains(estimate) ? estimate : nil
    }

    var isSynced: Bool {
        // Tip must be a real daemon height (not preflight chainHeight ≈ restoreHeight),
        // scanned within tolerance of tip, and not mid-refresh / interrupted.
        // Also require the clean-refresh checkpoint (trustedScannedHeight) to have caught up:
        // cancel/quit can leave lastScanned near tip with only partial discovery.
        guard hasObservedNetworkTip, !isRefreshing, !MoneroConfig.scanInterrupted else {
            return false
        }
        let tol: UInt64 = 3
        guard chainHeight > 0 && lastScannedHeight + tol >= chainHeight else {
            return false
        }
        let trusted = MoneroConfig.trustedScannedHeight
        guard lastScannedHeight <= trusted + tol else {
            return false
        }
        return true
    }

    private var isCaughtUpToTip: Bool {
        guard hasObservedNetworkTip, chainHeight > 0 else { return false }
        let tol: UInt64 = 3
        return lastScannedHeight + tol >= chainHeight
    }

    // MARK: - Init

    init() {
#if DEBUG && targetEnvironment(simulator)
        if LayoutRegressionMode.enabled {
            isRestoringSession = false
            return
        }
#endif
        // Sync probe so the first frame can show an unlock splash instead of Create/Import.
        isRestoringSession = UserDefaults.standard.object(forKey: "wallet.metadata") != nil
        Task { [weak self] in
            await self?.loadStoredWalletOnLaunch()
        }
    }

    // MARK: - Public API

    func piconeroToXMR(_ piconero: UInt64) -> Double {
        Double(piconero) / 1_000_000_000_000.0
    }

    private func formatPiconero(_ piconero: UInt64, decimals: Int) -> String {
        let clampedDecimals = min(max(decimals, 0), 12)
        let whole = piconero / 1_000_000_000_000
        let fractional = piconero % 1_000_000_000_000

        if clampedDecimals == 0 {
            return "\(whole) XMR"
        }

        let trimFactor = (0..<(12 - clampedDecimals)).reduce(UInt64(1)) { partial, _ in
            partial * 10
        }
        let fractionalScaled = fractional / trimFactor
        let fractionalString = String(format: "%0*llu", clampedDecimals, fractionalScaled)
        return "\(whole).\(fractionalString) XMR"
    }

    func formatDisplayPiconero(_ piconero: UInt64) -> String {
        // Keep normal balances compact, but don't make a nonzero amount look
        // like zero just because it is below the six-decimal display unit.
        if piconero > 0 && piconero < 1_000_000 {
            return formatPiconero(piconero, decimals: 12)
        }
        return formatPiconero(piconero, decimals: 6)
    }

    func formatExactPiconero(_ piconero: UInt64) -> String {
        formatPiconero(piconero, decimals: 12)
    }

    func deviceAuthenticationAvailable() async -> Bool {
        await storage.deviceAuthenticationAvailable()
    }

    /// Erase the active wallet only after explicit confirmation in the app shell.
    /// Native shutdown and cache-write suppression happen before any persistent data is removed.
    func wipeWalletAndStartOver() async throws {
        try await walletManager.beginFullWipe()

        walletManager.sessionAuthority.invalidate()
        backgroundLockRequested = true
        balanceSnapshotEpoch.invalidate()
        idleLockTask?.cancel()
        idleLockTask = nil
        stopForegroundCatchUp()
        stopSyncStatusPolling()
        resumeInProgress = false
        isManualRescanInProgress = false
        isRestoringSession = true
        errorMessage = nil
        hasAuthenticatedStoredWallet = false
        retainsWalletShell = false

        let refreshToDrain = refreshTask
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false

        if syncBackgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(syncBackgroundTaskID)
            syncBackgroundTaskID = .invalid
        }
        FiatPriceService.shared.resetForWalletWipe()

        do {
            try await walletManager.wipeWalletData(walletId: walletId)
            await refreshToDrain?.value
            try await storage.clearWallet()

            guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
                throw WalletError.refreshFailed("Could not identify the app’s local preferences to reset.")
            }
            UserDefaults.standard.removePersistentDomain(forName: bundleIdentifier)
            await walletManager.finishFullWipe()

            storedMetadata = nil
            lastOpenedMnemonicFingerprint = nil
            mnemonic = ""
            walletAddress = ""
            totalBalance = 0
            unlockedBalance = 0
            transfers = []
            totalHistoryCount = 0
            pendingHistoryCount = 0
            historyRevision = nil
            historySession = UUID()
            receiveSubaddresses = []
            selectedReceiveSubaddressIndex = 0
            restoreHeight = 0
            lastScannedHeight = 0
            chainHeight = 0
            chainTime = 0
            scanBlocksPerSecond = 0
            scanBlocksPerSecondRecent = 0
            balanceIsStaleWhileSyncing = false
            syncStalled = false
            biometricsEnabled = false
            isMainnet = true
            isWalletOpen = false
            hasAuthenticatedStoredWallet = false
            retainsWalletShell = false
            needsUnlock = false
            isLoading = false
            isRestoringSession = false
            backgroundLockRequested = false
        } catch {
            await refreshToDrain?.value
            await walletManager.finishFullWipe()
            isWalletOpen = false
            isRestoringSession = false
            let hasMetadata = await storage.isWalletStored()
            let hasMnemonic = await storage.hasStoredMnemonic()
            needsUnlock = hasMetadata || hasMnemonic
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func unlockStoredWallet() async {
        guard !isRestoringSession else { return }
        walletManager.sessionAuthority.invalidate()
        backgroundLockRequested = false
        hasAuthenticatedStoredWallet = false
        isRestoringSession = true
        await loadStoredWalletOnLaunch()
    }

    /// Hide the wallet, discard the Swift seed, and remove native spend authority. During iOS's
    /// bounded background window an active refresh may continue with only the private view key.
    /// The protected idle boundary goes further and drops the view key as well.
    func lockForBackground(closeCore: Bool = false) {
        nodeContact.reset()
        walletManager.sessionAuthority.invalidate()
        backgroundLockRequested = true
        guard isWalletOpen || isRestoringSession else { return }
        // Continue only when iOS actually granted a bounded background task. If it did not,
        // retaining the view key would buy no scan time and would extend privacy exposure.
        let continueRefresh = isRefreshing && syncBackgroundTaskID != .invalid
        idleLockTask?.cancel()
        idleLockTask = nil
        snapshotForBackground()
        stopForegroundCatchUp()
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        isManualRescanInProgress = false
        if continueRefresh {
            MoneroConfig.setScanInterrupted(true)
        }
        // There is no privacy benefit to retaining the view key when no scan is active.
        // Protected wallets keep it only for iOS's explicit short background task, then close.
        let shouldCloseCore = closeCore || !continueRefresh
        Task { [walletManager] in
            do {
                if shouldCloseCore {
                    try await walletManager.closeWalletSession()
                } else {
                    try await walletManager.sealForBackground(continueRefresh: continueRefresh)
                }
            } catch {
                WalletDiagnostics.log("⚠️ Wallet lifecycle lock failed: \(error.localizedDescription)")
            }
        }
        mnemonic = ""
        isLoading = false
        lastOpenedMnemonicFingerprint = nil
        isWalletOpen = false
        hasAuthenticatedStoredWallet = false
        isRestoringSession = false
        // Unprotected wallets reload automatically; protected wallets present the unlock surface.
        needsUnlock = biometricsEnabled
        errorMessage = nil
    }

    /// Reset the inactivity timer from root-level touch/drag activity.
    func noteUserInteraction() {
        idleLockTask?.cancel()
        idleLockTask = nil
        guard biometricsEnabled, showsAuthenticatedShell else { return }
        idleLockTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.protectedIdleTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            self.lockForBackground(closeCore: true)
        }
    }

    /// Leave the unlock-only surface so the user can explicitly Create / Import (or replace).
    func preferWalletSetup() {
        retainsWalletShell = false
        needsUnlock = false
    }

    func authenticateForSensitiveAction(prompt: String) async throws {
        try await storage.evaluateBiometricsIfNeeded(prompt: prompt)
    }

    func updateBiometricProtection(enabled: Bool) async {
        guard let metadata = storedMetadata else {
            biometricsEnabled = enabled
            return
        }
        guard !mnemonic.isEmpty else {
            errorMessage = L10n.t("Wallet must be unlocked before changing biometric protection.")
            return
        }

        if metadata.biometricsEnabled && !enabled {
            do {
                try await storage.evaluateBiometricsIfNeeded(prompt: L10n.t("Authenticate to turn off Face ID protection"))
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }

        do {
            let updatedMetadata = StoredWalletMetadata(
                walletId: metadata.walletId,
                restoreHeight: metadata.restoreHeight,
                lastScannedHeight: metadata.lastScannedHeight,
                chainHeight: metadata.chainHeight,
                totalBalance: metadata.totalBalance,
                unlockedBalance: metadata.unlockedBalance,
                mainnet: metadata.mainnet,
                biometricsEnabled: enabled,
                creationDate: metadata.creationDate,
                lastUpdated: Date()
            )
            try await storage.storeWallet(
                mnemonic: mnemonic,
                metadata: updatedMetadata,
                requireBiometrics: enabled
            )
            storedMetadata = updatedMetadata
            biometricsEnabled = enabled
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Derive the receive address for (account 0, selected subaddress minor).
    /// Falls back to the primary address if derivation fails.
    func currentReceiveAddress() -> String {
        // ReceiveView renders its QR/payment URI during view construction, even while its
        // controls are disabled. Never start wallet-core derivation before restoration is ready.
        guard walletActionsReady, !mnemonic.isEmpty else { return walletAddress }
        do {
            return try WalletCoreFFIClient.deriveSubaddressFromMnemonic(
                mnemonic,
                accountIndex: 0,
                subaddressIndex: selectedReceiveSubaddressIndex,
                mainnet: isMainnet
            )
        } catch {
            return walletAddress
        }
    }

    /// Reload the persisted subaddress book and publish it.
    func loadReceiveSubaddresses() async {
#if DEBUG && targetEnvironment(simulator)
        if LayoutRegressionMode.enabled { return }
#endif
        do {
            let book = try await storage.loadSubaddressBook()
            receiveSubaddresses = book.entries
                .filter { $0.accountIndex == 0 }
                .sorted { a, b in
                    if a.subaddressIndex != b.subaddressIndex { return a.subaddressIndex < b.subaddressIndex }
                    return a.createdAt < b.createdAt
                }

            // Ensure selection is valid
            if !receiveSubaddresses.contains(where: { $0.subaddressIndex == selectedReceiveSubaddressIndex }) {
                selectedReceiveSubaddressIndex = 0
            }
        } catch {
            // Best effort; keep UI usable
            receiveSubaddresses = [ReceiveSubaddressEntry(accountIndex: 0, subaddressIndex: 0, label: "Primary", createdAt: Date())]
            selectedReceiveSubaddressIndex = 0
        }
    }

    /// Create a new receive subaddress (account 0), persist it, and select it.
    func createNewReceiveSubaddress(label: String = "") async {
        do {
            let entry = try await storage.createNewReceiveSubaddress(label: label)
            await loadReceiveSubaddresses()
            selectedReceiveSubaddressIndex = entry.subaddressIndex
        } catch {
            errorMessage = L10n.format("Address failed: %@", error.localizedDescription)
        }
    }

    /// Update the label for a receive subaddress and refresh list.
    func updateReceiveSubaddressLabel(subaddressIndex: UInt32, label: String) async {
        do {
            try await storage.updateReceiveSubaddressLabel(subaddressIndex: subaddressIndex, label: label)
            await loadReceiveSubaddresses()
        } catch {
            // Best effort
        }
    }

    /// Returns true if a wallet is persisted on device (metadata exists).
    /// This is the authoritative signal for "Replace existing wallet?" confirmations.
    func hasStoredWallet() async -> Bool {
        do {
            return (try await storage.loadMetadata()) != nil
        } catch {
            return false
        }
    }

    /// Create/replace must not inherit the previous wallet's trusted scan checkpoint.
    private func resetScanTrustForNewWallet() {
        nodeContact.reset()
        balanceSnapshotEpoch.invalidate()
        MoneroConfig.setTrustedScannedHeight(0)
        MoneroConfig.setScanInterrupted(true)
        transfers = []
        totalHistoryCount = 0; pendingHistoryCount = 0; historyRevision = nil; historySession = UUID()
        didRewindEmptyHistory = false
        lastScannedHeight = restoreHeight
        isWalletOpen = false
        WalletDiagnostics.log("🧭 reset scan trust for new wallet")
    }

    func formatXMR(_ amount: Double) -> String {
        let piconero = UInt64(max(amount, 0) * 1_000_000_000_000.0)
        return formatDisplayPiconero(piconero)
    }

    /// Best-effort snapshot for fast resume after backgrounding.
    /// Persists the core scan cache to disk so the next launch can import and continue closer to where it left off.
    func snapshotForBackground() {
        guard isWalletOpen else { return }
        if isRefreshing {
            MoneroConfig.setScanInterrupted(true)
        }
        Task {
            do {
                try await walletManager.snapshotState()
            } catch {
                // Best effort only
                WalletDiagnostics.log("⚠️ Background snapshot failed: \(error.localizedDescription)")
            }
        }
    }

    /// Ask iOS for a brief background window so an in-flight scan can keep making progress
    /// while the user switches apps or glances at another screen.
    ///
    /// This is not multi-hour background sync — when the system expiration handler fires we
    /// snapshot and release the task so the process can suspend cleanly.
    func beginBriefBackgroundSyncIfNeeded() {
        if isRefreshing {
            MoneroConfig.setScanInterrupted(true)
        }
        snapshotForBackground()
        guard isRefreshing else { return }
        guard syncBackgroundTaskID == .invalid else { return }

        syncBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "wallet_sync") { [weak self] in
            Task { @MainActor in
                self?.endBriefBackgroundSync(reason: "expired")
            }
        }
        WalletDiagnostics.log("⏳ brief background sync: began (refresh still running)")
    }

    /// End any outstanding background-sync task. Safe to call from foreground / refresh completion.
    func endBriefBackgroundSync(reason: String) {
        let id = syncBackgroundTaskID
        guard id != .invalid else { return }
        if reason == "expired" {
            // Last chance to persist progress before iOS suspends the process.
            snapshotForBackground()
        }
        // Once the OS-granted window ends there is no remaining background work which
        // justifies keeping even the private view key resident.
        let shouldCloseCore = backgroundLockRequested
        Task { [walletManager] in
            do {
                if shouldCloseCore {
                    try await walletManager.closeWalletSession()
                } else {
                    try await walletManager.pauseBackgroundViewOnlyRefresh()
                }
            } catch {
                WalletDiagnostics.log("⚠️ Background wallet lifecycle end failed: \(error.localizedDescription)")
            }
        }
        syncBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
        WalletDiagnostics.log("⏳ brief background sync: ended (\(reason))")
    }

    /// Replace the existing single wallet with a new mnemonic (destructive).
    /// Call this only after explicit user confirmation.
    func replaceWallet(
        mnemonic rawMnemonic: String,
        restoreHeight: UInt64 = 0,
        mainnet: Bool = true,
        requireBiometrics: Bool = false
    ) async {
        do {
            try await walletManager.archivePendingSendForReplacement(walletId: walletId)
        } catch {
            errorMessage = "Could not preserve pending-send recovery data. Wallet replacement was stopped."
            return
        }
        // Clear persisted metadata + mnemonic first
        do {
            try await storage.clearWallet()
        } catch {
            // Continue: we can still attempt to open, but stale state may require a full rescan.
            WalletDiagnostics.log("⚠️ Failed to clear stored wallet data during replace: \(error.localizedDescription)")
        }

        await walletManager.deletePersistedScanCache(walletId: walletId)
        resetScanTrustForNewWallet()

        await createWallet(
            mnemonic: rawMnemonic,
            restoreHeight: restoreHeight,
            mainnet: mainnet,
            requireBiometrics: requireBiometrics
        )
    }

    /// Create/import a wallet in the single-wallet slot.
    /// This is non-destructive: it does NOT clear any existing persisted wallet data.
    /// Use `replaceWallet(...)` when the user has explicitly confirmed replacement.
    func createWallet(
        mnemonic rawMnemonic: String,
        restoreHeight: UInt64 = 0,
        mainnet: Bool = true,
        requireBiometrics: Bool = false
    ) async {
        let authority = walletManager.sessionAuthority
        authority.invalidate()
        let token = authority.token()
        backgroundLockRequested = false
        isRestoringSession = true
        defer { if authority.accepts(token) { isRestoringSession = false; isLoading = false } }
        let normalizedMnemonic = rawMnemonic
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")

        guard !normalizedMnemonic.isEmpty else {
            errorMessage = L10n.t("Mnemonic cannot be empty.")
            return
        }

        isLoading = true
        errorMessage = nil

        do {
            let address = try await walletManager.derivePrimaryAddress(
                mnemonic: normalizedMnemonic,
                mainnet: mainnet
            )
            try authority.check(token)

            await walletManager.deletePersistedScanCache(walletId: walletId)
            resetScanTrustForNewWallet()

            try await walletManager.openWallet(
                mnemonic: normalizedMnemonic,
                walletId: walletId,
                restoreHeight: restoreHeight,
                mainnet: mainnet,
                importCache: false,
                sessionToken: token
            )
            try authority.check(token)
            try await walletManager.resetScanStateForNewWallet(from: restoreHeight)
            try authority.check(token)

            isMainnet = mainnet
            mnemonic = normalizedMnemonic
            walletAddress = address
            biometricsEnabled = requireBiometrics
            self.restoreHeight = restoreHeight

            // Load receive subaddresses for this wallet session.
            await loadReceiveSubaddresses()
            try authority.check(token)
            lastScannedHeight = restoreHeight
            chainHeight = restoreHeight
            chainTime = 0
            totalBalance = 0
            unlockedBalance = 0
            retainsWalletShell = true
            isWalletOpen = true
            needsUnlock = false

            // Record the active wallet fingerprint for replacement detection/telemetry (non-destructive).
            lastOpenedMnemonicFingerprint = Self.mnemonicFingerprint(normalizedMnemonic)

            let metadata = StoredWalletMetadata(
                walletId: walletId,
                restoreHeight: restoreHeight,
                lastScannedHeight: restoreHeight,
                chainHeight: restoreHeight,
                totalBalance: 0,
                unlockedBalance: 0,
                mainnet: mainnet,
                biometricsEnabled: requireBiometrics
            )
            storedMetadata = metadata

            // Persistence is authoritative: if we can't store the wallet, we should not continue,
            // otherwise the user will appear "synced" but lose the wallet on next launch.
            do {
                try await storage.storeWallet(
                    mnemonic: normalizedMnemonic,
                    metadata: metadata,
                    requireBiometrics: requireBiometrics
                )
                try authority.check(token)
            } catch {
                guard authority.accepts(token) else { return }
                let message = L10n.format("Wallet persistence failed: %@", error.localizedDescription)
                WalletDiagnostics.log("⚠️ \(message)")
                errorMessage = message
                isWalletOpen = false
                retainsWalletShell = false
                mnemonic = ""
                try? await walletManager.closeWalletSession()
                return
            }

            await refreshWallet()
        } catch {
            guard authority.accepts(token) else { return }
            errorMessage = error.localizedDescription
            isWalletOpen = false
            retainsWalletShell = false
            mnemonic = ""
            try? await walletManager.closeWalletSession()
        }

        isLoading = false
    }

    /// Cancel any in-flight scan and refresh against the currently saved node/policy.
    /// Call after persisting network settings. No-op if no wallet is open.
    func applyNetworkAndReconnect() async {
        nodeContact.reset()
        guard isWalletOpen else { return }
        if isRefreshing || refreshTask != nil {
            cancelRefresh()
            await walletManager.cancelRefresh()
        }
        await refreshWallet()
    }

    /// Match the distinct stall error thrown by WalletManager after sequential fallback fails.
    /// Avoid broad "timeout" matching — that would mislabel ordinary network timeouts as stalls.
    private static func isStallMessage(_ message: String) -> Bool {
        message.lowercased().contains("sync stalled")
    }

    func refreshWallet() async {
        guard isWalletOpen, !isManualRescanInProgress else { return }

        // If one is already running, don't start another.
        if refreshTask != nil { return }
        let contactGeneration = nodeContact.generation
        let contactRoute = nodeContactRoute
        let authority = walletManager.sessionAuthority
        let token = authority.token()

        balanceSnapshotEpoch.invalidate()
        balanceIsStaleWhileSyncing = true
        isRefreshing = true
        MoneroConfig.setScanInterrupted(true)
        errorMessage = nil
        syncStalled = false
        resetScanRateSession()
        startSyncStatusPolling()

        // Run refresh in a tracked task so we can cancel it via `cancelRefresh()`.
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // This task already runs on the main actor. Do not enqueue delayed cleanup
                // that could clear the handle/flags of a subsequent refresh.
                if authority.accepts(token) {
                    self.stopSyncStatusPolling(clearThroughput: false)
                    self.isRefreshing = false
                    self.refreshTask = nil
                    self.endBriefBackgroundSync(reason: "refresh-done")
                }
            }

            do {
                let status = try await self.walletManager.refreshWallet()
                try await self.finishSuccessfulRefresh(status: status, context: "refresh_done", sessionToken: token,
                    contactGeneration: contactGeneration, contactRoute: contactRoute)
            } catch is CancellationError {
                guard authority.accepts(token) else { return }
                // User-cancelled refresh: keep UI calm; polling teardown happens in defer.
                self.errorMessage = nil
                self.syncStalled = false
            } catch {
                guard authority.accepts(token), !Task.isCancelled else { return }
                MoneroConfig.setScanInterrupted(true)
                self.balanceIsStaleWhileSyncing = true
                let message = L10n.format("Refresh failed: %@", error.localizedDescription)
                self.errorMessage = message
                self.syncStalled = Self.isStallMessage(message)
            }
        }
    }

    /// Publish one final native snapshot before dropping the UI spinner. Successful native
    /// completion, not `isSynced` (which requires that spinner to be off), authorizes zero.
    private func finishSuccessfulRefresh(status: WalletCoreFFIClient.SyncStatus, context: String,
        sessionToken: UInt64, contactGeneration: UUID, contactRoute: [String]) async throws {
        let authority = walletManager.sessionAuthority
        let token = sessionToken
        try authority.check(token)
        balanceSnapshotEpoch.invalidate()
        let epoch = balanceSnapshotEpoch.token
        let polling = syncStatusPollTask
        stopSyncStatusPolling(clearThroughput: false)
        await polling?.value
        try authority.check(token)

        let snapshot = try await walletManager.completedRefreshSnapshot()
        try authority.check(token)
        guard balanceSnapshotEpoch.accepts(epoch) else { throw CancellationError() }
        guard snapshot.status.lastScanned >= status.lastScanned else {
            throw WalletError.statusFailed("Scan changed before its final snapshot was published")
        }
        let authoritative = BalanceSnapshotPolicy.completedRefreshIsAuthoritative(
            nativeIdle: true,
            chainHeight: snapshot.status.chainHeight,
            lastScannedHeight: snapshot.status.lastScanned,
            restoreHeight: snapshot.status.restoreHeight,
            transferCount: snapshot.history.totalCount
        )

        // No suspension between publishing history, balance, and their checkpoint decision.
        applySyncStatus(snapshot.status)
        applyTransfersIfAllowed(snapshot.history, context: context,
            completedRefreshAuthoritative: authoritative)
        MoneroConfig.setTrustedScannedHeight(authoritative ? lastScannedHeight : restoreHeight)
        MoneroConfig.setScanInterrupted(!authoritative)
        applyBalanceSnapshot(total: snapshot.total, unlocked: snapshot.unlocked,
            allowAuthoritativeZero: authoritative)
        if contactRoute == nodeContactRoute {
            nodeContact.recordSuccessfulContact(generation: contactGeneration, at: Date())
        }
        FiatPriceService.shared.recordSeenTransfers(snapshot.history.transfers.map { seenTransfer($0) })
        await persistMetadataUpdate(sessionToken: token)
        try authority.check(token)
        logObservedOutputsSummary(context: context)
    }

    func resumeOnForeground() {
        guard isWalletOpen else {
            if backgroundLockRequested, !biometricsEnabled, storedMetadata != nil {
                backgroundLockRequested = false
                isRestoringSession = true
                Task { [weak self] in
                    await self?.loadStoredWalletOnLaunch()
                }
            }
            return
        }
        startForegroundCatchUp()
        if MoneroConfig.scanInterrupted || needsRefreshRetryOnNextActive {
            resumeOnDidBecomeActive()
            return
        }
        guard !isRefreshing else { return }
        // Already at tip: still reload balance/transfers from core. History is not persisted in
        // SwiftUI state across launches, and a backgrounded refresh can finish without the UI
        // ever publishing rows (Android loads snapshots on open; iOS previously skipped this).
        if isSynced {
            Task { [weak self] in
                await self?.updateBalance()
                await self?.reloadTransfersFromCore(context: "foreground_synced")
            }
            return
        }

        Task { [weak self] in
            await self?.refreshWallet()
        }
    }

    /// Start periodic tip checks while the app is active. Stops on background.
    func startForegroundCatchUp() {
        guard isWalletOpen else { return }
        guard catchUpTask == nil else { return }
        catchUpTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkTipAndResumeIfNeeded()
                try? await Task.sleep(nanoseconds: self?.catchUpIntervalNanoseconds ?? 60_000_000_000)
            }
        }
    }

    func stopForegroundCatchUp() {
        nodeContact.cancelProbe()
        catchUpTask?.cancel()
        catchUpTask = nil
    }

    /// Probe daemon tip; if we are behind and idle, start a refresh.
    private var nodeContactRoute: [String] {
        [MoneroConfig.scanNodeURL(), MoneroConfig.networkPolicy.rawValue,
         MoneroConfig.i2pHTTPProxyAddress ?? ""]
    }

    func checkTipAndResumeIfNeeded() async {
        guard isWalletOpen else { return }
        guard !isRefreshing else { return }
        guard let probe = nodeContact.beginProbe() else { return }
        defer { nodeContact.cancel(probe: probe) }
        let authority = walletManager.sessionAuthority
        let session = authority.token()
        let route = nodeContactRoute

        do {
            let baseURL = MoneroConfig.scanNodeURL()
            let proxy: String? = (MoneroConfig.networkPolicy == .i2p) ? MoneroConfig.i2pHTTPProxyAddress : nil
            let info = try await MoneroDaemonClient.getInfo(
                baseURL: baseURL,
                proxyAddress: proxy,
                timeout: MoneroConfig.daemonProbeTimeout
            )
            guard !Task.isCancelled, isWalletOpen, authority.accepts(session),
                  route == nodeContactRoute, nodeContact.accepts(probe) else { return }
            nodeContact.succeed(probe: probe, at: Date())
            let tip = max(info.height, info.targetHeight)
            if tip > chainHeight {
                WalletDiagnostics.log("🧭 Catch-up tip advanced: chainHeight \(chainHeight) -> \(tip)")
                chainHeight = tip
            }
        } catch {
            guard !Task.isCancelled, isWalletOpen, authority.accepts(session),
                  route == nodeContactRoute, nodeContact.accepts(probe) else { return }
            nodeContact.fail(probe: probe)
            // Non-fatal: still try resume from last-known tip if we already know we are behind.
            WalletDiagnostics.log("⚠️ Catch-up tip probe failed: \(error.localizedDescription)")
        }

        guard !Task.isCancelled, isWalletOpen, authority.accepts(session), route == nodeContactRoute else { return }
        guard !isRefreshing else { return }
        // Cursor ahead of last clean checkpoint → same as interrupted tip (partial history).
        let trusted = MoneroConfig.trustedScannedHeight
        if lastScannedHeight > trusted + 3 {
            WalletDiagnostics.log("🧭 Catch-up: lastScanned=\(lastScannedHeight) ahead of trusted=\(trusted); resuming")
            await resumeInterruptedScanIfNeeded()
            return
        }
        if MoneroConfig.scanInterrupted || !isSynced {
            WalletDiagnostics.log("🧭 Catch-up starting refresh (lastScanned=\(lastScannedHeight) chainHeight=\(chainHeight) interrupted=\(MoneroConfig.scanInterrupted))")
            await resumeInterruptedScanIfNeeded()
        }
    }

    func markNeedsRefreshRetryIfInitialSyncInterrupted() {
        guard isWalletOpen else { return }
        guard isRefreshing else { return }

        MoneroConfig.setScanInterrupted(true)
        needsRefreshRetryOnNextActive = true
        WalletDiagnostics.log("🧭 markNeedsRefreshRetryIfInitialSyncInterrupted set retry flag (lastScanned=\(lastScannedHeight) restoreHeight=\(restoreHeight))")
    }

    func resumeOnDidBecomeActive() {
        guard isWalletOpen else { return }

        let force = MoneroConfig.scanInterrupted || needsRefreshRetryOnNextActive
        if !force && isSynced { return }

        let shouldForceRetry = force || isRefreshing
        if shouldForceRetry {
            needsRefreshRetryOnNextActive = false
            let refreshToJoin = refreshTask
            cancelRefresh()
            Task { [weak self] in
                guard let self else { return }
                await self.walletManager.cancelRefresh()
                await refreshToJoin?.value
                await self.resumeInterruptedScanIfNeeded()
            }
            return
        } else {
            needsRefreshRetryOnNextActive = false
        }

        guard !isRefreshing else { return }

        Task { [weak self] in
            await self?.resumeInterruptedScanIfNeeded()
        }
    }

    /// If a prior refresh was killed mid-scan and the cache now looks like tip, rewind
    /// to the trusted checkpoint while preserving older outputs and ledger history.
    private func resumeInterruptedScanIfNeeded() async {
        guard isWalletOpen else { return }
        // Foreground notifications and the tip probe can both request resume. Never rewind
        // under a new worker started by the other request while this one was awaiting cancel.
        guard refreshTask == nil, !isRefreshing, !resumeInProgress else { return }
        resumeInProgress = true
        defer { resumeInProgress = false }
        let trusted = MoneroConfig.trustedScannedHeight
        let aheadOfCheckpoint = lastScannedHeight > trusted + 3
        let emptyHistoryAtTip =
            !didRewindEmptyHistory &&
            (MoneroConfig.scanInterrupted || aheadOfCheckpoint) &&
            isCaughtUpToTip &&
            chainHeight > restoreHeight &+ 10_000 &&
            totalHistoryCount == 0
        if let rewindHeight = ScanRecoveryPolicy.rewindHeight(
            caughtUpToTip: isCaughtUpToTip,
            scanInterrupted: MoneroConfig.scanInterrupted,
            cursorAheadOfTrusted: aheadOfCheckpoint,
            emptyHistoryAtTip: emptyHistoryAtTip,
            originalRestoreHeight: restoreHeight,
            trustedScannedHeight: trusted,
            lastScannedHeight: lastScannedHeight
        ) {
            WalletDiagnostics.log("🧭 incomplete scan looks at tip; preserving rewind to \(rewindHeight) (originalRestore=\(restoreHeight) lastScanned=\(lastScannedHeight) tip=\(chainHeight) trusted=\(trusted) interrupted=\(MoneroConfig.scanInterrupted))")
            do {
                try await walletManager.rewindInterruptedScanPreservingHistory(
                    to: rewindHeight, expectedRestoreHeight: restoreHeight)
                if emptyHistoryAtTip {
                    didRewindEmptyHistory = true
                }
            } catch {
                MoneroConfig.setScanInterrupted(true)
                errorMessage = L10n.format("Rescan failed: %@", error.localizedDescription)
                WalletDiagnostics.log("⚠️ Interrupted-scan rewind failed: \(error.localizedDescription)")
                return
            }
        }
        await refreshWallet()
    }

    /// Cancel an in-flight refresh. WalletManager keeps the task active until the native
    /// scanner reaches a terminal state and its final checkpoint is safe to persist.
    /// Always leave scanInterrupted=true so we never treat a partial cache as a clean sync.
    func cancelRefresh(userInitiated: Bool = false) {
        guard isRefreshing else { return }
        balanceSnapshotEpoch.invalidate()
        balanceIsStaleWhileSyncing = true
        MoneroConfig.setScanInterrupted(true)
        // userInitiated is retained for call-site diagnostics only.
        _ = userInitiated

        // Diagnostic: help identify *who* is triggering cancel (button tap vs lifecycle vs preemption).
        // Swift doesn't provide a cheap full backtrace here, but call-site file/line is still useful.
        let callsite = "\(#fileID):\(#line) \(#function)"
        WalletDiagnostics.log("🛑 VM cancelRefresh() invoked (callsite=\(callsite) userInitiated=\(userInitiated)) isRefreshing=\(isRefreshing) hasTask=\(refreshTask != nil)")

        refreshTask?.cancel()

        Task { await walletManager.cancelRefresh() }
        stopSyncStatusPolling(clearThroughput: true)
    }

    /// Pull transfer history from the open walletcore instance into UI state.
    /// Safe to call anytime a wallet is open (after cache import, after refresh, on foreground).
    private func reloadTransfersFromCore(context: String) async {
        guard isWalletOpen else { return }
        let epoch = balanceSnapshotEpoch.token
        let id = walletId
        do {
            let page = try await Task.detached(priority: .userInitiated) {
                try WalletCoreFFIClient.queryTransfers(walletId: id, query: .init(limit: 10))
            }.value
            guard !Task.isCancelled, isWalletOpen, balanceSnapshotEpoch.accepts(epoch) else { return }
            applyTransfersIfAllowed(page, context: context)
            FiatPriceService.shared.recordSeenTransfers(page.transfers.map { seenTransfer($0) })
        } catch {
            WalletDiagnostics.log("History preview unavailable: \(error.localizedDescription)")
        }
    }

    private func applyTransfersIfAllowed(_ page: WalletCoreFFIClient.HistoryPage, context: String,
                                        completedRefreshAuthoritative: Bool = false) {
        guard page.walletId == walletId else { return }
        let shouldReplace = TransferHistoryPolicy.shouldReplaceTransfers(
            existingCount: totalHistoryCount, newCount: page.totalCount,
            refreshing: isRefreshing, caughtUpToTip: isCaughtUpToTip,
            scanInterrupted: MoneroConfig.scanInterrupted,
            lastScannedHeight: lastScannedHeight,
            trustedScannedHeight: MoneroConfig.trustedScannedHeight,
            completedRefreshAuthoritative: completedRefreshAuthoritative
        )
        guard shouldReplace else { return }
        transfers = page.transfers
        totalHistoryCount = page.totalCount
        pendingHistoryCount = page.pendingCount
        historyRevision = page.revision
        if page.totalCount > 0 { didRewindEmptyHistory = false }
    }

    /// Update balance without refreshing (quick check)
    func updateBalance() async {
        guard isWalletOpen else { return }
        let epoch = balanceSnapshotEpoch.token

        do {
            if let status = try? await walletManager.getSyncStatus() {
                guard !Task.isCancelled, balanceSnapshotEpoch.accepts(epoch) else { return }
                applySyncStatus(status)
            }

            let balance = try await walletManager.getBalance()
            guard !Task.isCancelled, balanceSnapshotEpoch.accepts(epoch) else { return }
            applyBalanceSnapshot(
                total: balance.total,
                unlocked: balance.unlocked,
                allowAuthoritativeZero: isSynced
            )

            await persistMetadataUpdate { metadata in
                metadata.totalBalance = balance.total
                metadata.unlockedBalance = balance.unlocked
            }
        } catch {
            guard !Task.isCancelled, balanceSnapshotEpoch.accepts(epoch) else { return }
            errorMessage = L10n.format("Failed to get balance: %@", error.localizedDescription)
        }
    }

    func rescan(from height: UInt64) async {
        guard isWalletOpen, !isManualRescanInProgress else { return }
        guard !mnemonic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = L10n.t("Rescan failed: mnemonic is unavailable.")
            return
        }
        let authority = walletManager.sessionAuthority
        let token = authority.token()
        let contactGeneration = nodeContact.generation
        let contactRoute = nodeContactRoute
        // Claim the manual operation before the first await, so repeated taps cannot
        // start overlapping resets while the old refresh is draining.
        isManualRescanInProgress = true
        defer { if authority.accepts(token) { isManualRescanInProgress = false } }

        await WalletRescanLifecycle.run(authority: authority, token: token, cancelRefresh: {
            guard self.isRefreshing || self.refreshTask != nil else { return }
            let refreshToJoin = refreshTask
            cancelRefresh()
            await walletManager.cancelRefresh()
            await refreshToJoin?.value
        }, begin: {
            balanceSnapshotEpoch.invalidate()
            isRefreshing = true
            MoneroConfig.setScanInterrupted(true)
            errorMessage = nil
            syncStalled = false
            // No seed copy or assignment is needed: the manager resets the existing core.
            restoreHeight = height
            lastScannedHeight = height
            chainHeight = max(chainHeight, height)
            totalBalance = 0
            unlockedBalance = 0
            transfers = []
            totalHistoryCount = 0; pendingHistoryCount = 0; historyRevision = nil; historySession = UUID()
            didRewindEmptyHistory = false
            balanceIsStaleWhileSyncing = true
            resetScanRateSession()
            startSyncStatusPolling()
        }, scan: {
            try await walletManager.rescan(from: height, sessionToken: token)
        }, finish: { status in
            try await finishSuccessfulRefresh(status: status, context: "rescan_done", sessionToken: token,
                contactGeneration: contactGeneration, contactRoute: contactRoute)
        }, cleanup: {
            stopSyncStatusPolling(clearThroughput: false)
            isRefreshing = false
        }, failure: { error in
            MoneroConfig.setScanInterrupted(true)
            let message = L10n.format("Rescan failed: %@", error.localizedDescription)
            errorMessage = message
            syncStalled = Self.isStallMessage(message)
        })
    }

    func getVersion() -> String {
        WalletCoreFFIClient.version()
    }

    // MARK: - Private helpers

    private func resetScanRateSession() {
        scanRateSessionStart = nil
        scanRateSessionScanned = nil
        lastScanProgressAt = nil
        scanRateRecentSamples.removeAll(keepingCapacity: true)
        scanBlocksPerSecond = 0.0
        scanBlocksPerSecondRecent = 0.0
    }

    private func startSyncStatusPolling() {
        syncStatusPollTask?.cancel()
        let generation = UUID()
        syncPollGeneration = generation
        let epoch = balanceSnapshotEpoch.token
        pendingSyncPollRestart = false
        lastPollingStatus = (chainHeight: chainHeight, lastScanned: lastScannedHeight)
        lastPollingUpdate = Date()
        // Keep session-average baseline across poll restarts so batch landings don't look like 800 blk/s.
        lastBalancePollAt = nil
        lastTransfersPollAt = nil
        syncStatusPollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let status = try await self.walletManager.getSyncStatus()

                    // Update sync status (and compute scan rate) on the main actor.
                    let shouldRestart = await MainActor.run { () -> Bool in
                        guard !Task.isCancelled, self.balanceSnapshotEpoch.accepts(epoch) else { return true }
                        self.applySyncStatus(status)
                        let now = Date()
                        let tuple = (chainHeight: status.chainHeight, lastScanned: status.lastScanned)
                        if self.lastPollingStatus?.chainHeight != tuple.chainHeight ||
                            self.lastPollingStatus?.lastScanned != tuple.lastScanned {
                            let prev = self.lastPollingStatus
                            let prevUpdate = self.lastPollingUpdate
                            if let prev = prev, let lastUpdate = prevUpdate {
                                let db = status.lastScanned >= prev.lastScanned ? (status.lastScanned - prev.lastScanned) : 0

                                if db > 0 {
                                    self.lastScanProgressAt = now

                                    if self.scanRateSessionStart == nil || self.scanRateSessionScanned == nil {
                                        self.scanRateSessionStart = lastUpdate
                                        self.scanRateSessionScanned = prev.lastScanned
                                    }

                                    if let sessionStart = self.scanRateSessionStart,
                                       let sessionScanned = self.scanRateSessionScanned {
                                        let sessionDt = now.timeIntervalSince(sessionStart)
                                        let sessionDb = status.lastScanned >= sessionScanned
                                            ? (status.lastScanned - sessionScanned)
                                            : 0

                                        // Overall session average (not per-batch burst).
                                        if sessionDb > 0, sessionDt >= 0.5 {
                                            self.scanBlocksPerSecond = Double(sessionDb) / sessionDt
                                        }
                                    }

                                    // Trailing ~30s window for near-term health (stalls / save pauses).
                                    self.scanRateRecentSamples.append(
                                        ScanRateSample(at: now, scanned: status.lastScanned)
                                    )
                                    self.scanRateRecentSamples.removeAll {
                                        now.timeIntervalSince($0.at) > self.scanRateRecentWindow
                                    }
                                    if let first = self.scanRateRecentSamples.first,
                                       let last = self.scanRateRecentSamples.last,
                                       self.scanRateRecentSamples.count >= 2 {
                                        let recentDt = last.at.timeIntervalSince(first.at)
                                        let recentDb = last.scanned >= first.scanned
                                            ? (last.scanned - first.scanned)
                                            : 0
                                        if recentDb > 0, recentDt >= 0.5 {
                                            self.scanBlocksPerSecondRecent = Double(recentDb) / recentDt
                                        }
                                    }
                                }
                                // Keep last session average while a fetch batch is in flight.
                            }
                            self.lastPollingStatus = tuple
                            self.lastPollingUpdate = now
                            return false
                        }
                        if !self.isSynced,
                           !self.isManualRescanInProgress,
                           let lastUpdate = self.lastPollingUpdate,
                           now.timeIntervalSince(lastUpdate) > self.pollingStagnationInterval {
                            self.lastPollingUpdate = now
                            self.pendingSyncPollRestart = true
                            return true
                        }
                        return false
                    }
                    if shouldRestart {
                        break
                    }

                    // While syncing, refresh balances every 10 seconds so the UI updates during long scans.
                    // This is rate-limited and skipped when already synced.
                    let shouldPollBalance: Bool = await MainActor.run {
                        guard !self.isSynced else { return false }
                        let now = Date()
                        if let last = self.lastBalancePollAt {
                            return now.timeIntervalSince(last) >= self.balancePollInterval
                        }
                        return true
                    }

                    if shouldPollBalance {
                        do {
                            let balance = try await self.walletManager.getBalance()
                            await MainActor.run {
                                guard !Task.isCancelled, self.balanceSnapshotEpoch.accepts(epoch) else { return }
                                self.applyBalanceSnapshot(
                                    total: balance.total,
                                    unlocked: balance.unlocked,
                                    allowAuthoritativeZero: self.isSynced
                                )
                                self.lastBalancePollAt = Date()
                            }
                            guard !Task.isCancelled, self.balanceSnapshotEpoch.accepts(epoch) else { break }
                            await self.persistMetadataUpdate { metadata in
                                metadata.totalBalance = balance.total
                                metadata.unlockedBalance = balance.unlocked
                            }
                        } catch {
                            // Ignore intermittent balance fetch errors during sync; final refresh will update balances.
                        }
                    }

                    // While syncing, refresh transfer history every 10 seconds (rate-limited) so the UI shows
                    // newly discovered incoming transfers and pending outgoing items without manual refresh.
                    let shouldPollTransfers: Bool = await MainActor.run {
                        guard !self.isSynced else { return false }
                        let now = Date()
                        if let last = self.lastTransfersPollAt {
                            return now.timeIntervalSince(last) >= self.transfersPollInterval
                        }
                        return true
                    }

                    if shouldPollTransfers {
                        let id = self.walletId
                        let page = try? await Task.detached(priority: .utility) {
                            try WalletCoreFFIClient.queryTransfers(walletId: id, query: .init(limit: 10))
                        }.value
                        if let page {
                            guard !Task.isCancelled, self.balanceSnapshotEpoch.accepts(epoch) else { break }
                            self.applyTransfersIfAllowed(page, context: "poll")
                            self.lastTransfersPollAt = Date()
                            FiatPriceService.shared.recordSeenTransfers(page.transfers.map { self.seenTransfer($0) })
                        }
                    }
                } catch {
                    break
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            await MainActor.run {
                // A cancelled poll must not tear down or restart a newer polling task.
                guard self.syncPollGeneration == generation else { return }
                if self.pendingSyncPollRestart {
                    self.pendingSyncPollRestart = false
                    self.syncStatusPollTask = nil
                    self.startSyncStatusPolling()
                } else {
                    self.syncStatusPollTask = nil
                    self.lastPollingStatus = nil
                    self.lastPollingUpdate = nil
                    self.lastScanProgressAt = nil
                    self.lastBalancePollAt = nil
                    self.lastTransfersPollAt = nil
                }
            }
        }
    }

    private func stopSyncStatusPolling(clearThroughput: Bool = true) {
        syncPollGeneration = UUID()
        syncStatusPollTask?.cancel()
        syncStatusPollTask = nil
        lastPollingStatus = nil
        lastPollingUpdate = nil
        lastScanProgressAt = nil
        if clearThroughput {
            scanRateSessionStart = nil
            scanRateSessionScanned = nil
            scanRateRecentSamples.removeAll(keepingCapacity: true)
            scanBlocksPerSecond = 0.0
            scanBlocksPerSecondRecent = 0.0
        }
        pendingSyncPollRestart = false
    }

    private func applySyncStatus(_ status: WalletCoreFFIClient.SyncStatus) {
        let normalizedChainHeight = max(status.chainHeight, status.restoreHeight, status.lastScanned)
        let normalizedRestoreHeight = min(status.restoreHeight, normalizedChainHeight)
        let normalizedLastScanned = min(max(status.lastScanned, normalizedRestoreHeight), normalizedChainHeight)

        chainHeight = normalizedChainHeight
        if status.chainTime > 0 {
            chainTime = status.chainTime
        }
        restoreHeight = normalizedRestoreHeight
        lastScannedHeight = normalizedLastScanned
        // Keep session-average throughput visible after reaching tip; reset only on next refresh/cancel.
    }

    private func applyMetadataSnapshot(_ metadata: StoredWalletMetadata) async {
        balanceSnapshotEpoch.invalidate()
        var snapshot = metadata
        let normalizedChainHeight = max(snapshot.chainHeight, snapshot.lastScannedHeight, snapshot.restoreHeight)
        let normalizedRestoreHeight = min(snapshot.restoreHeight, normalizedChainHeight)
        let normalizedLastScanned = min(max(snapshot.lastScannedHeight, normalizedRestoreHeight), normalizedChainHeight)

        snapshot.chainHeight = normalizedChainHeight
        snapshot.restoreHeight = normalizedRestoreHeight
        snapshot.lastScannedHeight = normalizedLastScanned

        storedMetadata = snapshot

        restoreHeight = normalizedRestoreHeight
        chainHeight = normalizedChainHeight
        lastScannedHeight = normalizedLastScanned
        totalBalance = snapshot.totalBalance
        unlockedBalance = snapshot.unlockedBalance
        // Stored UI metadata is a last-known balance, not proof that the imported core cache
        // or a resumed scan has caught up. This trust must be re-established on every launch.
        balanceIsStaleWhileSyncing = true
        biometricsEnabled = snapshot.biometricsEnabled
        chainTime = 0
        isMainnet = snapshot.mainnet

        do {
            try await storage.saveMetadataOnly(snapshot)
        } catch WalletStorageError.walletNotStored {
            // Ignore: nothing persisted yet.
        } catch {
            WalletDiagnostics.log("⚠️ Failed to persist normalized metadata: \(error)")
        }
    }

    private func persistMetadataUpdate(sessionToken: UInt64? = nil,
        _ mutate: ((inout StoredWalletMetadata) -> Void)? = nil) async {
        do {
            if storedMetadata == nil {
                let metadata = try await storage.loadMetadata()
                if let sessionToken { try walletManager.sessionAuthority.check(sessionToken) }
                storedMetadata = metadata
            }
            if let sessionToken { try walletManager.sessionAuthority.check(sessionToken) }
            guard var metadata = storedMetadata else { return }

            mutate?(&metadata)
            metadata.totalBalance = totalBalance
            metadata.unlockedBalance = unlockedBalance
            metadata.lastScannedHeight = lastScannedHeight
            metadata.restoreHeight = restoreHeight
            metadata.chainHeight = max(chainHeight, max(lastScannedHeight, restoreHeight))
            metadata.biometricsEnabled = biometricsEnabled
            metadata.mainnet = isMainnet
            metadata.lastUpdated = Date()

            storedMetadata = metadata
            try await storage.saveMetadataOnly(metadata)
        } catch WalletStorageError.walletNotStored {
            // Nothing to persist yet.
        } catch {
            WalletDiagnostics.log("⚠️ Metadata persistence failed: \(error)")
        }
    }

    private func loadStoredWalletOnLaunch() async {
        let authority = walletManager.sessionAuthority
        let token = authority.token()
        defer { if authority.accepts(token) { isRestoringSession = false; isLoading = false } }
        do {
            guard let metadata = try await storage.loadMetadata() else {
                needsUnlock = false
                return
            }

            isLoading = true
            errorMessage = nil
            await applyMetadataSnapshot(metadata)
            try authority.check(token)

            let mnemonic = try await storage.loadMnemonic(prompt: L10n.t("Authenticate to unlock nexawal"))
            guard !backgroundLockRequested else {
                isLoading = false
                needsUnlock = true
                return
            }
            try authority.check(token)
            self.mnemonic = mnemonic
            // Face ID/Keychain authentication has succeeded. The shell can be shown now;
            // wallet actions stay disabled until the serialized native restoration finishes.
            hasAuthenticatedStoredWallet = true
            noteUserInteraction()
            lastOpenedMnemonicFingerprint = Self.mnemonicFingerprint(mnemonic)
            let normalizedWords = mnemonic
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
            WalletDiagnostics.log("🧭 loadStoredWalletOnLaunch metadata walletId=\(metadata.walletId) restoreHeight=\(metadata.restoreHeight) mainnet=\(metadata.mainnet) biometricsEnabled=\(metadata.biometricsEnabled)")
            WalletDiagnostics.log("🧭 loadStoredWalletOnLaunch mnemonic fingerprint=\(lastOpenedMnemonicFingerprint ?? "(nil)") words=\(normalizedWords.count)")

            do {
                let address = try await walletManager.derivePrimaryAddress(
                    mnemonic: mnemonic,
                    mainnet: metadata.mainnet
                )
                try authority.check(token)
                walletAddress = address
                WalletDiagnostics.log("🧭 loadStoredWalletOnLaunch derived primary address prefix=\(String(address.prefix(12)))")
            } catch {
                WalletDiagnostics.log("⚠️ loadStoredWalletOnLaunch derivePrimaryAddress failed: \(error)")
                throw error
            }

            // Load receive subaddresses for this wallet session.
            await loadReceiveSubaddresses()
            try authority.check(token)

            // A background lock retains at most view-only authority. After Keychain/user-presence
            // authentication, restore spend authority to that exact wallet. A fully closed idle
            // session follows the ordinary open + cache import path.
            if await walletManager.isWalletOpen() {
                try await walletManager.unsealWallet(mnemonic: mnemonic, walletId: walletId, sessionToken: token)
                WalletDiagnostics.log("🧭 loadStoredWalletOnLaunch unsealed authenticated core session walletId=\(walletId)")
            } else {
                do {
                    try await walletManager.openWallet(
                        mnemonic: mnemonic,
                        walletId: walletId,
                        restoreHeight: metadata.restoreHeight,
                        mainnet: metadata.mainnet,
                        sessionToken: token
                    )
                    WalletDiagnostics.log("🧭 loadStoredWalletOnLaunch openWallet succeeded walletId=\(walletId)")
                } catch {
                    WalletDiagnostics.log("⚠️ loadStoredWalletOnLaunch openWallet failed: \(error)")
                    throw error
                }
            }

            try authority.check(token)
            retainsWalletShell = true
            isWalletOpen = true
            needsUnlock = false
            startForegroundCatchUp()

            let balanceEpoch = balanceSnapshotEpoch.token
            // Cached UI heights must not authorize zero before we have inspected the actual
            // imported core state (the cache could be missing, rejected, or behind metadata).
            let coreStatus = try? await walletManager.getSyncStatus()
            if let coreStatus, !Task.isCancelled, balanceSnapshotEpoch.accepts(balanceEpoch) {
                applySyncStatus(coreStatus)
            }
            if let balance = try? await walletManager.getBalance(),
               !Task.isCancelled, balanceSnapshotEpoch.accepts(balanceEpoch) {
                applyBalanceSnapshot(
                    total: balance.total,
                    unlocked: balance.unlocked,
                    allowAuthoritativeZero: coreStatus != nil && isSynced
                )
            }

            if !Task.isCancelled, balanceSnapshotEpoch.accepts(balanceEpoch) {
                await persistMetadataUpdate()
            }

            // Match Android: after cache import, publish transfers from core even before a
            // new refresh finishes (or when we already look synced and skip a full rescan).
            await reloadTransfersFromCore(context: "launch_after_open")

            await resumeInterruptedScanIfNeeded()
        } catch is CancellationError {
            // Background cleanup owns native teardown. Never publish or clear a newer unlock.
            return
        } catch let storageError as WalletStorageError {
            guard authority.accepts(token) else { return }
            hasAuthenticatedStoredWallet = false
            switch storageError {
            case .cancelled:
                errorMessage = nil
                needsUnlock = true
            default:
                errorMessage = storageError.localizedDescription
                needsUnlock = true
            }
        } catch {
            guard authority.accepts(token) else { return }
            hasAuthenticatedStoredWallet = false
            WalletDiagnostics.log("⚠️ Failed to load stored wallet: \(error)")
            errorMessage = error.localizedDescription
            needsUnlock = true
        }

        if authority.accepts(token), needsUnlock {
            mnemonic = ""
            lastOpenedMnemonicFingerprint = nil
            isWalletOpen = false
            hasAuthenticatedStoredWallet = false
            try? await walletManager.closeWalletSession()
        }
        if authority.accepts(token) { isLoading = false }
    }

    private static func mnemonicFingerprint(_ mnemonic: String) -> String {
        let normalized = mnemonic
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func applyBalanceSnapshot(total: UInt64, unlocked: UInt64, allowAuthoritativeZero: Bool) {
        let knownTotal = max(totalBalance, storedMetadata?.totalBalance ?? 0)
        let knownUnlocked = max(unlockedBalance, storedMetadata?.unlockedBalance ?? 0)
        let decision = BalanceSnapshotPolicy.decide(
            knownTotal: knownTotal, knownUnlocked: knownUnlocked,
            proposedTotal: total, proposedUnlocked: unlocked,
            authoritative: allowAuthoritativeZero
        )
        balanceIsStaleWhileSyncing = decision.provisional
        if !decision.apply {
            WalletDiagnostics.log("🧭 Preserving known nonzero balance while sync state is not authoritative (knownTotal=\(knownTotal) proposedTotal=0)")
            return
        }

        totalBalance = total
        unlockedBalance = unlocked
    }

    private func seenTransfer(_ row: WalletCoreFFIClient.Transfer) -> (txid: String, timestampSeconds: Int64?) {
        guard let ts = row.timestamp, ts > 0 else {
            return (row.txid, nil)
        }
        return (row.txid, Int64(ts))
    }

    private func logObservedOutputsSummary(context: String) {
        do {
            let envelope = try WalletCoreFFIClient.observedOutputs(walletId: walletId)
            let spentCount = envelope.outputs.filter(\.spent).count
            let unspent = envelope.outputs.filter { !$0.spent }
            let unspentTotal = unspent.reduce(UInt64(0)) { $0 &+ $1.amount }
            let unlockedUnspentTotal = unspent.filter(\.unlocked).reduce(UInt64(0)) { $0 &+ $1.amount }
            WalletDiagnostics.log("🧾 outputs_summary context=\(context) wallet_id=\(walletId) rows=\(envelope.outputs.count) spent=\(spentCount) unspent=\(unspent.count) unspent_total=\(unspentTotal) unlocked_unspent_total=\(unlockedUnspentTotal)")
        } catch {
            WalletDiagnostics.log("⚠️ outputs_summary_failed context=\(context) wallet_id=\(walletId) error=\(error.localizedDescription)")
        }
    }
}
