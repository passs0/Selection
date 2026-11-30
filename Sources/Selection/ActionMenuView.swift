import AppKit
import SwiftUI
import Translation

enum PopoverDisplayMode: Equatable {
    case compactPill
    case lookUpResult(definition: String?)
    case translateResult(translated: String?, sourceLang: String?, isLoading: Bool)
}

@MainActor
final class PopoverState: ObservableObject {
    @Published var selectedText: String = ""
    @Published var frontmostBundleID: String?
    @Published var isInsertionMode: Bool = false
    @Published var isEditable: Bool = false
    @Published var mode: PopoverDisplayMode = .compactPill
    @Published var isPresented: Bool = false

    var onRequestResize: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onShowNativeMenu: (() -> Void)?

    func reset(text: String, bundleID: String?, isInsertionMode: Bool = false, isEditable: Bool = false) {
        selectedText = text
        frontmostBundleID = bundleID
        self.isInsertionMode = isInsertionMode
        self.isEditable = isEditable
        mode = .compactPill
        isPresented = false
    }
}

struct ActionMenuView: View {
    @ObservedObject var state: PopoverState
    @AppStorage("translateTargetLang") private var translateTargetLang: String = "en"
    @Namespace private var glassNamespace
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var showSystemTranslate: Bool = false

    var body: some View {
        AdaptiveGlassContainer {
            Group {
                switch state.mode {
                case .compactPill:
                    compactPillView
                case .lookUpResult(let definition):
                    lookUpResultView(definition: definition)
                case .translateResult(let translated, let sourceLang, let isLoading):
                    translateResultView(translated: translated, sourceLang: sourceLang, isLoading: isLoading)
                }
            }
            .scaleEffect(
                x: state.isPresented ? 1.0 : 0.72,
                y: state.isPresented ? 1.0 : 0.35,
                anchor: .top
            )
            .opacity(state.isPresented ? 1.0 : 0.0)
            .animation(.spring(response: 0.28, dampingFraction: 0.78), value: state.isPresented)
        }
        .padding(32)
        .fixedSize()
        .environment(\.controlActiveState, .active)
        .translationTask(translationConfig) { @Sendable session in
            let text = await MainActor.run { state.selectedText }
            do {
                let response = try await session.translate(text)
                let targetText = response.targetText
                let sourceLang = response.sourceLanguage.minimalIdentifier
                await MainActor.run {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        state.mode = .translateResult(
                            translated: targetText,
                            sourceLang: sourceLang,
                            isLoading: false
                        )
                    }
                    state.onRequestResize?()
                }
            } catch {
                await MainActor.run {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        state.mode = .translateResult(
                            translated: nil,
                            sourceLang: nil,
                            isLoading: false
                        )
                    }
                    state.onRequestResize?()
                }
            }
        }
        .translationPresentation(isPresented: $showSystemTranslate, text: state.selectedText)
    }

    // MARK: - Compact Horizontal Pill

    private var compactPillView: some View {
        HStack(spacing: 2) {
            if state.isInsertionMode {
                pillButton("Paste") {
                    state.onDismiss?()
                    TextActionRunner.pasteInFrontmostApp()
                }

                pillDivider

                pillButton("Delete", tint: .red) {
                    state.onDismiss?()
                    TextActionRunner.deleteInFrontmostApp()
                }

                pillDivider

                pillButton("Select") {
                    state.onDismiss?()
                    TextActionRunner.selectAllInFrontmostApp()
                }
            } else if state.isEditable {
                pillButton("Cut") {
                    state.onDismiss?()
                    TextActionRunner.cutInFrontmostApp()
                }

                pillDivider

                pillButton("Copy") {
                    TextActionRunner.copy(state.selectedText)
                    state.onDismiss?()
                }

                pillDivider

                pillButton("Paste") {
                    state.onDismiss?()
                    TextActionRunner.pasteInFrontmostApp()
                }

                pillDivider

                pillButton("Delete", tint: .red) {
                    state.onDismiss?()
                    TextActionRunner.deleteInFrontmostApp()
                }
            } else {
                pillButton("Copy") {
                    TextActionRunner.copy(state.selectedText)
                    state.onDismiss?()
                }

                pillDivider

                pillButton("Look Up") {
                    openLookUp()
                }

                pillDivider

                pillButton("Translate") {
                    openTranslate()
                }

                pillDivider

                pillButton("Find") {
                    let text = state.selectedText
                    state.onDismiss?()
                    TextActionRunner.findInFrontmostApp(text)
                }
            }

            pillDivider

            Button {
                let text = state.selectedText
                state.onDismiss?()
                TextActionRunner.askSiri(text)
            } label: {
                Image(systemName: "siri")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 26)
                    .contentShape(Capsule())
            }
            .buttonStyle(HoverHighlightButtonStyle(shape: AnyShape(Capsule())))
            .help("Ask Siri")

            Button {
                state.onShowNativeMenu?()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(HoverHighlightButtonStyle(shape: AnyShape(Circle()), restingFill: AnyShapeStyle(.quaternary)))
            .padding(.leading, 4)
            .help("More Actions")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .adaptiveLiquidGlass(isCapsule: true, interactive: true, namespace: glassNamespace)
        .onSecondaryClick {
            state.onShowNativeMenu?()
        }
    }

    private var pillDivider: some View {
        Divider()
            .frame(height: 16)
            .opacity(0.45)
    }

    private func pillButton(_ title: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Text(title)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .contentShape(Capsule())
        }
        .buttonStyle(HoverHighlightButtonStyle(shape: AnyShape(Capsule()), restingForeground: tint))
    }

    // MARK: - Inline Look Up Card

    private func lookUpResultView(definition: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        state.mode = .compactPill
                    }
                    state.onRequestResize?()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)

                Text("Look Up")
                    .font(.system(size: 13, weight: .semibold))

                Spacer()

                Button("Dictionary") {
                    TextActionRunner.openInDictionary(state.selectedText)
                    state.onDismiss?()
                }
                .font(.system(size: 11.5, weight: .medium))
                .buttonStyle(.borderless)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(state.selectedText.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 15, weight: .semibold))

                    if let definition, !definition.isEmpty {
                        Text(definition)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } else {
                        Text("No local dictionary entry found.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
        }
        .padding(14)
        .frame(width: 300)
        .adaptiveLiquidGlass(isCapsule: false, cornerRadius: 22, interactive: false, namespace: glassNamespace)
    }

    // MARK: - Inline Translate Card

    private func translateResultView(translated: String?, sourceLang: String?, isLoading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        state.mode = .compactPill
                    }
                    state.onRequestResize?()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)

                Text("Translate")
                    .font(.system(size: 13, weight: .semibold))

                Spacer()

                Menu {
                    ForEach(translateLanguages, id: \.code) { lang in
                        Button {
                            translateTargetLang = lang.code
                            openTranslate()
                        } label: {
                            if translateTargetLang == lang.code {
                                Label(lang.name, systemImage: "checkmark")
                            } else {
                                Text(lang.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(translateLanguageName(for: translateTargetLang))
                            .font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                if let translated {
                    Button {
                        TextActionRunner.copy(translated)
                        state.onDismiss?()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.borderless)
                    .help("Copy Translation")
                }

                Button("System") {
                    showSystemTranslate = true
                }
                .font(.system(size: 11.5, weight: .medium))
                .buttonStyle(.borderless)
                .help("Open Apple System Translate")
            }

            Divider()

            if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Translating...")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if let translated {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let sourceLang {
                            Text("Detected: \(Locale.current.localizedString(forLanguageCode: sourceLang) ?? sourceLang)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        Text(translated)
                            .font(.system(size: 13.5, weight: .medium))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            } else {
                Text("Tap System Translate above to download or translate this language pair.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 300)
        .adaptiveLiquidGlass(isCapsule: false, cornerRadius: 22, interactive: false, namespace: glassNamespace)
    }

    // MARK: - Helpers

    private func openLookUp() {
        let definition = TextActionRunner.lookUpDefinition(for: state.selectedText)
        withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
            state.mode = .lookUpResult(definition: definition)
        }
        state.onRequestResize?()
    }

    private let translateLanguages: [(code: String, name: String)] = [
        ("en", "English"),
        ("zh-Hant", "Chinese (Trad.)"),
        ("zh-Hans", "Chinese (Simp.)"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German")
    ]

    private func translateLanguageName(for code: String) -> String {
        translateLanguages.first(where: { $0.code == code })?.name ?? code
    }

    private func openTranslate() {
        let target = translateTargetLang
        let targetLanguage = Locale.Language(identifier: target)
        let detectedCode = detectSourceLanguageCode(for: state.selectedText)

        if let detectedCode, detectedCode.hasPrefix(target) || target.hasPrefix(detectedCode) {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                state.mode = .translateResult(
                    translated: "Text is already in \(translateLanguageName(for: target)). Choose a different target language above.",
                    sourceLang: detectedCode,
                    isLoading: false
                )
            }
            state.onRequestResize?()
            return
        }

        withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
            state.mode = .translateResult(translated: nil, sourceLang: nil, isLoading: true)
        }
        state.onRequestResize?()

        let sourceLanguage = detectedCode.map { Locale.Language(identifier: $0) }
        if translationConfig?.target == targetLanguage && translationConfig?.source == sourceLanguage {
            translationConfig?.invalidate()
        } else {
            translationConfig = TranslationSession.Configuration(source: sourceLanguage, target: targetLanguage)
        }
    }

    private func detectSourceLanguageCode(for text: String) -> String? {
        if let detected = TextActionRunner.detectLanguage(of: text) {
            return detected
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII }) {
            return "en"
        }
        return nil
    }
}

private struct AdaptiveGlassContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                content()
            }
        } else {
            content()
        }
    }
}

private extension View {
    @ViewBuilder
    func adaptiveLiquidGlass(
        isCapsule: Bool,
        cornerRadius: CGFloat = 22,
        interactive: Bool,
        namespace: Namespace.ID
    ) -> some View {
        if #available(macOS 26.0, *) {
            let glass: Glass = interactive ? .regular.interactive() : .regular
            if isCapsule {
                self
                    .glassEffect(glass, in: Capsule())
                    .glassEffectID("surface", in: namespace)
            } else {
                self
                    .glassEffect(glass, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .glassEffectID("surface", in: namespace)
            }
        } else {
            self.background(VibrancyNSView(cornerRadius: cornerRadius, isCapsule: isCapsule))
        }
    }
}

private struct VibrancyNSView: NSViewRepresentable {
    var cornerRadius: CGFloat
    var isCapsule: Bool

    func makeNSView(context: Context) -> VibrancyContainerNSView {
        let view = VibrancyContainerNSView()
        view.isCapsule = isCapsule
        view.fixedCornerRadius = cornerRadius
        return view
    }

    func updateNSView(_ nsView: VibrancyContainerNSView, context: Context) {
        nsView.isCapsule = isCapsule
        nsView.fixedCornerRadius = cornerRadius
        nsView.needsLayout = true
    }

    final class VibrancyContainerNSView: NSView {
        let effectView = NSVisualEffectView()
        var isCapsule = false
        var fixedCornerRadius: CGFloat = 22

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            effectView.material = .popover
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            effectView.wantsLayer = true
            effectView.layer?.masksToBounds = true
            effectView.autoresizingMask = [.width, .height]
            addSubview(effectView)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            effectView.frame = bounds
            let radius = isCapsule ? bounds.height / 2 : fixedCornerRadius
            effectView.layer?.cornerRadius = radius
            effectView.layer?.cornerCurve = .continuous
        }
    }
}

struct HoverHighlightButtonStyle: ButtonStyle {
    var shape: AnyShape
    var restingFill: AnyShapeStyle? = nil
    var restingForeground: Color? = nil
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let active = isHovered || configuration.isPressed
        let defaultForeground: AnyShapeStyle = restingForeground.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary)
        configuration.label
            .foregroundStyle(active ? AnyShapeStyle(.white) : defaultForeground)
            .background {
                if configuration.isPressed {
                    shape.fill(Color.accentColor.opacity(0.85))
                } else if isHovered {
                    shape.fill(Color.accentColor)
                } else if let restingFill {
                    shape.fill(restingFill)
                }
            }
            .overlay {
                AlwaysActiveTrackingView { hovering in
                    isHovered = hovering
                }
            }
    }
}

private struct AlwaysActiveTrackingView: NSViewRepresentable {
    var onHoverChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.onHoverChange = onHoverChange
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.onHoverChange = onHoverChange
    }

    final class TrackingNSView: NSView {
        var onHoverChange: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            onHoverChange?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChange?(false)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }
    }
}

private struct SecondaryClickOverlay: NSViewRepresentable {
    var action: () -> Void

    func makeNSView(context: Context) -> SecondaryClickNSView {
        let view = SecondaryClickNSView()
        view.action = action
        return view
    }

    func updateNSView(_ nsView: SecondaryClickNSView, context: Context) {
        nsView.action = action
    }

    final class SecondaryClickNSView: NSView {
        var action: (() -> Void)?

        override func rightMouseUp(with event: NSEvent) {
            action?()
        }
    }
}

extension View {
    func onSecondaryClick(perform action: @escaping () -> Void) -> some View {
        background(SecondaryClickOverlay(action: action))
    }
}
