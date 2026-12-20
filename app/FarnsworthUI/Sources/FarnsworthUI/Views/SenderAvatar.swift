import SwiftUI

/// The letter circle beside every message (GRE-447 spec §9.1). Decorative, because the name sits right
/// beside it, so it is hidden from VoiceOver.
struct SenderAvatar: View {
    let name: String
    let address: String
    var size: CGFloat = 36
    @Environment(\.contactPhotos) private var photos

    var body: some View {
        Group {
            if let photo = photos?.images[address.lowercased()] {
                Image(nsImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .accessibilityHidden(true)
            } else {
                letter
            }
        }
        // The avatar asks for its own photo as it appears (GRE-563): nothing is decoded for an
        // address no avatar shows. A no-op without contacts, or when the photo is already decoded.
        .task(id: address.lowercased()) { await photos?.load(address) }
    }

    private var letter: some View {
        Circle()
            .fill(AvatarStyle.color(for: address).color)
            .overlay(
                Text(AvatarStyle.initial(name: name, address: address))
                    .font(DSFont.sans(FontSize.base, weight: .semibold))
                    .foregroundStyle(Color.white)
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
