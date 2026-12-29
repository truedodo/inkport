import AppKit
import CoreGraphics
import PencilKit

struct InkRGB {
    var r:Double;var g:Double;var b:Double
    static func linear(_ x:Double)->Double {x<=0.04045 ? x/12.92:pow((x+0.055)/1.055,2.4)}
    static func encoded(_ x:Double)->Double {x<=0.0031308 ? 12.92*x:1.055*pow(x,1/2.4)-0.055}
    var luminance:Double {0.2126*Self.linear(r)+0.7152*Self.linear(g)+0.0722*Self.linear(b)}
    func composited(on background:InkRGB,alpha:Double)->InkRGB {
        InkRGB(r:r*alpha+background.r*(1-alpha),g:g*alpha+background.g*(1-alpha),b:b*alpha+background.b*(1-alpha))
    }
    func contrast(on background:InkRGB,alpha:Double=1)->Double {
        let foreground=composited(on:background,alpha:alpha).luminance,back=background.luminance
        return (max(foreground,back)+0.05)/(min(foreground,back)+0.05)
    }
}

// Adjust perceptual lightness while keeping the
// OKLab hue direction makes dark blue stay blue, dark red stay red, and so on.
// Reduce chroma only when needed to keep the color in the sRGB gamut.
func readableInk(_ input:InkRGB,on background:InkRGB,alpha:Double)->InkRGB {
    // A text contrast target turns golden yellow into brown on white paper.
    // Preserve colored ink unless it nearly disappears. Evaluate the pigment
    // before opacity so a translucent highlighter retains its intended hue.
    let chroma = max(input.r, input.g, input.b) - min(input.r, input.g, input.b)
    let lightPaperColor = background.luminance >= 0.85 && chroma >= 0.08
    let target = lightPaperColor ? 1.65 : 4.5
    let coverage = lightPaperColor ? 1.0 : alpha
    guard alpha > 0, input.contrast(on: background, alpha: coverage) < target else { return input }
    let r=InkRGB.linear(input.r),g=InkRGB.linear(input.g),b=InkRGB.linear(input.b)
    let l=cbrt(0.4122214708*r+0.5363325363*g+0.0514459929*b)
    let m=cbrt(0.2119034982*r+0.6806995451*g+0.1073969566*b)
    let s=cbrt(0.0883024619*r+0.2817188376*g+0.6299787005*b)
    let lightness=0.2104542553*l+0.7936177850*m-0.0040720468*s
    let a=1.9779984951*l-2.4285922050*m+0.4505937099*s
    let labB=0.0259040371*l+0.7827717662*m-0.8086757660*s
    func candidate(_ level:Double)->InkRGB {
        func linearRGB(_ chroma:Double)->InkRGB {
            let aa=a*chroma,bb=labB*chroma
            let ll=pow(level+0.3963377774*aa+0.2158037573*bb,3)
            let mm=pow(level-0.1055613458*aa-0.0638541728*bb,3)
            let ss=pow(level-0.0894841775*aa-1.2914855480*bb,3)
            return InkRGB(r:4.0767416621*ll-3.3077115913*mm+0.2309699292*ss,
                          g:-1.2684380046*ll+2.6097574011*mm-0.3413193965*ss,
                          b:-0.0041960863*ll-0.7034186147*mm+1.7076147010*ss)
        }
        func inGamut(_ c:InkRGB)->Bool {min(c.r,c.g,c.b)>=0 && max(c.r,c.g,c.b)<=1}
        var low=0.0,high=1.0
        if !inGamut(linearRGB(1)) {
            for _ in 0..<14 {let mid=(low+high)/2;if inGamut(linearRGB(mid)) {low=mid}else{high=mid}}
        } else {low=1}
        let c=linearRGB(low)
        return InkRGB(r:InkRGB.encoded(min(1,max(0,c.r))),g:InkRGB.encoded(min(1,max(0,c.g))),b:InkRGB.encoded(min(1,max(0,c.b))))
    }
    let lighten=background.luminance<0.35
    var low=0.0,high=1.0,best=candidate(lighten ? 0.99:0.01)
    // Highly translucent ink can remain soft even at maximum lightness. Keep
    // its original opacity; choose the most readable available color instead.
    if best.contrast(on:background,alpha:coverage)<target {return best}
    for _ in 0..<20 {
        let amount=(low+high)/2
        let level=lightness+((lighten ? 0.99:0.01)-lightness)*amount
        let c=candidate(level)
        if c.contrast(on:background,alpha:coverage)>=target {best=c;high=amount}else{low=amount}
    }
    return best
}

func pageIsDark(_ color: CGColor) -> Bool {
    guard let c = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return true }
    return InkRGB(r: c.redComponent, g: c.greenComponent, b: c.blueComponent).luminance < 0.35
}

func resolvedInk(_ color:NSColor,mode:String,opacity:CGFloat,background:CGColor?=nil)->CGColor {
    var resolved=color
    if mode=="dark",let appearance=NSAppearance(named:(background.map(pageIsDark) ?? true) ? .darkAqua : .aqua) {
        appearance.performAsCurrentDrawingAppearance {resolved=color.usingColorSpace(.sRGB) ?? color}
    }
    let c=resolved.usingColorSpace(.sRGB) ?? .white
    var rgb=InkRGB(r:c.redComponent,g:c.greenComponent,b:c.blueComponent)
    let alpha=max(0,min(1,c.alphaComponent*opacity))
    if mode=="dark" {
        let back=background.flatMap{NSColor(cgColor:$0)?.usingColorSpace(.sRGB)} ?? NSColor(srgbRed:28.0/255,green:28.0/255,blue:30.0/255,alpha:1)
        let bg=InkRGB(r:back.redComponent,g:back.greenComponent,b:back.blueComponent)
        if bg.luminance<0.35,rgb.contrast(on:bg,alpha:alpha)<4.5 {
            if #available(macOS 26.0, *) {
                // PencilKit documents this as the same light/dark conversion
                // used by its UIKit convertColor API. Apply it only when the
                // stored foreground is too dark, so existing light ink stays light.
                let inverted=PKInkingToolReference.invertColor(c.cgColor).takeUnretainedValue()
                if let native=NSColor(cgColor:inverted)?.usingColorSpace(.sRGB) {
                    let mapped=InkRGB(r:native.redComponent,g:native.greenComponent,b:native.blueComponent)
                    if mapped.contrast(on:bg,alpha:alpha)>rgb.contrast(on:bg,alpha:alpha) {rgb=mapped}
                }
            } else if max(rgb.r,rgb.g,rgb.b)-min(rgb.r,rgb.g,rgb.b)<0.10,max(rgb.r,rgb.g,rgb.b)<0.55 {
                rgb=InkRGB(r:min(0.96,1-rgb.r*0.8),g:min(0.96,1-rgb.g*0.8),b:min(0.97,1-rgb.b*0.8))
            }
        }
        rgb=readableInk(rgb,on:bg,alpha:alpha)
    }
    return CGColor(srgbRed:rgb.r,green:rgb.g,blue:rgb.b,alpha:alpha)
}
