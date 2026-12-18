import AppKit
import CoreGraphics
import Foundation
import ImageIO

// MARK: - Models & Helpers

enum FileStatus {
    case compressed(dest: URL, inSize: Int64, outSize: Int64, engine: String, elapsed: Double)
    case optimal(inSize: Int64, engine: String, elapsed: Double)
    case failed(error: String, elapsed: Double)
    case cancelled
}

struct TaskOutcome {
    let src: URL
    let status: FileStatus
}

final class CancelToken {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }
}

struct ToolPaths {
    let resDir: URL
    let binDir: URL
    let pngquant: URL
    let oxipng: URL
    let cjpeg: URL
    let jpegtran: URL
    let cwebp: URL
    let gifsicle: URL
    let appIcon: URL

    init() {
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        self.resDir = exeURL.deletingLastPathComponent()
        self.binDir = resDir.appendingPathComponent("bin", isDirectory: true)
        self.pngquant = binDir.appendingPathComponent("pngquant")
        self.oxipng = binDir.appendingPathComponent("oxipng")
        self.cjpeg = binDir.appendingPathComponent("cjpeg")
        self.jpegtran = binDir.appendingPathComponent("jpegtran")
        self.cwebp = binDir.appendingPathComponent("cwebp")
        self.gifsicle = binDir.appendingPathComponent("gifsicle")
        self.appIcon = resDir.appendingPathComponent("AppIcon.png")
    }

    func missingTools() -> [String] {
        let checks: [(String, URL)] = [
            ("pngquant", pngquant),
            ("oxipng", oxipng),
            ("cjpeg", cjpeg),
            ("jpegtran", jpegtran),
            ("cwebp", cwebp),
            ("gifsicle", gifsicle),
        ]
        var missing: [String] = []
        let fm = FileManager.default
        for (name, url) in checks {
            if !fm.isExecutableFile(atPath: url.path) {
                missing.append(name)
            }
        }
        return missing
    }
}

func formatSize(_ bytes: Int64) -> String {
    if bytes < 1024 {
        return "\(bytes) B"
    }
    let kb = Double(bytes) / 1024.0
    if kb < 1024 {
        return kb < 100 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
    }
    let mb = kb / 1024.0
    return mb < 10 ? String(format: "%.2f MB", mb) : String(format: "%.1f MB", mb)
}

func fileSizeBytes(_ url: URL) -> Int64 {
    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
}

// MARK: - Logging

final class Logger {
    private static let lock = NSLock()
    private static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/picpress.log")
    private static let maxBytes = 200 * 1024
    private static let keepBytes = 100 * 1024

    static func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let sz = attrs[.size] as? Int,
           sz > maxBytes,
           let raw = try? Data(contentsOf: logURL) {
            var tail = raw.suffix(keepBytes)
            if let nl = tail.firstIndex(of: 0x0A) {
                let next = tail.index(after: nl)
                if next < tail.endIndex {
                    tail = tail[next...]
                }
            }
            try? Data(tail).write(to: logURL)
        }

        let payload = (lines.joined(separator: "\n") + "\n").data(using: .utf8) ?? Data()
        if fm.fileExists(atPath: logURL.path), let fh = try? FileHandle(forWritingTo: logURL) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: payload)
            try? fh.close()
        } else {
            try? payload.write(to: logURL)
        }
    }
}

// MARK: - Subprocess Runner

struct ProcessResult {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

func runProcess(
    executable: URL,
    arguments: [String],
    stdinData: Data? = nil,
    timeout: TimeInterval = 120.0
) -> ProcessResult {
    let proc = Process()
    proc.executableURL = executable
    proc.arguments = arguments

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    var inPipe: Pipe?
    if stdinData != nil {
        let p = Pipe()
        proc.standardInput = p
        inPipe = p
    } else {
        proc.standardInput = FileHandle.nullDevice
    }

    let sema = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in sema.signal() }

    do {
        try proc.run()
    } catch {
        return ProcessResult(exitCode: -1, stdout: Data(), stderr: Data(error.localizedDescription.utf8))
    }

    if let data = stdinData, let p = inPipe {
        DispatchQueue.global(qos: .userInitiated).async {
            try? p.fileHandleForWriting.write(contentsOf: data)
            try? p.fileHandleForWriting.close()
        }
    }

    var outData = Data()
    var errData = Data()
    let readGroup = DispatchGroup()

    readGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }
    readGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        readGroup.leave()
    }

    if sema.wait(timeout: .now() + timeout) == .timedOut {
        proc.terminate()
        _ = sema.wait(timeout: .now() + 2.0)
        return ProcessResult(exitCode: -2, stdout: outData, stderr: Data("压缩超时".utf8))
    }
    _ = readGroup.wait(timeout: .now() + 5.0)
    return ProcessResult(exitCode: proc.terminationStatus, stdout: outData, stderr: errData)
}

// MARK: - Compression Engine

final class CompressorEngine {
    static let supportedExts: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "heif", "gif"]
    private static let outputLock = NSLock()

    static func pickUniqueOutputURL(for srcURL: URL, outputExt: String? = nil) -> URL {
        let dir = srcURL.deletingLastPathComponent()
        let ext = outputExt ?? srcURL.pathExtension
        let stem = srcURL.deletingPathExtension().lastPathComponent
        let fm = FileManager.default

        let first = dir.appendingPathComponent("\(stem)_tiny.\(ext)")
        if !fm.fileExists(atPath: first.path) {
            return first
        }
        var idx = 2
        while true {
            let cand = dir.appendingPathComponent("\(stem)_tiny_\(idx).\(ext)")
            if !fm.fileExists(atPath: cand.path) {
                return cand
            }
            idx += 1
        }
    }

    static func compressOne(
        index: Int,
        srcURL: URL,
        tools: ToolPaths,
        cancel: CancelToken,
        onStage: ((String) -> Void)? = nil
    ) -> TaskOutcome {
        let start = CFAbsoluteTimeGetCurrent()
        let dir = srcURL.deletingLastPathComponent()
        let pid = ProcessInfo.processInfo.processIdentifier
        let tmpPrefix = ".localcomp_tmp_\(pid)_\(index)_"
        let fm = FileManager.default

        defer {
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items where item.lastPathComponent.hasPrefix(tmpPrefix) {
                    try? fm.removeItem(at: item)
                }
            }
        }

        if cancel.isCancelled {
            return TaskOutcome(src: srcURL, status: .cancelled)
        }

        onStage?(srcURL.lastPathComponent)

        let origSize = fileSizeBytes(srcURL)
        guard origSize > 0 else {
            return TaskOutcome(src: srcURL, status: .failed(error: "文件为空或不可读", elapsed: CFAbsoluteTimeGetCurrent() - start))
        }

        let ext = srcURL.pathExtension.lowercased()
        let bestCandidate: (url: URL?, size: Int64, engine: String, optimal: Bool, error: String?, outExt: String?)

        switch ext {
        case "png":
            let r = compressPNG(srcURL: srcURL, origSize: origSize, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel)
            bestCandidate = (r.0, r.1, r.2, r.3, r.4, nil)
        case "jpg", "jpeg":
            let r = compressJPEG(srcURL: srcURL, origSize: origSize, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel)
            bestCandidate = (r.0, r.1, r.2, r.3, r.4, nil)
        case "webp":
            bestCandidate = convertAndCompressWebP(srcURL: srcURL, origSize: origSize, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel)
        case "heic", "heif":
            bestCandidate = convertAndCompressHEIC(srcURL: srcURL, origSize: origSize, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel)
        case "gif":
            let r = compressGIF(srcURL: srcURL, origSize: origSize, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel)
            bestCandidate = (r.0, r.1, r.2, r.3, r.4, nil)
        default:
            bestCandidate = (nil, 0, "local", false, "不支持的格式", nil)
        }

        if cancel.isCancelled {
            return TaskOutcome(src: srcURL, status: .cancelled)
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - start
        if let err = bestCandidate.error {
            return TaskOutcome(src: srcURL, status: .failed(error: err, elapsed: elapsed))
        }
        if bestCandidate.optimal || bestCandidate.url == nil {
            return TaskOutcome(src: srcURL, status: .optimal(inSize: origSize, engine: bestCandidate.engine, elapsed: elapsed))
        }

        let tmpBest = bestCandidate.url!
        var finalURL: URL!
        outputLock.lock()
        if cancel.isCancelled {
            outputLock.unlock()
            return TaskOutcome(src: srcURL, status: .cancelled)
        }
        finalURL = pickUniqueOutputURL(for: srcURL, outputExt: bestCandidate.outExt)
        let rc = rename(tmpBest.path, finalURL.path)
        outputLock.unlock()

        if rc != 0 {
            return TaskOutcome(src: srcURL, status: .failed(error: "保存文件失败", elapsed: elapsed))
        }

        return TaskOutcome(
            src: srcURL,
            status: .compressed(dest: finalURL, inSize: origSize, outSize: bestCandidate.size, engine: bestCandidate.engine, elapsed: elapsed)
        )
    }

    private static func compressPNG(
        srcURL: URL,
        origSize: Int64,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken
    ) -> (URL?, Int64, String, Bool, String?) {
        let tmpQ = dir.appendingPathComponent("\(tmpPrefix)q.png")
        let tmpOxi = dir.appendingPathComponent("\(tmpPrefix)oxi.png")
        var candidates: [(URL, Int64, String)] = []

        var stageIn = srcURL
        var engineName = "oxipng"

        // 1. pngquant 智能量化（不剥离 ICC，交由 oxipng --strip safe 安全处理）
        let resQ = runProcess(
            executable: tools.pngquant,
            arguments: ["--quality=65-85", "--speed", "1", "--force", "--output", tmpQ.path, "--", srcURL.path]
        )
        if cancel.isCancelled { return (nil, 0, "pngquant", false, "已取消") }

        let qSize = fileSizeBytes(tmpQ)
        if resQ.exitCode == 0 && qSize > 0 && qSize < origSize {
            candidates.append((tmpQ, qSize, "pngquant"))
            stageIn = tmpQ
            engineName = "pngquant+oxipng"
        }

        // 2. oxipng 无损压榨
        let resO = runProcess(
            executable: tools.oxipng,
            arguments: ["-o", "4", "--strip", "safe", "--alpha", "-t", "2", "--quiet", "--out", tmpOxi.path, "--", stageIn.path]
        )
        if cancel.isCancelled { return (nil, 0, engineName, false, "已取消") }

        let oSize = fileSizeBytes(tmpOxi)
        if resO.exitCode == 0 && oSize > 0 {
            candidates.append((tmpOxi, oSize, engineName))
        }

        guard let best = candidates.min(by: { $0.1 < $1.1 }) else {
            let errText = String(data: resO.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (nil, 0, engineName, false, errText.isEmpty ? "PNG 压缩失败" : errText)
        }

        if best.1 >= origSize {
            return (nil, origSize, best.2, true, nil)
        }
        return (best.0, best.1, best.2, false, nil)
    }

    private static func readJPEGOrientation(_ srcURL: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let val = props[kCGImagePropertyOrientation] as? Int else {
            return 1
        }
        return val
    }

    private static func renderAutoOrientedPPM(_ srcURL: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let pw = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let ph = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxDim = max(1, max(pw, ph))

        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDim,
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            return nil
        }

        let w = cgImg.width
        let h = cgImg.height
        guard w > 0, h > 0 else { return nil }

        let rgbSpace: CGColorSpace = {
            if let cs = cgImg.colorSpace, cs.model == .rgb {
                return cs
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        let bytesPerRow = w * 4
        var rgba = Data(count: bytesPerRow * h)
        let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: rgbSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        let header = "P6\n\(w) \(h)\n255\n".data(using: .ascii)!
        var ppm = Data(capacity: header.count + w * h * 3)
        ppm.append(header)
        rgba.withUnsafeBytes { srcPtr in
            let buf = srcPtr.bindMemory(to: UInt8.self)
            var rgb = [UInt8](repeating: 0, count: w * h * 3)
            var j = 0
            for i in stride(from: 0, to: w * h * 4, by: 4) {
                rgb[j] = buf[i]
                rgb[j + 1] = buf[i + 1]
                rgb[j + 2] = buf[i + 2]
                j += 3
            }
            ppm.append(contentsOf: rgb)
        }
        return ppm
    }

    private static func compressJPEG(
        srcURL: URL,
        origSize: Int64,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken
    ) -> (URL?, Int64, String, Bool, String?) {
        let tmpOriented = dir.appendingPathComponent("\(tmpPrefix)oriented.jpg")
        let tmpLossy = dir.appendingPathComponent("\(tmpPrefix)lossy.jpg")
        let tmpLossless = dir.appendingPathComponent("\(tmpPrefix)lossless.jpg")

        let orientOps: [Int: [String]] = [
            2: ["-flip", "horizontal"],
            3: ["-rotate", "180"],
            4: ["-flip", "vertical"],
            5: ["-transpose"],
            6: ["-rotate", "90"],
            7: ["-transverse"],
            8: ["-rotate", "270"],
        ]

        let orient = readJPEGOrientation(srcURL)
        var effectiveSrc = srcURL
        var needPPMFallback = false

        if let ops = orientOps[orient] {
            var args = ops
            args.append(contentsOf: ["-copy", "icc", "-outfile", tmpOriented.path, srcURL.path])
            let resTr = runProcess(executable: tools.jpegtran, arguments: args, timeout: 60)
            if cancel.isCancelled { return (nil, 0, "mozjpeg", false, "已取消") }
            if resTr.exitCode == 0 && fileSizeBytes(tmpOriented) > 0 {
                effectiveSrc = tmpOriented
            } else {
                needPPMFallback = true
            }
        }

        var candidates: [(URL, Int64, String)] = []
        var lossySucceeded = false
        var cjpegErr = ""

        if !needPPMFallback {
            let resL = runProcess(
                executable: tools.cjpeg,
                arguments: ["-quality", "80", "-optimize", "-progressive", "-outfile", tmpLossy.path, effectiveSrc.path]
            )
            if cancel.isCancelled { return (nil, 0, "mozjpeg", false, "已取消") }
            if resL.exitCode == 0 && fileSizeBytes(tmpLossy) > 0 {
                lossySucceeded = true
            } else {
                cjpegErr = String(data: resL.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
        }

        if !lossySucceeded, let ppmData = renderAutoOrientedPPM(srcURL) {
            let resL2 = runProcess(
                executable: tools.cjpeg,
                arguments: ["-quality", "80", "-optimize", "-progressive", "-outfile", tmpLossy.path],
                stdinData: ppmData
            )
            if cancel.isCancelled { return (nil, 0, "mozjpeg", false, "已取消") }
            if resL2.exitCode == 0 && fileSizeBytes(tmpLossy) > 0 {
                lossySucceeded = true
            }
        }

        if lossySucceeded {
            let lSize = fileSizeBytes(tmpLossy)
            if lSize > 0 && lSize < origSize {
                candidates.append((tmpLossy, lSize, "mozjpeg"))
            }
        }

        if candidates.isEmpty {
            let resLL = runProcess(
                executable: tools.jpegtran,
                arguments: ["-copy", "icc", "-optimize", "-progressive", "-outfile", tmpLossless.path, effectiveSrc.path]
            )
            if cancel.isCancelled { return (nil, 0, "mozjpeg-lossless", false, "已取消") }
            let llSize = fileSizeBytes(tmpLossless)
            if resLL.exitCode == 0 && llSize > 0 {
                candidates.append((tmpLossless, llSize, "mozjpeg-lossless"))
            }
        }

        guard let best = candidates.min(by: { $0.1 < $1.1 }) else {
            if lossySucceeded {
                return (nil, origSize, "mozjpeg", true, nil)
            }
            return (nil, 0, "mozjpeg", false, cjpegErr.isEmpty ? "JPEG 压缩失败" : cjpegErr)
        }

        if best.1 >= origSize {
            return (nil, origSize, best.2, true, nil)
        }
        return (best.0, best.1, best.2, false, nil)
    }

    private static func isAnimatedWebP(_ srcURL: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: srcURL) else { return false }
        defer { try? fh.close() }
        let head = fh.readData(ofLength: 128)
        guard head.count >= 16,
              head.starts(with: Data("RIFF".utf8)),
              head[8..<12] == Data("WEBP".utf8) else {
            return false
        }
        return head.range(of: Data("ANIM".utf8)) != nil
    }

    /// 判断图像是否真正包含半透明/全透明像素（区分带冗余不透明 Alpha 通道的图）
    private static func imageHasActualTransparency(_ image: CGImage) -> Bool {
        let alpha = image.alphaInfo
        switch alpha {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return false }
        // 缩小到最多 512px 宽检查 Alpha 通道，既快又准
        let scale = min(1.0, 512.0 / Double(max(w, h)))
        let sw = max(1, Int(Double(w) * scale))
        let sh = max(1, Int(Double(h) * scale))
        var pixels = [UInt8](repeating: 0, count: sw * sh * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sw,
            height: sh,
            bitsPerComponent: 8,
            bytesPerRow: sw * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return true
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        for i in stride(from: 3, to: pixels.count, by: 4) {
            if pixels[i] < 250 {
                return true
            }
        }
        return false
    }

    /// 按 EXIF 方向将 CGImage 矫正为正向，避免 HEIC/WebP 转 JPG 后横竖翻转
    private static func createOrientedImage(from source: CGImageSource) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
            return oriented
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 将 CGImage 转为通用 JPG 并用 mozjpeg 压榨体积
    private static func encodeImageToCompressedJPG(
        image: CGImage,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken,
        engineTag: String
    ) -> (URL?, Int64, String, Bool, String?, String?) {
        let tmpRawJpg = dir.appendingPathComponent("\(tmpPrefix)raw.jpg")
        let tmpMozJpg = dir.appendingPathComponent("\(tmpPrefix)moz.jpg")

        guard let dest = CGImageDestinationCreateWithURL(tmpRawJpg as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return (nil, 0, engineTag, false, "系统不支持 JPG 编码", nil)
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest), fileSizeBytes(tmpRawJpg) > 0 else {
            return (nil, 0, engineTag, false, "JPG 转换失败", nil)
        }
        if cancel.isCancelled { return (nil, 0, engineTag, false, "已取消", nil) }

        // 用 mozjpeg 再压缩一次，体积更小且画质更稳
        let res = runProcess(
            executable: tools.cjpeg,
            arguments: ["-quality", "82", "-progressive", "-optimize", "-outfile", tmpMozJpg.path, tmpRawJpg.path],
            timeout: 90
        )
        if cancel.isCancelled { return (nil, 0, engineTag, false, "已取消", nil) }

        let mozSize = fileSizeBytes(tmpMozJpg)
        if res.exitCode == 0 && mozSize > 0 {
            return (tmpMozJpg, mozSize, "\(engineTag)→jpg", false, nil, "jpg")
        }
        // 兜底直接用 ImageIO 生成的 0.82 质量 JPG
        let tmpFallback = dir.appendingPathComponent("\(tmpPrefix)fb.jpg")
        if let fbDest = CGImageDestinationCreateWithURL(tmpFallback as CFURL, "public.jpeg" as CFString, 1, nil) {
            CGImageDestinationAddImage(fbDest, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            if CGImageDestinationFinalize(fbDest), fileSizeBytes(tmpFallback) > 0 {
                return (tmpFallback, fileSizeBytes(tmpFallback), "\(engineTag)→jpg", false, nil, "jpg")
            }
        }
        return (tmpRawJpg, fileSizeBytes(tmpRawJpg), "\(engineTag)→jpg", false, nil, "jpg")
    }

    /// 将带透明通道的 CGImage 转为通用 PNG 并用 pngquant+oxipng 压榨体积
    private static func encodeImageToCompressedPNG(
        image: CGImage,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken,
        engineTag: String
    ) -> (URL?, Int64, String, Bool, String?, String?) {
        let tmpRawPng = dir.appendingPathComponent("\(tmpPrefix)raw.png")
        guard let dest = CGImageDestinationCreateWithURL(tmpRawPng as CFURL, "public.png" as CFString, 1, nil) else {
            return (nil, 0, engineTag, false, "系统不支持 PNG 编码", nil)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest), fileSizeBytes(tmpRawPng) > 0 else {
            return (nil, 0, engineTag, false, "PNG 转换失败", nil)
        }
        if cancel.isCancelled { return (nil, 0, engineTag, false, "已取消", nil) }

        let rawSize = fileSizeBytes(tmpRawPng)
        let r = compressPNG(srcURL: tmpRawPng, origSize: rawSize, dir: dir, tmpPrefix: "\(tmpPrefix)sub_", tools: tools, cancel: cancel)
        if cancel.isCancelled { return (nil, 0, engineTag, false, "已取消", nil) }
        if let outURL = r.0, r.1 > 0 {
            return (outURL, r.1, "\(engineTag)→png", false, nil, "png")
        }
        return (tmpRawPng, rawSize, "\(engineTag)→png", false, nil, "png")
    }

    private static func convertAndCompressWebP(
        srcURL: URL,
        origSize: Int64,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken
    ) -> (URL?, Int64, String, Bool, String?, String?) {
        if isAnimatedWebP(srcURL) {
            return (nil, 0, "webp", false, "暂不支持动态 WebP", nil)
        }
        guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let cgImage = createOrientedImage(from: source) else {
            return (nil, 0, "webp", false, "WebP 解码失败", nil)
        }
        if cancel.isCancelled { return (nil, 0, "webp", false, "已取消", nil) }

        if imageHasActualTransparency(cgImage) {
            return encodeImageToCompressedPNG(image: cgImage, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel, engineTag: "webp")
        } else {
            return encodeImageToCompressedJPG(image: cgImage, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel, engineTag: "webp")
        }
    }

    private static func convertAndCompressHEIC(
        srcURL: URL,
        origSize: Int64,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken
    ) -> (URL?, Int64, String, Bool, String?, String?) {
        if cancel.isCancelled { return (nil, 0, "heic", false, "已取消", nil) }

        guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil) else {
            return (nil, 0, "heic", false, "无法读取 HEIC 图片", nil)
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount >= 1 else {
            return (nil, 0, "heic", false, "HEIC 文件无有效图像帧", nil)
        }
        if frameCount > 1 {
            return (nil, 0, "heic", false, "暂不支持多帧/动态 HEIC", nil)
        }
        guard let cgImage = createOrientedImage(from: source) else {
            return (nil, 0, "heic", false, "HEIC 解码失败", nil)
        }
        if cancel.isCancelled { return (nil, 0, "heic", false, "已取消", nil) }

        return encodeImageToCompressedJPG(image: cgImage, dir: dir, tmpPrefix: tmpPrefix, tools: tools, cancel: cancel, engineTag: "heic")
    }

    private static func compressGIF(
        srcURL: URL,
        origSize: Int64,
        dir: URL,
        tmpPrefix: String,
        tools: ToolPaths,
        cancel: CancelToken
    ) -> (URL?, Int64, String, Bool, String?) {
        let tmpLossy = dir.appendingPathComponent("\(tmpPrefix)lossy.gif")
        let tmpLossless = dir.appendingPathComponent("\(tmpPrefix)lossless.gif")

        var candidates: [(URL, Int64, String)] = []
        var errMsg = ""

        // 1. 优先尝试有损 + O3 优化（动图体积通常可减 30%–65%，肉眼几乎无损）
        let resLossy = runProcess(
            executable: tools.gifsicle,
            arguments: ["-O3", "--lossy=60", "--no-warnings", "-o", tmpLossy.path, srcURL.path],
            timeout: 90
        )
        if cancel.isCancelled { return (nil, 0, "gifsicle", false, "已取消") }
        let lossySize = fileSizeBytes(tmpLossy)
        if resLossy.exitCode == 0 && lossySize > 0 {
            candidates.append((tmpLossy, lossySize, "gifsicle"))
        } else {
            errMsg = String(data: resLossy.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        // 2. 若有损失败或未明显缩小，再尝试纯无损 O3 兜底
        if candidates.isEmpty || (lossySize >= origSize) {
            let resLL = runProcess(
                executable: tools.gifsicle,
                arguments: ["-O3", "--no-warnings", "-o", tmpLossless.path, srcURL.path],
                timeout: 90
            )
            if cancel.isCancelled { return (nil, 0, "gifsicle", false, "已取消") }
            let llSize = fileSizeBytes(tmpLossless)
            if resLL.exitCode == 0 && llSize > 0 {
                candidates.append((tmpLossless, llSize, "gifsicle-lossless"))
            } else if errMsg.isEmpty {
                errMsg = String(data: resLL.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
        }

        guard let best = candidates.min(by: { $0.1 < $1.1 }) else {
            return (nil, 0, "gifsicle", false, errMsg.isEmpty ? "GIF 压缩失败" : errMsg)
        }
        if best.1 >= origSize {
            return (nil, origSize, best.2, true, nil)
        }
        return (best.0, best.1, best.2, false, nil)
    }
}

// MARK: - Summary & Logging

struct BatchSummary {
    let status: String // "ok" | "warn" | "error"
    let title: String
    let detail: String
    let footnote: String
    let revealPaths: [URL]
    let autoClose: Double
}

func finalizeOutcomes(
    outcomes: [TaskOutcome],
    skipped: [URL],
    totalElapsed: Double
) -> BatchSummary {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let nowStr = df.string(from: Date())

    var logLines: [String] = []
    var compressed: [(src: URL, dest: URL, inSize: Int64, outSize: Int64, engine: String, elapsed: Double)] = []
    var optimal: [(src: URL, inSize: Int64, engine: String, elapsed: Double)] = []
    var failures: [(src: URL, error: String, elapsed: Double)] = []

    for item in outcomes {
        switch item.status {
        case .cancelled:
            logLines.append("[\(nowStr)] CANCEL \(item.src.lastPathComponent)")
        case let .optimal(inSize, engine, elapsed):
            optimal.append((item.src, inSize, engine, elapsed))
            logLines.append(String(format: "[%@] OPTIMAL %@ [%@] (%lld, %.2fs)", nowStr, item.src.lastPathComponent, engine, inSize, elapsed))
        case let .compressed(dest, inSize, outSize, engine, elapsed):
            compressed.append((item.src, dest, inSize, outSize, engine, elapsed))
            let pct = inSize > 0 ? Double(inSize - outSize) / Double(inSize) * 100.0 : 0.0
            logLines.append(String(format: "[%@] OK %@ -> %@ [%@] (%lld -> %lld, -%.1f%%, %.2fs)", nowStr, item.src.lastPathComponent, dest.lastPathComponent, engine, inSize, outSize, pct, elapsed))
        case let .failed(error, elapsed):
            failures.append((item.src, error, elapsed))
            logLines.append(String(format: "[%@] ERR %@: %@ (%.2fs)", nowStr, item.src.lastPathComponent, error, elapsed))
        }
    }

    for sp in skipped {
        logLines.append("[\(nowStr)] SKIP \(sp.lastPathComponent)")
    }
    Logger.append(logLines)

    let reveal = compressed.map { $0.dest }

    if compressed.count == 1 && optimal.isEmpty && failures.isEmpty && skipped.isEmpty {
        let r = compressed[0]
        let pct = r.inSize > 0 ? Double(r.inSize - r.outSize) / Double(r.inSize) * 100.0 : 0.0
        return BatchSummary(
            status: "ok",
            title: "本地压缩完成",
            detail: "\(r.dest.lastPathComponent) · \(formatSize(r.inSize)) → \(formatSize(r.outSize))（省 \(Int(pct.rounded()))%）",
            footnote: String(format: "纯本地离线（%@）· 耗时 %.2fs", r.engine, r.elapsed),
            revealPaths: reveal,
            autoClose: 4.0
        )
    }

    if !compressed.isEmpty && optimal.isEmpty && failures.isEmpty && skipped.isEmpty {
        let totIn = compressed.reduce(Int64(0)) { $0 + $1.inSize }
        let totOut = compressed.reduce(Int64(0)) { $0 + $1.outSize }
        let pct = totIn > 0 ? Double(totIn - totOut) / Double(totIn) * 100.0 : 0.0
        return BatchSummary(
            status: "ok",
            title: "本地批量压缩完成",
            detail: "成功 \(compressed.count) 张 · \(formatSize(totIn)) → \(formatSize(totOut))（省 \(Int(pct.rounded()))%）",
            footnote: String(format: "纯本地离线 · 耗时 %.2fs", totalElapsed),
            revealPaths: reveal,
            autoClose: 4.0
        )
    }

    if !optimal.isEmpty && compressed.isEmpty && failures.isEmpty && skipped.isEmpty {
        let detail: String
        if optimal.count == 1 {
            let r = optimal[0]
            detail = "\(r.src.lastPathComponent)（\(formatSize(r.inSize))）已非常精简，未生成更大文件"
        } else {
            detail = "\(optimal.count) 张原图均已非常精简，未生成更大文件"
        }
        return BatchSummary(
            status: "ok",
            title: "原图已达最优",
            detail: detail,
            footnote: String(format: "纯本地离线 · 耗时 %.2fs", totalElapsed),
            revealPaths: [],
            autoClose: 4.0
        )
    }

    if !compressed.isEmpty || !optimal.isEmpty {
        var parts: [String] = []
        if !compressed.isEmpty { parts.append("压缩 \(compressed.count) 张") }
        if !optimal.isEmpty { parts.append("已最优 \(optimal.count) 张") }
        if !skipped.isEmpty { parts.append("跳过 \(skipped.count) 个") }
        if !failures.isEmpty { parts.append("失败 \(failures.count) 张（\(failures[0].error)）") }
        return BatchSummary(
            status: failures.isEmpty ? "ok" : "warn",
            title: failures.isEmpty ? "本地压缩完成" : "本地压缩完成（有失败）",
            detail: parts.joined(separator: "、"),
            footnote: String(format: "纯本地离线 · 耗时 %.2fs", totalElapsed),
            revealPaths: reveal,
            autoClose: failures.isEmpty ? 4.0 : 8.0
        )
    }

    let firstErr = failures.first?.error ?? "未知错误"
    return BatchSummary(
        status: "error",
        title: "本地压缩失败",
        detail: "失败 \(failures.count) 张：\(firstErr)",
        footnote: String(format: "纯本地离线 · 耗时 %.2fs", totalElapsed),
        revealPaths: [],
        autoClose: 8.0
    )
}

// MARK: - Native Glass HUD UI

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class HUDVisualEffectView: NSVisualEffectView {
    var onMouseHoverChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseHoverChanged?(false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }
}

final class CapsuleProgressTrack: NSView {
    private let fillView = NSView()
    private var progressValue: Double = 0.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 3.0
        layer?.masksToBounds = true

        fillView.wantsLayer = true
        fillView.layer?.cornerRadius = 3.0
        addSubview(fillView)
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setProgress(_ value: Double) {
        progressValue = max(0.0, min(1.0, value))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width * CGFloat(progressValue)
        fillView.frame = NSRect(x: 0, y: 0, width: max(progressValue > 0 ? 6 : 0, w), height: bounds.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            self.fillView.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }
}

final class CompressorHUDDelegate: NSObject, NSApplicationDelegate {
    private let validFiles: [URL]
    private let skippedFiles: [URL]
    private let tools: ToolPaths
    private let cancelToken = CancelToken()

    private var panel: HUDPanel!
    private var effectView: HUDVisualEffectView!
    private let iconView = NSImageView()
    private let badgeContainer = NSView()
    private let badgeImageView = NSImageView()

    private let titleLabel = NSTextField(labelWithString: "本地极速压缩…")
    private let detailLabel = NSTextField(labelWithString: "准备处理…")
    private let closeButton = NSButton()

    private let progressTrack = CapsuleProgressTrack()
    private let percentLabel = NSTextField(labelWithString: "0%")

    private let footnoteLabel = NSTextField(labelWithString: "")
    private let revealButton = NSButton(title: "在访达中显示", target: nil, action: nil)

    private var easeTimer: Timer?
    private var closeTimer: Timer?
    private var currentFraction: Double = 0.06
    private var targetFraction: Double = 0.85

    private var isDone = false
    private var isHovering = false
    private var isClosing = false
    private var revealURLs: [URL] = []

    init(validFiles: [URL], skippedFiles: [URL], tools: ToolPaths) {
        self.validFiles = validFiles
        self.skippedFiles = skippedFiles
        self.tools = tools
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupPanel()

        let missing = tools.missingTools()
        if !missing.isEmpty {
            showDone(BatchSummary(
                status: "error",
                title: "压缩引擎不完整",
                detail: "缺少内置组件：" + missing.joined(separator: "、"),
                footnote: "请重新解压完整安装包",
                revealPaths: [],
                autoClose: 8.0
            ))
            return
        }

        if validFiles.isEmpty {
            showDone(BatchSummary(
                status: "warn",
                title: "已跳过",
                detail: "未检测到支持的图片（支持 PNG / JPG / WebP / HEIC / GIF）",
                footnote: "已跳过 \(skippedFiles.count) 个文件",
                revealPaths: [],
                autoClose: 6.0
            ))
            return
        }

        startEasingTimer()
        startCompression()
    }

    private func resolveIconImage() -> NSImage? {
        if FileManager.default.fileExists(atPath: tools.appIcon.path),
           let img = NSImage(contentsOfFile: tools.appIcon.path) {
            return img
        }
        return NSImage(systemSymbolName: "photo.stack", accessibilityDescription: "本地压缩图片")
    }

    private func setupPanel() {
        let width: CGFloat = 360
        let height: CGFloat = 94
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let vf = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = NSRect(x: vf.maxX - width - 18, y: vf.maxY - height - 18, width: width, height: height)

        panel = HUDPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.alphaValue = 0.0

        effectView = HUDVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.effectiveAppearance.performAsCurrentDrawingAppearance {
            self.effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
        effectView.onMouseHoverChanged = { [weak self] hovering in
            self?.handleHoverChanged(hovering)
        }
        panel.contentView = effectView

        iconView.frame = NSRect(x: 16, y: (height - 44) / 2, width: 44, height: 44)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = resolveIconImage()
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 10
        iconView.layer?.masksToBounds = true
        effectView.addSubview(iconView)

        badgeContainer.frame = NSRect(x: 45, y: 21, width: 18, height: 18)
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 9
        badgeContainer.layer?.backgroundColor = NSColor.white.cgColor
        badgeContainer.isHidden = true
        badgeImageView.frame = NSRect(x: 1, y: 1, width: 16, height: 16)
        badgeImageView.imageScaling = .scaleProportionallyUpOrDown
        badgeContainer.addSubview(badgeImageView)
        effectView.addSubview(badgeContainer)

        let rightX: CGFloat = 72
        let rightWidth: CGFloat = width - rightX - 14

        closeButton.frame = NSRect(x: width - 30, y: height - 30, width: 20, height: 20)
        closeButton.isBordered = false
        closeButton.title = ""
        closeButton.bezelStyle = .regularSquare
        if let xImg = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            closeButton.image = xImg.withSymbolConfiguration(cfg)
        }
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        effectView.addSubview(closeButton)

        titleLabel.frame = NSRect(x: rightX, y: height - 32, width: rightWidth - 26, height: 20)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.usesSingleLineMode = true
        effectView.addSubview(titleLabel)

        detailLabel.frame = NSRect(x: rightX, y: height - 54, width: rightWidth, height: 17)
        detailLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.usesSingleLineMode = true
        effectView.addSubview(detailLabel)

        progressTrack.frame = NSRect(x: rightX, y: 20, width: rightWidth - 40, height: 6)
        progressTrack.setProgress(currentFraction)
        effectView.addSubview(progressTrack)

        percentLabel.frame = NSRect(x: width - 50, y: 15, width: 36, height: 16)
        percentLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        percentLabel.textColor = .secondaryLabelColor
        percentLabel.alignment = .right
        effectView.addSubview(percentLabel)

        footnoteLabel.frame = NSRect(x: rightX, y: 15, width: rightWidth - 102, height: 16)
        footnoteLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        footnoteLabel.textColor = .tertiaryLabelColor
        footnoteLabel.lineBreakMode = .byTruncatingTail
        footnoteLabel.usesSingleLineMode = true
        footnoteLabel.isHidden = true
        effectView.addSubview(footnoteLabel)

        revealButton.frame = NSRect(x: width - 110, y: 12, width: 96, height: 22)
        revealButton.bezelStyle = .rounded
        revealButton.controlSize = .small
        revealButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        revealButton.isHidden = true
        effectView.addSubview(revealButton)

        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }
    }

    private func startEasingTimer() {
        easeTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            guard let self = self, !self.isDone else { return }
            if self.currentFraction < self.targetFraction {
                let remaining = self.targetFraction - self.currentFraction
                let step = max(0.006, remaining * 0.1)
                self.currentFraction = min(self.targetFraction, self.currentFraction + step)
                self.progressTrack.setProgress(self.currentFraction)
                self.percentLabel.stringValue = "\(Int((self.currentFraction * 100.0).rounded()))%"
            }
        }
    }

    private func startCompression() {
        let total = validFiles.count
        let totalBytes = validFiles.reduce(Int64(0)) { $0 + fileSizeBytes($1) }
        if total == 1 {
            titleLabel.stringValue = "本地极速压缩中…"
            detailLabel.stringValue = "\(validFiles[0].lastPathComponent)（\(formatSize(totalBytes))）· 正在压缩…"
            currentFraction = 0.15
            targetFraction = 0.88
        } else {
            titleLabel.stringValue = "本地极速压缩（0/\(total)）"
            detailLabel.stringValue = "共 \(total) 张图片（\(formatSize(totalBytes))）· 准备处理…"
            currentFraction = 0.08
            targetFraction = min(0.88, (1.0 / Double(total)) * 0.8)
        }
        progressTrack.setProgress(currentFraction)
        percentLabel.stringValue = "\(Int((currentFraction * 100.0).rounded()))%"

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let batchStart = CFAbsoluteTimeGetCurrent()
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 4

            let stateLock = NSLock()
            var completed = 0
            var outcomes: [TaskOutcome] = []

            for (idx, url) in validFiles.enumerated() {
                queue.addOperation {
                    if self.cancelToken.isCancelled { return }
                    let outcome = CompressorEngine.compressOne(
                        index: idx,
                        srcURL: url,
                        tools: self.tools,
                        cancel: self.cancelToken,
                        onStage: { name in
                            guard total > 1, !self.cancelToken.isCancelled else { return }
                            stateLock.lock()
                            let doneN = completed
                            stateLock.unlock()
                            let tgt = min(0.96, (Double(doneN) + 0.75) / Double(total))
                            DispatchQueue.main.async {
                                guard !self.isDone else { return }
                                self.targetFraction = max(self.targetFraction, tgt)
                                self.detailLabel.stringValue = "已完成 \(doneN)/\(total) · 正在处理 \(name)"
                            }
                        }
                    )

                    stateLock.lock()
                    outcomes.append(outcome)
                    completed += 1
                    let doneN = completed
                    stateLock.unlock()

                    if total > 1 && !self.cancelToken.isCancelled {
                        let frac = max(0.12, min(0.97, Double(doneN) / Double(total)))
                        let tgt = min(0.98, (Double(doneN) + 0.8) / Double(total))
                        DispatchQueue.main.async {
                            guard !self.isDone else { return }
                            self.currentFraction = max(self.currentFraction, frac)
                            self.targetFraction = max(self.targetFraction, tgt)
                            self.progressTrack.setProgress(self.currentFraction)
                            self.percentLabel.stringValue = "\(Int((self.currentFraction * 100.0).rounded()))%"
                            self.titleLabel.stringValue = "本地极速压缩（\(doneN)/\(total)）"
                            if doneN >= total {
                                self.detailLabel.stringValue = "正在整理结果…"
                            }
                        }
                    }
                }
            }

            queue.waitUntilAllOperationsAreFinished()
            let totalElapsed = CFAbsoluteTimeGetCurrent() - batchStart
            if self.cancelToken.isCancelled {
                _ = finalizeOutcomes(outcomes: outcomes, skipped: self.skippedFiles, totalElapsed: totalElapsed)
                return
            }

            let summary = finalizeOutcomes(outcomes: outcomes, skipped: self.skippedFiles, totalElapsed: totalElapsed)
            DispatchQueue.main.async {
                self.showDone(summary)
            }
        }
    }

    private func showDone(_ summary: BatchSummary) {
        isDone = true
        easeTimer?.invalidate()
        easeTimer = nil
        currentFraction = 1.0
        targetFraction = 1.0

        titleLabel.stringValue = summary.title
        detailLabel.stringValue = summary.detail

        progressTrack.isHidden = true
        percentLabel.isHidden = true

        footnoteLabel.stringValue = summary.footnote
        footnoteLabel.isHidden = false

        revealURLs = summary.revealPaths.filter { FileManager.default.fileExists(atPath: $0.path) }
        if revealURLs.isEmpty {
            revealButton.isHidden = true
            footnoteLabel.frame.size.width = 360 - 72 - 14
        } else {
            revealButton.isHidden = false
            footnoteLabel.frame.size.width = 360 - 72 - 14 - 102
        }

        applyStatusBadge(summary.status)

        if !isHovering {
            scheduleCloseTimer(after: max(0.5, summary.autoClose))
        }
    }

    private func applyStatusBadge(_ status: String) {
        let symbolName: String
        let color: NSColor
        switch status {
        case "warn":
            symbolName = "exclamationmark.circle.fill"
            color = .systemOrange
        case "error":
            symbolName = "xmark.circle.fill"
            color = .systemRed
        default:
            symbolName = "checkmark.circle.fill"
            color = .systemGreen
        }
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: status) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            badgeImageView.image = sym.withSymbolConfiguration(cfg)
            badgeImageView.contentTintColor = color
            badgeContainer.isHidden = false
        }
    }

    private func scheduleCloseTimer(after interval: TimeInterval) {
        closeTimer?.invalidate()
        closeTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.fadeOutAndExit(code: 0)
        }
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovering = hovering
        guard isDone, !isClosing else { return }
        if hovering {
            closeTimer?.invalidate()
            closeTimer = nil
        } else {
            scheduleCloseTimer(after: 1.5)
        }
    }

    @objc private func closeClicked() {
        if !isDone {
            cancelToken.cancel()
            fadeOutAndExit(code: 2)
        } else {
            fadeOutAndExit(code: 0)
        }
    }

    @objc private func revealClicked() {
        if !revealURLs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(revealURLs)
        }
        fadeOutAndExit(code: 0)
    }

    private func fadeOutAndExit(code: Int32) {
        guard !isClosing else { return }
        isClosing = true
        closeTimer?.invalidate()
        easeTimer?.invalidate()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0.0
        }, completionHandler: {
            exit(code)
        })
    }
}

// MARK: - CLI Headless Runner & Entry Point

@main
enum LocalImageCompressorMain {
    static func main() {
        var useHUD = true
        var rawPaths: [String] = []
        for arg in CommandLine.arguments.dropFirst() {
            if arg == "--no-hud" {
                useHUD = false
            } else {
                rawPaths.append(arg)
            }
        }
        if rawPaths.isEmpty {
            exit(0)
        }

        let fm = FileManager.default
        var seen = Set<String>()
        var validFiles: [URL] = []
        var skippedFiles: [URL] = []

        for raw in rawPaths {
            let url = URL(fileURLWithPath: raw).standardizedFileURL
            if seen.contains(url.path) { continue }
            seen.insert(url.path)

            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir),
               !isDir.boolValue,
               CompressorEngine.supportedExts.contains(url.pathExtension.lowercased()) {
                validFiles.append(url)
            } else {
                skippedFiles.append(url)
            }
        }

        let tools = ToolPaths()

        if !useHUD {
            let missing = tools.missingTools()
            if !missing.isEmpty {
                fputs("缺少内置组件：" + missing.joined(separator: ", ") + "\n", stderr)
                exit(1)
            }
            if validFiles.isEmpty {
                print("已跳过：未检测到支持的图片（PNG / JPG / WebP / HEIC / GIF）")
                exit(0)
            }
            let start = CFAbsoluteTimeGetCurrent()
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 4
            let lock = NSLock()
            let cancel = CancelToken()
            var outcomes: [TaskOutcome] = []

            for (idx, url) in validFiles.enumerated() {
                queue.addOperation {
                    let res = CompressorEngine.compressOne(index: idx, srcURL: url, tools: tools, cancel: cancel)
                    lock.lock()
                    outcomes.append(res)
                    lock.unlock()
                }
            }
            queue.waitUntilAllOperationsAreFinished()
            let summary = finalizeOutcomes(outcomes: outcomes, skipped: skippedFiles, totalElapsed: CFAbsoluteTimeGetCurrent() - start)
            print("\(summary.title): \(summary.detail) (\(summary.footnote))")
            exit(summary.status == "error" ? 1 : 0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = CompressorHUDDelegate(validFiles: validFiles, skippedFiles: skippedFiles, tools: tools)
        app.delegate = delegate
        app.run()
    }
}
