//
//  CodeView.swift
//  Interceptor
//
//  Created by devonly on 2025/08/17.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

@preconcurrency import Runestone
import SwiftUI
import TreeSitter
import TreeSitterJavaScript
import TreeSitterJavaScriptQueries
import TreeSitterJSON
import TreeSitterJSONRunestone

/// `DefaultTheme` is `final`, so this forwards every `Theme` member to it and only replaces the fonts.
/// Runestone compares themes by identity, so a new instance is created for every content size category.
final class ScaledCodeTheme: Runestone.Theme {
    static let baseFontSize: CGFloat = 17
    static let maximumFontSize: CGFloat = 40

    let contentSizeCategory: UIContentSizeCategory
    let font: UIFont
    let lineNumberFont: UIFont
    private let base: DefaultTheme = .init()

    init(contentSizeCategory: UIContentSizeCategory) {
        let traits: UITraitCollection = .init(preferredContentSizeCategory: contentSizeCategory)
        let scaled = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedSystemFont(ofSize: Self.baseFontSize, weight: .regular),
            maximumPointSize: Self.maximumFontSize,
            compatibleWith: traits,
        )
        self.contentSizeCategory = contentSizeCategory
        font = scaled
        lineNumberFont = scaled
    }

    var textColor: UIColor {
        base.textColor
    }

    var gutterBackgroundColor: UIColor {
        base.gutterBackgroundColor
    }

    var gutterHairlineColor: UIColor {
        base.gutterHairlineColor
    }

    var gutterHairlineWidth: CGFloat {
        base.gutterHairlineWidth
    }

    var lineNumberColor: UIColor {
        base.lineNumberColor
    }

    var selectedLineBackgroundColor: UIColor {
        base.selectedLineBackgroundColor
    }

    var selectedLinesLineNumberColor: UIColor {
        base.selectedLinesLineNumberColor
    }

    var selectedLinesGutterBackgroundColor: UIColor {
        base.selectedLinesGutterBackgroundColor
    }

    var invisibleCharactersColor: UIColor {
        base.invisibleCharactersColor
    }

    var pageGuideHairlineColor: UIColor {
        base.pageGuideHairlineColor
    }

    var pageGuideHairlineWidth: CGFloat {
        base.pageGuideHairlineWidth
    }

    var pageGuideBackgroundColor: UIColor {
        base.pageGuideBackgroundColor
    }

    var markedTextBackgroundColor: UIColor {
        base.markedTextBackgroundColor
    }

    var markedTextBackgroundCornerRadius: CGFloat {
        base.markedTextBackgroundCornerRadius
    }

    func textColor(for highlightName: String) -> UIColor? {
        base.textColor(for: highlightName)
    }

    func font(for highlightName: String) -> UIFont? {
        base.font(for: highlightName)
    }

    func fontTraits(for highlightName: String) -> FontTraits {
        base.fontTraits(for: highlightName)
    }

    func shadow(for highlightName: String) -> NSShadow? {
        base.shadow(for: highlightName)
    }

    func highlightedRange(forFoundTextRange foundTextRange: NSRange, ofStyle style: UITextSearchFoundTextStyle) -> HighlightedRange? {
        base.highlightedRange(forFoundTextRange: foundTextRange, ofStyle: style)
    }
}

/// A `CodeView` with actions to copy and share its text.
struct CodeInspectorView: View {
    let text: String
    let language: TreeSitterLanguage?
    @State private var toast: FeedbackToast?

    var body: some View {
        CodeView(text: text, language: language)
            .feedbackToast($toast)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(content: {
                ToolbarItemGroup(placement: .topBarTrailing, content: {
                    Button(action: copyText, label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    })
                    ShareLink(item: text)
                })
            })
    }

    private func copyText() {
        // Bodies can carry credentials: keep them off Universal Clipboard and let them expire.
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: text]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)],
        )
        toast = FeedbackToast("Copied")
    }
}

struct CodeView: UIViewControllerRepresentable {
    let text: String
    /// `nil` shows the text without syntax highlighting.
    let language: TreeSitterLanguage?

    func makeUIViewController(context: Context) -> TextViewController {
        .init(text: text, language: language)
    }

    func updateUIViewController(_ uiViewController: TextViewController, context: Context) {
        uiViewController.update(text: text, language: language)
    }
}

class TextViewController: UIViewController {
    private var text: String
    private var language: TreeSitterLanguage?
    private let textView: TextView = .init()
    private var appliedTheme: ScaledCodeTheme?
    private var renderTask: Task<Void, Never>?

    init(text: String, language: TreeSitterLanguage?) {
        self.text = text
        self.language = language
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        renderTask?.cancel()
    }

    private func makeTheme() -> ScaledCodeTheme {
        .init(contentSizeCategory: traitCollection.preferredContentSizeCategory)
    }

    /// Single UIKit path for Dynamic Type changes. Also used after `setState`, which replaces the theme with the state's.
    private func applyLatestTheme() {
        let latest = makeTheme()
        if let appliedTheme, appliedTheme.contentSizeCategory == latest.contentSizeCategory,
           textView.theme === appliedTheme
        {
            return
        }
        appliedTheme = latest
        textView.theme = latest
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        textView.accessibilityIdentifier = "CapturedBodyText"
        textView.isEditable = false
        // Keep selection disabled so Runestone's internal TextInputView cannot bypass expiring local-only Copy.
        textView.isSelectable = false
        textView.showLineNumbers = true
        textView.lineSelectionDisplayType = .disabled
        textView.showPageGuide = true
        textView.showTabs = false
        textView.showSpaces = false
        textView.showLineBreaks = false
        textView.showSoftLineBreaks = false
        textView.lineHeightMultiplier = 1.3
        textView.backgroundColor = .systemBackground
        applyLatestTheme()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: TextViewController, _) in
            controller.applyLatestTheme()
        }
        render()
        view.addSubview(textView)
        textView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    func update(text: String, language: TreeSitterLanguage?) {
        // `.json` returns a new instance on every access, so compare the underlying grammar.
        guard text != self.text || language?.languagePointer != self.language?.languagePointer else {
            return
        }
        self.text = text
        self.language = language
        if isViewLoaded { render() }
    }

    private func render() {
        renderTask?.cancel()
        // Read traits on the main actor; parsing only receives values.
        let theme = appliedTheme ?? makeTheme()
        renderTask = Task(priority: .userInitiated) { [weak self, text, language] in
            let state = await TextViewController.makeState(text: text, theme: theme, language: language)
            // A newer update may have superseded this one while it was parsing.
            guard let state, !Task.isCancelled, let self else {
                return
            }
            textView.setState(state)
            // setState adopts the state's (possibly stale) theme; reapply the latest.
            applyLatestTheme()
        }
    }

    /// Parses off the main actor.
    private nonisolated static func makeState(
        text: String,
        theme: ScaledCodeTheme,
        language: TreeSitterLanguage?,
    ) async -> TextViewState? {
        guard !Task.isCancelled else {
            return nil
        }
        guard let language else {
            return TextViewState(text: text, theme: theme)
        }
        return TextViewState(text: text, theme: theme, language: language)
    }
}

#Preview {
    CodeView(
        text: String(data: try! JSONSerialization.data(withJSONObject: [
            "key": "value",
            "array": [1, 2, 3],
            "nested": [
                "key": "nestedValue",
            ],
        ], options: .prettyPrinted), encoding: .utf8)!,
        language: .json,
    )
}
