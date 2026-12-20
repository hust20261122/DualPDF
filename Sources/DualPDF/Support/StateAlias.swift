import SwiftUI

/// In the macOS 27 SDK a bare `@State` resolves to a SwiftUI macro whose
/// compiler plugin ships only with Xcode. This alias picks the classic
/// property wrapper instead, so the app also builds with Command Line Tools.
typealias ViewState<Value> = SwiftUI.State<Value>
