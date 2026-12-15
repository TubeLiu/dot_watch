import SwiftUI
import WidgetKit

private struct DotEntry: TimelineEntry { let date: Date }
private struct DotProvider: TimelineProvider {
    func placeholder(in context: Context) -> DotEntry { DotEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (DotEntry) -> Void) { completion(DotEntry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<DotEntry>) -> Void) {
        completion(Timeline(entries: [DotEntry(date: .now)], policy: .never))
    }
}

/// La bola de Dot dibujada con degradados violeta y cian, sin imagen: se ve
/// nítida en cualquier tamaño y no choca con el límite de imágenes de las
/// complicaciones (watchOS deja un círculo gris si una imagen es grande).
/// En las esferas de un solo color el volumen va en la transparencia.
private struct DrawnDot: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let color = renderingMode == .fullColor
            ZStack {
                Circle().fill(EllipticalGradient(
                    colors: color
                        ? [Self.rgb(0xC85EFB), Self.rgb(0x7E0AF3), Self.rgb(0x4A04B4), Self.rgb(0x2C0285)]
                        : [.white, .white.opacity(0.75), .white.opacity(0.5), .white.opacity(0.4)],
                    center: UnitPoint(x: 0.3, y: 0.26), startRadiusFraction: 0, endRadiusFraction: 0.95))
                Circle().fill(LinearGradient(
                    stops: [.init(color: .clear, location: 0.45),
                            .init(color: (color ? Self.rgb(0x2EC8FF) : .white).opacity(0.8), location: 1)],
                    startPoint: .top, endPoint: .bottom))
                Circle().strokeBorder(LinearGradient(
                    colors: color ? [Self.rgb(0xB46BFF).opacity(0.7), Self.rgb(0x3FE6FF)] : [.white.opacity(0.6), .white],
                    startPoint: .top, endPoint: .bottom), lineWidth: max(1, side * 0.04))
                Ellipse().fill(.white.opacity(0.9))
                    .frame(width: side * 0.17, height: side * 0.08)
                    .rotationEffect(.degrees(35))
                    .position(x: side * 0.71, y: side * 0.2)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .widgetAccentable()
    }

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

private struct DotComplicationView: View {
    @Environment(\.widgetFamily) private var family
    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                Text("Dot")
            case .accessoryRectangular:
                HStack(spacing: 8) {
                    DrawnDot().frame(width: 44, height: 44)
                    VStack(alignment: .leading) {
                        Text("Dot").font(.headline)
                        Text("呼叫 Dot").font(.caption)
                    }
                }
            case .accessoryCorner:
                DrawnDot().widgetLabel { Text("Dot") }
            default:
                DrawnDot()
            }
        }
        .containerBackground(.clear, for: .widget)
        .widgetURL(URL(string: "dotwatch://call"))
        .accessibilityLabel("呼叫 Dot")
    }
}

@main struct DotComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DotLauncher", provider: DotProvider()) { _ in DotComplicationView() }
            .configurationDisplayName("Dot")
            .description("轻点表盘图标即可呼叫 Dot。")
            .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}
