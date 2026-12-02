// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Image pixel inspection, on-device PNG/JPEG conversion for convertible formats,
/// and deterministic screenshot proof checks for folder images.
nonisolated enum FoldersImageSupport {
    /// Read image dimensions without decoding full pixel buffers.
    static func pixelCount(in data: Data) -> UInt64? {
        guard let (width, height) = ScreenshotsWire.pixels(in: data),
              width > 0, height > 0
        else { return nil }
        return UInt64(width) * UInt64(height)
    }

    /// Read image dimensions directly from a file URL without loading pixel data.
    static func pixelCount(at url: URL) -> UInt64? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { return nil }
        return UInt64(width) * UInt64(height)
    }

    /// Convert a convertible screenshot image (`heic`, `heif`, `tif`, `tiff`, `gif`, `bmp`) to PNG,
    /// preserving metadata and enforcing `maxPixels` and `maxBytes`.
    static func convertToPNG(
        _ data: Data,
        maxPixels: UInt64 = FolderConstants.maxImagePixels,
        maxBytes: UInt64 = FolderConstants.maxContentBytes
    ) -> Data? {
        guard let px = Self.pixelCount(in: data), px <= maxPixels else {
            return nil
        }
        guard let png = ScreenshotsWire.pngKeepingMetadata(data),
              UInt64(png.count) <= maxBytes
        else {
            return nil
        }
        return png
    }

    /// Convert a convertible photo image (`heic`, `heif`, `tif`, `tiff`, `gif`, `bmp`) to JPEG,
    /// preserving EXIF capture date, orientation, XMP and color profile while enforcing `maxPixels`
    /// and `maxBytes` before decoding.
    static func convertToJPEG(
        _ data: Data,
        maxPixels: UInt64 = FolderConstants.maxImagePixels,
        maxBytes: UInt64 = FolderConstants.maxContentBytes,
        quality: CGFloat = 0.90
    ) -> Data? {
        // Reject PDFs masquerading under a photo extension before ImageIO rasterizes them.
        if data.count >= 5,
           data[data.startIndex] == 0x25,
           data[data.index(after: data.startIndex)] == 0x50,
           data[data.index(data.startIndex, offsetBy: 2)] == 0x44,
           data[data.index(data.startIndex, offsetBy: 3)] == 0x46,
           data[data.index(data.startIndex, offsetBy: 4)] == 0x2D
        {
            return nil
        }
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        switch CGImageSourceGetStatus(source) {
        case .statusInvalidData, .statusUnknownType, .statusUnexpectedEOF:
            return nil
        case .statusComplete, .statusIncomplete, .statusReadingHeader:
            break
        @unknown default:
            break
        }
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, primary, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
              width > 0, height > 0
        else {
            return nil
        }
        let (pixels, overflow) = UInt64(width).multipliedReportingOverflow(by: UInt64(height))
        if overflow || pixels > maxPixels { return nil }

        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            out,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImageFromSource(destination, source, primary, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let jpeg = out as Data
        guard jpeg.count >= 3,
              jpeg[jpeg.startIndex] == 0xFF,
              jpeg[jpeg.index(after: jpeg.startIndex)] == 0xD8,
              jpeg[jpeg.index(jpeg.startIndex, offsetBy: 2)] == 0xFF,
              UInt64(jpeg.count) <= maxBytes
        else {
            return nil
        }
        if let outPixels = Self.pixelCount(in: jpeg), outPixels > maxPixels {
            return nil
        }
        return jpeg
    }

    /// Deterministic screenshot proof for an image file stored inside a folder.
    /// Matches Apple/PNG screenshot metadata markers without guessing from generic filenames.
    static func isScreenshotImage(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            return false
        }
        return Self.hasScreenshotMetadata(props)
    }

    static func isScreenshotImage(data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            return false
        }
        return Self.hasScreenshotMetadata(props)
    }

    static func hasScreenshotMetadata(_ props: [CFString: Any]) -> Bool {
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            if let comment = exif[kCGImagePropertyExifUserComment] as? String,
               comment.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("screenshot") == .orderedSame
            {
                return true
            }
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let software = tiff[kCGImagePropertyTIFFSoftware] as? String
        {
            let lower = software.lowercased()
            if lower.contains("screenshot") || lower.contains("screencapture") {
                return true
            }
        }
        if let png = props[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
            if let software = png[kCGImagePropertyPNGSoftware] as? String {
                let lower = software.lowercased()
                if lower.contains("screenshot") || lower.contains("screencapture") {
                    return true
                }
            }
            if let desc = png[kCGImagePropertyPNGDescription] as? String,
               desc.lowercased().contains("screenshot")
            {
                return true
            }
        }
        return false
    }
}
