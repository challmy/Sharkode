import SwiftUI

enum Station {
    #if os(iOS)
    static let paper = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red:0.064, green:0.069, blue:0.078, alpha:1)
                                           : UIColor(red:0.973, green:0.969, blue:0.953, alpha:1)
    })
    static let ink = Color(uiColor: UIColor { UIColor(white:$0.userInterfaceStyle == .dark ? 0.94 : 0.105, alpha:1) })
    static let onInk = Color(uiColor: UIColor { UIColor(white:$0.userInterfaceStyle == .dark ? 0.07 : 1, alpha:1) })
    #else
    static let onInk = Color.white
    static let paper = Color(red: 0.973, green: 0.969, blue: 0.953)
    static let ink = Color(white: 0.105)
    #endif
}

struct StationWordmark: View {
    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Image("PulseMark").renderingMode(.template).resizable().scaledToFit().frame(width: 29, height: 29).accessibilityHidden(true)
            Image("SharkodeWordmark").renderingMode(.template).resizable().scaledToFit().frame(width: 106, height: 25)
                .accessibilityLabel("Sharkode")
        }.foregroundStyle(Station.ink)
    }
}

struct StationKey: ButtonStyle {
    var primary = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(compact ? .subheadline : .headline, weight: .medium))
            .foregroundStyle(primary ? Station.onInk : Station.ink)
            .padding(.horizontal, compact ? 12 : 21)
            .frame(minHeight: compact ? 40 : 50)
            .background(primary ? Station.ink : Station.ink.opacity(0.055), in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.74 : 1) : 0.4)
    }
}
