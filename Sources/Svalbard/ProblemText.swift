import SwiftUI

/// Why a sheet's confirm button is disabled. It leads the footer and has a
/// warning sign, since in the footer's grey text it went unseen.
struct ProblemText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        }
    }
}
