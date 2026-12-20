import CoreGraphics
import Foundation

/// Deterministic pointer state machine for dragging the floating companion panel.
///
/// Driving drag transitions from AppKit local + global pointer events (instead of SwiftUI
/// `DragGesture` on a moving non-activating `NSPanel`) prevents two failure modes:
/// 1. Dropping the companion mid-drag when fast motion, screen-edge clamping, or SwiftUI
///    `Button` / view-hierarchy updates cancel `DragGesture` while the mouse button is still down.
/// 2. Getting stuck in the flying animation when `DragGesture` cancels without invoking `onEnded`
///    or when `leftMouseUp` is delivered outside the panel.
public struct FloaterDragStateMachine: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case pressed(startPoint: CGPoint)
        case dragging
    }

    public enum Action: Equatable, Sendable {
        case beginDrag(startPoint: CGPoint, currentPoint: CGPoint)
        case updateDrag(currentPoint: CGPoint)
        case endDrag(at: CGPoint?)
    }

    public let dragThreshold: CGFloat
    public private(set) var phase: Phase = .idle

    public init(dragThreshold: CGFloat = 6) {
        self.dragThreshold = max(0, dragThreshold)
    }

    /// True while a pointer press that originated inside the companion's hit rect is active
    /// (either before crossing `dragThreshold` or actively dragging).
    public var isPressedInPanel: Bool {
        phase != .idle
    }

    /// True once pointer movement crossed `dragThreshold` and until the drag ends or is cancelled.
    public var isDragging: Bool {
        phase == .dragging
    }

    /// Handles a left mouse-down event.
    ///
    /// - Parameters:
    ///   - inHitRect: Whether the click landed inside the floating companion's interactive hit rect
    ///     (and is not a Control-click context menu gesture).
    ///   - screenPoint: Current global screen coordinates of the pointer.
    /// - Returns: Actions to perform (e.g., `.endDrag` if recovering from a stale drag state).
    @discardableResult
    public mutating func leftMouseDown(inHitRect: Bool, screenPoint: CGPoint) -> [Action] {
        var actions: [Action] = []
        if phase == .dragging {
            phase = .idle
            actions.append(.endDrag(at: screenPoint))
        }
        phase = inHitRect ? .pressed(startPoint: screenPoint) : .idle
        return actions
    }

    /// Handles a left mouse-dragged event from either local or global monitors.
    ///
    /// External drags that started outside the companion (`phase == .idle`) are ignored so the
    /// companion never steals drag gestures from underlying apps. When `allowDrag` is `false`
    /// (e.g., for the fixed bottom-centered capsule style), presses remain tracked for button clicks
    /// without ever entering the dragging state.
    @discardableResult
    public mutating func leftMouseDragged(screenPoint: CGPoint, allowDrag: Bool = true) -> [Action] {
        switch phase {
        case .idle:
            return []
        case .pressed(let startPoint):
            guard allowDrag else { return [] }
            let distance = hypot(screenPoint.x - startPoint.x, screenPoint.y - startPoint.y)
            guard distance >= dragThreshold else { return [] }
            phase = .dragging
            return [.beginDrag(startPoint: startPoint, currentPoint: screenPoint)]
        case .dragging:
            guard allowDrag else {
                phase = .idle
                return [.endDrag(at: screenPoint)]
            }
            return [.updateDrag(currentPoint: screenPoint)]
        }
    }

    /// Handles a left mouse-up event from either local or global monitors.
    @discardableResult
    public mutating func leftMouseUp(screenPoint: CGPoint) -> [Action] {
        switch phase {
        case .idle:
            return []
        case .pressed:
            phase = .idle
            return []
        case .dragging:
            phase = .idle
            return [.endDrag(at: screenPoint)]
        }
    }

    /// Safety net on `mouseMoved` (or space/window transitions): if macOS reports pointer motion
    /// without the primary button held, any missed `leftMouseUp` is recovered immediately so the
    /// companion can never stay stuck in the flying animation.
    @discardableResult
    public mutating func mouseMoved(leftButtonPressed: Bool) -> [Action] {
        guard !leftButtonPressed else { return [] }
        switch phase {
        case .idle:
            return []
        case .pressed:
            phase = .idle
            return []
        case .dragging:
            phase = .idle
            return [.endDrag(at: nil)]
        }
    }

    /// Cancels any active press or drag (e.g., when deactivating the panel or opening a context menu).
    @discardableResult
    public mutating func cancel() -> [Action] {
        switch phase {
        case .idle:
            return []
        case .pressed:
            phase = .idle
            return []
        case .dragging:
            phase = .idle
            return [.endDrag(at: nil)]
        }
    }

    /// Determines whether the floating panel should capture pointer events (`!panel.ignoresMouseEvents`).
    ///
    /// Note that `isPressedInPanel` takes precedence over `pressedMouseButtons` so synthetic
    /// trackpad drags (such as Three-Finger Drag) or event-queue lags never cause the panel to
    /// drop mouse capture mid-drag.
    public func shouldCaptureMouse(
        insideHit: Bool,
        isContextMenuOpen: Bool,
        pressedMouseButtons: Int
    ) -> Bool {
        let externalButtonHeld = pressedMouseButtons != 0 && !isPressedInPanel
        return isPressedInPanel || isContextMenuOpen || (insideHit && !externalButtonHeld)
    }

    /// Determines whether hover state should be updated/active for the current pointer state.
    public func shouldShowHover(
        insideTracking: Bool,
        isContextMenuOpen: Bool,
        pressedMouseButtons: Int
    ) -> Bool {
        guard !isDragging, !isContextMenuOpen else { return false }
        let externalButtonHeld = pressedMouseButtons != 0 && !isPressedInPanel
        return insideTracking && !externalButtonHeld
    }
}
