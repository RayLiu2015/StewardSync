import Foundation
import UIKit
import Vision
import CoreML
import PDFKit
import ImageIO

struct PreparedDocument: Sendable {
    var text: String
    var images: [Data]
    var labels: [String]
    var redactedLines: Int
}

enum DocumentProcessor {
    static func mimeType(data: Data) throws -> String {
        if data.starts(with: Data("%PDF-".utf8)) { return "application/pdf" }
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 {
            return "image/*"
        }
        if String(data: data, encoding: .utf8) != nil { return "text/plain" }
        throw ArchiveError.unsupportedFile
    }

    static func prepare(data: Data, mime: String) async throws -> PreparedDocument {
        try await Task.detached(priority: .userInitiated) {
            if mime == "text/plain" {
                return PreparedDocument(text: String(decoding: data, as: UTF8.self), images: [], labels: [], redactedLines: 0)
            }
            var pages: [UIImage] = []
            if mime == "application/pdf" {
                guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount <= 30 else { throw ArchiveError.unsupportedFile }
                for index in 0..<pdf.pageCount {
                    guard let page = pdf.page(at: index) else { throw ArchiveError.unsupportedFile }
                    let bounds = page.bounds(for: .mediaBox)
                    guard bounds.width > 0, bounds.height > 0 else { throw ArchiveError.unsupportedFile }
                    let scale = min(3, 3000 / max(bounds.width, bounds.height))
                    let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
                    let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
                    pages.append(UIGraphicsImageRenderer(size: size, format: format).image { context in
                        UIColor.white.setFill(); context.fill(CGRect(origin: .zero, size: size))
                        context.cgContext.translateBy(x: 0, y: bounds.height * scale)
                        context.cgContext.scaleBy(x: scale, y: -scale)
                        context.cgContext.translateBy(x: -bounds.minX, y: -bounds.minY)
                        page.draw(with: .mediaBox, to: context.cgContext)
                    })
                }
            } else {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 6000
                      ] as CFDictionary) else { throw ArchiveError.unsupportedFile }
                pages = [UIImage(cgImage: cg)]
            }
            var output = PreparedDocument(text: "", images: [], labels: [], redactedLines: 0)
            for (pageIndex, page) in pages.enumerated() {
                guard let cg = page.cgImage else { throw ArchiveError.unsupportedFile }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                request.usesLanguageCorrection = false // Do not linguistically 'correct' lab values or names.
                let barcodes = VNDetectBarcodesRequest()
#if targetEnvironment(simulator)
                for operation: VNRequest in [request, barcodes] {
                    let devices = (try? operation.supportedComputeStageDevices[.main]) ?? []
                    for case .cpu(let device) in devices {
                        operation.setComputeDevice(.cpu(device), for: .main)
                        break
                    }
                }
#endif
                try VNImageRequestHandler(cgImage: cg).perform([request, barcodes])
                var lines: [String] = []
                var masks: [CGRect] = (barcodes.results ?? []).map(\.boundingBox)
                let observations = (request.results ?? []).compactMap { observation -> OCRLine? in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    return OCRLine(text: candidate.string, box: observation.boundingBox)
                }
                let privateLines = identityLineIndices(observations)
                for (index, observation) in observations.enumerated() {
                    if privateLines.contains(index) {
                        masks.append(observation.box)
                        output.redactedLines += 1
                    } else { lines.append(observation.text) }
                }
                output.text += "\n[第 \(pageIndex + 1) 页]\n" + lines.joined(separator: "\n")
                let image = drawRedacted(page, masks: masks)
                output.images.append(try jpeg(image, maxSide: 1600))
                output.labels.append("第 \(pageIndex + 1) 页全图")
                // Dense documents also include overlapping tiles; keep food photos as a whole.
                if lines.count > 12 && max(page.size.width, page.size.height) > 1200, let cg = image.cgImage {
                    var tile = 0
                    for y in stride(from: 0, to: cg.height, by: 900) {
                        for x in stride(from: 0, to: cg.width, by: 900) {
                            let rect = CGRect(x: x, y: y, width: min(1000, cg.width - x), height: min(1000, cg.height - y))
                            guard let crop = cg.cropping(to: rect) else { continue }
                            tile += 1
                            output.images.append(try jpeg(UIImage(cgImage: crop), maxSide: 1000))
                            output.labels.append("第 \(pageIndex + 1) 页分块 \(tile)，位置 x=\(x) y=\(y)，相邻块有重叠，不重复提取")
                        }
                    }
                }
                guard output.images.count <= 180 else { throw ArchiveError.oversizedFile }
            }
            return output
        }.value
    }

    static func containsIdentity(_ text: String) -> Bool {
        let patterns = [#"姓\s*名"#, #"(身份证|联系电话|手机号码|家庭住址|登记号|病人\s*ID|门诊/住院号)"#,
                        #"尊敬的.+(先生|女士)"#,
                        #"^\s*\d{8,16}\s*$"#,
                        #"\b1[3-9]\d{9}\b"#, #"\b\d{17}[\dXx]\b"#, #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#]
        return patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    struct OCRLine {
        let text: String
        let box: CGRect
    }

    /// Form labels and their values may be separate Vision observations.
    static func identityLineIndices(_ lines: [OCRLine]) -> Set<Int> {
        var hidden = Set(lines.indices.filter { containsIdentity(lines[$0].text) })
        var names: Set<String> = []
        // Cover pages may lose the word '姓名' in OCR while retaining the patient value.
        // This narrowly targets short metadata-only health-report covers, not clinical pages.
        let text = lines.map(\.text).joined(separator: "\n")
        if text.count < 240, text.contains("健康管理报告"), text.contains("体检编号") {
            let metadataLabels = Set(["姓名", "年龄", "性别", "普通", "体检部", "电话", "单位"])
            for index in lines.indices {
                let value = lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !metadataLabels.contains(value), value.range(of: #"^[\p{Han}·]{2,4}$"#, options: .regularExpression) != nil {
                    hidden.insert(index)
                }
            }
        }
        for (index, line) in lines.enumerated() {
            let label = line.text.replacingOccurrences(of: #"[\s:：]"#, with: "", options: .regularExpression)
            let name = ["姓名", "患者姓名", "病人姓名"].contains(label)
            let identifier = ["登记号", "病人ID", "身份证", "身份证号", "门诊号", "住院号", "门诊/住院号"].contains(label)
            let phone = ["电话", "联系电话", "手机号码"].contains(label)
            guard name || identifier || phone else { continue }
            hidden.insert(index)
            let pattern = name ? #"^[\p{Han}·]{2,8}$"# : phone ? #"^[+\d\s-]{6,20}$"# : #"^[A-Za-z0-9_-]{5,24}$"#
            let labels = Set(["性别", "科别", "年龄", "姓名", "登记号", "普通", "申请医生", "检查项目", "体检部"])
            let values = lines.indices.compactMap { candidate -> (Int, CGFloat)? in
                guard candidate != index else { return nil }
                let other = lines[candidate]
                let text = other.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !labels.contains(text), text.range(of: pattern, options: .regularExpression) != nil else { return nil }
                let height = max(line.box.height, other.box.height)
                let horizontalGap = other.box.minX - line.box.maxX
                let belowGap = line.box.minY - other.box.maxY
                if abs(line.box.midY - other.box.midY) <= height * 0.65,
                   horizontalGap >= -0.01, horizontalGap <= 0.25 {
                    return (candidate, max(0, horizontalGap))
                }
                if belowGap >= -0.01, belowGap <= height * 1.5,
                   abs(line.box.minX - other.box.minX) <= 0.035 {
                    return (candidate, max(0, belowGap) + 0.25)
                }
                return nil
            }
            if let candidate = values.min(by: { $0.1 < $1.1 })?.0 {
                hidden.insert(candidate)
                if name { names.insert(lines[candidate].text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        }
        for index in lines.indices where names.contains(where: { lines[index].text.contains($0) }) { hidden.insert(index) }
        return hidden
    }

    private static func drawRedacted(_ image: UIImage, masks: [CGRect]) -> UIImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
            image.draw(at: .zero)
            UIColor.white.setFill()
            for box in masks {
                let rect = CGRect(x: box.minX * image.size.width, y: (1 - box.maxY) * image.size.height,
                                  width: box.width * image.size.width, height: box.height * image.size.height).insetBy(dx: -3, dy: -3)
                context.fill(rect)
            }
        }
    }

    private static func jpeg(_ image: UIImage, maxSide: CGFloat) throws -> Data {
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = rendered.jpegData(compressionQuality: 0.85) else { throw ArchiveError.unsupportedFile }
        return data // Re-rendering strips original EXIF/location metadata.
    }
}
