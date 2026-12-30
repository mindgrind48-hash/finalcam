import SwiftUI

/// Lightweight, non-intrusive `ⓘ` help button opening a plain-English explanation popover/sheet
/// so any user immediately understands every camera, editor, bokeh, and export control.
struct InfoHelpButton: View {
    let title: String
    let explanation: String
    let tip: String?
    var tint: Color = .white.opacity(0.65)
    var size: CGFloat = 13

    @State private var isPresented = false

    init(_ title: String, _ explanation: String, tip: String? = nil, tint: Color = .white.opacity(0.65), size: CGFloat = 13) {
        self.title = title
        self.explanation = explanation
        self.tip = tip
        self.tint = tint
        self.size = size
    }

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: size, weight: .semibold))
                .foregroundColor(tint)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Help: \(title)")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.yellow)
                    Text(title)
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.white)
                    Spacer()
                    Button {
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
                Text(explanation)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                if let tip, !tip.isEmpty {
                    HStack(alignment: .top, spacing: 5) {
                        Text("Tip:")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.cyan)
                        Text(tip)
                            .font(.caption2)
                            .foregroundColor(.cyan.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
            .frame(maxWidth: 310)
            .background(Color(white: 0.12))
            .presentationCompactAdaptation(.popover)
        }
    }
}
