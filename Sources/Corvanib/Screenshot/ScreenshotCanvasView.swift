import AppKit
import CorvanibCore
import SwiftUI

struct ScreenshotCanvasView: View {
    @ObservedObject var state: ScreenshotEditorState
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var renderCache = CanvasRenderCache()
    @State private var activeDraft: DraftAnnotation?
    @State private var activeTransform: ActiveTransform?
    @State private var activeCropDrag: CropDragState?
    @State private var pendingTextOrCalloutGesture: PendingTextOrCalloutGesture?
    @State private var dragStartLayout: CanvasLayout?
    @State private var isGestureActive = false
    @State private var lastClickTime: Date?
    @State private var lastClickPoint: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            let baseLayout = CanvasLayout(
                stageSize: proxy.size,
                contentBounds: state.document.contentBounds,
                effectiveRect: state.document.effectiveRect,
                isCropping: state.selectedTool == .crop,
                displayScale: state.screenshot.displayScale,
                zoomMode: state.zoomMode,
                scrollOffset: state.scrollOffset
            )
            let layout = dragStartLayout ?? baseLayout
            let _ = syncScrollMetrics(layout)
            let liveDoc = makeLiveDocument(activeDraft: activeDraft, activeTransform: activeTransform)
            let liveEffectiveRect = (state.selectedTool == .crop) ? liveDoc.contentBounds : liveDoc.effectiveRect
            let liveViewRect = layout.viewRect(for: liveEffectiveRect)
            let baseRect = state.document.baseRect
            let isLiveExpanded =
                liveEffectiveRect.minX < baseRect.minX - 0.5
                || liveEffectiveRect.minY < baseRect.minY - 0.5
                || liveEffectiveRect.maxX > baseRect.maxX + 0.5
                || liveEffectiveRect.maxY > baseRect.maxY + 0.5

            let hiddenID = activeTransform?.itemID ?? state.editingTextItemID
            let cachedRender = renderCache.renderedImage(
                baseImage: state.screenshot.image,
                document: state.document,
                scale: state.screenshot.displayScale,
                isCropping: state.selectedTool == .crop,
                hiddenItemID: hiddenID
            )
            let viewportRect = CGRect(origin: .zero, size: proxy.size).insetBy(dx: -100, dy: -200)

            ZStack {
                // 1a. Live studio canvas backdrop (grows smoothly in real time as annotations cross edges)
                Rectangle()
                    .fill(state.document.expandedBackgroundColor.swiftUIColor)
                    .frame(width: max(1, liveViewRect.width), height: max(1, liveViewRect.height))
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.48 : 0.18),
                        radius: 26,
                        y: 10
                    )
                    .shadow(
                        color: .black.opacity(colorScheme == .dark ? 0.30 : 0.09),
                        radius: 4,
                        y: 1
                    )
                    .position(x: liveViewRect.midX, y: liveViewRect.midY)
                    .allowsHitTesting(false)

                // 1b. Tiled rendered screenshot + committed annotations (keeps every Metal texture <= 4096 px tall)
                if let cachedRender {
                    let imgRect = layout.viewRect(for: cachedRender.docRect)
                    let needsBaseElevation = isLiveExpanded && cachedRender.docRect == baseRect
                    TiledRenderedImageView(
                        render: cachedRender,
                        displayScale: state.screenshot.displayScale,
                        imgRect: imgRect,
                        viewportRect: viewportRect,
                        needsBaseElevation: needsBaseElevation,
                        fitScale: layout.fitScale
                    )
                    .allowsHitTesting(false)
                }

                // 1c. Crisp hairline canvas frame around liveEffectiveRect
                Rectangle()
                    .strokeBorder(
                        isLiveExpanded ? TalonUI.amberStroke.opacity(0.80) : TalonUI.hairlineStrong,
                        lineWidth: 0.95
                    )
                    .frame(width: max(1, liveViewRect.width), height: max(1, liveViewRect.height))
                    .position(x: liveViewRect.midX, y: liveViewRect.midY)
                    .allowsHitTesting(false)

                // 2. Live 60fps vector/transform/selection/crop overlays
                Canvas { ctx, _ in
                    drawLiveOverlays(in: &ctx, layout: layout, liveEffectiveRect: liveEffectiveRect)
                }
                .allowsHitTesting(false)

                // 3. Pulsing halo around the active voice callout anchor while listening
                if state.voicePhase.isRecording,
                   let activeID = state.voicePhase.activeItemID,
                   let item = state.document.items.first(where: { $0.id == activeID }),
                   case .callout(let anchor, _, _, _) = item.kind {
                    let center = layout.viewPoint(for: anchor)
                    VoiceAnchorPulseView(
                        color: item.color.swiftUIColor,
                        levelProvider: { state.currentVoiceAudioLevel }
                    )
                        .position(center)
                        .allowsHitTesting(false)
                }

                // 4. Unified pointer interaction surface (sits BELOW interactive floating overlays)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { value in
                                handleDragChanged(value, layout: layout)
                            }
                            .onEnded { value in
                                handleDragEnded(value, layout: layout)
                            }
                    )
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        handleHover(phase, layout: layout)
                    }

                // 5. Inline text / callout editor overlay
                if let editingID = state.editingTextItemID,
                   let item = state.document.items.first(where: { $0.id == editingID }) {
                    InlineAnnotationTextEditor(
                        state: state,
                        item: item,
                        layout: layout
                    )
                }

                // 6. Floating voice recording / transcribing pill near the active callout
                if state.voicePhase.isActive,
                   let activeID = state.voicePhase.activeItemID,
                   let item = state.document.items.first(where: { $0.id == activeID }) {
                    VoiceAnnotationFloatingPill(
                        state: state,
                        item: item,
                        layout: layout,
                        stageSize: proxy.size
                    )
                }

                // 7. Slim trailing vertical scroll indicator for tall captures
                if layout.maxScrollY > 0.5 {
                    VerticalScrollIndicatorView(
                        stageSize: proxy.size,
                        contentHeight: layout.displayRect.height,
                        visibleHeight: layout.availH,
                        scrollY: layout.clampedScrollY,
                        maxScrollY: layout.maxScrollY
                    )
                    .allowsHitTesting(false)
                }

                // 8. Compact Liquid Glass zoom pill when zoomed or scrolling
                if layout.isScrollable || state.zoomMode != .auto {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            CanvasZoomPill(state: state, currentScale: layout.fitScale)
                                .padding(.trailing, 18)
                                .padding(.bottom, 128)
                        }
                    }
                    .transition(.opacity)
                }

                // 9. Non-intrusive toast banner (Copied / Saved / Errors)
                if let toast = state.toast {
                    VStack {
                        EditorToastPill(toast: toast)
                            .padding(.top, 14)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.16), value: state.toast?.id)
        }
        .clipped()
        .onChange(of: state.selectedTool) { _, _ in
            activeDraft = nil
            activeTransform = nil
            activeCropDrag = nil
            pendingTextOrCalloutGesture = nil
            dragStartLayout = nil
            isGestureActive = false
        }
    }

    private func syncScrollMetrics(_ layout: CanvasLayout) {
        state.lastRenderedScale = layout.fitScale
        state.lastMaxScroll = CGSize(width: layout.maxScrollX, height: layout.maxScrollY)
        state.lastAvailableStageHeight = layout.availH
    }

    private func makeLiveDocument(
        activeDraft: DraftAnnotation?,
        activeTransform: ActiveTransform?
    ) -> AnnotationDocument {
        var doc = state.document
        if let transform = activeTransform {
            if let idx = doc.items.firstIndex(where: { $0.id == transform.itemID }) {
                doc.items[idx] = transform.previewItem
            } else {
                doc.items.append(transform.previewItem)
            }
        } else if let draft = activeDraft,
                  let previewItem = draft.previewItem(
                      color: state.selectedColor,
                      strokeWidth: state.strokeWidth,
                      fontSize: state.selectedFontSize,
                      font: state.selectedFont
                  ) {
            doc.items.append(previewItem)
        }
        return doc
    }

    // MARK: - Gesture Handling

    private func handleDragChanged(_ value: DragGesture.Value, layout: CanvasLayout) {
        let activeLayout = dragStartLayout ?? layout
        let startDoc = activeLayout.docPoint(for: value.startLocation)
        let currentDoc = activeLayout.docPoint(for: value.location)
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)

        if !isGestureActive {
            isGestureActive = true
            dragStartLayout = layout

            // Clicking outside while inline text editing commits and exits cleanly.
            if state.editingTextItemID != nil {
                state.commitEditingText()
                return
            }

            // Clicking anywhere while recording a voice annotation stops & starts transcribing.
            if state.voicePhase.isRecording {
                state.stopVoiceAnnotation()
                return
            }
            if state.voicePhase.isTranscribing {
                return
            }

            let now = Date()
            let isDoubleClick: Bool = {
                guard let prevTime = lastClickTime, let prevPt = lastClickPoint else { return false }
                return now.timeIntervalSince(prevTime) < 0.35
                    && hypot(value.startLocation.x - prevPt.x, value.startLocation.y - prevPt.y) < 6
            }()
            lastClickTime = now
            lastClickPoint = value.startLocation

            switch state.selectedTool {
            case .crop:
                beginCropDrag(at: startDoc, layout: activeLayout)

            case .select:
                beginSelectDrag(at: startDoc, isDoubleClick: isDoubleClick, layout: activeLayout)

            case .arrow:
                activeDraft = .arrow(start: startDoc, end: startDoc)
            case .rectangle:
                activeDraft = .rectangle(start: startDoc, end: startDoc)
            case .ellipse:
                activeDraft = .ellipse(start: startDoc, end: startDoc)
            case .freehand:
                activeDraft = .freehand(points: [startDoc])
            case .highlighter:
                activeDraft = .highlighter(points: [startDoc])
            case .blur:
                activeDraft = .blur(start: startDoc, end: startDoc)
            case .spotlight:
                activeDraft = .spotlight(start: startDoc, end: startDoc)

            case .text, .voiceCallout:
                let tol = max(8, 10 / activeLayout.fitScale)
                if let (hitItem, mode) = hitTestTextOrCallout(at: startDoc, tolerance: tol) {
                    state.selectItem(hitItem.id)
                    pendingTextOrCalloutGesture = PendingTextOrCalloutGesture(
                        action: .existingItem(
                            item: hitItem,
                            mode: mode,
                            startDoc: startDoc,
                            beforeDoc: state.document,
                            isDoubleClick: isDoubleClick
                        )
                    )
                } else {
                    pendingTextOrCalloutGesture = PendingTextOrCalloutGesture(
                        action: .createNew(tool: state.selectedTool, at: startDoc)
                    )
                }
            }
            return
        }

        // Ongoing drag update
        if let cropDrag = activeCropDrag {
            updateCropDrag(cropDrag, currentDoc: currentDoc)
            return
        }

        if var pending = pendingTextOrCalloutGesture,
           case .existingItem(let item, let mode, let startDoc, let beforeDoc, _) = pending.action,
           activeTransform == nil {
            guard hypot(value.translation.width, value.translation.height) >= 3 else {
                return
            }
            pending.didExceedDragThreshold = true
            pendingTextOrCalloutGesture = pending
            var transform = ActiveTransform(
                itemID: item.id,
                mode: mode,
                originalItem: item,
                startDocPoint: startDoc,
                beforeDoc: beforeDoc
            )
            transform.update(currentDoc: currentDoc, shiftHeld: shiftHeld)
            activeTransform = transform
            NSCursor.closedHand.set()
            return
        }

        if var transform = activeTransform {
            if transform.mode == .move || transform.mode == .calloutAnchor || transform.mode == .calloutBubble {
                NSCursor.closedHand.set()
            }
            transform.update(currentDoc: currentDoc, shiftHeld: shiftHeld)
            activeTransform = transform
            return
        }

        if var draft = activeDraft {
            draft.update(currentDoc: currentDoc, minStep: 1.5 / activeLayout.fitScale, shiftHeld: shiftHeld)
            activeDraft = draft
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, layout: CanvasLayout) {
        let activeLayout = dragStartLayout ?? layout
        let pending = pendingTextOrCalloutGesture

        defer {
            isGestureActive = false
            activeCropDrag = nil
            pendingTextOrCalloutGesture = nil
            dragStartLayout = nil
            if CGRect(origin: .zero, size: activeLayout.stageSize).contains(value.location) {
                updateCursor(at: activeLayout.docPoint(for: value.location), layout: activeLayout)
            } else {
                NSCursor.arrow.set()
            }
        }

        if let pending {
            let dragDistance = hypot(value.translation.width, value.translation.height)
            switch pending.action {
            case .existingItem(let item, _, _, _, let isDoubleClick):
                let transform = activeTransform
                activeTransform = nil
                if pending.didExceedDragThreshold || dragDistance >= 3 {
                    if let transform, transform.previewItem != transform.originalItem {
                        var updated = transform.beforeDoc
                        if let idx = updated.items.firstIndex(where: { $0.id == transform.itemID }) {
                            updated.items[idx] = transform.previewItem
                        }
                        state.history.commitDrag(before: transform.beforeDoc, after: updated)
                    }
                } else if isDoubleClick {
                    lastClickTime = nil
                    lastClickPoint = nil
                    state.beginEditingText(itemID: item.id)
                }
                return

            case .createNew(let tool, let startDoc):
                if dragDistance < 6 {
                    switch tool {
                    case .text:
                        state.createTextAnnotation(at: startDoc)
                    case .voiceCallout:
                        state.dropVoiceCallout(at: startDoc)
                    default:
                        break
                    }
                }
                return
            }
        }

        if let transform = activeTransform {
            activeTransform = nil
            if transform.previewItem != transform.originalItem {
                var updated = transform.beforeDoc
                if let idx = updated.items.firstIndex(where: { $0.id == transform.itemID }) {
                    updated.items[idx] = transform.previewItem
                }
                state.history.commitDrag(before: transform.beforeDoc, after: updated)
            }
            return
        }

        if let draft = activeDraft {
            activeDraft = nil
            if let committed = draft.buildItem(
                color: state.selectedColor,
                strokeWidth: state.strokeWidth,
                fontSize: state.selectedFontSize,
                font: state.selectedFont
            ) {
                state.addItem(committed)
            }
        }
    }

    private func beginSelectDrag(at docPoint: CGPoint, isDoubleClick: Bool, layout: CanvasLayout) {
        let handleTol = max(8, 10 / layout.fitScale)

        // Prioritize active selection handles before general hit-testing.
        if let selected = state.selectedItem,
           let handle = hitTestHandle(for: selected, at: docPoint, tolerance: handleTol) {
            if isDoubleClick, selected.isTextEditable, handle == .calloutBubble {
                state.beginEditingText(itemID: selected.id)
                return
            }
            activeTransform = ActiveTransform(
                itemID: selected.id,
                mode: handle,
                originalItem: selected,
                startDocPoint: docPoint,
                beforeDoc: state.document
            )
            return
        }

        let hitTol = max(8, 10 / layout.fitScale)
        if let hitID = state.document.hitTest(point: docPoint, tolerance: hitTol),
           let item = state.document.items.first(where: { $0.id == hitID }) {
            if isDoubleClick && item.isTextEditable {
                state.beginEditingText(itemID: hitID)
                return
            }
            state.selectItem(hitID)
            let mode: TransformMode
            if case .callout = item.kind {
                if let anchorRect = state.document.calloutAnchorRect(for: item),
                   anchorRect.insetBy(dx: -handleTol, dy: -handleTol).contains(docPoint) {
                    mode = .calloutAnchor
                } else if let bubbleRect = state.document.calloutBubbleRect(for: item),
                          bubbleRect.insetBy(dx: -handleTol, dy: -handleTol).contains(docPoint) {
                    mode = .calloutBubble
                } else {
                    mode = .move
                }
            } else {
                mode = .move
            }
            activeTransform = ActiveTransform(
                itemID: hitID,
                mode: mode,
                originalItem: item,
                startDocPoint: docPoint,
                beforeDoc: state.document
            )
        } else {
            state.selectItem(nil)
        }
    }

    private func beginCropDrag(at docPoint: CGPoint, layout: CanvasLayout) {
        let bounds = state.document.contentBounds
        let current = state.draftCropRect ?? bounds
        let tol = max(10, 12 / layout.fitScale)

        if let handle = hitTestRectHandle(rect: current, point: docPoint, tolerance: tol) {
            activeCropDrag = CropDragState(mode: .handle(handle), initialRect: current, startPoint: docPoint)
        } else if current.contains(docPoint) {
            activeCropDrag = CropDragState(mode: .move, initialRect: current, startPoint: docPoint)
        } else {
            let clamped = clamp(docPoint, to: bounds)
            activeCropDrag = CropDragState(mode: .newSelection, initialRect: CGRect(origin: clamped, size: .zero), startPoint: clamped)
            state.draftCropRect = CGRect(origin: clamped, size: CGSize(width: 24, height: 24)).intersection(bounds)
        }
    }

    private func updateCropDrag(_ drag: CropDragState, currentDoc: CGPoint) {
        let bounds = state.document.contentBounds
        let clamped = clamp(currentDoc, to: bounds)
        let minDim: CGFloat = 24

        switch drag.mode {
        case .move:
            let dx = currentDoc.x - drag.startPoint.x
            let dy = currentDoc.y - drag.startPoint.y
            var rect = drag.initialRect.offsetBy(dx: dx, dy: dy)
            rect.origin.x = min(max(bounds.minX, rect.origin.x), max(bounds.minX, bounds.maxX - rect.width))
            rect.origin.y = min(max(bounds.minY, rect.origin.y), max(bounds.minY, bounds.maxY - rect.height))
            state.draftCropRect = rect

        case .handle(let handle):
            var rect = resizedRect(from: drag.initialRect, handle: handle, to: clamped, minSize: minDim)
            rect = rect.intersection(bounds)
            if rect.width >= minDim && rect.height >= minDim {
                state.draftCropRect = rect
            }

        case .newSelection:
            let rect = CGRect(
                x: min(drag.startPoint.x, clamped.x),
                y: min(drag.startPoint.y, clamped.y),
                width: max(minDim, abs(clamped.x - drag.startPoint.x)),
                height: max(minDim, abs(clamped.y - drag.startPoint.y))
            ).intersection(bounds)
            if rect.width >= minDim && rect.height >= minDim {
                state.draftCropRect = rect
            }
        }
    }

    // MARK: - Hover & Cursor

    private func handleHover(_ phase: HoverPhase, layout: CanvasLayout) {
        switch phase {
        case .active(let location):
            let docPt = layout.docPoint(for: location)
            state.lastHoverDocumentPoint = docPt
            updateCursor(at: docPt, layout: layout)
        case .ended:
            state.lastHoverDocumentPoint = nil
            NSCursor.arrow.set()
        }
    }

    private func updateCursor(at docPoint: CGPoint, layout: CanvasLayout) {
        if state.editingTextItemID != nil {
            NSCursor.arrow.set()
            return
        }
        if let transform = activeTransform,
           transform.mode == .move || transform.mode == .calloutAnchor || transform.mode == .calloutBubble {
            NSCursor.closedHand.set()
            return
        }
        if state.voicePhase.isRecording {
            NSCursor.pointingHand.set()
            return
        }
        let tol = max(8, 10 / layout.fitScale)
        switch state.selectedTool {
        case .arrow, .rectangle, .ellipse, .freehand, .highlighter, .blur, .spotlight, .crop:
            NSCursor.crosshair.set()
        case .text:
            if hitTestTextOrCallout(at: docPoint, tolerance: tol) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.iBeam.set()
            }
        case .voiceCallout:
            if hitTestTextOrCallout(at: docPoint, tolerance: tol) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        case .select:
            if let selected = state.selectedItem,
               hitTestHandle(for: selected, at: docPoint, tolerance: tol) != nil {
                NSCursor.crosshair.set()
            } else if state.document.hitTest(point: docPoint, tolerance: tol) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    // MARK: - Live Canvas Overlays

    private func drawLiveOverlays(in ctx: inout GraphicsContext, layout: CanvasLayout, liveEffectiveRect: CGRect) {
        ctx.drawLayer { layer in
            if let draft = activeDraft {
                drawDraft(draft, in: &layer, layout: layout, liveEffectiveRect: liveEffectiveRect)
            }

            if let transform = activeTransform {
                drawItemPreview(transform.previewItem, in: &layer, layout: layout, liveEffectiveRect: liveEffectiveRect)
            }

            // While inline editing a callout, keep its anchor pin and connector stem visible on canvas.
            if let editingID = state.editingTextItemID,
               let item = state.document.items.first(where: { $0.id == editingID }),
               case .callout(let anchor, let labelOrigin, let text, let number) = item.kind {
                let bubble = state.document.calloutBubbleRect(for: item)
                    ?? CGRect(origin: labelOrigin, size: CGSize(width: 180, height: 36))
                drawCalloutStemAndPin(
                    anchor: anchor,
                    bubbleDocRect: bubble,
                    number: number,
                    color: item.color,
                    strokeWidth: item.strokeWidth,
                    in: &layer,
                    layout: layout
                )
                _ = text
            }

            // Selection outlines & handles
            if state.editingTextItemID == nil,
               !state.voicePhase.isActive,
               let item = activeTransform?.previewItem ?? state.selectedItem,
               state.selectedTool == .select
                || ((state.selectedTool == .text || state.selectedTool == .voiceCallout) && item.isTextEditable) {
                drawSelectionChrome(for: item, in: &layer, layout: layout)
            }

            // Interactive crop overlay
            if state.selectedTool == .crop, let cropRect = state.draftCropRect {
                drawCropOverlay(cropRect: cropRect, in: &layer, layout: layout)
            }
        }
    }

    private func drawDraft(
        _ draft: DraftAnnotation,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout,
        liveEffectiveRect: CGRect
    ) {
        let color = state.selectedColor
        let stroke = state.strokeWidth
        switch draft {
        case .arrow(let start, let end):
            drawArrowPreview(start: start, end: end, color: color, strokeWidth: stroke, in: &ctx, layout: layout)
        case .rectangle(let start, let end):
            let rect = CGRect.spanning(start, end)
            drawRectPreview(rect: rect, cornerRadius: 4, color: color, strokeWidth: stroke, in: &ctx, layout: layout)
        case .ellipse(let start, let end):
            let rect = CGRect.spanning(start, end)
            let vRect = layout.viewRect(for: rect)
            ctx.stroke(
                Path(ellipseIn: vRect),
                with: .color(color.swiftUIColor),
                lineWidth: max(1, stroke * layout.fitScale)
            )
        case .freehand(let points):
            drawPolylinePreview(points: points, color: color.swiftUIColor, lineWidth: max(1, stroke), in: &ctx, layout: layout)
        case .highlighter(let points):
            let width = AnnotationDocument.highlighterStrokeWidth(for: stroke)
            let alpha = AnnotationDocument.highlighterAlpha(for: color.alpha)
            ctx.blendMode = .normal
            drawPolylinePreview(
                points: points,
                color: color.withAlpha(alpha).swiftUIColor,
                lineWidth: width,
                in: &ctx,
                layout: layout
            )
        case .blur(let start, let end):
            let rect = CGRect.spanning(start, end)
            drawBlurPreview(rect: rect, in: &ctx, layout: layout)
        case .spotlight(let start, let end):
            let rect = CGRect.spanning(start, end)
            drawSpotlightPreview(
                rect: rect,
                cornerRadius: 8,
                color: color,
                strokeWidth: stroke,
                in: &ctx,
                layout: layout,
                liveEffectiveRect: liveEffectiveRect
            )
        }
    }

    private func drawItemPreview(
        _ item: AnnotationItem,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout,
        liveEffectiveRect: CGRect
    ) {
        switch item.kind {
        case .arrow(let start, let end):
            drawArrowPreview(start: start, end: end, color: item.color, strokeWidth: item.strokeWidth, in: &ctx, layout: layout)
        case .rectangle(let rect, let cornerRadius):
            drawRectPreview(rect: rect, cornerRadius: cornerRadius, color: item.color, strokeWidth: item.strokeWidth, in: &ctx, layout: layout)
        case .ellipse(let rect):
            ctx.stroke(
                Path(ellipseIn: layout.viewRect(for: rect.standardized)),
                with: .color(item.color.swiftUIColor),
                lineWidth: max(1, item.strokeWidth * layout.fitScale)
            )
        case .freehand(let points):
            drawPolylinePreview(points: points, color: item.color.swiftUIColor, lineWidth: max(1, item.strokeWidth), in: &ctx, layout: layout)
        case .highlighter(let points):
            let width = AnnotationDocument.highlighterStrokeWidth(for: item.strokeWidth)
            let alpha = AnnotationDocument.highlighterAlpha(for: item.color.alpha)
            ctx.blendMode = .normal
            drawPolylinePreview(
                points: points,
                color: item.color.withAlpha(alpha).swiftUIColor,
                lineWidth: width,
                in: &ctx,
                layout: layout
            )
        case .blur(let rect, _):
            drawBlurPreview(rect: rect.standardized, in: &ctx, layout: layout)
        case .spotlight(let rect, let cornerRadius):
            drawSpotlightPreview(
                rect: rect.standardized,
                cornerRadius: cornerRadius,
                color: item.color,
                strokeWidth: item.strokeWidth,
                in: &ctx,
                layout: layout,
                liveEffectiveRect: liveEffectiveRect
            )
        case .text(let origin, let text, let maxWidth):
            let tempDoc = AnnotationDocument(canvasSize: state.document.canvasSize, items: [item])
            let cardDocRect = tempDoc.boundingBox(of: item)
            let vRect = layout.viewRect(for: cardDocRect)
            let radius = min(max(6, item.fontSize * 0.4) * layout.fitScale, min(vRect.width, vRect.height) * 0.5)
            let path = Path(roundedRect: vRect, cornerRadius: radius)
            ctx.fill(path, with: .color(item.color.withAlpha(max(item.color.alpha, 0.94)).swiftUIColor))
            let padX = max(8, (item.fontSize * 0.55).rounded()) * layout.fitScale
            let padY = max(5, (item.fontSize * 0.35).rounded()) * layout.fitScale
            let textRect = vRect.insetBy(dx: padX, dy: padY)
            let previewFont = Font(item.font.makeCTFont(size: max(8, item.fontSize * layout.fitScale)))
            ctx.draw(
                Text(text)
                    .font(previewFont)
                    .foregroundColor(item.color.contrastingForeground.swiftUIColor),
                in: textRect
            )
            _ = (origin, maxWidth)
        case .callout(let anchor, _, let text, let number):
            let tempDoc = AnnotationDocument(canvasSize: state.document.canvasSize, items: [item])
            let bubbleDocRect = tempDoc.calloutBubbleRect(for: item) ?? CGRect(origin: anchor, size: CGSize(width: 120, height: 36))
            drawCalloutStemAndPin(
                anchor: anchor,
                bubbleDocRect: bubbleDocRect,
                number: number,
                color: item.color,
                strokeWidth: item.strokeWidth,
                in: &ctx,
                layout: layout
            )
            let vBubble = layout.viewRect(for: bubbleDocRect)
            let radius = min(10 * layout.fitScale, min(vBubble.width, vBubble.height) * 0.5)
            let path = Path(roundedRect: vBubble, cornerRadius: radius)
            ctx.fill(path, with: .color(Color(red: 0.09, green: 0.10, blue: 0.13, opacity: 0.92)))
            let borderColor = item.color.luminance < 0.2 ? Color.white.opacity(0.45) : item.color.withAlpha(0.95).swiftUIColor
            ctx.stroke(path, with: .color(borderColor), lineWidth: 1.5 * layout.fitScale)
            if !text.isEmpty {
                let padX = max(11, (item.fontSize * 0.72).rounded()) * layout.fitScale
                let padY = max(7, (item.fontSize * 0.48).rounded()) * layout.fitScale
                let previewFont = Font(item.font.makeCTFont(size: max(8, item.fontSize * layout.fitScale)))
                ctx.draw(
                    Text(text)
                        .font(previewFont)
                        .foregroundColor(.white),
                    in: vBubble.insetBy(dx: padX, dy: padY)
                )
            }
        }
    }

    private func drawArrowPreview(
        start: CGPoint,
        end: CGPoint,
        color: AnnotationColor,
        strokeWidth: CGFloat,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout
    ) {
        let s = layout.viewPoint(for: start)
        let e = layout.viewPoint(for: end)
        let dx = e.x - s.x
        let dy = e.y - s.y
        let length = hypot(dx, dy)
        let width = max(1, strokeWidth * layout.fitScale)
        guard length >= 0.5 else { return }

        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let headLength = min(length * 0.65, max(12 * layout.fitScale, width * 4.2))
        let headHalfWidth = headLength * 0.52
        let notchDepth = headLength * 0.72

        let notch = CGPoint(x: e.x - ux * notchDepth, y: e.y - uy * notchDepth)
        let leftWing = CGPoint(x: e.x - ux * headLength + px * headHalfWidth, y: e.y - uy * headLength + py * headHalfWidth)
        let rightWing = CGPoint(x: e.x - ux * headLength - px * headHalfWidth, y: e.y - uy * headLength - py * headHalfWidth)

        var shaft = Path()
        shaft.move(to: s)
        shaft.addLine(to: notch)
        ctx.stroke(shaft, with: .color(color.swiftUIColor), style: StrokeStyle(lineWidth: width, lineCap: .round))

        var head = Path()
        head.move(to: e)
        head.addLine(to: leftWing)
        head.addLine(to: notch)
        head.addLine(to: rightWing)
        head.closeSubpath()
        ctx.fill(head, with: .color(color.swiftUIColor))
    }

    private func drawRectPreview(
        rect: CGRect,
        cornerRadius: CGFloat,
        color: AnnotationColor,
        strokeWidth: CGFloat,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout
    ) {
        let vRect = layout.viewRect(for: rect.standardized)
        let radius = min(max(0, cornerRadius * layout.fitScale), min(vRect.width, vRect.height) * 0.5)
        ctx.stroke(
            Path(roundedRect: vRect, cornerRadius: radius),
            with: .color(color.swiftUIColor),
            style: StrokeStyle(lineWidth: max(1, strokeWidth * layout.fitScale), lineJoin: .round)
        )
    }

    private func drawPolylinePreview(
        points: [CGPoint],
        color: Color,
        lineWidth: CGFloat,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout
    ) {
        guard let first = points.first else { return }
        let scaledWidth = max(1, lineWidth * layout.fitScale)
        if points.count == 1 {
            let p = layout.viewPoint(for: first)
            ctx.fill(
                Path(ellipseIn: CGRect(x: p.x - scaledWidth * 0.5, y: p.y - scaledWidth * 0.5, width: scaledWidth, height: scaledWidth)),
                with: .color(color)
            )
            return
        }
        var path = Path()
        let vPoints = points.map { layout.viewPoint(for: $0) }
        path.move(to: vPoints[0])
        if vPoints.count == 2 {
            path.addLine(to: vPoints[1])
        } else {
            for i in 1..<(vPoints.count - 1) {
                let mid = CGPoint(x: (vPoints[i].x + vPoints[i + 1].x) * 0.5, y: (vPoints[i].y + vPoints[i + 1].y) * 0.5)
                path.addQuadCurve(to: mid, control: vPoints[i])
            }
            if let last = vPoints.last {
                path.addLine(to: last)
            }
        }
        ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: scaledWidth, lineCap: .round, lineJoin: .round))
    }

    private func drawBlurPreview(rect: CGRect, in ctx: inout GraphicsContext, layout: CanvasLayout) {
        let vRect = layout.viewRect(for: rect.standardized)
        guard vRect.width > 1, vRect.height > 1 else { return }
        // Checkerboard mosaic preview while dragging; commits to real CoreImage CIPixellate on mouse-up.
        ctx.fill(Path(vRect), with: .color(.black.opacity(0.28)))
        let cell: CGFloat = max(6, 10 * layout.fitScale)
        var lightSquares = Path()
        var row = 0
        var y = vRect.minY
        while y < vRect.maxY {
            var col = 0
            var x = vRect.minX
            while x < vRect.maxX {
                if (row + col).isMultiple(of: 2) {
                    let w = min(cell, vRect.maxX - x)
                    let h = min(cell, vRect.maxY - y)
                    lightSquares.addRect(CGRect(x: x, y: y, width: w, height: h))
                }
                x += cell
                col += 1
            }
            y += cell
            row += 1
        }
        ctx.fill(lightSquares, with: .color(.white.opacity(0.22)))
        ctx.stroke(Path(vRect), with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
    }

    private func drawSpotlightPreview(
        rect: CGRect,
        cornerRadius: CGFloat,
        color: AnnotationColor,
        strokeWidth: CGFloat,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout,
        liveEffectiveRect: CGRect
    ) {
        let vRect = layout.viewRect(for: rect.standardized)
        guard vRect.width > 1, vRect.height > 1 else { return }
        let radius = min(cornerRadius * layout.fitScale, min(vRect.width, vRect.height) * 0.5)
        var mask = Path()
        mask.addRect(layout.viewRect(for: liveEffectiveRect))
        mask.addRoundedRect(in: vRect, cornerSize: CGSize(width: radius, height: radius))
        ctx.fill(mask, with: .color(.black.opacity(state.document.spotlightDimOpacity)), style: FillStyle(eoFill: true))

        let ringWidth = max(1.5, min(strokeWidth, 3)) * layout.fitScale
        let ringRect = vRect.insetBy(dx: -ringWidth * 0.5, dy: -ringWidth * 0.5)
        ctx.stroke(
            Path(roundedRect: ringRect, cornerRadius: radius + ringWidth * 0.5),
            with: .color(color.withAlpha(0.85).swiftUIColor),
            lineWidth: ringWidth
        )
    }

    private func drawCalloutStemAndPin(
        anchor: CGPoint,
        bubbleDocRect: CGRect,
        number: Int?,
        color: AnnotationColor,
        strokeWidth: CGFloat,
        in ctx: inout GraphicsContext,
        layout: CanvasLayout
    ) {
        let vAnchor = layout.viewPoint(for: anchor)
        let vBubble = layout.viewRect(for: bubbleDocRect)
        let target = CGPoint(
            x: min(max(vAnchor.x, vBubble.minX), vBubble.maxX),
            y: min(max(vAnchor.y, vBubble.minY), vBubble.maxY)
        )
        let pinRadius = (number == nil ? 7.0 : 12.0) * layout.fitScale

        if hypot(target.x - vAnchor.x, target.y - vAnchor.y) > pinRadius * 0.5 {
            var stem = Path()
            stem.move(to: vAnchor)
            stem.addLine(to: target)
            let stemW = max(2, strokeWidth * 0.75) * layout.fitScale
            ctx.stroke(stem, with: .color(.white.opacity(0.72)), style: StrokeStyle(lineWidth: stemW + 2 * layout.fitScale, lineCap: .round))
            ctx.stroke(stem, with: .color(color.swiftUIColor), style: StrokeStyle(lineWidth: stemW, lineCap: .round))
        }

        let pinRect = CGRect(x: vAnchor.x - pinRadius, y: vAnchor.y - pinRadius, width: pinRadius * 2, height: pinRadius * 2)
        ctx.fill(Path(ellipseIn: pinRect), with: .color(color.swiftUIColor))
        ctx.stroke(Path(ellipseIn: pinRect), with: .color(.white), lineWidth: 2 * layout.fitScale)
        if let number {
            ctx.draw(
                Text("\(number)")
                    .font(.system(size: max(9, pinRadius * 1.05), weight: .bold))
                    .foregroundColor(color.contrastingForeground.swiftUIColor),
                at: vAnchor,
                anchor: .center
            )
        }
    }

    private func drawSelectionChrome(for item: AnnotationItem, in ctx: inout GraphicsContext, layout: CanvasLayout) {
        let accent = TalonUI.selectionAccent
        switch item.kind {
        case .arrow(let start, let end):
            let s = layout.viewPoint(for: start)
            let e = layout.viewPoint(for: end)
            var guide = Path()
            guide.move(to: s)
            guide.addLine(to: e)
            ctx.stroke(guide, with: .color(accent.opacity(0.75)), style: StrokeStyle(lineWidth: 1.25, dash: [4, 3]))
            drawHandleDot(at: s, in: &ctx)
            drawHandleDot(at: e, in: &ctx)

        case .rectangle(let rect, _), .ellipse(let rect), .blur(let rect, _), .spotlight(let rect, _):
            let vRect = layout.viewRect(for: rect.standardized)
            ctx.stroke(Path(vRect), with: .color(.black.opacity(0.45)), style: StrokeStyle(lineWidth: 2.5, dash: [5, 3]))
            ctx.stroke(Path(vRect), with: .color(accent), style: StrokeStyle(lineWidth: 1.25, dash: [5, 3]))
            for handle in RectHandle.allCases {
                drawHandleDot(at: handle.point(in: vRect), in: &ctx)
            }

        case .callout(let anchor, _, _, let number):
            let vAnchor = layout.viewPoint(for: anchor)
            let pinR = (number == nil ? 7.0 : 12.0) * layout.fitScale + 4
            let anchorPath = Path(ellipseIn: CGRect(x: vAnchor.x - pinR, y: vAnchor.y - pinR, width: pinR * 2, height: pinR * 2))
            ctx.stroke(anchorPath, with: .color(.black.opacity(0.45)), style: StrokeStyle(lineWidth: 2.75, dash: [4, 3]))
            ctx.stroke(anchorPath, with: .color(accent), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            let tempDoc = AnnotationDocument(canvasSize: state.document.canvasSize, items: [item])
            if let bubble = tempDoc.calloutBubbleRect(for: item) {
                let vBubble = layout.viewRect(for: bubble).insetBy(dx: -3, dy: -3)
                let bubblePath = Path(roundedRect: vBubble, cornerRadius: 12)
                ctx.stroke(bubblePath, with: .color(.black.opacity(0.45)), style: StrokeStyle(lineWidth: 2.5, dash: [5, 3]))
                ctx.stroke(bubblePath, with: .color(accent), style: StrokeStyle(lineWidth: 1.25, dash: [5, 3]))
            }

        case .text, .freehand, .highlighter:
            let tempDoc = AnnotationDocument(canvasSize: state.document.canvasSize, items: [item])
            let box = tempDoc.boundingBox(of: item)
            let vBox = layout.viewRect(for: box).insetBy(dx: -4, dy: -4)
            let boxPath = Path(roundedRect: vBox, cornerRadius: 5)
            ctx.stroke(boxPath, with: .color(.black.opacity(0.45)), style: StrokeStyle(lineWidth: 2.5, dash: [5, 3]))
            ctx.stroke(boxPath, with: .color(accent), style: StrokeStyle(lineWidth: 1.25, dash: [5, 3]))
        }
    }

    private func drawHandleDot(at point: CGPoint, in ctx: inout GraphicsContext) {
        let r: CGFloat = 5
        let rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
        ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -1, dy: -1)), with: .color(.black.opacity(0.45)), lineWidth: 1.5)
        ctx.fill(Path(ellipseIn: rect), with: .color(Color.corvanibBone))
        ctx.stroke(Path(ellipseIn: rect), with: .color(TalonUI.selectionAccent), lineWidth: 1.85)
    }

    private func drawCropOverlay(cropRect: CGRect, in ctx: inout GraphicsContext, layout: CanvasLayout) {
        let vCrop = layout.viewRect(for: cropRect.standardized)

        // Dim outside the crop region using even-odd cutout.
        var veil = Path()
        veil.addRect(layout.displayRect)
        veil.addRect(vCrop)
        ctx.fill(veil, with: .color(.black.opacity(0.56)), style: FillStyle(eoFill: true))

        // Rule-of-thirds grid lines
        var grid = Path()
        for fraction in [1.0 / 3.0, 2.0 / 3.0] {
            let x = vCrop.minX + vCrop.width * fraction
            grid.move(to: CGPoint(x: x, y: vCrop.minY))
            grid.addLine(to: CGPoint(x: x, y: vCrop.maxY))
            let y = vCrop.minY + vCrop.height * fraction
            grid.move(to: CGPoint(x: vCrop.minX, y: y))
            grid.addLine(to: CGPoint(x: vCrop.maxX, y: y))
        }
        ctx.stroke(grid, with: .color(.white.opacity(0.28)), lineWidth: 0.75)

        // Crisp border
        ctx.stroke(Path(vCrop), with: .color(.white.opacity(0.95)), lineWidth: 1.5)

        // Bold corner L-brackets & edge midpoints
        let arm: CGFloat = min(18, min(vCrop.width, vCrop.height) * 0.35)
        var corners = Path()
        // Top-left
        corners.move(to: CGPoint(x: vCrop.minX, y: vCrop.minY + arm))
        corners.addLine(to: CGPoint(x: vCrop.minX, y: vCrop.minY))
        corners.addLine(to: CGPoint(x: vCrop.minX + arm, y: vCrop.minY))
        // Top-right
        corners.move(to: CGPoint(x: vCrop.maxX - arm, y: vCrop.minY))
        corners.addLine(to: CGPoint(x: vCrop.maxX, y: vCrop.minY))
        corners.addLine(to: CGPoint(x: vCrop.maxX, y: vCrop.minY + arm))
        // Bottom-right
        corners.move(to: CGPoint(x: vCrop.maxX, y: vCrop.maxY - arm))
        corners.addLine(to: CGPoint(x: vCrop.maxX, y: vCrop.maxY))
        corners.addLine(to: CGPoint(x: vCrop.maxX - arm, y: vCrop.maxY))
        // Bottom-left
        corners.move(to: CGPoint(x: vCrop.minX + arm, y: vCrop.maxY))
        corners.addLine(to: CGPoint(x: vCrop.minX, y: vCrop.maxY))
        corners.addLine(to: CGPoint(x: vCrop.minX, y: vCrop.maxY - arm))
        ctx.stroke(corners, with: .color(.white), style: StrokeStyle(lineWidth: 3.5, lineCap: .square))

        for edgeHandle in [RectHandle.top, .bottom, .left, .right] {
            let p = edgeHandle.point(in: vCrop)
            let bar: CGRect = (edgeHandle == .top || edgeHandle == .bottom)
                ? CGRect(x: p.x - 10, y: p.y - 2, width: 20, height: 4)
                : CGRect(x: p.x - 2, y: p.y - 10, width: 4, height: 20)
            ctx.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(.white))
        }
    }

    // MARK: - Handle Hit Testing

    /// Hit-tests existing `.text` and `.callout` annotations (anchor pin, text bubble, stem, or text card)
    /// so grabbing/moving an existing note in `.text` or `.voiceCallout` mode reuses move transforms
    /// instead of spawning a duplicate annotation on top.
    private func hitTestTextOrCallout(at point: CGPoint, tolerance: CGFloat) -> (AnnotationItem, TransformMode)? {
        func match(_ item: AnnotationItem) -> TransformMode? {
            switch item.kind {
            case .callout(let anchor, _, _, _):
                if let anchorRect = state.document.calloutAnchorRect(for: item),
                   anchorRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                    return .calloutAnchor
                }
                if let bubbleRect = state.document.calloutBubbleRect(for: item) {
                    if bubbleRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                        return .calloutBubble
                    }
                    let target = CGPoint(
                        x: min(max(anchor.x, bubbleRect.minX), bubbleRect.maxX),
                        y: min(max(anchor.y, bubbleRect.minY), bubbleRect.maxY)
                    )
                    if distanceToSegment(point: point, a: anchor, b: target) <= tolerance {
                        return .move
                    }
                }
                return nil
            case .text:
                let box = state.document.boundingBox(of: item)
                if box.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                    return .move
                }
                return nil
            default:
                return nil
            }
        }

        if let selected = state.selectedItem,
           selected.isTextEditable,
           let mode = match(selected) {
            return (selected, mode)
        }

        for item in state.document.items.reversed() where item.isTextEditable {
            if let mode = match(item) {
                return (item, mode)
            }
        }
        return nil
    }

    private func hitTestHandle(for item: AnnotationItem, at point: CGPoint, tolerance: CGFloat) -> TransformMode? {
        switch item.kind {
        case .arrow(let start, let end):
            if hypot(point.x - start.x, point.y - start.y) <= tolerance { return .arrowStart }
            if hypot(point.x - end.x, point.y - end.y) <= tolerance { return .arrowEnd }
            return nil
        case .rectangle(let rect, _), .ellipse(let rect), .blur(let rect, _), .spotlight(let rect, _):
            if let handle = hitTestRectHandle(rect: rect.standardized, point: point, tolerance: tolerance) {
                return .rectHandle(handle)
            }
            return nil
        case .callout:
            if let anchorRect = state.document.calloutAnchorRect(for: item),
               anchorRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                return .calloutAnchor
            }
            if let bubbleRect = state.document.calloutBubbleRect(for: item),
               bubbleRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                return .calloutBubble
            }
            return nil
        default:
            return nil
        }
    }

    private func hitTestRectHandle(rect: CGRect, point: CGPoint, tolerance: CGFloat) -> RectHandle? {
        for handle in RectHandle.allCases {
            let hp = handle.point(in: rect)
            if hypot(point.x - hp.x, point.y - hp.y) <= tolerance {
                return handle
            }
        }
        return nil
    }

    private func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }
}

// MARK: - Inline Text / Callout Editor Overlay

private struct InlineAnnotationTextEditor: View {
    @ObservedObject var state: ScreenshotEditorState
    let item: AnnotationItem
    let layout: CanvasLayout

    var body: some View {
        let anchorViewPoint = editorOriginInView()
        let isCallout = item.isCallout
        let scaledFontSize = max(8, item.fontSize * layout.fitScale)
        let docPadX: CGFloat = isCallout
            ? max(11, (item.fontSize * 0.72).rounded())
            : max(8, (item.fontSize * 0.55).rounded())
        let docPadY: CGFloat = isCallout
            ? max(7, (item.fontSize * 0.48).rounded())
            : max(5, (item.fontSize * 0.35).rounded())
        let padX = docPadX * layout.fitScale
        let padY = docPadY * layout.fitScale
        let docInnerMax = max(24, maxEditorWidth() - docPadX * 2)
        let availableStageWidth = max(120, layout.stageSize.width - 120)
        let innerBoxWidth = max(110, min(availableStageWidth, docInnerMax * layout.fitScale))
        let totalCardWidth = innerBoxWidth + padX * 2
        let maxEditorHeight = max(100, layout.stageSize.height - 170)
        let cornerRadius = isCallout
            ? max(6, 10 * layout.fitScale)
            : max(6, item.fontSize * 0.4) * layout.fitScale
        let textForegroundColor: NSColor = {
            if isCallout {
                return NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            }
            let fg = item.color.contrastingForeground
            return NSColor(srgbRed: fg.red, green: fg.green, blue: fg.blue, alpha: fg.alpha)
        }()
        let isRecordingThis = state.voicePhase.activeItemID == item.id && state.voicePhase.isRecording
        let isTranscribingThis = state.voicePhase.activeItemID == item.id && state.voicePhase.isTranscribing

        let cardDocRect = isCallout
            ? (state.document.calloutBubbleRect(for: item) ?? state.document.boundingBox(of: item))
            : state.document.boundingBox(of: item)
        let cardViewHeight = layout.viewRect(for: cardDocRect).height
        let maxLeading = max(12, layout.stageSize.width - totalCardWidth - 76)
        let maxTop = max(12, layout.stageSize.height - max(136, cardViewHeight + 120))

        HStack(alignment: .top, spacing: 6) {
            MultilineAnnotationTextView(
                itemID: item.id,
                text: Binding(
                    get: { state.editingTextDraft },
                    set: { state.updateEditingText($0) }
                ),
                placeholder: isCallout
                    ? String(localized: "Add callout note…", comment: "Placeholder text inside an inline callout annotation editor.")
                    : String(localized: "Type note…", comment: "Placeholder text inside an inline text annotation editor."),
                font: item.font,
                fontSize: scaledFontSize,
                textColor: textForegroundColor,
                maxTextWidth: innerBoxWidth,
                maxTextHeight: maxEditorHeight,
                onCommit: { state.commitEditingText() },
                onCancel: { state.commitEditingText() }
            )
            .frame(width: innerBoxWidth, alignment: .leading)
            .padding(.horizontal, padX)
            .padding(.vertical, padY)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        isCallout
                            ? Color(red: 0.09, green: 0.10, blue: 0.13, opacity: 0.95)
                            : item.color.withAlpha(max(item.color.alpha, 0.96)).swiftUIColor
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isRecordingThis ? AnnotationColor.coralRed.swiftUIColor : Color.white.opacity(0.65),
                        lineWidth: 1.5
                    )
            )
            .shadow(color: .black.opacity(0.32), radius: 8, y: 3)

            // Compact Liquid Glass mic + done micro-pill beside the inline text box
            HStack(spacing: 4) {
                Button {
                    state.toggleVoiceDictationForItem(item.id)
                } label: {
                    Group {
                        if isTranscribingThis {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: isRecordingThis ? "stop.fill" : "mic.fill")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .foregroundStyle(isRecordingThis ? .white : TalonUI.text)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle().fill(isRecordingThis ? TalonUI.crimson : TalonUI.surfaceHover)
                    )
                }
                .buttonStyle(.plain)
                .help(
                    state.dictationShortcutLabel.isEmpty
                        ? String(localized: "Dictate into note", comment: "Tooltip on the inline text annotation mic button.")
                        : String(localized: "Dictate into note (\(state.dictationShortcutLabel))", comment: "Tooltip on the inline text annotation mic button with shortcut.")
                )

                Button {
                    state.commitEditingText()
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(TalonUI.text)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(TalonUI.surfaceHover))
                }
                .buttonStyle(.plain)
                .help(String(localized: "Done (Return · ⇧Return for new line)", comment: "Tooltip on inline text editor confirm button."))
            }
            .padding(3)
            .glassEffect(.regular, in: .capsule)
            .background(TalonUI.cardFill, in: .capsule)
            .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.85))
            .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
        }
        .fixedSize()
        .padding(.leading, min(max(anchorViewPoint.x, 12), maxLeading))
        .padding(.top, min(max(anchorViewPoint.y, 12), maxTop))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func editorOriginInView() -> CGPoint {
        switch item.kind {
        case .text(let origin, _, _):
            return layout.viewPoint(for: origin)
        case .callout(_, let labelOrigin, _, _):
            return layout.viewPoint(for: labelOrigin)
        default:
            return layout.displayRect.origin
        }
    }

    private func maxEditorWidth() -> CGFloat {
        switch item.kind {
        case .text(_, _, let maxWidth): return maxWidth
        case .callout: return 260
        default: return 240
        }
    }
}

private struct MultilineAnnotationTextView: NSViewRepresentable {
    let itemID: UUID
    @Binding var text: String
    let placeholder: String
    let font: AnnotationFont
    let fontSize: CGFloat
    let textColor: NSColor
    let maxTextWidth: CGFloat
    let maxTextHeight: CGFloat
    let onCommit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> AnnotationInlineNSTextView {
        let textView = AnnotationInlineNSTextView(frame: NSRect(x: 0, y: 0, width: maxTextWidth, height: 22))
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesRuler = false
        textView.usesInspectorBar = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isFieldEditor = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude)
        textView.delegate = context.coordinator

        applyConfiguration(to: textView, coordinator: context.coordinator)
        return textView
    }

    func updateNSView(_ textView: AnnotationInlineNSTextView, context: Context) {
        context.coordinator.parent = self
        applyConfiguration(to: textView, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AnnotationInlineNSTextView, context: Context) -> CGSize? {
        let width = max(110, min(maxTextWidth, proposal.width ?? maxTextWidth))
        let measured = nsView.measuredSize(forWidth: width)
        return CGSize(width: width, height: min(measured.height, maxTextHeight))
    }

    static func dismantleNSView(_ nsView: AnnotationInlineNSTextView, coordinator: Coordinator) {
        nsView.delegate = nil
        nsView.onCommit = nil
        nsView.onCancel = nil
        if let window = nsView.window, window.firstResponder === nsView {
            window.makeFirstResponder(nil)
        }
    }

    private func applyConfiguration(to textView: AnnotationInlineNSTextView, coordinator: Coordinator) {
        textView.onCommit = onCommit
        textView.onCancel = onCancel

        if abs(textView.preferredWrapWidth - maxTextWidth) > 0.5 {
            textView.preferredWrapWidth = maxTextWidth
            textView.textContainer?.containerSize = NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude)
            textView.invalidateIntrinsicContentSize()
        }

        let styleChanged =
            textView.appliedFont != font
            || abs(textView.appliedFontSize - fontSize) > 0.25
            || textView.appliedTextColor != textColor
            || textView.placeholder != placeholder

        if styleChanged {
            let nsFont = AnnotationFont.makeCTFont(font: font, size: fontSize, bold: false) as NSFont
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            let attributes: [NSAttributedString.Key: Any] = [
                .font: nsFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph
            ]
            textView.font = nsFont
            textView.textColor = textColor
            textView.insertionPointColor = textColor
            textView.placeholder = placeholder
            textView.placeholderColor = textColor.withAlphaComponent(0.54)
            textView.typingAttributes = attributes
            textView.appliedFont = font
            textView.appliedFontSize = fontSize
            textView.appliedTextColor = textColor

            if !textView.hasMarkedText(), let storage = textView.textStorage, storage.length > 0 {
                let savedSelection = textView.selectedRanges
                storage.beginEditing()
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
                textView.selectedRanges = savedSelection
            }
            textView.invalidateIntrinsicContentSize()
            textView.needsDisplay = true
        }

        if !coordinator.isUpdatingFromTextView,
           !textView.hasMarkedText(),
           textView.string != text {
            coordinator.isUpdatingFromSwiftUI = true
            textView.string = text
            if let storage = textView.textStorage, storage.length > 0 {
                storage.beginEditing()
                storage.setAttributes(textView.typingAttributes, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
            }
            let end = (text as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
            coordinator.isUpdatingFromSwiftUI = false
            textView.invalidateIntrinsicContentSize()
            textView.needsDisplay = true
        }

        if coordinator.focusedItemID != itemID {
            coordinator.focusedItemID = itemID
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                if window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
                let end = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MultilineAnnotationTextView
        var isUpdatingFromTextView = false
        var isUpdatingFromSwiftUI = false
        var focusedItemID: UUID?

        init(parent: MultilineAnnotationTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI,
                  let textView = notification.object as? AnnotationInlineNSTextView else {
                return
            }
            isUpdatingFromTextView = true
            let current = textView.string
            if parent.text != current {
                parent.text = current
            }
            isUpdatingFromTextView = false

            if current.isEmpty {
                textView.restoreTypingStyle()
                textView.needsDisplay = true
            }
            textView.invalidateIntrinsicContentSize()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                let mods = NSApp.currentEvent?.modifierFlags.intersection([.shift, .control, .option, .command]) ?? []
                if mods.contains(.shift) || mods.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                if mods.contains(.command) {
                    return false
                }
                parent.onCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }
}

private final class AnnotationInlineNSTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var placeholder: String = ""
    var placeholderColor: NSColor = .secondaryLabelColor
    var appliedFont: AnnotationFont?
    var appliedFontSize: CGFloat = 0
    var appliedTextColor: NSColor?
    var preferredWrapWidth: CGFloat = 200

    override var intrinsicContentSize: NSSize {
        measuredSize(forWidth: preferredWrapWidth)
    }

    func restoreTypingStyle() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        var attrs: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph]
        if let font = self.font { attrs[.font] = font }
        if let textColor = self.textColor { attrs[.foregroundColor] = textColor }
        typingAttributes = attrs
    }

    func measuredSize(forWidth width: CGFloat) -> NSSize {
        let targetWidth = max(110, width)
        guard let textContainer, let layoutManager else {
            return NSSize(width: targetWidth, height: max(18, appliedFontSize * 1.3))
        }
        if abs(textContainer.containerSize.width - targetWidth) > 0.5 {
            textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let extra = layoutManager.extraLineFragmentRect
        let contentHeight = max(used.height, extra.height > 0 ? extra.maxY : 0)
        let lineHeight = layoutManager.defaultLineHeight(for: self.font ?? NSFont.systemFont(ofSize: 15))
        return NSSize(width: targetWidth, height: ceil(max(lineHeight, contentHeight)) + 2)
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
            let isReturnKey = event.keyCode == 36 || event.keyCode == 76
            if isReturnKey {
                if mods == .shift || mods == .option {
                    insertNewlineIgnoringFieldEditor(nil)
                    return
                }
                if mods.isEmpty {
                    onCommit?()
                    return
                }
            }
            if event.keyCode == 53 && mods.isEmpty {
                onCancel?()
                return
            }
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty, !placeholder.isEmpty {
            let drawFont = self.font ?? NSFont.systemFont(ofSize: 15)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: drawFont,
                .foregroundColor: placeholderColor
            ]
            let origin = textContainerOrigin
            let padding = textContainer?.lineFragmentPadding ?? 0
            let drawRect = NSRect(
                x: origin.x + padding,
                y: origin.y,
                width: max(0, bounds.width - origin.x * 2 - padding * 2),
                height: max(0, bounds.height - origin.y * 2)
            )
            (placeholder as NSString).draw(in: drawRect, withAttributes: attrs)
        }
    }
}

// MARK: - Voice Recording / Transcribing Floating Pill

private struct VoiceAnnotationFloatingPill: View {
    @ObservedObject var state: ScreenshotEditorState
    let item: AnnotationItem
    let layout: CanvasLayout
    let stageSize: CGSize
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let anchorViewPoint = pillAnchorPoint()
        let halfMargin = min(205, stageSize.width * 0.5)
        let clampedX = min(max(anchorViewPoint.x, halfMargin), max(halfMargin, stageSize.width - halfMargin))
        let preferredY = anchorViewPoint.y - 46
        let maxSafeY = max(38, stageSize.height - 134)
        let clampedY: CGFloat = preferredY < 38 ? min(maxSafeY, anchorViewPoint.y + 48) : min(maxSafeY, preferredY)

        HStack(spacing: 10) {
            if state.voicePhase.isRecording {
                DitheredAudioWave(
                    levelProvider: { state.currentVoiceAudioLevel },
                    dotPitch: 1.5,
                    adaptiveAppearance: true
                )
                .frame(width: 72, height: 24)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Listening…", comment: "Headline inside the floating voice callout recording pill."))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TalonUI.text)
                    Text(String(localized: "Click or press Space/Enter to stop", comment: "Subtitle inside the floating voice callout recording pill."))
                        .font(.system(size: 10.5))
                        .foregroundStyle(TalonUI.secondaryText)
                }

                Button {
                    state.stopVoiceAnnotation()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text(String(localized: "Stop", comment: "Stop button inside the floating voice callout recording pill."))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(TalonUI.crimson, in: Capsule())
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    state.cancelVoiceAnnotation()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TalonUI.secondaryText)
                        .frame(width: 22, height: 22)
                        .background(TalonUI.surfaceHover, in: Circle())
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Cancel (Esc)", comment: "Cancel button tooltip on the floating voice annotation pill."))
            } else {
                ProgressView()
                    .controlSize(.small)

                Text(String(localized: "Transcribing…", comment: "Status shown while transcribing a voice callout annotation."))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TalonUI.text)

                Button {
                    state.cancelVoiceAnnotation()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TalonUI.secondaryText)
                        .frame(width: 22, height: 22)
                        .background(TalonUI.surfaceHover, in: Circle())
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Cancel (Esc)", comment: "Cancel button tooltip while transcribing a voice annotation."))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .glassEffect(
            state.voicePhase.isRecording
                ? .regular.tint(TalonUI.crimson.opacity(0.14))
                : .regular,
            in: .capsule
        )
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(
            Capsule()
                .strokeBorder(
                    state.voicePhase.isRecording
                        ? TalonUI.crimson.opacity(0.52)
                        : TalonUI.hairline,
                    lineWidth: 0.95
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.38 : 0.14), radius: 16, y: 6)
        .fixedSize()
        .position(x: clampedX, y: clampedY)
    }

    private func pillAnchorPoint() -> CGPoint {
        switch item.kind {
        case .callout(let anchor, _, _, _):
            return layout.viewPoint(for: anchor)
        case .text(let origin, _, _):
            return layout.viewPoint(for: origin)
        default:
            return CGPoint(x: layout.displayRect.midX, y: layout.displayRect.midY)
        }
    }
}

private struct VoiceAnchorPulseView: View {
    let color: Color
    let levelProvider: @MainActor () -> Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
            let level = levelProvider()
            let boost = CGFloat(min(1, max(0, level) * 3.5)) * 10
            if reduceMotion {
                let radius = 18 + boost * 0.6
                Circle()
                    .stroke(color.opacity(0.55), lineWidth: 2)
                    .frame(width: radius * 2, height: radius * 2)
            } else {
                let t = context.date.timeIntervalSinceReferenceDate
                let phase = t.truncatingRemainder(dividingBy: 1.2) / 1.2
                let radius = 16 + CGFloat(phase) * (20 + boost)
                Circle()
                    .stroke(color.opacity((1 - phase) * 0.75), lineWidth: 2)
                    .frame(width: radius * 2, height: radius * 2)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Toast Pill

private struct EditorToastPill: View {
    let toast: EditorToast
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: toast.systemImage)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(toast.isError ? TalonUI.amberText : OB.greenText)
            Text(toast.message)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(TalonUI.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.9))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.14), radius: 14, y: 5)
    }
}

// MARK: - Synchronous Render Cache

private struct RenderedImageTile {
    let image: CGImage
    let pixelY: Int
    let pixelHeight: Int
}

private struct CachedCanvasRender {
    let docRect: CGRect
    let totalPixelHeight: Int
    let tiles: [RenderedImageTile]
}

private struct TiledRenderedImageView: View {
    let render: CachedCanvasRender
    let displayScale: CGFloat
    let imgRect: CGRect
    let viewportRect: CGRect
    let needsBaseElevation: Bool
    let fitScale: CGFloat

    var body: some View {
        let totalPxH = max(1, CGFloat(render.totalPixelHeight))
        let tileScaleY = imgRect.height / totalPxH

        ZStack {
            if needsBaseElevation {
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: max(1, imgRect.width), height: max(1, imgRect.height))
                    .shadow(color: .black.opacity(0.38), radius: 12 * fitScale, y: 3 * fitScale)
                    .overlay {
                        Rectangle()
                            .strokeBorder(.white.opacity(0.08), lineWidth: max(0.75, fitScale))
                            .frame(width: max(1, imgRect.width) + 1, height: max(1, imgRect.height) + 1)
                    }
                    .position(x: imgRect.midX, y: imgRect.midY)
            }

            ForEach(0..<render.tiles.count, id: \.self) { index in
                let tile = render.tiles[index]
                let tileY = imgRect.minY + CGFloat(tile.pixelY) * tileScaleY
                let tileH = CGFloat(tile.pixelHeight) * tileScaleY
                let tileRect = CGRect(x: imgRect.minX, y: tileY, width: imgRect.width, height: tileH)
                if tileRect.intersects(viewportRect) {
                    Image(decorative: tile.image, scale: displayScale)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: max(1, tileRect.width), height: max(1, tileRect.height))
                        .position(x: tileRect.midX, y: tileRect.midY)
                }
            }
        }
    }
}

private struct VerticalScrollIndicatorView: View {
    let stageSize: CGSize
    let contentHeight: CGFloat
    let visibleHeight: CGFloat
    let scrollY: CGFloat
    let maxScrollY: CGFloat

    var body: some View {
        let trackTop: CGFloat = 16
        let trackBottomInset: CGFloat = 124
        let trackHeight = max(60, stageSize.height - trackTop - trackBottomInset)
        let ratio = min(1.0, max(0.08, visibleHeight / max(1, contentHeight)))
        let thumbHeight = max(28, trackHeight * ratio)
        let progress = maxScrollY > 0 ? min(1, max(0, scrollY / maxScrollY)) : 0
        let thumbY = trackTop + (trackHeight - thumbHeight) * progress

        ZStack(alignment: .topTrailing) {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.28))
                .frame(width: 5, height: thumbHeight)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .offset(x: -7, y: thumbY)
        }
        .frame(width: stageSize.width, height: stageSize.height, alignment: .topTrailing)
    }
}

private struct CanvasZoomPill: View {
    @ObservedObject var state: ScreenshotEditorState
    let currentScale: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            Button {
                state.zoomOut()
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Zoom out (⌘−)", comment: "Tooltip for zooming out in the Talon editor."))

            Button {
                state.cycleZoomPreset()
            } label: {
                Text("\(Int((currentScale * 100).rounded()))%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .frame(minWidth: 44, minHeight: 24)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Cycle zoom preset (⌘0 to reset)", comment: "Tooltip for cycling between fit-width, fit-all, and 100% zoom."))

            Button {
                state.zoomIn()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Zoom in (⌘+)", comment: "Tooltip for zooming in in the Talon editor."))
        }
        .foregroundStyle(TalonUI.text)
        .padding(.horizontal, 5)
        .frame(height: 30)
        .glassEffect(.regular, in: .capsule)
        .background(TalonUI.cardFill, in: .capsule)
        .overlay(Capsule().strokeBorder(TalonUI.hairline, lineWidth: 0.85))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.34 : 0.12), radius: 12, y: 4)
    }
}

@MainActor
private final class CanvasRenderCache: ObservableObject {
    private static let maxTilePixelHeight = 4096

    private struct Key: Equatable {
        let baseImageID: ObjectIdentifier
        let document: AnnotationDocument
        let effectiveRect: CGRect
        let scale: CGFloat
    }

    private var lastKey: Key?
    private var lastRender: CachedCanvasRender?

    func renderedImage(
        baseImage: CGImage,
        document: AnnotationDocument,
        scale: CGFloat,
        isCropping: Bool,
        hiddenItemID: UUID?
    ) -> CachedCanvasRender? {
        var renderDoc = document
        if isCropping {
            renderDoc.cropRect = nil
        }
        if let hiddenItemID {
            renderDoc = renderDoc.removing(itemID: hiddenItemID)
        }

        let effectiveRect = renderDoc.effectiveRect
        let key = Key(
            baseImageID: ObjectIdentifier(baseImage),
            document: renderDoc,
            effectiveRect: effectiveRect,
            scale: scale
        )
        if key == lastKey, let cached = lastRender {
            return cached
        }

        guard let rendered = ScreenshotRenderer.render(baseImage: baseImage, document: renderDoc, scale: scale) else {
            lastKey = key
            lastRender = nil
            return nil
        }

        var tiles: [RenderedImageTile] = []
        if rendered.height <= Self.maxTilePixelHeight {
            tiles.append(RenderedImageTile(image: rendered, pixelY: 0, pixelHeight: rendered.height))
        } else {
            var y = 0
            while y < rendered.height {
                let h = min(Self.maxTilePixelHeight, rendered.height - y)
                let rect = CGRect(x: 0, y: y, width: rendered.width, height: h)
                if let slice = rendered.cropping(to: rect) {
                    tiles.append(RenderedImageTile(image: slice, pixelY: y, pixelHeight: h))
                }
                y += h
            }
        }

        let result = CachedCanvasRender(docRect: effectiveRect, totalPixelHeight: rendered.height, tiles: tiles)
        lastKey = key
        lastRender = result
        return result
    }
}

// MARK: - Canvas Layout & Coordinate Math

private struct CanvasLayout {
    let stageSize: CGSize
    let visibleDocRect: CGRect
    let fitScale: CGFloat
    let displayRect: CGRect
    let availH: CGFloat
    let maxScrollX: CGFloat
    let maxScrollY: CGFloat
    let clampedScrollX: CGFloat
    let clampedScrollY: CGFloat

    var isScrollable: Bool {
        maxScrollX > 0.5 || maxScrollY > 0.5
    }

    init(
        stageSize: CGSize,
        contentBounds: CGRect,
        effectiveRect: CGRect,
        isCropping: Bool,
        displayScale: CGFloat = 2,
        zoomMode: CanvasZoomMode = .auto,
        scrollOffset: CGPoint = .zero
    ) {
        self.stageSize = stageSize
        let docRect = isCropping ? contentBounds : effectiveRect
        self.visibleDocRect = docRect

        let horizontalPad: CGFloat = 64
        let topPad: CGFloat = 32
        let bottomPad: CGFloat = 124
        let availW = max(1, stageSize.width - horizontalPad * 2)
        let availH = max(1, stageSize.height - topPad - bottomPad)
        self.availH = availH

        let fitAllScale = max(0.05, min(1.0, min(availW / max(1, docRect.width), availH / max(1, docRect.height))))
        let fitWidthScale = max(0.05, min(1.0, availW / max(1, docRect.width)))
        let isTall = (docRect.height / max(1, docRect.width)) > 2.0

        // Cap auto/fit modes at 1.0x native Retina size so small captures never upscale and turn soft.
        switch zoomMode {
        case .auto:
            self.fitScale = isTall ? fitWidthScale : fitAllScale
        case .fitAll:
            self.fitScale = fitAllScale
        case .fitWidth:
            self.fitScale = fitWidthScale
        case .custom(let s):
            self.fitScale = max(0.05, min(4.0, s))
        }

        let displayW = docRect.width * fitScale
        let displayH = docRect.height * fitScale
        let maxScrollX = max(0, displayW - availW)
        let maxScrollY = max(0, displayH - availH)
        let clampedScrollX = min(max(0, scrollOffset.x), maxScrollX)
        let clampedScrollY = min(max(0, scrollOffset.y), maxScrollY)
        self.maxScrollX = maxScrollX
        self.maxScrollY = maxScrollY
        self.clampedScrollX = clampedScrollX
        self.clampedScrollY = clampedScrollY

        let pixelScale = max(1, displayScale)
        let rawOriginX = maxScrollX > 0 ? (horizontalPad - clampedScrollX) : ((stageSize.width - displayW) * 0.5)
        let rawOriginY = maxScrollY > 0 ? (topPad - clampedScrollY) : (topPad + (availH - displayH) * 0.5)
        let originX = (rawOriginX * pixelScale).rounded() / pixelScale
        let originY = (rawOriginY * pixelScale).rounded() / pixelScale
        self.displayRect = CGRect(x: originX, y: originY, width: displayW, height: displayH)
    }

    func viewPoint(for docPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: displayRect.minX + (docPoint.x - visibleDocRect.minX) * fitScale,
            y: displayRect.minY + (docPoint.y - visibleDocRect.minY) * fitScale
        )
    }

    func docPoint(for viewPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: visibleDocRect.minX + (viewPoint.x - displayRect.minX) / fitScale,
            y: visibleDocRect.minY + (viewPoint.y - displayRect.minY) / fitScale
        )
    }

    func viewRect(for docRect: CGRect) -> CGRect {
        let origin = viewPoint(for: docRect.origin)
        return CGRect(
            x: origin.x,
            y: origin.y,
            width: docRect.width * fitScale,
            height: docRect.height * fitScale
        )
    }
}

// MARK: - Drag / Transform Models

private enum DraftAnnotation {
    case arrow(start: CGPoint, end: CGPoint)
    case rectangle(start: CGPoint, end: CGPoint)
    case ellipse(start: CGPoint, end: CGPoint)
    case freehand(points: [CGPoint])
    case highlighter(points: [CGPoint])
    case blur(start: CGPoint, end: CGPoint)
    case spotlight(start: CGPoint, end: CGPoint)

    mutating func update(currentDoc: CGPoint, minStep: CGFloat, shiftHeld: Bool) {
        switch self {
        case .arrow(let start, _):
            self = .arrow(start: start, end: shiftHeld ? snappedAnglePoint(from: start, to: currentDoc) : currentDoc)
        case .rectangle(let start, _):
            self = .rectangle(start: start, end: shiftHeld ? constrainedSquarePoint(from: start, to: currentDoc) : currentDoc)
        case .ellipse(let start, _):
            self = .ellipse(start: start, end: shiftHeld ? constrainedSquarePoint(from: start, to: currentDoc) : currentDoc)
        case .blur(let start, _):
            self = .blur(start: start, end: shiftHeld ? constrainedSquarePoint(from: start, to: currentDoc) : currentDoc)
        case .spotlight(let start, _):
            self = .spotlight(start: start, end: shiftHeld ? constrainedSquarePoint(from: start, to: currentDoc) : currentDoc)
        case .freehand(var points):
            if let last = points.last, hypot(currentDoc.x - last.x, currentDoc.y - last.y) >= minStep {
                // Release self's reference before appending so `points` stays uniquely referenced (O(1) amortized).
                self = .freehand(points: [])
                points.append(currentDoc)
                self = .freehand(points: points)
            }
        case .highlighter(var points):
            if let last = points.last, hypot(currentDoc.x - last.x, currentDoc.y - last.y) >= minStep {
                self = .highlighter(points: [])
                points.append(currentDoc)
                self = .highlighter(points: points)
            }
        }
    }

    func buildItem(color: AnnotationColor, strokeWidth: CGFloat, fontSize: CGFloat, font: AnnotationFont) -> AnnotationItem? {
        switch self {
        case .arrow(let start, let end):
            guard hypot(end.x - start.x, end.y - start.y) >= 3 else { return nil }
            return AnnotationItem(kind: .arrow(start: start, end: end), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .rectangle(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard max(rect.width, rect.height) >= 3 else { return nil }
            return AnnotationItem(kind: .rectangle(rect: rect, cornerRadius: 4), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .ellipse(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard max(rect.width, rect.height) >= 3 else { return nil }
            return AnnotationItem(kind: .ellipse(rect: rect), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .blur(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard rect.width >= 3, rect.height >= 3 else { return nil }
            return AnnotationItem(kind: .blur(rect: rect, pixelScale: 12), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .spotlight(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard rect.width >= 3, rect.height >= 3 else { return nil }
            return AnnotationItem(kind: .spotlight(rect: rect, cornerRadius: 8), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .freehand(let points):
            guard polylineLength(points) >= 3 else { return nil }
            return AnnotationItem(kind: .freehand(points: points), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .highlighter(let points):
            guard polylineLength(points) >= 3 else { return nil }
            return AnnotationItem(kind: .highlighter(points: points), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)
        }
    }

    func previewItem(color: AnnotationColor, strokeWidth: CGFloat, fontSize: CGFloat, font: AnnotationFont) -> AnnotationItem? {
        switch self {
        case .arrow(let start, let end):
            guard hypot(end.x - start.x, end.y - start.y) >= 1 else { return nil }
            return AnnotationItem(kind: .arrow(start: start, end: end), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .rectangle(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard max(rect.width, rect.height) >= 1 else { return nil }
            return AnnotationItem(kind: .rectangle(rect: rect, cornerRadius: 4), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .ellipse(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard max(rect.width, rect.height) >= 1 else { return nil }
            return AnnotationItem(kind: .ellipse(rect: rect), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .blur(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard rect.width >= 1, rect.height >= 1 else { return nil }
            return AnnotationItem(kind: .blur(rect: rect, pixelScale: 12), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .spotlight(let start, let end):
            let rect = CGRect.spanning(start, end)
            guard rect.width >= 1, rect.height >= 1 else { return nil }
            return AnnotationItem(kind: .spotlight(rect: rect, cornerRadius: 8), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .freehand(let points):
            guard !points.isEmpty else { return nil }
            return AnnotationItem(kind: .freehand(points: points), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)

        case .highlighter(let points):
            guard !points.isEmpty else { return nil }
            return AnnotationItem(kind: .highlighter(points: points), color: color, strokeWidth: strokeWidth, fontSize: fontSize, font: font)
        }
    }
}

private enum RectHandle: CaseIterable, Equatable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    func point(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .top: CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .right: CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .left: CGPoint(x: rect.minX, y: rect.midY)
        }
    }
}

private enum TransformMode: Equatable {
    case move
    case arrowStart
    case arrowEnd
    case rectHandle(RectHandle)
    case calloutAnchor
    case calloutBubble
}

private struct ActiveTransform {
    let itemID: UUID
    let mode: TransformMode
    let originalItem: AnnotationItem
    let startDocPoint: CGPoint
    let beforeDoc: AnnotationDocument
    var previewItem: AnnotationItem

    init(
        itemID: UUID,
        mode: TransformMode,
        originalItem: AnnotationItem,
        startDocPoint: CGPoint,
        beforeDoc: AnnotationDocument
    ) {
        self.itemID = itemID
        self.mode = mode
        self.originalItem = originalItem
        self.startDocPoint = startDocPoint
        self.beforeDoc = beforeDoc
        self.previewItem = originalItem
    }

    mutating func update(currentDoc: CGPoint, shiftHeld: Bool) {
        let delta = CGSize(width: currentDoc.x - startDocPoint.x, height: currentDoc.y - startDocPoint.y)

        switch mode {
        case .move:
            let movedDoc = beforeDoc.translated(itemID: itemID, by: delta)
            if let item = movedDoc.items.first(where: { $0.id == itemID }) {
                previewItem = item
            }

        case .arrowStart:
            guard case .arrow(_, let end) = originalItem.kind else { return }
            let newStart = shiftHeld ? snappedAnglePoint(from: end, to: currentDoc) : currentDoc
            let updatedDoc = beforeDoc.updatedEndpoint(itemID: itemID, start: newStart)
            if let item = updatedDoc.items.first(where: { $0.id == itemID }) {
                previewItem = item
            }

        case .arrowEnd:
            guard case .arrow(let start, _) = originalItem.kind else { return }
            let newEnd = shiftHeld ? snappedAnglePoint(from: start, to: currentDoc) : currentDoc
            let updatedDoc = beforeDoc.updatedEndpoint(itemID: itemID, end: newEnd)
            if let item = updatedDoc.items.first(where: { $0.id == itemID }) {
                previewItem = item
            }

        case .rectHandle(let handle):
            let originalRect: CGRect
            switch originalItem.kind {
            case .rectangle(let rect, _), .ellipse(let rect), .blur(let rect, _), .spotlight(let rect, _):
                originalRect = rect.standardized
            default:
                return
            }
            let newRect = resizedRect(from: originalRect, handle: handle, to: currentDoc, minSize: 12)
            let updatedDoc = beforeDoc.resized(itemID: itemID, to: newRect)
            if let item = updatedDoc.items.first(where: { $0.id == itemID }) {
                previewItem = item
            }

        case .calloutAnchor:
            guard case .callout(let anchor, _, _, _) = originalItem.kind else { return }
            let newAnchor = CGPoint(x: anchor.x + delta.width, y: anchor.y + delta.height)
            let updatedDoc = beforeDoc.updatedCallout(itemID: itemID, anchor: newAnchor)
            if let item = updatedDoc.items.first(where: { $0.id == itemID }) {
                previewItem = item
            }

        case .calloutBubble:
            guard case .callout(_, let labelOrigin, _, _) = originalItem.kind else { return }
            let newOrigin = CGPoint(x: labelOrigin.x + delta.width, y: labelOrigin.y + delta.height)
            let updatedDoc = beforeDoc.updatedCallout(itemID: itemID, labelOrigin: newOrigin)
            if let item = updatedDoc.items.first(where: { $0.id == itemID }) {
                previewItem = item
            }
        }
    }
}

private struct PendingTextOrCalloutGesture {
    enum Action {
        case existingItem(
            item: AnnotationItem,
            mode: TransformMode,
            startDoc: CGPoint,
            beforeDoc: AnnotationDocument,
            isDoubleClick: Bool
        )
        case createNew(tool: AnnotationTool, at: CGPoint)
    }

    let action: Action
    var didExceedDragThreshold: Bool = false
}

private struct CropDragState {
    enum Mode {
        case move
        case handle(RectHandle)
        case newSelection
    }

    let mode: Mode
    let initialRect: CGRect
    let startPoint: CGPoint
}

// MARK: - Pure Geometry Helpers

private extension AnnotationItem {
    var isCallout: Bool {
        if case .callout = kind { return true }
        return false
    }

    var isTextEditable: Bool {
        switch kind {
        case .text, .callout: return true
        default: return false
        }
    }
}

private extension CGRect {
    static func spanning(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
}

private func resizedRect(from rect: CGRect, handle: RectHandle, to point: CGPoint, minSize: CGFloat) -> CGRect {
    var minX = rect.minX
    var maxX = rect.maxX
    var minY = rect.minY
    var maxY = rect.maxY

    switch handle {
    case .topLeft:
        minX = min(point.x, maxX - minSize)
        minY = min(point.y, maxY - minSize)
    case .top:
        minY = min(point.y, maxY - minSize)
    case .topRight:
        maxX = max(point.x, minX + minSize)
        minY = min(point.y, maxY - minSize)
    case .right:
        maxX = max(point.x, minX + minSize)
    case .bottomRight:
        maxX = max(point.x, minX + minSize)
        maxY = max(point.y, minY + minSize)
    case .bottom:
        maxY = max(point.y, minY + minSize)
    case .bottomLeft:
        minX = min(point.x, maxX - minSize)
        maxY = max(point.y, minY + minSize)
    case .left:
        minX = min(point.x, maxX - minSize)
    }

    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
}

private func constrainedSquarePoint(from start: CGPoint, to end: CGPoint) -> CGPoint {
    let dx = end.x - start.x
    let dy = end.y - start.y
    let side = max(abs(dx), abs(dy))
    return CGPoint(
        x: start.x + (dx >= 0 ? side : -side),
        y: start.y + (dy >= 0 ? side : -side)
    )
}

private func snappedAnglePoint(from start: CGPoint, to end: CGPoint) -> CGPoint {
    let dx = end.x - start.x
    let dy = end.y - start.y
    let length = hypot(dx, dy)
    guard length > 0 else { return end }
    let angle = atan2(dy, dx)
    let step = Double.pi / 4.0
    let snapped = (angle / step).rounded() * step
    return CGPoint(x: start.x + cos(snapped) * length, y: start.y + sin(snapped) * length)
}

private func distanceToSegment(point: CGPoint, a: CGPoint, b: CGPoint) -> CGFloat {
    let dx = b.x - a.x
    let dy = b.y - a.y
    let lenSq = dx * dx + dy * dy
    guard lenSq > 0 else { return hypot(point.x - a.x, point.y - a.y) }
    let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lenSq))
    let proj = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
    return hypot(point.x - proj.x, point.y - proj.y)
}

private func polylineLength(_ points: [CGPoint]) -> CGFloat {
    guard points.count >= 2 else { return 0 }
    var total: CGFloat = 0
    for i in 1..<points.count {
        total += hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
    }
    return total
}
