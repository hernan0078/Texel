import SwiftUI

/// The optional iphoneDuo representation names in a .deltaskin.
enum DuoSkinDisplay: String {
    case outer, inner, book, tabletop
}

/// Uses the fold in the current window's coordinate space, including when the app resizes.
struct DuoSkinLayout {
    let display: DuoSkinDisplay?
    let screen: CGRect?
    let controls: CGRect?
    /// The fold runs across the screen (the iPhone held upright, half open like a laptop): the picture can go above
    /// it and the controls below. Held sideways, the fold runs top to bottom and the usual landscape layout stays.
    let foldAcross: Bool

    init(geometry: GeometryProxy, hingeClosed: Bool?, partiallyOpen: Bool) {
        let size = geometry.size
        if #available(iOS 27.1, *), hingeClosed != true,
           let fold = geometry.reservedRegions(kind: .division, options: .includeInactive).first?.frame {
            let horizontal = fold.width > fold.height
            let start = horizontal ? fold.minY : fold.minX
            let end = horizontal ? fold.maxY : fold.maxX
            let length = horizontal ? size.height : size.width
            if start > 0, end < length {
                display = partiallyOpen ? (horizontal ? .tabletop : .book) : .inner
                screen = horizontal ? CGRect(x: 0, y: 0, width: size.width, height: start)
                    : CGRect(x: 0, y: 0, width: start, height: size.height)
                controls = horizontal ? CGRect(x: 0, y: end, width: size.width, height: length - end)
                    : CGRect(x: end, y: 0, width: length - end, height: size.height)
                foldAcross = horizontal
                return
            }
        }
        display = hingeClosed == true ? .outer : nil
        screen = nil
        controls = nil
        foldAcross = false
    }
}

/// Whether this iPhone folds (the iPhone Duo). Features made for a folding phone, like holding a DS game sideways as a
/// book, are offered only there.
enum FoldingPhone {
    private static let seenKey = "device.hasHinge"

    static var isCurrent: Bool {
        #if targetEnvironment(simulator)
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        #else
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #endif
        return model == "iPhone19,4" || UserDefaults.standard.bool(forKey: seenKey)
    }

    /// A later folding model the list above doesn't name counts once the system has reported its hinge.
    static func noteHinge() {
        if !UserDefaults.standard.bool(forKey: seenKey) { UserDefaults.standard.set(true, forKey: seenKey) }
    }
}

extension View {
    @ViewBuilder
    func observeDuoHinge(_ changed: @escaping (Bool?, Bool) -> Void) -> some View {
        if #available(iOS 27.1, *) {
            onHingeChange { _, context in
                if context.hinge != nil { FoldingPhone.noteHinge() }
                changed(context.hinge.map { $0.status == .closed }, context.hinge?.status == .partiallyOpen)
            }
        } else {
            self
        }
    }
}
