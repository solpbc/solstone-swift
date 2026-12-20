// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit

private final class QuickTap: UITapGestureRecognizer {
    private(set) var origin = CGPoint.zero
    private var down: TimeInterval = 0
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        origin = touches.first?.location(in:view) ?? .zero
        down = event.timestamp
        super.touchesBegan(touches,with:event)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if event.timestamp-down >= 0.45 { state = .failed }
        else { super.touchesEnded(touches,with:event) }
    }
}

private final class PillPan: UIPanGestureRecognizer {
    private(set) var touchDown = CGPoint.zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let first = touches.first { touchDown = first.location(in:view) }
        super.touchesBegan(touches,with:event)
    }
}

final class GlowTouchSurface: UIView {
    weak var owner: GlowController?
    private enum Drag { case pill, sheet, scene, none }
    private var drag = Drag.none
    private var startingCenter = CGPoint.zero, scale: CGFloat = 1
    private var pinchesPill = false

    var band: CGFloat { min(116,max(52,min(bounds.width,bounds.height)*0.16)).rounded() }
    func edge(_ p: CGPoint) -> Bool {
        p.x <= band || p.x >= bounds.width-band || p.y <= band || p.y >= bounds.height-band
    }
    override func point(inside p: CGPoint, with event: UIEvent?) -> Bool {
        guard let owner, bounds.contains(p), !owner.hitsNotice(p) else { return false }
        return (!owner.bubble.isHidden && owner.bubble.frame.contains(p)) || edge(p) || !owner.typing || !owner.editor.frame.contains(p)
    }
    override init(frame: CGRect) {
        super.init(frame:frame)
        let tap = QuickTap(target:self,action:#selector(tapped(_:)))
        let pan = PillPan(target:self,action:#selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target:self,action:#selector(pinched(_:)))
        tap.require(toFail:pan)
        [tap,pan,pinch].forEach(addGestureRecognizer)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard let owner, owner.glowing else { return }
        guard let tap = gesture as? QuickTap else { return }
        if owner.bubble.frame.contains(tap.origin) {
            if owner.settings.bubbleMuted || (!owner.backAvailable && !owner.faceAvailable) {
                owner.reopenCamera()
            } else { owner.tapCamera(topHalf:gesture.location(in:owner.bubble).y < owner.bubble.bounds.midY) }
            owner.save()
        } else if edge(tap.origin) {
            if owner.typing { owner.type(false) }
        } else {
            owner.placeCaret(at:tap.origin)
        }
    }
    @objc private func panned(_ g: PillPan) {
        self.handlePan(
            state: g.state,
            touchDown: g.touchDown,
            location: g.location(in: self),
            translation: g.translation(in: self),
            velocity: g.velocity(in: self)
        )
    }

    func handlePan(
        state: UIGestureRecognizer.State,
        touchDown: CGPoint,
        location: CGPoint,
        translation t: CGPoint,
        velocity: CGPoint
    ) {
        guard let owner else { return }
        if state == .began {
            if owner.glowing && !owner.bubble.isHidden && owner.bubble.frame.contains(touchDown) {
                drag = .pill; startingCenter = owner.bubble.center
            } else {
                if owner.glowing { owner.clearHover() }
                if !owner.isFinished && !owner.isShowingGuide && owner.isCurtainClearedForInteraction
                    && GlowCurtainMath.isUpwardDismissIntent(translation: t, velocity: velocity) {
                    drag = .sheet
                } else if owner.glowing {
                    drag = .scene
                    owner.pointer(touchDown, active: true)
                } else {
                    drag = .none
                }
            }
        }
        if [.began, .changed, .ended].contains(state) {
            switch drag {
            case .sheet:
                if !owner.isFinished {
                    owner.slide(to: 1 + t.y / max(1, bounds.height))
                }
            case .pill:
                if owner.glowing {
                    let center = CGPoint(x: startingCenter.x + location.x - touchDown.x,
                                         y: startingCenter.y + location.y - touchDown.y)
                    owner.settings.location = owner.pill.location(center: center, size: owner.bubble.bounds.size)
                    owner.layoutFeeds()
                }
            case .scene:
                if owner.glowing {
                    owner.pointer(location, active: true)
                }
            case .none: break
            }
        }
        if [.ended, .cancelled, .failed].contains(state) {
            let completed = state == .ended
            let endedDrag = drag
            switch endedDrag {
            case .scene:
                if owner.glowing { owner.pointer(location, active: false) }
            case .sheet:
                if !owner.isFinished {
                    owner.finishSlide(entering: false, velocity: velocity.y, cancelled: !completed)
                }
            default: break
            }
            drag = .none
            if endedDrag == .pill && owner.glowing { owner.save() }
        }
    }
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard let owner, owner.glowing else { return }
        if g.state == .began {
            pinchesPill = owner.bubble.frame.insetBy(dx:-8,dy:-8).contains(g.location(in:self))
            scale = owner.bubble.bounds.width
        }
        if g.state == .began || g.state == .changed {
            if pinchesPill { owner.resizePill(to:scale*g.scale) }
        }
        if g.state == .ended || g.state == .cancelled { owner.save() }
    }
}
