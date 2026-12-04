import SwiftUI

/// Drawn once beneath the live controls. Every surface takes its light from the same place: above the device and a
/// little to the left. Upper edges and lower lips catch it, lower edges and the tops of holes fall into shadow.
enum ConsoleShellArtwork {
    static func draw(in context: GraphicsContext, layout: ConsoleSkinLayout, style: PadStyle) {
        let bleeds = layout.bleed != nil
        let b = layout.bleed ?? EdgeInsets()
        // The housing takes the screen's own corner radius only where it really runs out under the system bars;
        // flush with the layout (the review previews) it keeps its designed corners.
        let screenCorners = bleeds && b.top + b.bottom + b.leading + b.trailing > 1
        // With bleed the housing runs to the screen's own edges, so no backdrop shows around it.
        let bounds = bleeds ? CGRect(x: -b.leading, y: -b.top, width: layout.size.width + b.leading + b.trailing,
                                     height: layout.size.height + b.top + b.bottom)
            : CGRect(origin: .zero, size: layout.size).insetBy(dx: 3, dy: 4)
        let midDeck = layout.presentation == .portrait || layout.presentation == .pad
        let deck = bleeds ? CGRect(x: bounds.minX, y: layout.deck.minY + (midDeck ? 4 : -b.top),
                                   width: bounds.width, height: bounds.maxY - layout.deck.minY - (midDeck ? 4 : -b.top))
            : layout.deck.insetBy(dx: 3, dy: 4)
        let system = layout.system
        let separatePad = [.nes, .snes, .genesis, .n64, .gamecube, .wii].contains(system)
        let colors = style.shell ?? [.gray, .black]
        let finish: Finish = style.translucentResin ? .resin : .matte

        // The shell piece that holds the display, and its top corner radius, so the bezel can stay inside it.
        var holder = bounds
        var holderCorner: CGFloat = 0
        if layout.presentation == .pad || layout.presentation == .keyboard {
            // A controller under the picture, or the DS strip along the bottom of the screen: one slab with
            // rounded upper corners; the lower ones follow the screen's own corners.
            let body = layout.presentation == .pad ? deck : bounds
            holder = body
            holderCorner = 30
            let lower: CGFloat = screenCorners ? 52 : 24
            let path = UnevenRoundedRectangle(topLeadingRadius: holderCorner, bottomLeadingRadius: lower, bottomTrailingRadius: lower,
                                              topTrailingRadius: holderCorner, style: .continuous).path(in: body)
            mold(path, in: body, colors: colors, finish: finish, layout: layout, context)
            if layout.presentation == .keyboard { dsTopBar(in: body, colors: colors, context) }
        } else if system == .ps1 || system == .ps2 {
            // One clean matte slab, with the d-pad and face buttons in moulded recessed plates and each stick in a
            // shallow round seat.
            holderCorner = screenCorners ? 52 : (layout.wide ? 46 : 28)
            let path = rounded(bounds, holderCorner)
            mold(path, in: bounds, colors: colors, finish: finish, layout: layout, context)
            psPlates(layout: layout, colors: colors, context)
        } else if layout.folding {
            var lid: CGRect?
            if layout.presentation == .portrait {
                let rect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: deck.minY - bounds.minY - 4)
                lid = rect
                holder = rect
                holderCorner = system == .gba ? 30 : 19
                mold(rounded(rect, system == .gba ? 30 : 19), in: rect, colors: colors, finish: finish, layout: layout, context)
                if system == .n3ds {
                    // The 3DS's speaker: a few holes at the top right, beside the top screen.
                    grille(at: CGPoint(x: rect.maxX - 21, y: rect.minY + 44), rows: 5, context)
                } else if system != .gba {
                    for x in [rect.minX + 21, rect.maxX - 21] { grille(at: CGPoint(x: x, y: rect.midY), rows: 5, context) }
                }
            }
            mold(rounded(deck, system == .gba ? 33 : 22), in: deck, colors: colors, finish: finish, layout: layout, context)
            hinge(lid: lid, deck: deck, colors: colors, clear: finish == .resin, context)
        } else if system == .nintendoSwitch && !layout.overlay && (layout.wide || layout.presentation == .portrait) {
            // The Switch in handheld mode: the black tablet, with a Joy-Con slid onto each side. In portrait the two
            // Joy-Con sit side by side under the screen, as they do slid off the console.
            let tablet = [Color(hex: 0x36373C), Color(hex: 0x16171A)]
            let corner = screenCorners ? 52 : slabCorner(system, wide: layout.wide)
            mold(rounded(bounds, corner), in: bounds, colors: tablet, finish: .gloss, layout: layout, seam: false, context)
            let left: CGRect, right: CGRect
            let rail: CGFloat = 3
            if layout.wide {
                let span = ConsoleSkinLayout.switchTablet
                left = CGRect(x: bounds.minX, y: bounds.minY, width: span.lowerBound - rail - bounds.minX, height: bounds.height)
                right = CGRect(x: span.upperBound + rail, y: bounds.minY, width: bounds.maxX - span.upperBound - rail, height: bounds.height)
                holder = CGRect(x: span.lowerBound, y: bounds.minY, width: span.upperBound - span.lowerBound, height: bounds.height)
                holderCorner = 6
            } else {
                let top = deck.minY
                left = CGRect(x: bounds.minX, y: top, width: bounds.midX - rail / 2 - bounds.minX, height: bounds.maxY - top)
                right = CGRect(x: bounds.midX + rail / 2, y: top, width: bounds.maxX - bounds.midX - rail / 2, height: bounds.maxY - top)
                holder = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: top - bounds.minY)
                holderCorner = corner
            }
            // The Joy-Con's outer ends are fully rounded; the sides that slide onto the rails are straight.
            let outer = layout.wide ? min(corner + 10, left.width * 0.5) : corner, top: CGFloat = layout.wide ? outer : 12, inner: CGFloat = 5
            let leftPath = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: outer, bottomTrailingRadius: inner,
                                                  topTrailingRadius: inner, style: .continuous).path(in: left)
            let rightPath = UnevenRoundedRectangle(topLeadingRadius: inner, bottomLeadingRadius: inner, bottomTrailingRadius: outer,
                                                   topTrailingRadius: top, style: .continuous).path(in: right)
            mold(leftPath, in: left, colors: colors, finish: finish, layout: layout, context)
            mold(rightPath, in: right, colors: style.rightShell ?? colors, finish: finish, layout: layout, context)
        } else {
            let advanceBody = system == .gba && layout.wide && !layout.overlay
            // Controllers become a full housing in portrait, filling the screen like the handhelds.
            let padPortrait = separatePad && !layout.wide
            let body = advanceBody ? ConsoleSkinLayout.advanceHousingRect(height: layout.size.height)
                : (padPortrait && layout.presentation == .controls ? deck : bounds)
            // Every housing fills its screen as a slab, except the two whose outline is their identity: the Game Boy
            // Advance in landscape and the Game Boy's clipped bottom corner in portrait.
            let keepsOutline = advanceBody || (!layout.wide && (system == .gb || system == .gbc))
            holder = body
            holderCorner = keepsOutline ? body.width * 0.075 : (screenCorners ? 52 : slabCorner(system, wide: layout.wide))
            let path = keepsOutline ? outline(system, in: body, wide: layout.wide) : rounded(body, holderCorner)
            mold(path, in: body, colors: colors, finish: (system == .psp || (system == .wiiu && (colors.first ?? .gray).luminance < 0.3)) && finish == .matte ? .gloss : finish,
                 layout: layout, context)
            if system == .psp { pspTrim(path, in: body, layout: layout, context) }
            if let hinge = layout.openHinge {
                // The open DS's hinge across the middle, and on its side the two speakers beside the top screen.
                dsTopBar(in: CGRect(x: body.minX, y: hinge - 18, width: body.width, height: 36), colors: colors, context)
                if layout.wide, let top = layout.screens.first {
                    for x in [top.minX / 2, (top.maxX + layout.size.width) / 2] { speakerDots(at: CGPoint(x: x, y: top.midY), context) }
                }
            }
            if system == .gba && layout.wide {
                // The two grips bulge towards the light.
                var grips = context
                grips.clip(to: path)
                for x: CGFloat in [112, 728] {
                    grips.fill(path, with: .radialGradient(Gradient(colors: [.white.opacity(0.10), .clear]),
                               center: CGPoint(x: x, y: 170 * layout.vScale), startRadius: 3, endRadius: 150))
                }
            }
        }

        if let window = layout.window, layout.presentation == .keyboard {
            // As on the DS Lite (and Delta's skin): the touch screen sits in a slim raised frame of the shell's own
            // plastic, with only a fine dark edge round the glass.
            shellFrame(around: window, colors: colors, clear: finish == .resin, context)
        } else if let window = layout.window, layout.presentation != .pad {
            let freeStanding = false
            let advance = system == .gba && layout.wide
            // The AGB lens curves in at its top corners, so it reaches well past the picture there to keep the
            // picture's square corners on the glass.
            let surround = advance ? CGRect(x: window.minX - 26, y: window.minY - 28, width: window.width + 52, height: window.height + 74)
                : CGRect(x: window.minX - 9, y: window.minY - (layout.wide ? 10 : 14), width: window.width + 18,
                         height: window.height + (layout.wide ? 30 : 34) + (layout.quickBar?.height ?? 0))
            let radius: CGFloat = system == .gb || system == .gbc ? 15 : 12
            if layout.openDS {
                // The open DS as Delta draws it: each screen in a slim raised frame of the shell's own plastic.
                for screen in layout.screens { shellFrame(around: screen, colors: colors, clear: finish == .resin, context) }
            } else if let top = layout.screens.first, layout.screens.count == 2 {
                // Each screen gets its own bezel; where they touch, the bezels merge. The shell shows everywhere else.
                // The full-width bezel reaches far enough below the screens to carry the console's name.
                let lens = layout.fullWidthBezel ? rounded(CGRect(x: window.minX - 9, y: window.minY - 9, width: window.width + 18, height: window.height + 29), 12)
                    : dualLens(layout.screens, window: window, extra: layout.quickBarOnShell ? 0 : layout.quickBar?.height ?? 0)
                glass(lens, in: lens.boundingRect, openings: layout.screens, tone: 0x2A2D37, raisedRim: false, freeStanding: false, context)
                let title = Text(system.name.uppercased()).font(.system(size: 7.8, weight: .semibold)).tracking(2.1)
                let bottom = layout.screens.map(\.maxY).max() ?? top.maxY
                if layout.quickBar == nil { context.draw(title.foregroundStyle(.white.opacity(0.62)), at: CGPoint(x: top.midX, y: bottom + 10)) }
            } else if system == .nintendoSwitch && !layout.overlay && (layout.wide || layout.presentation == .portrait) {
                // The Switch's whole front is one sheet of black glass inside a thin frame of the tablet's plastic,
                // the picture inset in it with a narrow border.
                let face = holder.insetBy(dx: layout.wide ? 7 : 9, dy: 9)
                let lens = rounded(face, layout.wide ? 7 : max(8, holderCorner - 9))
                glass(lens, in: face, openings: [window], tone: 0x111215, raisedRim: false, freeStanding: false, context)
            } else {
                let lens = advance ? advanceLens(in: surround)
                    : bezel(surround, radius: radius, inside: holder, corner: holderCorner, covering: window)
                glass(lens, in: surround, openings: [window], tone: system == .gb ? 0x5E606B : 0x2A2D37, raisedRim: advance,
                      freeStanding: freeStanding, context)
                let title = Text(system.name.uppercased()).font(.system(size: 7.8, weight: .semibold)).tracking(2.1)
                if layout.quickBar == nil {
                    context.draw(title.foregroundStyle(.white.opacity(0.62)), at: CGPoint(x: surround.midX, y: window.maxY + (advance ? 21 : 10)))
                }
            }
            if [.gb, .gbc, .psp].contains(system) && layout.quickBar == nil {
                lamp(at: CGPoint(x: window.minX + 8, y: window.maxY + 10), color: system == .gb ? .init(hex: 0xFF3B30) : .init(hex: 0x58E07A), context)
            }
        }

        for (action, slot) in zip(layout.quickActions, layout.sideQuickSlots) where action != .none {
            quickIcon(action, in: slot, side: min(slot.width - 8, 19), onPad: false, ink: nil, context)
        }
        if let bar = layout.quickBar {
            // On the open DS the shortcuts are printed on the shell itself, in a shade of its plastic.
            let shell = colors.first ?? .gray
            let ink: Color? = layout.openDS || layout.quickBarOnShell ? (shell.luminance > 0.55 ? shell.mix(with: .black, by: 0.5) : shell.mix(with: .white, by: 0.6)) : nil
            quickIcons(layout.quickActions, in: bar, onPad: layout.presentation == .pad, ink: ink, context)
        }

        let sy = layout.deck.minY
        switch system {
        case _ where layout.presentation == .pad || layout.presentation == .keyboard:
            // The controller and the DS strip carry no speakers or lamps of their own.
            if system == .nes { nesFace(layout: layout, smoked: style.translucentResin, context) }
        case .nes:
            nesFace(layout: layout, smoked: style.translucentResin, context)
        case .wii where layout.presentation == .portrait && !layout.wide && !layout.overlay && layout.wiiController != .classic:
            // The Remote's speaker: a small diamond of round holes between the buttons.
            let center = CGPoint(x: 195, y: sy + 224 * layout.vScale)
            for (row, count) in [3, 4, 4, 4, 3].enumerated() {
                for column in 0..<count {
                    let x = center.x + (CGFloat(column) - CGFloat(count - 1) / 2) * 6, y = center.y + CGFloat(row - 2) * 6
                    let hole = Path(ellipseIn: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                    context.fill(hole.offsetBy(dx: 0, dy: 0.6), with: .color(.white.opacity(0.5)))
                    context.fill(hole, with: .color(Color(hex: 0x2A2C31).opacity(0.85)))
                }
            }
        case .nintendoSwitch where !layout.overlay:
            if let spot = layout.captureSpot { switchCapture(at: spot, color: style.key, context) }
        case .gb, .gbc, .gba, .nds, .n3ds, .psp, .wiiu, .nintendoSwitch:
            let x: CGFloat = layout.wide ? (system == .gba ? 768 : 753) : (system == .wiiu ? 338 : 336)
            var p = CGPoint(x: x, y: sy + (layout.wide ? (system == .gba ? 304 : 316) : 277) * layout.vScale)
            if layout.wide && system == .nds && !layout.overlay { p = CGPoint(x: 66, y: 252 * layout.vScale) }
            // In landscape the speaker sits between the face buttons and Select/Start on the right flank.
            if layout.wide && [.gb, .gbc, .psp].contains(system) { p = CGPoint(x: 790, y: 262 * layout.vScale) }
            // The Game Boy Color's grille sits up in the right corner, as on Delta's skin.
            if layout.wide && system == .gbc { p = CGPoint(x: layout.size.width - 88, y: layout.size.height * 0.24) }
            if system == .gbc && style.translucentResin { speaker(at: p, context) }
            // The Wii U skin keeps its bottom row for L3, minus, HOME, plus and R3, with no speaker.
            else if system == .nds || system == .n3ds {
                if system == .nds && !layout.openDS { grille(at: p, rows: 3, context) }
                // In landscape the 3DS's speaker sits at the top right, between R and the buttons.
                if system == .n3ds && layout.wide && !layout.overlay {
                    // Beside the touch screen when it sits at the top right; otherwise between R and the buttons.
                    let topRight = layout.screens.count == 2 && layout.screens[1].minY - layout.screens[0].minY < 2
                    grille(at: topRight ? CGPoint(x: (layout.screens[1].maxX + layout.size.width) / 2 + 2, y: layout.screens[1].minY + 22)
                           : CGPoint(x: 770, y: 76 * layout.vScale), rows: 4, context)
                }
            } else if system == .gb && !style.translucentResin {
                gbSpeaker(at: layout.wide ? CGPoint(x: layout.size.width - 92, y: layout.size.height * 0.80) : CGPoint(x: 316, y: sy + 284 * layout.vScale),
                          scale: layout.wide ? 0.8 : 1, context)
            } else if system == .gba && layout.presentation == .portrait {
                // The SP's speaker: a small grid of round holes between and below the d-pad and the buttons.
                dotGrille(at: CGPoint(x: 195, y: sy + 214 * layout.vScale), context)
            } else if system == .psp {
                // The PSP's speaker is a small cluster of fine round holes.
                for row in 0..<3 {
                    for column in 0..<(row == 1 ? 6 : 5) {
                        let x = p.x + (CGFloat(column) - (row == 1 ? 2.5 : 2)) * 6.5, y = p.y + CGFloat(row - 1) * 6
                        let hole = Path(ellipseIn: CGRect(x: x - 1.4, y: y - 1.4, width: 2.8, height: 2.8))
                        context.fill(hole.offsetBy(dx: 0, dy: 0.6), with: .color(.white.opacity(0.12)))
                        context.fill(hole, with: .color(.black.opacity(0.85)))
                    }
                }
            } else if system == .wiiu {
                // Nothing: the bottom row is full of keys.
            } else { vents(at: p, width: layout.wide && system == .gba ? 64 : 36, context) }
            if !layout.wide && system != .gb && system != .gbc && system != .wiiu && !layout.openDS {
                lamp(at: CGPoint(x: 252, y: sy + 51 * layout.vScale), color: .init(hex: 0x94F19F), context)
            }
        default: break
        }

        // The Switch's name sits on the black tablet.
        let base = system == .nintendoSwitch ? Color(hex: 0x26272B) : colors.first ?? .gray
        let dark = base.luminance < 0.5
        // The name is moulded in: raised letters a shade off the shell, lit along the top and shadowed below.
        let stampInk: Color = system == .nes ? .init(hex: 0xD8392F)
            : (dark ? base.mix(with: .white, by: 0.55) : base.mix(with: Color(hex: 0x1C2030), by: 0.62))
        let face = Text("TEXEL").font(.custom("Oxanium-Bold", fixedSize: layout.wide ? 17 : 21)).tracking(1.0)
        var drop = context
        drop.addFilter(.blur(radius: 0.8))
        // Clear shells may print it elsewhere, where their insides leave room.
        let at = style.translucentResin ? (layout.clearStamp ?? layout.stamp) : layout.stamp
        drop.draw(face.foregroundStyle(.black.opacity(0.6)), at: CGPoint(x: at.x, y: at.y + 1.6))
        context.draw(face.foregroundStyle(.white.opacity(dark ? 0.30 : 0.65)), at: CGPoint(x: at.x, y: at.y - 1.1))
        context.draw(face.foregroundStyle(stampInk), at: at)
    }

    /// The Joy-Con's Capture button: a small dark rounded square with a round dimple in it.
    private static func switchCapture(at center: CGPoint, color: Color, _ ctx: GraphicsContext) {
        let side: CGFloat = 22
        let key = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        let shape = rounded(key, 4)
        var shadow = ctx
        shadow.addFilter(.blur(radius: 1.2))
        shadow.fill(shape.offsetBy(dx: 0, dy: 1.8), with: .color(.black.opacity(0.5)))
        ctx.fill(shape, with: .linearGradient(Gradient(colors: [color.mix(with: .white, by: 0.12), color.mix(with: .black, by: 0.2)]),
                                              startPoint: CGPoint(x: key.midX, y: key.minY), endPoint: CGPoint(x: key.midX, y: key.maxY)))
        ctx.stroke(shape, with: .color(.black.opacity(0.6)), lineWidth: 1)
        let dimple = Path(ellipseIn: key.insetBy(dx: side * 0.24, dy: side * 0.24))
        ctx.fill(dimple, with: .linearGradient(Gradient(colors: [.black.opacity(0.45), .white.opacity(0.10)]),
                                               startPoint: CGPoint(x: key.midX, y: key.minY), endPoint: CGPoint(x: key.midX, y: key.maxY)))
        ctx.stroke(dimple, with: .color(.white.opacity(0.14)), lineWidth: 0.8)
    }

    /// Recessed plates for the PlayStation layout: a rounded square under the d-pad with small arrows round it, one
    /// under the four face buttons, and a shallow seat under each stick.
    private static func psPlates(layout: ConsoleSkinLayout, colors: [Color], _ ctx: GraphicsContext) {
        let base = colors.first ?? .gray
        let dark = base.luminance < 0.4
        func recess(_ shape: Path) {
            ctx.fill(shape.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(dark ? 0.08 : 0.45)))
            ctx.fill(shape, with: .color(base.mix(with: .black, by: dark ? 0.25 : 0.07)))
            innerShade(shape, color: .black.opacity(dark ? 0.6 : 0.22), radius: 2.2, offset: CGSize(width: 0, height: 2.4), ctx)
            ctx.stroke(shape, with: .color(.black.opacity(dark ? 0.5 : 0.12)), lineWidth: 0.7)
        }
        // The two round grips the d-pad and the face buttons sit on: gently domed, lit from the upper left.
        func grip(_ center: CGPoint, _ radius: CGFloat) {
            let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            var shade = ctx
            shade.addFilter(.blur(radius: 3))
            shade.stroke(circle.offsetBy(dx: 0, dy: 2.5), with: .color(.black.opacity(dark ? 0.55 : 0.16)), lineWidth: 3)
            ctx.fill(circle, with: .radialGradient(Gradient(colors: [.white.opacity(dark ? 0.07 : 0.26), .white.opacity(0.03), .black.opacity(dark ? 0.14 : 0.05)]),
                                                   center: CGPoint(x: center.x - radius * 0.3, y: center.y - radius * 0.35), startRadius: 0, endRadius: radius * 1.35))
            ctx.stroke(circle, with: .color(.white.opacity(dark ? 0.08 : 0.4)), lineWidth: 1)
        }
        let faces = layout.controls.filter { if case .face = $0.part { return true } else { return false } }
        if !faces.isEmpty {
            // The four face buttons sit in a cross-shaped recess moulded into the plastic, joining opposite buttons.
            let box = faces.reduce(CGRect.null) { $0.union($1.frame) }
            let button = faces.map(\.frame.width).max() ?? 30
            let half = button / 2 + 5, reach = box.width / 2 + 5
            let center = CGPoint(x: box.midX, y: box.midY)
            // Straight-sided arms with only slightly softened corners, as on the pad.
            recess(rounded(CGRect(x: center.x - half, y: center.y - reach, width: half * 2, height: reach * 2), 4)
                .union(rounded(CGRect(x: center.x - reach, y: center.y - half, width: reach * 2, height: half * 2), 4)))
        }
        for control in layout.controls {
            switch control.part {
            case .dpad:
                let f = control.frame, center = CGPoint(x: f.midX, y: f.midY)
                // The four keys sit in a broad cross-shaped recess whose arms run well past them, the little arrows
                // printed inside the ends.
                let half = f.width * 0.20, reach = f.width * 0.58
                let cross = rounded(CGRect(x: center.x - half, y: center.y - reach, width: half * 2, height: reach * 2), 6)
                    .union(rounded(CGRect(x: center.x - reach, y: center.y - half, width: reach * 2, height: half * 2), 6))
                recess(cross)
                // Small outlined arrows printed past the end of each arm.
                for i in 0..<4 {
                    var c = ctx
                    c.translateBy(x: center.x, y: center.y)
                    c.rotate(by: .degrees(Double(i) * 90))
                    let y = -reach + 7
                    var tri = Path()
                    tri.move(to: CGPoint(x: 0, y: y - 2.6)); tri.addLine(to: CGPoint(x: 3.6, y: y + 1.8)); tri.addLine(to: CGPoint(x: -3.6, y: y + 1.8))
                    tri.closeSubpath()
                    c.stroke(tri, with: .color(dark ? .white.opacity(0.4) : .black.opacity(0.32)), lineWidth: 0.9)
                }
            case .stick:
                recess(Path(ellipseIn: control.frame.insetBy(dx: -4, dy: -4)))
            default: break
            }
        }
    }

    /// The PSP's silver side trim showing round the black face, and the moulded rings round its d-pad and face buttons.
    private static func pspTrim(_ path: Path, in rect: CGRect, layout: ConsoleSkinLayout, _ ctx: GraphicsContext) {
        ctx.stroke(path, with: .linearGradient(Gradient(colors: [Color(white: 0.92), Color(white: 0.55), Color(white: 0.8)]),
                                               startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)), lineWidth: 2.4)
        func ring(_ r: CGRect) {
            let circle = Path(ellipseIn: r)
            ctx.stroke(circle.offsetBy(dx: 0, dy: 1), with: .color(.white.opacity(0.16)), lineWidth: 1.6)
            ctx.stroke(circle, with: .color(.black.opacity(0.85)), lineWidth: 2.2)
        }
        for control in layout.controls {
            if case .dpad = control.part { ring(control.frame.insetBy(dx: -6, dy: -6)) }
        }
        let faces = layout.controls.filter { if case .face = $0.part { return true } else { return false } }
        if faces.count == 4 {
            let box = faces.reduce(CGRect.null) { $0.union($1.frame) }
            let r = box.width / 2 - faces[0].frame.width / 2
            ring(CGRect(x: box.midX - r, y: box.midY - r, width: 2 * r, height: 2 * r))
        }
    }

    // MARK: - Housing outlines

    /// The landscape Game Boy Advance housing in layout coordinates, for parts that tuck behind its edge.
    static func advanceHousing(size: CGSize) -> Path {
        outline(.gba, in: ConsoleSkinLayout.advanceHousingRect(height: size.height), wide: true)
    }

    /// The NES pad's face: a charcoal plate, the pale frame holding the two rubber keys with a grey bar printed
    /// SELECT START in red above it, and in portrait the grey stripes above and below.
    private static func nesFace(layout: ConsoleSkinLayout, smoked: Bool, _ ctx: GraphicsContext) {
        let keys = layout.controls.filter { $0.group == .keys }
        let faces = layout.controls.filter { $0.group == .faces }
        guard let dpad = layout.controls.first(where: { $0.group == .dpad }), !keys.isEmpty else { return }
        let keyBox = keys.reduce(CGRect.null) { $0.union($1.frame) }
        func plate(_ r: CGRect) {
            let path = rounded(r, 6)
            ctx.fill(path.offsetBy(dx: 0, dy: 1), with: .color(.white.opacity(0.35)))
            ctx.fill(path, with: gradient([Color(hex: 0x333336).opacity(smoked ? 0.42 : 1), Color(hex: 0x262629).opacity(smoked ? 0.5 : 1)], in: r))
            ctx.fill(path, with: .color(.white.opacity(0.03)))
            innerShade(path, color: .black.opacity(0.5), radius: 2, offset: CGSize(width: 0, height: 2), ctx)
        }
        func bar(_ r: CGRect) {
            let path = rounded(r, 2.5)
            ctx.fill(path, with: gradient([Color(hex: 0xA6A6A8), Color(hex: 0x929295)], in: r))
            innerShade(path, color: .white.opacity(0.35), radius: 0.6, offset: CGSize(width: 0, height: 1), ctx)
            innerShade(path, color: .black.opacity(0.25), radius: 0.8, offset: CGSize(width: 0, height: -1), ctx)
        }
        if layout.wide {
            // Each flank plate stops well short of the screen's bezel and of the housing's edge, however wide the
            // screen grows (the open iPhone Duo).
            let edge = CGRect(origin: .zero, size: layout.size).insetBy(dx: 16, dy: 16)
            let bezel = (layout.window ?? .zero).insetBy(dx: -24, dy: 0)
            // Grow each plate evenly round its controls, as far as the nearer of the edge and the bezel allows,
            // so the controls stay centred on it.
            func centred(_ group: CGRect, margin: CGFloat, low: CGFloat, high: CGFloat) -> CGRect {
                let half = min(group.width / 2 + margin, group.midX - low, high - group.midX)
                return CGRect(x: group.midX - half, y: group.minY - 30, width: half * 2, height: group.height + 60).intersection(edge)
            }
            plate(centred(dpad.frame, margin: 30, low: edge.minX, high: bezel.minX))
            plate(centred(faces.reduce(keyBox) { $0.union($1.frame) }, margin: 26, low: bezel.maxX, high: edge.maxX))
        } else if layout.presentation == .pad {
            // The whole face of the pad under the picture is the charcoal plate, in a pale grey border.
            plate(layout.deck.insetBy(dx: 22, dy: 22))
        } else {
            let v = layout.vScale, sy = layout.deck.minY
            plate(CGRect(x: 16, y: sy + 56 * v, width: 358, height: 158 * v))
        }
        // The pale frame round the keys, with a shallow recess the rubber keys sit in.
        let frame = keyBox.insetBy(dx: -9, dy: -5)
        let framePath = rounded(frame, 3.5)
        ctx.fill(framePath.offsetBy(dx: 0, dy: 1.2), with: .color(.black.opacity(0.55)))
        ctx.fill(framePath, with: gradient([Color(hex: 0xE4E3DF), Color(hex: 0xC9C8C4)], in: frame))
        innerShade(framePath, color: .white.opacity(0.8), radius: 0.7, offset: CGSize(width: 0, height: 1.2), ctx)
        let well = rounded(frame.insetBy(dx: 5, dy: 4), 2.5)
        ctx.fill(well, with: .color(.black.opacity(0.10)))
        innerShade(well, color: .black.opacity(0.3), radius: 1.2, offset: CGSize(width: 0, height: 1.4), ctx)
        let label = CGRect(x: frame.minX, y: frame.minY - 6 - 15, width: frame.width, height: 15)
        bar(label)
        for key in keys {
            guard case .key(let k) = key.part else { continue }
            let word = Text(k.label.uppercased()).font(.system(size: 8.6, weight: .black)).tracking(0.8)
            ctx.draw(word.foregroundStyle(Color(hex: 0xD8392F)), at: CGPoint(x: key.frame.midX, y: label.midY))
        }
        if !layout.wide {
            for y in [label.minY - 20, label.minY - 40] { bar(CGRect(x: frame.minX, y: y, width: frame.width, height: 14)) }
            bar(CGRect(x: frame.minX, y: frame.maxY + 6, width: frame.width, height: 14))
        }
    }

    /// A bezel whose top corners round off enough to stay inside the shell's own rounded corners.
    private static func bezel(_ rect: CGRect, radius: CGFloat, inside holder: CGRect, corner: CGFloat, covering window: CGRect) -> Path {
        let ix = rect.minX - holder.minX, iy = rect.minY - holder.minY, margin: CGFloat = 3
        var top = radius
        if corner > radius {
            // Grow the bezel's corner until its arc clears the shell's arc by `margin`.
            for t in stride(from: CGFloat(0), through: corner, by: 0.5) {
                let r = corner - t
                if hypot(ix - t, iy - t) + r <= corner - margin || r <= radius { top = max(radius, r); break }
            }
        }
        // ...but never so far that the picture's square corners show past the glass: the corner point must stay
        // inside the bezel's arc, with a little black around it.
        // Keep at least 7 points of glass between the picture's corner and the bezel's rounded corner.
        let px = window.minX - rect.minX, py = window.minY - rect.minY
        var cover = top
        while cover > radius, hypot(cover - px, cover - py) > cover - 7 { cover -= 0.5 }
        top = max(radius, min(top, cover))
        return UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: radius, bottomTrailingRadius: radius,
                                      topTrailingRadius: top, style: .circular).path(in: rect)
    }

    private static func slabCorner(_ system: GameSystem, wide: Bool) -> CGFloat {
        switch system {
        case .nes: wide ? 20 : 18
        case .wii: 46
        case .wiiu, .nintendoSwitch: wide ? 56 : 42
        case .psp, .vita: wide ? 76 : 47
        case .nds, .n3ds: 21
        // Portrait housings keep a modest corner so the screen bezel below it keeps soft, even corners too.
        default: wide ? 48 : 28
        }
    }

    private static func outline(_ system: GameSystem, in rect: CGRect, wide: Bool) -> Path {
        var p = Path()
        func m(_ x: CGFloat, _ y: CGFloat) { p.move(to: CGPoint(x: x, y: y)) }
        func l(_ x: CGFloat, _ y: CGFloat) { p.addLine(to: CGPoint(x: x, y: y)) }
        func c(_ a: CGFloat, _ b: CGFloat, _ d: CGFloat, _ e: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            p.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: d, y: e))
        }
        switch system {
        case .gba where wide:
            // The AGB from the front: an almost level top edge over the display, rounding down at the corners where
            // the shoulder rockers sit behind it, straight sides and two full grips along the bottom.
            m(0.5, 0)
            c(0.604, 0, 0.664, 0.008, 0.722, 0.024); c(0.796, 0.037, 0.859, 0.059, 0.9005, 0.106)
            c(0.964, 0.165, 0.995, 0.239, 0.998, 0.319); l(1, 0.80)
            c(1, 0.918, 0.94, 0.979, 0.868, 0.984); c(0.76, 0.997, 0.604, 1, 0.5, 1)
            c(0.396, 1, 0.24, 0.997, 0.132, 0.984); c(0.06, 0.979, 0, 0.918, 0, 0.80)
            l(0.002, 0.319); c(0.005, 0.239, 0.036, 0.165, 0.0995, 0.106)
            c(0.141, 0.059, 0.204, 0.037, 0.278, 0.024); c(0.336, 0.008, 0.396, 0, 0.5, 0)
        case .gb where !wide, .gbc where !wide:
            m(0.075, 0); l(0.925, 0); c(0.976, 0, 1, 0.018, 1, 0.05)
            l(1, 0.86); c(1, 0.955, 0.865, 1, 0.77, 1); l(0.08, 1)
            c(0.027, 1, 0, 0.98, 0, 0.946); l(0, 0.049); c(0, 0.017, 0.026, 0, 0.075, 0)
        case .nes: return rounded(rect, wide ? 20 : 15)
        case .nds, .n3ds: return rounded(rect, 21)
        case .wiiu, .nintendoSwitch: return rounded(rect, wide ? 56 : 42)
        case .psp, .vita: return rounded(rect, wide ? 76 : 47)
        case .n64 where !wide:
            m(0.5, 0.13); c(0.28, 0.14, 0.27, 0.015, 0.14, 0.038); c(0.03, 0.05, 0, 0.16, 0.018, 0.35)
            c(0.04, 0.56, 0.032, 0.87, 0.122, 0.90); c(0.216, 0.93, 0.245, 0.63, 0.30, 0.59)
            c(0.405, 0.52, 0.396, 0.96, 0.473, 0.99); c(0.498, 1.003, 0.529, 1, 0.55, 0.97)
            c(0.611, 0.86, 0.612, 0.53, 0.70, 0.59); c(0.762, 0.64, 0.78, 0.93, 0.875, 0.90)
            c(0.964, 0.87, 0.966, 0.56, 0.983, 0.35); c(1, 0.16, 0.97, 0.05, 0.86, 0.038)
            c(0.73, 0.015, 0.72, 0.14, 0.5, 0.13)
        case .gamecube where !wide:
            m(0.5, 0.14); c(0.32, 0.14, 0.31, 0.04, 0.18, 0.04); c(0.06, 0.04, 0.018, 0.17, 0.018, 0.32)
            c(0.02, 0.56, -0.045, 0.89, 0.076, 0.95); c(0.165, 1, 0.205, 0.80, 0.29, 0.76)
            c(0.37, 0.76, 0.396, 0.71, 0.5, 0.71); c(0.604, 0.71, 0.63, 0.76, 0.71, 0.76)
            c(0.795, 0.80, 0.835, 1, 0.924, 0.95); c(1.045, 0.89, 0.98, 0.56, 0.982, 0.32)
            c(0.982, 0.17, 0.94, 0.04, 0.82, 0.04); c(0.69, 0.04, 0.68, 0.14, 0.5, 0.14)
        case .snes where !wide:
            m(0.5, 0.22); c(0.33, 0.22, 0.29, 0.036, 0.16, 0.04); c(-0.04, 0.054, -0.05, 0.74, 0.13, 0.84)
            c(0.30, 0.94, 0.33, 0.68, 0.5, 0.70); c(0.67, 0.68, 0.70, 0.94, 0.87, 0.84)
            c(1.05, 0.74, 1.04, 0.054, 0.84, 0.04); c(0.71, 0.036, 0.67, 0.22, 0.5, 0.22)
        case .genesis where !wide:
            m(0.5, 0.15); c(0.27, 0.15, 0.19, 0.01, 0.066, 0.23); c(-0.02, 0.38, -0.027, 0.80, 0.086, 0.89)
            c(0.20, 0.99, 0.29, 0.68, 0.50, 0.68); c(0.71, 0.68, 0.80, 0.99, 0.914, 0.89)
            c(1.027, 0.8, 1.02, 0.38, 0.934, 0.23); c(0.81, 0.01, 0.73, 0.15, 0.50, 0.15)
        case .wii:
            m(0.46, 0.01); c(0.80, -0.02, 0.99, 0.16, 0.99, 0.36); c(0.98, 0.60, 0.76, 0.96, 0.56, 1)
            c(0.34, 1.04, 0.12, 0.78, 0.04, 0.53); c(-0.05, 0.28, 0.07, 0.03, 0.46, 0.01)
        default:
            // A broad display bridge between the two curved grips of the landscape housing.
            let rise: CGFloat = [.n64, .ps1, .ps2, .gamecube, .genesis, .snes].contains(system) ? 0.13 : 0.23
            m(0.50, 0); c(0.33, 0, 0.29, -0.005, 0.22, 0.034)
            c(0.13, 0.075, 0.035, 0.013, 0.012, rise); c(-0.005, 0.32, -0.004, 0.73, 0.015, 0.84)
            c(0.029, 0.95, 0.13, 1.008, 0.23, 0.991); c(0.33, 0.975, 0.41, 1, 0.5, 1)
            c(0.59, 1, 0.67, 0.975, 0.77, 0.991); c(0.87, 1.008, 0.971, 0.95, 0.985, 0.84)
            c(1.004, 0.73, 1.005, 0.32, 0.988, rise); c(0.965, 0.013, 0.87, 0.075, 0.78, 0.034)
            c(0.71, -0.005, 0.67, 0, 0.50, 0)
        }
        p.closeSubpath()
        return p.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: rect.width, y: rect.height))
    }

    static func rounded(_ rect: CGRect, _ radius: CGFloat) -> Path {
        Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }

    private static func advanceLens(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0.5, y: 0))
        p.addQuadCurve(to: CGPoint(x: 0.91, y: 0.025), control: CGPoint(x: 0.74, y: 0))
        p.addQuadCurve(to: CGPoint(x: 0.98, y: 0.11), control: CGPoint(x: 0.97, y: 0.034))
        p.addQuadCurve(to: CGPoint(x: 0.99, y: 0.84), control: CGPoint(x: 1.012, y: 0.48))
        p.addQuadCurve(to: CGPoint(x: 0.91, y: 0.95), control: CGPoint(x: 0.986, y: 0.925))
        p.addQuadCurve(to: CGPoint(x: 0.09, y: 0.95), control: CGPoint(x: 0.50, y: 1.047))
        p.addQuadCurve(to: CGPoint(x: 0.01, y: 0.84), control: CGPoint(x: 0.014, y: 0.925))
        p.addQuadCurve(to: CGPoint(x: 0.02, y: 0.11), control: CGPoint(x: -0.012, y: 0.48))
        p.addQuadCurve(to: CGPoint(x: 0.09, y: 0.025), control: CGPoint(x: 0.03, y: 0.034))
        p.addQuadCurve(to: CGPoint(x: 0.5, y: 0), control: CGPoint(x: 0.26, y: 0))
        p.closeSubpath()
        return p.applying(CGAffineTransform(translationX: r.minX, y: r.minY).scaledBy(x: r.width, y: r.height))
    }

    // MARK: - Lighting primitives

    /// A mostly vertical ramp: the light comes from above, a little to the left.
    static func gradient(_ colors: [Color], in rect: CGRect) -> GraphicsContext.Shading {
        .linearGradient(Gradient(colors: colors), startPoint: CGPoint(x: rect.minX + rect.width * 0.18, y: rect.minY),
                        endPoint: CGPoint(x: rect.minX + rect.width * 0.48, y: rect.maxY))
    }

    /// Shade the inside of `path` where a copy shifted by `offset` doesn't cover it: an inner shadow or an inner highlight.
    /// An upward offset darkens lower edges; a downward one lights upper edges or shades the top of a hole.
    static func innerShade(_ path: Path, color: Color, radius: CGFloat, offset: CGSize = .zero, _ ctx: GraphicsContext) {
        var c = ctx
        c.clip(to: path)
        let reach = radius * 3 + abs(offset.width) + abs(offset.height) + 2
        var ring = Path(path.boundingRect.insetBy(dx: -reach, dy: -reach))
        ring.addPath(path.offsetBy(dx: offset.width, dy: offset.height))
        if radius > 0 { c.addFilter(.blur(radius: radius)) }
        c.fill(ring, with: .color(color), style: FillStyle(eoFill: true))
    }

    /// A line running `inset` points inside the outline, following its shape.
    private static func contour(_ path: Path, inset: CGFloat, width: CGFloat, color: Color, blur: CGFloat = 0, _ ctx: GraphicsContext) {
        ctx.drawLayer { layer in
            layer.clip(to: path)
            if blur > 0 { layer.addFilter(.blur(radius: blur)) }
            layer.stroke(path, with: .color(color), lineWidth: 2 * (inset + width / 2))
            layer.blendMode = .clear
            layer.stroke(path, with: .color(.black), lineWidth: 2 * (inset - width / 2))
        }
    }

    enum Finish { case matte, gloss, resin }

    /// One molded half of a housing: its body colour, the roll of its edges, its texture and, for clear plastic, what
    /// can be seen through it.
    private static func mold(_ path: Path, in rect: CGRect, colors: [Color], finish: Finish, layout: ConsoleSkinLayout,
                             seam: Bool = true, _ ctx: GraphicsContext) {
        let base = colors.first ?? .gray
        let deep = colors.last ?? .black
        let lum = base.luminance

        // The housing floats a few millimetres above whatever is behind it.
        var drop = ctx
        drop.addFilter(.shadow(color: .black.opacity(0.65), radius: 8, x: 0, y: 5))
        drop.fill(path, with: .color(deep))

        var inside = ctx
        inside.clip(to: path)
        if finish == .resin {
            resin(path, in: rect, colors: colors, layout: layout, inside)
        } else {
            inside.fill(path, with: .linearGradient(
                Gradient(stops: [.init(color: base, location: 0), .init(color: base.mix(with: deep, by: 0.45), location: 0.55),
                                 .init(color: deep, location: 1)]),
                startPoint: CGPoint(x: rect.minX + rect.width * 0.25, y: rect.minY),
                endPoint: CGPoint(x: rect.minX + rect.width * 0.45, y: rect.maxY)))
            // A broad, soft diffuse highlight on the upper face.
            var sheen = inside
            let w = rect.width, h = rect.height
            sheen.translateBy(x: rect.minX + w * 0.34, y: rect.minY + h * 0.16)
            sheen.scaleBy(x: 1, y: min(1, h / w) * 0.9)
            let reach = max(w, h) * 0.62
            sheen.fill(Path(ellipseIn: CGRect(x: -reach * 1.6, y: -reach * 1.6, width: reach * 3.2, height: reach * 3.2)),
                       with: .radialGradient(Gradient(colors: [.white.opacity(finish == .gloss ? (lum < 0.3 ? 0.09 : 0.30) : 0.14 + (1 - lum) * 0.05), .clear]),
                                             center: .zero, startRadius: 0, endRadius: reach))
            if finish == .gloss {
                // A sharp mirror reflection across the upper left, as on lacquered plastic.
                var band = Path()
                let x0 = rect.minX + rect.width * 0.10, x1 = x0 + rect.width * 0.16
                let lean = rect.height * 0.9
                band.move(to: CGPoint(x: x0, y: rect.minY)); band.addLine(to: CGPoint(x: x1, y: rect.minY))
                band.addLine(to: CGPoint(x: x1 - lean, y: rect.maxY)); band.addLine(to: CGPoint(x: x0 - lean, y: rect.maxY))
                band.closeSubpath()
                inside.fill(band, with: .linearGradient(Gradient(colors: [.white.opacity(lum < 0.3 ? 0.13 : 0.08), .white.opacity(0.02)]),
                                                        startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
            }
            // The Mega Drive pad and the Wii Remote are smooth satin plastic, with no grain.
            if finish == .matte, layout.system != .genesis, layout.system != .wii, let grain {
                // Fine spark-eroded texture: barely visible, but it stops the plastic reading as paint.
                inside.fill(path, with: .tiledImage(grain, scale: 1 / 3))
            }
        }

        // The edges roll away from the face, so they darken all round and most of all at the bottom.
        innerShade(path, color: .black.opacity(0.20 + lum * 0.08), radius: 7, ctx)
        innerShade(path, color: .black.opacity(0.30), radius: 5, offset: CGSize(width: 0, height: -6), ctx)
        // The upper edges face the light.
        innerShade(path, color: .white.opacity(finish == .resin ? 0.50 : 0.30 + lum * 0.16), radius: 2.6,
                   offset: CGSize(width: 0, height: 3.2), ctx)
        if seam && finish != .resin {
            // The parting line where the front and back halves meet, just where the edge starts to roll.
            contour(path, inset: 4.2, width: 1.0, color: .black.opacity(0.38 + (1 - lum) * 0.15), ctx)
            contour(path, inset: 5.1, width: 0.8, color: .white.opacity(0.10 + lum * 0.14), ctx)
        }
        // A crisp specular line along the very top of the silhouette.
        inside.stroke(path, with: .linearGradient(
            Gradient(stops: [.init(color: .white.opacity(finish == .matte ? 0.55 : 0.80), location: 0), .init(color: .white.opacity(0.06), location: 0.32),
                             .init(color: .clear, location: 0.6), .init(color: .black.opacity(0.35), location: 1)]),
            startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)), lineWidth: 1.6)
    }

    /// Fine moulded-plastic texture: single-pixel speckle on top of a softer mottle, both kept very faint.
    private static let grain: Image? = {
        let side = 96
        var rng = Noise(seed: 83)
        var coarse = [Double](repeating: 0, count: 12 * 12)
        for i in coarse.indices { coarse[i] = rng.unit() }
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                // Bilinear mottle that wraps at the tile edge.
                let fx = Double(x) / 8, fy = Double(y) / 8
                let x0 = Int(fx) % 12, y0 = Int(fy) % 12, x1 = (x0 + 1) % 12, y1 = (y0 + 1) % 12
                let tx = fx - floor(fx), ty = fy - floor(fy)
                let mottle = (coarse[y0 * 12 + x0] * (1 - tx) + coarse[y0 * 12 + x1] * tx) * (1 - ty)
                    + (coarse[y1 * 12 + x0] * (1 - tx) + coarse[y1 * 12 + x1] * tx) * ty
                let value = (rng.unit() - 0.5) * 0.9 + (mottle - 0.5) * 0.5
                let alpha = min(1, abs(value)) * 0.085
                let tone: Double = value > 0 ? 1 : 0
                let i = (y * side + x) * 4
                let a = UInt8(alpha * 255)
                let t = UInt8(tone * alpha * 255)
                bytes[i] = t; bytes[i + 1] = t; bytes[i + 2] = t; bytes[i + 3] = a
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return Image(decorative: cg, scale: 1)
    }()

    // MARK: - Clear plastic

    /// Translucent "crystal" plastic, lit from within: a vivid tint that glows brightest in the middle and deepens
    /// towards the thick rim, with the parts inside showing only as faint lighter outlines (the membrane under the
    /// d-pad, the frame round the face buttons, screw posts, ribs and component blocks).
    private static func resin(_ path: Path, in rect: CGRect, colors: [Color], layout: ConsoleSkinLayout, _ ctx: GraphicsContext) {
        let tint = colors.first ?? .purple
        let deep = colors.last ?? .black
        ctx.fill(path, with: .linearGradient(Gradient(colors: [tint.mix(with: .white, by: 0.10), tint, tint.mix(with: deep, by: 0.45)]),
                                             startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
        // Light gathers in the middle of the slab.
        var glow = ctx
        glow.translateBy(x: rect.midX, y: rect.midY)
        glow.scaleBy(x: 1, y: rect.height / max(rect.width, 1))
        let r = rect.width * 0.62
        glow.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r)),
                  with: .radialGradient(Gradient(colors: [.white.opacity(0.16), .white.opacity(0.04), .clear]), center: .zero, startRadius: 0, endRadius: r))

        let ghost = Color.white
        func outline(_ shape: Path, _ alpha: Double, width: CGFloat = 2.6) {
            ctx.stroke(shape, with: .color(ghost.opacity(alpha)), lineWidth: width)
        }
        let printed = layout.clearStamp ?? layout.stamp
        let stamp = CGRect(x: printed.x - 38, y: printed.y - 14, width: 76, height: 28)
        var spots = Spots(shell: path, taken: layout.controls.map { $0.frame.insetBy(dx: -12, dy: -12) }
            + (layout.window.map { [$0.insetBy(dx: -18, dy: -18)] } ?? []) + [stamp]
            // Keep the shortcut icons clear too, where they sit on the shell.
            + (layout.quickBar.map { [$0.insetBy(dx: -10, dy: -10)] } ?? []) + layout.sideQuickSlots)
        let mine = layout.controls.filter { rect.intersects($0.frame) }

        // The battery bay and board outline: big, soft rounded blocks low in the body.
        let bay = rect.insetBy(dx: rect.width * 0.12, dy: 0)
        let low = CGRect(x: bay.minX, y: rect.maxY - rect.height * 0.30, width: bay.width, height: rect.height * 0.24)
        outline(rounded(low, 18), 0.06, width: 2)
        outline(rounded(rect.insetBy(dx: 22, dy: 26), 20), 0.05, width: 2)

        // Membranes: a large disc under the d-pad or stick, a frame round the face buttons.
        // The Game Boy Color's shell is plain inside around its controls,
        // and the NES's controls sit on opaque plates, so no membranes show round them either.
        let plainFront = [.gb, .gbc, .nes, .genesis, .nds, .ps1, .ps2, .gamecube].contains(layout.system)
        // The discs under the d-pad and sticks shrink where two would meet, so each keeps a clear gap.
        let pads = plainFront ? [] : mine.filter { if case .dpad = $0.part { return true }; if case .stick = $0.part { return true }; return false }
        var radii = pads.map { $0.frame.width * 0.64 }
        for i in pads.indices {
            for j in pads.indices where j > i {
                let a = pads[i].frame, b = pads[j].frame
                let distance = hypot(a.midX - b.midX, a.midY - b.midY)
                let gap: CGFloat = 10
                if radii[i] + radii[j] + gap > distance {
                    let k = max(0, distance - gap) / (radii[i] + radii[j])
                    radii[i] = max(a.width * 0.5 + 3, radii[i] * k)
                    radii[j] = max(b.width * 0.5 + 3, radii[j] * k)
                }
            }
        }
        // Nor do they reach under the screen's bezel or past the shell's edge.
        let bezel = layout.window?.insetBy(dx: -14, dy: -14)
        var padDiscs: [(center: CGPoint, radius: CGFloat)] = []
        for (control, wanted) in zip(pads, radii) {
            let c = CGPoint(x: control.frame.midX, y: control.frame.midY)
            var radius = wanted
            if let bezel, !bezel.contains(c) {
                let dx = max(bezel.minX - c.x, 0, c.x - bezel.maxX), dy = max(bezel.minY - c.y, 0, c.y - bezel.maxY)
                radius = min(radius, hypot(dx, dy) - 16)
            }
            radius = min(radius, c.x - rect.minX - 12, rect.maxX - c.x - 12, c.y - rect.minY - 12, rect.maxY - c.y - 12)
            radius = max(control.frame.width * 0.5 + 3, radius)
            padDiscs.append((c, radius))
            let disc = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
            ctx.fill(Path(ellipseIn: disc), with: .color(ghost.opacity(0.05)))
            outline(Path(ellipseIn: disc), 0.13, width: 3)
        }
        let faces = mine.filter { if case .face = $0.part { return true } else { return false } }
        // The frame only follows four buttons set out as a diamond: two above each other and two side by side about
        // the same centre. Any other arrangement (the Wii's C, Z, B and A; the N64's A, B and C buttons) puts a round
        // membrane under each button instead, so no shapeless outline wraps them.
        // The Wii and Wii U always take a membrane per button: their big, widely spaced buttons would need a frame so
        // large it reaches under the screen's bezel.
        let diamond: Bool = {
            guard faces.count == 4, layout.system != .wii, layout.system != .wiiu else { return false }
            let xs = faces.map(\.frame.midX), ys = faces.map(\.frame.midY)
            let cx = xs.reduce(0, +) / 4, cy = ys.reduce(0, +) / 4
            let column = faces.filter { abs($0.frame.midX - cx) < 4 }, row = faces.filter { abs($0.frame.midY - cy) < 4 }
            return column.count == 2 && row.count == 2
        }()
        if faces.count >= 3 && !plainFront && !diamond {
            for face in faces {
                // Each button's ring gives way to the discs under the sticks and the cross, keeping a small gap, but
                // stays a little wider than the button.
                let c = CGPoint(x: face.frame.midX, y: face.frame.midY)
                var radius = face.frame.width * 0.7
                for pad in padDiscs { radius = min(radius, hypot(c.x - pad.center.x, c.y - pad.center.y) - pad.radius - 6) }
                radius = max(face.frame.width * 0.5 + 3, radius)
                let disc = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
                ctx.fill(Path(ellipseIn: disc), with: .color(ghost.opacity(0.04)))
                outline(Path(ellipseIn: disc), 0.11, width: 2.6)
            }
        } else if faces.count >= 3 && !plainFront {
            let box = faces.reduce(CGRect.null) { $0.union($1.frame) }
            var frame = ctx
            frame.translateBy(x: box.midX, y: box.midY)
            frame.rotate(by: .degrees(45))
            let side = max(box.width, box.height) * 0.80
            let square = rounded(CGRect(x: -side / 2, y: -side / 2, width: side, height: side), side * 0.30)
            frame.fill(square, with: .color(ghost.opacity(0.04)))
            frame.stroke(square, with: .color(ghost.opacity(0.11)), lineWidth: 3)
        } else if faces.count == 2 && !plainFront {
            var line = Path()
            line.move(to: CGPoint(x: faces[0].frame.midX, y: faces[0].frame.midY))
            line.addLine(to: CGPoint(x: faces[1].frame.midX, y: faces[1].frame.midY))
            let capsule = line.strokedPath(StrokeStyle(lineWidth: faces[0].frame.width + 30, lineCap: .round))
            ctx.fill(capsule, with: .color(ghost.opacity(0.04)))
            outline(capsule, 0.11, width: 3)
        }
        // Each button sits on a soft ring of membrane (not on the Genesis, whose keys are tilted in their own slots).
        for control in mine where ![.genesis, .ps1, .ps2, .gamecube].contains(layout.system) {
            switch control.part {
            case .face, .key, .menu:
                let ring = control.frame.insetBy(dx: -6, dy: -6)
                outline(rounded(ring, min(ring.width, ring.height) / 2), 0.09, width: 2)
            default: break
            }
        }

        // Screw posts, seen end-on as pale rings.
        let fractions: [(CGFloat, CGFloat)] = [(0.08, 0.92), (0.92, 0.92), (0.5, 0.95), (0.08, 0.10), (0.92, 0.10), (0.36, 0.62), (0.64, 0.62), (0.5, 0.35)]
        var bosses = 0
        for (fx, fy) in fractions where bosses < 6 {
            let center = CGPoint(x: rect.minX + fx * rect.width, y: rect.minY + fy * rect.height)
            for step in 0..<8 {
                let t = CGFloat(step) * 0.05
                let p = CGPoint(x: center.x + (rect.midX - center.x) * t, y: center.y + (rect.midY - center.y) * t)
                let ring = CGRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20)
                if spots.claim(ring, margin: 6) {
                    ctx.stroke(Path(ellipseIn: ring.insetBy(dx: 2.5, dy: 2.5)), with: .color(ghost.opacity(0.17)), lineWidth: 4.5)
                    ctx.fill(Path(ellipseIn: ring.insetBy(dx: 7.5, dy: 7.5)), with: .color(deep.opacity(0.25)))
                    bosses += 1
                    break
                }
            }
        }
        // A few small component blocks and status lights where there is room.
        var rng = Noise(seed: UInt32(truncatingIfNeeded: Int(rect.minX * 7 + rect.minY * 13 + rect.width)))
        var blocks = 0
        for _ in 0..<80 where blocks < 5 {
            let size = rng.unit() > 0.5 ? CGSize(width: 30, height: 16) : CGSize(width: 18, height: 26)
            let block = CGRect(x: rect.minX + 14 + rng.unit() * (rect.width - 28 - size.width),
                               y: rect.minY + 14 + rng.unit() * (rect.height - 28 - size.height), width: size.width, height: size.height)
            guard spots.claim(block, margin: 5) else { continue }
            ctx.fill(rounded(block, 4), with: .color(deep.opacity(0.18)))
            outline(rounded(block, 4), 0.08, width: 1.5)
            blocks += 1
        }
        for _ in 0..<60 {
            let lights = CGRect(x: rect.minX + 14 + rng.unit() * (rect.width - 40), y: rect.minY + 14 + rng.unit() * (rect.height - 50), width: 12, height: 26)
            guard spots.claim(lights, margin: 4) else { continue }
            for i in 0..<3 {
                let pill = rounded(CGRect(x: lights.minX, y: lights.minY + CGFloat(i) * 9, width: 12, height: 6), 3)
                ctx.stroke(pill, with: .color(ghost.opacity(0.16)), lineWidth: 1.5)
            }
            break
        }

        // The inner wall of the back half, following the outline.
        contour(path, inset: 10, width: 2.4, color: ghost.opacity(0.10), blur: 0.5, ctx)
        // The thick rim is deeper and more saturated than the face, with light caught just inside it.
        innerShade(path, color: deep.opacity(0.85), radius: 7, ctx)
        contour(path, inset: 4.5, width: 1.2, color: tint.mix(with: .white, by: 0.55).opacity(0.55), blur: 0.6, ctx)
        // Gloss: one soft diagonal reflection across the upper left.
        var band = Path()
        let x0 = rect.minX + rect.width * 0.04, x1 = x0 + rect.width * 0.22
        let lean = rect.height * 0.5
        band.move(to: CGPoint(x: x0, y: rect.minY)); band.addLine(to: CGPoint(x: x1, y: rect.minY))
        band.addLine(to: CGPoint(x: x1 - lean, y: rect.maxY)); band.addLine(to: CGPoint(x: x0 - lean, y: rect.maxY))
        band.closeSubpath()
        ctx.fill(band, with: .linearGradient(Gradient(colors: [.white.opacity(0.10), .white.opacity(0.02), .clear]),
                                             startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
    }

    /// A moulded screw post seen end-on through the plastic, with the screw head inside it.
    private static func boss(_ r: CGRect, deep: Color, _ ctx: GraphicsContext) {
        let tube = Path(ellipseIn: r)
        ctx.fill(tube, with: .color(deep.opacity(0.30)))
        ctx.stroke(tube, with: gradient([deep.opacity(0.95), deep.mix(with: .white, by: 0.35).opacity(0.9)], in: r), lineWidth: 2.6)
        let head = r.insetBy(dx: 3.6, dy: 3.6)
        ctx.fill(Path(ellipseIn: head), with: .radialGradient(
            Gradient(colors: [Color(white: 0.92), Color(white: 0.62), Color(white: 0.38)]),
            center: CGPoint(x: head.minX + head.width * 0.35, y: head.minY + head.height * 0.3), startRadius: 0, endRadius: head.width * 0.75))
        var slot = Path()
        slot.move(to: CGPoint(x: head.midX - 2.3, y: head.midY)); slot.addLine(to: CGPoint(x: head.midX + 2.3, y: head.midY))
        slot.move(to: CGPoint(x: head.midX, y: head.midY - 2.3)); slot.addLine(to: CGPoint(x: head.midX, y: head.midY + 2.3))
        ctx.stroke(slot, with: .color(.black.opacity(0.55)), lineWidth: 1.1)
    }

    // MARK: - Fixtures

    /// The display: a recessed glass lens with the live picture behind it.
    /// The bezels round two screens, deeper along the bottom edge for the system name.
    private static func dualLens(_ screens: [CGRect], window: CGRect, extra: CGFloat = 0) -> Path {
        var lens = Path()
        let bottom = screens.map(\.maxY).max() ?? window.maxY
        for screen in screens {
            var frame = screen.insetBy(dx: -9, dy: -9)
            if abs(screen.maxY - bottom) < 1 { frame.size.height += 11 + extra }
            lens = lens.isEmpty ? rounded(frame, 12) : lens.union(rounded(frame, 12))
        }
        return lens
    }

    /// The DS Lite's top edge as the strip shows it: one smooth bar in the shell's plastic, split into L and R at its
    /// ends, with the microphone mark and the power lights printed on it.
    private static func dsTopBar(in body: CGRect, colors: [Color], _ ctx: GraphicsContext) {
        let base = colors.first ?? .gray, deep = colors.last ?? .black
        let bar = CGRect(x: body.minX, y: body.minY, width: body.width, height: 36)
        let shape = UnevenRoundedRectangle(topLeadingRadius: 30, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 30,
                                           style: .continuous).path(in: bar)
        var shadow = ctx
        shadow.addFilter(.blur(radius: 3))
        shadow.fill(Path(CGRect(x: bar.minX, y: bar.maxY - 2, width: bar.width, height: 5)), with: .color(.black.opacity(0.28)))
        ctx.fill(shape, with: .linearGradient(Gradient(stops: [
            .init(color: base.mix(with: .white, by: 0.45), location: 0), .init(color: base.mix(with: .white, by: 0.12), location: 0.35),
            .init(color: base, location: 0.7), .init(color: deep.mix(with: .black, by: 0.1), location: 1)]),
            startPoint: CGPoint(x: 0, y: bar.minY), endPoint: CGPoint(x: 0, y: bar.maxY)))
        ctx.stroke(Path(CGRect(x: bar.minX, y: bar.maxY - 0.5, width: bar.width, height: 0.5)), with: .color(.black.opacity(0.22)), lineWidth: 1)
        let ink = base.luminance > 0.5 ? Color.black.opacity(0.45) : Color.white.opacity(0.5)
        // The seams where L and R meet the middle of the bar.
        for x: CGFloat in [bar.minX + 140, bar.maxX - 140] {
            ctx.fill(Path(CGRect(x: x - 0.6, y: bar.minY + 3, width: 1.2, height: bar.height - 3)), with: .color(.black.opacity(0.32)))
            ctx.fill(Path(CGRect(x: x + 0.6, y: bar.minY + 3, width: 1, height: bar.height - 3)), with: .color(.white.opacity(0.35)))
        }
        // The microphone: a small dark slot with its name beside it.
        let mid = bar.minY + bar.height / 2
        ctx.fill(rounded(CGRect(x: bar.midX - 22, y: mid - 5, width: 2.6, height: 10), 1.3), with: .color(.black.opacity(0.85)))
        ctx.draw(Text("MIC.").font(.system(size: 7.5, weight: .medium)).foregroundStyle(ink), at: CGPoint(x: bar.midX - 4, y: mid))
        // The power and charge lights.
        for (i, color) in [Color(hex: 0x37D35A), Color(hex: 0x37D35A).opacity(0.35)].enumerated() {
            let lamp = rounded(CGRect(x: bar.maxX - 182 + CGFloat(i) * 7, y: mid - 6, width: 3.2, height: 12), 1.6)
            ctx.fill(lamp, with: .color(color))
        }
    }

    /// Where each shortcut sits in the strip under the picture: evenly spread, no further apart than a thumb's reach.
    static func quickSlots(_ count: Int, in bar: CGRect) -> [CGRect] {
        guard count > 0 else { return [] }
        let step = min(bar.width / CGFloat(count), bar.height >= 40 ? 110 : 66)
        let start = bar.midX - step * CGFloat(count) / 2
        return (0..<count).map { CGRect(x: start + CGFloat($0) * step, y: bar.minY, width: step, height: bar.height) }
    }

    /// The shortcut icons printed in the bezel under the picture (or on the black above a pad).
    private static func quickIcons(_ actions: [QuickAction], in bar: CGRect, onPad: Bool, ink: Color? = nil, _ ctx: GraphicsContext) {
        for (action, slot) in zip(actions, quickSlots(actions.count, in: bar)) where action != .none {
            quickIcon(action, in: slot, side: min(bar.height * 0.65, bar.height >= 40 ? 31 : 17), onPad: onPad, ink: ink, ctx)
        }
    }

    private static func quickIcon(_ action: QuickAction, in slot: CGRect, side: CGFloat, onPad: Bool, ink: Color?, _ ctx: GraphicsContext) {
        do {
            var glyph = ctx.resolve(Image(systemName: action.symbol))
            let box = CGRect(x: slot.midX - side / 2, y: slot.midY - side / 2, width: side, height: side)
            if let ink {
                // Moulded in the shell: lit along the top, a soft shadow underneath.
                var shade = ctx
                shade.addFilter(.blur(radius: 0.6))
                glyph.shading = .color(.black.opacity(0.4))
                shade.draw(glyph, in: box.offsetBy(dx: 0, dy: 1.1))
                glyph.shading = .color(.white.opacity(0.55))
                ctx.draw(glyph, in: box.offsetBy(dx: 0, dy: -0.8))
                glyph.shading = .color(ink)
            } else {
                glyph.shading = .color(.white.opacity(onPad ? 0.7 : 0.78))
            }
            ctx.draw(glyph, in: box)
        }
    }

    /// The parts of the display area no screen covers: the foreground shell is drawn only there.
    static func screenGaps(_ layout: ConsoleSkinLayout) -> Path? {
        guard let window = layout.window, layout.screens.count == 2 else { return nil }
        var path = Path(window)
        for screen in layout.screens { path = path.subtracting(Path(screen.insetBy(dx: -0.5, dy: -0.5))) }
        return path
    }

    private static func glass(_ lens: Path, in surround: CGRect, openings: [CGRect], tone: UInt32, raisedRim: Bool,
                              freeStanding: Bool, _ ctx: GraphicsContext) {
        // The lens sits in a shallow pocket, so the shell darkens around it.
        var pocket = ctx
        pocket.addFilter(.blur(radius: 2.4))
        pocket.stroke(lens, with: .color(.black.opacity(0.55)), lineWidth: freeStanding ? 4 : 5)
        if raisedRim {
            ctx.stroke(lens, with: gradient([.black.opacity(0.55), .white.opacity(0.55)], in: surround), lineWidth: 8)
        }
        let top = Color(hex: tone)
        ctx.fill(lens, with: .linearGradient(Gradient(colors: [top, top.mix(with: .black, by: 0.55), top.mix(with: .black, by: 0.42)]),
                                             startPoint: CGPoint(x: surround.midX, y: surround.minY), endPoint: CGPoint(x: surround.midX, y: surround.maxY)))
        // Polished bevel round the glass.
        innerShade(lens, color: .white.opacity(0.32), radius: 0.8, offset: CGSize(width: 0, height: 1.4), ctx)
        innerShade(lens, color: .black.opacity(0.45), radius: 1.2, offset: CGSize(width: 0, height: -1.4), ctx)
        ctx.stroke(lens, with: .color(.black.opacity(0.75)), lineWidth: 1)
        // A soft reflection across the upper left of the glass.
        var sheen = ctx
        sheen.clip(to: lens)
        var band = Path()
        band.move(to: CGPoint(x: surround.minX, y: surround.minY))
        band.addLine(to: CGPoint(x: surround.minX + surround.width * 0.42, y: surround.minY))
        band.addLine(to: CGPoint(x: surround.minX, y: surround.minY + surround.height * 0.62))
        band.closeSubpath()
        sheen.fill(band, with: .linearGradient(Gradient(colors: [.white.opacity(0.10), .white.opacity(0.0)]),
                                               startPoint: CGPoint(x: surround.minX, y: surround.minY),
                                               endPoint: CGPoint(x: surround.minX + surround.width * 0.24, y: surround.minY + surround.height * 0.34)))
        // The openings the picture shows through.
        for window in openings {
            let opening = rounded(window.insetBy(dx: -1.5, dy: -1.5), 2)
            ctx.fill(opening, with: .color(.black))
            ctx.stroke(opening.offsetBy(dx: 0, dy: 0.6), with: .color(.white.opacity(0.07)), lineWidth: 0.8)
        }
    }

    private static func speaker(at point: CGPoint, _ c: GraphicsContext) {
        let r = CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48)
        // The cone and magnet behind the grille.
        c.fill(Path(ellipseIn: r), with: .radialGradient(Gradient(colors: [Color(white: 0.78).opacity(0.9), Color(white: 0.42).opacity(0.75), .black.opacity(0.45)]),
                                                         center: CGPoint(x: r.midX - 5, y: r.midY - 6), startRadius: 0, endRadius: 26))
        c.stroke(Path(ellipseIn: r), with: gradient([.black.opacity(0.45), .white.opacity(0.35)], in: r), lineWidth: 2)
        for ring in 0..<3 {
            let radius = CGFloat(6 + ring * 5)
            let count = 7 + ring * 6
            for index in 0..<count {
                let angle = 2 * Double.pi * Double(index) / Double(count)
                let hole = CGRect(x: point.x + cos(angle) * radius - 1.7, y: point.y + sin(angle) * radius - 1.7, width: 3.4, height: 3.4)
                c.fill(Path(ellipseIn: hole.offsetBy(dx: 0, dy: 0.9)), with: .color(.white.opacity(0.38)))
                c.fill(Path(ellipseIn: hole), with: .color(.black.opacity(0.62)))
            }
        }
    }

    /// The DS and SP hinge: three barrels across the fold, the lid's long one between the base's two knuckles,
    /// each a lit cylinder that shades the plastic on both sides of it.
    private static func hinge(lid: CGRect?, deck: CGRect, colors: [Color], clear: Bool, _ ctx: GraphicsContext) {
        let base = colors.first ?? .gray
        let deep = colors.last ?? .black
        let height: CGFloat = 22
        let cy = lid == nil ? deck.minY + height / 2 - 2 : deck.minY - 1
        let span = CGRect(x: deck.minX + 6, y: cy - height / 2, width: deck.width - 12, height: height)
        // Contact shadows on the base below and, more faintly, on the lid above.
        var shadow = ctx
        shadow.addFilter(.blur(radius: 4))
        shadow.fill(rounded(span.offsetBy(dx: 0, dy: 5), height / 2), with: .color(.black.opacity(0.55)))
        // The slot the barrels turn in.
        ctx.fill(rounded(span.insetBy(dx: 2, dy: 1), height / 2), with: .color(.black.opacity(0.7)))
        let knuckle = span.width * 0.17
        let gap: CGFloat = 3
        let segments = [
            CGRect(x: span.minX, y: span.minY, width: knuckle, height: height),
            CGRect(x: span.minX + knuckle + gap, y: span.minY + 1, width: span.width - 2 * (knuckle + gap), height: height - 2),
            CGRect(x: span.maxX - knuckle, y: span.minY, width: knuckle, height: height),
        ]
        for (index, segment) in segments.enumerated() {
            let shape = rounded(segment, segment.height / 2)
            let body = index == 1 ? base.mix(with: deep, by: 0.25) : base
            ctx.fill(shape, with: .linearGradient(
                Gradient(stops: [
                    .init(color: deep.mix(with: .black, by: 0.5), location: 0),
                    .init(color: body.mix(with: .white, by: 0.55), location: 0.26),
                    .init(color: body, location: 0.46),
                    .init(color: deep.mix(with: .black, by: 0.18), location: 0.78),
                    .init(color: deep.mix(with: .black, by: 0.62), location: 1),
                ]),
                startPoint: CGPoint(x: segment.midX, y: segment.minY), endPoint: CGPoint(x: segment.midX, y: segment.maxY)))
            if clear, index == 1 {
                // The flat cable to the upper screen runs through the middle barrel.
                let ribbon = CGRect(x: segment.midX - 34, y: segment.minY + 3, width: 68, height: segment.height - 6)
                ctx.fill(Path(ribbon), with: .color(Color(hex: 0xD08A2E).opacity(0.40)))
                for i in 0..<10 {
                    let x = ribbon.minX + 4 + CGFloat(i) * 6.6
                    ctx.fill(Path(CGRect(x: x, y: ribbon.minY, width: 1.4, height: ribbon.height)), with: .color(Color(hex: 0xF2D08A).opacity(0.45)))
                }
            }
            // The rounded ends are lit on their upper left.
            var rim = ctx
            rim.clip(to: shape)
            rim.stroke(shape, with: .linearGradient(Gradient(colors: [.white.opacity(0.45), .clear, .black.opacity(0.45)]),
                                                    startPoint: CGPoint(x: segment.minX, y: segment.minY),
                                                    endPoint: CGPoint(x: segment.maxX, y: segment.maxY)), lineWidth: 1.4)
            ctx.stroke(shape, with: .color(.black.opacity(0.45)), lineWidth: 0.7)
        }
    }

    /// The DMG's speaker: six long slots leaning to the right, their row stepping up towards the corner.
    private static func gbSpeaker(at point: CGPoint, scale: CGFloat, _ context: GraphicsContext) {
        var c = context
        c.translateBy(x: point.x, y: point.y)
        c.scaleBy(x: scale, y: scale)
        for i in 0..<6 {
            var slotContext = c
            slotContext.translateBy(x: CGFloat(i - 3) * 13 + 6, y: -CGFloat(i) * 4 + 10)
            slotContext.rotate(by: .degrees(28))
            let slot = rounded(CGRect(x: -3.2, y: -22, width: 6.4, height: 44), 3.2)
            slotContext.fill(slot.offsetBy(dx: 0, dy: 1.1), with: .color(.white.opacity(0.4)))
            slotContext.fill(slot, with: .color(.black.opacity(0.7)))
            innerShade(slot, color: .black.opacity(0.6), radius: 1, offset: CGSize(width: 0, height: 1.5), slotContext)
        }
    }

    /// A slim raised frame in the shell's plastic round a screen: a soft shadow outside, a lit top edge, a shaded
    /// lower one, and a fine dark line where the glass meets it.
    private static func shellFrame(around window: CGRect, colors: [Color], clear: Bool, _ ctx: GraphicsContext) {
        let base = colors.first ?? .gray, deep = colors.last ?? .black
        let frame = window.insetBy(dx: -9, dy: -9)
        let path = rounded(frame, 9)
        var shadow = ctx
        shadow.addFilter(.blur(radius: 3))
        shadow.fill(path.offsetBy(dx: 0, dy: 2.5), with: .color(.black.opacity(clear ? 0.25 : 0.32)))
        ctx.fill(path, with: .linearGradient(Gradient(colors: [base.mix(with: .white, by: 0.22), base.mix(with: deep, by: 0.25)]),
                                             startPoint: CGPoint(x: frame.midX, y: frame.minY), endPoint: CGPoint(x: frame.midX, y: frame.maxY)))
        innerShade(path, color: .white.opacity(0.6), radius: 0.8, offset: CGSize(width: 0, height: 1.2), ctx)
        innerShade(path, color: .black.opacity(0.18), radius: 1, offset: CGSize(width: 0, height: -1.2), ctx)
        ctx.stroke(path, with: .color(.black.opacity(0.18)), lineWidth: 0.6)
        // The glass's own edge, dark and thin.
        let glass = rounded(window.insetBy(dx: -1.6, dy: -1.6), 2)
        ctx.fill(glass, with: .color(Color(hex: 0x1C1D22)))
        ctx.stroke(glass, with: .color(.white.opacity(0.25)), lineWidth: 0.5)
    }

    /// The DS Lite's speakers: two rows of three round holes.
    private static func speakerDots(at center: CGPoint, _ context: GraphicsContext) {
        for row in 0..<2 {
            for column in 0..<3 {
                let p = CGPoint(x: center.x + (CGFloat(column) - 1) * 20, y: center.y + (CGFloat(row) - 0.5) * 18)
                let hole = Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
                context.fill(hole.offsetBy(dx: 0, dy: 0.9), with: .color(.white.opacity(0.25)))
                context.fill(hole, with: .color(.black.opacity(0.75)))
            }
        }
    }

    private static func dotGrille(at center: CGPoint, _ context: GraphicsContext) {
        let step: CGFloat = 10
        for row in 0..<4 {
            for column in 0..<4 {
                let p = CGPoint(x: center.x + (CGFloat(column) - 1.5) * step, y: center.y + (CGFloat(row) - 1.5) * step)
                let hole = Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
                context.fill(hole.offsetBy(dx: 0, dy: 0.8), with: .color(.white.opacity(0.22)))
                context.fill(hole, with: .color(.black.opacity(0.55)))
            }
        }
    }

    private static func vents(at point: CGPoint, width: CGFloat = 36, _ context: GraphicsContext) {
        var c = context
        c.translateBy(x: point.x, y: point.y)
        c.rotate(by: .degrees(-22))
        for i in 0..<5 {
            let slot = rounded(CGRect(x: -width / 2, y: CGFloat(i - 2) * 5, width: width, height: 2.8), 1.4)
            c.fill(slot.offsetBy(dx: 0, dy: 0.9), with: .color(.white.opacity(0.30)))
            c.fill(slot, with: .color(.black.opacity(0.62)))
            innerShade(slot, color: .black.opacity(0.5), radius: 0.5, offset: CGSize(width: 0, height: 1), c)
        }
    }

    private static func grille(at point: CGPoint, rows: Int, _ context: GraphicsContext) {
        for row in 0..<rows {
            for col in 0..<4 {
                let dot = CGRect(x: point.x + CGFloat(col) * 4 - 7, y: point.y + CGFloat(row) * 4 - CGFloat(rows) * 2, width: 2.2, height: 2.2)
                context.fill(Path(ellipseIn: dot.offsetBy(dx: 0, dy: 0.7)), with: .color(.white.opacity(0.38)))
                context.fill(Path(ellipseIn: dot), with: .color(.black.opacity(0.62)))
            }
        }
    }

    private static func lamp(at p: CGPoint, color: Color, _ context: GraphicsContext) {
        let rect = CGRect(x: p.x - 3.5, y: p.y - 2, width: 7, height: 4)
        var glow = context
        glow.addFilter(.blur(radius: 3))
        glow.fill(rounded(rect.insetBy(dx: -1, dy: -1), 3), with: .color(color.opacity(0.55)))
        context.fill(rounded(rect.insetBy(dx: -1.2, dy: -1.2), 2.5), with: .color(.black.opacity(0.8)))
        context.fill(rounded(rect, 1.6), with: gradient([color.mix(with: .white, by: 0.45), color], in: rect))
    }
}

/// Places internal parts without overlapping each other, the controls or the display.
private struct Spots {
    let shell: Path
    var taken: [CGRect]

    mutating func claim(_ rect: CGRect, margin: CGFloat) -> Bool {
        let outer = rect.insetBy(dx: -margin, dy: -margin)
        let corners = [CGPoint(x: outer.minX, y: outer.minY), CGPoint(x: outer.maxX, y: outer.minY),
                       CGPoint(x: outer.minX, y: outer.maxY), CGPoint(x: outer.maxX, y: outer.maxY)]
        guard corners.allSatisfy({ shell.contains($0) }), !taken.contains(where: { $0.intersects(outer) }) else { return false }
        taken.append(rect)
        return true
    }
}

/// Repeatable pseudo-random numbers, so a skin draws the same way every time.
private struct Noise {
    var state: UInt32
    init(seed: UInt32) { state = seed &* 2654435761 | 1 }
    mutating func unit() -> CGFloat {
        state = state &* 1664525 &+ 1013904223
        return CGFloat(state >> 8) / CGFloat(1 << 24)
    }
}

extension Color {
    /// Perceived brightness from 0 (black) to 1 (white).
    var luminance: CGFloat {
        let c = resolve(in: EnvironmentValues())
        return CGFloat(0.299 * c.red + 0.587 * c.green + 0.114 * c.blue)
    }
}
