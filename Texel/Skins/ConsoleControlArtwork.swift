import SwiftUI

/// Each moving cap is drawn separately from its fixed socket.
enum ConsoleControlArtwork {
    /// Full-screen controls are clear glass over the picture: no colour of their own, only light and shadow, so they
    /// read on bright and dark scenes alike.
    static func overlayCap(
        _ control: ConsoleSkinLayout.Control,
        rect: CGRect,
        in c: GraphicsContext,
        pressed: Bool,
        tint: Color? = nil,
        labelOverride: String? = nil,
        corners: TouchLayout.CornerMask? = nil,
        cornerRadius: CGFloat? = nil,
        system: GameSystem? = nil
    ) {
        let r = rect.insetBy(dx: pressed ? 2 : 1, dy: pressed ? 2 : 1)
        if system == .gamecube, case .face(let face) = control.part, face.label == "X" || face.label == "Y", corners == nil {
            // GameCube X and Y are beans curving round A; the letter stays upright.
            let bean = cubeBean(face.label, frame: rect)
            glass(bean, in: bean.boundingRect, pressed: pressed, tint: tint, c)
            var text = c
            text.addFilter(.shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 0.5))
            legend(face.label, size: min(17, r.height * 0.42), ink: .white.opacity(pressed ? 1 : 0.92), at: CGPoint(x: r.midX, y: r.midY), emboss: false, text)
            return
        }
        let shape: Path
        if let corners {
            shape = corners.path(in: r, normalizedRadius: cornerRadius ?? 0.35)
        } else {
            shape = ConsoleShellArtwork.rounded(r, min(r.height, r.width) / 2)
        }
        glass(shape, in: r, pressed: pressed, tint: tint, c)
        let ink = Color.white.opacity(pressed ? 1 : 0.92)
        var text = c
        text.addFilter(.shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 0.5))
        let trimmedOverride = labelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom = trimmedOverride, !custom.isEmpty {
            let size = custom.count > 2 ? min(11, max(7.5, (r.width - 10) / (CGFloat(custom.count) * 0.68))) : min(19, r.height * 0.42)
            legend(custom, size: size, ink: ink, at: CGPoint(x: r.midX, y: r.midY), emboss: false, text)
        } else if case .face(let face) = control.part, let symbol = face.symbol {
            var glyph = text.resolve(Image(systemName: symbol))
            glyph.shading = .color(ink)
            let d = r.height * 0.42
            text.draw(glyph, in: CGRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d))
        } else {
            if control.group == nil && (system == .wii || system == .wiiu) {
                // The Wii's MENU is the Remote's HOME button: a house.
                houseGlyph(in: r.insetBy(dx: r.width * 0.12, dy: r.height * 0.12), ink: ink, text)
                return
            }
            let title = control.group == nil ? "MENU" : control.id.uppercased()
            if system == .n64 && title.count == 1 {
                // The N64's letters: tall, narrow and heavy, as on the pad.
                let word = Text(title).font(.system(size: min(24, r.height * 0.56), weight: .black).width(.compressed))
                text.draw(word.foregroundStyle(ink), at: CGPoint(x: r.midX, y: r.midY))
                return
            }
            // Words shrink to sit inside their pill with a margin either side.
            let size = title.count > 2 ? min(10, (r.width - 12) / (CGFloat(title.count) * 0.74)) : min(19, r.height * 0.42)
            legend(title, size: size, ink: ink, at: CGPoint(x: r.midX, y: r.midY), emboss: false, text)
        }
    }

    static func customOverlayButton(
        label: String,
        rect: CGRect,
        in c: GraphicsContext,
        pressed: Bool,
        tint: Color? = nil,
        corners: TouchLayout.CornerMask? = nil,
        cornerRadius: CGFloat? = nil
    ) {
        let r = rect.insetBy(dx: pressed ? 2 : 1, dy: pressed ? 2 : 1)
        let shape: Path
        if let corners {
            shape = corners.path(in: r, normalizedRadius: cornerRadius ?? 0.35)
        } else {
            shape = ConsoleShellArtwork.rounded(r, min(r.height, r.width) / 2)
        }
        glass(shape, in: r, pressed: pressed, tint: tint, c)
        let ink = Color.white.opacity(pressed ? 1 : 0.94)
        var text = c
        text.addFilter(.shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 0.5))
        let shown = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = shown.isEmpty ? "COMBO" : shown
        let size = title.count > 2 ? min(12, max(8, (r.width - 12) / (CGFloat(title.count) * 0.66))) : min(19, r.height * 0.42)
        legend(title, size: size, ink: ink, at: CGPoint(x: r.midX, y: r.midY), emboss: false, text)
    }

    /// A shortcut floating over the picture in the full-screen overlay: a small glass disc with its icon.
    static func quickGlass(_ action: QuickAction, center: CGPoint, diameter: CGFloat = 38, pressed: Bool = false, tint: Color?, _ c: GraphicsContext) {
        let r = CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
        glass(Path(ellipseIn: r), in: r, pressed: pressed, tint: tint, c)
        var glyph = c.resolve(Image(systemName: action.symbol))
        glyph.shading = .color(.white.opacity(0.95))
        var shadowed = c
        shadowed.addFilter(.shadow(color: .black.opacity(0.8), radius: 1.5, x: 0, y: 0.5))
        let side = diameter * 0.44
        shadowed.draw(glyph, in: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side))
    }

    /// A GameCube X or Y: a thick arc round A, whose centre lies the same way from every bean as on the pad.
    static func cubeBean(_ label: String, frame: CGRect) -> Path {
        let r = min(frame.width, frame.height) / 1.32, reach = r * 1.85
        let angle = (label == "X" ? -13.0 : -106.0) * Double.pi / 180
        let centre = CGPoint(x: frame.midX - reach * CGFloat(cos(angle)), y: frame.midY - reach * CGFloat(sin(angle)))
        var arc = Path()
        arc.addArc(center: centre, radius: reach, startAngle: .radians(angle - 0.44), endAngle: .radians(angle + 0.44), clockwise: false)
        return arc.strokedPath(StrokeStyle(lineWidth: r * 0.74, lineCap: .round))
    }

    /// A raised cap of any shape: drop shadow, the skirt below while it stands proud, lit from above.
    @discardableResult
    static func beanCap(_ shape: Path, color: Color, pressed: Bool, _ ctx: GraphicsContext) -> CGRect {
        let box = shape.boundingRect
        var shadow = ctx
        shadow.addFilter(.blur(radius: pressed ? 0.8 : 1.6))
        shadow.fill(shape.offsetBy(dx: 0.4, dy: pressed ? 0.8 : 2.4), with: .color(.black.opacity(0.7)))
        if !pressed {
            ctx.fill(shape.offsetBy(dx: 0, dy: 1.6), with: .color(color))
            ctx.fill(shape.offsetBy(dx: 0, dy: 1.6), with: .color(.black.opacity(0.38)))
        }
        let top = pressed ? shape.offsetBy(dx: 0, dy: 0.8) : shape
        ctx.fill(top, with: .color(color))
        ctx.fill(top, with: .linearGradient(Gradient(colors: [.white.opacity(pressed ? 0.1 : 0.3), .clear, .black.opacity(0.18)]),
                                            startPoint: CGPoint(x: box.midX, y: box.minY), endPoint: CGPoint(x: box.midX, y: box.maxY)))
        ConsoleShellArtwork.innerShade(top, color: .white.opacity(0.5), radius: 1, offset: CGSize(width: 0, height: 1.4), ctx)
        ctx.stroke(top, with: .color(.black.opacity(0.3)), lineWidth: 0.6)
        return box
    }

    /// Where still pictures of an RGB finish catch the light ring in its cycle (0..<1). The sheet's animated preview steps
    /// it; the live pad animates `RGBStickLights` instead.
    nonisolated(unsafe) static var rgbPreviewPhase: Double = 0.08

    /// An RGB light inside a stick's housing, as on gaming controllers: the whole opening round the cap glows evenly,
    /// as if lit from below, with a little light spilling onto the plastic round it. Its rainbow turns with `phase` (0..<1
    /// is one turn) and it breathes twice per turn. Drawn under the stick, whose cap covers the middle.
    static func rgbRing(around rect: CGRect, phase: Double, _ ctx: GraphicsContext) {
        let r = rect.fitting(aspect: 1)
        let center = CGPoint(x: r.midX, y: r.midY)
        let colors = [0xFF2D55, 0xFF9500, 0xFFE620, 0x34C759, 0x32D4F5, 0x3D7BFF, 0xAF52DE, 0xFF2D55].map { Color(hex: UInt32($0)) }
        let shading = GraphicsContext.Shading.conicGradient(Gradient(colors: colors), center: center, angle: .degrees(phase * 360))
        let breathe = 0.72 + 0.28 * sin(phase * .pi * 4)
        // Light spilling softly onto the plastic round the housing.
        var spill = ctx
        spill.addFilter(.blur(radius: r.width * 0.11))
        spill.opacity = 0.45 * breathe
        spill.fill(Path(ellipseIn: r.insetBy(dx: -r.width * 0.04, dy: -r.width * 0.04)), with: shading)
        // The housing itself filled with diffuse light, evenly all round the cap.
        var glow = ctx
        glow.addFilter(.blur(radius: r.width * 0.045))
        glow.opacity = 0.95 * breathe
        glow.fill(Path(ellipseIn: r.insetBy(dx: r.width * 0.02, dy: r.width * 0.02)), with: shading)
        // A faint brighter haze nearest the cap, where the light comes up.
        var haze = ctx
        haze.addFilter(.blur(radius: r.width * 0.05))
        haze.opacity = 0.3 * breathe
        haze.fill(Path(ellipseIn: r.insetBy(dx: r.width * 0.11, dy: r.width * 0.11)), with: .color(.white))
    }

    /// The overlay's stick button: a small glass disc with a ring in its middle, like a stick seen from above.
    static func stickNub(in rect: CGRect, tint: Color?, _ ctx: GraphicsContext) {
        let r = rect.fitting(aspect: 1).insetBy(dx: 2, dy: 2)
        glass(Path(ellipseIn: r), in: r, pressed: false, tint: tint, ctx)
        let dish = r.insetBy(dx: r.width * 0.27, dy: r.width * 0.27)
        ctx.fill(Path(ellipseIn: dish), with: .color(.black.opacity(0.14)))
        ctx.stroke(Path(ellipseIn: dish), with: .color(.white.opacity(0.6)), lineWidth: 1)
    }

    /// Clear glass: a faint frosted body, a soft dark halo so the edge holds against bright pictures, a bright rim and
    /// a highlight across the top. Pressing fills it with light.
    static func glass(_ shape: Path, in r: CGRect, pressed: Bool, tint: Color? = nil, _ c: GraphicsContext) {
        var halo = c
        halo.addFilter(.blur(radius: 2.5))
        halo.stroke(shape, with: .color(.black.opacity(0.42)), lineWidth: 3.5)
        if let tint {
            // Tinted glass: the player's colour through the body, brighter while pressed.
            c.fill(shape, with: .color(tint.opacity(pressed ? 0.95 : 0.72)))
        }
        c.fill(shape, with: .color(.black.opacity(pressed || tint != nil ? 0 : 0.10)))
        c.fill(shape, with: .color(.white.opacity(pressed ? 0.30 : 0.08)))
        c.fill(shape, with: .linearGradient(Gradient(colors: [.white.opacity(pressed ? 0.12 : 0.16), .clear]),
                                            startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.midY)))
        c.stroke(shape, with: .linearGradient(Gradient(colors: [.white.opacity(0.85), .white.opacity(0.45)]),
                                              startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)),
                 lineWidth: pressed ? 1.8 : 1.3)
    }

    static func draw(_ control: ConsoleSkinLayout.Control, rect: CGRect, system: GameSystem, style: PadStyle,
                     in context: GraphicsContext, pressed: Bool = false, wideAdvance: Bool = false, overlay: Bool = false) {
        let crystal = style.translucentResin
        if wideAdvance {
            switch control.part {
            case .key(let key):
                if control.group == .leftShoulders || control.group == .rightShoulders {
                    let housing = (control.housing ?? ConsoleShellArtwork.advanceHousing(size: ConsoleSkinLayout.advanceSize))
                        .offsetBy(dx: rect.minX - control.frame.minX, dy: rect.minY - control.frame.minY)
                    advanceShoulder(in: rect, right: control.group == .rightShoulders, pressed: pressed, housing: housing, context)
                } else {
                    var c = context
                    c.translateBy(x: rect.midX, y: rect.midY)
                    c.rotate(by: .degrees(12))
                    let tray = CGRect(x: -rect.width / 2, y: -rect.height / 2, width: rect.width, height: rect.height)
                    let path = ConsoleShellArtwork.rounded(tray, 15)
                    c.fill(path, with: ConsoleShellArtwork.gradient([.black.opacity(0.36), .white.opacity(0.06)], in: tray))
                    c.stroke(path, with: ConsoleShellArtwork.gradient([.black.opacity(0.43), .white.opacity(0.34)], in: tray), lineWidth: 1.3)
                    _ = cap(in: CGRect(x: 18, y: -13.5, width: 27, height: 27), color: style.key, pressed: pressed, halo: crystal, c)
                    legend(key.label.uppercased(), size: 9.2, ink: .white.opacity(0.92), at: CGPoint(x: -12, y: 0), c)
                }
                return
            case .menu:
                _ = cap(in: CGRect(x: rect.minX, y: rect.minY, width: rect.height, height: rect.height), color: style.key, pressed: pressed, halo: crystal, context)
                legend("MENU", size: 10.8, ink: style.label, at: CGPoint(x: rect.midX + 15, y: rect.midY), context)
                return
            default: break
            }
        }
        switch control.part {
        case .nub:
            stickNub(in: rect, tint: nil, context)
        case .dpad:
            dpad(in: rect, color: style.dpad, bits: 0, segmented: system == .ps1 || system == .ps2 || system == .psp,
                 well: !wideAdvance && !overlay && ![.gb, .gbc, .nes, .nds, .n3ds, .wii, .wiiu, .nintendoSwitch].contains(system), crystal: crystal, disc: system == .genesis,
                 engraved: system == .gbc || system == .n64 || system == .snes, framed: system == .nes, ridged: system == .gb,
                 lined: [.nds, .n3ds, .wii, .wiiu].contains(system), rounded: system == .wii || system == .wiiu, paleLines: system == .n3ds, cube: system == .gamecube, hollowArrows: system == .psp, joyCon: system == .nintendoSwitch && !overlay,
                 housing: crystal ? style.shell?.last : nil, context)
        case .stick(let index):
            let color = index == 1 && system == .gamecube ? Color(hex: 0xE5B334) : style.stick
            if style.rgbLights && !overlay { rgbRing(around: rect, phase: rgbPreviewPhase + Double(index) * 0.5, context) }
            stick(in: rect, color: color, system: system, offset: .zero, held: false, context)
        case .face(let face):
            var c = context
            var faceRect = rect
            let bean = system == .gamecube && (face.label == "X" || face.label == "Y")
            // Each symbol in its own colour, the PSP's included.
            let ink = style.faceInk[face.label] ?? face.text ?? style.faceText
            if system == .wii && (face.label.uppercased() == "A" || face.label.uppercased() == "B") {
                // A and B are domes of clear, silvery plastic with a grey letter inside, as on the Remote and the
                // Classic Controller.
                // On a coloured finish the other buttons are dark, so A and B are smoked in their colour, with the shell's
                // colour showing through the lower edge.
                let base = style.faceFill[face.label] ?? face.color ?? style.face
                let coloured = base.luminance < 0.5
                clearDome(in: rect, label: face.label, pressed: pressed, smoke: coloured ? base : nil,
                          glow: coloured ? (style.shell?.first ?? base) : nil, ink: coloured ? ink : nil, context)
                return
            }
            let top = bean ? beanCap(cubeBean(face.label, frame: rect), color: style.faceFill[face.label] ?? face.color ?? style.face, pressed: pressed, context)
                : cap(in: faceRect, color: style.faceFill[face.label] ?? face.color ?? style.face, pressed: pressed, halo: crystal, c)
            let faceBase = style.faceFill[face.label] ?? face.color ?? style.face
            if [.nds, .n3ds, .wii, .wiiu, .nintendoSwitch].contains(system) && !crystal {
                // DS Lite and Wii Remote buttons are ringed by a thin dark line.
                c.stroke(Path(ellipseIn: faceRect.insetBy(dx: -0.3, dy: -0.3)), with: .color(Color(hex: 0x2E3036).opacity(0.85)), lineWidth: 1.3)
            }
            if system == .genesis {
                // Concave caps with a thin bright rim, the letters moulded into them in Sega's squared style and
                // turned along the pod's curve.
                let capRect = rect.offsetBy(dx: 0, dy: pressed ? 0.8 : 0)
                let capShape = Path(ellipseIn: capRect)
                var drop = context
                drop.addFilter(.blur(radius: 1.2))
                drop.fill(capShape.offsetBy(dx: 0, dy: 1.6), with: .color(.black.opacity(0.8)))
                context.fill(capShape, with: .linearGradient(Gradient(colors: [faceBase.mix(with: .white, by: 0.25), faceBase.mix(with: .black, by: 0.4)]),
                                                             startPoint: CGPoint(x: capRect.midX, y: capRect.minY), endPoint: CGPoint(x: capRect.midX, y: capRect.maxY)))
                let bowl = Path(ellipseIn: capRect.insetBy(dx: 2.2, dy: 2.2))
                context.fill(bowl, with: .linearGradient(Gradient(colors: [faceBase.mix(with: .black, by: pressed ? 0.45 : 0.32), faceBase.mix(with: .white, by: 0.08)]),
                                                         startPoint: CGPoint(x: capRect.midX, y: capRect.minY), endPoint: CGPoint(x: capRect.midX, y: capRect.maxY)))
                ConsoleShellArtwork.innerShade(bowl, color: .black.opacity(0.55), radius: 1.4, offset: CGSize(width: 0, height: 1.6), context)
                var turned = context
                turned.translateBy(x: capRect.midX, y: capRect.midY)
                turned.rotate(by: .degrees(face.label == "B" ? -12 : (face.label == "A" ? -24 : -2)))
                let h = capRect.height * 0.36
                var glyph = Path()
                switch face.label {
                case "A":
                    // A chevron with no crossbar.
                    glyph.move(to: CGPoint(x: -h * 0.62, y: h * 0.5)); glyph.addLine(to: CGPoint(x: 0, y: -h * 0.5)); glyph.addLine(to: CGPoint(x: h * 0.62, y: h * 0.5))
                case "B":
                    // A squared B: a straight spine with two rounded bowls, the lower one a little wider.
                    glyph.move(to: CGPoint(x: -h * 0.48, y: 0))
                    glyph.addLine(to: CGPoint(x: h * 0.22, y: 0))
                    glyph.addQuadCurve(to: CGPoint(x: h * 0.42, y: -h * 0.2), control: CGPoint(x: h * 0.42, y: 0))
                    glyph.addLine(to: CGPoint(x: h * 0.42, y: -h * 0.3))
                    glyph.addQuadCurve(to: CGPoint(x: h * 0.22, y: -h * 0.5), control: CGPoint(x: h * 0.42, y: -h * 0.5))
                    glyph.addLine(to: CGPoint(x: -h * 0.48, y: -h * 0.5))
                    glyph.addLine(to: CGPoint(x: -h * 0.48, y: h * 0.5))
                    glyph.addLine(to: CGPoint(x: h * 0.28, y: h * 0.5))
                    glyph.addQuadCurve(to: CGPoint(x: h * 0.5, y: h * 0.28), control: CGPoint(x: h * 0.5, y: h * 0.5))
                    glyph.addLine(to: CGPoint(x: h * 0.5, y: h * 0.22))
                    glyph.addQuadCurve(to: CGPoint(x: h * 0.28, y: 0), control: CGPoint(x: h * 0.5, y: 0))
                default:
                    glyph.move(to: CGPoint(x: h * 0.55, y: -h * 0.5)); glyph.addLine(to: CGPoint(x: -h * 0.4, y: -h * 0.5))
                    glyph.addQuadCurve(to: CGPoint(x: -h * 0.55, y: -h * 0.3), control: CGPoint(x: -h * 0.55, y: -h * 0.5))
                    glyph.addLine(to: CGPoint(x: -h * 0.55, y: h * 0.3))
                    glyph.addQuadCurve(to: CGPoint(x: -h * 0.4, y: h * 0.5), control: CGPoint(x: -h * 0.55, y: h * 0.5))
                    glyph.addLine(to: CGPoint(x: h * 0.55, y: h * 0.5))
                }
                let stroke = glyph.strokedPath(StrokeStyle(lineWidth: max(1.8, h * 0.17), lineCap: .round, lineJoin: .round))
                moulded(stroke, on: faceBase.mix(with: .white, by: 0.12), pressed: false, turned)
                return
            }
            if system == .n64 && style.usesButtonColors {
                if let symbol = face.symbol {
                    // The C arrows are moulded into the yellow caps, a few shades darker.
                    let d = top.height * 0.42
                    let area = CGRect(x: top.midX - d / 2, y: top.midY - d / 2, width: d, height: d)
                    var glyph = c.resolve(Image(systemName: symbol))
                    var shadow = c
                    shadow.addFilter(.blur(radius: 0.8))
                    glyph.shading = .color(.black.opacity(0.4))
                    shadow.draw(glyph, in: area.offsetBy(dx: 0, dy: 1.2))
                    glyph.shading = .color(.white.opacity(0.45))
                    c.draw(glyph, in: area.offsetBy(dx: 0, dy: -0.6))
                    glyph.shading = .color(faceBase.mix(with: Color(hex: 0x7A4E00), by: 0.32))
                    c.draw(glyph, in: area)
                } else {
                    mouldedLetter(face.label, size: top.height * 0.64, on: faceBase, at: CGPoint(x: top.midX, y: top.midY + 0.5), compressed: true, c)
                }
                return
            }
            if let symbol = face.symbol {
                let d = top.height * (system == .n64 ? 0.34 : 0.45)
                let area = CGRect(x: top.midX - d / 2, y: top.midY - d / 2, width: d, height: d)
                var glyph = c.resolve(Image(systemName: symbol))
                glyph.shading = .color(ink)
                c.draw(glyph, in: area)
            } else {
                let outside = style.labelsOutside
                // Printed letters sit clear of the button's rim, as on the original pads.
                let kidney = system == .gamecube && (face.label == "X" || face.label == "Y")
                if system == .gamecube && !outside {
                    // The GameCube moulds tall, narrow letters into each button in a darker shade of its own colour;
                    // on the beans they stay upright.
                    let base = style.faceFill[face.label] ?? face.color ?? style.face
                    mouldedLetter(face.label, size: kidney ? min(rect.width, rect.height) * 0.5 : top.height * 0.48, on: base,
                                  at: kidney ? CGPoint(x: rect.midX, y: rect.midY) : CGPoint(x: top.midX, y: top.midY), compressed: true,
                                  kidney ? context : c)
                    return
                }
                if system == .gbc {
                    // The Game Boy Color moulds A and B into the buttons themselves.
                    mouldedLetter(face.label, size: top.height * 0.50, on: style.faceFill[face.label] ?? face.color ?? style.face,
                                  at: CGPoint(x: top.midX, y: top.midY), c)
                    return
                }
                if outside && system == .snes {
                    // Printed on the plate beside each button: X and A above and to the right, Y and B below and to the left.
                    // Each letter sits on the plate just past the outer end of its channel: X and A beyond the upper
                    // right ends, Y and B beyond the lower left, nudged towards the plate's rim as on the pad.
                    let upper = face.label == "X" || face.label == "A"
                    let r = rect.width * 0.5
                    let (along, across): (CGFloat, CGFloat) = switch face.label {
                    case "X": (1.55, 0.35)
                    case "A": (1.45, -0.60)
                    case "Y": (1.55, 0.45)
                    default: (1.60, -0.30)
                    }
                    let k = r / 2.squareRoot()
                    let axis = CGPoint(x: upper ? k : -k, y: upper ? -k : k)
                    let at = CGPoint(x: rect.midX + axis.x * along + k * across, y: rect.midY + axis.y * along + k * across)
                    let plateInk = (style.shell?.first ?? .gray).mix(with: .white, by: 0.45)
                    legend(face.label, size: max(9, rect.width * 0.22), ink: plateInk, at: at, italic: true, c)
                    return
                }
                if outside && system == .gb {
                    // Printed below and to the right of each button, in bold italics.
                    legend(face.label, size: max(10, rect.width * 0.26), ink: style.label,
                           at: CGPoint(x: rect.midX + rect.width * 0.38, y: rect.maxY + rect.width * 0.3), italic: true, context)
                    return
                }
                let nesLetter = outside && system == .nes
                let at = nesLetter ? CGPoint(x: rect.maxX - rect.width * 0.12, y: rect.maxY + rect.height * 0.13 + 11)
                    : outside ? CGPoint(x: rect.midX, y: rect.maxY + 12) : (kidney ? CGPoint(x: rect.midX, y: rect.midY) : CGPoint(x: top.midX, y: top.midY))
                // The kidney buttons are turned, but their letters stay upright.
                // The Remote's letters and numbers are printed in a plain light grey.
                legend(face.label, size: outside ? 13 : (kidney ? rect.height * 0.36 : top.height * (system == .wii ? 0.40 : 0.43)), ink: outside ? style.label : ink,
                       at: at, emboss: ![.wii, .wiiu, .nintendoSwitch].contains(system), weight: [.wii, .wiiu, .nintendoSwitch].contains(system) ? .medium : nil,
                       kidney ? context : c)
            }
        case .key(let key) where system == .psp && (key.pad == .start || key.pad == .select):
            pspTab(key.label.uppercased(), in: rect, pressed: pressed, context)
        case .key(let key) where system == .psp && (control.group == .leftShoulders || control.group == .rightShoulders):
            // L and R are smoky clear plastic.
            let shape = ConsoleShellArtwork.rounded(rect.insetBy(dx: 1, dy: 2).offsetBy(dx: 0, dy: pressed ? 1 : 0), rect.height * 0.4)
            var shadow = context
            shadow.addFilter(.blur(radius: 1.5))
            shadow.fill(shape.offsetBy(dx: 0, dy: 1.6), with: .color(.black.opacity(0.5)))
            context.fill(shape, with: .linearGradient(Gradient(colors: [Color(white: 0.85).opacity(pressed ? 0.30 : 0.42), Color(white: 0.55).opacity(0.22)]),
                                                     startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
            ConsoleShellArtwork.innerShade(shape, color: .white.opacity(0.7), radius: 0.8, offset: CGSize(width: 0, height: 1.2), context)
            context.stroke(shape, with: .color(.white.opacity(0.45)), lineWidth: 0.8)
            context.draw(Text(key.label).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.75)),
                         at: CGPoint(x: rect.midX, y: rect.midY + (pressed ? 1 : 0)))
        case .menu where system == .psp:
            pspTab("MENU", in: rect, pressed: pressed, context)
        case .menu where system == .n3ds && !overlay && rect.width < 40:
            // A small rounded-square key like the 3DS's POWER button, its name printed underneath.
            let side = min(rect.width, rect.height) - 4
            let key = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            let top = cap(in: key, color: style.key, pressed: pressed, halo: crystal, corner: side * 0.26, context)
            if !crystal {
                context.stroke(ConsoleShellArtwork.rounded(key.insetBy(dx: -0.4, dy: -0.4), side * 0.26 + 0.4),
                               with: .color(Color(hex: 0x2E3036).opacity(0.7)), lineWidth: 1.1)
            }
            var glyph = context.resolve(Image(systemName: "line.3.horizontal"))
            glyph.shading = .color(.white.opacity(0.85))
            let g = top.width * 0.5
            context.draw(glyph, in: CGRect(x: top.midX - g / 2, y: top.midY - g / 2, width: g, height: g))
            legend("MENU", size: 8, ink: style.label.opacity(0.9), at: CGPoint(x: rect.midX, y: rect.maxY + 7), emboss: false, weight: .semibold, context)
        case .menu where system == .nintendoSwitch && !overlay:
            // The Joy-Con's HOME: a dark round button in a bright silver ring, a white house on it.
            let side = min(rect.width, rect.height) - 8
            let button = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            let ring = button.insetBy(dx: -3, dy: -3)
            context.fill(Path(ellipseIn: ring), with: .linearGradient(Gradient(colors: [Color(hex: 0xE4E6EA), Color(hex: 0x8D9098)]),
                                                                       startPoint: CGPoint(x: ring.midX, y: ring.minY), endPoint: CGPoint(x: ring.midX, y: ring.maxY)))
            context.stroke(Path(ellipseIn: ring), with: .color(.black.opacity(0.45)), lineWidth: 0.8)
            let top = cap(in: button, color: style.key, pressed: pressed, halo: crystal, context)
            houseGlyph(in: top, ink: .white.opacity(0.85), context)
        case .key(let key) where system == .nintendoSwitch && !overlay && (key.label == "−" || key.label == "+"):
            // Minus and plus are small raised keys moulded in the shape of their sign.
            let arm = min(rect.width, rect.height) * 0.78, bar = arm * 0.3
            let box = CGRect(x: rect.midX - arm / 2, y: rect.midY - arm / 2, width: arm, height: arm).offsetBy(dx: 0, dy: pressed ? 0.8 : 0)
            var mark = Path(roundedRect: CGRect(x: box.minX, y: box.midY - bar / 2, width: arm, height: bar), cornerRadius: 1.2)
            if key.label == "+" {
                mark = mark.union(Path(roundedRect: CGRect(x: box.midX - bar / 2, y: box.minY, width: bar, height: arm), cornerRadius: 1.2))
            }
            var shadow = context
            shadow.addFilter(.blur(radius: 0.8))
            shadow.fill(mark.offsetBy(dx: 0, dy: pressed ? 0.6 : 1.6), with: .color(.black.opacity(0.5)))
            context.fill(mark, with: .color(style.key.mix(with: .black, by: pressed ? 0.3 : 0)))
            context.fill(mark, with: .linearGradient(Gradient(colors: [.white.opacity(0.22), .clear]),
                                                     startPoint: CGPoint(x: box.midX, y: box.minY), endPoint: CGPoint(x: box.midX, y: box.maxY)))
        case .menu where system == .wii || system == .wiiu:
            let top = remoteRound(in: rect, style: style, pressed: pressed, crystal: crystal, context)
            if system == .wiiu {
                // The GamePad's HOME button glows blue round its rim.
                var glow = context
                glow.addFilter(.blur(radius: 1.6))
                glow.stroke(Path(ellipseIn: top.insetBy(dx: -1.5, dy: -1.5)), with: .color(Color(hex: 0x37A6F0).opacity(0.9)), lineWidth: 2.2)
                context.stroke(Path(ellipseIn: top.insetBy(dx: -1.5, dy: -1.5)), with: .color(Color(hex: 0x58B8F5)), lineWidth: 1.2)
            }
            // Blue on the white Remote; on dark buttons the house is light grey like the other symbols.
            houseGlyph(in: top, ink: style.key.luminance < 0.45 ? Color.white.opacity(0.78) : Color(hex: 0x2D8FD6), context)
            // HOME is printed under the button where the shell has room below it.
            if rect.maxY + 14 < 300 && !overlay {
                legend("HOME", size: 8.4, ink: style.label.opacity(0.85), at: CGPoint(x: rect.midX, y: top.maxY + 9), context)
            }
        case .key(let key) where system == .wiiu && key.label == PadSpec.Key.swapScreens:
            // A round key with two arrows, blue on white as in ZETA, light on dark plastic.
            let top = remoteRound(in: rect, style: style, pressed: pressed, crystal: crystal, context)
            var glyph = context.resolve(Image(systemName: "arrow.up.arrow.down"))
            glyph.shading = .color(style.key.luminance < 0.45 ? Color.white.opacity(0.8) : Color(hex: 0x2D8FD6))
            let side = top.width * 0.5
            context.draw(glyph, in: CGRect(x: top.midX - side / 2, y: top.midY - side / 2, width: side, height: side))
        case .key(let key) where (system == .wii || system == .wiiu) && (key.label == "−" || key.label == "+"):
            let top = remoteRound(in: rect, style: style, pressed: pressed, crystal: crystal, context)
            let ink = style.key.luminance < 0.45 ? Color.white.opacity(0.75) : Color(hex: 0x8E9198)
            let arm = top.width * 0.42, bar = max(2.2, top.width * 0.11)
            var mark = Path(roundedRect: CGRect(x: top.midX - arm / 2, y: top.midY - bar / 2, width: arm, height: bar), cornerRadius: bar / 2)
            if key.label == "+" {
                mark.addPath(Path(roundedRect: CGRect(x: top.midX - bar / 2, y: top.midY - arm / 2, width: bar, height: arm), cornerRadius: bar / 2))
            }
            context.fill(mark.offsetBy(dx: 0, dy: 0.7), with: .color(.white.opacity(0.5)))
            context.fill(mark, with: .color(ink))
        case .key(let key) where system == .n3ds && !overlay && rect.height > 40
            && (control.group == .leftShoulders || control.group == .rightShoulders):
            // The 3DS's L and R as ZETA draws them in portrait: tabs flush with the housing's edge, rounded on the
            // side towards the screen.
            let right = control.group == .rightShoulders
            let r: CGFloat = 16
            let box = rect.insetBy(dx: 0, dy: 1)
            let shape = UnevenRoundedRectangle(cornerRadii: .init(topLeading: right ? r : 0, bottomLeading: right ? r : 0,
                                                                  bottomTrailing: right ? 0 : r, topTrailing: right ? 0 : r)).path(in: box)
            var shadow = context
            shadow.addFilter(.blur(radius: 1.6))
            shadow.fill(shape.offsetBy(dx: 0, dy: pressed ? 0.8 : 2.2), with: .color(.black.opacity(0.5)))
            let face = shape.offsetBy(dx: 0, dy: pressed ? 0.8 : 0)
            context.fill(face, with: .color(style.key))
            context.fill(face, with: .linearGradient(Gradient(colors: [.white.opacity(pressed ? 0.06 : 0.24), .clear, .black.opacity(0.18)]),
                                                     startPoint: CGPoint(x: box.midX, y: box.minY), endPoint: CGPoint(x: box.midX, y: box.maxY)))
            ConsoleShellArtwork.innerShade(face, color: .white.opacity(0.4), radius: 1, offset: CGSize(width: 0, height: 1.3), context)
            context.stroke(face, with: .color(.black.opacity(0.35)), lineWidth: 0.8)
            legend(key.label.uppercased(), size: 14, ink: style.keyText, at: CGPoint(x: box.midX + (right ? 2 : -2), y: box.midY + (pressed ? 0.8 : 0)),
                   emboss: false, weight: .semibold, context)
        case .key(let key) where (system == .wiiu || (system == .nintendoSwitch && !overlay)) && (control.group == .leftShoulders || control.group == .rightShoulders):
            wiiUShoulder(key.label, in: rect, right: control.group == .rightShoulders, style: style, pressed: pressed, crystal: crystal, context)
        case .key(let key) where system == .nds && rect.width >= 130:
            // The ends of the DS strip's top bar: the bar is drawn with the housing; the key adds its letter and
            // darkens while held.
            if pressed { context.fill(Path(rect.insetBy(dx: 1, dy: 2)), with: .color(.black.opacity(0.12))) }
            let ink = (style.shell?.first ?? .gray).luminance > 0.5 ? Color.black.opacity(0.42) : Color.white.opacity(0.55)
            context.draw(Text(key.label).font(.system(size: 12, weight: .medium)).foregroundStyle(ink), at: CGPoint(x: rect.midX, y: rect.midY + 1))
        case .key(let key):
            let util = key.pad == .start || key.pad == .select
            let stamped = (util || system == .genesis) && ([.nes, .genesis, .gb, .gbc, .snes, .ps1, .ps2, .nds, .n3ds].contains(system))
            // The NES prints SELECT and START above its rubber pills; the others print below.
            let labelAbove = system == .nes || system == .genesis
            if util && (system == .ps1 || system == .ps2) {
                // SELECT is a small rounded key, START a small triangle, side by side; each name is printed underneath
                // in a plain sans, as on the pad.
                let select = key.pad == .select
                let keySize = CGSize(width: select ? 20 : 19, height: select ? 11 : 13)
                let keyRect = CGRect(x: rect.midX - keySize.width / 2, y: rect.midY - 10 + (pressed ? 0.8 : 0),
                                     width: keySize.width, height: keySize.height)
                let shape: Path
                if select {
                    shape = ConsoleShellArtwork.rounded(keyRect, 2.5)
                } else {
                    var t = Path()
                    t.move(to: CGPoint(x: keyRect.minX, y: keyRect.minY)); t.addLine(to: CGPoint(x: keyRect.maxX, y: keyRect.midY))
                    t.addLine(to: CGPoint(x: keyRect.minX, y: keyRect.maxY)); t.closeSubpath()
                    shape = t
                }
                var shadow = context
                shadow.addFilter(.blur(radius: 1))
                shadow.fill(shape.offsetBy(dx: 0, dy: pressed ? 0.6 : 1.6), with: .color(.black.opacity(0.6)))
                context.fill(shape, with: .color(style.key))
                context.fill(shape, with: .linearGradient(Gradient(colors: [.white.opacity(pressed ? 0.05 : 0.25), .black.opacity(0.2)]),
                                                          startPoint: CGPoint(x: keyRect.midX, y: keyRect.minY), endPoint: CGPoint(x: keyRect.midX, y: keyRect.maxY)))
                context.stroke(shape, with: .color(.black.opacity(0.5)), lineWidth: 0.6)
                let name = Text(key.label.uppercased()).font(.system(size: 8.6, weight: overlay ? .semibold : .medium)).tracking(0.2)
                if overlay {
                    // Over the game picture the name is light, with a soft shadow, so it reads on any scene.
                    var shaded = context
                    shaded.addFilter(.shadow(color: .black.opacity(0.85), radius: 1.5, x: 0, y: 0.5))
                    shaded.draw(name.foregroundStyle(.white.opacity(0.9)), at: CGPoint(x: rect.midX, y: rect.midY + 11))
                } else {
                    context.draw(name.foregroundStyle(style.label), at: CGPoint(x: rect.midX, y: rect.midY + 11))
                }
            } else if util && system == .genesis {
                // A pale glossy pill in a dark moulded slot; the name in light grey above, tilted with it.
                var c = context
                c.translateBy(x: rect.midX, y: rect.midY + 5)
                c.rotate(by: .degrees(-16))
                let slot = ConsoleShellArtwork.rounded(CGRect(x: -25, y: -9, width: 50, height: 18), 9)
                c.fill(slot.offsetBy(dx: 0, dy: 1), with: .color(.white.opacity(0.10)))
                c.fill(slot, with: .color(crystal ? (style.shell?.last ?? .black).mix(with: .black, by: 0.55) : Color(hex: 0x070708)))
                ConsoleShellArtwork.innerShade(slot, color: .black.opacity(0.8), radius: 1.2, offset: CGSize(width: 0, height: 1.5), c)
                let pill = CGRect(x: -20, y: -5.5 + (pressed ? 0.8 : 0), width: 40, height: 11)
                let shape = ConsoleShellArtwork.rounded(pill, 5.5)
                c.fill(shape, with: .linearGradient(Gradient(colors: [Color(hex: pressed ? 0xC9CACF : 0xF4F4F6), Color(hex: 0xA9AAB0)]),
                                                    startPoint: CGPoint(x: 0, y: pill.minY), endPoint: CGPoint(x: 0, y: pill.maxY)))
                c.stroke(shape, with: .color(.black.opacity(0.35)), lineWidth: 0.6)
                c.fill(ConsoleShellArtwork.rounded(CGRect(x: -16, y: pill.minY + 1.5, width: 32, height: 3), 1.5), with: .color(.white.opacity(0.8)))
                c.draw(Text("START").font(.system(size: 10, weight: .regular)).tracking(1.2).foregroundStyle(Color(hex: 0xC4C5CA)), at: CGPoint(x: 0, y: -18))
            } else if util && system == .nds {
                // A small round button with its name printed to its right, START above SELECT.
                let side = rect.height * 0.8
                let button = CGRect(x: rect.minX + 3, y: rect.midY - side / 2, width: side, height: side)
                _ = cap(in: button, color: style.key, pressed: pressed, halo: crystal, context)
                if !crystal {
                    context.stroke(Path(ellipseIn: button.insetBy(dx: -0.3, dy: -0.3)), with: .color(Color(hex: 0x2E3036).opacity(0.85)), lineWidth: 1.2)
                }
                legend(key.label.uppercased(), size: 9, ink: style.label, at: CGPoint(x: button.maxX + 6, y: rect.midY), anchor: .leading, context)
            } else if util && system == .gba {
                // The SP's SELECT and START: small round buttons in round hollows, the names printed above them.
                let side = min(26, rect.width - 10, rect.height - 20)
                let button = CGRect(x: rect.midX - side / 2, y: rect.maxY - side - 3, width: side, height: side)
                let hollow = Path(ellipseIn: button.insetBy(dx: -4, dy: -4))
                context.fill(hollow.offsetBy(dx: 0, dy: 1), with: .color(.white.opacity(crystal ? 0.12 : 0.22)))
                context.fill(hollow, with: .color(.black.opacity(0.16)))
                ConsoleShellArtwork.innerShade(hollow, color: .black.opacity(0.3), radius: 1.8, offset: CGSize(width: 0, height: 2), context)
                _ = cap(in: button, color: style.key, pressed: pressed, halo: crystal, context)
                let name = Text(key.label.uppercased()).font(.system(size: 8.4, weight: .heavy).width(.condensed)).tracking(0.3)
                context.draw(name.foregroundStyle(style.label.opacity(0.9)), at: CGPoint(x: rect.midX, y: button.minY - 10))
            } else if util && system == .nes {
                // A plain rubber key; SELECT and START are printed on the bar above the frame.
                _ = cap(in: CGRect(x: rect.midX - 15, y: rect.midY - 6.5, width: 30, height: 13), color: style.key, pressed: pressed, halo: crystal, context)
                // Over a game picture there is no printed bar above the keys, so each carries its own name.
                if overlay {
                    legend(key.label.uppercased(), size: 8.6, ink: Color(hex: 0xD8392F), at: CGPoint(x: rect.midX, y: rect.minY - 4), context)
                }
            } else if stamped {
                var c = context
                // The Game Boy's two keys sit side by side, START a touch higher than SELECT.
                let gbStep: CGFloat = system == .gb && util ? (key.pad == .start ? -3 : 3) : 0
                c.translateBy(x: rect.midX, y: rect.midY + (labelAbove ? 5 : -4) + gbStep)
                let snes = system == .snes && util
                if style.slantedKeys || system == .genesis { c.rotate(by: .degrees(snes ? -38 : (system == .genesis ? -18 : (system == .gb ? -20 : -15)))) }
                let pill = snes ? CGRect(x: -20, y: -6.5, width: 40, height: 13) : CGRect(x: -rect.width * 0.39, y: -6.5, width: rect.width * 0.78, height: 13)
                _ = cap(in: pill, color: style.key, pressed: pressed, halo: crystal, c)
                if system == .gb && util {
                    // The names are printed below the keys and tilted with them.
                    legend(key.label.uppercased(), size: 9, ink: style.label, at: CGPoint(x: 1, y: 17), c)
                } else {
                    legend(key.label.uppercased(), size: snes ? 9.6 : 8.8, ink: style.label,
                           at: CGPoint(x: rect.midX, y: (labelAbove ? rect.minY + 3 : rect.maxY - 1) + gbStep), italic: snes, context)
                }
            } else {
                let n64Start = (system == .n64 || system == .gamecube) && key.pad == .start
                // The GameCube's Z is a wide pill wherever it has the room, as in Dolphin.
                let r = n64Start || (system == .n64 && key.label == "Z") ? rect.fitting(aspect: 1) : rect
                let shoulder = control.group == .leftShoulders || control.group == .rightShoulders
                let gcZ = system == .gamecube && key.label == "Z"
                let snesShoulder = system == .snes && shoulder && style.usesButtonColors
                let pale = (style.shell?.first ?? .gray).mix(with: .white, by: 0.28)
                let tint: Color = gcZ ? Color(hex: 0x6A5ACD) : (system == .n64 && shoulder ? Color(hex: 0x777C88)
                    : (snesShoulder && !crystal ? pale : style.key))
                let block = shoulder && (system == .ps1 || system == .ps2)
                let n64Moulded = n64Start && system == .n64
                if n64Moulded {
                    // START sits in a shallow round hollow in the shell.
                    let hollow = Path(ellipseIn: r.insetBy(dx: -r.width * 0.2, dy: -r.width * 0.2))
                    context.fill(hollow.offsetBy(dx: 0, dy: 1), with: .color(.white.opacity(0.35)))
                    context.fill(hollow, with: .color(.black.opacity(0.07)))
                    ConsoleShellArtwork.innerShade(hollow, color: .black.opacity(0.28), radius: 2.2, offset: CGSize(width: 0, height: 2.2), context)
                }
                let top = cap(in: r, color: tint, pressed: pressed, halo: crystal, corner: block ? 6 : nil, context)
                if (system == .wii || system == .wiiu) && !crystal {
                    // The Remote's 1 and 2 (the GamePad's L3 and R3) are ringed by a thin dark line.
                    context.stroke(ConsoleShellArtwork.rounded(r.insetBy(dx: -0.4, dy: -0.4), min(r.width, r.height) / 2 + 0.4),
                                   with: .color(Color(hex: 0x4A4D55).opacity(0.8)), lineWidth: 1.2)
                }
                if n64Moulded {
                    // The word is moulded into the red cap itself.
                    mouldedLetter("START", size: top.width * 0.27, on: tint, at: CGPoint(x: top.midX, y: top.midY), serif: true, condensed: true, context)
                } else if n64Start {
                    // A plain red button with its name printed underneath, as on the controller.
                    legend("START", size: 8, ink: style.label, at: CGPoint(x: r.midX, y: r.maxY + 8), context)
                } else if snesShoulder && !crystal {
                    // The letter is moulded into the pale plastic, a few shades darker.
                    legend(key.label.uppercased(), size: 13, ink: pale.mix(with: .black, by: 0.32), at: CGPoint(x: top.midX, y: top.midY), context)
                } else {
                    legend(key.label.uppercased(), size: key.label.count > 2 ? 9.5 : 13.5, ink: style.keyText,
                           at: CGPoint(x: top.midX, y: top.midY), emboss: system != .wii && system != .wiiu,
                           weight: system == .wii || system == .wiiu ? .medium : nil, context)
                }
            }
        case .menu:
            let top = cap(in: rect, color: Color(hex: 0x40434C), pressed: pressed, halo: crystal, context)
            legend("MENU", size: 10, ink: Color(hex: 0xF4F4F1), at: CGPoint(x: top.midX, y: top.midY), context)
        }
    }

    /// The GamePad's shoulder buttons as ZETA draws them: ZL and L (R and ZR) as one bar split in two, rounded only at
    /// its two ends.
    private static func wiiUShoulder(_ label: String, in rect: CGRect, right: Bool, style: PadStyle, pressed: Bool, crystal: Bool,
                                     _ ctx: GraphicsContext) {
        let outer = label.hasPrefix("Z")
        // The end of the bar is the outer key's outside and the inner key's inside.
        let roundLeft = outer != right
        let r = rect.height / 2
        let box = rect.insetBy(dx: 0.5, dy: 1)
        let shape = UnevenRoundedRectangle(cornerRadii: .init(topLeading: roundLeft ? r : 2, bottomLeading: roundLeft ? r : 2,
                                                              bottomTrailing: roundLeft ? 2 : r, topTrailing: roundLeft ? 2 : r))
            .path(in: box)
        var shadow = ctx
        shadow.addFilter(.blur(radius: 1.4))
        shadow.fill(shape.offsetBy(dx: 0, dy: pressed ? 0.8 : 2.2), with: .color(.black.opacity(0.45)))
        let face = shape.offsetBy(dx: 0, dy: pressed ? 0.8 : 0)
        ctx.fill(face, with: .color(style.key))
        ctx.fill(face, with: .linearGradient(Gradient(colors: [.white.opacity(pressed ? 0.06 : 0.26), .clear, .black.opacity(0.16)]),
                                             startPoint: CGPoint(x: box.midX, y: box.minY), endPoint: CGPoint(x: box.midX, y: box.maxY)))
        ConsoleShellArtwork.innerShade(face, color: .white.opacity(0.45), radius: 1, offset: CGSize(width: 0, height: 1.3), ctx)
        ctx.stroke(face, with: .color(crystal ? .white.opacity(0.3) : Color(hex: 0x4A4D55).opacity(0.75)), lineWidth: 1.1)
        let ink = style.key.luminance < 0.45 ? Color.white.opacity(0.78) : Color(hex: 0x8E9198)
        ctx.draw(Text(label).font(.system(size: rect.height * 0.46, weight: .medium)).foregroundStyle(ink),
                 at: CGPoint(x: box.midX, y: box.midY + (pressed ? 0.8 : 0)))
    }

    /// The Wii Remote's −, HOME and + buttons: small domed rounds, each in a shallow ring in the shell.
    private static func remoteRound(in rect: CGRect, style: PadStyle, pressed: Bool, crystal: Bool, _ ctx: GraphicsContext) -> CGRect {
        let side = min(rect.width, rect.height) - 12
        let button = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let top = cap(in: button, color: style.key, pressed: pressed, halo: crystal, ctx)
        // A thin dark line where the button meets the shell.
        if !crystal { ctx.stroke(Path(ellipseIn: button.insetBy(dx: -0.4, dy: -0.4)), with: .color(Color(hex: 0x4A4D55).opacity(0.8)), lineWidth: 1.2) }
        return top
    }

    /// A dome of clear plastic over a silver base: bright through the middle, darker at the rim, light gathering
    /// along its lower edge and a soft highlight across the top.
    /// `smoke` tints the plastic with the colour of the buttons around it; `glow` lets the shell's colour show through
    /// the dome's lower edge. Without either it is the white Remote's silvery dome.
    private static func clearDome(in rect: CGRect, label: String, pressed: Bool, smoke: Color? = nil, glow tint: Color? = nil,
                                  ink: Color? = nil, _ ctx: GraphicsContext) {
        let r = rect.insetBy(dx: 1, dy: 1).offsetBy(dx: 0, dy: pressed ? 1 : 0)
        let dome = Path(ellipseIn: r)
        var drop = ctx
        drop.addFilter(.blur(radius: 2))
        drop.fill(Path(ellipseIn: rect.insetBy(dx: 1, dy: 1)).offsetBy(dx: 0, dy: pressed ? 1.2 : 2.6), with: .color(.black.opacity(0.42)))
        let body: [Color] = if let smoke {
            // Smoked clear plastic: lighter through the middle where it is thinnest, darker at the rim.
            [smoke.mix(with: .white, by: pressed ? 0.14 : 0.26), smoke.mix(with: .white, by: 0.06), smoke.mix(with: .black, by: 0.4)]
        } else {
            [Color(hex: pressed ? 0xD8DADF : 0xF1F2F5), Color(hex: 0xC5C8CE), Color(hex: 0x9296A0)]
        }
        ctx.fill(dome, with: .radialGradient(Gradient(colors: body),
                                             center: CGPoint(x: r.midX, y: r.midY + r.height * 0.06), startRadius: 0, endRadius: r.width * 0.55))
        var glow = ctx
        glow.clip(to: dome)
        glow.addFilter(.blur(radius: r.width * 0.06))
        // Light passing through the plastic gathers along the lower edge: white, or a hint of the shell's colour.
        let edgeLight: Color = if let tint { tint.mix(with: .white, by: 0.35).opacity(pressed ? 0.45 : 0.7) }
            else { .white.opacity(smoke == nil ? (pressed ? 0.45 : 0.75) : (pressed ? 0.18 : 0.28)) }
        glow.fill(Path(ellipseIn: CGRect(x: r.minX + r.width * 0.14, y: r.maxY - r.height * 0.3, width: r.width * 0.72, height: r.height * 0.24)),
                  with: .color(edgeLight))
        // A soft reflection across the top of the dome.
        let shine = CGRect(x: r.minX + r.width * 0.2, y: r.minY + r.height * 0.06, width: r.width * 0.6, height: r.height * 0.34)
        ctx.fill(Path(ellipseIn: shine), with: .linearGradient(Gradient(colors: [.white.opacity(pressed ? 0.3 : (smoke == nil ? 0.8 : 0.5)), .white.opacity(0)]),
                                                               startPoint: CGPoint(x: shine.midX, y: shine.minY), endPoint: CGPoint(x: shine.midX, y: shine.maxY)))
        ctx.stroke(dome, with: .linearGradient(Gradient(colors: [Color(hex: 0x6E727B).opacity(0.7), Color(hex: 0x6E727B).opacity(0.35)]),
                                               startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)), lineWidth: 1)
        ctx.stroke(Path(ellipseIn: r.insetBy(dx: 1.3, dy: 1.3)), with: .color(.white.opacity(smoke == nil ? 0.4 : 0.22)), lineWidth: 0.8)
        ctx.stroke(Path(ellipseIn: rect.insetBy(dx: 0.4, dy: 0.4)), with: .color(Color(hex: smoke == nil ? 0x4A4D55 : 0x0E0F12).opacity(0.7)), lineWidth: 1.1)
        let letter = Text(label).font(.system(size: r.height * 0.34, weight: .regular)).foregroundStyle(ink ?? Color(hex: 0x878B94))
        ctx.draw(letter, at: CGPoint(x: r.midX, y: r.midY + 0.5))
    }

    /// The little house on the Wii Remote's HOME button.
    private static func houseGlyph(in top: CGRect, ink: Color, _ ctx: GraphicsContext) {
        let w = top.width * 0.5
        let box = CGRect(x: top.midX - w / 2, y: top.midY - w * 0.5, width: w, height: w * 0.9)
        var house = Path()
        house.move(to: CGPoint(x: box.midX, y: box.minY))
        house.addLine(to: CGPoint(x: box.maxX, y: box.minY + box.height * 0.45))
        house.addLine(to: CGPoint(x: box.maxX - w * 0.16, y: box.minY + box.height * 0.45))
        house.addLine(to: CGPoint(x: box.maxX - w * 0.16, y: box.maxY))
        house.addLine(to: CGPoint(x: box.minX + w * 0.16, y: box.maxY))
        house.addLine(to: CGPoint(x: box.minX + w * 0.16, y: box.minY + box.height * 0.45))
        house.addLine(to: CGPoint(x: box.minX, y: box.minY + box.height * 0.45))
        house.closeSubpath()
        let shape = house.strokedPath(StrokeStyle(lineWidth: w * 0.08, lineJoin: .round)).union(house)
        let door = Path(roundedRect: CGRect(x: box.midX - w * 0.1, y: box.maxY - box.height * 0.36, width: w * 0.2, height: box.height * 0.36),
                        cornerRadius: w * 0.04)
        ctx.fill(shape.subtracting(door), with: .color(ink))
    }

    /// The PSP's SELECT, START and HOME keys: glossy black tabs, flat along the top and rounded below, the name in white.
    private static func pspTab(_ name: String, in rect: CGRect, pressed: Bool, _ ctx: GraphicsContext) {
        let tab = CGRect(x: rect.minX + 2, y: rect.midY - 11 + (pressed ? 0.8 : 0), width: rect.width - 4, height: 22)
        // Flat along the top, the underside one shallow curve from side to side.
        var shape = Path()
        shape.move(to: CGPoint(x: tab.minX + 2, y: tab.minY))
        shape.addLine(to: CGPoint(x: tab.maxX - 2, y: tab.minY))
        shape.addQuadCurve(to: CGPoint(x: tab.maxX, y: tab.minY + 4), control: CGPoint(x: tab.maxX, y: tab.minY))
        shape.addLine(to: CGPoint(x: tab.maxX, y: tab.minY + tab.height * 0.42))
        shape.addCurve(to: CGPoint(x: tab.minX, y: tab.minY + tab.height * 0.42),
                       control1: CGPoint(x: tab.maxX, y: tab.maxY + 3), control2: CGPoint(x: tab.minX, y: tab.maxY + 3))
        shape.addLine(to: CGPoint(x: tab.minX, y: tab.minY + 4))
        shape.addQuadCurve(to: CGPoint(x: tab.minX + 2, y: tab.minY), control: CGPoint(x: tab.minX, y: tab.minY))
        shape.closeSubpath()
        var shadow = ctx
        shadow.addFilter(.blur(radius: 1.2))
        shadow.fill(shape.offsetBy(dx: 0, dy: pressed ? 0.6 : 1.6), with: .color(.black.opacity(0.8)))
        ctx.fill(shape, with: .linearGradient(Gradient(colors: [Color(hex: pressed ? 0x1A1B1F : 0x2A2B31), Color(hex: 0x08080A)]),
                                             startPoint: CGPoint(x: tab.midX, y: tab.minY), endPoint: CGPoint(x: tab.midX, y: tab.maxY)))
        // A bright edge along the flat top where the light catches it.
        ctx.fill(Path(CGRect(x: tab.minX + 3, y: tab.minY, width: tab.width - 6, height: 1)), with: .color(.white.opacity(pressed ? 0.25 : 0.55)))
        ctx.stroke(shape, with: .color(.white.opacity(0.12)), lineWidth: 0.6)
        ctx.draw(Text(name).font(.system(size: 9, weight: .semibold)).tracking(0.3).foregroundStyle(.white.opacity(0.9)),
                 at: CGPoint(x: tab.midX, y: tab.midY - 1))
    }

    /// A mark moulded in the part's own plastic: a few shades darker than the part, standing slightly proud of it,
    /// so it catches a thin line of light along its top and casts a soft shadow below.
    static func moulded(_ shape: Path, on base: Color, pressed: Bool, _ ctx: GraphicsContext) {
        let dark = base.luminance < 0.2
        var shadow = ctx
        shadow.addFilter(.blur(radius: 0.9))
        shadow.fill(shape.offsetBy(dx: 0, dy: 1.3), with: .color(.black.opacity(dark ? 0.65 : (base.luminance < 0.4 ? 0.3 : 0.45))))
        ctx.fill(shape.offsetBy(dx: 0, dy: -0.6), with: .color(.white.opacity(dark ? 0.13 : 0.22)))
        // Mid-grey plastic (the N64 cross) only needs a slight shift to read.
        ctx.fill(shape, with: .color(base.mix(with: .black, by: dark ? 0.42 : (base.luminance < 0.4 ? 0.16 : 0.30))))
        if pressed { ctx.fill(shape, with: .color(.white.opacity(0.25))) }
    }

    /// Lettering moulded into a button, in the button's own plastic. See `moulded(_:on:pressed:_:)`.
    private static func mouldedLetter(_ text: String, size: CGFloat, on base: Color, at point: CGPoint, serif: Bool = false,
                                      condensed: Bool = false, compressed: Bool = false, _ ctx: GraphicsContext) {
        let dark = base.luminance < 0.2
        if compressed {
            // The N64's A, B and C: tall, narrow, heavy capitals sunk into the plastic, a darker shade of it, shaded
            // along their upper edge and lit along the lower one.
            let word = Text(text).font(.system(size: size, weight: .black).width(.compressed))
            ctx.draw(word.foregroundStyle(.black.opacity(dark ? 0.6 : 0.35)), at: CGPoint(x: point.x, y: point.y - 0.9))
            ctx.draw(word.foregroundStyle(.white.opacity(dark ? 0.12 : 0.30)), at: CGPoint(x: point.x, y: point.y + 0.9))
            ctx.draw(word.foregroundStyle(base.mix(with: .black, by: dark ? 0.45 : 0.34)), at: point)
            return
        }
        // The N64's lettering is an upright, very heavy serif.
        let font: Font = serif ? (UIFont(name: "Charter-Black", size: size) != nil ? .custom("Charter-Black", fixedSize: size)
                                  : .system(size: size, weight: .black, design: .serif))
            : .system(size: size, weight: .heavy)
        let word = Text(text).font(condensed ? font.width(.condensed) : font).tracking(condensed ? -0.2 : 0)
        var shadow = ctx
        shadow.addFilter(.blur(radius: 0.9))
        shadow.draw(word.foregroundStyle(.black.opacity(dark ? 0.7 : 0.5)), at: CGPoint(x: point.x, y: point.y + 1.3))
        ctx.draw(word.foregroundStyle(.white.opacity(dark ? 0.13 : 0.22)), at: CGPoint(x: point.x, y: point.y - 0.6))
        ctx.draw(word.foregroundStyle(base.mix(with: .black, by: dark ? 0.42 : (serif ? 0.24 : 0.30))), at: point)
    }

    /// Raised lettering: lit along its top edge, casting a short shadow below, as moulded or embossed text is.
    private static func legend(_ text: String, size: CGFloat, ink: Color, at point: CGPoint, emboss: Bool = true, italic: Bool = false,
                               anchor: UnitPoint = .center, weight: Font.Weight? = nil, _ ctx: GraphicsContext) {
        let font = Font.system(size: size, weight: weight ?? (italic ? .heavy : .bold))
        let word = Text(text).font(italic ? font.italic() : font).tracking(text.count > 2 ? 0.65 : 0)
        if emboss {
            let step = max(0.6, size * 0.07)
            var shade = ctx
            shade.addFilter(.blur(radius: step * 0.5))
            shade.draw(word.foregroundStyle(.black.opacity(0.55)), at: CGPoint(x: point.x, y: point.y + step * 1.3), anchor: anchor)
            ctx.draw(word.foregroundStyle(.white.opacity(ink.luminance > 0.6 ? 0.25 : 0.45)), at: CGPoint(x: point.x, y: point.y - step), anchor: anchor)
        }
        ctx.draw(word.foregroundStyle(ink), at: point, anchor: anchor)
    }

    /// A shoulder rocker seen from the front: a band of silver plastic standing above the housing's top edge.
    /// It is the housing's own outline lifted and shifted outwards, minus the housing, so it hugs the edge at full
    /// height along the top and tapers to nothing as the corner turns down into the side.
    private static func advanceShoulder(in rect: CGRect, right: Bool, pressed: Bool, housing: Path, _ ctx: GraphicsContext) {
        let lift: CGFloat = 28, spread: CGFloat = 20
        let travel: CGFloat = pressed ? 2.5 : 0
        let raised = housing.offsetBy(dx: right ? -spread : spread, dy: -lift + travel)
        // The inner end stops short of the display bridge, squared off with a rounded corner.
        let reach = CGRect(x: right ? rect.minX + 4 : rect.minX - 44, y: rect.minY, width: rect.width + 40, height: rect.height + 80)
        let shape = raised.subtracting(housing).intersection(Path(roundedRect: reach, cornerRadius: 28))
        let band = shape.boundingRect
        guard !band.isEmpty else { return }
        // Silver plastic, curving over its top towards the light.
        ctx.fill(shape, with: .linearGradient(
            Gradient(stops: [.init(color: .init(white: pressed ? 0.62 : 0.80), location: 0), .init(color: .init(white: pressed ? 0.74 : 0.95), location: 0.22),
                             .init(color: .init(white: pressed ? 0.62 : 0.84), location: 0.5), .init(color: .init(white: pressed ? 0.46 : 0.60), location: 1)]),
            startPoint: CGPoint(x: band.midX, y: band.minY), endPoint: CGPoint(x: band.midX, y: band.maxY)))
        ConsoleShellArtwork.innerShade(shape, color: .white.opacity(pressed ? 0.25 : 0.7), radius: 0.8, offset: CGSize(width: 0, height: 1.2), ctx)
        ConsoleShellArtwork.innerShade(shape, color: .black.opacity(0.25), radius: 2, offset: CGSize(width: right ? 2 : -2, height: -1), ctx)
        // The housing stands in front of the rocker and shades it where they meet.
        var shade = ctx
        shade.clip(to: shape)
        shade.addFilter(.blur(radius: 2.4))
        shade.stroke(housing, with: .color(.black.opacity(0.6)), lineWidth: 6)
        ctx.stroke(shape, with: .color(.black.opacity(0.32)), lineWidth: 0.6)
        // The letter sits on the band's widest stretch.
        let letterX = right ? rect.maxX - 161 : rect.minX + 161
        legend(right ? "R" : "L", size: 13, ink: .init(white: 0.34), at: CGPoint(x: letterX, y: rect.minY + 27 + travel), ctx)
    }

    /// A button: the hole in the shell, the cap's shadow inside it, and the domed cap riding just above the surface.
    @discardableResult
    private static func cap(in rect: CGRect, color: Color, pressed: Bool, halo: Bool = false, corner: CGFloat? = nil, _ ctx: GraphicsContext) -> CGRect {
        let radius = corner ?? min(rect.width, rect.height) * 0.5
        let well = ConsoleShellArtwork.rounded(rect, radius)
        if halo {
            // In clear plastic each hole has a pale moulded collar and a thick dark rim.
            let collar = rect.insetBy(dx: -4, dy: -4)
            ctx.fill(ConsoleShellArtwork.rounded(collar, radius + 4), with: .color(.white.opacity(0.14)))
            ctx.stroke(ConsoleShellArtwork.rounded(rect.insetBy(dx: -1, dy: -1), radius + 1), with: .color(.black.opacity(0.9)), lineWidth: 2.4)
        }
        // The shell's lower lip catches the light; the top of the hole falls into shadow.
        ctx.fill(well.offsetBy(dx: 0, dy: 1.1), with: .color(.white.opacity(0.30)))
        ctx.fill(well, with: .color(.black.opacity(0.78)))
        ConsoleShellArtwork.innerShade(well, color: .black.opacity(0.6), radius: 1.4, offset: CGSize(width: 0, height: 2), ctx)

        let gap = min(max(radius * 0.11, 1.3), 2.6)
        let lift: CGFloat = pressed ? 0.8 : -min(1.8, max(0.8, radius * 0.08))
        let top = rect.insetBy(dx: gap, dy: gap).offsetBy(dx: 0, dy: lift)
        let topRadius = max(0, radius - gap)
        let shape = ConsoleShellArtwork.rounded(top, topRadius)
        var shade = ctx
        shade.clip(to: well)
        shade.addFilter(.blur(radius: pressed ? 0.8 : 1.6))
        shade.fill(shape.offsetBy(dx: 0.4, dy: pressed ? 0.8 : 2.4), with: .color(.black.opacity(0.8)))
        if !pressed {
            // The skirt of the cap shows below its face while it stands proud.
            let skirt = shape.offsetBy(dx: 0, dy: 1.6)
            ctx.fill(skirt, with: .color(color))
            ctx.fill(skirt, with: .color(.black.opacity(0.38)))
        }
        ctx.fill(shape, with: .color(color))
        let lum = color.luminance
        let elongated = top.width > top.height * 1.45 || top.height > top.width * 1.45
        if elongated {
            ctx.fill(shape, with: .linearGradient(
                Gradient(stops: [.init(color: .white.opacity(pressed ? 0.10 : 0.30), location: 0), .init(color: .white.opacity(0.04), location: 0.45),
                                 .init(color: .black.opacity(0.18), location: 1)]),
                startPoint: CGPoint(x: top.midX, y: top.minY), endPoint: CGPoint(x: top.midX, y: top.maxY)))
        } else {
            let reach = max(top.width, top.height)
            ctx.fill(shape, with: .radialGradient(
                Gradient(stops: [.init(color: .white.opacity(pressed ? 0.10 : 0.26 + (1 - lum) * 0.06), location: 0),
                                 .init(color: .white.opacity(0.05), location: 0.38), .init(color: .clear, location: 0.62),
                                 .init(color: .black.opacity(0.24), location: 1)]),
                center: CGPoint(x: top.minX + top.width * 0.38, y: top.minY + top.height * 0.30), startRadius: 0, endRadius: reach * 0.82))
        }
        if pressed { ctx.fill(shape, with: .color(.black.opacity(0.12))) }
        // A lit upper rim and a shaded lower one.
        var rim = ctx
        rim.clip(to: shape)
        rim.stroke(shape, with: .linearGradient(
            Gradient(colors: [.white.opacity(pressed ? 0.25 : 0.70), .white.opacity(0.08), .black.opacity(0.40)]),
            startPoint: CGPoint(x: top.midX, y: top.minY), endPoint: CGPoint(x: top.midX, y: top.maxY)), lineWidth: 2)
        if !pressed {
            // A soft specular glint where the light meets the dome.
            var glint = ctx
            glint.clip(to: shape)
            glint.addFilter(.blur(radius: max(0.8, top.height * 0.05)))
            let spot = elongated
                ? CGRect(x: top.minX + top.height * 0.4, y: top.minY + top.height * 0.12, width: top.width - top.height * 0.8, height: top.height * 0.22)
                : CGRect(x: top.minX + top.width * 0.2, y: top.minY + top.height * 0.12, width: top.width * 0.36, height: top.height * 0.2)
            glint.fill(Path(ellipseIn: spot), with: .color(.white.opacity(0.28 + (1 - lum) * 0.12)))
        }
        ctx.stroke(shape, with: .color(.black.opacity(0.28)), lineWidth: 0.6)
        return top
    }

    static func dpad(in rect: CGRect, color: Color, bits: UInt32, segmented: Bool = false, outline: Bool = false, well: Bool = true,
                     crystal: Bool = false, disc: Bool = false, engraved: Bool = false, framed: Bool = false, ridged: Bool = false,
                     lined: Bool = false, rounded: Bool = false, paleLines: Bool = false, cube: Bool = false, hollowArrows: Bool = false,
                     joyCon: Bool = false, housing: Color? = nil, tint: Color? = nil,
                     _ ctx: GraphicsContext) {
        let r = rect.fitting(aspect: 1)
        let d = r.width
        func down(_ button: RetroPad) -> CGFloat { bits & button.bit != 0 ? 1 : 0 }
        // Arm width against the full span, measured from photos: Wii Remote 0.31, 3DS 0.33, others 0.35.
        // On a clear 3DS shell the cross also carries a black rim, so its arms are cut narrower to keep the same look.
        let a = d * 0.41, b = d * (rounded ? 0.127 : paleLines ? (crystal ? 0.118 : 0.133) : 0.145)
        let points = [CGPoint(x: -b, y: -a), CGPoint(x: b, y: -a), CGPoint(x: b, y: -b), CGPoint(x: a, y: -b),
                      CGPoint(x: a, y: b), CGPoint(x: b, y: b), CGPoint(x: b, y: a), CGPoint(x: -b, y: a),
                      CGPoint(x: -b, y: b), CGPoint(x: -a, y: b), CGPoint(x: -a, y: -b), CGPoint(x: -b, y: -b)]
        if outline {
            var c = ctx
            c.translateBy(x: r.midX, y: r.midY)
            // The glass cross fills its frame, with arms clearly longer than they are wide (0.30 of the span) and
            // only slightly rounded ends, so it reads as a d-pad rather than a plus sign.
            let ga = d * 0.46, gb = d * 0.14
            let glassPoints = [CGPoint(x: -gb, y: -ga), CGPoint(x: gb, y: -ga), CGPoint(x: gb, y: -gb), CGPoint(x: ga, y: -gb),
                               CGPoint(x: ga, y: gb), CGPoint(x: gb, y: gb), CGPoint(x: gb, y: ga), CGPoint(x: -gb, y: ga),
                               CGPoint(x: -gb, y: gb), CGPoint(x: -ga, y: gb), CGPoint(x: -ga, y: -gb), CGPoint(x: -gb, y: -gb)]
            let cross = roundedPolygon(glassPoints, radius: d * 0.035)
            glass(cross, in: cross.boundingRect, pressed: false, tint: tint, c)
            // A faint round dimple in the middle.
            let dimple = Path(ellipseIn: CGRect(x: -d * 0.075, y: -d * 0.075, width: d * 0.15, height: d * 0.15))
            c.fill(dimple, with: .linearGradient(Gradient(colors: [.black.opacity(0.16), .white.opacity(0.10)]),
                                                 startPoint: CGPoint(x: 0, y: -d * 0.075), endPoint: CGPoint(x: 0, y: d * 0.075)))
            for (i, direction) in [RetroPad.up, .right, .down, .left].enumerated() {
                var arm = c
                arm.rotate(by: .degrees(Double(i) * 90))
                let pressed = down(direction) > 0
                if pressed {
                    var lit = arm
                    lit.clip(to: cross)
                    lit.fill(Path(CGRect(x: -gb, y: -ga, width: 2 * gb, height: ga - gb)), with: .color(.white.opacity(0.32)))
                }
                let mark = roundedPolygon([CGPoint(x: -d * 0.048, y: -d * 0.28), CGPoint(x: 0, y: -d * 0.35),
                                           CGPoint(x: d * 0.048, y: -d * 0.28)], radius: 0.8)
                arm.fill(mark.offsetBy(dx: 0, dy: 0.6), with: .color(.black.opacity(0.5)))
                arm.fill(mark, with: .color(.white.opacity(pressed ? 1 : 0.85)))
            }
            return
        }
        if disc {
            genesisPad(in: r, color: color, bits: bits, housing: housing, ctx)
            return
        }
        if joyCon {
            // The left Joy-Con: four separate round buttons, each with a small triangle pointing its way.
            let side = d * 0.36, reach = d * 0.32
            for (index, direction) in [RetroPad.up, .right, .down, .left].enumerated() {
                let angle = Double(index) * .pi / 2
                let center = CGPoint(x: r.midX + CGFloat(sin(angle)) * reach, y: r.midY - CGFloat(cos(angle)) * reach)
                let button = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                let pressed = down(direction) > 0
                let top = cap(in: button, color: color, pressed: pressed, halo: crystal, ctx)
                if !crystal { ctx.stroke(Path(ellipseIn: button.insetBy(dx: -0.4, dy: -0.4)), with: .color(Color(hex: 0x111214).opacity(0.8)), lineWidth: 1.2) }
                var arrow = ctx
                arrow.translateBy(x: top.midX, y: top.midY)
                arrow.rotate(by: .radians(angle))
                let t = top.width * 0.17
                var tri = Path()
                tri.move(to: CGPoint(x: 0, y: -t)); tri.addLine(to: CGPoint(x: t * 0.95, y: t * 0.65)); tri.addLine(to: CGPoint(x: -t * 0.95, y: t * 0.65))
                tri.closeSubpath()
                arrow.fill(tri, with: .color(color.mix(with: .white, by: pressed ? 0.6 : 0.42)))
            }
            return
        }
        if segmented {
            // Four separate keys sit in one cross-shaped recess.
            var c = ctx
            c.translateBy(x: r.midX, y: r.midY)
            let recess = roundedPolygon(points.map { CGPoint(x: $0.x * 1.12, y: $0.y * 1.06) }, radius: d * 0.05)
            // A shallow cut in the shell's own plastic, not a dark well: the keys stand in the grey.
            c.fill(recess, with: .color(.black.opacity(0.06)))
            ConsoleShellArtwork.innerShade(recess, color: .black.opacity(0.28), radius: 1.4, offset: CGSize(width: 0, height: 1.8), c)
            // Broad keys that nearly meet in the middle, as on the pad.
            let key = roundedPolygon([CGPoint(x: -0.155 * d, y: -0.47 * d), CGPoint(x: 0.155 * d, y: -0.47 * d),
                                      CGPoint(x: 0.155 * d, y: -0.21 * d), CGPoint(x: 0, y: -0.075 * d),
                                      CGPoint(x: -0.155 * d, y: -0.21 * d)], radius: 4)
            for (i, direction) in [RetroPad.up, .right, .down, .left].enumerated() {
                var k = c
                k.rotate(by: .degrees(Double(i) * 90))
                let pressed = down(direction) > 0
                // The light stays above the pad, whichever way this key faces.
                let angle = -Double(i) * .pi / 2
                let lightDown = CGSize(width: -sin(angle) * 1.6, height: cos(angle) * 1.6)
                let shape = key.offsetBy(dx: 0, dy: pressed ? d * 0.012 : 0)
                k.fill(shape, with: .color(color))
                k.fill(shape, with: .color(.black.opacity(pressed ? 0.22 : 0)))
                ConsoleShellArtwork.innerShade(shape, color: .white.opacity(pressed ? 0.12 : 0.40), radius: 0.9, offset: lightDown, k)
                ConsoleShellArtwork.innerShade(shape, color: .black.opacity(0.35), radius: 1.2,
                                               offset: CGSize(width: -lightDown.width, height: -lightDown.height), k)
                let arrow = roundedPolygon([CGPoint(x: -d * 0.045, y: -d * 0.29), CGPoint(x: 0, y: -d * 0.345),
                                            CGPoint(x: d * 0.045, y: -d * 0.29)], radius: 0.6)
                if hollowArrows {
                    // A thin outlined triangle printed in white, as on the PSP.
                    let tri = roundedPolygon([CGPoint(x: -d * 0.055, y: -d * 0.255), CGPoint(x: 0, y: -d * 0.335),
                                              CGPoint(x: d * 0.055, y: -d * 0.255)], radius: 0.4)
                    k.stroke(tri, with: .color(.white.opacity(down(direction) > 0 ? 1 : 0.85)), style: StrokeStyle(lineWidth: max(1, d * 0.012), lineJoin: .round))
                    continue
                }
                let tone = color.luminance < 0.45 ? color.mix(with: .white, by: 0.42) : color.mix(with: .black, by: 0.38)
                k.fill(arrow.offsetBy(dx: lightDown.width * 0.7, dy: lightDown.height * 0.7), with: .color(.black.opacity(0.45)))
                k.fill(arrow.offsetBy(dx: -lightDown.width * 0.4, dy: -lightDown.height * 0.4), with: .color(.white.opacity(0.45)))
                k.fill(arrow, with: .color(tone))
            }
            return
        }
        if framed {
            // The NES cross sits in a pale cross-shaped frame, a dark gap between them.
            var f = ctx
            f.translateBy(x: r.midX, y: r.midY)
            let base = roundedPolygon(points, radius: d * 0.04)
            let frame = base.union(base.strokedPath(StrokeStyle(lineWidth: d * 0.13, lineJoin: .miter)))
            let gap = base.union(base.strokedPath(StrokeStyle(lineWidth: d * 0.045, lineJoin: .miter)))
            var shadow = f
            shadow.addFilter(.blur(radius: 1.2))
            shadow.fill(frame.offsetBy(dx: 0, dy: 1.6), with: .color(.black.opacity(0.6)))
            f.fill(frame, with: .linearGradient(Gradient(colors: [Color(hex: 0xE6E5E1), Color(hex: 0xC6C5C1)]),
                                                startPoint: CGPoint(x: 0, y: -d / 2), endPoint: CGPoint(x: 0, y: d / 2)))
            ConsoleShellArtwork.innerShade(frame, color: .white.opacity(0.85), radius: 0.7, offset: CGSize(width: 0, height: 1.2), f)
            f.fill(gap, with: .color(.black.opacity(0.88)))
        } else if well && !crystal && engraved {
            // A wide, barely sunk hollow, as on the N64 pad.
            let dish = Path(ellipseIn: r.insetBy(dx: -r.width * 0.06, dy: -r.width * 0.06))
            ctx.fill(dish.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(0.32)))
            ctx.fill(dish, with: .color(.black.opacity(0.06)))
            ConsoleShellArtwork.innerShade(dish, color: .black.opacity(0.22), radius: 3, offset: CGSize(width: 0, height: 3), ctx)
        } else if well && !crystal && cube {
            // A shallow round hollow in the shell's own plastic.
            let dish = Path(ellipseIn: r.insetBy(dx: -r.width * 0.04, dy: -r.width * 0.04))
            ctx.fill(dish.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(0.22)))
            ctx.fill(dish, with: .color(.black.opacity(0.10)))
            ConsoleShellArtwork.innerShade(dish, color: .black.opacity(0.3), radius: 2.6, offset: CGSize(width: 0, height: 2.6), ctx)
        } else if well && !crystal {
            // A shallow dish: its upper slope faces away from the light.
            let dish = Path(ellipseIn: r)
            ctx.fill(dish.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(0.24)))
            ctx.fill(dish, with: .linearGradient(Gradient(colors: [.black.opacity(0.42), .black.opacity(0.16)]),
                                                 startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
            ConsoleShellArtwork.innerShade(dish, color: .black.opacity(0.32), radius: 2.6, offset: CGSize(width: 0, height: 2.6), ctx)
        }
        var c = ctx
        c.translateBy(x: r.midX, y: r.midY)
        // The Wii Remote's cross has soft, well-rounded arm ends.
        let cross = roundedPolygon(points, radius: d * (rounded ? 0.045 : 0.034))
        let dx = down(.right) - down(.left), dy = down(.down) - down(.up)
        var shadow = c
        shadow.addFilter(.blur(radius: bits == 0 ? 2.4 : 1.6))
        shadow.fill(cross.offsetBy(dx: 0.6 + dx, dy: (bits == 0 ? 3 : 2) + dy), with: .color(.black.opacity(0.75)))
        if crystal {
            // A pale collar and a thick black rim round the cross, as moulded into clear shells.
            c.stroke(cross, with: .color(.white.opacity(0.16)), lineWidth: paleLines ? 8 : 11)
            c.stroke(cross, with: .color(.black.opacity(0.92)), lineWidth: paleLines ? 3.5 : 6)
        }
        if cube && !crystal {
            // The GameCube cross stands in a dark slot cut to its shape.
            c.stroke(cross, with: .color(.black.opacity(0.78)), lineWidth: max(3, d * 0.05))
        }
        if lined && !crystal {
            // The DS Lite cross: pale plastic edged with a thin dark outline where it meets the shell.
            c.stroke(cross, with: .color(Color(hex: 0x2E3036)), lineWidth: paleLines ? max(1.0, d * 0.014) : max(2.2, d * (rounded ? 0.025 : 0.04)))
        }
        if engraved && color.luminance > 0.18 {
            // The N64 cross: mid grey plastic edged with a dark rim where it meets the dish.
            c.stroke(cross, with: .color(Color(hex: 0x2A2B30)), lineWidth: 5)
        }
        c.translateBy(x: dx * 1.8, y: dy * 1.8 - (bits == 0 ? 1.2 : 0))
        // The cross is a thick part: its lower side wall shows beneath the top face.
        let wall = cross.offsetBy(dx: 0, dy: 2)
        c.fill(wall, with: .color(color))
        c.fill(wall, with: .color(.black.opacity(0.42)))
        c.fill(cross, with: .color(color))
        let area = cross.boundingRect
        c.fill(cross, with: .linearGradient(Gradient(colors: [.white.opacity(0.16), .clear, .black.opacity(0.16)]),
                                            startPoint: CGPoint(x: area.minX, y: area.minY), endPoint: CGPoint(x: area.maxX, y: area.maxY)))
        // The pressed arm dips; the one opposite rises into the light.
        for (direction, end) in [(RetroPad.up, CGRect(x: -b, y: -a, width: 2 * b, height: a - b)),
                                 (.down, CGRect(x: -b, y: b, width: 2 * b, height: a - b)),
                                 (.left, CGRect(x: -a, y: -b, width: a - b, height: 2 * b)),
                                 (.right, CGRect(x: b, y: -b, width: a - b, height: 2 * b))] where down(direction) > 0 {
            var arm = c
            arm.clip(to: cross)
            arm.fill(Path(end), with: .color(.black.opacity(0.20)))
        }
        ConsoleShellArtwork.innerShade(cross, color: .white.opacity(0.48), radius: 0.9, offset: CGSize(width: 0, height: 1.5), c)
        ConsoleShellArtwork.innerShade(cross, color: .black.opacity(0.32), radius: 1.3, offset: CGSize(width: 0, height: -1.8), c)
        c.stroke(cross, with: .color(.black.opacity(0.35)), lineWidth: 0.6)
        // The centre dimple, a concave hollow: shaded above, lit below.
        let pivot = CGRect(x: -d * 0.085, y: -d * 0.085, width: d * 0.17, height: d * 0.17)
        if (framed || ridged) && !crystal {
            // Glossy black plastic: a broad soft reflection across the upper left of the cross, and a polished
            // concave dimple with a small highlight in the middle.
            var gloss = c
            gloss.clip(to: cross)
            gloss.fill(cross, with: .linearGradient(Gradient(stops: [.init(color: .white.opacity(0.20), location: 0), .init(color: .white.opacity(0.05), location: 0.42),
                                                                      .init(color: .clear, location: 0.6)]),
                                                    startPoint: CGPoint(x: -d * 0.4, y: -d * 0.4), endPoint: CGPoint(x: d * 0.3, y: d * 0.3)))
            let dimple = Path(ellipseIn: pivot.insetBy(dx: -d * 0.01, dy: -d * 0.01))
            c.fill(dimple, with: .radialGradient(Gradient(colors: [.black.opacity(0.75), .black.opacity(0.35)]), center: CGPoint(x: -d * 0.02, y: -d * 0.02),
                                                 startRadius: 0, endRadius: d * 0.1))
            ConsoleShellArtwork.innerShade(dimple, color: .white.opacity(0.22), radius: 0.8, offset: CGSize(width: 0, height: -1.2), c)
            c.fill(Path(ellipseIn: CGRect(x: -d * 0.045, y: -d * 0.05, width: d * 0.035, height: d * 0.022)), with: .color(.white.opacity(0.55)))
        } else if engraved {
            moulded(Path(ellipseIn: pivot.insetBy(dx: -d * 0.012, dy: -d * 0.012)), on: color, pressed: false, c)
        } else if !crystal && !lined { c.fill(Path(ellipseIn: pivot), with: .linearGradient(Gradient(colors: [.black.opacity(0.26), .white.opacity(0.14)]),
                                                             startPoint: CGPoint(x: pivot.minX, y: pivot.minY), endPoint: CGPoint(x: pivot.maxX, y: pivot.maxY))) }
        for (i, direction) in [RetroPad.up, .right, .down, .left].enumerated() {
            var arm = c
            arm.rotate(by: .degrees(Double(i) * 90))
            if ridged && !crystal {
                // The Game Boy cross: no arrows, three grip ridges moulded across each arm near its end.
                let angle = -Double(i) * .pi / 2
                let toLight = CGSize(width: sin(angle) * 0.7, height: -cos(angle) * 0.7)
                for step in 0..<3 {
                    let y = -d * (0.255 + CGFloat(step) * 0.045)
                    var ridge = Path()
                    ridge.move(to: CGPoint(x: -d * 0.095, y: y))
                    ridge.addLine(to: CGPoint(x: d * 0.095, y: y))
                    arm.stroke(ridge.offsetBy(dx: -toLight.width, dy: -toLight.height), with: .color(.black.opacity(0.75)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    arm.stroke(ridge, with: .color(color.mix(with: .white, by: down(direction) > 0 ? 0.04 : 0.10)), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    arm.stroke(ridge.offsetBy(dx: toLight.width, dy: toLight.height), with: .color(.white.opacity(0.22)), style: StrokeStyle(lineWidth: 0.5, lineCap: .round))
                }
                continue
            }
            if cube && !crystal {
                // Outlined arrows moulded into the cross, and nothing else.
                let tri = roundedPolygon([CGPoint(x: -d * 0.055, y: -d * 0.26), CGPoint(x: 0, y: -d * 0.345),
                                          CGPoint(x: d * 0.055, y: -d * 0.26)], radius: 0.6)
                arm.stroke(tri.offsetBy(dx: 0, dy: 0.6), with: .color(.white.opacity(0.5)), lineWidth: 1)
                arm.stroke(tri, with: .color(color.mix(with: .black, by: down(direction) > 0 ? 0.45 : 0.35)), lineWidth: 1)
                continue
            }
            if lined && paleLines && !crystal {
                // The 3DS cross: a short pale line printed across the middle of each arm.
                var mark = Path()
                mark.move(to: CGPoint(x: 0, y: -d * 0.215))
                mark.addLine(to: CGPoint(x: 0, y: -d * 0.315))
                let style = StrokeStyle(lineWidth: max(1.3, d * 0.022), lineCap: .round)
                arm.stroke(mark.offsetBy(dx: 0, dy: 0.6), with: .color(.black.opacity(0.18)), style: style)
                arm.stroke(mark, with: .color(.white.opacity(down(direction) > 0 ? 0.6 : 0.82)), style: style)
                continue
            }
            if lined && !crystal {
                // A single groove along each arm instead of an arrow: shaded on the side facing the light, lit on
                // the other.
                let angle = -Double(i) * .pi / 2
                let toLight = CGSize(width: sin(angle) * 0.8, height: -cos(angle) * 0.8)
                var groove = Path()
                groove.move(to: CGPoint(x: 0, y: -d * 0.19))
                groove.addLine(to: CGPoint(x: 0, y: -d * 0.335))
                let style = StrokeStyle(lineWidth: max(1.4, d * 0.016), lineCap: .round)
                let dark = color.luminance < 0.3
                arm.stroke(groove.offsetBy(dx: -toLight.width, dy: -toLight.height), with: .color(.white.opacity(dark ? 0.22 : 0.55)), style: style)
                // On dark plastic the groove reads as a lighter line.
                arm.stroke(groove, with: .color(dark ? color.mix(with: .white, by: 0.30) : color.mix(with: .black, by: down(direction) > 0 ? 0.62 : 0.55)), style: style)
                continue
            }
            if framed && !crystal {
                // Outlined arrows, stem and head, moulded into the black cross.
                let w = d * 0.034, h = d * 0.085
                let arrow = roundedPolygon([CGPoint(x: 0, y: -d * 0.36), CGPoint(x: h, y: -d * 0.275), CGPoint(x: w, y: -d * 0.275),
                                            CGPoint(x: w, y: -d * 0.20), CGPoint(x: -w, y: -d * 0.20), CGPoint(x: -w, y: -d * 0.275),
                                            CGPoint(x: -h, y: -d * 0.275)], radius: 0.5)
                // Raised ridges in the same black plastic: shadowed on the side away from the light, with a thin
                // specular line where the ridge faces it.
                let angle = -Double(i) * .pi / 2
                let toLight = CGSize(width: sin(angle) * 0.7, height: -cos(angle) * 0.7)
                var shade = arm
                shade.addFilter(.blur(radius: 0.6))
                shade.stroke(arrow.offsetBy(dx: -toLight.width * 1.4, dy: -toLight.height * 1.4), with: .color(.black.opacity(0.85)), lineWidth: 1.8)
                arm.stroke(arrow, with: .color(color.mix(with: .white, by: down(direction) > 0 ? 0.04 : 0.10)), lineWidth: 1.7)
                arm.stroke(arrow.offsetBy(dx: toLight.width, dy: toLight.height), with: .color(.white.opacity(down(direction) > 0 ? 0.18 : 0.38)), lineWidth: 0.6)
                continue
            }
            if engraved {
                // Large arrows moulded into the cross in its own plastic, a few shades darker, standing slightly proud.
                let mark = roundedPolygon([CGPoint(x: -d * 0.075, y: -d * 0.24), CGPoint(x: 0, y: -d * 0.345),
                                           CGPoint(x: d * 0.075, y: -d * 0.24)], radius: 1.0)
                moulded(mark, on: color, pressed: down(direction) > 0, arm)
                continue
            }
            if crystal {
                // Printed light bars along each arm.
                let bar = ConsoleShellArtwork.rounded(CGRect(x: -d * 0.022, y: -d * 0.355, width: d * 0.044, height: d * 0.17), d * 0.022)
                arm.fill(bar, with: .color(.white.opacity(down(direction) > 0 ? 0.95 : 0.78)))
                continue
            }
            let mark = roundedPolygon([CGPoint(x: -d * 0.04, y: -d * 0.275), CGPoint(x: 0, y: -d * 0.325),
                                       CGPoint(x: d * 0.04, y: -d * 0.275)], radius: 0.6)
            // Raised arrows: lit on top, shadowed below, a shade off the cross's own colour.
            let tone = color.luminance < 0.45 ? color.mix(with: .white, by: 0.42) : color.mix(with: .black, by: 0.38)
            arm.fill(mark.offsetBy(dx: 0, dy: 1.1), with: .color(.black.opacity(0.45)))
            arm.fill(mark.offsetBy(dx: 0, dy: -0.7), with: .color(.white.opacity(0.5)))
            arm.fill(mark, with: .color(down(direction) > 0 ? .white.opacity(0.9) : tone))
        }
    }

    /// The Genesis rocker: a round pad with a moulded cross, in a dark ring printed with red arrows and pale dots.
    /// `housing` is the shell's colour on clear shells: the ring and its bezel are moulded in it instead of black.
    private static func genesisPad(in r: CGRect, color: Color, bits: UInt32, housing: Color? = nil, _ ctx: GraphicsContext) {
        func tone(_ black: UInt32, _ shade: CGFloat) -> Color { housing.map { $0.mix(with: .black, by: shade) } ?? Color(hex: black) }
        func down(_ button: RetroPad) -> CGFloat { bits & button.bit != 0 ? 1 : 0 }
        let d = r.width
        let c = CGPoint(x: r.midX, y: r.midY)
        func circle(_ radius: CGFloat) -> Path { Path(ellipseIn: CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)) }
        // The outer ring: polished black plastic with a bright reflection along its upper left.
        let ring = circle(d * 0.5)
        var shadow = ctx
        shadow.addFilter(.blur(radius: 2.5))
        shadow.fill(ring.offsetBy(dx: 0, dy: 2.5), with: .color(.black.opacity(0.7)))
        ctx.fill(ring, with: .linearGradient(Gradient(colors: [tone(0x26262B, 0.05), tone(0x0C0C0E, 0.40)]),
                                             startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
        ConsoleShellArtwork.innerShade(ring, color: .white.opacity(0.30), radius: 0.9, offset: CGSize(width: 0, height: 1.4), ctx)
        // Red arrows on the four directions, pale dots between them.
        for i in 0..<8 {
            let angle = Double(i) * .pi / 4 - .pi / 2
            let p = CGPoint(x: c.x + cos(angle) * d * 0.445, y: c.y + sin(angle) * d * 0.445)
            if i % 2 == 0 {
                var a = ctx
                a.translateBy(x: p.x, y: p.y)
                a.rotate(by: .radians(angle + .pi / 2))
                let s = d * 0.04
                var tri = Path()
                tri.move(to: CGPoint(x: 0, y: -s)); tri.addLine(to: CGPoint(x: s, y: s * 0.8)); tri.addLine(to: CGPoint(x: -s, y: s * 0.8)); tri.closeSubpath()
                a.fill(tri, with: .color(.white.opacity(0.92)))
            } else {
                let dot = CGRect(x: p.x - d * 0.011, y: p.y - d * 0.011, width: d * 0.022, height: d * 0.022)
                ctx.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.8)))
            }
        }
        // A thick polished bezel round the rocker, catching its own highlight.
        let bezel = circle(d * 0.385)
        ctx.fill(bezel.offsetBy(dx: 0, dy: 1), with: .color(.black.opacity(0.8)))
        ctx.fill(bezel, with: .linearGradient(Gradient(colors: [tone(0x3A3A40, 0.0), tone(0x050506, 0.55), tone(0x1C1C20, 0.35)]),
                                              startPoint: CGPoint(x: c.x - d * 0.25, y: c.y - d * 0.35), endPoint: CGPoint(x: c.x + d * 0.2, y: c.y + d * 0.38)))
        // A thin polished rim catches the light all round the recess.
        ctx.stroke(circle(d * 0.34), with: .linearGradient(Gradient(colors: [.white.opacity(0.55), .white.opacity(0.12), .white.opacity(0.30)]),
                                                         startPoint: CGPoint(x: c.x - d * 0.3, y: c.y - d * 0.3), endPoint: CGPoint(x: c.x + d * 0.3, y: c.y + d * 0.3)),
                   lineWidth: 1.4)
        // The recess inside the bezel, and in it a large cross rocking towards the pressed direction.
        let well = circle(d * 0.335)
        ctx.fill(well, with: .linearGradient(Gradient(colors: [tone(0x0B0B0C, 0.62), tone(0x1A1A1C, 0.48)]),
                                             startPoint: CGPoint(x: c.x, y: c.y - d * 0.33), endPoint: CGPoint(x: c.x, y: c.y + d * 0.33)))
        ConsoleShellArtwork.innerShade(well, color: .black.opacity(0.7), radius: 2, offset: CGSize(width: 0, height: 2), ctx)
        let dx = down(.right) - down(.left), dy = down(.down) - down(.up)
        let centre = CGPoint(x: c.x + dx * 1.2, y: c.y + dy * 1.2)
        // One moulded piece, its arms reaching almost to the rim.
        let a = d * 0.315, b = d * 0.112
        let shape = roundedPolygon([CGPoint(x: -b, y: -a), CGPoint(x: b, y: -a), CGPoint(x: b, y: -b), CGPoint(x: a, y: -b),
                                    CGPoint(x: a, y: b), CGPoint(x: b, y: b), CGPoint(x: b, y: a), CGPoint(x: -b, y: a),
                                    CGPoint(x: -b, y: b), CGPoint(x: -a, y: b), CGPoint(x: -a, y: -b), CGPoint(x: -b, y: -b)]
            .map { CGPoint(x: $0.x + centre.x, y: $0.y + centre.y) }, radius: d * 0.03)
        var lift = ctx
        lift.addFilter(.blur(radius: 1.6))
        lift.fill(shape.offsetBy(dx: 0, dy: bits == 0 ? 2.4 : 1.2), with: .color(.black.opacity(0.85)))
        ctx.fill(shape, with: .linearGradient(Gradient(colors: [color.mix(with: .white, by: 0.08), color.mix(with: .black, by: 0.2)]),
                                              startPoint: CGPoint(x: centre.x, y: centre.y - a), endPoint: CGPoint(x: centre.x, y: centre.y + a)))
        if dx != 0 || dy != 0 {
            var tilt = ctx
            tilt.clip(to: shape)
            tilt.fill(shape, with: .radialGradient(Gradient(colors: [.black.opacity(0.3), .clear]),
                                                   center: CGPoint(x: centre.x + dx * a * 0.7, y: centre.y + dy * a * 0.7), startRadius: 0, endRadius: a))
        }
        ConsoleShellArtwork.innerShade(shape, color: .white.opacity(0.22), radius: 0.8, offset: CGSize(width: 0, height: 1.2), ctx)
        ConsoleShellArtwork.innerShade(shape, color: .black.opacity(0.45), radius: 1, offset: CGSize(width: 0, height: -1.4), ctx)
        ctx.stroke(shape, with: .color(.black.opacity(0.6)), lineWidth: 0.8)
        // Small moulded triangles in the corners between the arms, pointing outwards.
        for i in 0..<4 {
            let angle = Double(i) * .pi / 2 - .pi / 4
            var t = ctx
            t.translateBy(x: c.x + cos(angle) * d * 0.215, y: c.y + sin(angle) * d * 0.215)
            t.rotate(by: .radians(angle + .pi / 2))
            let sz = d * 0.022
            var tri = Path()
            tri.move(to: CGPoint(x: 0, y: -sz)); tri.addLine(to: CGPoint(x: sz, y: sz * 0.75)); tri.addLine(to: CGPoint(x: -sz, y: sz * 0.75)); tri.closeSubpath()
            t.fill(tri, with: .color(.black.opacity(0.9)))
            t.fill(tri.offsetBy(dx: 0, dy: 0.6), with: .color(.white.opacity(0.08)))
        }
        // A shallow concave hub.
        let hub = CGRect(x: centre.x - b * 0.62, y: centre.y - b * 0.62, width: b * 1.24, height: b * 1.24)
        ctx.fill(Path(ellipseIn: hub), with: .linearGradient(Gradient(colors: [.black.opacity(0.55), .white.opacity(0.08)]),
                                                             startPoint: CGPoint(x: hub.midX, y: hub.minY), endPoint: CGPoint(x: hub.midX, y: hub.maxY)))
    }

    static func faceRecess(_ controls: [ConsoleSkinLayout.Control], system: GameSystem, style: PadStyle? = nil, in ctx: GraphicsContext) {
        if system == .snes, controls.count == 4,
           let x = controls.first(where: { $0.id == "X" }), let y = controls.first(where: { $0.id == "Y" }),
           let a = controls.first(where: { $0.id == "A" }), let b = controls.first(where: { $0.id == "B" }) {
            // The Super NES face: a round plate a shade darker than the shell, sunk into it, with two raised
            // channels at 45 degrees, Y to X and B to A, each carrying its pair of buttons.
            func mid(_ c: ConsoleSkinLayout.Control) -> CGPoint { CGPoint(x: c.frame.midX, y: c.frame.midY) }
            let centre = CGPoint(x: (mid(x).x + mid(b).x + mid(y).x + mid(a).x) / 4, y: (mid(x).y + mid(b).y + mid(y).y + mid(a).y) / 4)
            let d = x.frame.width
            let radius = hypot(mid(x).x - centre.x, mid(x).y - centre.y) + d * 0.5 + d * 0.30
            let plateRect = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
            let plate = Path(ellipseIn: plateRect)
            let shell = style?.shell?.first ?? Color(hex: 0xD3CFD8)
            let clear = style?.translucentResin == true
            ctx.fill(plate.offsetBy(dx: 0, dy: 1.3), with: .color(.white.opacity(clear ? 0.18 : 0.45)))
            ctx.fill(plate, with: .color(shell.mix(with: Color(hex: 0x5E587A), by: clear ? 0.30 : 0.30)))
            ctx.fill(plate, with: .linearGradient(Gradient(colors: [.black.opacity(0.06), .white.opacity(0.05)]),
                                                  startPoint: CGPoint(x: centre.x, y: plateRect.minY), endPoint: CGPoint(x: centre.x, y: plateRect.maxY)))
            ConsoleShellArtwork.innerShade(plate, color: .black.opacity(0.38), radius: 2.6, offset: CGSize(width: 0, height: 2.6), ctx)
            for (from, to) in [(y, x), (b, a)] {
                var line = Path()
                line.move(to: mid(from))
                line.addLine(to: mid(to))
                let channel = line.strokedPath(StrokeStyle(lineWidth: d + 14, lineCap: .round))
                let box = channel.boundingRect
                var shadow = ctx
                shadow.addFilter(.blur(radius: 2.2))
                shadow.fill(channel.offsetBy(dx: 0, dy: 2.2), with: .color(.black.opacity(0.32)))
                ctx.fill(channel, with: .linearGradient(Gradient(colors: [shell.mix(with: .white, by: 0.22), shell.mix(with: .black, by: 0.04)]),
                                                        startPoint: CGPoint(x: box.midX, y: box.minY), endPoint: CGPoint(x: box.midX, y: box.maxY)))
                ConsoleShellArtwork.innerShade(channel, color: .white.opacity(0.55), radius: 0.8, offset: CGSize(width: 0, height: 1.2), ctx)
                ConsoleShellArtwork.innerShade(channel, color: .black.opacity(0.16), radius: 1.5, offset: CGSize(width: 0, height: -1.5), ctx)
                ctx.stroke(channel, with: .color(.black.opacity(0.22)), lineWidth: 0.7)
            }
            return
        }
        if system == .nes, style?.usesButtonColors == true {
            // Each red button stands in a pale square tile.
            for control in controls {
                let tile = control.frame.insetBy(dx: -control.frame.width * 0.13, dy: -control.frame.width * 0.13)
                let path = ConsoleShellArtwork.rounded(tile, 4)
                var shadow = ctx
                shadow.addFilter(.blur(radius: 1.2))
                shadow.fill(path.offsetBy(dx: 0, dy: 1.6), with: .color(.black.opacity(0.6)))
                ctx.fill(path, with: ConsoleShellArtwork.gradient([Color(hex: 0xE6E5E1), Color(hex: 0xC8C7C3)], in: tile))
                ConsoleShellArtwork.innerShade(path, color: .white.opacity(0.85), radius: 0.7, offset: CGSize(width: 0, height: 1.2), ctx)
                ConsoleShellArtwork.innerShade(path, color: .black.opacity(0.22), radius: 1, offset: CGSize(width: 0, height: -1.2), ctx)
            }
            return
        }
        if system == .n64, style?.usesButtonColors == true {
            let shell = style?.shell?.first ?? Color(hex: 0xD4D4D8)
            let cs = controls.filter { $0.id.hasPrefix("C ") }
            if cs.count == 4 {
                // The C buttons stand in a shallow rounded-diamond hollow with a C moulded in its middle.
                let box = cs.reduce(CGRect.null) { $0.union($1.frame) }
                let centre = CGPoint(x: box.midX, y: box.midY)
                let side = box.width * 0.60
                var plate = ctx
                plate.translateBy(x: centre.x, y: centre.y)
                plate.rotate(by: .degrees(45))
                let square = ConsoleShellArtwork.rounded(CGRect(x: -side / 2, y: -side / 2, width: side, height: side), side * 0.26)
                plate.fill(square.offsetBy(dx: 0.7, dy: 0.7), with: .color(.white.opacity(0.4)))
                plate.fill(square, with: .color(shell.mix(with: .black, by: 0.05)))
                ConsoleShellArtwork.innerShade(square, color: .black.opacity(0.26), radius: 2, offset: CGSize(width: -1.5, height: -1.5), plate)
                mouldedLetter("C", size: side * 0.44, on: shell, at: centre, compressed: true, ctx)
            }
            if let b = controls.first(where: { $0.id == "B" }), let a = controls.first(where: { $0.id == "A" }) {
                // A thin groove runs from B to A.
                var line = Path()
                line.move(to: CGPoint(x: b.frame.midX, y: b.frame.midY))
                line.addLine(to: CGPoint(x: a.frame.midX, y: a.frame.midY))
                ctx.stroke(line.offsetBy(dx: 0, dy: 0.9), with: .color(.white.opacity(0.5)), lineWidth: 3)
                ctx.stroke(line, with: .color(shell.mix(with: .black, by: 0.30)), lineWidth: 2.4)
            }
            return
        }
        if system == .genesis, controls.count == 3 {
            // A, B and C sit in a curved bean-shaped pod of polished black plastic with a bright rolled rim.
            let sorted = controls.sorted { $0.frame.midX < $1.frame.midX }
            let a = CGPoint(x: sorted[0].frame.midX, y: sorted[0].frame.midY)
            let b = CGPoint(x: sorted[1].frame.midX, y: sorted[1].frame.midY)
            let c = CGPoint(x: sorted[2].frame.midX, y: sorted[2].frame.midY)
            var line = Path()
            line.move(to: a)
            line.addQuadCurve(to: c, control: CGPoint(x: 2 * b.x - (a.x + c.x) / 2, y: 2 * b.y - (a.y + c.y) / 2))
            let width = sorted[0].frame.width + 30
            // On clear shells the pod is moulded in the shell's own colour, a shade deeper.
            let housing = style?.translucentResin == true ? style?.shell?.last : nil
            func tone(_ black: UInt32, _ shade: CGFloat) -> Color { housing.map { $0.mix(with: .black, by: shade) } ?? Color(hex: black) }
            let pod = line.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round))
            let box = pod.boundingRect
            var shadow = ctx
            shadow.addFilter(.blur(radius: 3))
            shadow.fill(pod.offsetBy(dx: 0, dy: 3), with: .color(.black.opacity(0.6)))
            // The rim: lit along its upper edge, falling to black below.
            ctx.fill(pod, with: .linearGradient(Gradient(colors: [housing.map { $0.mix(with: .white, by: 0.25) } ?? Color(hex: 0x6A6A70), tone(0x2A2A2E, 0.15), tone(0x0E0E10, 0.5)]),
                                                startPoint: CGPoint(x: b.x, y: box.minY), endPoint: CGPoint(x: b.x, y: box.maxY)))
            // The floor of the pod, a step down inside the rim.
            let floor = line.strokedPath(StrokeStyle(lineWidth: width - 9, lineCap: .round))
            ctx.fill(floor, with: .linearGradient(Gradient(colors: [tone(0x141416, 0.55), tone(0x26262A, 0.35)]),
                                                  startPoint: CGPoint(x: b.x, y: box.minY), endPoint: CGPoint(x: b.x, y: box.maxY)))
            ConsoleShellArtwork.innerShade(floor, color: .black.opacity(0.7), radius: 1.6, offset: CGSize(width: 0, height: 1.8), ctx)
            var gloss = ctx
            gloss.clip(to: pod.subtracting(floor))
            gloss.addFilter(.blur(radius: 1))
            gloss.stroke(line.offsetBy(dx: 0, dy: -width * 0.42), with: .color(.white.opacity(0.5)), lineWidth: 2)
            ctx.stroke(pod, with: .color(.black.opacity(0.8)), lineWidth: 0.8)
            return
        }
        // The Game Boy Color's A and B sit straight on the shell, with no band behind them.
        // Nor does the original Game Boy's.
        guard system == .gba, controls.count == 2,
              let a = controls.first(where: { $0.id == "A" }), let b = controls.first(where: { $0.id == "B" }) else { return }
        var line = Path()
        line.move(to: CGPoint(x: b.frame.midX, y: b.frame.midY))
        line.addLine(to: CGPoint(x: a.frame.midX, y: a.frame.midY))
        let pill = line.strokedPath(StrokeStyle(lineWidth: a.frame.width + 10, lineCap: .round))
        ctx.fill(pill.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(0.24)))
        ctx.fill(pill, with: .color(.black.opacity(0.17)))
        ConsoleShellArtwork.innerShade(pill, color: .black.opacity(0.26), radius: 2.4, offset: CGSize(width: 0, height: 2.6), ctx)
        // The hollow's rounded lip catches the light along its lower edge.
        ctx.stroke(pill.offsetBy(dx: 0, dy: 0.8), with: .color(.white.opacity(0.22)), lineWidth: 1.2)
    }

    static func stick(in rect: CGRect, color: Color, system: GameSystem?, offset: CGSize, held: Bool, outline: Bool = false, tint: Color? = nil,
                      _ ctx: GraphicsContext) {
        let r = rect.fitting(aspect: 1)
        let d = r.width
        if outline {
            let gateRect = r.insetBy(dx: 1.5, dy: 1.5)
            let gate = Path(ellipseIn: gateRect)
            var halo = ctx
            halo.addFilter(.blur(radius: 2.5))
            halo.stroke(gate, with: .color(.black.opacity(0.25)), lineWidth: 3)
            ctx.fill(gate, with: .color(tint?.opacity(0.30) ?? .white.opacity(0.05)))
            ctx.stroke(gate, with: .color(.white.opacity(0.55)), lineWidth: 1.2)
            // A broad glass cap filling most of the gate, its top dished like a thumbstick's.
            let thumbRect = r.insetBy(dx: d * 0.16, dy: d * 0.16).offsetBy(dx: offset.width, dy: offset.height)
            glass(Path(ellipseIn: thumbRect), in: thumbRect, pressed: held, tint: tint, ctx)
            let dish = thumbRect.insetBy(dx: thumbRect.width * 0.17, dy: thumbRect.height * 0.17)
            ctx.fill(Path(ellipseIn: dish), with: .linearGradient(Gradient(colors: [.black.opacity(0.20), .white.opacity(0.10)]),
                                                                  startPoint: CGPoint(x: dish.midX, y: dish.minY), endPoint: CGPoint(x: dish.midX, y: dish.maxY)))
            ctx.stroke(Path(ellipseIn: dish), with: .linearGradient(Gradient(colors: [.black.opacity(0.18), .white.opacity(0.45)]),
                                                                    startPoint: CGPoint(x: dish.midX, y: dish.minY), endPoint: CGPoint(x: dish.midX, y: dish.maxY)),
                       lineWidth: 1)
            return
        }
        if system == .nintendoSwitch {
            // The Joy-Con stick: a black cap with a concave middle and a raised outer ring marked at four points,
            // standing in a dark round opening.
            let hole = Path(ellipseIn: r.insetBy(dx: 1, dy: 1))
            ctx.fill(hole, with: .color(.black.opacity(0.55)))
            ConsoleShellArtwork.innerShade(hole, color: .black.opacity(0.6), radius: 2, offset: CGSize(width: 0, height: 2), ctx)
            let side = d * (held ? 0.84 : 0.88)
            let capRect = CGRect(x: r.midX + offset.width * 0.5 - side / 2, y: r.midY + offset.height * 0.5 - side / 2, width: side, height: side)
            let capShape = Path(ellipseIn: capRect)
            var shadow = ctx
            shadow.addFilter(.blur(radius: 1.8))
            shadow.fill(capShape.offsetBy(dx: 0, dy: held ? 1.4 : 2.6), with: .color(.black.opacity(0.7)))
            ctx.fill(capShape, with: .linearGradient(Gradient(colors: [color.mix(with: .white, by: 0.16), color.mix(with: .black, by: 0.3)]),
                                                     startPoint: CGPoint(x: capRect.midX, y: capRect.minY), endPoint: CGPoint(x: capRect.midX, y: capRect.maxY)))
            // The ring's inner edge, and its four small marks.
            let inner = capRect.insetBy(dx: side * 0.13, dy: side * 0.13)
            ctx.stroke(Path(ellipseIn: inner).offsetBy(dx: 0, dy: 0.8), with: .color(.white.opacity(0.12)), lineWidth: 1)
            ctx.stroke(Path(ellipseIn: inner), with: .color(.black.opacity(0.6)), lineWidth: 1.2)
            var marks = Path()
            for k in 0..<4 {
                let a = Double(k) * .pi / 2
                let from = side * 0.37, to = side * 0.5
                marks.move(to: CGPoint(x: capRect.midX + CGFloat(sin(a)) * from, y: capRect.midY - CGFloat(cos(a)) * from))
                marks.addLine(to: CGPoint(x: capRect.midX + CGFloat(sin(a)) * to, y: capRect.midY - CGFloat(cos(a)) * to))
            }
            ctx.stroke(marks, with: .color(.black.opacity(0.65)), lineWidth: 1)
            // The concave thumb rest.
            ctx.fill(Path(ellipseIn: inner), with: .linearGradient(Gradient(colors: [.black.opacity(0.28), .white.opacity(0.06)]),
                                                                   startPoint: CGPoint(x: inner.midX, y: inner.minY), endPoint: CGPoint(x: inner.midX, y: inner.maxY)))
            ctx.stroke(capShape, with: .linearGradient(Gradient(colors: [.white.opacity(0.3), .black.opacity(0.5)]),
                                                       startPoint: CGPoint(x: capRect.midX, y: capRect.minY), endPoint: CGPoint(x: capRect.midX, y: capRect.maxY)), lineWidth: 1)
            return
        }
        if system == .n3ds {
            // The Circle Pad: a wide, flat, pale disc that slides in a shallow round hollow in the shell's own plastic
            // (no dark well), its top barely dished.
            let hollow = Path(ellipseIn: r.insetBy(dx: 1, dy: 1))
            ctx.fill(hollow.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(0.18)))
            ctx.fill(hollow, with: .color(.black.opacity(0.12)))
            ConsoleShellArtwork.innerShade(hollow, color: .black.opacity(0.32), radius: 2.4, offset: CGSize(width: 0, height: 2.6), ctx)
            let side = d * (held ? 0.70 : 0.74)
            let disc = CGRect(x: r.midX + offset.width * 0.6 - side / 2, y: r.midY + offset.height * 0.6 - side / 2, width: side, height: side)
            let pad = Path(ellipseIn: disc)
            var shadow = ctx
            shadow.addFilter(.blur(radius: 1.8))
            shadow.fill(pad.offsetBy(dx: 0, dy: held ? 1.4 : 2.6), with: .color(.black.opacity(0.45)))
            // Its thick edge shows below the top.
            ctx.fill(pad.offsetBy(dx: 0, dy: 1.6), with: .color(color.mix(with: .black, by: 0.28)))
            ctx.fill(pad, with: .radialGradient(Gradient(colors: [color.mix(with: .white, by: 0.22), color, color.mix(with: .black, by: 0.10)]),
                                                center: CGPoint(x: disc.midX - side * 0.12, y: disc.midY - side * 0.14), startRadius: 0, endRadius: side * 0.62))
            // The faint dish of the thumb rest.
            let rest = Path(ellipseIn: disc.insetBy(dx: side * 0.12, dy: side * 0.12))
            ctx.fill(rest, with: .linearGradient(Gradient(colors: [.black.opacity(0.07), .white.opacity(0.10)]),
                                                 startPoint: CGPoint(x: disc.midX, y: disc.minY), endPoint: CGPoint(x: disc.midX, y: disc.maxY)))
            ctx.stroke(pad, with: .color(color.mix(with: .black, by: 0.35).opacity(0.8)), lineWidth: 0.9)
            return
        }
        if system == .psp {
            // The PSP's analogue nub: a flat disc with a fine knurled crosshatch, sliding in a shallow round slot.
            let slot = Path(ellipseIn: r.insetBy(dx: 1, dy: 1))
            ctx.fill(slot.offsetBy(dx: 0, dy: 1), with: .color(.white.opacity(0.10)))
            ctx.fill(slot, with: .color(.black.opacity(0.55)))
            ConsoleShellArtwork.innerShade(slot, color: .black.opacity(0.7), radius: 2, offset: CGSize(width: 0, height: 2), ctx)
            let side = d * (held ? 0.74 : 0.78)
            let disc = CGRect(x: r.midX + offset.width * 0.5 - side / 2, y: r.midY + offset.height * 0.5 - side / 2, width: side, height: side)
            let nub = Path(ellipseIn: disc)
            var shadow = ctx
            shadow.addFilter(.blur(radius: 1.6))
            shadow.fill(nub.offsetBy(dx: 0, dy: 2), with: .color(.black.opacity(0.8)))
            ctx.fill(nub, with: .linearGradient(Gradient(colors: [color.mix(with: .white, by: 0.12), color.mix(with: .black, by: 0.25)]),
                                                startPoint: CGPoint(x: disc.midX, y: disc.minY), endPoint: CGPoint(x: disc.midX, y: disc.maxY)))
            // The knurl: two sets of fine diagonal ridges, lit on one side.
            var knurl = ctx
            knurl.clip(to: Path(ellipseIn: disc.insetBy(dx: side * 0.03, dy: side * 0.03)))
            let step = max(2.2, side / 22)
            var lines = Path()
            var t = -side
            while t < side * 2 {
                lines.move(to: CGPoint(x: disc.minX + t, y: disc.minY)); lines.addLine(to: CGPoint(x: disc.minX + t - side, y: disc.maxY))
                lines.move(to: CGPoint(x: disc.minX + t - side, y: disc.minY)); lines.addLine(to: CGPoint(x: disc.minX + t, y: disc.maxY))
                t += step
            }
            knurl.stroke(lines, with: .color(.black.opacity(0.55)), lineWidth: step * 0.42)
            knurl.stroke(lines.offsetBy(dx: 0, dy: -step * 0.3), with: .color(.white.opacity(held ? 0.10 : 0.16)), lineWidth: step * 0.16)
            ctx.stroke(nub, with: .linearGradient(Gradient(colors: [.white.opacity(0.28), .black.opacity(0.5)]),
                                                  startPoint: CGPoint(x: disc.midX, y: disc.minY), endPoint: CGPoint(x: disc.midX, y: disc.maxY)), lineWidth: 1)
            return
        }
        // The Nunchuk's stick stands in a dark octagonal hole, its white cap nearly filling it.
        let nunchuk = system == .wii
        let gated = system == .n64 || system == .gamecube || nunchuk
        // The N64 stick: a wide round dish sunk in the shell, a dark octagonal gate in its middle.
        let n64 = system == .n64
        var offset = offset
        if n64 {
            offset = CGSize(width: offset.width * 0.55, height: offset.height * 0.55)
            let dish = Path(ellipseIn: r.insetBy(dx: 1, dy: 1))
            ctx.fill(dish.offsetBy(dx: 0, dy: 1.3), with: .color(.white.opacity(0.4)))
            ctx.fill(dish, with: .linearGradient(Gradient(colors: [Color(hex: 0x66676E), Color(hex: 0x8C8D94)]),
                                                 startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
            ConsoleShellArtwork.innerShade(dish, color: .black.opacity(0.45), radius: 3, offset: CGSize(width: 0, height: 3.2), ctx)
        }
        let boundary: Path
        if gated {
            let points = (0..<8).map { i -> CGPoint in
                let a = (Double(i) * 45 + 22.5) * .pi / 180
                return CGPoint(x: r.midX + cos(a) * d * (n64 ? 0.35 : 0.49), y: r.midY + sin(a) * d * (n64 ? 0.35 : 0.49))
            }
            boundary = roundedPolygon(points, radius: nunchuk ? d * 0.05 : 3)
        } else { boundary = Path(ellipseIn: r.insetBy(dx: 1, dy: 1)) }
        // The gate: a deep bowl in the shell.
        ctx.fill(boundary.offsetBy(dx: 0, dy: 1.2), with: .color(.white.opacity(0.34)))
        // A pale bowl on white housings, a dark one elsewhere.
        // A pale bowl on white housings. The GameCube's gates are moulded in the stick's own colour: light grey for
        // the main stick, yellow-orange for the C stick, whose cap carries a moulded C.
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let cubeGate = system == .gamecube && color.luminance > 0.5
        let cStick = cubeGate && red > 0.7 && green > 0.45 && blue < 0.45
        // The Nunchuk's hole shows the white shell's own walls; only the cap's shadow reads dark, below it.
        let paleBowl = color.luminance > 0.85 && !n64 && !cubeGate
        ctx.fill(boundary, with: .linearGradient(Gradient(colors: n64 ? [Color(hex: 0x2E2F34), Color(hex: 0x55565D)]
                                                          : cubeGate ? [color.mix(with: .black, by: cStick ? 0.22 : 0.20), color.mix(with: cStick ? Color(hex: 0xE08A10) : .white, by: cStick ? 0.35 : 0.1)]
                                                          : (paleBowl ? [Color(white: 0.72), Color(white: 0.86)] : [.black.opacity(0.94), .black.opacity(0.66)])),
                                                 startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
        ConsoleShellArtwork.innerShade(boundary, color: .black.opacity(cubeGate ? 0.35 : 0.7), radius: 2.6, offset: CGSize(width: 0, height: 3), ctx)
        // The DualShock's caps nearly fill their holes.
        let dualShock = system == .ps1 || system == .ps2
        let capSize = d * (n64 ? (held ? 0.40 : 0.43) : (dualShock ? (held ? 0.78 : 0.82) : (nunchuk ? (held ? 0.78 : 0.82) : (held ? 0.56 : 0.60))))
        let c = CGRect(x: r.midX + offset.width - capSize / 2, y: r.midY + offset.height - capSize / 2, width: capSize, height: capSize)
        let thumb = Path(ellipseIn: c)
        var shadow = ctx
        shadow.clip(to: boundary)
        shadow.addFilter(.blur(radius: held ? 2 : 3.2))
        shadow.fill(thumb.offsetBy(dx: 0.6, dy: held ? 2.2 : 4.4), with: .color(.black.opacity(0.85)))
        let skirt = thumb.offsetBy(dx: 0, dy: held ? 1.4 : 2.8)
        ctx.fill(skirt, with: .color(color))
        ctx.fill(skirt, with: .color(.black.opacity(0.45)))
        ctx.fill(thumb, with: .color(color))
        // A convex rim round a concave thumb rest.
        ctx.fill(thumb, with: .linearGradient(Gradient(stops: [.init(color: .white.opacity(dualShock ? 0.14 : 0.36), location: 0), .init(color: .white.opacity(0.04), location: 0.45),
                                                               .init(color: .black.opacity(0.28), location: 1)]),
                                              startPoint: CGPoint(x: c.minX + c.width * 0.2, y: c.minY), endPoint: CGPoint(x: c.minX + c.width * 0.75, y: c.maxY)))
        let rest = c.insetBy(dx: capSize * 0.14, dy: capSize * 0.14)
        let dish = Path(ellipseIn: rest)
        ctx.fill(dish, with: .color(color))
        ctx.fill(dish, with: .linearGradient(Gradient(colors: [.black.opacity(0.24), .clear, .white.opacity(0.16)]),
                                             startPoint: CGPoint(x: rest.minX + rest.width * 0.2, y: rest.minY),
                                             endPoint: CGPoint(x: rest.minX + rest.width * 0.75, y: rest.maxY)))
        if nunchuk {
            // A flat round top with a soft raised rim and no rings.
            ctx.stroke(dish, with: .color(.white.opacity(0.7)), lineWidth: 1)
            ctx.stroke(dish.offsetBy(dx: 0, dy: -0.8), with: .color(.black.opacity(0.10)), lineWidth: 0.8)
        }
        if dualShock {
            // A plain concave top, deeper than the others, with no rings.
            ctx.fill(dish, with: .radialGradient(Gradient(colors: [.black.opacity(0.22), .clear]),
                                                 center: CGPoint(x: rest.midX, y: rest.minY + rest.height * 0.38), startRadius: 0, endRadius: rest.width * 0.55))
        }
        // Moulded grip rings in the rest.
        if cStick {
            mouldedLetter("C", size: rest.height * 0.58, on: color, at: CGPoint(x: rest.midX, y: rest.midY), compressed: true, ctx)
        }
        // The GamePad's sticks have plain concave tops too.
        for inset in dualShock || cStick || nunchuk || system == .wiiu ? [] : [0.16, 0.30] {
            let ring = Path(ellipseIn: rest.insetBy(dx: rest.width * inset, dy: rest.width * inset))
            ctx.stroke(ring.offsetBy(dx: 0, dy: 0.6), with: .color(.white.opacity(0.12)), lineWidth: 0.8)
            ctx.stroke(ring, with: .color(.black.opacity(0.22)), lineWidth: 0.8)
        }
        // No bright glint on the rim: it read as a stray white mark on dark caps.
        ctx.stroke(thumb, with: .color(.black.opacity(0.35)), lineWidth: 0.6)
    }

    private static func roundedPolygon(_ points: [CGPoint], radius: CGFloat) -> Path {
        var path = Path()
        for i in points.indices {
            let vertex = points[i]
            func toward(_ other: CGPoint) -> CGPoint {
                let dx = other.x - vertex.x, dy = other.y - vertex.y
                let factor = min(0.48, radius / max(hypot(dx, dy), 0.01))
                return CGPoint(x: vertex.x + dx * factor, y: vertex.y + dy * factor)
            }
            let incoming = toward(points[(i + points.count - 1) % points.count])
            if i == 0 { path.move(to: incoming) } else { path.addLine(to: incoming) }
            path.addQuadCurve(to: toward(points[(i + 1) % points.count]), control: vertex)
        }
        path.closeSubpath()
        return path
    }
}
