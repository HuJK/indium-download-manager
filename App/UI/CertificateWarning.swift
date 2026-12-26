import DMCore
import SwiftUI

struct CertificateWarningView: View {
    let problem: CertificateProblem
    /// What lies over its lower edge.
    var bottom: CGFloat = 0
    let back: () -> Void
    let proceed: () -> Void
    @State private var expanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.red)
                Text("Your Connection Isn't Private").font(.title2.weight(.semibold))
                Text("Someone may be trying to steal your information from \(Text(verbatim: problem.host).bold()), such as passwords, messages or credit card numbers.")
                if problem.changed {
                    Text("This certificate isn't the one you allowed before. If you haven't reset or updated this device, don't continue.").bold().foregroundStyle(.red)
                }
                Text(verbatim: problem.explanation).foregroundStyle(.secondary)
                Button(action: back) { Text("Go Back").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Button(expanded ? "Hide Details" : "Advanced") { withAnimation { expanded.toggle() } }
                    .frame(maxWidth: .infinity)
                if expanded { details }
            }
            .padding(24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .safeAreaPadding(.bottom, bottom)
        .background(Color.page)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                row(L("Certificate Name"), problem.name)
                if let date = problem.validUntil { row(L("Valid Until"), date.formatted(date: .numeric, time: .omitted)) }
                row(L("SHA-256 Fingerprint"), Self.grouped(problem.fingerprint), mono: true)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.raised, in: RoundedRectangle(cornerRadius: 12))
            if problem.canProceed {
                Text("Continue only if you're sure this is the device you want to reach. The certificate is remembered for 7 days; if the site changes it, you'll be asked again.").font(.footnote).foregroundStyle(.secondary)
                Button(role: .destructive, action: proceed) {
                    Text("Continue to \(problem.host) (not secure)").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } else {
                Text(problem.reason == .revoked ? "The certificate has been revoked, so you can't continue." : "This site requires a secure connection, so you can't continue.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ title: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(mono ? .caption.monospaced() : .callout).textSelection(.enabled)
        }
    }

    private static func grouped(_ hex: String) -> String {
        let letters = Array(hex.uppercased())
        return stride(from: 0, to: letters.count, by: 2).map { String(letters[$0..<min($0 + 2, letters.count)]) }.joined(separator: " ")
    }
}
