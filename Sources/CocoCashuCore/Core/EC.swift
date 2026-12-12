import Foundation
import CryptoKit
import secp256k1_bindings

// Minimal secp256k1 helpers built directly on the C bindings.
// These cover: parsing/serializing pubkeys, scalar->pubkey (h*G),
// r*P, add/sub, and RNG.

enum ECError: Error { case context, parsePubKey, serializePubKey, invalidScalar, combineFailed }

/// One process-wide secp256k1 context, created on first use and never destroyed.
///
/// Building a context precomputes multiplication tables, which is by far the most
/// expensive step here. The previous code built and destroyed one for EVERY call
/// (several per proof, and once per attempt inside hash_to_curve), which made
/// blinding, unblinding and restore scans orders of magnitude slower than the
/// maths itself.
///
/// Sharing is safe: every libsecp256k1 function used in this file takes the
/// context as `const` and may be called concurrently from any thread once the
/// context exists. The context is never mutated after creation (no
/// `context_randomize`), which matches the previous behaviour.
nonisolated(unsafe) private let sharedContext: OpaquePointer? =
  secp256k1_context_create(UInt32(SECP256K1_CONTEXT_SIGN | SECP256K1_CONTEXT_VERIFY))

@inline(__always) private func withContext<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
  guard let ctx = sharedContext else { throw ECError.context }
  return try body(ctx)
}

@inline(__always) func rng(_ count: Int) -> Data {
  var bytes = [UInt8](repeating: 0, count: count)
  _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
  return Data(bytes)
}

@inline(__always) func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

// Parse compressed pubkey (33 bytes)
func ec_parse_pubkey(_ data: Data) throws -> secp256k1_pubkey {
  return try withContext { ctx in
    var pk = secp256k1_pubkey()
    var bytes = [UInt8](data)
    guard secp256k1_ec_pubkey_parse(ctx, &pk, &bytes, data.count) == 1 else { throw ECError.parsePubKey }
    return pk
  }
}

// Serialize pubkey (compressed)
func ec_serialize_pubkey(_ pk: inout secp256k1_pubkey) throws -> Data {
  return try withContext { ctx in
    var out = [UInt8](repeating: 0, count: 33)
    var outlen: Int = 33
    guard secp256k1_ec_pubkey_serialize(ctx, &out, &outlen, &pk, UInt32(SECP256K1_EC_COMPRESSED)) == 1 else {
      throw ECError.serializePubKey
    }
    return Data(out[0..<outlen])
  }
}

// Serialize pubkey (uncompressed, 65 bytes with 0x04 prefix).
// NUT-12's hash_e concatenates the UNCOMPRESSED hex of each point, so DLEQ
// verification must use this encoding — not the compressed one above.
func ec_serialize_pubkey_uncompressed(_ pk: inout secp256k1_pubkey) throws -> Data {
  return try withContext { ctx in
    var out = [UInt8](repeating: 0, count: 65)
    var outlen: Int = 65
    guard secp256k1_ec_pubkey_serialize(ctx, &out, &outlen, &pk, UInt32(SECP256K1_EC_UNCOMPRESSED)) == 1 else {
      throw ECError.serializePubKey
    }
    return Data(out[0..<outlen])
  }
}

// Create pubkey from a 32-byte scalar: pk = s*G
// The scalar MUST be a valid secp256k1 secret key. Callers pass NUT-13-derived
// blinding factors, which are already reduced into range — so an invalid scalar
// here signals a real bug, and we throw rather than silently substituting
// sha256(scalar) (which would mask the bug and desync from the mint's math).
func ec_pubkey_from_scalar(_ scalar32: Data) throws -> secp256k1_pubkey {
  return try withContext { ctx in
    var sk = [UInt8](scalar32)
    var pk = secp256k1_pubkey()
    guard secp256k1_ec_seckey_verify(ctx, &sk) == 1 else { throw ECError.invalidScalar }
    guard secp256k1_ec_pubkey_create(ctx, &pk, &sk) == 1 else { throw ECError.invalidScalar }
    return pk
  }
}

// Compute r*P. As above, `scalar32` must be a valid scalar; throw on invalid
// input instead of substituting a hash.
func ec_tweak_mul_pubkey(_ P: inout secp256k1_pubkey, _ scalar32: Data) throws -> secp256k1_pubkey {
  return try withContext { ctx in
    var pk = P // copy
    var tweak = [UInt8](scalar32)
    guard secp256k1_ec_seckey_verify(ctx, &tweak) == 1 else { throw ECError.invalidScalar }
    guard secp256k1_ec_pubkey_tweak_mul(ctx, &pk, &tweak) == 1 else { throw ECError.invalidScalar }
    return pk
  }
}

// Combine two pubkeys: A + B
func ec_combine(_ A: inout secp256k1_pubkey, _ B: inout secp256k1_pubkey) throws -> secp256k1_pubkey {
  return try withContext { ctx in
    var out = secp256k1_pubkey()
    // Build an array of pointers as required by secp256k1_ec_pubkey_combine
    return try withUnsafePointer(to: &A) { pA in
      try withUnsafePointer(to: &B) { pB in
        let ins: [UnsafePointer<secp256k1_pubkey>?] = [pA, pB]
        return try ins.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { throw ECError.combineFailed }
            guard secp256k1_ec_pubkey_combine(ctx, &out, base, buf.count) == 1 else {
              throw ECError.combineFailed
            }
          return out
        }
      }
    }
  }
}

// Scalar addition mod n: (key + tweak) mod n, as required by BIP32 CKDpriv.
// Throws when the tweak is out of range or the result is 0 — per BIP32 those
// (astronomically unlikely) cases must be handled by the caller, never masked.
func ec_seckey_tweak_add(_ key32: Data, _ tweak32: Data) throws -> Data {
  return try withContext { ctx in
    var sk = [UInt8](key32)
    var tweak = [UInt8](tweak32)
    guard sk.count == 32, tweak.count == 32 else { throw ECError.invalidScalar }
    guard secp256k1_ec_seckey_tweak_add(ctx, &sk, &tweak) == 1 else {
      throw ECError.invalidScalar
    }
    return Data(sk)
  }
}

// Validity check for a 32-byte scalar as a secp256k1 private key (in [1, n-1]).
func ec_seckey_verify(_ key32: Data) -> Bool {
  guard key32.count == 32 else { return false }
  return (try? withContext { ctx in
    var sk = [UInt8](key32)
    return secp256k1_ec_seckey_verify(ctx, &sk) == 1
  }) ?? false
}

// Negate: -P
func ec_negate(_ P: inout secp256k1_pubkey) throws -> secp256k1_pubkey {
  return try withContext { ctx in
    var pk = P
    guard secp256k1_ec_pubkey_negate(ctx, &pk) == 1 else { throw ECError.combineFailed }
    return pk
  }
}

// MARK: - NUT-00 hash_to_curve

/// NUT-00 hash-to-curve. MUST match the mint exactly or proofs never verify:
///   msg = sha256("Secp256k1_HashToCurve_Cashu_" || x)
///   Y   = lift_x(0x02 || sha256(msg || counter_le32)), incrementing counter
///         until a valid x-coordinate is found.
/// Free function (not engine-bound) because both the blinding engine and the
/// NUT-07 checkstate request need it — the mint identifies proofs by Y, never
/// by their raw secrets.
private let cashuHashToCurveDomain = Data("Secp256k1_HashToCurve_Cashu_".utf8)

func cashu_hash_to_curve(_ message: Data) throws -> secp256k1_pubkey {
  let msgHash = sha256(cashuHashToCurveDomain + message)
  var counter: UInt32 = 0
  while counter < 1_000 {
    var toHash = msgHash
    withUnsafeBytes(of: counter.littleEndian) { toHash.append(contentsOf: $0) }
    let attemptBytes = Data([0x02]) + sha256(toHash)
    if let Y = try? ec_parse_pubkey(attemptBytes) {
      return Y
    }
    counter += 1
  }
  throw ECError.parsePubKey
}

/// Compressed hex of Y = hash_to_curve(secret) — the identifier NUT-07
/// checkstate uses for a proof.
func cashu_Y_hex(secret: Data) throws -> String {
  var Y = try cashu_hash_to_curve(secret)
  return try ec_serialize_pubkey(&Y).hexString
}
