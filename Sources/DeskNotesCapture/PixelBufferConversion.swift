import Accelerate
import CoreGraphics
import CoreImage
import CoreVideo
import DeskNotesCore

/// Conversions between camera pixel buffers, `CGImage`, and Core's `BGRAImage`.
public enum PixelBufferConversion {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static let bitmapInfo =
        CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue

    /// Downscale a BGRA/420 buffer to `width` (keeping aspect) and copy into a BGRAImage.
    public static func bgraImage(from pixelBuffer: CVPixelBuffer, width: Int) -> BGRAImage? {
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0, width > 0 else { return nil }
        if srcW == width, CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA {
            return copyBGRA(pixelBuffer)
        }
        let height = max(1, Int((Double(srcH) * Double(width) / Double(srcW)).rounded()))
        if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
            let scaled = vImageDownscale(pixelBuffer, width: width, height: height)
        {
            return scaled
        }
        let scale = Double(width) / Double(srcW)
        let yScale = Double(height) / Double(srcH)
        let image = CIImage(cvPixelBuffer: pixelBuffer)
            .transformed(by: CGAffineTransform(scaleX: scale, y: yScale))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buf in
            ciContext.render(
                image, toBitmap: buf.baseAddress!, rowBytes: width * 4,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .BGRA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }
        return BGRAImage(width: width, height: height, pixels: pixels)
    }

    /// vImage scale of a 32BGRA buffer straight into the output array (no intermediate copy).
    static func vImageDownscale(_ pixelBuffer: CVPixelBuffer, width: Int, height: Int) -> BGRAImage? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess,
            let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        var src = vImage_Buffer(
            data: base, height: vImagePixelCount(CVPixelBufferGetHeight(pixelBuffer)),
            width: vImagePixelCount(CVPixelBufferGetWidth(pixelBuffer)),
            rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        return scale(&src, width: width, height: height)
    }

    /// The one scaling step shared by the live path (camera buffer) and replay (decoded full-resolution frame).
    private static func scale(_ src: inout vImage_Buffer, width: Int, height: Int) -> BGRAImage? {
        var ok = true
        let pixels = [UInt8](unsafeUninitializedCapacity: width * height * 4) { buf, count in
            var dst = vImage_Buffer(
                data: buf.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width),
                rowBytes: width * 4)
            let err = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            ok = err == kvImageNoError
            count = ok ? width * height * 4 : 0
        }
        return ok ? BGRAImage(width: width, height: height, pixels: pixels) : nil
    }

    /// Scales a BGRA image to `width` (keeping aspect) with the same vImage conversion the live path applies to
    /// camera buffers, so a recorded full-resolution frame reproduces the live analysis image.
    public static func downscale(_ image: BGRAImage, width: Int) -> BGRAImage? {
        guard image.width > 0, image.height > 0, width > 0 else { return nil }
        if image.width == width { return image }
        let height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        return image.pixels.withUnsafeBytes { raw -> BGRAImage? in
            // vImage only reads the source.
            var src = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: raw.baseAddress), height: vImagePixelCount(image.height),
                width: vImagePixelCount(image.width),
                rowBytes: image.width * 4)
            return scale(&src, width: width, height: height)
        }
    }

    /// Row-by-row copy of a 32BGRA buffer (no scaling), honoring the buffer's row stride.
    public static func copyBGRA(_ pixelBuffer: CVPixelBuffer) -> BGRAImage? {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess,
            let base = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let rowBytes = w * 4
        let pixels = [UInt8](unsafeUninitializedCapacity: rowBytes * h) { buf, count in
            let dst = buf.baseAddress!
            if stride == rowBytes {
                memcpy(dst, base, rowBytes * h)
            } else {
                for y in 0..<h { memcpy(dst + y * rowBytes, base + y * stride, rowBytes) }
            }
            count = rowBytes * h
        }
        return BGRAImage(width: w, height: h, pixels: pixels)
    }

    /// Wrap a `BGRAImage` as an opaque `CGImage` (pixels are copied).
    public static func cgImage(from image: BGRAImage) -> CGImage? {
        let data = Data(image.pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Draw a `CGImage` into a `BGRAImage`, optionally resizing to `width` (keeping aspect).
    public static func bgraImage(from cgImage: CGImage, width: Int?) -> BGRAImage? {
        let w = width ?? cgImage.width
        guard w > 0, cgImage.width > 0 else { return nil }
        let h = max(1, Int((Double(cgImage.height) * Double(w) / Double(cgImage.width)).rounded()))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard
                let ctx = CGContext(
                    data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        return BGRAImage(width: w, height: h, pixels: pixels)
    }
}
