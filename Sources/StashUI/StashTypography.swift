import CoreText
import SwiftUI

enum StashResources {
    static let bundle: Bundle = {
        let main = Bundle.main
        if main.bundleURL.pathExtension == "app" {
            return Bundle(url: main.url(forResource: "stash_StashUI", withExtension: "bundle")!)!
        }
        return .module
    }()
}

@MainActor
enum StashTypography {
    private static let geologica = descriptor("Geologica")
    private static let onest = descriptor("Onest")

    static func heading(_ size: CGFloat) -> Font {
        font(geologica, size: size, weight: 700)
    }

    static func text(_ size: CGFloat, weight: Int = 400) -> Font {
        font(onest, size: size, weight: weight)
    }

    static var instrumentName: Font { text(13, weight: 700) }

    private static func descriptor(_ file: String) -> CTFontDescriptor {
        let url = StashResources.bundle.url(forResource: file, withExtension: "ttf")!
        return (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as! [CTFontDescriptor])[0]
    }

    private static func font(_ descriptor: CTFontDescriptor, size: CGFloat, weight: Int) -> Font {
        let base = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        // 'wght' — идентификатор оси OpenType в обеих гарнитурах.
        let variation = CTFontDescriptorCreateCopyWithVariation(CTFontCopyFontDescriptor(base), 0x77676874 as NSNumber, CGFloat(weight))
        return Font(CTFontCreateCopyWithAttributes(base, size, nil, variation))
    }
}
