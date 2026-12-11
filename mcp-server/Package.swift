// swift-tools-version: 6.2
import PackageDescription

// Servidor MCP somente leitura que serve as reuniões a partir de um backup do Voiz (pasta local ou
// bucket S3/R2). Roda em Linux ou macOS, separado do app.
//
// `Sources/VoizMCPCore` é um link simbólico para `voiz/Services/MCP/Core`: o protocolo, a política
// HTTP e a leitura do backup são os mesmos arquivos que o app compila, sem cópia.

// Mesmas flags de concorrência do alvo `voiz` no projeto Xcode (ver o Package.swift da raiz), para o
// núcleo compilar com a mesma semântica nos dois lugares.
let coreSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("DisableOutwardActorInference"),
    .enableUpcomingFeature("GlobalActorIsolatedTypesUsability"),
    .enableUpcomingFeature("InferSendableFromCaptures"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "VoizMCPServer",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "voiz-mcp-server", targets: ["voiz-mcp-server"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
    ],
    targets: [
        .target(
            name: "VoizMCPCore",
            path: "Sources/VoizMCPCore",
            swiftSettings: coreSettings
        ),
        .target(
            name: "VoizMCPServerKit",
            dependencies: [
                "VoizMCPCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Sources/VoizMCPServerKit"
        ),
        .executableTarget(
            name: "voiz-mcp-server",
            dependencies: ["VoizMCPServerKit"],
            path: "Sources/voiz-mcp-server"
        ),
        .testTarget(
            name: "VoizMCPServerTests",
            dependencies: [
                "VoizMCPServerKit",
                "VoizMCPCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Tests/VoizMCPServerTests"
        ),
    ]
)
