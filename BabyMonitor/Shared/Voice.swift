import AVFoundation

/// Sound for the slow routes: Opus at about 21 kbit/s instead of 256, with the system's own codec.
/// One payload holds the packets of one microphone chunk, each as length (2 bytes, big endian) and data.
enum Voice {
	fileprivate static let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Wire.sampleRate, channels: 1, interleaved: true)!
	fileprivate static let opus: AVAudioFormat = {
		var d = AudioStreamBasicDescription(mSampleRate: Wire.sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
		                                    mFramesPerPacket: 320, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
		return AVAudioFormat(streamDescription: &d)!
	}()

	final class Encoder {
		private let converter: AVAudioConverter?

		init() {
			converter = AVAudioConverter(from: pcm, to: opus)
			converter?.bitRate = 24_000
		}

		/// Mono Int16 PCM in, one payload out. What doesn't fill a 20 ms packet waits for the next call.
		func encode(_ data: Data) -> Data {
			let frames = AVAudioFrameCount(data.count / 2)
			guard let converter = converter, frames > 0, let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: frames) else { return Data() }
			input.frameLength = frames
			data.copyBytes(to: UnsafeMutableRawBufferPointer(start: input.int16ChannelData![0], count: Int(frames) * 2))
			let out = AVAudioCompressedBuffer(format: opus, packetCapacity: frames / 320 + 2, maximumPacketSize: max(1500, converter.maximumOutputPacketSize))
			var fed = false
			converter.convert(to: out, error: nil) { _, status in
				status.pointee = fed ? .noDataNow : .haveData
				defer { fed = true }
				return fed ? nil : input
			}
			var payload = Data()
			for i in 0..<Int(out.packetCount) {
				guard let packet = out.packetDescriptions?[i], packet.mDataByteSize <= 0xffff else { continue }
				payload.append(contentsOf: [UInt8(packet.mDataByteSize >> 8), UInt8(packet.mDataByteSize & 0xff)])
				payload.append(Data(bytes: out.data + Int(packet.mStartOffset), count: Int(packet.mDataByteSize)))
			}
			return payload
		}
	}

	final class Decoder {
		private let converter = AVAudioConverter(from: opus, to: pcm)

		func decode(_ payload: Data) -> [Int16] {
			let bytes = [UInt8](payload)
			var samples: [Int16] = [], at = 0
			while at + 2 <= bytes.count {
				let size = Int(bytes[at]) << 8 | Int(bytes[at + 1])
				at += 2
				guard size > 0, at + size <= bytes.count else { break }
				samples += packet(Array(bytes[at..<at + size]))
				at += size
			}
			return samples
		}

		private func packet(_ bytes: [UInt8]) -> [Int16] {
			guard let converter = converter, let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 2048) else { return [] }
			let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: bytes.count)
			input.data.copyMemory(from: bytes, byteCount: bytes.count)
			input.byteLength = UInt32(bytes.count)
			input.packetCount = 1
			input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(bytes.count))
			var fed = false
			converter.convert(to: out, error: nil) { _, status in
				status.pointee = fed ? .noDataNow : .haveData
				defer { fed = true }
				return fed ? nil : input
			}
			return Array(UnsafeBufferPointer(start: out.int16ChannelData![0], count: Int(out.frameLength)))
		}
	}
}
