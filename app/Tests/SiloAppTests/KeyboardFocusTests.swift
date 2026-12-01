import AppKit
import Foundation
import Testing

@testable import SiloAppUI

/// Where keyboard focus is shown: only while the person moves with the keyboard, and a mouse
/// press never reads what only a key event has.
@MainActor
@Suite(.serialized) struct KeyboardFocusTests {
    static func mouse(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    static func key(_ code: UInt16, _ text: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }

    /// `keyCode` raises an exception on a mouse event, which would end the app on a click.
    @Test func aMousePressIsReadWithoutItsKey() {
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            let (read, code) = KeyboardFocusTracker.values(of: Self.mouse(type))
            #expect(read == type)
            #expect(code == nil)
        }
        let (read, code) = KeyboardFocusTracker.values(of: Self.key(48, "\t"))
        #expect(read == .keyDown)
        #expect(code == 48)
    }

    @Test func tabAndArrowsTurnTheRingsOnAndAPressTurnsThemOff() {
        let tracker = KeyboardFocusTracker.shared
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
        tracker.note(type: .keyDown, keyCode: 0)
        #expect(!tracker.isKeyboardNavigating, "a letter is not a move")
        tracker.note(type: .keyDown, keyCode: 48)
        #expect(tracker.isKeyboardNavigating, "Tab")
        tracker.note(type: .rightMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
        for arrow: UInt16 in [123, 124, 125, 126] {
            tracker.note(type: .otherMouseDown, keyCode: nil)
            tracker.note(type: .keyDown, keyCode: arrow)
            #expect(tracker.isKeyboardNavigating, "arrow \(arrow)")
        }
        tracker.note(type: .keyDown, keyCode: nil)
        #expect(tracker.isKeyboardNavigating, "a key without a code changes nothing")
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(!tracker.isKeyboardNavigating)
    }

    @Test func installingTwiceKeepsOneMonitor() {
        KeyboardFocusTracker.shared.install()
        KeyboardFocusTracker.shared.install()
    }

    /// A change is posted for the AppKit views that draw their own ring.
    @Test func aChangeIsPosted() {
        let tracker = KeyboardFocusTracker.shared
        tracker.note(type: .leftMouseDown, keyCode: nil)
        // Posted on this thread, so the observer runs before `note` returns.
        final class Count: @unchecked Sendable { var value = 0 }
        let posted = Count()
        let token = NotificationCenter.default.addObserver(
            forName: KeyboardFocusTracker.didChangeNotification, object: nil, queue: nil) { _ in posted.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        tracker.note(type: .keyDown, keyCode: 48)
        tracker.note(type: .keyDown, keyCode: 48)
        tracker.note(type: .leftMouseDown, keyCode: nil)
        #expect(posted.value == 2)
    }

    /// The record's table rings only with the focus, no line selected, and the keyboard moving.
    @Test func theRecordTableRingsOnlyForTheKeyboardWithNothingSelected() {
        #expect(RecorderTableView.showsFocusRing(isFocused: true, hasSelection: false, isKeyboardNavigating: true))
        #expect(!RecorderTableView.showsFocusRing(isFocused: true, hasSelection: true, isKeyboardNavigating: true))
        #expect(!RecorderTableView.showsFocusRing(isFocused: true, hasSelection: false, isKeyboardNavigating: false))
        #expect(!RecorderTableView.showsFocusRing(isFocused: false, hasSelection: false, isKeyboardNavigating: true))
    }

    /// The timeline rings its selected checkpoint when Tab comes back to it with one picked.
    @Test func theTimelineRingsTheSelectedCheckpointForTheKeyboard() {
        let picked = TimelineSelection.checkpoint(TimelineNodeKey(lane: 1, checkpoint: 4))
        let none = TimelineCanvas.focusCue(focused: true, selection: nil, isKeyboardNavigating: true)
        #expect(none.pane && !none.checkpoint)
        let selected = TimelineCanvas.focusCue(focused: true, selection: picked, isKeyboardNavigating: true)
        #expect(!selected.pane && selected.checkpoint)
        let clicked = TimelineCanvas.focusCue(focused: true, selection: picked, isKeyboardNavigating: false)
        #expect(!clicked.pane && !clicked.checkpoint)
        let away = TimelineCanvas.focusCue(focused: false, selection: picked, isKeyboardNavigating: true)
        #expect(!away.pane && !away.checkpoint)
    }

    /// A checkpoint picked and scrolled out of view leaves the ring round the whole pane, so the
    /// keyboard's focus always shows.
    @Test func theTimelineRingsThePaneWhenThePickedCheckpointIsScrolledAway() {
        let picked = TimelineSelection.checkpoint(TimelineNodeKey(lane: 1, checkpoint: 4))
        let away = TimelineCanvas.focusCue(focused: true, selection: picked, isKeyboardNavigating: true, selectionInView: false)
        #expect(away.pane && !away.checkpoint)
        let clicked = TimelineCanvas.focusCue(focused: true, selection: picked, isKeyboardNavigating: false, selectionInView: false)
        #expect(!clicked.pane && !clicked.checkpoint)

        let visible = CGRect(x: 100, y: 50, width: 400, height: 300)
        #expect(TimelineCanvas.isInView(CGPoint(x: 300, y: 200), visible: visible))
        #expect(TimelineCanvas.isInView(CGPoint(x: 100, y: 350), visible: visible), "on the edge still shows")
        #expect(!TimelineCanvas.isInView(CGPoint(x: 60, y: 200), visible: visible), "scrolled off to the left")
        #expect(!TimelineCanvas.isInView(CGPoint(x: 300, y: 400), visible: visible), "scrolled off below")
        #expect(TimelineCanvas.isInView(CGPoint(x: 900, y: 900), visible: .zero), "nothing measured yet")
    }

    /// Glass only on macOS 26, and never under Reduce Transparency or Increase Contrast.
    @Test func glassGivesWayToTransparencyAndContrastSettings() {
        #expect(!SiloGlass.isEnabled(reduceTransparency: true, highContrast: false))
        #expect(!SiloGlass.isEnabled(reduceTransparency: false, highContrast: true))
        #expect(!SiloGlass.isEnabled(reduceTransparency: true, highContrast: true))
        if #available(macOS 26, *) {
            #expect(SiloGlass.isEnabled(reduceTransparency: false, highContrast: false))
        } else {
            #expect(!SiloGlass.isEnabled(reduceTransparency: false, highContrast: false))
        }
    }
}
