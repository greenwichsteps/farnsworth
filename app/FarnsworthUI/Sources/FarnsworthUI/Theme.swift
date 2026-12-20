import SwiftUI

private struct PaletteKey: EnvironmentKey {
    static let defaultValue: Palette = .light
}

public extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}
