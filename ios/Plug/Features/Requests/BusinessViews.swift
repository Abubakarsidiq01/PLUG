import AVFoundation
import MapKit
import Speech
import SwiftUI
import UniformTypeIdentifiers

/// A monogram on sand when a business has chosen not to share a photo.
enum BusinessPortraitCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 100
        return cache
    }()
}

struct BusinessPortrait: View {
    let name: String
    let photo: String?
    var size: CGFloat = PlugTokens.Layout.portrait
    private var picture: UIImage? {
        guard let photo, photo.count <= 65536 else { return nil }
        let key = photo as NSString
        if let cached = BusinessPortraitCache.images.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: photo), let decoded = UIImage(data: data) else { return nil }
        BusinessPortraitCache.images.setObject(decoded, forKey: key)
        return decoded
    }
    var body: some View {
        Group {
            if let picture {
                Image(uiImage: picture).resizable().scaledToFill()
            } else {
                Text(name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased())
                    .plugDisplay(size >= PlugTokens.Layout.portrait ? 24 : 17, weight: 500, relativeTo: .title3)
                    .lineLimit(1).minimumScaleFactor(0.4)
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(PlugTokens.Color.sunk)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

}

struct BusinessIdentity: View {
    let name: String
    let business: BusinessProfile?
    let score: ProviderScore
    var prominent = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2))
            : AnyLayout(HStackLayout(alignment: .center, spacing: PlugTokens.Space.s4))
        layout {
            BusinessPortrait(name: name, photo: business?.photoBase64,
                             size: prominent ? PlugTokens.Layout.portraitLarge : PlugTokens.Layout.portraitSmall)
            VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                Text(name).plugText(prominent ? .title : .title3).foregroundStyle(PlugTokens.Color.ink900)
                if let line = scoreText(score) {
                    Text(line).plugText(.bodySmall).foregroundStyle(PlugTokens.Color.ink600)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct BusinessLinks: View {
    let links: [BusinessLink]
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = PlugTokens.Layout.icon
    var body: some View {
        ForEach(Array(links.enumerated()), id: \.offset) { _, link in
            if let url = link.destination {
                Link(destination: url) {
                    HStack(alignment: .center, spacing: PlugTokens.Space.s2) {
                        Image(systemName: link.label.lowercased().contains("instagram") ? "camera.fill" : "globe")
                            .font(.system(size: min(glyph, PlugTokens.Layout.iconMax), weight: .regular))
                            .frame(width: PlugTokens.minTouchTarget, height: PlugTokens.minTouchTarget)
                            .overlay(RoundedRectangle(cornerRadius: PlugShape.control, style: .continuous).strokeBorder(PlugTokens.Color.rule300, lineWidth: PlugShape.rule))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                            Text(link.label).plugText(.action)
                            Text(url.host() ?? "").plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").fontWeight(.medium).accessibilityHidden(true)
                    }
                    .foregroundStyle(PlugTokens.Color.ink900)
                    .padding(.vertical, PlugTokens.Space.s1)
                    .frame(minHeight: PlugTokens.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Opens the business's external website")
            }
        }
    }
}

extension View {
    /// One card style; the name stays for its call sites.
    func marketCard() -> some View { plugCard() }
}

struct FlowMetrics: View {
    let items: [(String, String, String)]
    var compact = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        // One row when every label fits whole; otherwise a column, so "Answered" never breaks.
        if typeSize.isAccessibilitySize {
            cells(AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2)), whole: false)
        } else {
            ViewThatFits(in: .horizontal) {
                cells(AnyLayout(HStackLayout(alignment: .top, spacing: PlugTokens.Space.s2)), whole: true)
                cells(AnyLayout(VStackLayout(alignment: .leading, spacing: PlugTokens.Space.s2)), whole: false)
            }
        }
    }
    private func cells(_ layout: AnyLayout, whole: Bool) -> some View {
        layout {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: PlugTokens.Space.s1) {
                    Text(item.0).plugText(.caption).foregroundStyle(PlugTokens.Color.ink600)
                        .fixedSize(horizontal: whole, vertical: false)
                    Text(item.1).plugText(compact ? .title3 : .title2)
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
