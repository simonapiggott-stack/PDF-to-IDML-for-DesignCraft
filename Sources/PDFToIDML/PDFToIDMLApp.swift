import SwiftUI
import PDFKit
import UniformTypeIdentifiers

// MARK: - App

final class Model: ObservableObject {
    @Published var status = "Drop a .afpub or .pdf file here, or click Choose File."
    @Published var busy = false
    @Published var targeted = false
    @Published var flatten = false
    @Published var mode: GroupMode = .auto
    @Published var keepBreaks = true

    func handle(_ url: URL) {
        if url.pathExtension.lowercased() == "afpub" {
            // .afpub is proprietary and undocumented. Let Affinity render it for us.
            if let app = NSWorkspace.shared.urlForApplication(toOpen: url) {
                NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
            status = "Opened in Affinity Publisher.\nUse File > Export > PDF (keep text as text, don't convert to curves), then drop that PDF here."
            return
        }
        let save = NSSavePanel()
        save.allowedContentTypes = [UTType(filenameExtension: "idml") ?? .data]
        save.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + ".idml"
        guard save.runModal() == .OK, let out = save.url else { return }
        busy = true
        status = "Converting..."
        let flat = flatten, md = mode, kb = keepBreaks
        DispatchQueue.global().async {
            do {
                let r = try IDMLWriter.convert(pdf: url, to: out, flatten: flat, mode: md, keepBreaks: kb)
                DispatchQueue.main.async {
                    self.status = "Done: \(r.text) text frames, \(r.images) images/shapes.\nA .report.txt was saved beside it.\n\(out.lastPathComponent)"
                    self.busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.status = "Failed: \(error.localizedDescription)"
                    self.busy = false
                }
            }
        }
    }
}

@main
struct PDFtoIDMLApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        WindowGroup("PDF to IDML") { ContentView(model: model).frame(width: 540, height: 470) }
            .windowResizability(.contentSize)
            .commands {
                CommandGroup(replacing: .appInfo) {
                    Button("About PDF to IDML") {
                        NSApp.orderFrontStandardAboutPanel(options: [
                            .applicationName: "PDF to IDML",
                            .credits: NSAttributedString(string: "Author: Simon Piggott")
                        ])
                    }
                }
            }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 16) {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(model.targeted ? Color.accentColor : Color.secondary,
                              style: StrokeStyle(lineWidth: 2, dash: [6]))
                .overlay(Text(model.status).multilineTextAlignment(.center).padding())
                .onDrop(of: [UTType.fileURL], isTargeted: $model.targeted) { providers in
                    providers.first?.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                        if let d = item as? Data, let url = URL(dataRepresentation: d, relativeTo: nil) {
                            DispatchQueue.main.async { model.handle(url) }
                        }
                    }
                    return true
                }
            Picker("Text boxes", selection: $model.mode) {
                ForEach(GroupMode.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Keep original line breaks (best match when fonts are missing)", isOn: $model.keepBreaks)
                .font(.callout)
            Toggle("Add flattened page image underneath (keeps 3D / shadow / effect look)", isOn: $model.flatten)
                .font(.callout)
            Button("Choose File...") {
                let p = NSOpenPanel()
                p.allowedContentTypes = [.pdf, UTType(filenameExtension: "afpub") ?? .data]
                if p.runModal() == .OK, let u = p.url { model.handle(u) }
            }.disabled(model.busy)
        }.padding(20)
    }
}

// MARK: - Page scanning (images + vector shapes)

struct PDFImage { let rect: CGRect; let stream: CGPDFStreamRef; let alpha: CGFloat; let fill: PDFColor? }
struct ExportedImage { let data: Data; let ext: String; let pw: CGFloat; let ph: CGFloat }

struct PDFColor {
    let space: String, v: [CGFloat]
    var key: String { space + v.map { String(format: "%.3f", Double($0)) }.joined(separator: " ") }
    var value: String {
        space == "RGB" ? v.map { String(Int(($0 * 255).rounded())) }.joined(separator: " ")
                       : v.map { String(format: "%.1f", Double($0) * 100) }.joined(separator: " ")
    }
    static func make(_ a: [CGFloat]) -> PDFColor? {
        switch a.count {
        case 1: return PDFColor(space: "CMYK", v: [0, 0, 0, 1 - a[0]])
        case 3: return PDFColor(space: "RGB", v: a)
        case 4: return PDFColor(space: "CMYK", v: a)
        default: return nil
        }
    }
}

struct GradientFill { let type: String; let coords: [CGFloat]; let stops: [(t: CGFloat, c: PDFColor)] }
struct TextRun { let origin: CGPoint; let font: String; let size: CGFloat; let color: PDFColor?; let bt: Int; let form: Int; let clip: String; let mc: Int; let mcid: Int }

struct GState {
    var ctm = CGAffineTransform.identity
    var fill: PDFColor? = PDFColor(space: "CMYK", v: [0, 0, 0, 1])
    var fillGrad: GradientFill? = nil
    var stroke: PDFColor? = PDFColor(space: "CMYK", v: [0, 0, 0, 1])
    var lw: CGFloat = 1, fa: CGFloat = 1, sa: CGFloat = 1
    var clip: [SubPath]? = nil
    var clipKey = ""
    var font = "Helvetica", fsize: CGFloat = 12, cid = false
    var finfo: FontInfo? = nil
}
struct PDFPoint { var a: CGPoint; var l: CGPoint; var r: CGPoint }
struct SubPath { var pts: [PDFPoint] = []; var closed = false }
struct Shape { var subs: [SubPath]; var fill: PDFColor?; var grad: GradientFill?; var stroke: PDFColor?; var weight: CGFloat; var fa: CGFloat; var sa: CGFloat }
enum PageItem { case image(PDFImage), shape(Shape) }

private func nums(_ s: CGPDFScannerRef, _ n: Int) -> [CGFloat]? {
    var v = [CGFloat](repeating: 0, count: n)
    for k in (0..<n).reversed() {
        var x: CGPDFReal = 0
        guard CGPDFScannerPopNumber(s, &x) else { return nil }
        v[k] = CGFloat(x)
    }
    return v
}
private func allNums(_ s: CGPDFScannerRef) -> [CGFloat] {
    var out = [CGFloat](); var x: CGPDFReal = 0
    while CGPDFScannerPopNumber(s, &x) { out.insert(CGFloat(x), at: 0) }
    return out
}
private func numArray(_ d: CGPDFDictionaryRef, _ key: String) -> [CGFloat]? {
    var arr: CGPDFArrayRef?
    guard CGPDFDictionaryGetArray(d, key, &arr), let a = arr else { return nil }
    var out = [CGFloat]()
    for k in 0..<CGPDFArrayGetCount(a) { var x: CGPDFReal = 0; CGPDFArrayGetNumber(a, k, &x); out.append(CGFloat(x)) }
    return out
}
private func funcDict(_ obj: CGPDFObjectRef) -> (CGPDFDictionaryRef, CGPDFStreamRef?)? {
    var st: CGPDFStreamRef?
    if CGPDFObjectGetValue(obj, .stream, &st), let s = st, let d = CGPDFStreamGetDictionary(s) { return (d, s) }
    var d: CGPDFDictionaryRef?
    if CGPDFObjectGetValue(obj, .dictionary, &d), let dd = d { return (dd, nil) }
    return nil
}

/// Colour stops of a PDF function (types 0, 2 and 3), as (position 0...1, components).
private func gradStops(_ obj: CGPDFObjectRef) -> [(t: CGFloat, c: [CGFloat])]? {
    guard let fd = funcDict(obj) else { return nil }
    let d = fd.0
    var ft: CGPDFInteger = -1
    CGPDFDictionaryGetInteger(d, "FunctionType", &ft)
    switch ft {
    case 2:
        let c0 = numArray(d, "C0") ?? [0], c1 = numArray(d, "C1") ?? [1]
        var n: CGPDFReal = 1
        CGPDFDictionaryGetNumber(d, "N", &n)
        let steps: [Double] = n == 1 ? [0, 1] : [0, 0.25, 0.5, 0.75, 1]
        var out = [(t: CGFloat, c: [CGFloat])]()
        for t in steps {
            var comps = [CGFloat]()
            for k in 0..<min(c0.count, c1.count) { comps.append(c0[k] + (c1[k] - c0[k]) * CGFloat(pow(t, Double(n)))) }
            out.append((CGFloat(t), comps))
        }
        return out
    case 3:
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(d, "Functions", &arr), let fa = arr else { return nil }
        let bounds = numArray(d, "Bounds") ?? [], enc = numArray(d, "Encode") ?? []
        let dom = numArray(d, "Domain") ?? [0, 1]
        let edges = [dom[0]] + bounds + [dom[1]]
        var out = [(t: CGFloat, c: [CGFloat])]()
        for k in 0..<CGPDFArrayGetCount(fa) {
            var o: CGPDFObjectRef?
            guard k + 1 < edges.count, CGPDFArrayGetObject(fa, k, &o), let ob = o, var sub = gradStops(ob) else { return nil }
            if enc.count > 2 * k + 1, enc[2 * k] > enc[2 * k + 1] {
                sub = sub.reversed().map { (t: 1 - $0.t, c: $0.c) }
            }
            for st in sub { out.append((edges[k] + (edges[k + 1] - edges[k]) * st.t, st.c)) }
        }
        return out
    case 0:
        guard let st = fd.1, let size = numArray(d, "Size"), let first = size.first, Int(first) > 1,
              let range = numArray(d, "Range") else { return nil }
        let n = Int(first), m = range.count / 2
        var bps: CGPDFInteger = 8
        CGPDFDictionaryGetInteger(d, "BitsPerSample", &bps)
        var fmt = CGPDFDataFormat.raw
        guard bps == 8 || bps == 16, m > 0, let cf = CGPDFStreamCopyData(st, &fmt) else { return nil }
        let bytes = [UInt8](cf as Data), per = Int(bps) / 8
        guard bytes.count >= n * m * per else { return nil }
        let dec = numArray(d, "Decode") ?? range
        let k = min(n, 9)
        var out = [(t: CGFloat, c: [CGFloat])]()
        for j in 0..<k {
            let idx = j * (n - 1) / (k - 1)
            var comps = [CGFloat]()
            for o in 0..<m {
                let off = (idx * m + o) * per
                let raw = per == 1 ? Int(bytes[off]) : (Int(bytes[off]) << 8 | Int(bytes[off + 1]))
                let mx: Double = per == 1 ? 255 : 65535
                comps.append(dec[2 * o] + (dec[2 * o + 1] - dec[2 * o]) * CGFloat(Double(raw) / mx))
            }
            out.append((CGFloat(idx) / CGFloat(n - 1), comps))
        }
        return out
    default:
        return nil
    }
}

private func makeGradient(_ d: CGPDFDictionaryRef, _ m: CGAffineTransform) -> GradientFill? {
    var t: CGPDFInteger = 0
    CGPDFDictionaryGetInteger(d, "ShadingType", &t)
    var fo: CGPDFObjectRef?
    guard t == 2 || t == 3, let co = numArray(d, "Coords"),
          CGPDFDictionaryGetObject(d, "Function", &fo), let fobj = fo,
          let raw = gradStops(fobj) else { return nil }
    var stops = [(t: CGFloat, c: PDFColor)]()
    for st in raw { guard let c = PDFColor.make(st.c) else { return nil }; stops.append((st.t, c)) }
    guard stops.count >= 2 else { return nil }
    if t == 2, co.count >= 4 {
        let a = CGPoint(x: co[0], y: co[1]).applying(m), b = CGPoint(x: co[2], y: co[3]).applying(m)
        return GradientFill(type: "Linear", coords: [a.x, a.y, b.x, b.y], stops: stops)
    }
    if t == 3, co.count >= 6 {
        let a = CGPoint(x: co[0], y: co[1]).applying(m)
        let sc = sqrt(abs(m.a * m.d - m.b * m.c))
        return GradientFill(type: "Radial", coords: [a.x, a.y, co[5] * sc], stops: stops)
    }
    return nil
}

enum ShowPart { case bytes([UInt8]); case adj(CGFloat) }
struct Glyph { var ch: String; var x: CGFloat; var x1: CGFloat }
struct ShowOp {
    let bt: Int, form: Int, mcid: Int
    let clip: String, mc: Int
    let font: String, size: CGFloat
    let color: PDFColor?
    let base: CGPoint, asc: CGFloat, desc: CGFloat
    var glyphs: [Glyph]
}

private func popBytes(_ s: CGPDFScannerRef) -> [ShowPart] {
    var str: CGPDFStringRef?
    if CGPDFScannerPopString(s, &str), let sp = str, let ptr = CGPDFStringGetBytePtr(sp) {
        return [.bytes(Array(UnsafeBufferPointer(start: ptr, count: CGPDFStringGetLength(sp))))]
    }
    return []
}

/// What we need from a PDF font to decode text and measure it exactly.
final class FontInfo {
    var base = "Helvetica", cid = false
    var toUni = [Int: String](), widths = [Int: CGFloat]()
    var dw: CGFloat = 1000, missing: CGFloat = 500
    var asc: CGFloat = 0.8, desc: CGFloat = 0.2

    init(_ d: CGPDFDictionaryRef) {
        var p: UnsafePointer<CChar>?
        if CGPDFDictionaryGetName(d, "BaseFont", &p), let b = p { base = String(cString: b) }
        var st: UnsafePointer<CChar>?
        cid = CGPDFDictionaryGetName(d, "Subtype", &st) && st.map { String(cString: $0) } == "Type0"
        var tu: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(d, "ToUnicode", &tu), let t = tu { parseToUnicode(t) }
        var fdesc = d
        if cid {
            var arr: CGPDFArrayRef?
            var d0: CGPDFDictionaryRef?
            if CGPDFDictionaryGetArray(d, "DescendantFonts", &arr), let a = arr,
               CGPDFArrayGetDictionary(a, 0, &d0), let dd = d0 {
                fdesc = dd
                var v: CGPDFReal = 1000
                if CGPDFDictionaryGetNumber(dd, "DW", &v) { dw = CGFloat(v) }
                parseW(dd)
            }
        } else {
            var first: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(d, "FirstChar", &first)
            if let w = numArray(d, "Widths") { for (i, v) in w.enumerated() { widths[Int(first) + i] = v } }
        }
        var fd: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(fdesc, "FontDescriptor", &fd), let f = fd {
            var v: CGPDFReal = 0
            if CGPDFDictionaryGetNumber(f, "Ascent", &v), v > 0 { asc = CGFloat(v) / 1000 }
            if CGPDFDictionaryGetNumber(f, "Descent", &v), v != 0 { desc = abs(CGFloat(v)) / 1000 }
            if CGPDFDictionaryGetNumber(f, "MissingWidth", &v), v > 0 { missing = CGFloat(v) }
        }
    }

    private func parseW(_ d: CGPDFDictionaryRef) {
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(d, "W", &arr), let a = arr else { return }
        let n = CGPDFArrayGetCount(a)
        var i = 0
        while i < n {
            var c: CGPDFInteger = 0
            guard CGPDFArrayGetInteger(a, i, &c) else { i += 1; continue }
            var sub: CGPDFArrayRef?
            if CGPDFArrayGetArray(a, i + 1, &sub), let sa = sub {
                for k in 0..<CGPDFArrayGetCount(sa) {
                    var w: CGPDFReal = 0
                    CGPDFArrayGetNumber(sa, k, &w)
                    widths[Int(c) + k] = CGFloat(w)
                }
                i += 2
            } else {
                var c2: CGPDFInteger = 0
                var w: CGPDFReal = 0
                if CGPDFArrayGetInteger(a, i + 1, &c2), CGPDFArrayGetNumber(a, i + 2, &w), c2 >= c, c2 - c < 70000 {
                    for k in Int(c)...Int(c2) { widths[k] = CGFloat(w) }
                }
                i += 3
            }
        }
    }

    private func parseToUnicode(_ s: CGPDFStreamRef) {
        var fmt = CGPDFDataFormat.raw
        guard let cf = CGPDFStreamCopyData(s, &fmt), let text = String(data: cf as Data, encoding: .isoLatin1) else { return }
        func uni(_ hex: String) -> String {
            var bytes = [UInt8]()
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let end = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
                bytes.append(UInt8(hex[idx..<end], radix: 16) ?? 0)
                idx = end
            }
            return String(data: Data(bytes), encoding: .utf16BigEndian) ?? ""
        }
        let ns = text as NSString
        guard let block = try? NSRegularExpression(pattern: "begin(bfchar|bfrange)(.*?)end(?:bfchar|bfrange)", options: [.dotMatchesLineSeparators]),
              let pair = try? NSRegularExpression(pattern: "<([0-9A-Fa-f]+)>\\s*<([0-9A-Fa-f]+)>", options: []),
              let triple = try? NSRegularExpression(pattern: "<([0-9A-Fa-f]+)>\\s*<([0-9A-Fa-f]+)>\\s*<([0-9A-Fa-f]+)>", options: []),
              let arrayR = try? NSRegularExpression(pattern: "<([0-9A-Fa-f]+)>\\s*<([0-9A-Fa-f]+)>\\s*\\[([^\\]]*)\\]", options: []),
              let hexR = try? NSRegularExpression(pattern: "<([0-9A-Fa-f]+)>", options: [])
        else { return }
        for m in block.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
            let kind = ns.substring(with: m.range(at: 1))
            let body = ns.substring(with: m.range(at: 2))
            let bns = body as NSString
            let br = NSRange(location: 0, length: bns.length)
            if kind == "bfchar" {
                for p in pair.matches(in: body, options: [], range: br) {
                    if let code = Int(bns.substring(with: p.range(at: 1)), radix: 16) {
                        toUni[code] = uni(bns.substring(with: p.range(at: 2)))
                    }
                }
            } else {
                for t in triple.matches(in: body, options: [], range: br) {
                    let lo = Int(bns.substring(with: t.range(at: 1)), radix: 16) ?? 0
                    let hi = Int(bns.substring(with: t.range(at: 2)), radix: 16) ?? 0
                    let dst = uni(bns.substring(with: t.range(at: 3)))
                    guard hi >= lo, hi - lo < 70000, let last = dst.unicodeScalars.last else { continue }
                    var pre = String.UnicodeScalarView()
                    pre.append(contentsOf: dst.unicodeScalars.dropLast())
                    for c in lo...hi {
                        if let sc = UnicodeScalar(last.value + UInt32(c - lo)) {
                            var v = pre
                            v.append(sc)
                            toUni[c] = String(v)
                        }
                    }
                }
                for a in arrayR.matches(in: body, options: [], range: br) {
                    let lo = Int(bns.substring(with: a.range(at: 1)), radix: 16) ?? 0
                    let list = bns.substring(with: a.range(at: 3))
                    let lns = list as NSString
                    for (k, h) in hexR.matches(in: list, options: [], range: NSRange(location: 0, length: lns.length)).enumerated() {
                        toUni[lo + k] = uni(lns.substring(with: h.range(at: 1)))
                    }
                }
            }
        }
    }
}

final class Collector {
    var gs = GState()
    var stack: [GState] = []
    var subs: [SubPath] = []
    var cur = SubPath()
    var pendingClip = false
    var items: [PageItem] = []
    var runs: [TextRun] = []
    var tm = CGAffineTransform.identity, tlm = CGAffineTransform.identity
    var leading: CGFloat = 0
    var ops: [ShowOp] = []
    var fontCache = [Int: FontInfo]()
    var tc: CGFloat = 0, tw: CGFloat = 0, th: CGFloat = 1, rise: CGFloat = 0, renderMode = 0
    var btID = 0, formID = 0, formCounter = 0, mcCounter = 0
    var mcStack = [Int]()
    var mcidStack = [Int]()
    var streams: [CGPDFContentStreamRef] = []
    var depth = 0
    var current: CGPDFContentStreamRef? { streams.last }

    static func from(_ info: UnsafeMutableRawPointer?) -> Collector {
        Unmanaged<Collector>.fromOpaque(info!).takeUnretainedValue()
    }
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(gs.ctm) }
    func flush() { if !cur.pts.isEmpty { subs.append(cur) }; cur = SubPath() }
    func move(_ q: CGPoint) { flush(); cur.pts = [PDFPoint(a: q, l: q, r: q)] }
    func line(_ q: CGPoint) { if !cur.pts.isEmpty { cur.pts.append(PDFPoint(a: q, l: q, r: q)) } }
    func curve(_ c1: CGPoint?, _ c2: CGPoint, _ q: CGPoint) {
        guard var last = cur.pts.last else { return }
        last.r = c1 ?? last.a
        cur.pts[cur.pts.count - 1] = last
        cur.pts.append(PDFPoint(a: q, l: c2, r: q))
    }
    func closeSub() {
        guard !cur.pts.isEmpty else { return }
        cur.closed = true
        if cur.pts.count > 1, let f = cur.pts.first, let l = cur.pts.last,
           abs(f.a.x - l.a.x) < 0.001, abs(f.a.y - l.a.y) < 0.001 {
            cur.pts[0].l = l.l
            cur.pts.removeLast()
        }
        flush()
    }
    func endPath() {
        flush()
        if pendingClip {
            gs.clip = subs; pendingClip = false
            let pts = subs.flatMap { $0.pts.map { $0.a } }
            if let x0 = pts.map({ $0.x }).min(), let x1 = pts.map({ $0.x }).max(),
               let y0 = pts.map({ $0.y }).min(), let y1 = pts.map({ $0.y }).max() {
                gs.clipKey = "\(Int(x0.rounded())),\(Int(y0.rounded())),\(Int(x1.rounded())),\(Int(y1.rounded()))"
            } else { gs.clipKey = "" }
        }
        subs = []; cur = SubPath()
    }
    func paint(fill: Bool, stroke: Bool, close: Bool) {
        if close { closeSub() }
        flush()
        let grad = fill ? gs.fillGrad : nil
        let f = (fill && grad == nil) ? gs.fill : nil
        let st = stroke ? gs.stroke : nil
        if !subs.isEmpty, f != nil || st != nil || grad != nil {
            let scale = sqrt(abs(gs.ctm.a * gs.ctm.d - gs.ctm.b * gs.ctm.c))
            items.append(.shape(Shape(subs: subs, fill: f, grad: grad, stroke: st,
                                      weight: max(gs.lw * scale, 0.25), fa: gs.fa, sa: gs.sa)))
        }
        endPath()
    }
    func setFill(_ c: PDFColor?) { gs.fill = c; gs.fillGrad = nil }
    func fillOperand(_ s: CGPDFScannerRef) {
        var nm: UnsafePointer<CChar>?
        if CGPDFScannerPopName(s, &nm), let name = nm {
            setFill(nil)
            guard let cs = current, let obj = CGPDFContentStreamGetResource(cs, "Pattern", name),
                  let fd = funcDict(obj) else { return }
            var pt: CGPDFInteger = 0
            CGPDFDictionaryGetInteger(fd.0, "PatternType", &pt)
            var sd: CGPDFDictionaryRef?
            guard pt == 2, CGPDFDictionaryGetDictionary(fd.0, "Shading", &sd), let shd = sd else { return }
            let v = numArray(fd.0, "Matrix") ?? [1, 0, 0, 1, 0, 0]
            let pm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
            gs.fillGrad = makeGradient(shd, pm)
        } else {
            setFill(PDFColor.make(allNums(s)))
        }
    }
    func td(_ x: CGFloat, _ y: CGFloat) { tlm = CGAffineTransform(translationX: x, y: y).concatenating(tlm); tm = tlm }
    func fontInfo(_ d: CGPDFDictionaryRef) -> FontInfo {
        let k = addr(d)
        if let f = fontCache[k] { return f }
        let f = FontInfo(d)
        fontCache[k] = f
        return f
    }

    /// Shows text with exact glyph positions (from the font's own widths, character/word spacing and TJ adjustments).
    func show(_ parts: [ShowPart]) {
        guard renderMode != 3, let font = gs.finfo else { return }
        let fs = gs.fsize
        let m = tm.concatenating(gs.ctm)
        func pt(_ x: CGFloat) -> CGPoint { CGPoint(x: x, y: rise).applying(m) }
        var dx: CGFloat = 0
        var glyphs = [Glyph]()
        for part in parts {
            switch part {
            case .adj(let a):
                let gapEm = -a / 1000
                let before = dx
                dx += gapEm * fs * th
                if !glyphs.isEmpty, gapEm >= 1.0 {
                    glyphs.append(Glyph(ch: "\t", x: pt(dx).x, x1: pt(dx).x))
                } else if let last = glyphs.last, gapEm >= 0.2, last.ch != " ", last.ch != "\t" {
                    glyphs.append(Glyph(ch: " ", x: pt(before).x, x1: pt(dx).x))
                }
            case .bytes(let b):
                var i = 0
                while i < b.count {
                    var code = Int(b[i]), len = 1
                    if font.cid, i + 1 < b.count { code = (Int(b[i]) << 8) | Int(b[i + 1]); len = 2 }
                    i += len
                    let w = (font.widths[code] ?? (font.cid ? font.dw : font.missing)) / 1000 * fs
                    let adv = (w + tc + ((!font.cid && code == 32) ? tw : 0)) * th
                    let ch = font.toUni[code] ?? (font.cid ? "" : String(Character(UnicodeScalar(UInt8(truncatingIfNeeded: code)))))
                    if !ch.isEmpty { glyphs.append(Glyph(ch: ch, x: pt(dx).x, x1: pt(dx + adv).x)) }
                    dx += adv
                }
            }
        }
        let base = pt(0)
        let eff = abs(fs) * sqrt(abs(m.a * m.d - m.b * m.c))
        let mcid = formID == 0 ? (mcidStack.last(where: { $0 >= 0 }) ?? -1) : -1
        runs.append(TextRun(origin: base, font: font.base, size: eff, color: gs.fill, bt: btID, form: formID,
                            clip: gs.clipKey, mc: mcStack.first ?? 0, mcid: mcid))
        if !glyphs.isEmpty {
            ops.append(ShowOp(bt: btID, form: formID, mcid: mcid, clip: gs.clipKey, mc: mcStack.first ?? 0,
                              font: font.base, size: eff, color: gs.fill, base: base,
                              asc: font.asc, desc: font.desc, glyphs: glyphs))
        }
        tm = CGAffineTransform(translationX: dx, y: 0).concatenating(tm)
    }

    func scan(_ cs: CGPDFContentStreamRef) {
        guard depth < 6, let table = CGPDFOperatorTableCreate() else { return }
        depth += 1
        func set(_ n: String, _ cb: @escaping CGPDFOperatorCallback) { CGPDFOperatorTableSetCallback(table, n, cb) }

        set("q") { _, i in let c = Collector.from(i); c.stack.append(c.gs) }
        set("Q") { _, i in let c = Collector.from(i); if let l = c.stack.popLast() { c.gs = l } }
        set("cm") { s, i in
            guard let v = nums(s, 6) else { return }
            let c = Collector.from(i)
            c.gs.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(c.gs.ctm)
        }
        // Paths
        set("m") { s, i in if let v = nums(s, 2) { let c = Collector.from(i); c.move(c.p(v[0], v[1])) } }
        set("l") { s, i in if let v = nums(s, 2) { let c = Collector.from(i); c.line(c.p(v[0], v[1])) } }
        set("c") { s, i in
            if let v = nums(s, 6) { let c = Collector.from(i); c.curve(c.p(v[0], v[1]), c.p(v[2], v[3]), c.p(v[4], v[5])) }
        }
        set("v") { s, i in
            if let v = nums(s, 4) { let c = Collector.from(i); c.curve(nil, c.p(v[0], v[1]), c.p(v[2], v[3])) }
        }
        set("y") { s, i in
            if let v = nums(s, 4) { let c = Collector.from(i); c.curve(c.p(v[0], v[1]), c.p(v[2], v[3]), c.p(v[2], v[3])) }
        }
        set("h") { _, i in Collector.from(i).closeSub() }
        set("re") { s, i in
            guard let v = nums(s, 4) else { return }
            let c = Collector.from(i)
            c.move(c.p(v[0], v[1])); c.line(c.p(v[0] + v[2], v[1]))
            c.line(c.p(v[0] + v[2], v[1] + v[3])); c.line(c.p(v[0], v[1] + v[3]))
            c.closeSub()
        }
        set("W") { _, i in Collector.from(i).pendingClip = true }
        set("W*") { _, i in Collector.from(i).pendingClip = true }
        set("S") { _, i in Collector.from(i).paint(fill: false, stroke: true, close: false) }
        set("s") { _, i in Collector.from(i).paint(fill: false, stroke: true, close: true) }
        set("f") { _, i in Collector.from(i).paint(fill: true, stroke: false, close: false) }
        set("F") { _, i in Collector.from(i).paint(fill: true, stroke: false, close: false) }
        set("f*") { _, i in Collector.from(i).paint(fill: true, stroke: false, close: false) }
        set("B") { _, i in Collector.from(i).paint(fill: true, stroke: true, close: false) }
        set("B*") { _, i in Collector.from(i).paint(fill: true, stroke: true, close: false) }
        set("b") { _, i in Collector.from(i).paint(fill: true, stroke: true, close: true) }
        set("b*") { _, i in Collector.from(i).paint(fill: true, stroke: true, close: true) }
        set("n") { _, i in Collector.from(i).endPath() }
        // Colour and state
        set("w") { s, i in if let v = nums(s, 1) { Collector.from(i).gs.lw = v[0] } }
        set("g") { s, i in if let v = nums(s, 1) { Collector.from(i).setFill(PDFColor.make(v)) } }
        set("G") { s, i in if let v = nums(s, 1) { Collector.from(i).gs.stroke = PDFColor.make(v) } }
        set("rg") { s, i in if let v = nums(s, 3) { Collector.from(i).setFill(PDFColor.make(v)) } }
        set("RG") { s, i in if let v = nums(s, 3) { Collector.from(i).gs.stroke = PDFColor.make(v) } }
        set("k") { s, i in if let v = nums(s, 4) { Collector.from(i).setFill(PDFColor.make(v)) } }
        set("K") { s, i in if let v = nums(s, 4) { Collector.from(i).gs.stroke = PDFColor.make(v) } }
        set("sc") { s, i in Collector.from(i).fillOperand(s) }
        set("scn") { s, i in Collector.from(i).fillOperand(s) }
        set("SC") { s, i in Collector.from(i).gs.stroke = PDFColor.make(allNums(s)) }
        set("SCN") { s, i in Collector.from(i).gs.stroke = PDFColor.make(allNums(s)) }
        set("gs") { s, i in
            let c = Collector.from(i)
            var nm: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(s, &nm), let name = nm, let cs = c.current,
                  let obj = CGPDFContentStreamGetResource(cs, "ExtGState", name) else { return }
            var d: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(obj, .dictionary, &d), let dict = d else { return }
            var x: CGPDFReal = 0
            if CGPDFDictionaryGetNumber(dict, "ca", &x) { c.gs.fa = CGFloat(x) }
            if CGPDFDictionaryGetNumber(dict, "CA", &x) { c.gs.sa = CGFloat(x) }
            if CGPDFDictionaryGetNumber(dict, "LW", &x) { c.gs.lw = CGFloat(x) }
        }
        // Gradients painted directly into the current clip
        set("sh") { s, i in
            let c = Collector.from(i)
            var nm: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(s, &nm), let name = nm, let cs = c.current,
                  let obj = CGPDFContentStreamGetResource(cs, "Shading", name), let fd = funcDict(obj),
                  let g = makeGradient(fd.0, c.gs.ctm), let clip = c.gs.clip else { return }
            c.items.append(.shape(Shape(subs: clip, fill: nil, grad: g, stroke: nil, weight: 0, fa: c.gs.fa, sa: c.gs.sa)))
        }
        // Text state (font, size, colour, position)
        set("BT") { _, i in let c = Collector.from(i); c.btID += 1; c.tm = .identity; c.tlm = .identity }
        set("BMC") { _, i in
            let c = Collector.from(i); c.mcCounter += 1; c.mcStack.append(c.mcCounter); c.mcidStack.append(-1)
        }
        set("BDC") { s, i in
            let c = Collector.from(i)
            c.mcCounter += 1
            var mcid = -1
            var dict: CGPDFDictionaryRef?
            if !CGPDFScannerPopDictionary(s, &dict) {
                var nm: UnsafePointer<CChar>?
                if CGPDFScannerPopName(s, &nm), let name = nm, let cs = c.current,
                   let obj = CGPDFContentStreamGetResource(cs, "Properties", name) {
                    CGPDFObjectGetValue(obj, .dictionary, &dict)
                }
            }
            if let d = dict {
                var v: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(d, "MCID", &v) { mcid = Int(v) }
            }
            c.mcStack.append(c.mcCounter); c.mcidStack.append(mcid)
        }
        set("EMC") { _, i in let c = Collector.from(i); _ = c.mcStack.popLast(); _ = c.mcidStack.popLast() }
        set("Tm") { s, i in
            guard let v = nums(s, 6) else { return }
            let c = Collector.from(i)
            c.tm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]); c.tlm = c.tm
        }
        set("Td") { s, i in if let v = nums(s, 2) { Collector.from(i).td(v[0], v[1]) } }
        set("TD") { s, i in if let v = nums(s, 2) { let c = Collector.from(i); c.leading = -v[1]; c.td(v[0], v[1]) } }
        set("TL") { s, i in if let v = nums(s, 1) { Collector.from(i).leading = v[0] } }
        set("T*") { _, i in let c = Collector.from(i); c.td(0, -c.leading) }
        set("Tf") { s, i in
            let c = Collector.from(i)
            var sz: CGPDFReal = 0
            var nm: UnsafePointer<CChar>?
            guard CGPDFScannerPopNumber(s, &sz), CGPDFScannerPopName(s, &nm), let name = nm else { return }
            c.gs.fsize = CGFloat(sz)
            if let cs = c.current, let obj = CGPDFContentStreamGetResource(cs, "Font", name), let fd = funcDict(obj) {
                var bf: UnsafePointer<CChar>?
                if CGPDFDictionaryGetName(fd.0, "BaseFont", &bf), let b = bf { c.gs.font = String(cString: b) }
                var stn: UnsafePointer<CChar>?
                c.gs.cid = CGPDFDictionaryGetName(fd.0, "Subtype", &stn) && stn.map { String(cString: $0) } == "Type0"
                c.gs.finfo = c.fontInfo(fd.0)
            }
        }
        set("Tj") { s, i in Collector.from(i).show(popBytes(s)) }
        set("TJ") { s, i in
            var arr: CGPDFArrayRef?
            var parts = [ShowPart]()
            if CGPDFScannerPopArray(s, &arr), let a = arr {
                for k in 0..<CGPDFArrayGetCount(a) {
                    var str: CGPDFStringRef?
                    var x: CGPDFReal = 0
                    if CGPDFArrayGetString(a, k, &str), let sp = str, let ptr = CGPDFStringGetBytePtr(sp) {
                        parts.append(.bytes(Array(UnsafeBufferPointer(start: ptr, count: CGPDFStringGetLength(sp)))))
                    } else if CGPDFArrayGetNumber(a, k, &x) {
                        parts.append(.adj(CGFloat(x)))
                    }
                }
            }
            Collector.from(i).show(parts)
        }
        set("'") { s, i in let c = Collector.from(i); c.td(0, -c.leading); c.show(popBytes(s)) }
        set("\"") { s, i in
            let c = Collector.from(i)
            let b = popBytes(s)
            if let v = nums(s, 2) { c.tw = v[0]; c.tc = v[1] }
            c.td(0, -c.leading); c.show(b)
        }
        set("Tc") { s, i in if let v = nums(s, 1) { Collector.from(i).tc = v[0] } }
        set("Tw") { s, i in if let v = nums(s, 1) { Collector.from(i).tw = v[0] } }
        set("Tz") { s, i in if let v = nums(s, 1) { Collector.from(i).th = v[0] / 100 } }
        set("Ts") { s, i in if let v = nums(s, 1) { Collector.from(i).rise = v[0] } }
        set("Tr") { s, i in if let v = nums(s, 1) { Collector.from(i).renderMode = Int(v[0]) } }
        // Images and forms
        set("Do") { s, info in
            let c = Collector.from(info)
            var nm: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(s, &nm), let name = nm, let cs = c.current,
                  let obj = CGPDFContentStreamGetResource(cs, "XObject", name) else { return }
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(obj, .stream, &stream), let st = stream,
                  let dict = CGPDFStreamGetDictionary(st) else { return }
            var sub: UnsafePointer<CChar>?
            CGPDFDictionaryGetName(dict, "Subtype", &sub)
            let kind = sub.map { String(cString: $0) } ?? ""
            if kind == "Image" {
                let r = CGRect(x: 0, y: 0, width: 1, height: 1).applying(c.gs.ctm)
                c.items.append(.image(PDFImage(rect: r, stream: st, alpha: c.gs.fa, fill: c.gs.fill)))
            } else if kind == "Form" {
                let saved = c.gs, savedStack = c.stack, savedForm = c.formID
                c.formCounter += 1; c.formID = c.formCounter
                if let v = numArray(dict, "Matrix"), v.count == 6 {
                    c.gs.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(c.gs.ctm)
                }
                var res: CGPDFDictionaryRef?
                CGPDFDictionaryGetDictionary(dict, "Resources", &res)
                c.scan(CGPDFContentStreamCreateWithStream(st, res ?? dict, cs))
                c.gs = saved; c.stack = savedStack; c.formID = savedForm
            }
        }
        streams.append(cs)
        let scanner = CGPDFScannerCreate(cs, table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        streams.removeLast()
        depth -= 1
    }
}

/// PDF BaseFont name -> (family, style) for InDesign.
func fontNames(_ base: String) -> (String, String) {
    var n = base
    if n.count > 7, n[n.index(n.startIndex, offsetBy: 6)] == "+" { n = String(n.dropFirst(7)) }
    if let f = NSFont(name: n, size: 12) {
        return (f.familyName ?? n, (f.fontDescriptor.object(forKey: .face) as? String) ?? "Regular")
    }
    var parts = n.components(separatedBy: CharacterSet(charactersIn: "-,"))
    var fam = parts.removeFirst()
    for suf in ["PSMT", "MT", "PS"] where fam.hasSuffix(suf) && fam.count > suf.count {
        fam = String(fam.dropLast(suf.count)); break
    }
    var style = parts.joined(separator: " ")
    for suf in ["MT", "PS"] where style.hasSuffix(suf) { style = String(style.dropLast(suf.count)) }
    var out = ""
    for ch in style { if ch.isUppercase, !out.isEmpty, out.last != " " { out += " " }; out.append(ch) }
    return (fam, out.isEmpty ? "Regular" : out)
}

enum ImageExtractor {
    static func scan(on page: PDFPage) -> (items: [PageItem], runs: [TextRun], ops: [ShowOp]) {
        guard let ref = page.pageRef else { return ([], [], []) }
        let c = Collector()
        c.scan(CGPDFContentStreamCreateWithPage(ref))
        return (c.items, c.runs, c.ops)
    }

    static func png(_ img: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }

    static var failures: [String] = []
    static var lastFailure = ""

    static func csNamed(_ n: String) -> Int? {
        switch n {
        case "DeviceGray", "CalGray", "G": return 1
        case "DeviceRGB", "CalRGB", "RGB": return 3
        case "DeviceCMYK", "CMYK": return 4
        default: return nil
        }
    }
    static func toRGB(_ c: [UInt8]) -> [UInt8] {
        if c.count == 1 { return [c[0], c[0], c[0]] }
        if c.count == 4 {
            let k = 1 - Double(c[3]) / 255
            return (0..<3).map { UInt8((1 - Double(c[$0]) / 255) * k * 255) }
        }
        return Array(c.prefix(3))
    }
    /// (components, optional RGB palette for Indexed spaces)
    static func csFrom(_ o: CGPDFObjectRef) -> (Int, [UInt8]?)? {
        var nm: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(o, .name, &nm), let n = nm {
            guard let k = csNamed(String(cString: n)) else { return nil }
            return (k, nil)
        }
        var arr: CGPDFArrayRef?
        guard CGPDFObjectGetValue(o, .array, &arr), let a = arr, CGPDFArrayGetName(a, 0, &nm), let n0 = nm else { return nil }
        let kind = String(cString: n0)
        if kind == "ICCBased" {
            var st: CGPDFStreamRef?
            guard CGPDFArrayGetStream(a, 1, &st), let s = st, let d = CGPDFStreamGetDictionary(s) else { return nil }
            var n: CGPDFInteger = 3
            CGPDFDictionaryGetInteger(d, "N", &n)
            return (Int(n), nil)
        }
        if kind == "Indexed" || kind == "I" {
            var bo: CGPDFObjectRef?
            var hival: CGPDFInteger = 255
            guard CGPDFArrayGetObject(a, 1, &bo), let b = bo, let base = csFrom(b) else { return nil }
            CGPDFArrayGetInteger(a, 2, &hival)
            var bytes = [UInt8]()
            var str: CGPDFStringRef?
            var lst: CGPDFStreamRef?
            if CGPDFArrayGetString(a, 3, &str), let sp = str, let ptr = CGPDFStringGetBytePtr(sp) {
                bytes = Array(UnsafeBufferPointer(start: ptr, count: CGPDFStringGetLength(sp)))
            } else if CGPDFArrayGetStream(a, 3, &lst), let ls = lst {
                var f = CGPDFDataFormat.raw
                if let cf = CGPDFStreamCopyData(ls, &f) { bytes = [UInt8](cf as Data) }
            }
            var pal = [UInt8]()
            let bn = base.0
            for k in 0...Int(hival) {
                guard (k + 1) * bn <= bytes.count else { break }
                pal += toRGB(Array(bytes[k * bn..<(k + 1) * bn]))
            }
            return (1, pal)
        }
        guard let k = csNamed(kind) else { return nil }
        return (k, nil)
    }
    static func unpack(_ data: [UInt8], w: Int, h: Int, comps: Int, bpc: Int, scale: Bool) -> [UInt8]? {
        let rowBytes = (w * comps * bpc + 7) / 8
        guard rowBytes * h <= data.count, [1, 2, 4, 8, 16].contains(bpc) else { return nil }
        var out = [UInt8](repeating: 0, count: w * h * comps)
        let maxv = (1 << bpc) - 1
        for y in 0..<h {
            for k in 0..<(w * comps) {
                var v = 0
                if bpc == 8 { v = Int(data[y * rowBytes + k]) }
                else if bpc == 16 { v = Int(data[y * rowBytes + k * 2]) }
                else {
                    let bit = k * bpc
                    v = (Int(data[y * rowBytes + bit / 8]) >> (8 - bpc - bit % 8)) & maxv
                    if scale { v = v * 255 / maxv }
                }
                out[y * w * comps + k] = UInt8(v)
            }
        }
        return out
    }
    static func cgImage(_ px: [UInt8], w: Int, h: Int, comps: Int, alpha: Bool) -> CGImage? {
        guard let prov = CGDataProvider(data: Data(px) as CFData) else { return nil }
        let space = comps == 4 ? CGColorSpaceCreateDeviceCMYK() : (comps == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB())
        let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.none.rawValue
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8 * comps, bytesPerRow: w * comps,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: prov, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Decodes an image XObject to a CGImage (and keeps the original bytes if it is a JPEG).
    static func decode(_ stream: CGPDFStreamRef, fill: PDFColor?) -> (img: CGImage, jpeg: Data?)? {
        lastFailure = ""
        guard let dict = CGPDFStreamGetDictionary(stream) else { lastFailure = "no dictionary"; return nil }
        var w: CGPDFInteger = 0, h: CGPDFInteger = 0, bpc: CGPDFInteger = 8
        CGPDFDictionaryGetInteger(dict, "Width", &w)
        CGPDFDictionaryGetInteger(dict, "Height", &h)
        CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bpc)
        var isMask = false
        var mb: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dict, "ImageMask", &mb) { isMask = mb != 0 }
        var fmt = CGPDFDataFormat.raw
        guard w > 0, h > 0, let cf = CGPDFStreamCopyData(stream, &fmt) else { lastFailure = "no data"; return nil }
        let data = cf as Data
        if fmt == .jpegEncoded || fmt == .JPEG2000 {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { lastFailure = "undecodable JPEG/JPX"; return nil }
            return (img, fmt == .jpegEncoded ? data : nil)
        }
        let W = Int(w), H = Int(h)
        let bytes = [UInt8](data)
        if isMask {
            guard let bits = unpack(bytes, w: W, h: H, comps: 1, bpc: 1, scale: false) else { lastFailure = "bad stencil mask"; return nil }
            var inv = false
            if let dec = numArray(dict, "Decode"), dec.count == 2, dec[0] == 1 { inv = true }
            let fv: [UInt8] = (fill?.v ?? [0, 0, 0, 1]).map { UInt8(max(0, min(255, $0 * 255))) }
            let rgb = toRGB(fv)
            var px = [UInt8](repeating: 0, count: W * H * 4)
            for k in 0..<(W * H) {
                let paint = (bits[k] == 0) != inv
                if paint { px[k * 4] = rgb[0]; px[k * 4 + 1] = rgb[1]; px[k * 4 + 2] = rgb[2]; px[k * 4 + 3] = 255 }
            }
            if let img = cgImage(px, w: W, h: H, comps: 4, alpha: true) { return (img, nil) }
            lastFailure = "stencil build failed"; return nil
        }
        var obj: CGPDFObjectRef?
        var info: (Int, [UInt8]?)?
        if CGPDFDictionaryGetObject(dict, "ColorSpace", &obj), let o = obj { info = csFrom(o) }
        if info == nil {
            let guess = (data.count * 8) / max(1, W * H * Int(bpc))
            if [1, 3, 4].contains(guess) { info = (guess, nil) }
        }
        guard fmt == .raw, let cs = info else { lastFailure = "unsupported colour space, bpc \(bpc)"; return nil }
        guard let px = unpack(bytes, w: W, h: H, comps: cs.0, bpc: Int(bpc), scale: cs.1 == nil) else {
            lastFailure = "unsupported bit depth \(bpc) / data size"; return nil
        }
        if let pal = cs.1 {
            var rgb = [UInt8](repeating: 0, count: W * H * 3)
            for k in 0..<(W * H) {
                let i = min(Int(px[k]) * 3, max(0, pal.count - 3))
                if pal.count >= 3 { rgb[k * 3] = pal[i]; rgb[k * 3 + 1] = pal[i + 1]; rgb[k * 3 + 2] = pal[i + 2] }
            }
            if let img = cgImage(rgb, w: W, h: H, comps: 3, alpha: false) { return (img, nil) }
        } else if let img = cgImage(px, w: W, h: H, comps: cs.0, alpha: false) {
            return (img, nil)
        }
        lastFailure = "could not build image (\(cs.0) components)"
        return nil
    }

    static func export(_ im: PDFImage, page: PDFPage) -> ExportedImage? {
        if let d = decode(im.stream, fill: im.fill) {
            // Soft mask (transparency)
            if let dict = CGPDFStreamGetDictionary(im.stream) {
                var ms: CGPDFStreamRef?
                if CGPDFDictionaryGetStream(dict, "SMask", &ms), let m = ms,
                   let md = CGPDFStreamGetDictionary(m) {
                    var mw: CGPDFInteger = 0, mh: CGPDFInteger = 0
                    CGPDFDictionaryGetInteger(md, "Width", &mw)
                    CGPDFDictionaryGetInteger(md, "Height", &mh)
                    var fmt = CGPDFDataFormat.raw
                    if mw > 0, mh > 0, let cf = CGPDFStreamCopyData(m, &fmt), fmt == .raw,
                       (cf as Data).count == Int(mw * mh) {
                        let mask = [UInt8](cf as Data)
                        let w = d.img.width, h = d.img.height
                        if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                            ctx.draw(d.img, in: CGRect(x: 0, y: 0, width: w, height: h))
                            if let buf = ctx.data?.assumingMemoryBound(to: UInt8.self) {
                                for y in 0..<h {
                                    let my = y * Int(mh) / h
                                    for x in 0..<w {
                                        let a = Int(mask[my * Int(mw) + x * Int(mw) / w])
                                        let o = (y * w + x) * 4
                                        buf[o] = UInt8(Int(buf[o]) * a / 255)
                                        buf[o + 1] = UInt8(Int(buf[o + 1]) * a / 255)
                                        buf[o + 2] = UInt8(Int(buf[o + 2]) * a / 255)
                                        buf[o + 3] = UInt8(a)
                                    }
                                }
                                if let out = ctx.makeImage(), let data = png(out) {
                                    return ExportedImage(data: data, ext: "png", pw: CGFloat(w), ph: CGFloat(h))
                                }
                            }
                        }
                    }
                }
            }
            if let j = d.jpeg { return ExportedImage(data: j, ext: "jpg", pw: CGFloat(d.img.width), ph: CGFloat(d.img.height)) }
            if let out = png(d.img) { return ExportedImage(data: out, ext: "png", pw: CGFloat(d.img.width), ph: CGFloat(d.img.height)) }
        }
        failures.append("image \(Int(im.rect.width))x\(Int(im.rect.height)) at (\(Int(im.rect.minX)), \(Int(im.rect.minY))) rasterised: \(lastFailure)")
        // Fallback: rasterise the region of the page (text on top gets baked in).
        guard let ref = page.pageRef else { return nil }
        let scale: CGFloat = 3
        let pw = Int(im.rect.width * scale), ph = Int(im.rect.height * scale)
        guard pw > 0, ph > 0,
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -im.rect.minX, y: -im.rect.minY)
        ctx.drawPDFPage(ref)
        guard let img = ctx.makeImage(), let out = png(img) else { return nil }
        return ExportedImage(data: out, ext: "png", pw: CGFloat(pw), ph: CGFloat(ph))
    }
}

extension IDMLWriter {
    static func pathXML(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> String {
        func pt(_ x: CGFloat, _ y: CGFloat) -> String {
            "<PathPointType Anchor=\"\(f(x)) \(f(y))\" LeftDirection=\"\(f(x)) \(f(y))\" RightDirection=\"\(f(x)) \(f(y))\"/>"
        }
        return "<Properties><PathGeometry><GeometryPathType PathOpen=\"false\"><PathPointArray>"
            + pt(x0, y0) + pt(x0, y1) + pt(x1, y1) + pt(x1, y0)
            + "</PathPointArray></GeometryPathType></PathGeometry></Properties>"
    }
}

// MARK: - Tagged PDF structure (Affinity writes one /Sect per text frame, one /P per line)

/// Address of a CGPDF object, usable as a dictionary key whatever Swift type the SDK imports it as.
private func addr<T>(_ x: T) -> Int { withUnsafeBytes(of: x) { $0.load(as: Int.self) } }

final class StructMap {
    private var groups = [Int: [Int: (frame: Int, para: Int)]]()   // /Pg address -> MCID -> ids
    private var directPage = [Int: Int]()                         // /Pg address -> page index (when identity matches)
    var matched = 0, unmatched = 0, frameCount = 0
    private var counter = 0

    init?(_ doc: CGPDFDocument) {
        guard doc.numberOfPages > 0, let cat = doc.catalog else { return nil }
        var root: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(cat, "StructTreeRoot", &root), let r = root else { return nil }
        visit(r, frame: nil, para: nil, pg: nil)
        frameCount = counter
        if matched == 0 { return nil }
        for i in 1...doc.numberOfPages {
            if let d = doc.page(at: i)?.dictionary, groups[addr(d)] != nil { directPage[addr(d)] = i - 1 }
        }
    }

    /// Frame / paragraph ids for the text objects of one page. Uses exact page identity when available,
    /// otherwise picks the tag group whose MCIDs best overlap the MCIDs found in the page's content.
    func lookup(page i: Int, mcids: Set<Int>) -> (frames: [Int: Int], paras: [Int: Int]) {
        var chosen: [Int: (frame: Int, para: Int)]? = nil
        if let hit = directPage.first(where: { $0.value == i }) { chosen = groups[hit.key] }
        if chosen == nil, !mcids.isEmpty {
            var best = 0.0
            for (_, g) in groups {
                let keys = Set(g.keys)
                let uni = keys.union(mcids).count
                let j = uni == 0 ? 0 : Double(keys.intersection(mcids).count) / Double(uni)
                if j > best { best = j; chosen = g }
            }
            if best < 0.5 { chosen = nil }
        }
        guard let g = chosen else { return ([:], [:]) }
        return (g.mapValues { $0.frame }, g.compactMapValues { $0.para >= 0 ? $0.para : nil })
    }

    private func name(_ d: CGPDFDictionaryRef, _ key: String) -> String? {
        var p: UnsafePointer<CChar>?
        return CGPDFDictionaryGetName(d, key, &p) ? p.map { String(cString: $0) } : nil
    }
    private func visit(_ node: CGPDFDictionaryRef, frame: Int?, para: Int?, pg: Int?) {
        var f = frame, pa = para, page = pg
        var pd: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(node, "Pg", &pd), let p = pd { page = addr(p) }
        switch name(node, "S") ?? "" {
        case "Sect": counter += 1; f = counter
        case "P":
            counter += 1; pa = counter
            if f == nil { f = counter }
        default: break
        }
        var k: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(node, "K", &k), let ko = k { visitK(ko, f, pa, page) }
    }
    private func visitK(_ obj: CGPDFObjectRef, _ f: Int?, _ pa: Int?, _ pg: Int?) {
        switch CGPDFObjectGetType(obj) {
        case .integer:
            var v: CGPDFInteger = 0
            if CGPDFObjectGetValue(obj, .integer, &v) { record(Int(v), f, pa, pg) }
        case .array:
            var a: CGPDFArrayRef?
            if CGPDFObjectGetValue(obj, .array, &a), let arr = a {
                for i in 0..<CGPDFArrayGetCount(arr) {
                    var o: CGPDFObjectRef?
                    if CGPDFArrayGetObject(arr, i, &o), let oo = o { visitK(oo, f, pa, pg) }
                }
            }
        case .dictionary:
            var d: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(obj, .dictionary, &d), let dict = d else { return }
            let t = name(dict, "Type")
            if t == "MCR" {
                var v: CGPDFInteger = 0
                var pd: CGPDFDictionaryRef?
                var p = pg
                if CGPDFDictionaryGetDictionary(dict, "Pg", &pd), let pp = pd { p = addr(pp) }
                if CGPDFDictionaryGetInteger(dict, "MCID", &v) { record(Int(v), f, pa, p) }
            } else if t != "OBJR" {
                visit(dict, frame: f, para: pa, pg: pg)
            }
        default: break
        }
    }
    private func record(_ mcid: Int, _ f: Int?, _ pa: Int?, _ pg: Int?) {
        guard let fr = f else { unmatched += 1; return }
        groups[pg ?? 0, default: [:]][mcid] = (fr, pa ?? -1)
        matched += 1
    }
}

// MARK: - Text layout (blocks, paragraphs, alignment, indents, tabs)

struct StyledChar { var ch: String; var font: String; var size: CGFloat; var color: PDFColor?; var x: CGFloat = 0; var x1: CGFloat = 0; var bt = -1, form = -1; var clip = ""; var mc = 0; var mcid = -1, frame = -1, para = -1; var by: CGFloat = 0, y0: CGFloat = 0, y1: CGFloat = 0 }
struct TLine { var chars: [StyledChar]; var r: CGRect; var by: CGFloat; var size: CGFloat; var tabs: [CGFloat]; var bt: Int; var form: Int; var clip: String; var mc: Int; var mcid = -1, frame = -1, para = -1 }
struct TBlock {
    var lines: [TLine]
    var left: CGFloat { lines.map { $0.r.minX }.min() ?? 0 }
    var right: CGFloat { lines.map { $0.r.maxX }.max() ?? 0 }
    var top: CGFloat { lines.map { $0.r.maxY }.max() ?? 0 }
    var bottom: CGFloat { lines.map { $0.r.minY }.min() ?? 0 }
}
struct StoryOut { var xml: String; var slack: CGFloat; var anchor: String; var pad: CGFloat; var debug: String }

enum GroupMode: String, CaseIterable, Identifiable {
    case auto, structure, textObject, clip, marked, geometry, perLine
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto-detect"
        case .structure: return "By PDF tags (tagged PDF)"
        case .textObject: return "By text object"
        case .clip: return "By clip box"
        case .marked: return "By marked content"
        case .geometry: return "By layout only"
        case .perLine: return "One box per line"
        }
    }
}

enum TextLayout {
    static func line(_ sel: PDFSelection, page: PDFPage, runs: [TextRun]) -> TLine? {
        let ns = (page.string ?? "") as NSString
        let r = sel.bounds(for: page)
        let near = runs.filter {
            $0.origin.y >= r.minY - 2 && $0.origin.y <= r.maxY + 2 && $0.origin.x >= r.minX - 2 && $0.origin.x <= r.maxX + 2
        }.sorted { $0.origin.x < $1.origin.x }
        let by = near.first?.origin.y ?? (r.minY + r.height * 0.22)
        var lineRuns = near.filter { abs($0.origin.y - by) < max(2, $0.size * 0.3) }
        if lineRuns.isEmpty { lineRuns = near }
        let size = lineRuns.map { $0.size }.max() ?? max(r.height * 0.8, 6)
        var out = [StyledChar](), tabs = [CGFloat]()
        var prevMax: CGFloat? = nil
        for k in 0..<sel.numberOfTextRanges(on: page) {
            let rg = sel.range(at: k, on: page)
            guard rg.length > 0 else { continue }
            for idx in rg.location..<(rg.location + rg.length) where idx < ns.length {
                let u = ns.character(at: idx)
                guard u >= 32 else { continue }
                let cb = page.characterBounds(at: idx)
                let cyMid = cb.minY + cb.height * 0.25
                let cands = near.filter { $0.origin.y >= cb.minY - 1.5 && $0.origin.y <= cb.maxY && $0.origin.x <= cb.minX + 1.5 }
                let bestDy = cands.map { abs($0.origin.y - cyMid) }.min() ?? 0
                let run = cands.filter { abs($0.origin.y - cyMid) <= bestDy + 0.75 }.max(by: { $0.origin.x < $1.origin.x })
                    ?? lineRuns.last(where: { $0.origin.x <= cb.minX + 1.5 }) ?? lineRuns.first
                let font = run?.font ?? "Helvetica", sz = run?.size ?? size, col = run?.color
                if let pm = prevMax, !out.isEmpty, cb.minX - pm > 1.5 * size {
                    let l = out[out.count - 1]
                    out.append(StyledChar(ch: "\t", font: l.font, size: l.size, color: l.color, x: cb.minX, x1: cb.minX, bt: l.bt, form: l.form, clip: l.clip, mc: l.mc, mcid: l.mcid, by: l.by, y0: cb.minY, y1: cb.maxY))
                    tabs.append(cb.minX)
                }
                out.append(StyledChar(ch: ns.substring(with: NSRange(location: idx, length: 1)), font: font, size: sz, color: col, x: cb.minX, x1: cb.maxX, bt: run?.bt ?? -1, form: run?.form ?? -1, clip: run?.clip ?? "", mc: run?.mc ?? 0, mcid: run?.mcid ?? -1, by: run?.origin.y ?? by, y0: cb.minY, y1: cb.maxY))
                prevMax = cb.maxX
            }
        }
        while let f = out.first, f.ch.trimmingCharacters(in: .whitespaces).isEmpty { out.removeFirst() }
        while let l = out.last, l.ch.trimmingCharacters(in: .whitespaces).isEmpty { out.removeLast() }
        guard !out.isEmpty else { return nil }
        return TLine(chars: out, r: r, by: by, size: size, tabs: tabs, bt: lineRuns.first?.bt ?? -1, form: lineRuns.first?.form ?? -1, clip: lineRuns.first?.clip ?? "", mc: lineRuns.first?.mc ?? 0, mcid: lineRuns.first?.mcid ?? -1)
    }

    static func key(_ l: TLine, _ m: GroupMode) -> String? {
        switch m {
        case .structure: return l.frame >= 0 ? "s\(l.frame)" : "x\(Int(l.by.rounded()))/\(Int(l.r.minX.rounded()))"
        case .textObject: return l.bt >= 0 ? "\(l.form)/\(l.bt)" : nil
        case .clip: return l.clip.isEmpty ? nil : "\(l.form)/\(l.clip)"
        case .marked: return l.mc > 0 ? "\(l.form)/\(l.mc)" : nil
        default: return nil
        }
    }
    static func groups(_ lines: [TLine], _ m: GroupMode) -> [String: Int]? {
        var d = [String: Int]()
        for l in lines { guard let k = key(l, m) else { return nil }; d[k, default: 0] += 1 }
        return d
    }
    /// Copies frame / paragraph ids from the PDF's tag tree onto each character, via its marked-content id.
    static func applyStructure(_ lines: inout [TLine], frames: [Int: Int], paras: [Int: Int]) {
        for k in lines.indices {
            for c in lines[k].chars.indices {
                let m = lines[k].chars[c].mcid
                lines[k].chars[c].frame = frames[m] ?? -1
                lines[k].chars[c].para = paras[m] ?? -1
            }
            if let f = lines[k].chars.first(where: { $0.frame >= 0 }) { lines[k].frame = f.frame; lines[k].para = f.para }
        }
    }

    static func ckey(_ c: StyledChar, _ m: GroupMode) -> String {
        switch m {
        case .structure: return c.frame >= 0 ? "s\(c.frame)" : "-"
        case .textObject: return "\(c.form)/\(c.bt)"
        case .clip: return c.clip.isEmpty ? "-" : "\(c.form)/\(c.clip)"
        case .marked: return c.mc > 0 ? "\(c.form)/\(c.mc)" : "-"
        default: return ""
        }
    }
    /// Cuts one PDFKit line into several lines wherever `boundary(i, chars)` says a new box starts at char i.
    static func segments(_ l: TLine, _ boundary: (Int, [StyledChar]) -> Bool) -> [TLine] {
        var cuts = [0]
        for i in 1..<max(l.chars.count, 1) where boundary(i, l.chars) { cuts.append(i) }
        cuts.append(l.chars.count)
        if cuts.count == 2 { return [l] }
        var out = [TLine]()
        for k in 0..<(cuts.count - 1) {
            var cs = Array(l.chars[cuts[k]..<cuts[k + 1]])
            while let f = cs.first, f.ch.trimmingCharacters(in: .whitespaces).isEmpty { cs.removeFirst() }
            while let e = cs.last, e.ch.trimmingCharacters(in: .whitespaces).isEmpty { cs.removeLast() }
            guard let f = cs.first, let e = cs.last else { continue }
            let x0 = cs.map { $0.x }.min() ?? f.x
            let x1 = max(cs.map { $0.x1 }.max() ?? e.x1, x0 + 1)
            let ys = cs.filter { $0.y1 > $0.y0 }
            let sy0 = ys.map { $0.y0 }.min() ?? l.r.minY, sy1 = ys.map { $0.y1 }.max() ?? l.r.maxY
            out.append(TLine(chars: cs, r: CGRect(x: x0, y: sy0, width: x1 - x0, height: sy1 - sy0), by: f.by != 0 ? f.by : l.by,
                             size: cs.map { $0.size }.max() ?? l.size,
                             tabs: l.tabs.filter { $0 >= x0 && $0 <= x1 },
                             bt: f.bt, form: f.form, clip: f.clip, mc: f.mc, mcid: f.mcid, frame: f.frame, para: f.para))
        }
        return out
    }
    /// Affinity writes every line as its own text object (BT...ET). PDFKit can join separate boxes that share a
    /// baseline, or even several stacked lines, so cut its lines wherever the PDF starts a new text object.
    /// Lines built directly from the PDF's text operators: exact positions, widths, fonts and tags.
    static func linesFromOps(_ ops: [ShowOp]) -> [TLine] {
        var order = [String](), groups = [String: [ShowOp]]()
        for op in ops where !op.glyphs.isEmpty {
            let k = "\(op.form)/\(op.bt)/\(Int((op.base.y * 2).rounded()))"
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(op)
        }
        var out = [TLine]()
        for k in order {
            guard let g = groups[k], let first = g.first else { continue }
            var chars = [StyledChar](), tabs = [CGFloat]()
            for op in g {
                for gl in op.glyphs {
                    chars.append(StyledChar(ch: gl.ch, font: op.font, size: op.size, color: op.color, x: gl.x, x1: gl.x1,
                                            bt: op.bt, form: op.form, clip: op.clip, mc: op.mc, mcid: op.mcid,
                                            by: op.base.y, y0: op.base.y - op.desc * op.size, y1: op.base.y + op.asc * op.size))
                    if gl.ch == "\t" { tabs.append(gl.x) }
                }
            }
            while let f = chars.first, f.ch.trimmingCharacters(in: .whitespaces).isEmpty { chars.removeFirst() }
            while let l = chars.last, l.ch.trimmingCharacters(in: .whitespaces).isEmpty { chars.removeLast() }
            guard !chars.isEmpty else { continue }
            let x0 = chars.map { $0.x }.min() ?? 0, x1 = max(chars.map { $0.x1 }.max() ?? 0, x0 + 1)
            let y0 = chars.map { $0.y0 }.min() ?? first.base.y, y1 = chars.map { $0.y1 }.max() ?? first.base.y
            out.append(TLine(chars: chars, r: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0), by: first.base.y,
                             size: g.map { $0.size }.max() ?? first.size, tabs: tabs.filter { $0 >= x0 && $0 <= x1 },
                             bt: first.bt, form: first.form, clip: first.clip, mc: first.mc, mcid: first.mcid))
        }
        return out
    }
    static func splitBT(_ l: TLine) -> [TLine] {
        segments(l) { i, cs in cs[i].bt >= 0 && cs[i - 1].bt >= 0 && cs[i].bt != cs[i - 1].bt }
    }
    static func split(_ lines: [TLine], _ m: GroupMode) -> [TLine] {
        switch m {
        case .structure:
            return lines.flatMap { l in
                segments(l) { i, cs in
                    ckey(cs[i], m) != ckey(cs[i - 1], m)
                        || (cs[i].frame < 0 && i >= 2 && cs[i - 1].ch == "\t" && cs[i].x - cs[i - 2].x1 > 2 * l.size)
                }
            }
        case .textObject, .clip, .marked:
            return lines.flatMap { l in segments(l) { i, cs in ckey(cs[i], m) != ckey(cs[i - 1], m) } }
        case .geometry, .perLine:
            return lines.flatMap { l in
                segments(l) { i, cs in i >= 2 && cs[i - 1].ch == "\t" && cs[i].x - cs[i - 2].x1 > 2 * l.size }
            }
        case .auto:
            return lines
        }
    }
    static func resolve(_ lines: [TLine], _ mode: GroupMode) -> GroupMode {
        guard mode == .auto else { return mode }
        if lines.contains(where: { $0.frame >= 0 }) { return .structure }
        for m in [GroupMode.clip, .marked, .textObject] {
            let sp = split(lines, m)
            guard let g = groups(sp, m), g.count > 1, let mx = g.values.max(),
                  g.values.contains(where: { $0 >= 2 }) else { continue }
            if sp.count < 6 || Double(mx) <= 0.7 * Double(sp.count) { return m }
        }
        return .geometry
    }
    static func stats(_ lines: [TLine], page: Int, used: GroupMode) -> String {
        func d(_ m: GroupMode) -> String {
            guard let g = groups(split(lines, m), m) else { return "n/a" }
            return "\(g.count) groups (largest \(g.values.max() ?? 0))"
        }
        return "Page \(page): \(lines.count) lines | PDF tags: \(d(.structure)) | text objects: \(d(.textObject)) | clip boxes: \(d(.clip)) | marked content: \(d(.marked)) | used: \(used.label)"
    }

    static func blocks(_ lines: [TLine], used: GroupMode) -> (blocks: [TBlock], used: GroupMode) {
        switch used {
        case .perLine:
            return (lines.map { TBlock(lines: [$0]) }, used)
        case .structure, .textObject, .clip, .marked:
            var order = [String](), map = [String: [TLine]]()
            for l in lines {
                let k = key(l, used) ?? "x"
                if map[k] == nil { order.append(k) }
                map[k, default: []].append(l)
            }
            let out = order.map { k in
                TBlock(lines: (map[k] ?? []).sorted { $0.by != $1.by ? $0.by > $1.by : $0.r.minX < $1.r.minX })
            }
            return (out, used)
        default:
            var blocks = [TBlock]()
            for ln in lines {
                var best = -1
                var bestGap = CGFloat.greatestFiniteMagnitude
                for (k, b) in blocks.enumerated() {
                    guard let last = b.lines.last else { continue }
                    let gap = last.by - ln.by
                    guard ln.form == last.form, abs(last.size - ln.size) < 0.6,
                          gap > ln.size * 0.6, gap < ln.size * 2.2,
                          ln.r.minX < b.right - 1, ln.r.maxX > b.left + 1,
                          ln.chars.first?.font == last.chars.first?.font,
                          abs(ln.r.minX - b.left) < 1.5 * ln.size || abs(ln.r.minX - last.r.minX) < 1.5 * ln.size
                              || abs(ln.r.midX - last.r.midX) < 2 else { continue }
                    if gap < bestGap { best = k; bestGap = gap }
                }
                if best >= 0 { blocks[best].lines.append(ln) } else { blocks.append(TBlock(lines: [ln])) }
            }
            return (blocks, used)
        }
    }

    static func isBulletGlyph(_ str: String) -> Bool {
        guard str.unicodeScalars.count == 1, let u = str.unicodeScalars.first?.value else { return false }
        if "•◦▪▫■□●○◆◇‣⁃–—-·∙➢➤►▶✓✔★☆*".unicodeScalars.contains(where: { $0.value == u }) { return true }
        return (0xE000...0xF8FF).contains(u) || (0x2190...0x21FF).contains(u)
            || (0x25A0...0x25FF).contains(u) || (0x2700...0x27BF).contains(u)
    }
    /// Detects a leading bullet or list number. Returns marker length (in chars) and x where the text starts.
    static func markerInfo(_ l: TLine) -> (len: Int, textX: CGFloat)? {
        let cs = l.chars
        guard let f = cs.first, cs.count > 2 else { return nil }
        func ws(_ i: Int) -> Bool { i < cs.count && (cs[i].ch == "\t" || cs[i].ch == " ") }
        func sep(_ i: Int) -> Bool { i < cs.count && (ws(i) || cs[i].x - cs[i - 1].x1 > 0.3 * l.size) }
        var n = 0
        if isBulletGlyph(f.ch), sep(1) {
            n = 1
        } else {
            var k = 0
            while k < min(cs.count, 3), let c = cs[k].ch.first, c.isNumber { k += 1 }
            if k > 0, k + 1 < cs.count, cs[k].ch == "." || cs[k].ch == ")", sep(k + 1) {
                n = k + 1
            } else if let c = f.ch.first, f.ch.count == 1, c.isLetter, cs[1].ch == "." || cs[1].ch == ")", sep(2) {
                n = 2
            }
        }
        guard n > 0 else { return nil }
        var j = n
        while ws(j) { j += 1 }
        guard j < cs.count else { return nil }
        return (n, cs[j].x)
    }

    static func story(_ b: TBlock, keepBreaks: Bool, color: (PDFColor?) -> String) -> StoryOut {
        let L = b.lines, left = b.left, right = b.right, width = right - left
        let f = IDMLWriter.f, esc = IDMLWriter.esc
        let size = L.map { $0.size }.max() ?? 12
        var gaps = [CGFloat]()
        for k in 1..<max(L.count, 1) { gaps.append(L[k - 1].by - L[k].by) }
        gaps.sort()
        let leading = gaps.isEmpty ? size * 1.2 : max(gaps[gaps.count / 4], size * 0.9)
        // Leading depends on text size (a 15pt title and 11pt body have different line pitch).
        var bySize = [Int: [CGFloat]]()
        for k in 1..<max(L.count, 1) where abs(L[k].size - L[k - 1].size) < 0.6 {
            bySize[Int((L[k].size * 2).rounded()), default: []].append(L[k - 1].by - L[k].by)
        }
        func leadingFor(_ sz: CGFloat) -> CGFloat {
            guard var g = bySize[Int((sz * 2).rounded())], !g.isEmpty else { return leading }
            g.sort()
            return max(g[g.count / 4], sz * 0.9)
        }
        let realParas = Dictionary(grouping: L.filter { $0.para >= 0 }, by: { $0.para }).values.contains { $0.count > 1 }

        var blockAlign = "LeftAlign"
        if L.count >= 2 {
            func spread(_ a: [CGFloat]) -> CGFloat { (a.max() ?? 0) - (a.min() ?? 0) }
            let ls = L.map { $0.r.minX }
            if spread(L.map { $0.r.midX }) < 2, spread(ls) > 2 { blockAlign = "CenterAlign" }
            else if spread(L.map { $0.r.maxX }) < 2, spread(ls) > 2 { blockAlign = "RightAlign" }
        }
        var paras: [[Int]] = [[0]]
        for k in 1..<max(L.count, 1) {
            if realParas, L[k].para >= 0, L[k - 1].para >= 0 {
                if L[k].para != L[k - 1].para { paras.append([k]) } else { paras[paras.count - 1].append(k) }
                continue
            }
            var split = L[k - 1].by - L[k].by > leadingFor(L[k].size) * 1.3 + 0.5 || abs(L[k].size - L[k - 1].size) > 0.6
            if !split, blockAlign == "LeftAlign", width > 8 * size {
                let ind = L[k].r.minX - left > 0.5 * size, pind = L[k - 1].r.minX - left > 0.5 * size
                if ind, !pind, L[k - 1].r.maxX < right - 1.5 * size { split = true }
                if L[k - 1].r.maxX < right - 0.3 * width { split = true }
            }
            if !split, markerInfo(L[k]) != nil { split = true }
            if !split, blockAlign == "LeftAlign" {
                if let first = paras[paras.count - 1].first, k - 1 != first,
                   L[k].r.minX < L[k - 1].r.minX - 0.5 * size { split = true }
                let pt = L[k - 1].chars.last?.ch ?? ""
                if pt.count == 1, ".!?:;".contains(pt), right - L[k - 1].r.maxX > 0.12 * width,
                   let c = L[k].chars.first?.ch.first, c.isUppercase || c.isNumber { split = true }
            }
            if split { paras.append([k]) } else { paras[paras.count - 1].append(k) }
        }

        // Hanging indents of multi-line list items: single-line items snap to the same indent.
        let hang: [CGFloat] = paras.compactMap { p in
            guard p.count > 1, markerInfo(L[p[0]]) != nil else { return nil }
            let o = p.dropFirst().map { L[$0].r.minX }.sorted()
            return o[o.count / 2]
        }
        var tx = [CGFloat]()
        for p in paras { if let m = markerInfo(L[p[0]]) { tx.append(m.textX) } }
        tx.sort()
        let hs = hang.sorted()
        let listIndent: CGFloat? = hs.isEmpty ? tx.first : hs[hs.count / 2]
        var xml = "", anyJust = false, debug = ""
        for (pi, p) in paras.enumerated() {
            let pl = p.map { L[$0] }
            var inner = [CGFloat]()
            for q in p.dropFirst() { inner.append(L[q - 1].by - L[q].by) }
            inner.sort()
            let pLeading = inner.isEmpty ? leadingFor(pl[0].size) : inner[inner.count / 2]
            var just = blockAlign
            if just == "LeftAlign", pl.count >= 2, pl.dropLast().allSatisfy({ abs($0.r.maxX - right) < 1.5 }) {
                just = "LeftJustified"; anyJust = true
            }
            let others = pl.dropFirst().map { $0.r.minX }.sorted()
            let mk = markerInfo(pl[0])
            var baseLeft = pl[0].r.minX
            if !others.isEmpty { baseLeft = others[others.count / 2] }
            else if let m = mk { baseLeft = listIndent.map { abs($0 - m.textX) < 40 ? $0 : m.textX } ?? m.textX }
            var leftIndent = baseLeft - left, first = pl[0].r.minX - baseLeft
            if blockAlign != "LeftAlign" || abs(leftIndent) < 0.5 { leftIndent = 0 }
            if blockAlign != "LeftAlign" || abs(first) < 0.5 { first = 0 }
            var space: CGFloat = 0
            if pi > 0 { space = max(0, (L[p[0] - 1].by - L[p[0]].by) - pLeading); if space < 0.5 { space = 0 } }

            if let m = mk { debug += "  list item: bullet x=\(f(pl[0].r.minX)) text x=\(f(m.textX)) -> indent \(f(leftIndent))\n" }
            var tabPos = [CGFloat]()
            for t in pl.flatMap({ $0.tabs }).map({ $0 - left }).sorted() where tabPos.last.map({ t - $0 > 1 }) ?? true { tabPos.append(t) }
            if mk != nil, leftIndent > 0, !tabPos.contains(where: { abs($0 - leftIndent) < 1 }) { tabPos.append(leftIndent); tabPos.sort() }
            var attrs = "AppliedParagraphStyle=\"ParagraphStyle/$ID/NormalParagraphStyle\" Justification=\"\(just)\" Hyphenation=\"false\""
            if leftIndent != 0 { attrs += " LeftIndent=\"\(f(leftIndent))\"" }
            if first != 0 { attrs += " FirstLineIndent=\"\(f(first))\"" }
            if space != 0 { attrs += " SpaceBefore=\"\(f(space))\"" }
            var props = ""
            if !tabPos.isEmpty {
                props = "<Properties><TabList type=\"list\">" + tabPos.prefix(10).map {
                    "<ListItem type=\"record\"><Alignment type=\"enumeration\">LeftAlign</Alignment><AlignmentCharacter type=\"string\">.</AlignmentCharacter><Leader type=\"string\"></Leader><Position type=\"unit\">\(f($0))</Position></ListItem>"
                }.joined() + "</TabList></Properties>"
            }

            var chars = [StyledChar]()
            for (j, idx) in p.enumerated() {
                if j > 0, let last = chars.last {
                    if keepBreaks {
                        chars.append(StyledChar(ch: "\u{2028}", font: last.font, size: last.size, color: last.color))
                    } else if last.ch != "-" {
                        chars.append(StyledChar(ch: " ", font: last.font, size: last.size, color: last.color))
                    }
                }
                var prevStop = -1
                var skipMarkerTab = j == 0 && mk != nil
                for c in L[idx].chars {
                    guard c.ch == "\t" else { chars.append(c); continue }
                    if skipMarkerTab, chars.count == (mk?.len ?? -1) {
                        chars.append(c); skipMarkerTab = false
                        prevStop = tabPos.firstIndex(where: { abs($0 - leftIndent) < 1 }) ?? -1
                        continue
                    }
                    let t = tabPos.firstIndex(where: { abs($0 - (c.x - left)) <= 1.5 }) ?? (prevStop + 1)
                    for _ in 0..<max(1, t - prevStop) { chars.append(c) }
                    prevStop = t
                }
            }
            if let m = mk, chars.count > m.len {
                var j = m.len
                while j < chars.count, chars[j].ch == " " || chars[j].ch == "\t" { j += 1 }
                let mc = chars[m.len - 1]
                chars = Array(chars[0..<m.len]) + [StyledChar(ch: "\t", font: mc.font, size: mc.size, color: mc.color)] + Array(chars[j...])
            }
            var groups: [(font: String, size: CGFloat, color: PDFColor?, text: String)] = []
            for c in chars {
                if let g = groups.last, g.font == c.font, abs(g.size - c.size) < 0.05, g.color?.key == c.color?.key {
                    groups[groups.count - 1].text += c.ch
                } else {
                    groups.append((font: c.font, size: c.size, color: c.color, text: c.ch))
                }
            }
            guard !groups.isEmpty else { continue }
            xml += "<ParagraphStyleRange \(attrs)>\(props)"
            for (gi, g) in groups.enumerated() {
                let (fam, sty) = fontNames(g.font)
                xml += "<CharacterStyleRange AppliedCharacterStyle=\"CharacterStyle/$ID/[No character style]\" PointSize=\"\(f(g.size))\" FontStyle=\"\(esc(sty))\" FillColor=\"\(color(g.color))\">"
                    + "<Properties><AppliedFont type=\"string\">\(esc(fam))</AppliedFont><Leading type=\"unit\">\(f(pLeading))</Leading></Properties>"
                    + "<Content>\(esc(g.text).replacingOccurrences(of: "\u{2028}", with: "&#x2028;"))</Content>"
                    + (gi == groups.count - 1 && pi < paras.count - 1 ? "<Br/>" : "")
                    + "</CharacterStyleRange>"
            }
            xml += "</ParagraphStyleRange>"
        }
        // Extra width stops lines wrapping when a substitute font is wider (not for justified text).
        let slack: CGFloat = anyJust ? 0 : max(6, width * 0.35)
        return StoryOut(xml: xml, slack: slack, anchor: blockAlign == "CenterAlign" ? "C" : (blockAlign == "RightAlign" ? "R" : "L"),
                        pad: size * 0.4, debug: debug)
    }
}

// MARK: - IDML generation

enum IDMLWriter {
    static let ns = "xmlns:idPkg=\"http://ns.adobe.com/AdobeInDesign/idml/1.0/packaging\""
    static let hdr = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
    static func f(_ v: CGFloat) -> String { String(format: "%.3f", Double(v)) }

    static func convert(pdf: URL, to out: URL, flatten: Bool = false, mode: GroupMode = .auto, keepBreaks: Bool = true) throws -> (text: Int, images: Int) {
        guard let doc = PDFDocument(url: pdf), doc.pageCount > 0 else {
            throw NSError(domain: "IDML", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not read PDF."])
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for d in ["META-INF", "Resources", "Spreads", "Stories"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        func write(_ path: String, _ s: String) throws {
            try s.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        try write("mimetype", "application/vnd.adobe.indesign-idml-package")
        try write("META-INF/container.xml", hdr + """
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>\
        <rootfile full-path="designmap.xml" media-type="text/xml"/></rootfiles></container>
        """)

        ImageExtractor.failures = []
        var textNotes = [String]()
        var fontsSeen = Set<String>()
        let structMap = doc.documentRef.flatMap { StructMap($0) }
        let structNote = structMap.map { "Tagged PDF structure: \($0.frameCount) elements, \($0.matched) text lines mapped to frames" }
            ?? "Tagged PDF structure: not found, or could not be matched to pages"
        var spreadRefs = "", storyRefs = "", count = 0, imgCount = 0, shapeCount = 0
        var colorXML = "", colorIDs: [String: String] = [:]
        func colorRef(_ c: PDFColor?) -> String {
            guard let c = c else { return "Swatch/None" }
            if let id = colorIDs[c.key] { return id }
            let id = "Color/c\(colorIDs.count + 1)"
            colorIDs[c.key] = id
            colorXML += "<Color Self=\"\(id)\" Model=\"Process\" Space=\"\(c.space)\" ColorValue=\"\(c.value)\" Name=\"c\(colorIDs.count)\"/>"
            return id
        }
        var gradXML = "", gradIDs: [String: String] = [:]
        func gradRef(_ g: GradientFill) -> String {
            let key = g.type + g.stops.map { String(format: "%.3f", Double($0.t)) + $0.c.key }.joined(separator: "|")
            if let id = gradIDs[key] { return id }
            let n = gradIDs.count + 1
            let id = "Gradient/g\(n)"
            gradIDs[key] = id
            var st = g.stops
            if st[0].t > 0 { st.insert((t: 0, c: st[0].c), at: 0) }
            if let l = st.last, l.t < 1 { st.append((t: 1, c: l.c)) }
            var x = "<Gradient Self=\"\(id)\" Type=\"\(g.type)\" Name=\"g\(n)\">"
            for (k, q) in st.enumerated() {
                x += "<GradientStop Self=\"\(id)/s\(k)\" StopColor=\"\(colorRef(q.c))\" Location=\"\(f(max(0, min(1, q.t)) * 100))\"/>"
            }
            gradXML += x + "</Gradient>"
            return id
        }
        func opacityXML(_ a: CGFloat) -> String {
            a < 0.999 ? "<TransparencySetting><BlendingSetting Opacity=\"\(Int((a * 100).rounded()))\"/></TransparencySetting>" : ""
        }
        let imgDir = out.deletingLastPathComponent()
            .appendingPathComponent(out.deletingPathExtension().lastPathComponent + " Links")
        let first = doc.page(at: 0)!.bounds(for: .mediaBox)

        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let box = page.bounds(for: .mediaBox)
            let W = box.width, H = box.height
            var items = ""
            if flatten, let ref = page.pageRef {
                let sc: CGFloat = 2
                if let ctx = CGContext(data: nil, width: Int(W * sc), height: Int(H * sc), bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: W * sc, height: H * sc))
                    ctx.scaleBy(x: sc, y: sc)
                    ctx.drawPDFPage(ref)
                    if let img = ctx.makeImage(), let data = ImageExtractor.png(img) {
                        try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
                        let file = imgDir.appendingPathComponent("page\(i + 1)-flattened.png")
                        try data.write(to: file)
                        items += "<Rectangle Self=\"fl\(i + 1)\" ContentType=\"GraphicType\" ItemTransform=\"1 0 0 1 0 0\">"
                            + pathXML(-W / 2, -H / 2, W / 2, H / 2)
                            + "<Image Self=\"fli\(i + 1)\" ItemTransform=\"\(f(1 / sc)) 0 0 \(f(1 / sc)) \(f(-W / 2)) \(f(-H / 2))\">"
                            + "<Properties><GraphicBounds Left=\"0\" Top=\"0\" Right=\"\(f(W * sc))\" Bottom=\"\(f(H * sc))\"/></Properties>"
                            + "<Link Self=\"flk\(i + 1)\" LinkResourceURI=\"\(esc(file.absoluteString))\"/></Image></Rectangle>\n"
                    }
                }
            }
            func cx(_ x: CGFloat) -> CGFloat { x - W / 2 }
            func cy(_ y: CGFloat) -> CGFloat { H / 2 - y }
            let scanned = ImageExtractor.scan(on: page)
            for r in scanned.runs { fontsSeen.insert(r.font) }
            for item in scanned.items {
                switch item {
                case .image(let im):
                    guard let e = ImageExtractor.export(im, page: page) else { continue }
                    imgCount += 1
                    try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
                    let file = imgDir.appendingPathComponent("image\(imgCount).\(e.ext)")
                    try e.data.write(to: file)
                    let r = im.rect
                    let x0 = cx(r.minX), x1 = cx(r.maxX), y0 = cy(r.maxY), y1 = cy(r.minY)
                    items += "<Rectangle Self=\"rc\(imgCount)\" ContentType=\"GraphicType\" ItemTransform=\"1 0 0 1 0 0\">"
                        + pathXML(x0, y0, x1, y1)
                        + "<Image Self=\"im\(imgCount)\" ItemTransform=\"\(f(r.width / e.pw)) 0 0 \(f(r.height / e.ph)) \(f(x0)) \(f(y0))\">"
                        + "<Properties><GraphicBounds Left=\"0\" Top=\"0\" Right=\"\(f(e.pw))\" Bottom=\"\(f(e.ph))\"/></Properties>"
                        + "<Link Self=\"lk\(imgCount)\" LinkResourceURI=\"\(esc(file.absoluteString))\"/></Image>"
                        + opacityXML(im.alpha) + "</Rectangle>\n"
                case .shape(let sh):
                    shapeCount += 1
                    var geo = "<Properties><PathGeometry>"
                    for sub in sh.subs {
                        geo += "<GeometryPathType PathOpen=\"\(sub.closed ? "false" : "true")\"><PathPointArray>"
                        for q in sub.pts {
                            geo += "<PathPointType Anchor=\"\(f(cx(q.a.x))) \(f(cy(q.a.y)))\" LeftDirection=\"\(f(cx(q.l.x))) \(f(cy(q.l.y)))\" RightDirection=\"\(f(cx(q.r.x))) \(f(cy(q.r.y)))\"/>"
                        }
                        geo += "</PathPointArray></GeometryPathType>"
                    }
                    geo += "</PathGeometry></Properties>"
                    let isLine = sh.subs.count == 1 && !sh.subs[0].closed && sh.subs[0].pts.count == 2
                    let tag = isLine ? "GraphicLine" : "Polygon"
                    var fillAttr = "FillColor=\"\(colorRef(isLine ? nil : sh.fill))\""
                    if let g = sh.grad, !isLine {
                        let gc = g.coords
                        let start = "\(f(cx(gc[0]))) \(f(cy(gc[1])))"
                        if g.type == "Linear" {
                            let ang = atan2(gc[3] - gc[1], gc[2] - gc[0]) * 180 / .pi
                            fillAttr = "FillColor=\"\(gradRef(g))\" GradientFillStart=\"\(start)\" GradientFillLength=\"\(f(hypot(gc[2] - gc[0], gc[3] - gc[1])))\" GradientFillAngle=\"\(f(ang))\""
                        } else {
                            fillAttr = "FillColor=\"\(gradRef(g))\" GradientFillStart=\"\(start)\" GradientFillLength=\"\(f(gc[2]))\" GradientFillAngle=\"0\""
                        }
                    }
                    let strokeAttr = sh.stroke != nil ? " StrokeWeight=\"\(f(sh.weight))\"" : ""
                    items += "<\(tag) Self=\"sh\(shapeCount)\" \(fillAttr) "
                        + "StrokeColor=\"\(colorRef(sh.stroke))\"\(strokeAttr) ItemTransform=\"1 0 0 1 0 0\">"
                        + geo + opacityXML(sh.fill != nil ? sh.fa : sh.sa) + "</\(tag)>\n"
                }
            }
            do {
                var rawLines = TextLayout.linesFromOps(scanned.ops)
                if rawLines.isEmpty, let sel = page.selection(for: box) {
                    // Fallback for pages whose text can't be decoded from the content stream.
                    rawLines = sel.selectionsByLine().compactMap { TextLayout.line($0, page: page, runs: scanned.runs) }
                    rawLines = rawLines.flatMap { TextLayout.splitBT($0) }
                }
                if let sm = structMap {
                    let ids = Set(scanned.runs.map { $0.mcid }.filter { $0 >= 0 })
                    let lk = sm.lookup(page: i, mcids: ids)
                    TextLayout.applyStructure(&rawLines, frames: lk.frames, paras: lk.paras)
                    textNotes.append("Page \(i + 1): tags mapped \(lk.frames.count) of \(ids.count) tagged text objects")
                }
                let usedMode = TextLayout.resolve(rawLines, mode)
                let tlines = TextLayout.split(rawLines, usedMode)
                let grouped = TextLayout.blocks(tlines, used: usedMode)
                textNotes.append(TextLayout.stats(rawLines, page: i + 1, used: usedMode))
                for blk in grouped.blocks {
                    count += 1
                    let sid = "u\(count)"
                    let st = TextLayout.story(blk, keepBreaks: keepBreaks, color: { colorRef($0 ?? PDFColor(space: "CMYK", v: [0, 0, 0, 1])) })
                    guard !st.xml.isEmpty else { continue }
                    let sl = st.anchor == "R" ? st.slack : (st.anchor == "C" ? st.slack / 2 : 0)
                    let sr = st.anchor == "L" ? st.slack : (st.anchor == "C" ? st.slack / 2 : 0)
                    let x0 = cx(max(0, blk.left - sl)), x1 = cx(min(W, blk.right + sr))
                    if !st.debug.isEmpty { textNotes.append(st.debug) }
                    let firstLine = blk.lines.max(by: { $0.by < $1.by })
                    let fbo = (firstLine?.size ?? 12) * 0.85
                    let y0 = cy((firstLine?.by ?? blk.top) + fbo), y1 = cy(blk.bottom - st.pad)
                    items += "<TextFrame Self=\"tf\(sid)\" ParentStory=\"\(sid)\" ContentType=\"TextType\" ItemTransform=\"1 0 0 1 0 0\">"
                        + pathXML(x0, y0, x1, y1)
                        + "<TextFramePreference TextColumnCount=\"1\" AutoSizingType=\"HeightOnly\" AutoSizingReferencePoint=\"TopLeftPoint\" FirstBaselineOffset=\"FixedHeight\" MinimumFirstBaselineOffset=\"\(f(fbo))\"/></TextFrame>\n"
                    try write("Stories/Story_\(sid).xml", hdr + "<idPkg:Story \(ns) DOMVersion=\"8.0\"><Story Self=\"\(sid)\" TrackChanges=\"false\" StoryTitle=\"$ID/\">"
                        + st.xml + "</Story></idPkg:Story>")
                    storyRefs += "<idPkg:Story src=\"Stories/Story_\(sid).xml\"/>\n"
                }
            }
            try write("Spreads/Spread_\(i + 1).xml", hdr + """
            <idPkg:Spread \(ns) DOMVersion="8.0"><Spread Self="sp\(i + 1)" PageCount="1" BindingLocation="0" \
            ItemTransform="1 0 0 1 0 0"><Page Self="pg\(i + 1)" GeometricBounds="0 0 \(f(H)) \(f(W))" \
            ItemTransform="1 0 0 1 \(f(-W / 2)) \(f(-H / 2))" Name="\(i + 1)"/>
            \(items)</Spread></idPkg:Spread>
            """)
            spreadRefs += "<idPkg:Spread src=\"Spreads/Spread_\(i + 1).xml\"/>\n"
        }

        try write("Resources/Graphic.xml", hdr + """
        <idPkg:Graphic \(ns) DOMVersion="8.0">\
        <Color Self="Color/Black" Model="Process" Space="CMYK" ColorValue="0 0 0 100" Name="Black"/>\
        <Swatch Self="Swatch/None" Name="None"/>\(colorXML)\(gradXML)</idPkg:Graphic>
        """)
        try write("Resources/Fonts.xml", hdr + "<idPkg:Fonts \(ns) DOMVersion=\"8.0\"/>")
        try write("Resources/Styles.xml", hdr + """
        <idPkg:Styles \(ns) DOMVersion="8.0">\
        <RootCharacterStyleGroup Self="rcsg"><CharacterStyle Self="CharacterStyle/$ID/[No character style]" Name="$ID/[No character style]"/></RootCharacterStyleGroup>\
        <RootParagraphStyleGroup Self="rpsg"><ParagraphStyle Self="ParagraphStyle/$ID/NormalParagraphStyle" Name="$ID/NormalParagraphStyle"/></RootParagraphStyleGroup>\
        </idPkg:Styles>
        """)
        try write("Resources/Preferences.xml", hdr + """
        <idPkg:Preferences \(ns) DOMVersion="8.0"><DocumentPreference PageHeight="\(f(first.height))" \
        PageWidth="\(f(first.width))" PagesPerDocument="\(doc.pageCount)" FacingPages="false"/></idPkg:Preferences>
        """)
        try write("designmap.xml", hdr + """
        <Document \(ns) DOMVersion="8.0" Self="d" StoryList="">
        <idPkg:Graphic src="Resources/Graphic.xml"/><idPkg:Fonts src="Resources/Fonts.xml"/>\
        <idPkg:Styles src="Resources/Styles.xml"/><idPkg:Preferences src="Resources/Preferences.xml"/>
        \(spreadRefs)\(storyRefs)</Document>
        """)

        // IDML = zip; "mimetype" must be first and stored uncompressed.
        if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
        func zip(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.currentDirectoryURL = root
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            if p.terminationStatus != 0 { throw NSError(domain: "IDML", code: 2, userInfo: [NSLocalizedDescriptionKey: "zip failed"]) }
        }
        try zip(["-X", "-0", out.path, "mimetype"])
        try zip(["-X", "-r", out.path, "META-INF", "Resources", "Spreads", "Stories", "designmap.xml"])
        try? fm.removeItem(at: root)
        var fontLines = [String]()
        for fnt in fontsSeen.sorted() {
            var n = fnt
            if n.count > 7, n[n.index(n.startIndex, offsetBy: 6)] == "+" { n = String(n.dropFirst(7)) }
            fontLines.append("  \(n): " + (NSFont(name: n, size: 12) != nil ? "installed" : "NOT installed (InDesign will substitute)"))
        }
        let fontReport = "Fonts used:\n" + fontLines.joined(separator: "\n")
        let reportURL = out.deletingPathExtension().appendingPathExtension("report.txt")
        let report = structNote + "\n\nText grouping:\n" + textNotes.joined(separator: "\n") + "\n\n" + fontReport + "\n\nText frames: \(count)\nImages: \(imgCount)\nVector shapes: \(shapeCount)\nPages: \(doc.pageCount)\n\n"
            + (ImageExtractor.failures.isEmpty ? "All images decoded directly.\n"
               : "Images that could not be decoded and were rasterised instead:\n" + ImageExtractor.failures.joined(separator: "\n") + "\n")
        try? report.write(to: reportURL, atomically: true, encoding: .utf8)
        return (count, imgCount + shapeCount)
    }
}
