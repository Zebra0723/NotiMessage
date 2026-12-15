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
}

/// A message I just sent, on its way from the compose field to its bubble.
struct SendFlight: Equatable {
    let messageId: String
    let chatId: String
    let text: String
    /// Where the typed text was in the compose field, in `ChatSpace`.
    let from: CGRect
}

/// The iMessage send. The text lifts off exactly where you typed it and turns into a blue bubble with
/// a tail as it flies up and across into place, while the transcript slides up to make room. Drawn over
/// the conversation; the real bubble stays hidden underneath until this one lands on it.
struct FlyingBubble: View {
    let flight: SendFlight
    /// The real bubble's frame in `ChatSpace`, or nil until it's laid out.
    let to: CGRect?
    var landed: () -> Void

    @State private var flown = false

    private let padLeading: CGFloat = 12
    private let padTrailing: CGFloat = 12 + BubbleMetrics.tail
    private let padVertical: CGFloat = 7

    /// Where it starts: the bubble's own size, placed so its text sits on the text you typed.
    private var start: CGRect {
        let size = to?.size ?? CGSize(width: flight.from.width + padLeading + padTrailing,
                                      height: flight.from.height + 2 * padVertical)
        return CGRect(x: flight.from.minX - padLeading, y: flight.from.minY - padVertical,
                      width: size.width, height: size.height)
    }

    var body: some View {
        let r = flown ? (to ?? start) : start
        // Laid out at the width it will have in the bubble for the whole trip, so it never rewraps.
        let textWidth = (to.map { $0.width - padLeading - padTrailing } ?? flight.from.width) + 1
        MessageBubbleShape(mine: true, tail: true)
            .fill(Color.myBubble.opacity(flown ? 1 : 0))
            .frame(width: r.width, height: r.height)
            .overlay(alignment: .topLeading) {
                MarkdownText(text: flight.text, isMine: true)
                    .font(.system(size: 13.5))
                    .foregroundStyle(flown ? Color.white : Color.primary)
                    .frame(width: max(textWidth, 1), alignment: .leading)
                    .padding(.top, padVertical)
                    .padding(.leading, padLeading)
            }
            .position(x: r.midX, y: r.midY)
            .allowsHitTesting(false)
            .onChange(of: to) { old, new in
                // Take off once we know where the bubble is; if it moves (the transcript is still
                // scrolling), keep heading for it.
                if old == nil, new != nil {
                    withAnimation(.bubbleSend, completionCriteria: .logicallyComplete) {
                        flown = true
                    } completion: {
                        landed()
                    }
                }
            }
            .animation(flown ? .bubbleSend : nil, value: to)
            .onAppear {
                if to != nil {
                    withAnimation(.bubbleSend, completionCriteria: .logicallyComplete) {
                        flown = true
                    } completion: {
                        landed()
                    }
                }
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
