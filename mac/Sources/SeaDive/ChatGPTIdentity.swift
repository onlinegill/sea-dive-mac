import Foundation
import Security

struct ChatGPTIdentity: Decodable {
    let sub: String
    let email: String?
    let iss: String
    let aud: Audience
    let azp: String?
    let exp: Double
    let iat: Double?
    let nbf: Double?
    let nonce: String?

    struct Audience: Decodable {
        let clients: [String]
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let single = try? container.decode(String.self) { clients = [single] }
            else { clients = try container.decode([String].self) }
        }
    }

    private struct Header: Decodable {
        let kid: String
        let alg: String
        let crit: [String]?
    }

    struct Keys: Decodable {
        let keys: [JWK]
    }

    struct JWK: Decodable {
        let kid: String
        let alg: String?
        let use: String?
        let kty: String
        let n: String?
        let e: String?

        func publicKey() -> SecKey? {
            guard kty == "RSA", use == nil || use == "sig", alg == nil || alg == "RS256",
                  let n, let e, let modulus = Data(base64URL: n), let exponent = Data(base64URL: e),
                  (256...1024).contains(modulus.count), exponent.count <= 8 else { return nil }
            // Security.framework imports DER PKCS #1 RSAPublicKey. Both
            // integers in a JWK are unsigned big-endian byte sequences.
            func der(_ tag: UInt8, _ bytes: Data) -> Data {
                var data = Data([tag])
                switch bytes.count {
                case ...127: data.append(UInt8(bytes.count))
                case ...255: data.append(contentsOf: [0x81, UInt8(bytes.count)])
                default: data.append(contentsOf: [0x82, UInt8(bytes.count >> 8), UInt8(bytes.count & 255)])
                }
                data.append(bytes)
                return data
            }
            func integer(_ bytes: Data) -> Data {
                der(2, (bytes.first ?? 0) >= 128 ? Data([0]) + bytes : bytes)
            }
            let rsa = der(0x30, integer(modulus) + integer(exponent))
            let attributes = [kSecAttrKeyClass: kSecAttrKeyClassPublic,
                              kSecAttrKeyType: kSecAttrKeyTypeRSA] as CFDictionary
            return SecKeyCreateWithData(rsa as CFData, attributes, nil)
        }
    }

    static func verify(_ jwt: String, client: String, nonce expected: String?, keys: Keys,
                       now: Date = Date()) throws -> Self {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let decoder = JSONDecoder()
        let time = now.timeIntervalSince1970
        guard parts.count == 3, jwt.utf8.count <= 65536, client != ChatGPTAuthorization.registration,
              let head = Data(base64URL: parts[0]), let payload = Data(base64URL: parts[1]),
              let signature = Data(base64URL: parts[2]),
              let header = try? decoder.decode(Header.self, from: head),
              header.alg == "RS256", !header.kid.isEmpty, header.crit == nil,
              let key = keys.keys.first(where: { $0.kid == header.kid })?.publicKey(),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((parts[0] + "." + parts[1]).utf8) as CFData, signature as CFData, nil),
              let identity = try? decoder.decode(Self.self, from: payload),
              identity.iss == ChatGPTAuthorization.issuer,
              identity.aud.clients.contains(client), identity.aud.clients.count == 1 || identity.azp == client,
              identity.azp == nil || identity.azp == client, !identity.sub.isEmpty,
              identity.exp > time, (identity.nbf ?? 0) <= time + 30, (identity.iat ?? 0) <= time + 60,
              expected == nil || identity.nonce == expected else {
            throw ObservationError("Couldn’t verify the ChatGPT account. Start sign-in again.")
        }
        return identity
    }
}
