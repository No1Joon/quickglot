//
//  ViewController.swift
//  Shared (App)
//
//  The container app exists for one job the extension cannot do: Apple's
//  language packs can only be downloaded from a real UI context, so onboarding
//  lives here. Once a pair is installed, the extension translates offline.
//

import SafariServices
import SwiftUI
import Translation
import WebKit

#if os(iOS)
import UIKit
typealias PlatformViewController = UIViewController
typealias PlatformHostingController = UIHostingController
#elseif os(macOS)
import Cocoa
typealias PlatformViewController = NSViewController
typealias PlatformHostingController = NSHostingController
#endif

let extensionBundleIdentifier = "com.quickglot.app.Extension"

class ViewController: PlatformViewController {

    /// Main.storyboard still wires this outlet, so the property has to exist for
    /// KVC even though the web view is replaced by SwiftUI at load time.
    @IBOutlet var webView: WKWebView!

    override func viewDidLoad() {
        super.viewDidLoad()

        webView?.removeFromSuperview()

        let host = PlatformHostingController(rootView: OnboardingView())
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)

        // The storyboard window draws its content full-size, under the title bar,
        // which is right for the web view this replaced but clips the heading of
        // a normal layout. The safe area is where the title bar ends.
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: safe.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
#if os(iOS)
        host.didMove(toParent: self)
#elseif os(macOS)
        // The template window is sized for a small web view; the onboarding
        // needs room for the icon, the language card and the button without
        // scrolling.
        preferredContentSize = NSSize(width: 520, height: 640)
#endif
    }
}

// MARK: - Onboarding

/// The app's strings, localised in code.
///
/// A string catalogue would be idiomatic, but `scripts/regen-xcode.sh` rebuilds
/// the Xcode project from the converter and would drop a resource file it does
/// not know how to restore. Keeping the text here survives regeneration.
private enum L {
    private static let usesKorean = (Locale.preferredLanguages.first ?? "en").hasPrefix("ko")

    static func t(_ english: String, _ korean: String) -> String {
        usesKorean ? korean : english
    }
}

#if os(macOS)
private let didBecomeActive = NotificationCenter.default
    .publisher(for: NSApplication.didBecomeActiveNotification)
#else
private let didBecomeActive = NotificationCenter.default
    .publisher(for: UIApplication.didBecomeActiveNotification)
#endif

/// The target language the extension translates into, shared through the app
/// group. The popup pins or clears it; the "To" row here sets it as well, so a
/// language picked for download is the one Safari uses next.
///
/// The extension side is `SharedSettings` in
/// `Shared (Extension)/SafariWebExtensionHandler.swift`. The two cannot share a
/// file: they are separate build targets, and `scripts/regen-xcode.sh` rebuilds
/// the project from scratch, so a file added to both would be dropped without a
/// word on the next regeneration. The group identifier and the key below must
/// therefore match that file by hand — `docs/INVARIANTS.md` records the pair.
private enum ExtensionSettings {
    private static let targetKey = "targetLanguage"

    private static var defaults: UserDefaults? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
              !group.isEmpty
        else { return nil }
        return UserDefaults(suiteName: group)
    }

    /// nil means automatic — the extension picks from the system languages.
    static var target: String? {
        get {
            guard let value = defaults?.string(forKey: targetKey), !value.isEmpty else { return nil }
            return value
        }
        set {
            guard let defaults else { return }
            if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: targetKey)
            } else {
                defaults.removeObject(forKey: targetKey)
            }
        }
    }
}

private func code(_ language: Locale.Language) -> String {
    language.languageCode?.identifier ?? language.minimalIdentifier
}

private func name(_ language: Locale.Language) -> String {
    Locale.current.localizedString(forLanguageCode: code(language)) ?? code(language)
}

/// What the screen is doing about the currently selected pair.
///
/// The system download sheet cannot be used as the source of truth: it returns
/// as soon as the user dismisses it, it keeps downloading in the background
/// afterwards, it reports nothing when the user cancels, and it may not appear
/// at all on a retry while a download is already running. So progress is decided
/// here, by re-reading availability on a timer.
private enum Phase: Equatable {
    case checking
    case ready
    case needsDownload
    /// Seconds elapsed. Apple exposes no progress for language pack downloads —
    /// `LanguageAvailability` answers installed/supported/unsupported and nothing
    /// in between — so elapsed time is the only honest thing to show. Inventing a
    /// percentage would be worse than showing none.
    case downloading(elapsed: Int)
    case slow(elapsed: Int)
    /// The system is refusing download requests, so the sheet will not appear
    /// however many times the button is pressed.
    case blocked
    case unsupported
    case sameLanguage

    var isDownloading: Bool {
        switch self {
        case .downloading, .slow: return true
        default: return false
        }
    }
}

private func elapsedText(_ seconds: Int) -> String {
    seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
}

/// How long a download may run before the screen offers a way out. Polling
/// continues past this — packs really can take minutes on a slow connection.
private let slowAfter: Duration = .seconds(60)
/// The elapsed label ticks every second; availability is only re-read every
/// other tick, since that call is far heavier than redrawing a number.
private let tickInterval: Duration = .seconds(1)
private let checksPerTick = 2

private struct SafariSetupSection: View {
    private enum Guide: String, Identifiable {
        case instructions
        case settingsUnavailable

        var id: Self { self }
    }

    @State private var guide: Guide?

    var body: some View {
        VStack(spacing: 12) {
            Text(L.t("Turn on QuickGlot in Safari", "Safari에서 QuickGlot 켜기"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .multilineTextAlignment(.center)
#if os(macOS)
            if let openSettings {
                settingsButton(L.t("Open Safari Extension Settings", "Safari 확장 설정 열기"), action: openSettings)
                    .buttonStyle(.borderedProminent)
            }
            guideButton
#else
            guideButton.buttonStyle(.borderedProminent)
            if let openSettings {
                settingsButton(L.t("Open the Settings App", "설정 앱 열기"), action: openSettings)
            }
#endif
        }
        .sheet(item: $guide) { guide in
            SafariSetupGuide(settingsUnavailable: guide == .settingsUnavailable)
        }
    }

    private func settingsButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private var guideButton: some View {
        Button {
            guide = .instructions
        } label: {
            Text(L.t("See the Illustrated Guide", "그림으로 설정 방법 보기"))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private var openSettings: (() -> Void)? {
#if os(macOS)
        return {
            Task { @MainActor in
                do {
                    try await SFSafariApplication.showPreferencesForExtension(
                        withIdentifier: extensionBundleIdentifier
                    )
                } catch {
                    guide = .settingsUnavailable
                }
            }
        }
#else
        // The 26.2 SDK first exposes the settings API.
#if compiler(>=6.2.3)
        if #available(iOS 26.2, *) {
            return {
                SFSafariSettings.openExtensionsSettings(forIdentifiers: [extensionBundleIdentifier]) { error in
                    if error != nil { guide = .settingsUnavailable }
                }
            }
        }
#endif
        return nil
#endif
    }
}

private struct SafariSetupGuide: View {
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    let settingsUnavailable: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    if index == 0 { dismiss() } else { index -= 1 }
                } label: {
                    Label(L.t("Back", "뒤로"), systemImage: "chevron.left")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("safari-setup-back")
                Spacer()
                Text(L.t("Step \(index + 1) of \(Self.steps.count)", "\(Self.steps.count)단계 중 \(index + 1)단계"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)

            GeometryReader { viewport in
                ScrollView {
                    let step = Self.steps[index]
                    VStack(spacing: 20) {
                        if settingsUnavailable && index == 0 {
                            Text(L.t("Follow the guide to open Safari extension settings.",
                                     "그림을 따라 Safari 확장 프로그램 설정을 열어요."))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(step.title)
                            .font(.title2.bold())
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        step.illustration
                        VStack(spacing: 12) {
                            ForEach(step.instructions, id: \.self) { instruction in
                                Text(instruction)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.title3)
                        .lineSpacing(4)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(index)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                if index == Self.steps.count - 1 { dismiss() } else { index += 1 }
            } label: {
                Text(index == Self.steps.count - 1 ? L.t("Done", "완료") : L.t("Next", "다음"))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("safari-setup-next")
            .frame(maxWidth: 440)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(.background)
        }
#if os(macOS)
        .frame(minWidth: 400, idealWidth: 480, minHeight: 420, idealHeight: 520)
#endif
    }

    private struct Step {
        let title: String
        let instructions: [String]
        let illustration: Illustration
    }

    private enum Illustration: View {
        case screenshot(String)
        case diagram(location: String, destination: String, icon: String, action: String = "chevron.forward")

        static func localizedScreenshot(_ name: String) -> Self {
            .screenshot(name + L.t("En", "Ko"))
        }

        var body: some View {
            switch self {
            case let .screenshot(name):
                Image(name)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .accessibilityHidden(true)
            case let .diagram(location, destination, icon, action):
                diagramView(location: location, destination: destination, icon: icon, action: action)
            }
        }

        private func diagramView(location: String, destination: String, icon: String, action: String) -> some View {
            VStack(spacing: 20) {
                Image(systemName: icon)
                    .font(.system(size: 44, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 84, height: 84)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 22))
                Text(location)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Text(destination)
                        .fontWeight(.semibold)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: action)
                        .fontWeight(.semibold)
                }
                .padding(14)
                .foregroundStyle(Color.accentColor)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 24))
            .accessibilityHidden(true)
        }
    }

#if os(macOS)
    private static let platformSteps: [Step] = [
        Step(title: L.t("Open Safari Settings", "Safari 설정 열기"),
             instructions: [L.t("In Safari, choose Safari › Settings in the menu bar.",
                              "Safari를 열고 메뉴 막대에서 Safari › 설정을 선택해요.")],
             illustration: .diagram(location: "Safari", destination: L.t("Settings", "설정"), icon: "safari")),
        Step(title: L.t("Find Extensions", "확장 프로그램 탭 열기"),
             instructions: [L.t("Choose the Extensions tab in Safari Settings.",
                              "Safari 설정에서 확장 프로그램 탭을 선택해요.")],
             illustration: .diagram(location: L.t("Safari Settings", "Safari 설정"), destination: L.t("Extensions", "확장 프로그램"), icon: "puzzlepiece.extension")),
        Step(title: L.t("Turn on QuickGlot", "QuickGlot 켜기"),
             instructions: [L.t("Select the checkbox next to QuickGlot.",
                              "목록에서 QuickGlot 옆의 체크상자를 선택해요.")],
             illustration: .diagram(location: L.t("Extensions", "확장 프로그램"), destination: "QuickGlot", icon: "puzzlepiece.extension", action: "checkmark.square.fill")),
        Step(title: L.t("Allow access on a website", "웹사이트 접근 허용하기"),
             instructions: [
                 L.t("Open a website in Safari.", "Safari에서 웹사이트를 열어요."),
                 L.t("Click QuickGlot in the toolbar.", "도구 막대에서 QuickGlot을 눌러요."),
                 L.t("If Safari asks, allow access to that website.",
                     "권한 창이 뜨면 해당 웹사이트의 접근을 허용해요."),
             ],
             illustration: .diagram(location: "Safari", destination: L.t("Allow on this website", "이 웹사이트에서 허용"), icon: "globe", action: "checkmark")),
    ]
#else
    private static let platformSteps: [Step] = [
        Step(title: L.t("Find Apps in Settings", "설정에서 앱 열기"),
             instructions: [L.t("Open the Settings app, scroll down and tap Apps.",
                              "설정 앱을 열고 아래로 내려 앱을 눌러요.")],
             illustration: .localizedScreenshot("SafariGuideApps")),
        Step(title: L.t("Find Safari", "Safari 찾기"),
             instructions: [L.t("In Apps, search for Safari and tap the result.",
                              "앱 목록에서 Safari를 검색하고 결과를 눌러요.")],
             illustration: .localizedScreenshot("SafariGuideSafari")),
        Step(title: L.t("Open Extensions", "확장 프로그램 열기"),
             instructions: [L.t("In Safari settings, scroll down and tap Extensions.",
                              "Safari 설정에서 아래로 내려 확장 프로그램을 눌러요.")],
             illustration: .localizedScreenshot("SafariGuideExtensions")),
        Step(title: L.t("Choose QuickGlot", "QuickGlot 선택하기"),
             instructions: [L.t("Tap QuickGlot in the list of Safari extensions.",
                              "Safari 확장 프로그램 목록에서 QuickGlot을 눌러요.")],
             illustration: .localizedScreenshot("SafariGuideQuickGlot")),
        Step(title: L.t("Turn on the extension", "확장 프로그램 허용 켜기"),
             instructions: [L.t("Turn on Allow Extension in QuickGlot’s settings.",
                              "QuickGlot 설정에서 확장 프로그램 허용을 켜요.")],
             illustration: .localizedScreenshot("SafariGuideAllow")),
        Step(title: L.t("Allow access on a website", "웹사이트 접근 허용하기"),
             instructions: [
                 L.t("Open a website in Safari.", "Safari에서 웹사이트를 열어요."),
                 L.t("Tap the Page Menu next to the address, then tap QuickGlot.",
                     "주소 막대 옆에 있는 페이지 메뉴를 열고 QuickGlot을 눌러요."),
                 L.t("If Safari asks for access, tap Allow for One Day.",
                     "권한 창이 뜨면 ‘1일 동안 허용’을 눌러요."),
             ],
             illustration: .localizedScreenshot("SafariGuideWebsite")),
    ]
#endif

    private static let steps = platformSteps + [
        Step(title: L.t("Translate your first text", "첫 번역하기"),
             instructions: [
                 L.t("Download the languages you need in QuickGlot.", "QuickGlot에서 필요한 언어팩을 받아요."),
                 L.t("Return to Safari and select text to translate.", "Safari로 돌아가 번역할 글을 선택해요."),
             ],
             illustration: selectionIllustration),
    ]

    private static var selectionIllustration: Illustration {
#if os(macOS)
        .diagram(location: "Safari", destination: L.t("Select text to translate", "번역할 글 선택"),
                 icon: "text.viewfinder", action: "text.bubble")
#else
        .screenshot("SafariGuideSelection")
#endif
    }
}

struct OnboardingView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var languages: [Locale.Language] = []
    @State private var source = Locale.Language(identifier: "en")
    @State private var target = Locale.Language(identifier: "ko")

    @State private var phase: Phase = .checking
    @State private var sourceInstalled: Bool?
    @State private var targetInstalled: Bool?

    /// The extension's pinned target, read from the shared app group. Showing it
    /// here is the point of sharing: the app can say which pack the extension
    /// will actually need instead of guessing, and picking "To" writes it back
    /// so the two never disagree.
    @State private var extensionTarget: String?
    @State private var configuration: TranslationSession.Configuration?
    @State private var poll: Task<Void, Never>?
    @State private var prepareError: String?

    var body: some View {
        // The column is centred while it fits and scrolls once it does not —
        // a fixed centre would push the button off a short window.
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 36) {
                    hero
                    SafariSetupSection()
                    languageSection
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 40)
                .frame(maxWidth: 420)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .task { await loadLanguages() }
        .translationTask(configuration) { session in
            // Surfaces the system sheet. A normal return says only that the sheet
            // is gone — the poll started alongside it decides what happened. A
            // thrown error, though, is real information and must not be swallowed.
            do {
                prepareError = nil
                try await session.prepareTranslation()
            } catch {
                prepareError = error.localizedDescription
            }
        }
        .onReceive(didBecomeActive) { _ in
            // The popup may have re-pinned or cleared while the app was in the
            // background; "To" follows it so the row and the footnote never name
            // two languages. `languages` is empty until the first load, which
            // does this itself.
            if !languages.isEmpty { followExtensionTarget() }
            Task { await refreshStatus() }
        }
        .onDisappear { poll?.cancel() }
    }

    /// The headline is the store subtitle, so the app, the listing and the
    /// screenshots say the same thing.
    private var hero: some View {
        VStack(spacing: 24) {
            appIcon
            Text(L.t("Safari\nDrag to translate", "Safari\n드래그하면 바로 번역"))
                .font(.title.bold())
                .multilineTextAlignment(.center)
        }
    }

    /// `Resources/Icon.png` is the same artwork as the app icon, rendered by
    /// `scripts/gen-icons.sh`; the asset catalogue's icon set is not reliably
    /// loadable by name on every platform, and this file already ships in both.
    @ViewBuilder
    private var appIcon: some View {
        if let url = Bundle.main.url(forResource: "Icon", withExtension: "png") {
#if os(iOS)
            if let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().frame(width: 96, height: 96)
            }
#else
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().frame(width: 96, height: 96)
            }
#endif
        }
    }

    private var languageSection: some View {
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                if languages.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 52)
                } else {
                    languageRow("From", selection: $source, installed: sourceInstalled)
                    Divider().padding(.leading, 16)
                    languageRow("To", selection: pinnedTarget, installed: targetInstalled)
                    Divider().padding(.leading, 16)
                    statusRow
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            // What the extension will actually use. Pinned, it is the "To" row
            // above; automatic, it is whichever system language differs from the
            // text — and the row only becomes the answer once the user picks it.
            if !languages.isEmpty {
                Group {
                    if let extensionTarget, let language = languages.first(where: { code($0) == extensionTarget }) {
                        Text(L.t("The extension translates into \(name(language)).", "확장은 \(name(language))로 번역합니다."))
                    } else {
                        Text(L.t("The extension picks the language automatically. Choose To above to set it.",
                                 "확장은 언어를 자동으로 고릅니다. 위에서 To 를 고르면 그 언어로 번역합니다."))
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                // Inside the ScrollView the text is offered more width than the
                // card has, so it lays out on one line and is then clipped to
                // it — the sentence loses its end. Taking the ideal height for
                // the width actually available makes it wrap instead.
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: source) { pairChanged() }
        .onChange(of: target) { pairChanged() }
    }

    /// The "To" row's binding. A pick here is also the extension's target, so it
    /// is written through to the app group — but only from here. `target` is
    /// assigned directly when the screen loads or the popup clears the pin, and
    /// those must not turn a default into a pin.
    private var pinnedTarget: Binding<Locale.Language> {
        Binding(
            get: { target },
            set: { language in
                target = language
                ExtensionSettings.target = code(language)
                extensionTarget = code(language)
            }
        )
    }

    private var cardBackground: Color {
#if os(iOS)
        Color(.secondarySystemBackground)
#else
        Color(nsColor: .controlBackgroundColor)
#endif
    }

    /// Each language carries its own state, because a pair is often half ready
    /// and a single "Download" on the pair says nothing about which half is missing.
    @ViewBuilder
    private func languageRow(
        _ label: String,
        selection: Binding<Locale.Language>,
        installed: Bool?
    ) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(label)
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 44, alignment: .leading)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Picker(label, selection: selection) {
                    ForEach(languages, id: \.self) { Text(name($0)).tag($0) }
                }
                .labelsHidden()
                Spacer(minLength: 8)
                switch installed {
                case .some(true):
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .imageScale(.large)
                        .accessibilityLabel(L.t("On device", "기기에 있음"))
                case .some(false):
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                        .imageScale(.large)
                        .accessibilityLabel(L.t("Not downloaded", "받지 않음"))
                case nil:
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 8 : 0)
        .frame(minHeight: 52)
    }

    @ViewBuilder
    private var statusRow: some View {
        switch phase {
        case .checking:
            HStack { ProgressView().controlSize(.small); Text(L.t("Checking…", "확인 중…")).foregroundStyle(.secondary) }

        case .ready:
            Label {
                Text(L.t("Ready offline", "오프라인 준비됨")).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }

        case .needsDownload:
            HStack {
                Button(L.t("Download", "받기")) { startDownload() }
                Spacer()
                Button(L.t("Recheck", "다시 확인")) { Task { await refreshStatus() } }
                    .buttonStyle(.borderless)
            }

        case let .downloading(elapsed):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L.t("Downloading… ", "다운로드 중… ") + elapsedText(elapsed)).monospacedDigit()
                }
                Text(L.t("You can close the system dialog. The download continues, and this screen updates when it finishes.", "시스템 대화상자는 닫으셔도 됩니다. 다운로드는 계속되고, 끝나면 이 화면이 바뀝니다."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case let .slow(elapsed):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L.t("Still downloading… ", "계속 다운로드 중… ") + elapsedText(elapsed)).monospacedDigit()
                }
                Text(L.t("This is taking a while. Large packs can take several minutes. If you cancelled the download, or the connection dropped, start it again.", "오래 걸리고 있습니다. 큰 언어팩은 몇 분이 걸리기도 합니다. 다운로드를 취소했거나 연결이 끊겼다면 다시 시작하세요."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let prepareError {
                    Text(prepareError).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(L.t("Try again", "다시 시도")) { startDownload() }
                    systemSettingsButton
                    Button(L.t("Recheck", "다시 확인")) { Task { await refreshStatus() } }
                        .buttonStyle(.borderless)
                }
            }

        case .blocked:
            VStack(alignment: .leading, spacing: 8) {
                Label(L.t("The system is not accepting download requests right now", "시스템이 지금 다운로드 요청을 받지 않습니다"),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(L.t("This usually means a download was already started or cancelled recently. Pressing Download again will not bring the dialog back — manage the languages directly instead.", "이미 시작했거나 최근에 취소한 다운로드가 있으면 이렇게 됩니다. 받기를 다시 눌러도 대화상자는 돌아오지 않으니 언어를 직접 관리하세요."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let prepareError {
                    Text(prepareError).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    systemSettingsButton
                    Button(L.t("Recheck", "다시 확인")) { Task { await refreshStatus() } }
                        .buttonStyle(.borderless)
                }
            }

        case .unsupported:
            Label(L.t("Apple's on-device models don't cover this pair", "Apple 의 온디바이스 모델이 이 언어쌍을 지원하지 않습니다"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)

        case .sameLanguage:
            Text(L.t("Pick two different languages.", "서로 다른 두 언어를 고르세요.")).foregroundStyle(.secondary)
        }
    }

    /// Language packs are also manageable outside the app, which is the only way
    /// out when the system will not show its own download sheet.
    @ViewBuilder
    private var systemSettingsButton: some View {
#if os(macOS)
        Button(L.t("Open Language Settings", "언어 설정 열기")) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
#else
        Text(L.t("Manage in Settings › General › Language & Region.", "설정 › 일반 › 언어 및 지역 에서 관리하세요."))
            .font(.caption)
            .foregroundStyle(.secondary)
#endif
    }

    // MARK: - Actions

    private func pairChanged() {
        poll?.cancel()
        poll = nil
        Task { await refreshStatus() }
    }

    private func startDownload() {
        phase = .downloading(elapsed: 0)

        // translationTask only re-fires when the configuration compares unequal,
        // so a retry of the same pair has to invalidate() rather than reassign.
        if configuration?.source == source, configuration?.target == target {
            configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: source, target: target)
        }

        poll?.cancel()
        poll = Task {
            var seconds = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                if Task.isCancelled { return }
                seconds += 1

                if seconds % checksPerTick == 0 {
                    await refreshInstalled()
                    if await pairStatus() == .installed {
                        phase = .ready
                        return
                    }
                }

                if seconds >= Int(slowAfter.components.seconds) {
                    // Nothing has arrived and the system will not be asked again;
                    // keeping a spinner up would misrepresent a dead end.
                    phase = canRequestDownloads() ? .slow(elapsed: seconds) : .blocked
                } else {
                    phase = .downloading(elapsed: seconds)
                }
            }
        }
    }

    // MARK: - Status

    private func pairStatus() async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: source, to: target)
    }

    /// Whether asking for a download would actually surface the system sheet.
    /// When this is false the button is a dead end, so the screen must say so
    /// rather than letting the user press it repeatedly.
    private func canRequestDownloads() -> Bool {
        TranslationSession(installedSource: source, target: target).canRequestDownloads
    }

    /// Per-language readiness. `status(from:to:)` with a nil target answers for
    /// the source language alone, which is what the two rows need.
    private func refreshInstalled() async {
        let availability = LanguageAvailability()
        async let s = availability.status(from: source, to: nil)
        async let t = availability.status(from: target, to: nil)
        let (sourceStatus, targetStatus) = await (s, t)
        sourceInstalled = sourceStatus == .installed
        targetInstalled = targetStatus == .installed
    }

    private func refreshStatus() async {
        guard code(source) != code(target) else {
            poll?.cancel()
            phase = .sameLanguage
            sourceInstalled = nil
            targetInstalled = nil
            return
        }

        await refreshInstalled()

        switch await pairStatus() {
        case .installed:
            poll?.cancel()
            phase = .ready
        case .unsupported:
            poll?.cancel()
            phase = .unsupported
        case .supported:
            // A poll already running owns the phase; do not knock it back to
            // needsDownload while a download is still in flight.
            if poll == nil || poll?.isCancelled == true || !phase.isDownloading {
                phase = canRequestDownloads() ? .needsDownload : .blocked
            }
        @unknown default:
            phase = .needsDownload
        }
    }

    private func loadLanguages() async {
        var seen = Set<String>()
        var found: [Locale.Language] = []
        for language in await LanguageAvailability().supportedLanguages {
            guard seen.insert(code(language)).inserted else { continue }
            found.append(Locale.Language(identifier: code(language)))
        }
        languages = found.sorted { name($0) < name($1) }

        if let english = languages.first(where: { code($0) == "en" }) { source = english }

        followExtensionTarget()
        await refreshStatus()
    }

    /// Points "To" at what the extension will use. Pinned, that is the pinned
    /// language; automatic, it is the same default the extension would pick —
    /// set without pinning it, since the user may prefer it that way. Going back
    /// to the default on a cleared pin also lets the same language be picked
    /// again, which a picker already showing it would not report.
    private func followExtensionTarget() {
        extensionTarget = ExtensionSettings.target
        let wanted: Locale.Language?
        if let pinned = extensionTarget {
            wanted = languages.first(where: { code($0) == pinned })
        } else {
            let preferred = Locale.preferredLanguages.map(Locale.Language.init(identifier:))
            wanted = preferred.first(where: { code($0) != code(source) })
                .flatMap { first in languages.first(where: { code($0) == code(first) }) }
        }
        if let wanted, code(wanted) != code(target) { target = wanted }
    }
}
