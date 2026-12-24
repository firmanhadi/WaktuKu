import SwiftUI

/// The macOS 27 SDK makes `@State` a macro whose plugin ships only with Xcode.
/// The alias names the property wrapper itself, so the command line tools are enough.
typealias ViewState = SwiftUI.State
