import CryptoKit
import Foundation

extension NotesCrypto {
    /// Crockford base32 without the lookalike letters I, L, O and U.
    static let base32Alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// 20 random bytes as 32 Crockford base32 characters, shown in groups of
    /// 4 with spaces (PLAN.md, Recovery code).
    public static func makeRecoveryCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 20)
        var generator = SystemRandomNumberGenerator()
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &generator)
        }
        var bits = 0
        var accumulator = 0
        var chars: [Character] = []
        for byte in bytes {
            accumulator = (accumulator << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                chars.append(base32Alphabet[(accumulator >> bits) & 0x1F])
            }
        }
        return stride(from: 0, to: chars.count, by: 4).map { group in
            chars[group..<min(group + 4, chars.count)].map(String.init).joined()
        }.joined(separator: " ")
    }

    /// Normalizes typed input: case-insensitive, spaces and dashes ignored,
    /// lookalike letters mapped (I and L to 1, O to 0). Nothing else is
    /// accepted.
    public static func recoveryCodeBytes(from typed: String) throws -> Data {
        let mapped = typed.uppercased()
            .filter { !$0.isWhitespace && $0 != "-" }
            .map { character -> Character in
                switch character {
                case "I", "L": return "1"
                case "O": return "0"
                default: return character
                }
            }
        guard mapped.count == 32, mapped.allSatisfy({ base32Alphabet.contains($0) }) else {
            throw Error.badRecoveryCode
        }
        var bytes = [UInt8](repeating: 0, count: 20)
        var byteIndex = 0
        var bits = 0
        var accumulator = 0
        for character in mapped {
            accumulator = (accumulator << 5) | base32Alphabet.firstIndex(of: character)!
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes[byteIndex] = UInt8((accumulator >> bits) & 0xFF)
                byteIndex += 1
            }
        }
        return Data(bytes)
    }
}
