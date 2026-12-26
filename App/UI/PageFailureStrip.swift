import SwiftUI

struct PageFailureStrip: View {
    let failure: PageFailure
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Couldn't open \(failure.url.host ?? failure.url.absoluteString)").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(failure.message).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if failure.canRetry { Button("Try Again", action: retry).font(.subheadline) }
            Button(action: close) { Image(systemName: "xmark").font(.footnote) }
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }
}
