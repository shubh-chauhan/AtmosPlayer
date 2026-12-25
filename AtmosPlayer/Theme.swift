import SwiftUI
import UIKit

/// App-wide look, taken from the icon: its red on near-black, with white for buttons.
enum Brand {
    /// Switches, selections, links.
    static let accent = Color(red: 1.0, green: 0.30, blue: 0.26)
}

/// The one main button of a page: white with black text, like Play.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .background(.white, in: Capsule())
            .foregroundStyle(.black)
            .tint(.black)
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}

/// Switches in the brand colour. The app's tint is white (Apple TV style buttons), which made
/// a switch that's on look white-on-white.
struct BrandToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        BrandSwitch(configuration: configuration)
    }
}

/// The iPhone's green switch, drawn by hand: on Liquid Glass the system one picks up the
/// player's white tint and reads white-on-white whether it is on or off.
private struct BrandSwitch: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) { configuration.isOn.toggle() }
            UISelectionFeedbackGenerator().selectionChanged()
        } label: {
            HStack(spacing: 12) {
                configuration.label
                    .frame(maxWidth: .infinity, alignment: .leading)
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? Color(uiColor: .systemGreen) : Color.white.opacity(0.22))
                    Circle()
                        .fill(.white)
                        .padding(2.5)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                }
                .frame(width: 51, height: 31)
                .opacity(isEnabled ? 1 : 0.45)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

extension View {
    /// Liquid Glass on iOS 26 and later, a blurred material before that.
    @ViewBuilder
    func glass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }

    /// A "Done" button above the keyboard, for fields where Return doesn't close it.
    func keyboardDoneButton() -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { dismissKeyboard() }
                    .fontWeight(.semibold)
            }
        }
    }
}

@MainActor
func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// Buttons that shrink slightly while pressed, like the system's media controls.
struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.88

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

// MARK: - iPad

/// Sizes that differ between iPhone and iPad.
enum Device {
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad
    /// "iPad" or "iPhone", for text that names the device ("on this iPad").
    static let name = isPad ? "iPad" : "iPhone"
    /// Posters, cards and stills are this much larger on iPad's bigger screen.
    static let scale: CGFloat = isPad ? 1.32 : 1
    static func size(_ value: CGFloat) -> CGFloat { (value * scale).rounded() }
    /// The page's side margin.
    static let margin: CGFloat = isPad ? 32 : 20
    /// Section headings ("Trending", "About"…): a size up on iPad, where they head far wider rows.
    static let sectionFont: Font = isPad ? .title2.bold() : .title3.bold()
    /// Room between a page's sections: more on iPad's taller screen.
    static let sectionSpacing: CGFloat = isPad ? 44 : 32
    /// Player transport buttons are this much larger on iPad, where they sit farther apart.
    static let controlScale: CGFloat = isPad ? 1.22 : 1
}

/// Keeps lists and forms to a comfortable reading width on iPad instead of stretching every
/// row across the whole screen. The list still scrolls from anywhere.
private struct ReadableWidth: ViewModifier {
    let width: CGFloat
    @State private var available: CGFloat = 0

    func body(content: Content) -> some View {
        if Device.isPad {
            // Margins inside the list, not a narrower list: the empty sides scroll too.
            content
                .contentMargins(.horizontal, max((available - width) / 2, 16), for: .scrollContent)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
                .background(Color.black.ignoresSafeArea())
        } else {
            content
        }
    }
}

extension View {
    func readableWidth(_ width: CGFloat = 660) -> some View { modifier(ReadableWidth(width: width)) }
}
