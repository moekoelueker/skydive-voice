import Vision
import CoreGraphics
import Foundation

enum BubbleReader {
    // Discover opaque islands in a small alpha map, then OCR each crop at source resolution.
    static func regions(_ image: CGImage) throws -> [CGRect] {
        let cols = (image.width+3)/4, rows = (image.height+3)/4
        guard cols > 0, rows > 0, cols*rows < 3_500_000 else { throw CaptureIssue.busy }
        var map = [UInt8](repeating: 0, count: cols*rows)
        try map.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(data:bytes.baseAddress,width:cols,height:rows,
                                      bitsPerComponent:8,bytesPerRow:cols,
                                      space:CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo:CGImageAlphaInfo.alphaOnly.rawValue) else {throw CaptureIssue.failed}
            ctx.interpolationQuality = .low
            ctx.draw(image,in:CGRect(x:0,y:0,width:cols,height:rows))
        }
        guard map.lazy.filter({ $0 > 32 }).count < map.count / 2 else { throw CaptureIssue.opaque }
        var rects: [CGRect] = [], queue: [Int] = []
        for index in map.indices where map[index] > 160 {
            var left = cols, right = 0, top = rows, bottom = 0
            queue.removeAll(keepingCapacity: true)
            queue.append(index)
            map[index] = 0
            var head = 0
            while head < queue.count {
                let i = queue[head], x = i % cols, y = i / cols
                head += 1
                left = min(x,left); right = max(x,right); top = min(top,y); bottom = max(bottom,y)
                if x > 0 && map[i-1] > 160 { map[i-1] = 0; queue.append(i-1) }
                if x+1 < cols && map[i+1] > 160 { map[i+1] = 0; queue.append(i+1) }
                if y > 0 && map[i-cols] > 160 { map[i-cols] = 0; queue.append(i-cols) }
                if y+1 < rows && map[i+cols] > 160 { map[i+cols] = 0; queue.append(i+cols) }
            }
            let width = right-left+1, height = bottom-top+1
            guard width >= 25, height >= 4, queue.count*2 > width*height else { continue }
            guard rects.count < 8 else { throw CaptureIssue.busy }
            let sx = CGFloat(image.width)/CGFloat(cols), sy = CGFloat(image.height)/CGFloat(rows)
            rects.append(CGRect(x: CGFloat(left)*sx, y: CGFloat(top)*sy, width: CGFloat(width)*sx, height: CGFloat(height)*sy).integral)
        }
        return rects
    }

    static func inspect(_ image: CGImage, into frame: inout Frame) throws {
        for crop in try crops(image,into:&frame) {try inspectCrop(crop,into:&frame)}
    }
    static func crops(_ image:CGImage,into frame:inout Frame) throws -> [CGImage] {
        var result = [CGImage]()
        for rect in try regions(image) {
            if rect.width*rect.height > 1_920_000 {frame.occupied = true;continue}
            frame.regionCount += 1
            guard frame.regionCount <= 10, let crop = image.cropping(to: rect) else { throw CaptureIssue.busy }
            guard let copy = crop.copy() else {throw CaptureIssue.failed}
            result.append(copy)
        }
        return result
    }
    static func inspectCrop(_ crop:CGImage,into frame:inout Frame,owner:UInt32? = nil) throws {
            let text = try recognize(crop)
            if let marked = parseMarked(text) {
                let value = marked.answer
                frame.replies.insert(value)
                if let topic = marked.topic {frame.topics[value] = topic}
                if let owner {frame.origins[value,default:[]].insert(owner)}
                frame.sizes[value,default:[]].insert(crop.width)
            } else {
                frame.unmarkedWidths.insert(crop.width)
                if text.isEmpty || text.lowercased().contains("reply") || text.lowercased().contains("voice note") || text.contains("[[") || text.contains("]]") {frame.occupied = true}
            }
    }

    static func recognize(_ image: CGImage) throws -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: image).perform([req])
        let lines = (req.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        guard (1...8).contains(lines.count) else { return "" }
        var chunks = [String]()
        var previous: CGRect?
        for line in lines {
            guard let candidate = line.topCandidates(1).first, candidate.confidence >= 0.6 else { return "" }
            let b = line.boundingBox
            if let p = previous {
                guard p.midY-b.midY >= min(p.height,b.height)*0.5,
                      p.minY-b.maxY <= max(p.height,b.height)*1.6,
                      p.maxX >= b.minX, b.maxX >= p.minX else { return "" }
            }
            previous = b
            chunks.append(candidate.string)
        }
        // Line breaks are kept so the optional topic line can be anchored.
        return chunks.joined(separator: "\n")
    }

    struct Marked: Equatable {
        var answer: String
        var topic: String?
    }
    static func parse(_ raw: String) -> String? { parseMarked(raw)?.answer }

    // Topic grammar, the one place it is defined:
    //   line 1:  "Topic:" label            (label 1...120 characters, one OCR line)
    //   line 2+: one complete marked reply  ("Voice reply: ... End reply." or "[[...]]"),
    //            and line 2 must start with the marker.
    // Only that exact shape yields a topic. "Topic:" anywhere else (inside the
    // markers, mid-line, or wrapped onto two lines) is ordinary text: inside the
    // markers it stays part of the answer, outside them the note does not parse
    // and stays silent. The topic is never part of the returned answer, so it is
    // never spoken. A label that looks like a secret or link is dropped and the
    // answer is kept. Without a topic line, parsing is exactly the 0.4 behavior.
    static func parseMarked(_ raw: String) -> Marked? {
        let lines = raw.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        if lines.count >= 2,
           let label = lines[0].range(of: #"^t[o0]p[i1l]c\s*[:;]\s*"#, options: [.regularExpression, .caseInsensitive]),
           lines[1].range(of: #"^(?:voice (?:reply|note)\s*:|\[\[)"#, options: [.regularExpression, .caseInsensitive]) != nil,
           let answer = parseReply(lines[1...].joined(separator: " ")) {
            return Marked(answer: answer, topic: cleanTopic(String(lines[0][label.upperBound...])))
        }
        return parseReply(lines.joined(separator: " ")).map { Marked(answer: $0, topic: nil) }
    }
    static func cleanTopic(_ raw: String) -> String? {
        let label = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".:;,-").union(.whitespaces))
        guard (1...120).contains(label.count), label.rangeOfCharacter(from: .alphanumerics) != nil,
              label.range(of: secrets, options: .regularExpression) == nil else {return nil}
        return label
    }
    // Credentials, links and long digit runs. Shared by answers and topics.
    static let secrets = #"(?i)(voice reply|voice note|end reply|end note|https?://|www\.|pass[ _-]?(?:word|code)|verification[ _-]?code|api[ _-]?key|one.time[ _-]?code|(?<![\p{L}\p{N}])(?:otp|pin|bearer|(?:access|auth|refresh)[ _-]?token|login[ _-]?code|private[ _-]?key|client[ _-]?secret)(?![\p{L}\p{N}])|\bsk-[a-z0-9_-]{6,}|\b(?:[0-9][ -]?){5,}[0-9]\b|\[\[|\]\])"#

    static func parseReply(_ text: String) -> String? {
        guard text.count <= 225 else {return nil}
        let s:String
        if text.hasPrefix("[["),text.hasSuffix("]]"),text.count > 4 {
            s = String(text.dropFirst(2).dropLast(2)).trimmingCharacters(in:.whitespaces)
            guard !s.contains("["),!s.contains("]") else {return nil}
        } else {
            guard let start = text.range(of: #"^voice (?:reply|note)\s*:\s*"#, options: [.regularExpression,.caseInsensitive]),
                  let end = text.range(of: #"\s+end (?:reply|note)[.!]?$"#, options: [.regularExpression,.caseInsensitive]),
                  start.upperBound < end.lowerBound else {return nil}
            guard text[start].lowercased().contains("note") == text[end].lowercased().contains("note") else {return nil}
            s = String(text[start.upperBound..<end.lowerBound])
        }
        guard !s.contains("[["), !s.contains("]]"), (1...180).contains(s.count), s.rangeOfCharacter(from: .alphanumerics) != nil,
              s.range(of: #"(?i)(voice reply|voice note|end reply|end note|https?://|www\.|pass[ _-]?(?:word|code)|verification[ _-]?code|api[ _-]?key|one.time[ _-]?code|(?<![\p{L}\p{N}])(?:otp|pin|bearer|(?:access|auth|refresh)[ _-]?token|login[ _-]?code|private[ _-]?key|client[ _-]?secret)(?![\p{L}\p{N}])|\bsk-[a-z0-9_-]{6,}|\b(?:[0-9][ -]?){5,}[0-9]\b|^(done|all done|completed|working on it|opening|clicking|typing|one moment)\b)"#, options: .regularExpression) == nil else { return nil }
        return s
    }
}

// This cache keeps only a process-randomized hash of the last set of crops.
// Two real Vision reads are required before any scan may skip recognition.
struct CropCache {
    private var fingerprint: Int?
    private var repeats = 0
    private var refreshed = -Double.infinity
    mutating func maySkip(_ crops:[CGImage],ids:[UInt32],at t:Double) -> Bool {
        guard !crops.isEmpty else { self = CropCache();return false }
        var hash = Hasher()
        hash.combine(ids)
        for image in crops {
            let w = image.width, h = image.height
            guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                      space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
                  let pixels = ctx.data else {self = CropCache();return false}
            ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            hash.combine(w);hash.combine(h)
            hash.combine(bytes:UnsafeRawBufferPointer(start:pixels,count:w*h*4))
        }
        let value = hash.finalize()
        if fingerprint != value {
            fingerprint = value
            repeats = 0
        }
        repeats += 1
        if repeats > 2 && t-refreshed < 2 {return true}
        refreshed = t
        return false
    }
}
