import AppKit
import SwiftUI

extension Color {
    /// Messages blue (#007AFF light, #0A84FF dark).
    static let myBubble = Color(nsColor: NSColor(name: "myBubble") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.039, green: 0.518, blue: 1.0, alpha: 1)
            : NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1)
    })
    /// Messages grey (#E9E9EB light, #3B3B3D dark).
    static let theirBubble = Color(nsColor: NSColor(name: "theirBubble") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.231, green: 0.231, blue: 0.239, alpha: 1)
            : NSColor(srgbRed: 0.914, green: 0.914, blue: 0.922, alpha: 1)
    })
    /// The transcript itself: plain, no wallpaper.
    static let transcript = Color(nsColor: .textBackgroundColor)
}

enum BubbleMetrics {
    /// Width of the tail gutter beside every bubble, so bubbles in a run line up.
    static let tail: CGFloat = 7
    static let radius: CGFloat = 17
    static let avatar: CGFloat = 28
}

extension Animation {
    /// A sent bubble rising out of the compose field.
    static let bubbleSend = Animation.spring(response: 0.44, dampingFraction: 0.78)
    /// A reply popping in.
    static let bubbleReceive = Animation.spring(response: 0.36, dampingFraction: 0.8)
}

/// The iMessage bubble: a continuous rounded rectangle, plus the curled tail on the last bubble of a run.
/// Drawn tail-right for my messages and mirrored for everyone else's. The rect always includes the
/// tail gutter (`BubbleMetrics.tail`); bubbles without a tail leave it empty.
struct MessageBubbleShape: Shape {
    var mine: Bool
    var tail: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let t = BubbleMetrics.tail
        let r = min(BubbleMetrics.radius, h / 2)
        let bw = max(w - t, 2 * r)

        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + (mine ? x : w - x), y: rect.minY + y)
        }

        var path = Path()
        path.move(to: p(r, 0))
        path.addLine(to: p(bw - r, 0))
        path.addArc(tangent1End: p(bw, 0), tangent2End: p(bw, h), radius: r)
        if tail {
            // Outer swoop: the right edge bends out to the tip at the bottom corner.
            let a = min(9, h - r)
            path.addLine(to: p(bw, h - a))
            path.addCurve(to: p(bw + t, h - 0.2), control1: p(bw, h - a * 0.53), control2: p(bw + t * 0.41, h - 1.13))
            path.addLine(to: p(bw + t, h))
            path.addLine(to: p(bw + t * 0.5, h))
            // Inner curl back up into the shallow notch, then down into the bottom edge.
            path.addCurve(to: p(bw - 6, h - 4), control1: p(bw - 1, h), control2: p(bw - 4, h - 2.2))
            path.addCurve(to: p(bw - r, h), control1: p(bw - 9.05, h - 1.41), control2: p(bw - 13, h))
        } else {
            path.addArc(tangent1End: p(bw, h), tangent2End: p(0, h), radius: r)
        }
        path.addArc(tangent1End: p(0, h), tangent2End: p(0, 0), radius: r)
        path.addArc(tangent1End: p(0, 0), tangent2End: p(w, 0), radius: r)
        path.closeSubpath()
        return path
    }
}

/// How a new bubble arrives: mine rises out of the compose field and settles; replies pop up from
/// their corner.
struct BubbleFlight: ViewModifier {
    var progress: Double
    var mine: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(mine ? 0.86 + 0.14 * progress : 0.6 + 0.4 * progress,
                         anchor: mine ? .bottomTrailing : .bottomLeading)
            .offset(y: (1 - progress) * (mine ? 64 : 10))
            .opacity(mine ? 0.35 + 0.65 * progress : progress)
    }
}

extension AnyTransition {
    static func bubble(mine: Bool) -> AnyTransition {
        .asymmetric(
            insertion: .modifier(active: BubbleFlight(progress: 0, mine: mine), identity: BubbleFlight(progress: 1, mine: mine)),
            removal: .opacity
        )
    }
}

/// One conversation's coordinate space (transcript, header and compose field together), so a sent
/// message can fly from the compose field to its place in the transcript.
enum ChatSpace {
    static let name = "chat"
    /// The id of the spot under the last message, to scroll to.
    static let bottom = "bottom"
}

/// A message I just sent, on its way from the compose field to its bubble.
struct SendFlight: Equatable {
    let messageId: String
    let chatId: String
    let text: String
    /// Where the typed text was in the compose field, in `ChatSpace`.
    let from: CGRect
}

/// The iMessage send. The text lifts off exactly where you typed it, already a blue bubble with a tail,
/// and flies up and across into place, while the transcript slides up to make room. Drawn over
/// the conversation; the real bubble stays hidden underneath until this one lands on it.
///
/// The bubble is laid out once, at its final size, and moved as one piece with an offset, so the text
/// can never drift from its bubble on the way.
struct FlyingBubble: View {
    let flight: SendFlight
    /// The real bubble's frame in `ChatSpace`, or nil until it's laid out.
    let to: CGRect?
    var landed: () -> Void

    /// Where it's flying: the real bubble, once the transcript has made room for it.
    @State private var target: CGRect?
    @State private var latest: CGRect?
    @State private var moved = false

    private let padLeading: CGFloat = 12
    private let padTrailing: CGFloat = 12 + BubbleMetrics.tail
    private let padVertical: CGFloat = 7

    var body: some View {
        Group {
            if let target {
                // Starts with its text exactly on the text you typed.
                let dx = flight.from.minX - padLeading - target.minX
                let dy = flight.from.minY - padVertical - target.minY
                MessageBubbleShape(mine: true, tail: true)
                    .fill(Color.myBubble)
                    .overlay(alignment: .topLeading) {
                        MarkdownText(text: flight.text, isMine: true)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Color.white)
                            .frame(width: max(target.width - padLeading - padTrailing + 1, 1), alignment: .leading)
                            .padding(.top, padVertical)
                            .padding(.leading, padLeading)
                    }
                    .frame(width: target.width, height: target.height)
                    .offset(x: moved ? 0 : dx, y: moved ? 0 : dy)
                    .position(x: target.midX, y: target.midY)
                    .onAppear(perform: takeOff)
            } else {
                // Until the transcript has made room (a few frames): already a bubble, right where you typed.
                MarkdownText(text: flight.text, isMine: true)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color.white)
                    .padding(.vertical, padVertical)
                    .padding(.leading, padLeading)
                    .padding(.trailing, padTrailing)
                    .background(MessageBubbleShape(mine: true, tail: true).fill(Color.myBubble))
                    .frame(width: max(flight.from.width, 1) + padLeading + padTrailing, alignment: .topLeading)
                    .offset(x: flight.from.minX - padLeading, y: flight.from.minY - padVertical)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .allowsHitTesting(false)
        .onChange(of: to, initial: true) { _, new in
            latest = new
            if let target, let new, new != target {
                // The bubble moved while in flight (a typing indicator appeared under it): follow it.
                withAnimation(.bubbleSend) { self.target = new }
            } else if target == nil, new != nil {
                // Give the transcript a moment to scroll the new bubble into place, then go.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(40))
                    if self.target == nil { self.target = latest }
                }
            }
        }
    }

    /// Blue from the first frame, like Messages: the bubble leaves the field already sent.
    private func takeOff() {
        withAnimation(.bubbleSend, completionCriteria: .logicallyComplete) {
            moved = true
        } completion: {
            landed()
        }
    }
}

extension String {
    /// One to three emoji and nothing else: shown big, without a bubble, like Messages.
    var isJumboEmoji: Bool {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 3, !t.contains(" ") else { return false }
        return t.allSatisfy { ch in
            let scalars = ch.unicodeScalars
            guard let first = scalars.first else { return false }
            return first.properties.isEmojiPresentation || (first.properties.isEmoji && scalars.count > 1)
        }
    }

    /// The first web link in the text, for a preview card.
    var firstWebLink: URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let ns = self as NSString
        for match in detector.matches(in: self, range: NSRange(location: 0, length: ns.length)) {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                return url
            }
        }
        return nil
    }
}
