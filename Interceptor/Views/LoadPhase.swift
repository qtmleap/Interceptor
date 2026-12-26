import SwiftUI

/// The state of a screen that shows a copy read from the history.
enum LoadPhase<Value> {
    case loading
    case loaded(Value)
    case failed(any Error)

    var value: Value? {
        guard case let .loaded(value) = self else { return nil }
        return value
    }

    /// A failed refresh keeps what is already shown. Returns `true` when that happened, so the screen can say so.
    mutating func resolve(_ result: Result<Value, any Error>) -> Bool {
        switch result {
            case let .success(value):
                self = .loaded(value)
            case let .failure(error):
                if case .loaded = self { return true }
                self = .failed(error)
        }
        return false
    }
}

/// Shown when there is nothing to display because reading it failed.
struct LoadFailureView: View {
    let title: LocalizedStringKey
    let message: String
    let retry: () -> Void

    init(title: LocalizedStringKey, message: String, retry: @escaping () -> Void) {
        self.title = title
        self.message = message
        self.retry = retry
    }

    init(title: LocalizedStringKey, error: any Error, retry: @escaping () -> Void) {
        self.init(title: title, message: error.localizedDescription, retry: retry)
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(verbatim: message)
        } actions: {
            Button("Retry", action: retry)
                .buttonStyle(.borderedProminent)
        }
    }
}

extension FeedbackToast {
    static var refreshFailed: FeedbackToast {
        FeedbackToast("Unable to Refresh", systemImage: "exclamationmark.triangle.fill")
    }
}
