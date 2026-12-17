import SwiftUI
import UIKit

// Small building blocks shared by every screen. One look everywhere: a dark camera view, one
// instruction card at the bottom, one big button that says what it does.

func timeString(_ s: Double) -> String {
    let t = Int(s)
    return String(format: "%d:%02d", t / 60, t % 60)
}

/// One clear instruction: optional "Step x of y", a big title and one sentence.
struct GuideText: View {
    let step: String?
    let title: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let step { Text("STEP \(step.uppercased())").font(.caption2.bold()).foregroundStyle(.secondary) }
            Text(title).font(.title3.bold())
            if !detail.isEmpty { Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Frosted card that holds the current instruction and its controls.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

/// The one main action on a capture screen, with words on it ("Start scan", "Save sample").
struct BigButton: View {
    let title: String
    var systemImage: String? = nil
    var color: Color = .blue
    var busy = false
    var enabled = true
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(.white) } else if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(.white)
            .background((enabled ? color : Color.gray).opacity(enabled ? 1 : 0.5), in: RoundedRectangle(cornerRadius: 16))
        }
        .disabled(!enabled || busy)
    }
}

/// Secondary action next to a BigButton.
struct SmallButton: View {
    let title: String
    var systemImage: String? = nil
    var role: ButtonRole? = nil
    let action: () -> Void
    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(minHeight: 54)
            .background(.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 16))
        }
        .foregroundStyle(role == .destructive ? .red : .white)
    }
}

/// Round shutter for the modes where you take photos yourself.
struct ShutterButton: View {
    var count: Int
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(.white).frame(width: 66, height: 66)
                Circle().stroke(.black.opacity(0.25), lineWidth: 2).frame(width: 58, height: 58)
                if count > 0 { Text("\(count)").font(.headline.monospacedDigit()).foregroundStyle(.black) }
            }
        }
        .accessibilityLabel("Take photo")
    }
}

/// Round translucent icon button for the right-hand column (help, mesh, overlay).
struct RoundIcon: View {
    let systemImage: String
    var active = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 44, height: 44)
                .background(active ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
                .foregroundStyle(.white)
        }
    }
}

/// Top bar of every capture screen: close, what you're capturing, and recording time.
struct CaptureTopBar: View {
    let title: String
    let subtitle: String?
    var recording = false
    var elapsed: Double = 0
    let onClose: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .foregroundStyle(.white)
            .disabled(recording)
            .opacity(recording ? 0.3 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if recording {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 10, height: 10)
                    Text(timeString(elapsed)).font(.headline.monospacedDigit())
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.black.opacity(0.5), in: Capsule())
            }
        }
    }
}

/// A single line saying what's wrong right now (or nothing at all when everything is fine).
struct ProblemLine: View {
    let text: String
    var severe = false
    var onTap: (() -> Void)? = nil
    var body: some View {
        Label(text, systemImage: severe ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
            .font(.callout.bold())
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background((severe ? Color.red : Color.orange).opacity(0.9), in: Capsule())
            .foregroundStyle(.white)
            .onTapGesture { onTap?() }
    }
}

/// Horizontal picker of short choices as capsules (categories).
struct ChoiceChips: View {
    let items: [String]
    let selection: String
    var extra: String? = nil          // a last chip like "Other…"
    let onSelect: (String) -> Void
    var onExtra: (() -> Void)? = nil
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if !items.contains(selection) { chip(selection.capitalized, on: true) {} }
                ForEach(items, id: \.self) { c in chip(c.capitalized, on: c == selection) { onSelect(c) } }
                if let extra, let onExtra { chip(extra, on: false, action: onExtra) }
            }
        }
    }
    private func chip(_ t: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(on ? Color.blue : Color.white.opacity(0.15), in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

/// Green while slow, red when motion blur / tracking loss becomes likely.
struct SpeedBar: View {
    let ang: Double, lin: Double
    var body: some View {
        let v = min(1, max(ang / 0.9, lin / 0.7))
        HStack(spacing: 8) {
            Text(v < 0.5 ? "Speed good" : v < 0.8 ? "Slow down a bit" : "Too fast")
                .font(.caption.bold()).frame(width: 104, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.15))
                    Capsule().fill(v < 0.5 ? Color.green : v < 0.8 ? Color.yellow : Color.red)
                        .frame(width: max(6, g.size.width * v))
                }
            }
            .frame(height: 6)
        }
        .animation(.linear(duration: 0.1), value: v)
    }
}

/// Arrow toward the nearest area that still needs coverage.
struct HintArrow: View {
    let direction: CGPoint
    let behind: Bool
    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) * 0.32
            let c = CGPoint(x: g.size.width / 2 + direction.x * r, y: g.size.height / 2 + direction.y * r)
            VStack(spacing: 2) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 40))
                    .rotationEffect(.radians(atan2(direction.x, -direction.y)))
                Text(behind ? "Turn around" : "Not scanned yet").font(.caption2.bold())
            }
            .foregroundStyle(.yellow)
            .shadow(radius: 3)
            .position(c)
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.3), value: direction)
    }
}

struct Crosshair: View {
    var body: some View {
        Image(systemName: "plus").font(.system(size: 36, weight: .light)).foregroundStyle(.yellow)
            .shadow(color: .black, radius: 2).allowsHitTesting(false)
    }
}

struct Unsupported: View {
    let text: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text(text).multilineTextAlignment(.center)
        }
        .padding()
    }
}

struct ShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// Thin banner while on-phone processing runs (visible from every tab).
struct JobsBanner: View {
    @ObservedObject private var jobs = Jobs.shared
    var body: some View {
        let running = jobs.jobs.values.filter { !$0.done && $0.failed == nil }
        if let j = running.first {
            HStack(spacing: 8) {
                ProgressView(value: j.progress).frame(width: 60)
                Text(j.title).font(.caption.bold()).lineLimit(1)
                Text(j.status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if running.count > 1 { Text("+\(running.count - 1)").font(.caption2.bold()) }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial)
        }
    }
}
