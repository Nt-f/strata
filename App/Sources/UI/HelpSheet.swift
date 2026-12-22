import StrataCore
import SwiftUI

/// "?" on a capture screen: how this mode works and what the things on screen mean. Only what
/// this mode actually shows.
struct HelpSheet: View {
    let kind: AssetKind?
    var osmo = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("How it works") {
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "\(i + 1).circle.fill").foregroundStyle(.blue)
                            Text(s)
                        }
                    }
                }
                Section("On screen") {
                    ForEach(Array(legend.enumerated()), id: \.offset) { _, l in
                        HStack(spacing: 12) {
                            Image(systemName: l.icon).foregroundStyle(l.color).frame(width: 28)
                            Text(l.text)
                        }
                    }
                }
                Section("Buttons on the right") {
                    row("questionmark", .white, "This help")
                    row("square.grid.3x3", .white, "Show the LiDAR mesh (coloured by what ARKit thinks it is: walls blue, floor brown, furniture yellow)")
                    if kind == .room { row("eye", .white, "Hide or show the room outlines") }
                }
                if let k = kind, !osmo {
                    Section("What is this for?") { Text(k.explanation) }
                }
            }
            .navigationTitle(osmo ? "Osmo 360" : kind?.label ?? "Quick scan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }

    private struct Item { let icon: String; let color: Color; let text: String }

    private func row(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 28)
            Text(text)
        }
    }

    private var steps: [String] {
        if osmo {
            return ["Switch the camera on, connect it here and accept the code on its screen (first time only).",
                    "On the camera, choose 360° photo at 120 MP and lock exposure and white balance.",
                    "Best: clamp the phone to the same pole, so its position is saved with every 360° photo.",
                    "When still: put the pole down, step out of view, and wait for the voice. Then move it about half a metre.",
                    "Interval shoots on a timer. The white button always works.",
                    "The 360° photos stay on the camera's card. Copy them to the PC together with this session."]
        }
        switch kind {
        case .room:
            return ["Stand near a wall with the phone upright at chest height.",
                    "Press Start room scan. Walk slowly along the walls, pointing the phone at them.",
                    "Walls get a white outline when found; doors orange, windows blue. Go round the whole room.",
                    "When every wall has an outline, press Finish & save room. About 1–3 minutes.",
                    "Scan the room first in a project: everything else you capture lines up to it."]
        case .object:
            return ["Type what it is (or leave it blank for \"Object 1\", \"Object 2\"…).",
                    "Start detailed scan: Apple's Object Capture walks you around it and takes the photos itself (about 2 minutes).",
                    "Afterwards tap Build model & close; the 3D model appears on the object's page when it's ready.",
                    "Big furniture, or you need it placed in the room? Use Quick LiDAR scan instead: coarser, but quick and placed."]
        case .fixture:
            return ["Fixtures are small things fixed to a wall or ceiling: vents, outlets, switches, lights, smoke detectors.",
                    "Pick the type, aim the + at the middle of one and press Place.",
                    "Take 2 photos with the white button: a close-up and one showing where it is.",
                    "Optional: tap two opposite edges on screen to record its size.",
                    "Press Save. Then do the next one: each fixture is saved separately."]
        case .material:
            return ["Type what it is (e.g. Oak floor).",
                    "Aim the + at a flat, evenly lit patch and press Select surface. A green square appears.",
                    "Press Start sample, then hold the phone at each ball around the square, aimed at the square. It buzzes when an angle is done.",
                    "5 angles is enough, all 9 is best. Press Save sample."]
        case .photos:
            return ["Press Start taking photos.",
                    "Take as many photos as you like with the white button. Each is stored with where you stood.",
                    "Press Save photos."]
        default:
            return ["Press Start recording and move slowly around what you're scanning.",
                    "Photos are taken automatically as you move; there's nothing to press.",
                    "Aim to turn the dots green everywhere, then press Stop & save.",
                    "Quick scans go to the Library. Use a project for a room you want to rebuild."]
        }
    }

    private var legend: [Item] {
        var l: [Item] = []
        switch kind {
        case .room:
            l.append(Item(icon: "rectangle", color: .white, text: "White outline: a wall that's been found"))
            l.append(Item(icon: "door.left.hand.closed", color: .orange, text: "Orange: door"))
            l.append(Item(icon: "window.casement", color: .cyan, text: "Light blue: window"))
            l.append(Item(icon: "map", color: .yellow, text: "Map (top right): the room from above; the yellow arrow is you"))
            l.append(Item(icon: "circle.fill", color: .red, text: "Red dots: seen from too few angles; green dots: well covered"))
        case .object:
            l.append(Item(icon: "plus", color: .yellow, text: "Yellow +: aim it at the object when you press Start"))
            l.append(Item(icon: "square.grid.3x3", color: .blue, text: "Coloured mesh: what the LiDAR has captured so far"))
        case .fixture:
            l.append(Item(icon: "plus", color: .yellow, text: "Yellow +: aim it at the fixture"))
            l.append(Item(icon: "circle.fill", color: .teal, text: "Teal dot: where the fixture was placed"))
            l.append(Item(icon: "circle.fill", color: .pink, text: "Pink dots: the two edges you tapped to measure it"))
        case .material:
            l.append(Item(icon: "square.fill", color: .green, text: "Green square: your sample"))
            l.append(Item(icon: "circle.fill", color: .yellow, text: "Yellow ball: go there next and aim at the square"))
            l.append(Item(icon: "circle.fill", color: .green, text: "Green ball: that angle is done"))
            l.append(Item(icon: "circle.circle", color: .white, text: "Dial: the same angles seen from above; the white dot is you"))
        case .photos:
            l.append(Item(icon: "camera.metering.unknown", color: .yellow, text: "Small yellow pyramids: where photos were taken"))
        default:
            l.append(Item(icon: "circle.fill", color: .red, text: "Red dots: seen from too few angles"))
            l.append(Item(icon: "circle.fill", color: .green, text: "Green dots: well covered"))
            l.append(Item(icon: "arrow.up.circle.fill", color: .yellow, text: "Yellow arrow: the nearest area still to cover"))
        }
        l.append(Item(icon: "exclamationmark.triangle.fill", color: .orange, text: "Orange or red line at the top: something to fix now (too fast, too dark…). Nothing shown means all is well."))
        return l
    }
}
