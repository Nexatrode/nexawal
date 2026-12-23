import SwiftUI
import CoreImage.CIFilterBuiltins
import NexaWalLogic

struct ReceiveView: View {
    @ObservedObject var viewModel: WalletViewModel
    @ObservedObject private var fiatPrices = FiatPriceService.shared

    @Binding private var amountInput: String
    @Binding private var amountInputMode: AmountInputMode
    @Binding private var descriptionInput: String
    @State private var copyFeedbackID: UUID?
    @State private var hasColumnSpace = false
    @Environment(\.dynamicTypeSize) private var typeSize

    // Subaddress UI
    @State private var showCreateSubaddressPrompt: Bool = false
    @Binding private var newSubaddressLabel: String

    @Environment(\.classicUI) private var classicUI
    @Environment(\.classicPalette) private var classicPalette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(viewModel: WalletViewModel, draft: Binding<ReceiveFormDraft>) {
        self.viewModel = viewModel
        _amountInput = draft.amount
        _amountInputMode = draft.amountMode
        _descriptionInput = draft.description
        _newSubaddressLabel = draft.newSubaddressLabel
    }

    private var qrQuietZoneBackground: Color {
        if classicUI {
            return classicPalette?.background ?? .black
        }
        return colorScheme == .dark ? Color(.secondarySystemBackground) : .white
    }

    private var formLayout: AnyLayout {
        if hasColumnSpace && typeSize <= .xLarge {
            return AnyLayout(HStackLayout(alignment: .top, spacing: 24))
        }
        return AnyLayout(VStackLayout(spacing: 24))
    }

    var body: some View {
        let address = viewModel.currentReceiveAddress()
        let uri = moneroURI(address: address)
        NavigationStack {
            AdaptiveFormScrollView {
                formLayout {
                    qrSection(address: address, uri: uri)
                        .frame(maxWidth: 480)
                    VStack(alignment: .leading, spacing: 24) {
                        amountSection
                        subaddressSection
                    }
                    .frame(maxWidth: 480)
                }
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width >= 640
                } action: { wide in
                    hasColumnSpace = wide
                }
                .padding()
            }
            .navigationTitle(classicUI ? L10n.t("Receive XMR").uppercased() : L10n.t("Receive XMR"))
            .navigationBarTitleDisplayMode(.inline)
            .background((classicPalette?.background ?? Color(.systemBackground)).ignoresSafeArea())
            .tint(classicPalette?.accent ?? .accentColor)
            .scrollContentBackground(classicUI ? .hidden : .automatic)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(classicUI ? L10n.t("Receive XMR").uppercased() : L10n.t("Receive XMR"))
                        .font(classicUI ? .system(.headline, design: .monospaced).weight(.bold) : .headline)
                        .foregroundStyle(classicPalette?.primaryText ?? .primary)
                }
            }
        }
        .onAppear {
            Task { await viewModel.loadReceiveSubaddresses() }
        }
        .onChange(of: address) { copyFeedbackID = nil }
        .task(id: copyFeedbackID) {
            guard copyFeedbackID != nil else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                copyFeedbackID = nil
            } catch {
                // Another copy or an address change superseded this timer.
            }
        }
        .alert("New address label (optional)", isPresented: $showCreateSubaddressPrompt) {
            TextField("Label", text: $newSubaddressLabel)
                .accessibilityLabel(L10n.t("Label"))
            Button("Cancel", role: .cancel) {
                newSubaddressLabel = ""
            }
            Button("Create") {
                let label = newSubaddressLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                newSubaddressLabel = ""
                Task { await viewModel.createNewReceiveSubaddress(label: label) }
            }
        } message: {
            Text("A new receive address (subaddress) will be generated for privacy.")
        }
    }

    private var subaddressSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Receive Address")
                .font(classicUI ? .system(.headline, design: .monospaced).weight(.bold) : .headline)
                .foregroundStyle(classicPalette?.primaryText ?? .primary)
                .accessibilityAddTraits(.isHeader)

            if viewModel.receiveSubaddresses.isEmpty {
                Text("Loading addresses…")
                    .font(.caption)
                    .foregroundStyle(classicPalette?.secondaryText ?? .secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Address", selection: $viewModel.selectedReceiveSubaddressIndex) {
                        ForEach(viewModel.receiveSubaddresses, id: \.subaddressIndex) { e in
                            let label = e.label.trimmingCharacters(in: .whitespacesAndNewlines)
                            let title = label.isEmpty ? L10n.format("Subaddress %lld", Int64(e.subaddressIndex)) : label
                            Text(title).tag(e.subaddressIndex)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(classicPalette?.accent ?? .accentColor)

                    if classicUI, let palette = classicPalette {
                        Button {
                            showCreateSubaddressPrompt = true
                        } label: {
                            Label("New Address", systemImage: "plus.circle")
                        }
                        .buttonStyle(NeonSecondaryButtonStyle(palette: palette))
                    } else {
                        Button {
                            showCreateSubaddressPrompt = true
                        } label: {
                            Label("New Address", systemImage: "plus.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    private func qrSection(address: String, uri: String) -> some View {
        VStack(spacing: 16) {
            QRCodeView(message: uri)
                .padding(20)
                .background(qrQuietZoneBackground)
                .clipShape(RoundedRectangle(cornerRadius: classicUI ? 4 : 20))
                .overlay(
                    RoundedRectangle(cornerRadius: classicUI ? 4 : 20)
                        .stroke(classicPalette?.border ?? Color(.separator))
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.t("Monero receive QR"))

            actionSection(address: address, uri: uri)
                .disabled(address.isEmpty)

            PaymentAddressText(value: uri, style: .caption1, color: classicPalette?.primaryText ?? .primary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: classicUI ? 4 : 8)
                        .stroke(classicPalette?.border ?? Color.clear, lineWidth: classicUI ? 1 : 0)
                )
                .cornerRadius(classicUI ? 4 : 8)
        }
    }

    private var amountSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.neon("Payment Request (optional)", classicUI: classicUI))
                .font(classicUI ? .system(.headline, design: .monospaced).weight(.bold) : .headline)
                .foregroundColor(classicPalette?.primaryText ?? .primary)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("Amount"))
                        .font(classicUI ? .system(.subheadline, design: .monospaced) : .subheadline)
                        .foregroundColor(classicPalette?.secondaryText ?? .secondary)
                    AmountUnitField(
                        text: $amountInput,
                        mode: $amountInputMode,
                        rate: fiatPrices.displayRate,
                        placeholder: "0.0000",
                        accessibilityLabel: L10n.t("Amount"),
                        classicUI: classicUI,
                        classicPalette: classicPalette
                    )
                    .padding(12)
                    .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: classicUI ? 4 : 8)
                            .stroke(classicPalette?.border ?? Color(.separator))
                    )
                    .cornerRadius(classicUI ? 4 : 8)
                    if let piconero = AmountUnitParsing.piconero(
                        text: amountInput,
                        mode: amountInputMode,
                        rate: fiatPrices.displayRate
                    ),
                       let secondary = AmountUnitParsing.secondaryLine(
                        piconero: piconero,
                        mode: amountInputMode,
                        rate: fiatPrices.displayRate
                       ) {
                        Text(secondary)
                            .font(classicUI ? .system(.caption, design: .monospaced) : .caption)
                            .foregroundColor(classicPalette?.secondaryText ?? .secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Description")
                        .font(classicUI ? .system(.subheadline, design: .monospaced) : .subheadline)
                        .foregroundColor(classicPalette?.secondaryText ?? .secondary)
                    TextField("Note for the payer", text: $descriptionInput)
                        .textInputAutocapitalization(.sentences)
                        .disableAutocorrection(true)
                        .foregroundColor(classicPalette?.primaryText)
                        .padding(12)
                        .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: classicUI ? 4 : 8)
                                .stroke(classicPalette?.border ?? Color(.separator))
                        )
                        .cornerRadius(classicUI ? 4 : 8)
                        .accessibilityLabel(L10n.t("Description"))
                }
            }
        }
        .padding()
        .background(classicPalette?.panel ?? Color(.secondarySystemBackground))
        .overlay(
            RoundedRectangle(cornerRadius: classicUI ? 4 : 16)
                .stroke(classicPalette?.border ?? Color.clear, lineWidth: classicUI ? 1 : 0)
        )
        .cornerRadius(classicUI ? 4 : 16)
    }

    private func actionSection(address: String, uri: String) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        let copied = copyFeedbackID != nil
        return layout {
            Button {
                UIPasteboard.general.string = address
                AppHaptics.light()
                copyFeedbackID = UUID()
                UIAccessibility.post(notification: .announcement, argument: L10n.t("Address copied to clipboard"))
            } label: {
                Label(copied ? L10n.t("Copied") : L10n.t("Copy Address"),
                      systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .foregroundStyle(classicPalette?.ctaText ?? .white)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: copied)
            }
            .buttonStyle(.borderedProminent)
            .tint(copied ? classicPalette?.success ?? .green : classicPalette?.cta ?? .accentColor)
            .accessibilityLabel(L10n.t("Copy Address"))

            ShareLink(item: uri) {
                Label(L10n.t("Share"), systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(L10n.t("Share Payment Link"))
        }
        .font(classicUI ? .system(.subheadline, design: .monospaced).weight(.semibold) : .subheadline.weight(.semibold))
        .buttonBorderShape(.capsule)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func moneroURI(address: String) -> String {
        let descriptor = descriptionInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return MoneroPaymentURI.build(
            address: address,
            amountXmr: sanitizedAmountString,
            description: descriptor.isEmpty ? nil : descriptor
        )
    }

    private var sanitizedAmountString: String? {
        guard let piconero = AmountUnitParsing.piconero(
            text: amountInput,
            mode: amountInputMode,
            rate: fiatPrices.displayRate
        ), piconero > 0 else {
            return nil
        }
        return FiatEstimate.formatXmrForInput(piconero: piconero)
    }
}

// MARK: - QR Code Rendering

/// An address can span several lines. Automatic hyphens would look like part of
/// the address, and inserting manual breaks would change the selected text.
struct PaymentAddressText: UIViewRepresentable {
    let value: String
    let style: UIFont.TextStyle
    let color: Color

    func makeUIView(context: Context) -> UITextView {
        let text = UITextView()
        text.isEditable = false
        text.isSelectable = true
        text.isScrollEnabled = false
        text.backgroundColor = .clear
        text.textContainerInset = .zero
        text.textContainer.lineFragmentPadding = 0
        text.textContainer.lineBreakMode = .byCharWrapping
        text.adjustsFontForContentSizeCategory = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return text
    }

    func updateUIView(_ text: UITextView, context: Context) {
        let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: text.traitCollection).pointSize
        text.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        text.textColor = UIColor(color)
        if text.text != value { text.text = value }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fit.height))
    }
}

private struct QRCodeView: View {
    let message: String
    @Environment(\.classicUI) private var classicUI
    @Environment(\.classicPalette) private var classicPalette
    @Environment(\.colorScheme) private var colorScheme

    private static let context = CIContext()

    var body: some View {
        Group {
            if let image = generateQRCode(for: message) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Color.secondary
                    .aspectRatio(1, contentMode: .fit)
                    .overlay(
                        Image(systemName: "xmark.octagon")
                            .font(.largeTitle)
                            .foregroundColor(.white)
                    )
            }
        }
        .frame(maxWidth: 340)
    }

    private func generateQRCode(for string: String) -> UIImage? {
        guard !string.isEmpty else { return nil }
        let data = Data(string.utf8)
        // CIFilter instances are mutable. Keep each render isolated so two
        // simultaneous address/URI updates cannot overwrite one another.
        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")

        guard let outputImage = filter.outputImage else {
            return nil
        }

        let scale: CGFloat = 10
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let colored: CIImage
        if classicUI, let palette = classicPalette {
            // Neon modules on matching background (scannable green-on-black / dark-green-on-light).
            let falseColor = CIFilter.falseColor()
            falseColor.inputImage = scaledImage
            falseColor.color0 = CIColor(color: UIColor(palette.accent)) // QR modules (was black)
            falseColor.color1 = CIColor(color: UIColor(palette.background)) // quiet zone (was white)
            colored = falseColor.outputImage ?? scaledImage
        } else if colorScheme == .dark {
            // Regular dark mode: light modules on dark quiet zone (not a white tile).
            let falseColor = CIFilter.falseColor()
            falseColor.inputImage = scaledImage
            falseColor.color0 = CIColor(color: .label)
            falseColor.color1 = CIColor(color: .secondarySystemBackground)
            colored = falseColor.outputImage ?? scaledImage
        } else {
            colored = scaledImage
        }

        guard let cgImage = QRCodeView.context.createCGImage(colored, from: colored.extent) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }
}
