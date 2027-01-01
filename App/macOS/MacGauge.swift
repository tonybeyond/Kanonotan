import AppKit
import KanonotanKit
import SwiftUI

/// What this Mac uses now, at the foot of the sidebar.
struct MacGauge: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let load = app.load
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("This Mac now").fontWeight(.semibold)
                Spacer()
                Text("\(load.available.formatted(.byteCount(style: .memory))) available")
                if let monitor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                    Button("Open Activity Monitor", systemImage: "arrow.up.right.square") { NSWorkspace.shared.openApplication(at: monitor, configuration: .init()) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open Activity Monitor")
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
                GridRow {
                    Text("Memory")
                    Bar(parts: [.init(share: share(load.used, load.memory), color: load.pressure.color)])
                    Text("\(load.used.formatted(.byteCount(style: .memory))) of \(load.memory.formatted(.byteCount(style: .memory)))")
                }
                .help("What the programs and macOS hold, the running model included. Green: macOS has room. Orange or red: it runs short, and everything slows down.")
                row("Processor", load.processor)
                row("Graphics", load.graphics).help("The graphics chip, which does most of a model's work.")
            }
        }
        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        .padding(10)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .padding([.horizontal, .bottom], 8)
    }

    private func row(_ title: LocalizedStringKey, _ value: Double?) -> some View {
        GridRow {
            Text(title)
            Bar(parts: [.init(share: value ?? 0, color: .teal)])
            Text(value?.formatted(.percent.precision(.fractionLength(0))) ?? "–")
        }
    }
}

private func share(_ part: Int64, _ whole: Int64) -> Double { whole > 0 ? min(max(Double(part) / Double(whole), 0), 1) : 0 }

extension MacLoad.Pressure {
    var color: Color {
        switch self {
        case .normal: .green
        case .high: .orange
        case .critical: .red
        }
    }
}

/// Parts of a whole, side by side.
private struct Bar: View {
    struct Part { let share: Double; let color: Color }
    let parts: [Part]
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { space in
            HStack(spacing: 2) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Rectangle().fill(part.color).frame(width: max(space.size.width * part.share - (parts.count > 1 ? 2 : 0), 0))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: height)
        .background(.quaternary)
        .clipShape(.capsule)
        .accessibilityHidden(true)
    }
}

/// Whether a model finds room in memory at this moment, with what else is open.
struct RoomRow: View {
    @Environment(AppModel.self) private var app
    let model: AppModel.Startable
    let required: Int64

    var body: some View {
        let load = app.load, running = app.server.isRunning ? app.server.status?.memoryBytes ?? 0 : 0, serves = app.isServing(model)
        let room = load.room(for: serves ? running : required, running: running)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Memory at this moment")
                Spacer()
                if serves {
                    Text("\(load.available.formatted(.byteCount(style: .memory))) available").foregroundStyle(.secondary)
                } else if room.left >= 0 {
                    Label("There is room", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Label("\(size(-room.left)) short", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            Bar(parts: [.init(share: share(room.others, load.memory), color: .gray), .init(share: min(share(room.model, load.memory), 1 - share(room.others, load.memory)), color: room.left < 0 ? .orange : .teal)], height: 10)
            HStack(spacing: 14) {
                key(.gray, "Used by the rest: \(size(room.others))")
                key(room.left < 0 ? .orange : .teal, serves ? "This model: \(size(room.model))" : "This model: about \(size(room.model))")
                if room.left >= 0 { key(Color(nsColor: .quaternaryLabelColor), "Left: \(size(room.left))") }
            }
            .font(.caption).foregroundStyle(.secondary)
            if !serves, running > 0 { Text("Counted without the running model, which stops first.").font(.caption).foregroundStyle(.secondary) }
            if !serves, room.left < 0 { Text("Close some apps before you start it, or choose a shorter context: the Mac would slow down.").font(.caption).foregroundStyle(.secondary) }
        }
        .monospacedDigit()
    }

    private func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .memory)) }

    private func key(_ color: Color, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 5) { Circle().fill(color).frame(width: 7, height: 7); Text(text) }
    }
}
