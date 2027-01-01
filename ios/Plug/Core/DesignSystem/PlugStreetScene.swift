import SwiftUI

/// A generic street, drawn flat in code: decoration behind sign-in. No signs, words, people or real
/// place. Nothing is drawn above `skyline` but flat sky, so text up there keeps a known contrast.
struct PlugStreetScene: View {
    /// The y position, from the top of this view, that the rooftops stay under.
    let skyline: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @State private var hour = Calendar.current.component(.hour, from: Date())

    /// The sky follows the phone's clock, not the sun or a location.
    static func sky(hour: Int) -> Color {
        switch hour {
        case 5..<10: return PlugTokens.Scene.skyMorning
        case 10..<17: return PlugTokens.Scene.skyDay
        default: return PlugTokens.Scene.skyEvening
        }
    }

    /// The drawing is 390 wide with its ground at y 520; the buildings are drawn 0.58 as tall.
    private static let block: CGFloat = 390
    private static let ground: CGFloat = 520
    private static let squash: CGFloat = 0.58
    private static let tallest: CGFloat = 212

    var body: some View {
        Canvas { context, size in
            let scale = min(max(size.width / Self.block, 1), 1.2)
            let groundY = skyline + Self.tallest * scale
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Self.sky(hour: hour)))
            // Wider screens repeat the block instead of growing the houses.
            for column in 0..<max(1, Int((size.width / (Self.block * scale)).rounded(.up))) {
                var street = context
                street.translateBy(x: CGFloat(column) * Self.block * scale, y: groundY)
                street.scaleBy(x: scale, y: scale)
                var houses = street
                houses.scaleBy(x: 1, y: Self.squash)
                houses.translateBy(x: 0, y: -Self.ground)
                Self.drawHouses(Pen(context: houses))
                street.translateBy(x: 0, y: -Self.ground)
                Self.drawStreet(Pen(context: street), depth: size.height / scale)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { hour = Calendar.current.component(.hour, from: Date()) }
        }
    }

    private struct Pen {
        let context: GraphicsContext
        func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ color: Color) {
            context.fill(Path(CGRect(x: x, y: y, width: width, height: height)), with: .color(color))
        }
        func shape(_ points: [(CGFloat, CGFloat)], _ color: Color) {
            var path = Path()
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
            context.fill(path, with: .color(color))
        }
        func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: Color) {
            context.fill(Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)),
                         with: .color(color))
        }
        /// A sash window with its sill and head.
        func window(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, lit: Bool = false) {
            let trim = PlugTokens.Scene.trim
            box(x - 3, y - 4, width + 6, 4, trim)
            box(x, y, width, height, lit ? PlugTokens.Scene.windowLit : PlugTokens.Scene.glass)
            box(x + width / 2 - 1, y, 2, height, trim)
            box(x, y + height * 0.45, width, 2, trim)
            box(x - 3, y + height, width + 6, 4, trim)
        }
        func tree(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) {
            var tree = context
            tree.translateBy(x: x, y: y)
            tree.scaleBy(x: scale, y: scale)
            var trunk = Path()
            for branch in [[(-4, 0), (-3, -62), (-16, -86)], [(0, -52), (14, -84)], [(-1, -64), (0, -100)]] {
                trunk.addLines(branch.map { CGPoint(x: $0.0, y: $0.1) })
            }
            tree.stroke(trunk, with: .color(PlugTokens.Scene.trunk), style: StrokeStyle(lineWidth: 7, lineCap: .round))
            let pen = Pen(context: tree)
            let leaf = PlugTokens.Scene.leaf, lit = PlugTokens.Scene.leafLit
            pen.disc(-22, -96, 24, leaf); pen.disc(18, -92, 26, leaf); pen.disc(-2, -122, 30, leaf); pen.disc(-10, -88, 20, leaf)
            pen.disc(8, -126, 20, lit); pen.disc(24, -102, 17, lit); pen.disc(-14, -118, 13, lit)
        }
    }

    private static func drawHouses(_ pen: Pen) {
        typealias C = PlugTokens.Scene
        // Far roofs and a water tower.
        pen.shape([(0, 300), (0, 226), (34, 226), (34, 208), (66, 208), (66, 238), (96, 218), (126, 238), (150, 238),
                   (150, 200), (190, 200), (190, 240), (228, 240), (252, 214), (276, 240), (300, 240), (300, 206),
                   (332, 206), (332, 194), (346, 194), (346, 206), (352, 206), (352, 246), (390, 246), (390, 520), (0, 520)], C.far)
        pen.box(304, 180, 28, 24, C.far)
        pen.shape([(301, 180), (318, 162), (335, 180)], C.far)

        // Brick rowhouse. Each building is darker on its left: one light, from the upper right.
        pen.box(0, 208, 118, 312, C.brick)
        pen.box(0, 208, 8, 312, C.brickShade)
        pen.box(0, 200, 124, 12, C.trim)
        pen.box(0, 214, 118, 5, C.brickShade)
        for (row, y) in [CGFloat(240), 308, 376].enumerated() {
            pen.window(22, y, 24, 38, lit: row == 2)
            pen.window(72, y, 24, 38, lit: row == 0)
        }
        pen.box(68, 446, 32, 66, C.door)
        pen.box(64, 440, 40, 6, C.trim)
        pen.box(60, 506, 48, 6, C.trim)
        pen.box(54, 512, 60, 8, C.kerb)

        // Gabled house with a porch.
        pen.shape([(118, 306), (190, 244), (262, 306)], C.roof)
        pen.shape([(190, 244), (262, 306), (248, 306), (190, 256)], C.roofLit)
        pen.box(214, 254, 14, 30, C.brickShade)
        pen.box(126, 304, 128, 216, C.clapboard)
        pen.box(126, 304, 14, 216, C.clapboardShade)
        for y in stride(from: CGFloat(316), through: 414, by: 14) { pen.box(140, y, 114, 1, C.clapboardShade) }
        pen.disc(190, 282, 11.5, C.trim)
        pen.disc(190, 282, 8.5, C.glass)
        pen.window(152, 328, 26, 40, lit: true)
        pen.window(206, 328, 26, 40)
        pen.shape([(114, 414), (122, 396), (258, 396), (266, 414)], C.roof)
        pen.box(114, 414, 152, 6, C.trim)
        pen.box(140, 420, 114, 86, C.porch)
        pen.box(150, 436, 34, 44, C.windowLit)
        pen.box(166, 436, 2, 44, C.trim)
        pen.box(150, 456, 34, 2, C.trim)
        pen.box(210, 434, 28, 72, C.door)
        for x in [CGFloat(124), 192, 252] { pen.box(x, 420, 6, 86, C.trim) }
        pen.box(120, 484, 72, 4, C.trim)
        for x in stride(from: CGFloat(132), through: 182, by: 10) { pen.box(x, 488, 3, 18, C.trim) }
        pen.box(114, 506, 152, 8, C.trim)
        pen.box(200, 514, 48, 6, C.kerb)

        // Corner shop with a striped awning and no sign.
        pen.box(264, 262, 126, 258, C.shop)
        pen.box(264, 262, 12, 258, C.shopShade)
        pen.box(260, 250, 130, 14, C.trim)
        pen.box(282, 238, 64, 12, C.shop)
        pen.window(290, 292, 24, 36)
        pen.window(342, 292, 24, 36, lit: true)
        pen.box(276, 366, 114, 24, C.trim)
        for stripe in 0..<8 {
            let color = stripe.isMultiple(of: 2) ? C.awning : C.awningStripe
            let top = 270 + CGFloat(stripe) * 15, bottom = 262 + CGFloat(stripe) * 17
            pen.shape([(top, 398), (top + 15, 398), (bottom + 17, 428), (bottom, 428)], color)
            var scallop = Path()
            scallop.move(to: CGPoint(x: bottom, y: 428))
            scallop.addQuadCurve(to: CGPoint(x: bottom + 17, y: 428), control: CGPoint(x: bottom + 8.5, y: 438))
            pen.context.fill(scallop, with: .color(color))
        }
        pen.box(276, 442, 70, 56, C.windowLit)
        pen.box(310, 442, 3, 56, C.trim)
        pen.box(276, 458, 70, 2, C.trim)
        pen.box(354, 440, 30, 72, C.door)
        pen.box(359, 447, 20, 30, C.windowLit)
        pen.box(276, 498, 70, 14, C.shopShade)
    }

    private static func drawStreet(_ pen: Pen, depth: CGFloat) {
        typealias C = PlugTokens.Scene
        pen.box(0, 520, 390, 30, C.pavement)
        pen.box(0, 548, 390, 8, C.kerb)
        pen.box(0, 556, 390, depth, C.road)
        for x in stride(from: CGFloat(40), through: 360, by: 64) { pen.box(x, 520, 1, 28, C.kerb) }
        for x in stride(from: CGFloat(12), through: 372, by: 72) { pen.box(x, 640, 36, 6, C.pavement) }
        pen.tree(16, 540, 1)
        pen.tree(262, 538, 0.8)
        pen.box(108, 420, 5, 126, C.post)
        pen.box(102, 544, 17, 6, C.post)
        pen.shape([(99, 420), (122, 420), (117, 404), (104, 404)], C.post)
        pen.box(103, 420, 15, 14, C.windowLit)
    }
}
