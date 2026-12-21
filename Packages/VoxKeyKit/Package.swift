// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "VoxKeyKit",
  platforms: [
    .macOS(.v15)
  ],
  products: [
    .library(
      name: "VoxKeyKit",
      targets: ["VoxKeyKit"]
    )
  ],
  targets: [
    .target(
      name: "VoxKeyKit",
      linkerSettings: [
        .linkedLibrary("z")
      ]
    ),
    .testTarget(
      name: "VoxKeyKitTests",
      dependencies: ["VoxKeyKit"]
    ),
  ]
)
