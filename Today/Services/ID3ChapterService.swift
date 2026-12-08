//
//  ID3ChapterService.swift
//  Today
//
//  Extracts chapters from MP3 files using ID3 tags (CHAP/CTOC frames)
//

import Foundation
import OutcastID3
import os

nonisolated private let logger = Logger(subsystem: "com.today.app", category: "ID3Chapters")

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Service for extracting chapter information from MP3 files using ID3 tags
class ID3ChapterService {
    static let shared = ID3ChapterService()
    
    // ID3v2 header size in bytes
    private static let id3HeaderSize: Int = 10
    
    // Conversion factor for bytes to megabytes
    private static let bytesToMB: Int64 = 1024 * 1024
    
    // Maximum file size to download when range requests aren't supported (10 MB)
    // This prevents memory issues with large podcast files
    private static let maxFullDownloadSize: Int64 = 10 * bytesToMB
    
    // Maximum ID3 tag size to request (5 MB)
    // Typical ID3 tags are much smaller, this prevents issues with corrupted data
    private static let maxTagSize: Int = 5 * Int(bytesToMB)
    
    // Pre-calculated maximum download size in MB for consistent error messages
    private static let maxFullDownloadSizeMB: Int64 = maxFullDownloadSize / bytesToMB
    
    // Timeout for HEAD requests when checking file size
    private static let headRequestTimeout: TimeInterval = 10

    private init() {}

    /// Extracted chapter data from ID3 tags
    struct ID3Chapter {
        let id: String
        let title: String
        let startTime: TimeInterval  // in seconds
        let endTime: TimeInterval?   // in seconds
        let url: String?
        let image: PlatformImage?
    }

    /// Extract chapters from a remote MP3 URL
    /// Uses HTTP Range requests to download only the ID3 tag, not the entire file
    func extractChapters(from url: URL) async throws -> [ID3Chapter] {
        // ID3v2 tags are at the beginning of the file
        // First, fetch just the header (10 bytes) to get the tag size

        var headerRequest = URLRequest(url: url)
        headerRequest.setValue("bytes=0-9", forHTTPHeaderField: "Range")

        let (headerData, headerResponse) = try await URLSession.shared.data(for: headerRequest)

        // Check if server supports range requests
        let supportsRange = (headerResponse as? HTTPURLResponse)?.statusCode == 206

        guard headerData.count >= Self.id3HeaderSize,
              headerData[0] == 0x49, // 'I'
              headerData[1] == 0x44, // 'D'
              headerData[2] == 0x33  // '3'
        else {
            logger.debug("No ID3v2 tag found at start of file")
            return []
        }

        // Parse tag size from syncsafe integer (bytes 6-9)
        // Each byte only uses 7 bits (high bit is always 0)
        let size = (Int(headerData[6]) << 21) |
                   (Int(headerData[7]) << 14) |
                   (Int(headerData[8]) << 7) |
                   Int(headerData[9])

        // Validate size to prevent excessive tag requests
        // The size value is from syncsafe integer parsing and cannot be negative
        guard size <= Self.maxTagSize else {
            logger.notice("Excessive ID3 tag size from header: \(size) bytes (max: \(ID3ChapterService.maxTagSize))")
            return []
        }

        let totalTagSize = size + Self.id3HeaderSize
        logger.debug("ID3v2 tag size: \(totalTagSize) bytes (\(totalTagSize / 1024) KB)")

        // Fetch just the ID3 tag data
        let tagData: Data
        if supportsRange {
            var tagRequest = URLRequest(url: url)
            tagRequest.setValue("bytes=0-\(totalTagSize - 1)", forHTTPHeaderField: "Range")
            let (data, _) = try await URLSession.shared.data(for: tagRequest)
            tagData = data
            logger.debug("Downloaded ID3 tag only (range request)")
        } else {
            // Server doesn't support range requests - check file size first
            logger.debug("Server doesn't support range requests, checking file size")
            
            // Make a HEAD request to get the file size
            do {
                var headRequest = URLRequest(url: url)
                headRequest.httpMethod = "HEAD"
                headRequest.timeoutInterval = Self.headRequestTimeout
                let (_, headResponse) = try await URLSession.shared.data(for: headRequest)
                
                if let httpResponse = headResponse as? HTTPURLResponse,
                   let contentLengthStr = httpResponse.value(forHTTPHeaderField: "Content-Length"),
                   let contentLength = Int64(contentLengthStr) {
                    let fileSizeMB = contentLength / Self.bytesToMB
                    logger.debug("File size: \(contentLength) bytes (\(fileSizeMB) MB)")
                    
                    guard contentLength <= Self.maxFullDownloadSize else {
                        logger.notice("File too large (\(fileSizeMB) MB) to download without range support. Maximum: \(ID3ChapterService.maxFullDownloadSizeMB) MB")
                        return []
                    }
                } else {
                    // Unable to determine file size - abort to prevent potential memory issues
                    logger.notice("Unable to determine file size; chapters need range request support or a Content-Length header")
                    return []
                }
                
                // Download the full file
                logger.debug("Downloading full file")
                let (localURL, _) = try await URLSession.shared.download(from: url)
                defer { try? FileManager.default.removeItem(at: localURL) }
                return try extractChaptersFromLocalFile(at: localURL)
            } catch {
                logger.error("HEAD request failed: \(error.localizedDescription, privacy: .public)")
                return []
            }
        }

        // Write tag data to a temporary file for OutcastID3
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp3")

        try tagData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        return try extractChaptersFromLocalFile(at: tempURL)
    }

    /// Extract chapters from a local MP3 file
    func extractChaptersFromLocalFile(at url: URL) throws -> [ID3Chapter] {
        let mp3File = try OutcastID3.MP3File(localUrl: url)
        let id3Tag = try mp3File.readID3Tag()

        var chapters: [ID3Chapter] = []
        var tableOfContents: [String] = []

        // First pass: find table of contents for ordering
        for frame in id3Tag.tag.frames {
            if let tocFrame = frame as? OutcastID3.Frame.TableOfContentsFrame {
                tableOfContents = tocFrame.childElementIds
                logger.debug("Found TOC with \(tableOfContents.count) chapters")
            }
        }

        // Second pass: extract chapter frames
        for frame in id3Tag.tag.frames {
            if let chapterFrame = frame as? OutcastID3.Frame.ChapterFrame {
                let chapter = parseChapterFrame(chapterFrame)
                chapters.append(chapter)
                #if DEBUG
                let hasUrl = chapter.url != nil ? " url=\(chapter.url ?? "")" : ""
                let hasImage = chapter.image != nil ? " image" : ""
                logger.debug("Found chapter '\(chapter.title, privacy: .public)' at \(self.formatTime(chapter.startTime), privacy: .public)\(hasUrl, privacy: .public)\(hasImage, privacy: .public)")
                #endif
            }
        }

        // Sort chapters by table of contents order, or by start time if no TOC
        if !tableOfContents.isEmpty {
            chapters.sort { chapter1, chapter2 in
                let index1 = tableOfContents.firstIndex(of: chapter1.id) ?? Int.max
                let index2 = tableOfContents.firstIndex(of: chapter2.id) ?? Int.max
                return index1 < index2
            }
        } else {
            chapters.sort { $0.startTime < $1.startTime }
        }

        logger.debug("Extracted \(chapters.count) chapters total")
        return chapters
    }

    /// Parse a single chapter frame and its nested frames
    private func parseChapterFrame(_ chapterFrame: OutcastID3.Frame.ChapterFrame) -> ID3Chapter {
        // OutcastID3 already converts times to seconds (TimeInterval)
        let startTime = chapterFrame.startTime
        let endTime = chapterFrame.endTime > 0 ? chapterFrame.endTime : nil

        var title = "Chapter"
        var url: String? = nil
        var image: PlatformImage? = nil

        #if DEBUG
        logger.debug("Parsing chapter '\(chapterFrame.elementId, privacy: .public)' with \(chapterFrame.subFrames.count) subframes")
        #endif

        // Extract nested frames (title, URL, artwork)
        for subFrame in chapterFrame.subFrames {
            #if DEBUG
            logger.debug("SubFrame type: \(String(describing: type(of: subFrame)), privacy: .public)")
            #endif

            // Check for title frame
            if let stringFrame = subFrame as? OutcastID3.Frame.StringFrame {
                #if DEBUG
                logger.debug("StringFrame: type=\(String(describing: stringFrame.type), privacy: .public), str='\(stringFrame.str, privacy: .public)'")
                #endif
                // TIT2 is the title frame
                if stringFrame.type == .title {
                    title = stringFrame.str
                }
            }

            // Check for URL frame (standard URL - WCOM, WCOP, WOAF, WOAR, WOAS, WORS, WPAY, WPUB)
            if let urlFrame = subFrame as? OutcastID3.Frame.UrlFrame {
                #if DEBUG
                logger.debug("UrlFrame: urlString='\(urlFrame.urlString, privacy: .public)'")
                #endif
                url = urlFrame.urlString
            }

            // Check for user-defined URL frame (WXXX) - commonly used for chapter links
            if let userUrlFrame = subFrame as? OutcastID3.Frame.UserUrlFrame {
                #if DEBUG
                logger.debug("UserUrlFrame: urlString='\(userUrlFrame.urlString, privacy: .public)', description='\(userUrlFrame.urlDescription, privacy: .public)'")
                #endif
                url = userUrlFrame.urlString
            }

            // Check for picture frame (chapter artwork)
            if let pictureFrame = subFrame as? OutcastID3.Frame.PictureFrame {
                #if DEBUG
                logger.debug("PictureFrame: type=\(String(describing: pictureFrame.pictureType), privacy: .public), size=\(String(describing: pictureFrame.picture.image.size), privacy: .public)")
                #endif
                image = pictureFrame.picture.image
            }

            #if DEBUG
            // Check for raw/unknown frames
            if let rawFrame = subFrame as? OutcastID3.Frame.RawFrame {
                logger.debug("RawFrame: identifier='\(rawFrame.frameIdentifier ?? "unknown", privacy: .public)', dataSize=\(rawFrame.data.count) bytes")
            }
            #endif
        }

        return ID3Chapter(
            id: chapterFrame.elementId,
            title: title,
            startTime: startTime,
            endTime: endTime,
            url: url,
            image: image
        )
    }

    /// Convert ID3Chapter to PodcastChapter
    func convertToPodcastChapters(_ id3Chapters: [ID3Chapter]) -> [PodcastChapter] {
        return id3Chapters.map { chapter in
            PodcastChapter(
                title: chapter.title,
                startTime: chapter.startTime,
                endTime: chapter.endTime,
                imageUrl: nil,  // We have imageData instead
                url: chapter.url
            )
        }
    }

    /// Get chapter artwork as PlatformImage
    func getChapterArtwork(for chapter: ID3Chapter) -> PlatformImage? {
        return chapter.image
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", minutes, secs)
    }
}
