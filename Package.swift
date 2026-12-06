// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Enclave",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Enclave", targets: ["Enclave"]),
        .executable(name: "sandbox", targets: ["sandbox"]),
        .library(name: "EnclaveCore", targets: ["EnclaveCore"]),
    ],
    targets: [
        .target(name: "EnclaveCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "sandbox", dependencies: ["EnclaveCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "Enclave", dependencies: ["EnclaveCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
