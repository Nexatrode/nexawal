import SwiftUI
import NexaWalLogic

struct SendView: View {
    @ObservedObject var viewModel: WalletViewModel
    @ObservedObject private var fiatPrices = FiatPriceService.shared

    @Environment(\.classicUI) private var classicUI
    @Environment(\.classicPalette) private var classicPalette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("walletAmountsHidden") private var walletAmountsHidden = false

    // Inputs
    private let form: Binding<SendFormDraft>
    @Binding private var toAddress: String
    @Binding private var amountXMR: String
    @Binding private var amountInputMode: AmountInputMode
    @Binding private var paymentDescription: String
    @Binding private var paymentRecipientName: String
    @State private var suppressDestinationChange: Bool = false

    // Keep the quote out of the editable draft. Dismissing the sheet drops approval.
    private struct PaymentReview: Identifiable, Equatable {
        let id: UInt64
        let intent: SendPreviewIntent
        let amount: UInt64
        let fee: UInt64
    }

    @State private var isMaxMode = false
    @State private var isSending = false
    @State private var review: PaymentReview?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewEpoch: UInt64 = 0
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var showScanner: Bool = false

    // Subaddress send selection (account 0 only for MVP)
    @Binding private var fromSubaddressMinor: UInt32
    @Binding private var sendFromSubaddressEnabled: Bool
    @State private var subaddressUnlockedOverride: UInt64?
    @State private var isLoadingSubaddressBalance = false
    @State private var subaddressBalanceLoadFailed = false
    @State private var subaddressBalanceRequestID = 0

    // Outputs
    @State private var sentTxid: String?
    @State private var sentFeePiconero: UInt64?

    private let ringLength: UInt8 = 16
    private let walletManager = WalletManager.shared

    init(viewModel: WalletViewModel, draft: Binding<SendFormDraft>) {
        self.viewModel = viewModel
        form = draft
        _toAddress = draft.toAddress
        _amountXMR = draft.amount
        _amountInputMode = draft.amountMode
        _paymentDescription = draft.paymentDescription
        _paymentRecipientName = draft.recipientName
        _fromSubaddressMinor = draft.fromSubaddressMinor
        _sendFromSubaddressEnabled = draft.sendFromSubaddressEnabled
    }

    private func availablePiconero() -> UInt64? {
        if sendFromSubaddressEnabled {
            return subaddressUnlockedOverride
        }
        return viewModel.unlockedBalance
    }

    private func availableLabel() -> String {
        if sendFromSubaddressEnabled {
            return L10n.t("Available (selected subaddress)")
        }
        return L10n.t("Available")
    }

    private func refreshSubaddressBalanceIfNeeded() async {
        subaddressBalanceRequestID &+= 1
        let requestID = subaddressBalanceRequestID
        guard sendFromSubaddressEnabled else {
            subaddressUnlockedOverride = nil
            isLoadingSubaddressBalance = false
            subaddressBalanceLoadFailed = false
            return
        }
        let requestedMinor = fromSubaddressMinor
        // A balance fetched for the previous subaddress is not valid while the
        // newly selected source is being queried.
        subaddressUnlockedOverride = nil
        isLoadingSubaddressBalance = true
        subaddressBalanceLoadFailed = false
        do {
            let bal = try await walletManager.getBalance(fromSubaddressMinor: requestedMinor)
            guard requestID == subaddressBalanceRequestID,
                  sendFromSubaddressEnabled,
                  fromSubaddressMinor == requestedMinor else { return }
            subaddressUnlockedOverride = bal.unlocked
            subaddressBalanceLoadFailed = false
        } catch {
            guard requestID == subaddressBalanceRequestID,
                  sendFromSubaddressEnabled,
                  fromSubaddressMinor == requestedMinor else { return }
            // Never show the wallet-wide balance as the selected subaddress balance.
            subaddressUnlockedOverride = nil
            subaddressBalanceLoadFailed = true
        }
        guard requestID == subaddressBalanceRequestID else { return }
        isLoadingSubaddressBalance = false
    }

    var body: some View {
        NavigationStack {
            AdaptiveFormScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    toAddressField
                    amountField
                    availableBalance
                    paymentUriDetails

                    if let info = infoMessage {
                        Text(info)
                            .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                            .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
                    }

                    if let err = errorMessage {
                        Text(err)
                            .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                            .foregroundColor(classicPalette?.danger ?? .red)
                    }

                    if let txid = sentTxid, let fee = sentFeePiconero {
                        sentSection(txid: txid, fee: fee)
                            .transition(.opacity)
                    }

                    reviewAction
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: sentTxid)
                .padding()
                .frame(maxWidth: 580)
            }
            .disabled(isSending || review != nil)
            .navigationBarTitleDisplayMode(.inline)
            .background((classicPalette?.background ?? Color(.systemBackground)).ignoresSafeArea())
            .scrollContentBackground(classicUI ? .hidden : .automatic)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(classicUI ? L10n.t("Send XMR").uppercased() : L10n.t("Send XMR"))
                        .font(classicUI ? .system(.headline, design: .monospaced).weight(.bold) : .headline)
                        .foregroundStyle(classicPalette?.primaryText ?? .primary)
                }
            }
            .tint(classicPalette?.accent ?? .accentColor)
            .sheet(isPresented: $showScanner) {
                QRScannerView { code in
                    handleScannedCode(code)
                }
                .classicTheme(enabled: classicUI, colorScheme: colorScheme)
                .presentationDragIndicator(.visible)
            }
        }
        .sheet(item: $review) { payment in
            reviewSheet(payment)
                .opacity(scenePhase == .active && viewModel.showsAuthenticatedShell ? 1 : 0)
                .classicTheme(enabled: classicUI, colorScheme: colorScheme)
                .interactiveDismissDisabled(isSending)
                .presentationDragIndicator(.visible)
        }
        .onAppear {
            // Ensure subaddress list is loaded for picker
            Task {
                await viewModel.loadReceiveSubaddresses()
                if viewModel.walletActionsReady {
                    await refreshSubaddressBalanceIfNeeded()
                }
            }
        }
        .onChange(of: viewModel.walletActionsReady) { _, ready in
            guard ready else {
                invalidatePreview()
                return
            }
            Task { await refreshSubaddressBalanceIfNeeded() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { invalidatePreview() }
        }
        .onDisappear { invalidatePreview() }
        .onChange(of: currentPreviewIntent()) { invalidatePreview() }
        .onChange(of: amountXMR) { invalidatePreview() }
        .onChange(of: amountInputMode) { invalidatePreview() }
        .onChange(of: fiatPrices.displayRate == nil) { _, unavailable in
            // Max temporarily unmounts AmountUnitField and its expired-rate handler.
            if isMaxMode, unavailable, amountInputMode == .fiat {
                amountXMR = ""
                amountInputMode = .xmr
            }
        }
        .onChange(of: toAddress) { _, newValue in
            invalidatePreview()
            if suppressDestinationChange {
                suppressDestinationChange = false
                return
            }

            if let parsed = MoneroPaymentURI.parse(newValue),
               MoneroPaymentURI.hasCompleteAddressShape(parsed.address) {
                applyPaymentUri(parsed, successMessage: nil)
                return
            }

            paymentDescription = ""
            paymentRecipientName = ""
            isMaxMode = false
        }
        .onChange(of: sendFromSubaddressEnabled) {
            isMaxMode = false
            Task { await refreshSubaddressBalanceIfNeeded() }
        }
        .onChange(of: fromSubaddressMinor) {
            isMaxMode = false
            Task { await refreshSubaddressBalanceIfNeeded() }
        }
    }

    @ViewBuilder
    private var availableBalance: some View {
        if let available = availablePiconero() {
            VStack(alignment: .leading, spacing: 4) {
                let value = walletAmountsHidden ? "••••••" : viewModel.formatDisplayPiconero(available)
                Text(verbatim: "\(availableLabel()): \(value)")
                    .accessibilityLabel(availableLabel())
                    .accessibilityValue(walletAmountsHidden ? L10n.t("Amounts hidden") : value)
                if !walletAmountsHidden {
                    FiatApproxText(piconero: available, rate: fiatPrices.displayRate,
                                   color: classicPalette?.secondaryText ?? .secondary)
                }
            }
            .font(classicUI ? .system(.subheadline, design: .monospaced) : .subheadline)
            .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
        } else if sendFromSubaddressEnabled {
            Text(shouldShowSubaddressBalanceError
                 ? L10n.t("Selected subaddress balance unavailable. Try again before sending.")
                 : L10n.t("Checking selected subaddress balance…"))
                .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
        }
    }

    private var shouldShowSubaddressBalanceError: Bool {
        subaddressBalanceLoadFailed && !isLoadingSubaddressBalance
    }

    private var fieldCorner: CGFloat { classicUI ? 4 : 8 }

    private var toAddressField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("To address"))
                .font(classicUI ? .system(.subheadline, design: .monospaced) : .subheadline)
                .foregroundStyle(classicPalette?.primaryText ?? .primary)

            HStack(spacing: 8) {
                TextField(L10n.t("To address"), text: $toAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(classicPalette?.primaryText ?? .primary)
                    .accessibilityLabel(L10n.t("To address"))

                Button {
                    invalidatePreview()
                    showScanner = true
                } label: {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(classicPalette?.accent ?? Color.accentColor)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.t("Scan QR code"))
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
            .overlay(
                RoundedRectangle(cornerRadius: fieldCorner)
                    .stroke(classicPalette?.border ?? Color(.separator))
            )
            .cornerRadius(fieldCorner)
        }
    }

    private var amountField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t("Amount"))
                    .font(classicUI ? .system(.subheadline, design: .monospaced) : .subheadline)
                    .foregroundStyle(classicPalette?.primaryText ?? .primary)
                Spacer()
                Toggle(isOn: $isMaxMode) {
                    Text(L10n.t("Max"))
                        .font(classicUI ? .system(.subheadline, design: .monospaced).bold() : .subheadline.bold())
                        .frame(minWidth: 44, minHeight: 30)
                }
                .toggleStyle(.button)
                .accessibilityLabel(L10n.t("Send Max"))
            }

            if isMaxMode {
                Text(L10n.t("Send Max mode: Confirm will sweep all unlocked after fee."))
                    .font(classicUI ? .system(.subheadline, design: .monospaced) : .subheadline)
                    .foregroundStyle(classicPalette?.primaryText ?? .primary)
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .background((classicPalette?.accent ?? .accentColor).opacity(0.1),
                                in: RoundedRectangle(cornerRadius: fieldCorner))
            } else {
                AmountUnitField(
                    text: $amountXMR,
                    mode: $amountInputMode,
                    rate: fiatPrices.displayRate,
                    placeholder: "0.0",
                    accessibilityLabel: L10n.t("Amount"),
                    classicUI: classicUI,
                    classicPalette: classicPalette
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(minHeight: 52)
                .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: fieldCorner)
                        .stroke(classicPalette?.border ?? Color(.separator))
                )
                .cornerRadius(fieldCorner)

                if let amount = parsedAmountPiconero(),
                   let secondary = AmountUnitParsing.secondaryLine(
                    piconero: amount, mode: amountInputMode, rate: fiatPrices.displayRate
                   ) {
                    Text(secondary)
                        .font(.caption)
                        .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var paymentUriDetails: some View {
        if !paymentRecipientName.isEmpty || !paymentDescription.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("Payment URI"))
                    .font(classicUI ? .system(.headline, design: .monospaced).weight(.bold) : .headline)
                    .foregroundStyle(classicPalette?.primaryText ?? .primary)
                    .accessibilityAddTraits(.isHeader)

                if !paymentRecipientName.isEmpty {
                    LabeledContent(L10n.t("Recipient"), value: paymentRecipientName)
                }
                if !paymentDescription.isEmpty {
                    LabeledContent {
                        Text(paymentDescription)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    } label: {
                        Text(L10n.t("Description"))
                    }
                }
            }
            .font(.subheadline)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
            .overlay(
                RoundedRectangle(cornerRadius: classicUI ? 4 : 16)
                    .stroke(classicPalette?.border ?? Color.clear, lineWidth: classicUI ? 1 : 0)
            )
            .cornerRadius(classicUI ? 4 : 16)
        }
    }

    private func reviewSheet(_ payment: PaymentReview) -> some View {
        NavigationStack {
            AdaptiveFormScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.t("To address"))
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        PaymentAddressText(value: payment.intent.destination, style: .subheadline,
                                           color: classicPalette?.primaryText ?? .primary)
                    }

                    VStack(alignment: .leading, spacing: 16) {
                        reviewAmount(payment.intent.maximum ? L10n.t("Preview amount (max)") : L10n.t("Amount"),
                                     piconero: payment.amount)
                        reviewAmount(L10n.t("Estimated fee"), piconero: payment.fee)
                        Divider()
                        reviewAmount(L10n.t("Total (amount + fee)"), piconero: safeAdd(payment.amount, payment.fee))
                            .fontWeight(.semibold)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(classicPalette?.panel ?? Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: classicUI ? 4 : 16))

                    if payment.intent.maximum {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("Send Max mode: Confirm will sweep all unlocked after fee."))
                            Text(L10n.t("Final amount is recalculated at send time."))
                        }
                        .font(.subheadline)
                    }
                    if let minor = payment.intent.source {
                        Text(L10n.format("Subaddress %lld", Int64(minor)))
                            .font(.subheadline)
                    }
                    Text(policyText())
                        .font(.footnote)
                        .foregroundStyle(classicPalette?.secondaryText ?? .secondary)

                    let confirmTitle = payment.intent.maximum ? L10n.t("Confirm Send Max") : L10n.t("Confirm Send")
                    primaryButton(isSending ? L10n.t("Sending...") : confirmTitle) {
                        guard !isSending, isCurrent(payment) else { return }
                        isSending = true
                        Task { await performSend(payment) }
                    }
                    .disabled(isSending || !isCurrent(payment))
                }
                .fontDesign(classicUI ? .monospaced : .default)
                .foregroundStyle(classicPalette?.primaryText ?? .primary)
                .padding(20)
                .frame(maxWidth: 540)
            }
            .background((classicPalette?.background ?? Color(.systemBackground)).ignoresSafeArea())
            .navigationTitle(L10n.neon("Review Payment", classicUI: classicUI))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.t("Cancel"), role: .cancel) { invalidatePreview() }
                        .disabled(isSending)
                }
            }
        }
    }

    private func reviewAmount(_ label: String, piconero: UInt64) -> some View {
        let title = Text(label).foregroundStyle(classicPalette?.secondaryText ?? .secondary)
        let amount = Text(viewModel.formatExactPiconero(piconero)).monospacedDigit()
        return VStack(alignment: .trailing, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title.fixedSize()
                    Spacer(minLength: 12)
                    amount.fixedSize()
                }
                VStack(alignment: .trailing, spacing: 4) {
                    title.frame(maxWidth: .infinity, alignment: .leading)
                    amount
                }
            }
            FiatApproxText(piconero: piconero, rate: fiatPrices.displayRate,
                           color: classicPalette?.secondaryText ?? .secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func sentSection(txid: String, fee: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L10n.neon("Sent", classicUI: classicUI), systemImage: "checkmark.circle.fill")
                .font(classicUI ? .system(.headline, design: .monospaced).weight(.bold) : .headline)
                .foregroundStyle(classicPalette?.success ?? .green)
                .accessibilityAddTraits(.isHeader)

            HStack {
                Text("TXID")
                Spacer()
                Text(txid)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            HStack {
                Text("Fee")
                Spacer()
                Text(walletAmountsHidden ? L10n.t("Amounts hidden") : viewModel.formatExactPiconero(fee))
                    .font(.system(.caption, design: .monospaced))
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
        .overlay(
            RoundedRectangle(cornerRadius: classicUI ? 4 : 16)
                .stroke(classicPalette?.border ?? Color.clear, lineWidth: classicUI ? 1 : 0)
        )
        .cornerRadius(classicUI ? 4 : 16)
    }

    @ViewBuilder
    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        if classicUI, let palette = classicPalette {
            Button(action: action) {
                Text(title)
                    .neonCTAStyle(classicUI: true, palette: palette)
            }
            .buttonStyle(.plain)
        } else {
            Button(action: action) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(classicPalette?.ctaText ?? .white)
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    private var reviewAction: some View {
        VStack(alignment: .leading, spacing: 12) {
            if viewModel.isRefreshing {
                Text(L10n.t("Wait for wallet sync to finish before preparing a send."))
                    .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                    .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
            }
            let title = previewTask == nil ? L10n.t("Review Payment") : L10n.t("Estimating...")
            primaryButton(isSending ? L10n.t("Sending...") : title, action: startReview)
                .disabled(!canReview)
        }
    }

    // MARK: - Actions

    private func currentPreviewIntent() -> SendPreviewIntent {
        SendPreviewIntent(destination: toAddress.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: isMaxMode ? nil : parsedAmountPiconero(), session: viewModel.historySession.uuidString,
            node: MoneroConfig.broadcastNodeURL() + "|" + MoneroConfig.networkPolicy.rawValue + "|" + (MoneroConfig.i2pHTTPProxyAddress ?? ""),
            source: sendFromSubaddressEnabled ? fromSubaddressMinor : nil, maximum: isMaxMode)
    }

    private var canReview: Bool {
        viewModel.walletActionsReady && !viewModel.isRefreshing && !isSending && previewTask == nil
            && review == nil && looksLikeAddress(toAddress)
            && (isMaxMode || ((parsedAmountPiconero() ?? 0) > 0 && availablePiconero() != nil))
    }

    private func invalidatePreview() {
        previewEpoch &+= 1
        previewTask?.cancel()
        previewTask = nil
        review = nil
    }

    private func startReview() {
        guard canReview, scenePhase == .active else { return }
        invalidatePreview()
        let intent = currentPreviewIntent()
        let epoch = previewEpoch
        errorMessage = nil
        infoMessage = nil
        sentTxid = nil
        sentFeePiconero = nil

        previewTask = Task {
            defer {
                if previewEpoch == epoch { previewTask = nil }
            }
            do {
                let amount: UInt64
                let fee: UInt64
                if intent.maximum {
                    if let minor = intent.source {
                        (amount, fee) = try await walletManager.previewSweep(
                            fromSubaddressMinor: minor, toAddress: intent.destination, ringLen: ringLength)
                    } else {
                        (amount, fee) = try await walletManager.previewSweep(
                            toAddress: intent.destination, ringLen: ringLength)
                    }
                } else {
                    guard let exact = intent.amount, exact > 0 else { return }
                    amount = exact
                    if let minor = intent.source {
                        fee = try await walletManager.previewFee(
                            fromSubaddressMinor: minor, toAddress: intent.destination,
                            amountPiconero: exact, ringLen: ringLength)
                    } else {
                        fee = try await walletManager.previewFee(
                            toAddress: intent.destination, amountPiconero: exact, ringLen: ringLength)
                    }
                }

                guard !Task.isCancelled, epoch == previewEpoch, currentPreviewIntent() == intent,
                      scenePhase == .active, viewModel.walletActionsReady, !viewModel.isRefreshing else { return }
                guard amount > 0 else {
                    errorMessage = L10n.t("No unlocked balance available to send after fee.")
                    return
                }
                let payment = PaymentReview(id: epoch, intent: intent, amount: amount, fee: fee)
                guard checkBalance(payment) else { return }
                review = payment
            } catch {
                guard !Task.isCancelled, epoch == previewEpoch, currentPreviewIntent() == intent else { return }
                errorMessage = L10n.format("Fee preview failed: %@", error.localizedDescription)
            }
        }
    }

    private func checkBalance(_ payment: PaymentReview) -> Bool {
        if payment.intent.maximum { return true }
        guard let available = availablePiconero() else {
            errorMessage = L10n.t("Selected subaddress balance unavailable. Try again before sending.")
            return false
        }
        guard SendSafety.hasUnlockedForExactSend(
            amountPiconero: payment.amount, feePiconero: payment.fee, unlockedPiconero: available
        ) else {
            errorMessage = L10n.t("Insufficient unlocked balance for amount + fee.")
            return false
        }
        return true
    }

    private func isCurrent(_ payment: PaymentReview) -> Bool {
        review == payment && previewEpoch == payment.id && currentPreviewIntent() == payment.intent
            && viewModel.walletActionsReady && !viewModel.isRefreshing && scenePhase != .background
    }

    private func performSend(_ payment: PaymentReview) async {
        defer {
            invalidatePreview()
            isSending = false
        }
        guard isCurrent(payment) else {
            errorMessage = L10n.t("Preview the fee before sending.")
            return
        }
        let approvedDraft = form.wrappedValue
        let destination = payment.intent.destination
        let approvedMaxFee = payment.fee
        let ring = ringLength
        var sendAttempted = false

        do {
            try await viewModel.authenticateForSensitiveAction(prompt: L10n.t("Authenticate to send Monero"))
            guard viewModel.historySession.uuidString == payment.intent.session else { return }
            guard isCurrent(payment) else {
                errorMessage = L10n.t("Preview the fee before sending.")
                return
            }
            guard checkBalance(payment) else { return }
            let receipt: (txid: String, fee: UInt64)
            let successMessage: String
            sendAttempted = true
            if payment.intent.maximum {
                // Recalculate, but never relay a fee above the user's approved ceiling.
                let result: (txid: String, amount: UInt64, fee: UInt64)
                if let minor = payment.intent.source {
                    result = try await walletManager.sweep(fromSubaddressMinor: minor, toAddress: destination, approvedMaxFee: approvedMaxFee, ringLen: ring)
                    successMessage = L10n.format("Swept max spendable from selected subaddress via %@.", policyText())
                } else {
                    result = try await walletManager.sweep(toAddress: destination, approvedMaxFee: approvedMaxFee, ringLen: ring)
                    successMessage = L10n.format("Swept max spendable via %@.", policyText())
                }

                receipt = (result.txid, result.fee)
            } else {
                let amountPico = payment.amount
                let result: (txid: String, fee: UInt64)
                if let minor = payment.intent.source {
                    result = try await walletManager.send(
                        fromSubaddressMinor: minor,
                        toAddress: destination,
                        amountPiconero: amountPico,
                        approvedMaxFee: approvedMaxFee,
                        ringLen: ring
                    )
                    successMessage = L10n.format("Transaction broadcast from selected subaddress via %@.", policyText())
                } else {
                    result = try await walletManager.send(toAddress: destination, amountPiconero: amountPico, approvedMaxFee: approvedMaxFee, ringLen: ring)
                    successMessage = L10n.format("Transaction broadcast via %@.", policyText())
                }

                receipt = result
            }

            // A late receipt must not populate a different wallet’s UI or fiat history.
            guard viewModel.historySession.uuidString == payment.intent.session else { return }
            infoMessage = successMessage
            sentTxid = receipt.txid
            sentFeePiconero = receipt.fee
            AppHaptics.success()
            SendSounds.success()
            FiatPriceService.shared.recordSend(txid: receipt.txid)

            // An incoming payment URI may have replaced the draft during relay.
            if form.wrappedValue == approvedDraft {
                amountXMR = ""
                amountInputMode = .xmr
                isMaxMode = false
                toAddress = ""
                paymentRecipientName = ""
                paymentDescription = ""
            }
            review = nil
            await viewModel.updateBalance()
            guard viewModel.historySession.uuidString == payment.intent.session else { return }
            await refreshSubaddressBalanceIfNeeded()
        } catch let recovered as SendSafety.PreviousPaymentRecovered {
            guard viewModel.historySession.uuidString == payment.intent.session else { return }
            let txid = recovered.txid
            infoMessage = L10n.t("Previous payment recovered. The new payment was not sent. Preview it again.") + "\nTXID: \(txid)"
            await viewModel.updateBalance()
        } catch is SendSafety.FeeApprovalError {
            guard viewModel.historySession.uuidString == payment.intent.session else { return }
            if sendAttempted {
                AppHaptics.failure()
                SendSounds.failure()
            }
            errorMessage = L10n.t("The network fee increased. Nothing was broadcast. Preview the fee and confirm again.")
        } catch {
            guard viewModel.historySession.uuidString == payment.intent.session else { return }
            let authMessage = authRetryMessage(for: error)
            if sendAttempted && authMessage == nil {
                AppHaptics.failure()
                SendSounds.failure()
            }
            errorMessage = authMessage ?? L10n.format("Send failed: %@", error.localizedDescription)
        }
    }

    /// If `error` is an auth-related `WalletStorageError`, return a clear retry message.
    /// Otherwise return nil so the caller falls back to the generic "Send failed" message.
    private func authRetryMessage(for error: Error) -> String? {
        switch error {
        case WalletStorageError.cancelled,
             WalletStorageError.biometryNotAvailable,
             WalletStorageError.biometryNotEnrolled,
             WalletStorageError.authenticationFailed:
            return L10n.t("Authentication required to send. Try again.")
        default:
            return nil
        }
    }

    // MARK: - Helpers

    private func parsedAmountPiconero() -> UInt64? {
        AmountUnitParsing.piconero(text: amountXMR, mode: amountInputMode, rate: fiatPrices.displayRate)
    }

    private func setAmountFieldToXmrPiconero(_ piconero: UInt64) {
        amountInputMode = .xmr
        amountXMR = FiatEstimate.formatXmrForInput(piconero: piconero)
    }

    private func looksLikeAddress(_ addr: String) -> Bool {
        MoneroPaymentURI.hasCompleteAddressShape(addr)
    }

    private func policyText() -> String {
        switch MoneroConfig.networkPolicy {
        case .clearnet: return L10n.t("Clearnet only")
        case .i2p: return L10n.t("I2P only")
        case .hybrid: return L10n.t("Scan clearnet, broadcast I2P")
        }
    }

    private func safeAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

    private func handleScannedCode(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.lowercased().hasPrefix("monero:") {
            parseMoneroUri(trimmed)
        } else if looksLikeAddress(trimmed) {
            paymentDescription = ""
            paymentRecipientName = ""
            toAddress = trimmed
            infoMessage = L10n.t("Address loaded from QR code.")
        } else {
            errorMessage = L10n.t("Invalid QR code. Expected Monero address or payment URI.")
        }

        invalidatePreview()
        isMaxMode = false
    }

    /// Parse `monero:<address>?…` and `monero://<address>?…` without lowercasing Base58.
    private func parseMoneroUri(_ uri: String) {
        guard let parsed = MoneroPaymentURI.parse(uri) else {
            errorMessage = L10n.t("Invalid payment URI format.")
            return
        }
        guard MoneroPaymentURI.hasCompleteAddressShape(parsed.address) else {
            errorMessage = L10n.t("No valid address in payment URI.")
            return
        }

        applyPaymentUri(parsed, successMessage: L10n.t("Payment details loaded from QR code."))
    }

    private func applyPaymentUri(_ parsed: MoneroPaymentURI, successMessage: String?) {
        if toAddress != parsed.address {
            suppressDestinationChange = true
            toAddress = parsed.address
        } else {
            suppressDestinationChange = false
        }
        if let amount = parsed.amountXmr, let pico = XmrAmount.parsePiconero(amount) {
            setAmountFieldToXmrPiconero(pico)
        }
        paymentDescription = parsed.txDescription ?? ""
        paymentRecipientName = parsed.recipientName ?? ""

        isMaxMode = false
        invalidatePreview()
        errorMessage = nil
        infoMessage = successMessage
    }
}

// MARK: - Preview

#Preview {
    // Minimal mock ViewModel for preview
    let vm = WalletViewModel()
    return SendView(viewModel: vm, draft: .constant(SendFormDraft()))
}
