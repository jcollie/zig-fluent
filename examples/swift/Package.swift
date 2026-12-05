// swift-tools-version:5.9
// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

import PackageDescription

// The header and the library are not baked in anywhere: `Makefile` passes
// `-Xcc -I<prefix>/include` and hands the linker the archive by path, so the
// same package builds against this repository's `zig-out` or against an
// installed copy without being edited.
var targets: [Target] = [
	// A C library SwiftPM does not build: the module map next door is all
	// Swift needs in order to import `fluent.h` as a module.
	.systemLibrary(name: "CFluent", path: "Sources/CFluent"),

	// The wrapper, which is the part worth reading. It is also what the tests
	// exercise, which is why it is a library rather than being folded into
	// the app.
	.target(name: "FluentKit", dependencies: ["CFluent"]),

	.testTarget(name: "FluentKitTests", dependencies: ["FluentKit"]),
]

// The application is SwiftUI, which only macOS has. The wrapper and its tests
// are plain Swift and Foundation, so everywhere else the package is those
// alone, and `swift test` runs on Linux too -- which is how a change to the
// wrapper gets checked on the same runners as everything else.
#if os(macOS)
targets.append(.executableTarget(name: "Greeting", dependencies: ["FluentKit"]))
#endif

let package = Package(
	name: "Greeting",
	platforms: [.macOS(.v14)],
	targets: targets
)
