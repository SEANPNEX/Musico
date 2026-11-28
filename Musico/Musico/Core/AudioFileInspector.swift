import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

struct AudioTechnicalInfo: Sendable, Equatable {
    var bitDepth: Int?
    var sampleRate: Double?
    var bitRateBps: Double?
    var channels: Int?
    var duration: TimeInterval?
    var fileSize: Int64

    var precisionDisplay: String {
        guard let bitDepth, bitDepth > 0 else { return "N/A" }
        return "\(bitDepth)-bit"
    }

    var frequencyDisplay: String {
        guard let sampleRate, sampleRate > 0 else { return "N/A" }
        let khz = sampleRate / 1000.0
        if abs(khz.rounded() - khz) < 0.001 {
            return "\(Int(khz.rounded())) kHz"
        }
        let oneDecimal = (khz * 10).rounded() / 10
        if abs(oneDecimal - khz) < 0.001 {
            return String(format: "%.1f kHz", khz)
        }
        return String(format: "%.2f kHz", khz)
    }

    var bitRateDisplay: String {
        guard let bitRateBps, bitRateBps > 0 else { return "N/A" }
        return "\(Int((bitRateBps / 1000.0).rounded())) kbps"
    }

    var channelsDisplay: String {
        guard let channels, channels > 0 else { return "N/A" }
        switch channels {
        case 1: return "1 ch (Mono)"
        case 2: return "2 ch (Stereo)"
        default: return "\(channels) ch"
        }
    }

    var fileSizeDisplay: String {
        guard fileSize > 0 else { return "N/A" }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}

enum AudioFileInspector {
    static func inspect(url: URL?, track: Track) async -> AudioTechnicalInfo {
        var info = AudioTechnicalInfo(
            bitDepth: nil,
            sampleRate: nil,
            bitRateBps: nil,
            channels: nil,
            duration: track.duration > 0 ? track.duration : nil,
            fileSize: track.fileSize
        )

        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            return info
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 {
            info.fileSize = size
        }

        // 1. Direct FLAC STREAMINFO parse via magic-byte detection (gives exact bit depth, sample rate, and channels).
        if AudioHeaderParser.detectFormat(url: url) == .flac,
           let flac = await AudioHeaderParser.readFLACStreamInfo(from: LocalFileByteSource(url: url)) {
            info.sampleRate = flac.sampleRate
            info.channels = flac.channels
            info.bitDepth = flac.bitDepth
            if let dur = flac.duration, dur > 0 {
                info.duration = dur
            }
        }

        // 2. AudioToolbox AudioFile inspection (ASBD & bitrate).
        var audioFileID: AudioFileID?
        if AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFileID) == noErr, let afid = audioFileID {
            defer { AudioFileClose(afid) }

            var asbd = AudioStreamBasicDescription()
            var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioFileGetProperty(afid, kAudioFilePropertyDataFormat, &asbdSize, &asbd) == noErr {
                if info.sampleRate == nil, asbd.mSampleRate > 0 {
                    info.sampleRate = asbd.mSampleRate
                }
                if info.channels == nil, asbd.mChannelsPerFrame > 0 {
                    info.channels = Int(asbd.mChannelsPerFrame)
                }
                if info.bitDepth == nil, asbd.mBitsPerChannel > 0 {
                    info.bitDepth = Int(asbd.mBitsPerChannel)
                }
            }

            var bitRate: UInt32 = 0
            var bitRateSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioFileGetProperty(afid, kAudioFilePropertyBitRate, &bitRateSize, &bitRate) == noErr, bitRate > 0 {
                info.bitRateBps = Double(bitRate)
            }

            if info.duration == nil || info.duration == 0 {
                var estDuration: Float64 = 0
                var durSize = UInt32(MemoryLayout<Float64>.size)
                if AudioFileGetProperty(afid, kAudioFilePropertyEstimatedDuration, &durSize, &estDuration) == noErr, estDuration > 0 {
                    info.duration = estDuration
                }
            }
        }

        // 3. AVURLAsset fallback for format descriptions & estimated data rate.
        let asset = AVURLAsset(url: url)
        if info.duration == nil || info.duration == 0, let dur = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(dur)
            if seconds.isFinite, seconds > 0 {
                info.duration = seconds
            }
        }
        if let audioTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first {
            if let descs = try? await audioTrack.load(.formatDescriptions) {
                for desc in descs {
                    if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                        if info.sampleRate == nil, asbd.mSampleRate > 0 {
                            info.sampleRate = asbd.mSampleRate
                        }
                        if info.channels == nil, asbd.mChannelsPerFrame > 0 {
                            info.channels = Int(asbd.mChannelsPerFrame)
                        }
                        if info.bitDepth == nil, asbd.mBitsPerChannel > 0 {
                            info.bitDepth = Int(asbd.mBitsPerChannel)
                        }
                    }
                }
            }
            if info.bitRateBps == nil || info.bitRateBps == 0 {
                if let rate = try? await audioTrack.load(.estimatedDataRate), rate > 0 {
                    info.bitRateBps = Double(rate)
                }
            }
        }

        // 3b. Header parser fallback when AudioToolbox / AVURLAsset miss duration (e.g. mis-extended or Ogg/Opus).
        if info.duration == nil || info.duration == 0 {
            let headerMeta = await AudioHeaderParser.parse(url: url)
            if headerMeta.duration > 0 {
                info.duration = headerMeta.duration
            }
        }

        // 4. Average bitrate fallback when exact bitrate is unavailable (e.g., FLAC / WAV).
        if (info.bitRateBps == nil || info.bitRateBps == 0),
           info.fileSize > 0,
           let dur = info.duration,
           dur > 0 {
            info.bitRateBps = Double(info.fileSize * 8) / dur
        }

        return info
    }
}
