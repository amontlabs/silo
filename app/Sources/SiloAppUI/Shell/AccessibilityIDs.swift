import SwiftUI

/// The accessibility identifiers of the shell's controls, in one place. Tools that drive the app
/// and tests find a control by its identifier, which stays the same whatever the control shows
/// or wherever it is. VoiceOver does not read them.
enum SiloAccessibilityID {
    // The top bar.
    static let topBar = "silo.topBar"
    static let topBarOverview = "silo.topBar.overview"
    static let topBarNewComputer = "silo.topBar.newComputer"
    static let topBarSecrets = "silo.topBar.secrets"
    static let topBarJumpTo = "silo.topBar.jumpTo"
    static let topBarConnection = "silo.topBar.connection"
    /// The pill that counts the computers without a tab, in the strip's full form.
    static let topBarOthers = "silo.topBar.others"
    /// The pill of the front computer, in the strip's narrow form.
    static let topBarSwitcher = "silo.topBar.switcher"

    /// The tab of the computer `id`.
    static func topBarTab(_ id: UInt64) -> String { "silo.topBar.tab.\(id)" }

    // The floating panels.
    static let panelBackdrop = "silo.panel.backdrop"
    static let panelSecrets = "silo.panel.secrets"
    static let panelSecretsAdd = "silo.panel.secrets.add"
    static let panelSecretsClose = "silo.panel.secrets.close"
    static let panelSecretsNameField = "silo.panel.secrets.nameField"
    static let panelSecretsValueField = "silo.panel.secrets.valueField"
    static let panelSecretsHostsField = "silo.panel.secrets.hostsField"
    static let panelSecretsCancelAdd = "silo.panel.secrets.cancelAdd"
    static let panelSecretsSubmitAdd = "silo.panel.secrets.submitAdd"
    static let panelNewComputer = "silo.panel.newComputer"
    static let panelNewComputerClose = "silo.panel.newComputer.close"
    static let panelNewComputerNameField = "silo.panel.newComputer.nameField"
    static let panelNewComputerCancel = "silo.panel.newComputer.cancel"
    static let panelNewComputerCreate = "silo.panel.newComputer.create"
    static let panelJumpTo = "silo.panel.jumpTo"
    static let panelJumpToField = "silo.panel.jumpTo.field"

    // The layers over the window, and the menu bar panel.
    static let switcherLayer = "silo.switcher.layer"
    static let toastOverlay = "silo.toast.overlay"
    static let menuBarDeck = "silo.menuBar.deck"

    /// Every identifier above but the tabs', which are made per computer.
    static let allStatic: [String] = [
        topBar, topBarOverview, topBarNewComputer, topBarSecrets, topBarJumpTo, topBarConnection,
        topBarOthers, topBarSwitcher,
        panelBackdrop,
        panelSecrets, panelSecretsAdd, panelSecretsClose, panelSecretsNameField, panelSecretsValueField,
        panelSecretsHostsField, panelSecretsCancelAdd, panelSecretsSubmitAdd,
        panelNewComputer, panelNewComputerClose, panelNewComputerNameField, panelNewComputerCancel,
        panelNewComputerCreate,
        panelJumpTo, panelJumpToField,
        switcherLayer, toastOverlay, menuBarDeck,
    ]
}

extension View {
    /// Sets `id` as the accessibility identifier when there is one, and leaves the view as it is
    /// otherwise.
    @ViewBuilder
    func accessibilityIdentifier(ifSet id: String?) -> some View {
        if let id {
            accessibilityIdentifier(id)
        } else {
            self
        }
    }
}
