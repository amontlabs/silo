import Foundation
import Testing

@testable import SiloAppUI

// The identifiers tools and tests find the shell's controls by: each names one control, all
// are Silo's, and none uses a word Silo does not write.

@Suite struct AccessibilityIdentifierTests {
    @Test func everyIdentifierIsOneOfAKind() {
        let ids = SiloAccessibilityID.allStatic
        #expect(ids.count == 27)
        #expect(Set(ids).count == ids.count, "an identifier is listed twice")
    }

    @Test func everyIdentifierIsSilos() {
        for id in SiloAccessibilityID.allStatic + [SiloAccessibilityID.topBarTab(7)] {
            #expect(id.hasPrefix("silo."), "\(id)")
            #expect(!id.contains(" "), "\(id)")
        }
    }

    @Test func aTabIsNamedByItsComputer() {
        #expect(SiloAccessibilityID.topBarTab(42) == "silo.topBar.tab.42")
        #expect(SiloAccessibilityID.topBarTab(1) != SiloAccessibilityID.topBarTab(2))
        #expect(!SiloAccessibilityID.allStatic.contains(SiloAccessibilityID.topBarTab(42)))
    }

    @Test func noIdentifierUsesABannedWord() throws {
        let banned = try TerminologyTests.banned()
        for id in SiloAccessibilityID.allStatic + [SiloAccessibilityID.topBarTab(42)] {
            // The parts of "silo.panel.secrets.nameField" read as "silo panel secrets name Field".
            let words = id.replacingOccurrences(of: ".", with: " ")
                .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            let found = TerminologyTests.offending(words, banned)
            #expect(found.isEmpty, "\(id) uses \(found)")
        }
    }

    @Test @MainActor func theShellOpensTogglesAndClosesAPanel() {
        let shell = ShellState()
        #expect(shell.panel == nil)

        shell.showsSwitcher = true
        shell.open(.secrets)
        #expect(shell.panel == .secrets)
        #expect(!shell.showsSwitcher)

        shell.toggle(.jumpTo)
        #expect(shell.panel == .jumpTo)
        shell.toggle(.jumpTo)
        #expect(shell.panel == nil)

        shell.showsSwitcher = true
        shell.toggle(.newComputer)
        #expect(shell.panel == .newComputer)
        #expect(!shell.showsSwitcher)

        shell.close()
        #expect(shell.panel == nil)
    }
}
