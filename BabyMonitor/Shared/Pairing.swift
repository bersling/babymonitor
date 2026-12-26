import CoreImage
import CryptoKit
import Foundation
import Security
import UIKit

/// What a parent unit needs to find and trust one child unit. The child unit shows it as a
/// QR code. Whoever has it can connect and listen; nobody else can.
struct PairingCode: Codable, Equatable {
	var id: String     // stays the same for the child unit, advertised in its Bonjour TXT record
	var name: String
	var key: Data      // 32 random bytes, the TLS pre-shared key
	var routes: RouteChoice?   // how the child unit can be reached, if someone changed that

	static func random(name: String) -> PairingCode {
		PairingCode(id: randomBytes(8).map { String(format: "%02x", $0) }.joined(), name: name, key: randomBytes(32))
	}

	static func randomBytes(_ count: Int) -> Data {
		var bytes = [UInt8](repeating: 0, count: count)
		guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
			fatalError("no random bytes")
		}
		return Data(bytes)
	}

	init(id: String, name: String, key: Data) {
		self.id = id
		self.name = name
		self.key = key
	}

	/// `moonwave://pair?id=…&k=…&n=…`, and `&c=wifi,direct&t=<when>` once someone changed the connections
	var text: String {
		var url = URLComponents()
		url.scheme = "moonwave"
		url.host = "pair"
		// URLComponents leaves & and = in query values alone, so a name like "Tom & Ida" needs this.
		let escape = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
		url.percentEncodedQueryItems = [
			URLQueryItem(name: "id", value: escape(id)),
			URLQueryItem(name: "k", value: key.base64URL),
			URLQueryItem(name: "n", value: escape(name)),
		]
		if let routes = routes, routes.changed > 0 {
			url.percentEncodedQueryItems? += [
				URLQueryItem(name: "c", value: escape(routes.on.sorted().joined(separator: ","))),
				URLQueryItem(name: "t", value: String(routes.changed)),
			]
		}
		return url.string ?? ""
	}

	init?(text: String) {
		guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
		      url.scheme == "moonwave", url.host == "pair" else { return nil }
		var items: [String: String] = [:]
		for item in url.queryItems ?? [] where items[item.name] == nil { items[item.name] = item.value ?? "" }
		guard let id = items["id"], !id.isEmpty,
		      let key = items["k"].flatMap(Data.init(base64URL:)), key.count == 32 else { return nil }
		self.init(id: id, name: items["n"].flatMap { $0.isEmpty ? nil : $0 } ?? "Child unit", key: key)
		if let on = items["c"], let changed = items["t"].flatMap(Int.init) {
			routes = RouteChoice(on: Set(on.components(separatedBy: ",")), changed: changed)
		}
	}

	/// Goes into the Bonjour TXT record next to the id. A parent unit compares it with its own
	/// key and knows the child unit made a new code without trying to connect. It says nothing
	/// about the key itself.
	var check: String {
		let mac = HMAC<SHA256>.authenticationCode(for: Data("moonwave key check".utf8), using: SymmetricKey(data: key))
		return mac.prefix(8).map { String(format: "%02x", $0) }.joined()
	}

	var qrImage: UIImage? {
		guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
		filter.setValue(Data(text.utf8), forKey: "inputMessage")
		filter.setValue("M", forKey: "inputCorrectionLevel")
		guard let code = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
		      let image = CIContext().createCGImage(code, from: code.extent) else { return nil }
		return UIImage(cgImage: image)
	}
}

/// Pairing keys live in the keychain. A Mac build signed only to run locally gets no keychain
/// access, so there they go to the app's preferences instead.
enum Vault {
	static func read(_ account: String) -> Data? {
		var query = item(account)
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: CFTypeRef?
		if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
			return data
		}
		return UserDefaults.standard.data(forKey: "vault." + account)
	}

	static func write(_ data: Data?, _ account: String) {
		SecItemDelete(item(account) as CFDictionary)
		UserDefaults.standard.removeObject(forKey: "vault." + account)
		guard let data = data else { return }
		var add = item(account)
		add[kSecValueData as String] = data
		add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		if SecItemAdd(add as CFDictionary, nil) != errSecSuccess {
			UserDefaults.standard.set(data, forKey: "vault." + account)
		}
	}

	private static func item(_ account: String) -> [String: Any] {
		[kSecClass as String: kSecClassGenericPassword,
		 kSecAttrService as String: "pairing",
		 kSecAttrAccount as String: account]
	}
}

extension Data {
	var base64URL: String {
		base64EncodedString()
			.replacingOccurrences(of: "+", with: "-")
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: "=", with: "")
	}

	init?(base64URL text: String) {
		var plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
		plain += String(repeating: "=", count: (4 - plain.count % 4) % 4)
		self.init(base64Encoded: plain)
	}
}
