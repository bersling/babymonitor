import Foundation
import Network

/// What the two units say to each other.
///
/// Over TLS, every frame is `type (1 byte) | length (4 bytes, big endian) | payload`. The other routes carry
/// type and payload in a sealed message, see `SealedPipe`.
/// The child streams audio without pause, even silence, so the parent can treat
/// "no audio for a few seconds" as a dead link.
enum Wire {
	static let serviceType = "_moonwave._tcp"
	static let sampleRate: Double = 16_000
	static let maxFrame = 4_000_000

	enum Kind: UInt8 {
		// 0 is taken, see `SealedPipe`.
		case audio = 1    // child -> parent: mono Int16 PCM at `sampleRate`, native byte order
		case video = 2    // child -> parent: one JPEG
		case status = 3   // child -> parent: JSON `ChildStatus`
		case command = 4  // parent -> child: JSON `ParentCommand`
		case talk = 5     // parent -> child: the parent's voice, same format as `audio`
		case audioOpus = 6   // the same two for the slow routes, see `Voice`
		case talkOpus = 7
	}

	static func frame(_ kind: Kind, _ payload: Data) -> Data {
		var out = Data(capacity: 5 + payload.count)
		out.append(kind.rawValue)
		let n = UInt32(payload.count)
		out.append(contentsOf: [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
		out.append(payload)
		return out
	}

	/// TLS with the child unit's pairing key as pre-shared key: only a parent unit that scanned
	/// the code can connect, and nobody else on the network can listen. Both sides prove they
	/// have the key, so there are no certificates. TCP keepalive notices a unit that vanishes
	/// (battery, out of range) within seconds instead of minutes.
	static func parameters(key: Data) -> NWParameters {
		let tcp = NWProtocolTCP.Options()
		tcp.noDelay = true
		tcp.enableKeepalive = true
		tcp.keepaliveIdle = 2
		tcp.keepaliveInterval = 1
		tcp.keepaliveCount = 3
		tcp.connectionTimeout = 5

		let tls = NWProtocolTLS.Options()
		let psk = key.withUnsafeBytes { DispatchData(bytes: $0) }
		let identity = Data("moonwave".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
		sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, psk as __DispatchData, identity as __DispatchData)
		sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions,
		                                            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
		return NWParameters(tls: tls, tcp: tcp)
	}

	/// A human message for Bonjour and socket errors.
	static func describe(_ error: Error) -> String {
		if let error = error as? NWError, case .dns(let code) = error, code == -65570 {
			return "Network: local network access is off. Turn it on in Settings > Privacy > Local Network."
		}
		return "Network: \(error.localizedDescription)"
	}

	/// Reads frames until the connection fails or closes, then calls `closed` once.
	static func receive(on conn: NWConnection, frame: @escaping (Kind, Data) -> Void, closed: @escaping () -> Void) {
		conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { header, _, _, error in
			guard error == nil, let header = header, header.count == 5 else { closed(); return }
			let h = [UInt8](header)
			let length = Int(h[1]) << 24 | Int(h[2]) << 16 | Int(h[3]) << 8 | Int(h[4])
			guard length <= maxFrame else { conn.cancel(); closed(); return }

			let deliver = { (body: Data) in
				if let kind = Kind(rawValue: h[0]) { frame(kind, body) }
				receive(on: conn, frame: frame, closed: closed)
			}
			if length == 0 { deliver(Data()); return }
			conn.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, error in
				guard error == nil, let body = body, body.count == length else { closed(); return }
				deliver(body)
			}
		}
	}
}

struct ChildStatus: Codable {
	var name: String
	var battery: Float      // 0...1, or -1 when unknown
	var charging: Bool
	var videoOn: Bool
	var videoError: String?
	var volume: Float?      // 0...1, the child unit's own volume; versions up to 1.0.1 don't send it
	var routes: RouteChoice?   // versions up to 1.1 don't send it
	var trouble: [String: String]?   // routes that don't work on the child unit right now, and why
	var stopped: Bool?      // goodbye: someone ended child mode; versions up to 1.2 just go silent
}

struct ParentCommand: Codable {
	var wantsVideo: Bool
	var volume: Float?      // 0...1, only when the parent changes the child unit's volume
	var routes: RouteChoice?
	var trying: Bool?       // this connection is only being tried, another one is in use
}

enum PCM {
	static func samples(_ data: Data) -> [Int16] {
		var s = [Int16](repeating: 0, count: data.count / 2)
		_ = s.withUnsafeMutableBytes { data.copyBytes(to: $0) }
		return s
	}

	/// Loudness of a chunk in dBFS: 0 is full scale, silence goes towards -90.
	static func level(_ samples: [Int16]) -> Float {
		guard !samples.isEmpty else { return -90 }
		var sum: Double = 0
		for s in samples { let v = Double(s) / 32768; sum += v * v }
		let rms = (sum / Double(samples.count)).squareRoot()
		return Float(max(-90, 20 * log10(max(rms, 1e-9))))
	}
}
