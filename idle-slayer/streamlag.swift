// Measures how old the MJPEG stream's frames are: every 2 s, take a fresh WDA /screenshot,
// find the stream frame that looks most like it, and print (arrival of that frame - screenshot request).
// Usage: swift streamlag.swift [seconds]
import Foundation
import ImageIO
import CoreGraphics

let W = 64, H = 44
func small(_ data: Data) -> [Float]? {
    let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                 kCGImageSourceCreateThumbnailWithTransform: true,
                                 kCGImageSourceThumbnailMaxPixelSize: 400]
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    var px = [UInt8](repeating: 0, count: W * H)
    guard let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
    if cg.width < cg.height {   // portrait: rotate to landscape
        ctx.translateBy(x: CGFloat(W), y: 0); ctx.rotate(by: .pi / 2)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: H, height: W))
    } else { ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H)) }
    return px.map { Float($0) }
}

final class Stream: NSObject, URLSessionDataDelegate {
    let lock = NSLock()
    var buf = Data()
    var frames: [(t: Date, jpg: Data)] = []
    lazy var s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    func start() { s.dataTask(with: URL(string: "http://127.0.0.1:9100/")!).resume() }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        buf.append(data)
        while let a = buf.range(of: Data([0xFF, 0xD8])), let b = buf.range(of: Data([0xFF, 0xD9]), in: a.upperBound..<buf.endIndex) {
            frames.append((now, buf.subdata(in: a.lowerBound..<b.upperBound)))
            buf.removeSubrange(buf.startIndex..<b.upperBound)
        }
        frames.removeAll { now.timeIntervalSince($0.t) > 4 }
    }
}

let secs = Double(CommandLine.arguments.dropFirst().first ?? "") ?? 300
let st = Stream(); st.start()
Thread.sleep(forTimeInterval: 2)
let fmt = DateFormatter(); fmt.dateFormat = "HH:mm:ss.SSS"
let t0 = Date()
var fpsLast = 0
while Date().timeIntervalSince(t0) < secs {
    let tSend = Date()
    guard let d = try? Data(contentsOf: URL(string: "http://127.0.0.1:8100/screenshot")!),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let b64 = j["value"] as? String, let png = Data(base64Encoded: b64), let shot = small(png) else {
        print("screenshot failed"); Thread.sleep(forTimeInterval: 2); continue
    }
    let tRecv = Date()
    Thread.sleep(forTimeInterval: 0.8)   // let later stream frames arrive
    st.lock.lock(); let fr = st.frames; st.lock.unlock()
    let n1 = fr.filter { tSend.timeIntervalSince($0.t) < 1 }.count   // frames in the last ~1.8 s
    var best = (Float.infinity, 0.0), second = Float.infinity
    for f in fr where f.t.timeIntervalSince(tSend) > -0.6 {
        guard let s = small(f.jpg) else { continue }
        var e: Float = 0; for i in 0..<s.count { e += abs(s[i] - shot[i]) }
        e /= Float(s.count)
        if e < best.0 { second = best.0; best = (e, f.t.timeIntervalSince(tSend)) } else if e < second { second = e }
    }
    print(String(format: "%@  lag %+4.0f ms  (screenshot rtt %3.0f ms, match err %.1f vs %.1f, %d fr/1.8s)",
                 fmt.string(from: tSend), best.1 * 1000, tRecv.timeIntervalSince(tSend) * 1000, best.0, second, n1))
    fflush(stdout)
    _ = fpsLast
    Thread.sleep(forTimeInterval: 1.2)
}
