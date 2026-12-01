import SwiftUI

/// Text you can copy, or dots when personal info is hidden. Not `privacySensitive`, whose bar doesn't
/// line up with the text around it, and shows how long the name is.
struct HideableText: View {
    @Environment(AppModel.self) private var model
    let text: String
    var selectable = true

    init(_ text: String, selectable: Bool = true) {
        self.text = text
        self.selectable = selectable
    }

    var body: some View {
        if model.appearance.hidePersonalInfo {
            Text(verbatim: "••••••••").accessibilityLabel("Hidden")
        } else if selectable {
            Text(text).textSelection(.enabled)
        } else {
            Text(text)
        }
    }
}
