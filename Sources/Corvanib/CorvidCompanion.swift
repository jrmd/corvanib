import AppKit
import SwiftUI

// MARK: - UK Corvid Companion Species

/// All eight resident breeding corvid species of the United Kingdom.
/// Each species ships with a complete 16-bit pixel-art sprite suite:
/// - 6 perched poses (`72×72`: idle, blink, alert, caw, think, happy)
/// - 5 flying wingbeat frames (`116×116`: used when dragging & in the Murder Mode flock transition)
/// - 4 shed feather variants (`56×56`: used in hover/takeoff/paste pizazz & flock slipstream)
enum CorvidSpecies: String, CaseIterable, Identifiable, Codable, Sendable {
    case carrionCrow
    case hoodedCrow
    case raven
    case rook
    case jackdaw
    case magpie
    case jay
    case chough

    var id: String { rawValue }

    static let defaultsKey = "corvidCompanionSpecies"

    static func load() -> CorvidSpecies {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let species = CorvidSpecies(rawValue: raw) else {
            return .carrionCrow
        }
        return species
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }

    // MARK: - Display Metadata

    var localizedName: String {
        switch self {
        case .carrionCrow:
            String(localized: "Carrion Crow", comment: "UK corvid companion species name: Carrion Crow.")
        case .hoodedCrow:
            String(localized: "Hooded Crow", comment: "UK corvid companion species name: Hooded Crow.")
        case .raven:
            String(localized: "Raven", comment: "UK corvid companion species name: Common Raven.")
        case .rook:
            String(localized: "Rook", comment: "UK corvid companion species name: Rook.")
        case .jackdaw:
            String(localized: "Jackdaw", comment: "UK corvid companion species name: Western Jackdaw.")
        case .magpie:
            String(localized: "Magpie", comment: "UK corvid companion species name: Eurasian Magpie.")
        case .jay:
            String(localized: "Jay", comment: "UK corvid companion species name: Eurasian Jay.")
        case .chough:
            String(localized: "Chough", comment: "UK corvid companion species name: Red-billed Chough.")
        }
    }

    var scientificName: String {
        switch self {
        case .carrionCrow: "Corvus corone"
        case .hoodedCrow: "Corvus cornix"
        case .raven: "Corvus corax"
        case .rook: "Corvus frugilegus"
        case .jackdaw: "Corvus monedula"
        case .magpie: "Pica pica"
        case .jay: "Garrulus glandarius"
        case .chough: "Pyrrhocorax pyrrhocorax"
        }
    }

    var shortTrait: String {
        switch self {
        case .carrionCrow:
            String(localized: "Glossy all-black classic", comment: "Short visual description for Carrion Crow companion.")
        case .hoodedCrow:
            String(localized: "Ash-grey mantle & black hood", comment: "Short visual description for Hooded Crow companion.")
        case .raven:
            String(localized: "Heavy bill & violet sheen", comment: "Short visual description for Raven companion.")
        case .rook:
            String(localized: "Pale bare face & dagger bill", comment: "Short visual description for Rook companion.")
        case .jackdaw:
            String(localized: "Silver nape & icy-blue eye", comment: "Short visual description for Jackdaw companion.")
        case .magpie:
            String(localized: "Pied plumage & iridescent tail", comment: "Short visual description for Magpie companion.")
        case .jay:
            String(localized: "Cinnamon-buff & blue wing bar", comment: "Short visual description for Jay companion.")
        case .chough:
            String(localized: "Curved crimson bill & red feet", comment: "Short visual description for Red-billed Chough companion.")
        }
    }

    /// Traditional English collective noun for a flock of this species.
    var collectiveNoun: String {
        switch self {
        case .carrionCrow: String(localized: "Murder", comment: "Collective noun for Carrion Crows.")
        case .hoodedCrow: String(localized: "Murder", comment: "Collective noun for Hooded Crows.")
        case .raven: String(localized: "Unkindness", comment: "Collective noun for Ravens.")
        case .rook: String(localized: "Parliament", comment: "Collective noun for Rooks.")
        case .jackdaw: String(localized: "Clattering", comment: "Collective noun for Jackdaws.")
        case .magpie: String(localized: "Tidings", comment: "Collective noun for Magpies.")
        case .jay: String(localized: "Band", comment: "Collective noun for Jays.")
        case .chough: String(localized: "Chattering", comment: "Collective noun for Choughs.")
        }
    }

    /// Subtle species-inspired accent used in picker highlights and optional sparkle tints.
    var accentColor: Color {
        switch self {
        case .carrionCrow: .corvanibBone
        case .hoodedCrow: Color(red: 0.72, green: 0.75, blue: 0.79)
        case .raven: Color(red: 0.56, green: 0.48, blue: 0.82)
        case .rook: Color(red: 0.45, green: 0.56, blue: 0.80)
        case .jackdaw: Color(red: 0.64, green: 0.76, blue: 0.88)
        case .magpie: Color(red: 0.22, green: 0.64, blue: 0.58)
        case .jay: Color(red: 0.28, green: 0.64, blue: 0.92)
        case .chough: Color(red: 0.90, green: 0.26, blue: 0.22)
        }
    }

    // MARK: - Asset Name Resolution

    enum PerchedPose: String, CaseIterable, Sendable {
        case idle = "Idle"
        case blink = "Blink"
        case alert = "Alert"
        case caw = "Caw"
        case think = "Think"
        case happy = "Happy"
    }

    /// Prefix used in Assets.xcassets for non-default species.
    /// Carrion Crow keeps the original `Crow*`, `CorvidFrame*`, and `CorvidFeather*` names.
    private var assetPrefix: String {
        switch self {
        case .carrionCrow: "Crow"
        case .hoodedCrow: "HoodedCrow"
        case .raven: "Raven"
        case .rook: "Rook"
        case .jackdaw: "Jackdaw"
        case .magpie: "Magpie"
        case .jay: "Jay"
        case .chough: "Chough"
        }
    }

    func poseAssetName(_ pose: PerchedPose) -> String {
        "\(assetPrefix)\(pose.rawValue)"
    }

    func flyingFrameAssetName(_ frame: Int) -> String {
        let clamped = ((frame % 5) + 5) % 5
        switch self {
        case .carrionCrow:
            return "CorvidFrame\(clamped)"
        default:
            return "\(assetPrefix)Frame\(clamped)"
        }
    }

    func featherAssetName(_ index: Int) -> String {
        let clamped = ((index % 4) + 4) % 4
        switch self {
        case .carrionCrow:
            return "CorvidFeather\(clamped)"
        default:
            return "\(assetPrefix)Feather\(clamped)"
        }
    }

    var allFlyingFrameAssetNames: [String] {
        (0..<5).map { flyingFrameAssetName($0) }
    }

    var allFeatherAssetNames: [String] {
        (0..<4).map { featherAssetName($0) }
    }

    private struct ThumbnailKey: Hashable {
        let species: CorvidSpecies
        let sizeTenths: Int
    }

    @MainActor
    private static var menuThumbnailCache: [ThumbnailKey: NSImage] = [:]

    /// Crisp nearest-neighbor 18×18 menu icon derived from the species' idle sprite for NSMenu items.
    @MainActor
    func menuThumbnailImage(pointSize: CGFloat = 18) -> NSImage? {
        let key = ThumbnailKey(species: self, sizeTenths: Int((pointSize * 10).rounded()))
        if let cached = Self.menuThumbnailCache[key] { return cached }
        guard let source = NSImage(named: NSImage.Name(poseAssetName(.idle))) else { return nil }
        let targetSize = NSSize(width: pointSize, height: pointSize)
        let rendered = NSImage(size: targetSize, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .none
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        rendered.isTemplate = false
        Self.menuThumbnailCache[key] = rendered
        return rendered
    }
}

// MARK: - Settings Visual Companion Picker

/// Clean 4×2 visual picker grid displaying all 8 resident UK corvid companions with live
/// pixel-art sprite previews. Drop directly into `SettingsView`'s Overlay section.
struct CorvidCompanionPicker: View {
    @Binding var selection: CorvidSpecies

    @State private var hovered: CorvidSpecies?
    @State private var celebrating: CorvidSpecies?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(CorvidSpecies.allCases) { species in
                CorvidCompanionCard(
                    species: species,
                    isSelected: selection == species,
                    isHovered: hovered == species,
                    isCelebrating: celebrating == species
                ) {
                    guard selection != species else { return }
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.72)) {
                        selection = species
                    }
                    celebrating = species
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(520))
                        if celebrating == species {
                            celebrating = nil
                        }
                    }
                }
                .onHover { inside in
                    if inside {
                        hovered = species
                    } else if hovered == species {
                        hovered = nil
                    }
                }
            }
        }
    }
}

private struct CorvidCompanionCard: View {
    let species: CorvidSpecies
    let isSelected: Bool
    let isHovered: Bool
    let isCelebrating: Bool
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var activePose: CorvidSpecies.PerchedPose {
        if isCelebrating { return .happy }
        if isHovered { return .alert }
        return .idle
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(spriteWellBackground)
                        .frame(height: 52)

                    Image(species.poseAssetName(activePose))
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 44, height: 44)
                        .offset(y: isCelebrating ? -2.5 : (isHovered ? -1 : 0))
                        .shadow(color: .black.opacity(0.32), radius: 1.5, y: 1)
                }

                Text(verbatim: species.localizedName)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(species.localizedName) (\(species.scientificName)) — \(species.shortTrait)")
        .accessibilityLabel(species.localizedName)
        .accessibilityHint(species.shortTrait)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var spriteWellBackground: Color {
        if isSelected {
            return species.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.12)
        }
        return colorScheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.035)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(
                isSelected
                    ? (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055))
                    : (isHovered
                        ? (colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.03))
                        : Color.clear)
            )
    }

    private var borderColor: Color {
        if isSelected {
            return species.accentColor.opacity(colorScheme == .dark ? 0.85 : 0.75)
        }
        if isHovered {
            return colorScheme == .dark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)
        }
        return colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }
}
