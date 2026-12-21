// Converts new iPhone photos (HEIC) and videos (MOV) in photos/ into web-ready files for the slideshow,
// then prints a PHOTOS entry for each one that index.html doesn't list yet.
//
//   swift -suppress-warnings tools/import-media.swift [photos-folder]
//
// Photos -> NAME.jpg  upright, 2400px on the long side, no metadata (so no GPS location).
// Videos -> NAME.mp4  H.264 at 5 Mbps (plays in every browser), HDR converted to standard colour,
//                     original stereo sound, no metadata;
//           NAME.jpg  poster frame, used for the grid, the intro mosaic and the blurred backdrop.
// Existing files are never overwritten, and the originals are left untouched.

import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

let photoExtensions: Set<String> = ["heic", "heif"]
let videoExtensions: Set<String> = ["mov"]
let maxPixels = 2400
let jpegQuality = 0.85
let videoBitrate = 5_000_000
let posterSeconds = 1.0

struct Failure: Error, CustomStringConvertible { let description: String }

struct MediaInfo {
    var month = 0, day = 0, hour = 0, minute = 0
    var hasDate = false
    var latitude: Double?, longitude: Double?
}

// MARK: - Photos

func writeJPEG(_ image: CGImage, to url: URL) throws {
    guard let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw Failure(description: "can't create \(url.lastPathComponent)")
    }
    CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
    guard CGImageDestinationFinalize(dst) else { throw Failure(description: "can't write \(url.lastPathComponent)") }
}

func convertPhoto(_ src: URL, to jpg: URL) throws {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,  // bake in the rotation
        kCGImageSourceThumbnailMaxPixelSize: maxPixels,
    ]
    guard let source = CGImageSourceCreateWithURL(src as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        throw Failure(description: "can't decode the image")
    }
    try writeJPEG(image, to: jpg)
}

func photoInfo(_ url: URL) -> MediaInfo {
    var info = MediaInfo()
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return info }
    let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
    if let taken = exif?[kCGImagePropertyExifDateTimeOriginal] as? String { setWallClock(&info, from: taken) }
    if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
       let lat = gps[kCGImagePropertyGPSLatitude] as? Double, let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
        info.latitude = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -lat : lat
        info.longitude = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -lon : lon
    }
    return info
}

// MARK: - Videos

func pump(_ input: AVAssetWriterInput, from output: AVAssetReaderOutput, label: String) async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
            while input.isReadyForMoreMediaData {
                if let sample = output.copyNextSampleBuffer() {
                    input.append(sample)
                } else {
                    input.markAsFinished()
                    done.resume()
                    return
                }
            }
        }
    }
}

func convertVideo(_ src: URL, to mp4: URL, poster: URL) async throws {
    let asset = AVURLAsset(url: src)
    guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
        throw Failure(description: "no video track")
    }
    // iPhones record a stereo AAC track plus a spatial-audio track; keep the stereo one as-is.
    var audioTrack: AVAssetTrack?
    for track in try await asset.loadTracks(withMediaType: .audio) {
        if let format = try await track.load(.formatDescriptions).first,
           CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC {
            audioTrack = track
            break
        }
    }

    // Reading through a Rec. 709 video composition tone-maps HDR (HLG/Dolby Vision) to standard colour.
    let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
    composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

    let reader = try AVAssetReader(asset: asset)
    let videoOut = AVAssetReaderVideoCompositionOutput(
        videoTracks: [videoTrack],
        videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    videoOut.videoComposition = composition
    reader.add(videoOut)

    let writer = try AVAssetWriter(outputURL: mp4, fileType: .mp4)
    writer.shouldOptimizeForNetworkUse = true  // index at the front, so browsers can start playing straight away
    writer.metadata = []
    let size = composition.renderSize
    let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(size.width),
        AVVideoHeightKey: Int(size.height),
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ],
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: videoBitrate,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoMaxKeyFrameIntervalKey: 60,
        ],
    ])
    writer.add(videoIn)

    var audioOut: AVAssetReaderTrackOutput?
    var audioIn: AVAssetWriterInput?
    if let track = audioTrack, let format = try await track.load(.formatDescriptions).first {
        audioOut = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(audioOut!)
        audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
        writer.add(audioIn!)
    }

    guard reader.startReading() else { throw reader.error ?? Failure(description: "can't read the video") }
    guard writer.startWriting() else { throw writer.error ?? Failure(description: "can't write \(mp4.lastPathComponent)") }
    writer.startSession(atSourceTime: .zero)
    async let videoDone: Void = pump(videoIn, from: videoOut, label: "video")
    if let audioIn, let audioOut { await pump(audioIn, from: audioOut, label: "audio") }
    await videoDone
    if reader.status == .failed { throw reader.error ?? Failure(description: "reading failed") }
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? Failure(description: "writing failed") }

    // Poster from the converted file, so it matches what plays
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: mp4))
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let (frame, _) = try await generator.image(at: CMTime(seconds: posterSeconds, preferredTimescale: 600))
    try writeJPEG(frame, to: poster)
}

func videoInfo(_ url: URL) async -> MediaInfo {
    var info = MediaInfo()
    guard let items = try? await AVURLAsset(url: url).load(.metadata) else { return info }
    for item in items {
        guard let key = item.identifier?.rawValue, let value = try? await item.load(.stringValue) else { continue }
        if key == "mdta/com.apple.quicktime.creationdate" {
            setWallClock(&info, from: value)  // e.g. 2026-12-11T10:11:33+0800, already local time
        } else if key == "mdta/com.apple.quicktime.location.ISO6709" {
            // e.g. +22.8399+113.2490+012.397/
            let numbers = value.split(separator: "/")[0]
                .replacingOccurrences(of: "+", with: " +").replacingOccurrences(of: "-", with: " -")
                .split(separator: " ").compactMap { Double($0) }
            if numbers.count >= 2 { info.latitude = numbers[0]; info.longitude = numbers[1] }
        }
    }
    return info
}

// MARK: - Entries

/// Reads the local time the photo was taken, as written by the camera (no time zone conversion).
func setWallClock(_ info: inout MediaInfo, from text: String) {
    let parts = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    guard parts.count >= 5 else { return }
    (info.month, info.day, info.hour, info.minute) = (parts[1], parts[2], parts[3], parts[4])
    info.hasDate = true
}

/// Same time-of-day cutoffs as the existing entries.
func meal(hour: Int, minute: Int) -> String {
    let t = hour * 60 + minute
    if t < 10 * 60 + 30 { return "Breakfast" }
    if t < 14 * 60 + 30 { return "Lunch" }
    if t < 17 * 60 { return "Afternoon" }
    if t < 21 * 60 { return "Dinner" }
    return "Late night"
}

func entry(name: String, folder: String, info: MediaInfo, video: Bool) -> String {
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    let date = info.hasDate ? "\(months[info.month - 1]) \(info.day)" : "?"
    let time = info.hasDate ? String(format: "%02d:%02d", info.hour, info.minute) : "?"
    let mealName = info.hasDate ? meal(hour: info.hour, minute: info.minute) : "?"
    var fields: [(String, String)] = [("src", "\(folder)/\(name).jpg")]
    if video { fields.append(("video", "\(folder)/\(name).mp4")) }
    fields += [("file", name), ("place", "?"), ("date", date), ("meal", mealName), ("time", time),
               ("region", "?"), ("province", "?")]
    let body = fields.map { key, value in
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(key)\": \"\(escaped)\""
    }.joined(separator: ", ")
    return "{\(body)},"
}

func summary(name: String, info: MediaInfo, video: Bool) -> String {
    let gps = info.latitude.map { String(format: "%.4f, %.4f", $0, info.longitude ?? 0) } ?? "no GPS"
    let when = info.hasDate ? String(format: "%02d-%02d %02d:%02d", info.month, info.day, info.hour, info.minute) : "no date"
    return "  \(name)\(video ? " (video)" : "")  \(when)  \(gps)"
}

// MARK: - Main

let fm = FileManager.default
let folderURL = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "photos")
guard let files = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil) else {
    print("Can't find the folder \(folderURL.path). Run this from the slideshow folder, or pass the photos folder.")
    exit(1)
}
let folderName = folderURL.lastPathComponent
let indexHTML = (try? String(contentsOf: folderURL.deletingLastPathComponent().appendingPathComponent("index.html"),
                             encoding: .utf8)) ?? ""

var converted = 0, alreadyDone = 0, failed = 0
var entries: [String] = [], summaries: [String] = []
for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
    let ext = file.pathExtension.lowercased()
    let isVideo = videoExtensions.contains(ext)
    guard isVideo || photoExtensions.contains(ext) else { continue }
    let name = file.deletingPathExtension().lastPathComponent
    let jpg = folderURL.appendingPathComponent(name + ".jpg")
    let mp4 = folderURL.appendingPathComponent(name + ".mp4")

    if fm.fileExists(atPath: (isVideo ? mp4 : jpg).path) {
        alreadyDone += 1
    } else if isVideo && fm.fileExists(atPath: jpg.path) {
        print("skipped \(file.lastPathComponent): \(name).jpg already exists, so there's nowhere to put its poster")
        failed += 1
        continue
    } else {
        do {
            if isVideo {
                print("converting \(file.lastPathComponent) (this takes a little while)…")
                try await convertVideo(file, to: mp4, poster: jpg)
                print("  -> \(name).mp4 + \(name).jpg poster")
            } else {
                try convertPhoto(file, to: jpg)
                print("\(file.lastPathComponent) -> \(name).jpg")
            }
            converted += 1
        } catch {
            print("FAILED \(file.lastPathComponent): \(error)")
            for partial in isVideo ? [mp4, jpg] : [jpg] { try? fm.removeItem(at: partial) }
            failed += 1
            continue
        }
    }

    if !indexHTML.contains("\"file\": \"\(name)\"") {
        let info = isVideo ? await videoInfo(file) : photoInfo(file)
        entries.append(entry(name: name, folder: folderName, info: info, video: isVideo))
        summaries.append(summary(name: name, info: info, video: isVideo))
    }
}

print("\nConverted \(converted), already converted \(alreadyDone)" + (failed > 0 ? ", failed \(failed)" : "") + ".")
if entries.isEmpty {
    print("Every file is already in index.html.")
} else {
    print("\nNot in index.html yet (month-day time, then GPS to help you work out the place):")
    print(summaries.joined(separator: "\n"))
    print("""

    Paste these into the PHOTOS list in time order, next to their neighbours, and replace each "?"
    with the place, region and province (copy them from a neighbouring entry for the same stop):

    """)
    print(entries.joined(separator: "\n"))
}
