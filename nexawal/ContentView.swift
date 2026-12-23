//
//  ContentView.swift
//  nexawal
//
//  Created by steve on 12/1/25.
//

import SwiftUI
import UIKit
import NexaWalLogic

enum MainTab: String, Hashable {
    case wallet
    case receive
    case send
    case history
    case settings

    var title: String {
        switch self {
        case .wallet: return L10n.t("Wallet")
        case .receive: return L10n.t("Receive")
        case .send: return L10n.t("Send")
        case .history: return L10n.t("Transactions")
        case .settings: return L10n.t("Settings")
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .wallet: return "1"
        case .history: return "2"
        case .receive: return "3"
        case .send: return "4"
        case .settings: return ","
        }
    }

    var neonTitle: String { title.uppercased() }

    var systemImage: String {
        switch self {
        case .wallet: return "house.fill"
        case .receive: return "qrcode"
        case .send: return "paperplane.fill"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "gearshape.fill"
        }
    }

    /// `qrcode` draws shorter than the other tab symbols. A title stacked under the
    /// raw image sits higher than Wallet, Send, and Settings, which is obvious on
    /// a 375pt phone. Every icon is centered in the same canvas so the row lines up.
    func tabBarIcon(weight: UIImage.SymbolWeight) -> UIImage {
        TabBarIcon.image(systemName: systemImage, weight: weight)
    }
}

private enum TabBarIcon {
    static let canvas = CGSize(width: 32, height: 26)
    private static var cache: [String: UIImage] = [:]

    static func image(systemName: String, weight: UIImage.SymbolWeight) -> UIImage {
        let key = "\(systemName)-\(weight.rawValue)"
        if let cached = cache[key] { return cached }
        let config = UIImage.SymbolConfiguration(pointSize: 20, weight: weight)
        let symbol = UIImage(systemName: systemName, withConfiguration: config)
        let rendered = UIGraphicsImageRenderer(size: canvas).image { _ in
            guard let symbol else { return }
            symbol.withTintColor(.black).draw(in: CGRect(
                x: (canvas.width - symbol.size.width) / 2,
                y: (canvas.height - symbol.size.height) / 2,
                width: symbol.size.width,
                height: symbol.size.height
            ))
        }.withRenderingMode(.alwaysTemplate)
        cache[key] = rendered
        return rendered
    }
}

struct ContentView: View {
    @ObservedObject var viewModel: WalletViewModel
    var onWipeRequested: () -> Void = {}
    @AppStorage(MoneroConfig.userDefaultsTechnoThemeKey) private var technoThemeEnabled: Bool = MoneroConfig.defaultTechnoThemeEnabled
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTab = MainTab.wallet
    // Keep in-progress form drafts above the authenticated/locked surface switch. A Face ID
    // relock may replace that surface while a slow native preview is still completing.
    @State private var sendDraft = SendFormDraft()
    @State private var receiveDraft = ReceiveFormDraft()

    var body: some View {
        Group {
            if viewModel.retainsWalletShell || viewModel.showsAuthenticatedShell {
                ZStack {
                    MainTabView(
                        viewModel: viewModel,
                        selectedTab: $selectedTab,
                        sendDraft: $sendDraft,
                        receiveDraft: $receiveDraft,
                        onWipeRequested: onWipeRequested
                    )
                        .opacity(viewModel.showsAuthenticatedShell ? 1 : 0)
                        .allowsHitTesting(viewModel.showsAuthenticatedShell)
                        .accessibilityHidden(!viewModel.showsAuthenticatedShell)

                    if !viewModel.showsAuthenticatedShell {
                        lockedWalletSurface
                            .zIndex(1)
                    }
                }
            } else {
                lockedWalletSurface
            }
        }
        // Techno Theme ON = neon terminal look; OFF (default) = standard look.
        .classicTheme(enabled: technoThemeEnabled, colorScheme: colorScheme)
        .task {
            // WalletViewModel handles loading any stored wallet on launch.
        }
        // Keep the display awake during an active scan so a full sync can finish with the
        // app open on a table. iOS will still suspend once the user backgrounds the app.
        .onChange(of: viewModel.isRefreshing) { _, refreshing in
            UIApplication.shared.isIdleTimerDisabled = refreshing
        }
        .onChange(of: viewModel.historySession) { _, _ in
            // A new wallet or explicit rescan invalidates the old recipient/payment context.
            // An ordinary relock preserves drafts. SendView separately invalidates approval.
            sendDraft = SendFormDraft()
            receiveDraft = ReceiveFormDraft()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder
    private var lockedWalletSurface: some View {
        if viewModel.isRestoringSession {
            UnlockingWalletView()
        } else if viewModel.needsUnlock {
            UnlockExistingWalletView(viewModel: viewModel, onWipeRequested: onWipeRequested)
        } else {
            WalletCreationView(viewModel: viewModel)
        }
    }
}

/// Shown while Keychain / Face ID unlock runs so Create/Import does not flash.
private struct UnlockingWalletView: View {
    @Environment(\.classicUI) private var classicUI
    @Environment(\.classicPalette) private var classicPalette

    var body: some View {
        ZStack {
            (classicPalette?.background ?? Color(.systemBackground))
                .ignoresSafeArea()
            VStack(spacing: 16) {
                if classicUI {
                    Text("nexawal")
                        .font(.system(.title2, design: .monospaced).weight(.bold))
                        .foregroundStyle(classicPalette?.accent ?? .primary)
                }
                ProgressView()
                    .tint(classicPalette?.accent ?? .accentColor)
                Text(L10n.t("Unlocking…"))
                    .font(classicUI ? .system(.body, design: .monospaced) : .body)
                    .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.t("Unlocking…"))
    }
}

/// Unlock-only surface after Face ID cancel (or unlock failure) when a stored wallet exists.
private struct UnlockExistingWalletView: View {
    @ObservedObject var viewModel: WalletViewModel
    var onWipeRequested: () -> Void
    @Environment(\.classicUI) private var classicUI
    @Environment(\.classicPalette) private var classicPalette

    var body: some View {
        ZStack {
            (classicPalette?.background ?? Color(.systemBackground))
                .ignoresSafeArea()
            VStack(spacing: 20) {
                if classicUI {
                    Text("nexawal")
                        .font(.system(.title2, design: .monospaced).weight(.bold))
                        .foregroundStyle(classicPalette?.accent ?? .primary)
                } else {
                    Text("nexawal")
                        .font(.title2.weight(.bold))
                }

                Text(L10n.t("Unlock Existing Wallet"))
                    .font(classicUI ? .system(.body, design: .monospaced) : .body)
                    .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
                    .multilineTextAlignment(.center)

                if let error = viewModel.errorMessage {
                    Text(error)
                        .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                        .foregroundStyle(classicPalette?.danger ?? .red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Button {
                    Task { await viewModel.unlockStoredWallet() }
                } label: {
                    HStack(spacing: 10) {
                        if viewModel.isLoading {
                            ProgressView()
                                .tint(classicUI ? (classicPalette?.background ?? .black) : .white)
                        }
                        Text(viewModel.isLoading ? L10n.t("Unlocking Wallet...") : L10n.t("Unlock Existing Wallet"))
                            .font(classicUI ? .system(.body, design: .monospaced).weight(.semibold) : .body.weight(.semibold))
                    }
                    .frame(maxWidth: 320)
                    .padding(.vertical, 12)
                    .padding(.horizontal, 16)
                }
                .buttonStyle(.borderedProminent)
                .tint(classicPalette?.accent ?? .accentColor)
                .disabled(viewModel.isLoading)

                Button {
                    viewModel.preferWalletSetup()
                } label: {
                    Text(L10n.t("Create or Import instead"))
                        .font(classicUI ? .system(.footnote, design: .monospaced) : .footnote)
                }
                .disabled(viewModel.isLoading)
                .foregroundStyle(classicPalette?.secondaryText ?? .secondary)

                Button(role: .destructive, action: onWipeRequested) {
                    Label(L10n.t("Wipe wallet and start over"), systemImage: "trash")
                        .font(classicUI ? .system(.footnote, design: .monospaced) : .footnote)
                }
                .disabled(viewModel.isLoading)
            }
            .padding()
        }
        .accessibilityElement(children: .contain)
    }
}

/// Native adaptive navigation on new iOS; retain legacy iPhone/iPad/Catalyst chrome.
struct MainTabView: View {
    @ObservedObject var viewModel: WalletViewModel
    @Binding var selectedTab: MainTab
    @Binding var sendDraft: SendFormDraft
    @Binding var receiveDraft: ReceiveFormDraft
    var onWipeRequested: () -> Void = {}
    @Environment(\.classicUI) private var classicUI
    @Environment(\.classicPalette) private var classicPalette
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    private var tabs: [MainTab] {
        usesSplitNavigation ? [.wallet, .history, .receive, .send, .settings] : [.wallet, .receive, .send, .settings]
    }

    private var usesSplitNavigation: Bool {
#if targetEnvironment(macCatalyst)
        true
#else
        horizontalSizeClass == .regular && verticalSizeClass == .regular
#endif
    }

    var body: some View {
        // A concrete host anchors the native Duo sidebar presentation across tab
        // changes. A transparent Group can leave its toggle without a presenter.
        ZStack {
#if !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *) {
                nativeTabNavigation
            } else {
                legacyNavigation
            }
#else
            legacyNavigation
#endif
        }
        .background((classicPalette?.background ?? Color(.systemBackground)).ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            if viewModel.showsAuthenticatedShell && !viewModel.walletActionsReady {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(classicPalette?.accent ?? .accentColor)
                    Text(L10n.neon(
                        "Finishing the current wallet operation. Wallet actions are paused until it completes.",
                        classicUI: classicUI
                    ))
                        .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                        .foregroundStyle(classicPalette?.primaryText ?? .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: classicUI ? 4 : 12))
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(L10n.t("Finishing the current wallet operation. Wallet actions are paused until it completes."))
            }
        }
        .onChange(of: usesSplitNavigation) { _, expanded in
            if !expanded && selectedTab == .history { selectedTab = .wallet }
        }
        .onChange(of: selectedTab) {
            viewModel.noteUserInteraction()
        }
    }

    private var legacyNavigation: some View {
        Group {
            if usesSplitNavigation {
                NavigationSplitView(columnVisibility: .constant(.all)) {
                    Group {
                        if classicUI {
                            technoSidebar
                        } else {
                            standardSidebar
                        }
                    }
                    .navigationSplitViewColumnWidth(min: 170, ideal: 205, max: 260)
                    .toolbar(removing: .sidebarToggle)
                } detail: {
                    tabRoot
                        .toolbar(removing: .sidebarToggle)
                }
                .navigationSplitViewStyle(.balanced)
                .tint(classicPalette?.accent ?? .accentColor)
            } else {
                customCompactTabNavigation
            }
        }
    }

    /// Use explicit actions instead of `List(selection:)` so Catalyst mouse clicks always
    /// update the shared tab state, including when returning from a pushed wallet screen.
    private var standardSidebar: some View {
        let palette = classicPalette ?? ClassicPalette.standard(colorScheme: colorScheme)
        return List {
            ForEach(tabs, id: \.self) { tab in
                let selected = selectedTab == tab
                Button {
                    selectedTab = tab
                    viewModel.noteUserInteraction()
                } label: {
                    Label(tab.title, systemImage: tab.systemImage)
                        .foregroundStyle(selected ? palette.ctaText : palette.primaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(palette.accent)
                            }
                        }
                }
                .buttonStyle(.plain)
                .keyboardShortcut(tab.shortcut, modifiers: .command)
                .hoverEffect(.highlight)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
            }
            lockButton
        }
        .listStyle(.sidebar)
        .navigationTitle("nexawal")
    }

    @ViewBuilder
    private var lockButton: some View {
        if viewModel.biometricsEnabled && viewModel.showsAuthenticatedShell {
            Button {
                viewModel.lockForBackground(closeCore: true)
            } label: {
                Label(L10n.neon("Lock wallet", classicUI: classicUI), systemImage: "lock")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("l", modifiers: .command)
            .hoverEffect(.highlight)
            .foregroundStyle(classicPalette?.accent ?? .accentColor)
        }
    }

    /// Match iOS/Android techno tab colors: neon green on black, no solid green/white selection pill.
    private var technoSidebar: some View {
        let palette = classicPalette ?? ClassicPalette.resolve(colorScheme: .dark)
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("nexawal")
                        .font(.system(.title3, design: .monospaced).weight(.bold))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 16)
                        .padding(.top, 18)
                        .padding(.bottom, 12)

                    ForEach(tabs, id: \.self) { tab in
                        let selected = selectedTab == tab
                        Button {
                            selectedTab = tab
                            viewModel.noteUserInteraction()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: tab.systemImage)
                                    .font(.system(size: 17, weight: selected ? .semibold : .regular))
                                    .frame(width: 22, alignment: .center)
                                Text(tab.neonTitle)
                                    .font(.system(.body, design: .monospaced).weight(selected ? .semibold : .regular))
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(selected ? palette.accent : palette.secondaryText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(selected ? palette.panel : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8)
                        .keyboardShortcut(tab.shortcut, modifiers: .command)
                        .hoverEffect(.highlight)
                        .accessibilityLabel(tab.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            lockButton.padding(.horizontal, 20).padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.background.ignoresSafeArea())
    }

    @ViewBuilder
    private var tabRoot: some View {
        tabContent(for: selectedTab)
    }

    @ViewBuilder
    private func tabContent(for tab: MainTab) -> some View {
        Group {
            switch tab {
            case .wallet:
                WalletView(viewModel: viewModel, selectedTab: $selectedTab)
            case .receive:
                ReceiveView(viewModel: viewModel, draft: $receiveDraft)
            case .send:
                SendView(viewModel: viewModel, draft: $sendDraft)
            case .history:
                NavigationStack {
                    TransactionsView(viewModel: viewModel, isRoot: true)
                }
            case .settings:
                SettingsView(viewModel: viewModel, onWipeRequested: onWipeRequested)
            }
        }
        // This modifier is scoped to each page so native/custom tab controls remain usable.
        .disabled(!viewModel.walletActionsReady)
    }

    private var customCompactTabNavigation: some View {
        VStack(spacing: 0) {
            tabRoot
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            NeonTabBar(
                tabs: tabs,
                selectedTab: $selectedTab,
                classicUI: classicUI,
                palette: classicPalette
            )
        }
    }

    @available(iOS 27.1, *)
    private var nativeTabNavigation: some View {
        TabView(selection: $selectedTab) {
            ForEach(tabs, id: \.self) { tab in
                tabContent(for: tab)
                    .tabItem {
                        Label {
                            Text(classicUI ? tab.neonTitle : tab.title)
                                .font(classicUI
                                    ? .system(.caption2, design: .monospaced).weight(.semibold)
                                    : .body)
                                .lineLimit(1)
                                .frame(height: 22, alignment: .center)
                        } icon: {
                            Image(uiImage: tab.tabBarIcon(weight: .regular))
                                .renderingMode(.template)
                        }
                    }
                    .tag(tab)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .defaultTabBarPlacement(horizontalSizeClass == .regular ? .sidebar : .tabBar)
        .defaultAdaptableTabBarPlacement(.sidebar)
        .tint(classicPalette?.accent ?? .accentColor)
        .toolbarBackground(
            classicPalette?.panel ?? Color(.secondarySystemBackground),
            for: .tabBar
        )
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(classicUI ? .dark : colorScheme, for: .tabBar)
    }
}

private struct NeonTabBar: View {
    let tabs: [MainTab]
    @Binding var selectedTab: MainTab
    let classicUI: Bool
    let palette: ClassicPalette?

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(palette?.border.opacity(classicUI ? 0.45 : 0) ?? Color(.separator))
                .frame(height: classicUI ? 1 : 0.33)

            HStack(alignment: .top, spacing: 0) {
                ForEach(tabs, id: \.self) { tab in
                    let selected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        VStack(spacing: 4) {
                            Image(uiImage: tab.tabBarIcon(weight: selected ? .semibold : .regular))
                                .renderingMode(.template)
                                .frame(width: TabBarIcon.canvas.width, height: TabBarIcon.canvas.height)
                                .accessibilityHidden(true)
                            Text(classicUI ? tab.neonTitle : tab.title)
                                .font(
                                    classicUI
                                        ? .system(.caption2, design: .monospaced).weight(.semibold)
                                        : .caption.weight(selected ? .semibold : .medium)
                                )
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .foregroundStyle(itemColor(selected: selected))
                        .frame(maxWidth: .infinity, alignment: .top)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 4)
            .background(barBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private var barBackground: Color {
        palette?.panel ?? Color(.secondarySystemBackground)
    }

    private func itemColor(selected: Bool) -> Color {
        guard let palette else { return selected ? Color.accentColor : Color.secondary }
        return selected ? palette.accent : palette.secondaryText
    }
}

#Preview {
    ContentView(viewModel: WalletViewModel())
}
