import CoreGraphics
import Testing
@testable import CorvanibCore

@Suite("FloaterDragStateMachine")
struct FloaterDragStateMachineTests {

    @Test("Short click below threshold never enters drag and ends cleanly")
    func shortClickDoesNotDrag() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        #expect(machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 100, y: 100)).isEmpty)
        #expect(machine.isPressedInPanel)
        #expect(!machine.isDragging)

        // Sub-threshold jitter (distance 5 < 6)
        #expect(machine.leftMouseDragged(screenPoint: CGPoint(x: 103, y: 104)).isEmpty)
        #expect(machine.isPressedInPanel)
        #expect(!machine.isDragging)

        #expect(machine.leftMouseUp(screenPoint: CGPoint(x: 103, y: 104)).isEmpty)
        #expect(!machine.isPressedInPanel)
        #expect(!machine.isDragging)
    }

    @Test("Drag past threshold begins, updates continuously across large jumps, and ends on mouseUp")
    func normalDragAndDrop() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)
        let start = CGPoint(x: 200, y: 200)

        machine.leftMouseDown(inHitRect: true, screenPoint: start)

        let firstMove = CGPoint(x: 208, y: 200)
        let beginActions = machine.leftMouseDragged(screenPoint: firstMove)
        #expect(beginActions == [.beginDrag(startPoint: start, currentPoint: firstMove)])
        #expect(machine.isDragging)
        #expect(machine.isPressedInPanel)

        // Large rapid pointer jump (far outside the panel hit rect) must keep dragging without dropping
        let farPoint = CGPoint(x: 1400, y: 900)
        let updateActions = machine.leftMouseDragged(screenPoint: farPoint)
        #expect(updateActions == [.updateDrag(currentPoint: farPoint)])
        #expect(machine.isDragging)

        // Release anywhere ends drag and exits flying state
        let endActions = machine.leftMouseUp(screenPoint: farPoint)
        #expect(endActions == [.endDrag(at: farPoint)])
        #expect(!machine.isDragging)
        #expect(!machine.isPressedInPanel)
    }

    @Test("Lost leftMouseUp is recovered on next mouseMoved with no button held (never stuck flying)")
    func lostMouseUpRecoversOnMouseMoved() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 100, y: 100))
        machine.leftMouseDragged(screenPoint: CGPoint(x: 120, y: 100))
        #expect(machine.isDragging)

        // Suppose leftMouseUp was swallowed by Mission Control / another window;
        // next mouseMoved with leftButtonPressed == false immediately ends the drag.
        let recovery = machine.mouseMoved(leftButtonPressed: false)
        #expect(recovery == [.endDrag(at: nil)])
        #expect(!machine.isDragging)
        #expect(!machine.isPressedInPanel)
    }

    @Test("mouseMoved while left button is still held does not drop the companion mid-drag")
    func mouseMovedWhileButtonStillHeldDoesNotDrop() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 100, y: 100))
        machine.leftMouseDragged(screenPoint: CGPoint(x: 130, y: 100))
        #expect(machine.isDragging)

        let actions = machine.mouseMoved(leftButtonPressed: true)
        #expect(actions.isEmpty)
        #expect(machine.isDragging)
    }

    @Test("Capture remains active during press and drag even if pressedMouseButtons reports 0 (e.g. Three-Finger Drag)")
    func captureRemainsActiveDuringSyntheticDrag() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 100, y: 100))
        // Even if cursor briefly leaves hit rect before threshold and pressedMouseButtons lags at 0
        #expect(machine.shouldCaptureMouse(insideHit: false, isContextMenuOpen: false, pressedMouseButtons: 0))

        machine.leftMouseDragged(screenPoint: CGPoint(x: 140, y: 140))
        #expect(machine.isDragging)
        #expect(machine.shouldCaptureMouse(insideHit: false, isContextMenuOpen: false, pressedMouseButtons: 0))
    }

    @Test("External drag started in another app never hijacks companion or steals mouse capture")
    func externalDragIsIgnored() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        // Another app has mouse down; pointer drags across the companion hit rect
        #expect(machine.leftMouseDragged(screenPoint: CGPoint(x: 100, y: 100)).isEmpty)
        #expect(!machine.isDragging)
        #expect(!machine.isPressedInPanel)
        #expect(!machine.shouldCaptureMouse(insideHit: true, isContextMenuOpen: false, pressedMouseButtons: 1))
        #expect(!machine.shouldShowHover(insideTracking: true, isContextMenuOpen: false, pressedMouseButtons: 1))
    }

    @Test("Cancel and stale leftMouseDown both cleanly exit dragging state")
    func cancelAndStaleReset() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 50, y: 50))
        machine.leftMouseDragged(screenPoint: CGPoint(x: 80, y: 50))
        #expect(machine.isDragging)

        let cancelActions = machine.cancel()
        #expect(cancelActions == [.endDrag(at: nil)])
        #expect(!machine.isDragging)
        #expect(!machine.isPressedInPanel)

        // Stale drag followed by another leftMouseDown
        machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 50, y: 50))
        machine.leftMouseDragged(screenPoint: CGPoint(x: 80, y: 50))
        let staleRecovery = machine.leftMouseDown(inHitRect: false, screenPoint: CGPoint(x: 90, y: 50))
        #expect(staleRecovery == [.endDrag(at: CGPoint(x: 90, y: 50))])
        #expect(!machine.isDragging)
        #expect(!machine.isPressedInPanel)
    }

    @Test("Fixed bottom capsule keeps button click capture active while never starting a drag")
    func dragDisabledTracksPressWithoutDragging() {
        var machine = FloaterDragStateMachine(dragThreshold: 6)

        machine.leftMouseDown(inHitRect: true, screenPoint: CGPoint(x: 500, y: 40))
        #expect(machine.isPressedInPanel)
        #expect(machine.shouldCaptureMouse(insideHit: true, isContextMenuOpen: false, pressedMouseButtons: 1))

        let dragActions = machine.leftMouseDragged(screenPoint: CGPoint(x: 540, y: 90), allowDrag: false)
        #expect(dragActions.isEmpty)
        #expect(!machine.isDragging)
        #expect(machine.isPressedInPanel)

        let upActions = machine.leftMouseUp(screenPoint: CGPoint(x: 540, y: 90))
        #expect(upActions.isEmpty)
        #expect(!machine.isPressedInPanel)
    }
}
