// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "CocoCashuSwift",
  platforms: [
    .iOS(.v17), .macOS(.v14)
  ],
  products: [
    .library(name: "CocoCashuCore", targets: ["CocoCashuCore"]),
    .library(name: "CocoCashuUI", targets: ["CocoCashuUI"]),
    // An in-memory mint and a wallet on it, for tests and for running an app
    // without a real mint. Empty in release builds.
    .library(name: "CocoCashuTestSupport", targets: ["CocoCashuTestSupport"]),
  ],
  dependencies: [
    .package(url: "https://github.com/GigaBitcoin/secp256k1.swift", exact: "0.25.1"),
    // Both pinned exactly: this is the wallet's cryptography, so a new version
    // is taken on purpose, with the test vectors run, never picked up by chance.
    // secp256k1: only the C library is used (product `libsecp256k1`).
    // BIP39: `testRecoveryPhraseStillGivesTheSameSeed` guards the seed derivation.
    .package(url: "https://github.com/pengpengliu/BIP39", exact: "1.0.2")
  ],
  targets: [
    .target(
      name: "CocoCashuCore",
      dependencies: [
        .product(name: "libsecp256k1", package: "secp256k1.swift"),
        .product(name: "BIP39", package: "BIP39")
      ]
    ),
    .target(name: "CocoCashuUI", dependencies: ["CocoCashuCore"]),
    .target(name: "CocoCashuTestSupport", dependencies: ["CocoCashuCore"]),
    .testTarget(
      name: "CocoCashuCoreTests",
      dependencies: [
        "CocoCashuCore",
        "CocoCashuTestSupport",
        // Needed to turn the official NUT-13 test-vector mnemonic into a seed.
        .product(name: "BIP39", package: "BIP39")
      ]
    ),
  ]
)

