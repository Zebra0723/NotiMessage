import AppKit
import LinkPresentation
import SwiftUI

/// Title, site and picture for a link, fetched once per URL with LinkPresentation (the same
/// framework Messages uses). Previews can be switched off in Settings › General.
@MainActor
final class LinkPreviewCache {
    static let shared = LinkPreviewCache()

    struct Preview {
        var title: String?
        var host: String
        var image: NSImage?
    }

    private var done: [URL: Preview] = [:]
    private var failed: Set<URL> = []
    private var inflight: [URL: Task<Preview?, Never>] = [:]

    func cached(_ url: URL) -> Preview? { done[url] }

    func preview(for url: URL) async -> Preview? {
        if let hit = done[url] { return hit }
        if failed.contains(url) { return nil }
        if let running = inflight[url] { return await running.value }
        let task = Task { @MainActor () -> Preview? in
            let provider = LPMetadataProvider()
            provider.timeout = 10
            guard let meta = try? await provider.startFetchingMetadata(for: url) else { return nil }
            let image = await LinkPreviewCache.loadImage(meta.imageProvider ?? meta.iconProvider)
            let host = (meta.url ?? url).host()?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression) ?? url.absoluteString
            return Preview(title: meta.title, host: host, image: image)
        }
        inflight[url] = task
        let result = await task.value
        inflight[url] = nil
        if let result { done[url] = result } else { failed.insert(url) }
        return result
    }

    private static func loadImage(_ provider: NSItemProvider?) async -> NSImage? {
        guard let provider, provider.canLoadObject(ofClass: NSImage.self) else { return nil }
        return await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: NSImage.self) { obj, _ in
                cont.resume(returning: obj as? NSImage)
            }
        }
    }
}

struct LinkPreviewCard: View {
    let url: URL
    var mine = false
    @State private var preview: LinkPreviewCache.Preview?

    var body: some View {
        Group {
            if let preview {
                Button { NSWorkspace.shared.open(url) } label: { card(preview) }
                    .buttonStyle(.plain)
                    .help(url.absoluteString)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: mine ? .topTrailing : .topLeading)))
            }
        }
        .task(id: url) {
            if let hit = LinkPreviewCache.shared.cached(url) { preview = hit; return }
            let p = await LinkPreviewCache.shared.preview(for: url)
            withAnimation(.snappy) { preview = p }
        }
    }

    private func card(_ p: LinkPreviewCache.Preview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let img = p.image, img.size.width >= 120 {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 280, height: 150)
                    .clipped()
            }
            HStack(spacing: 8) {
                if let img = p.image, img.size.width < 120 {
                    Image(nsImage: img).resizable().scaledToFit().frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.title ?? p.host)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                    Text(p.host)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(width: 280, alignment: .leading)
            .background(Color.theirBubble)
        }
        .frame(width: 280)
        .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }
}
