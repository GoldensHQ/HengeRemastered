import SwiftUI
import UIKit

/// Intentional motion for Home → Session and the living Mac preview.
enum DeskMotion {
    /// Card opens into the running session.
    static let session = Animation.spring(response: 0.55, dampingFraction: 0.86)
    /// Banner / JIT status changes.
    static let jit = Animation.spring(response: 0.42, dampingFraction: 0.82)
    /// First GPU frame settles on screen.
    static let awake = Animation.spring(response: 0.5, dampingFraction: 0.78)
    /// Soft appear for the hero card.
    static let appear = Animation.spring(response: 0.55, dampingFraction: 0.9)

    static let screenNamespace = "henge.mac.screen"

    static func softImpact() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    static func mediumImpact() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}

/// Home hero preview: Ken Burns when a snapshot exists, breathing gradient when not,
/// a moving glass glare, and a soft scale-in on appear.
struct LivingMacPreview: View {
    let mac: VirtualMac
    var matchedNamespace: Namespace.ID?
    var matchedID: String?
    /// Pause continuous motion while a session covers Home.
    var paused = false

    @State private var appeared = false
    @State private var glareX: CGFloat = -0.35

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: paused)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            content(phase: t)
        }
        .aspectRatio(mac.aspect, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .scaleEffect(appeared ? 1 : 0.96)
        .opacity(appeared ? 1 : 0)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Desk.hairline, lineWidth: 0.5))
        .modifier(MatchedScreenModifier(namespace: matchedNamespace, id: matchedID, isSource: true))
        .accessibilityHidden(true)
        .onAppear {
            withAnimation(DeskMotion.appear) { appeared = true }
            withAnimation(.easeInOut(duration: 3.6).repeatForever(autoreverses: true)) {
                glareX = 1.15
            }
        }
    }

    @ViewBuilder
    private func content(phase t: TimeInterval) -> some View {
        let hasShot = FileManager.default.fileExists(atPath: MacPreview.file(for: mac).path)
        ZStack {
            if hasShot {
                kenBurns(phase: t)
            } else {
                emptyBreath(phase: t)
            }
            // Glass glare sweeping across the bezel.
            LinearGradient(
                colors: [
                    .white.opacity(0),
                    .white.opacity(0.14),
                    .white.opacity(0)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .frame(width: 90)
            .blur(radius: 8)
            .offset(x: glareX * 220 - 110)
            .blendMode(.screen)
            .allowsHitTesting(false)
        }
    }

    private func kenBurns(phase t: TimeInterval) -> some View {
        let drift = CGFloat(sin(t / 14) * 0.018)
        let zoom = 1.04 + CGFloat(sin(t / 19) * 0.015)
        return ZStack {
            Desk.raised.opacity(0.5)
            if let image = UIImage(contentsOfFile: MacPreview.file(for: mac).path) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .scaleEffect(zoom)
                    .offset(x: drift * 40, y: drift * -28)
            }
        }
    }

    private func emptyBreath(phase t: TimeInterval) -> some View {
        let pulse = 0.55 + 0.12 * sin(t / 2.4)
        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.04, green: 0.06, blue: 0.18),
                    Color(red: 0.30, green: 0.10, blue: 0.63).opacity(0.85 + 0.15 * pulse)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(0.85 + 0.1 * pulse)
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 52, weight: .ultraLight))
                .foregroundStyle(.white.opacity(0.55 + 0.2 * pulse))
                .scaleEffect(0.98 + 0.02 * pulse)
        }
    }
}

struct MatchedScreenModifier: ViewModifier {
    let namespace: Namespace.ID?
    let id: String?
    var isSource = true

    func body(content: Content) -> some View {
        if let namespace, let id {
            content.matchedGeometryEffect(id: id, in: namespace, properties: .frame, anchor: .center, isSource: isSource)
        } else {
            content
        }
    }
}

/// Black veil + letterbox that lifts when the Mac's GPU paints its first frame.
struct ScreenAwakeChrome: ViewModifier {
    @Binding var awake: Bool
    @State private var settle: CGFloat = 1.02
    @State private var didHaptic = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(awake ? settle : 1)
            .overlay {
                ZStack {
                    Color.black.opacity(awake ? 0 : 0.55)
                    // Soft letterbox while waiting for the first GPU frame.
                    if !awake {
                        VStack {
                            Rectangle().fill(.black.opacity(0.35)).frame(height: 10)
                            Spacer()
                            Rectangle().fill(.black.opacity(0.35)).frame(height: 10)
                        }
                    }
                }
                .allowsHitTesting(false)
                .animation(DeskMotion.awake, value: awake)
            }
            .onChange(of: awake) { _, isAwake in
                guard isAwake else { return }
                if !didHaptic {
                    didHaptic = true
                    DeskMotion.mediumImpact()
                }
                settle = 1.02
                withAnimation(DeskMotion.awake) { settle = 1 }
            }
    }
}

extension View {
    func screenAwakeChrome(awake: Binding<Bool>) -> some View {
        modifier(ScreenAwakeChrome(awake: awake))
    }
}
