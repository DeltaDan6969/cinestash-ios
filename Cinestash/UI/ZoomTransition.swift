import SwiftUI

/// On iOS 18 and later a poster grows into its detail page (and shrinks back when you go back).
/// Earlier versions keep the normal push.
extension View {
    @ViewBuilder
    func zoomSource(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(id: id, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: 10))
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func zoomDestination(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }
}
