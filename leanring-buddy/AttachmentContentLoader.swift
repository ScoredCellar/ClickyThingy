//
//  AttachmentContentLoader.swift
//  leanring-buddy
//
//  Turns files the user drops on Clicky (or that an agent opens) into
//  something a model can read: text for documents, resized JPEGs for images.
//  Handles PDFs, Word/RTF/HTML documents, images and plain text/code.
//

import AppKit
import PDFKit
import UniformTypeIdentifiers

enum LoadedAttachment {
    case text(fileName: String, content: String)
    case image(fileName: String, attachment: AIImageAttachment)
    case unsupported(fileName: String, reason: String)
}

enum AttachmentContentLoader {
    private static let imageFileExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"]
    private static let richDocumentFileExtensions: Set<String> = ["docx", "doc", "rtf", "rtfd", "odt", "html", "htm", "webarchive"]

    static func loadAttachment(from fileURL: URL, maximumTextCharacters: Int = 60_000) -> LoadedAttachment {
        let fileName = fileURL.lastPathComponent
        let fileExtension = fileURL.pathExtension.lowercased()

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) else {
            return .unsupported(fileName: fileName, reason: "file not found")
        }
        if isDirectory.boolValue {
            let folderEntries = (try? FileManager.default.contentsOfDirectory(atPath: fileURL.path)) ?? []
            let folderListing = folderEntries.sorted().prefix(200).joined(separator: "\n")
            return .text(fileName: fileName, content: "Folder \(fileURL.path) contains:\n\(folderListing)")
        }

        if imageFileExtensions.contains(fileExtension) {
            guard let jpegImageData = loadImageAsResizedJPEG(from: fileURL, maximumPixelDimension: 1600) else {
                return .unsupported(fileName: fileName, reason: "couldn't decode the image")
            }
            return .image(fileName: fileName, attachment: AIImageAttachment(imageData: jpegImageData, mediaType: "image/jpeg", label: "attached image: \(fileName)"))
        }

        if fileExtension == "pdf" {
            guard let pdfDocument = PDFDocument(url: fileURL) else {
                return .unsupported(fileName: fileName, reason: "couldn't open the PDF")
            }
            let pdfText = pdfDocument.string ?? ""
            guard !pdfText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .unsupported(fileName: fileName, reason: "the PDF has no selectable text (it may be a scan)")
            }
            return .text(fileName: fileName, content: truncate("PDF with \(pdfDocument.pageCount) pages:\n\(pdfText)", maximumTextCharacters))
        }

        if richDocumentFileExtensions.contains(fileExtension) {
            if let attributedDocument = try? NSAttributedString(url: fileURL, options: [:], documentAttributes: nil) {
                return .text(fileName: fileName, content: truncate(attributedDocument.string, maximumTextCharacters))
            }
        }

        if let utf8Text = try? String(contentsOf: fileURL, encoding: .utf8) {
            return .text(fileName: fileName, content: truncate(utf8Text, maximumTextCharacters))
        }
        if let latinText = try? String(contentsOf: fileURL, encoding: .isoLatin1),
           !latinText.contains("\u{0}") {
            return .text(fileName: fileName, content: truncate(latinText, maximumTextCharacters))
        }

        return .unsupported(fileName: fileName, reason: "it's a binary file Clicky can't read")
    }

    static func loadImageAsResizedJPEG(from fileURL: URL, maximumPixelDimension: CGFloat) -> Data? {
        guard let sourceImage = NSImage(contentsOf: fileURL),
              let sourceCGImage = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return makeResizedJPEG(from: sourceCGImage, maximumPixelDimension: maximumPixelDimension)
    }

    static func makeResizedJPEG(from sourceCGImage: CGImage, maximumPixelDimension: CGFloat) -> Data? {
        let sourceWidth = CGFloat(sourceCGImage.width)
        let sourceHeight = CGFloat(sourceCGImage.height)
        let scaleFactor = min(1, maximumPixelDimension / max(sourceWidth, sourceHeight))
        let targetWidth = Int(sourceWidth * scaleFactor)
        let targetHeight = Int(sourceHeight * scaleFactor)

        guard let resizingContext = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        resizingContext.interpolationQuality = .high
        resizingContext.draw(sourceCGImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let resizedCGImage = resizingContext.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: resizedCGImage).representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }

    private static func truncate(_ text: String, _ maximumCharacterCount: Int) -> String {
        guard text.count > maximumCharacterCount else { return text }
        return String(text.prefix(maximumCharacterCount)) + "\n\n[…truncated, \(text.count - maximumCharacterCount) more characters]"
    }

    /// Converts a set of dropped files into content parts for a chat message.
    static func makeContentParts(for fileURLs: [URL]) -> [AIContentPart] {
        var contentParts: [AIContentPart] = []
        for fileURL in fileURLs {
            switch loadAttachment(from: fileURL) {
            case .text(let fileName, let content):
                contentParts.append(.text("Attached file \"\(fileName)\" (\(fileURL.path)):\n\"\"\"\n\(content)\n\"\"\""))
            case .image(_, let imageAttachment):
                contentParts.append(.image(imageAttachment))
            case .unsupported(let fileName, let reason):
                contentParts.append(.text("The user attached \"\(fileName)\" but Clicky couldn't read it: \(reason)."))
            }
        }
        return contentParts
    }
}
