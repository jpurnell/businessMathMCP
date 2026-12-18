# BusinessMathMCP

[![CI](https://github.com/jpurnell/businessMathMCP/actions/workflows/ci.yml/badge.svg)](https://github.com/jpurnell/businessMathMCP/actions/workflows/ci.yml)
[![Swift 6.2+](https://img.shields.io/badge/Swift-6.2+-orange.svg)](https://swift.org)
[![Swift 6 Compliant](https://img.shields.io/badge/Swift%206-Compliant-brightgreen.svg)](https://www.swift.org/blog/announcing-swift-6/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Model Context Protocol (MCP) server for BusinessMath financial calculations.

## Overview

This package provides an MCP server that exposes BusinessMath's comprehensive financial analysis capabilities through the Model Context Protocol. It enables AI assistants and other MCP clients to perform sophisticated financial calculations including:

- Time value of money calculations
- Portfolio optimization
- Options pricing and analysis
- Bond valuation
- Statistical analysis
- Monte Carlo simulations
- And many more financial tools

## Installation

Add this package as a dependency in your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/jpurnell/businessMathMCP.git", from: "1.0.0")
]
```

This server is built on SwiftMCPServer version 9.2.0 or later (with its `KitTransport` trait).

## Quick Start: Claude Code Integration

```bash
# 1. Generate an API key
businessmath-mcp-server --generate-key --name "Claude Code"

# 2. Start the server. --host 0.0.0.0 lets other machines connect; without it the
#    server listens on 127.0.0.1 only.
businessmath-mcp-server --http 8080 --host 0.0.0.0

# 3. Add to Claude Code (on client machine)
claude mcp add --transport http businessmath http://<server-ip>:8080 \
  --header "Authorization: Bearer <your-api-key>"
```

See [ClaudeCodeSetupGuide.md](ClaudeCodeSetupGuide.md) for detailed instructions.

## Usage

### Running the Server

```bash
# Stdio transport (default)
swift run businessmath-mcp-server

# HTTP transport with API key authentication, on this machine only (127.0.0.1)
businessmath-mcp-server --http 8080

# The same, reachable from other machines
businessmath-mcp-server --http 8080 --host 0.0.0.0
```

> **The server listens on `127.0.0.1` unless told otherwise** (SwiftMCPServer 5.0.0). Started
> with `--http 8080` alone it is reachable only from the machine it runs on. To accept
> connections from other machines — a remote client, a container's published port — add
> `--host 0.0.0.0`. Behind a reverse proxy on the same machine, leave it on loopback.

> **TLS key exchange (SwiftMCPServer 9.0.0).** With `--tls-cert`/`--tls-key` the listener offers
> X25519MLKEM768 then secp384r1 only. A client that offers just x25519 and secp256r1 is refused in
> the handshake. A listener without TLS is unaffected.

### Key Management

```bash
businessmath-mcp-server --generate-key --name "My Key"
businessmath-mcp-server --list-keys
businessmath-mcp-server --revoke-key <prefix>
```

### As a Library

```swift
import BusinessMathMCP

// Use BusinessMathMCP tools in your own MCP server
```

## Requirements

- macOS 14.0+ (the MCP SDK's floor; Linux is supported implicitly)
- Swift 6.2+ — `Package.swift` declares `swift-tools-version: 6.2`, and the package
  builds under strict concurrency

## Dependencies

- [BusinessMath](https://github.com/jpurnell/BusinessMath) - Core financial calculation library
- [SwiftMCPServer](https://github.com/jpurnell/SwiftMCPServer) - Transport, authentication, session management. `main.swift` is a single `MCPServer.builder()` chain; no transport or framing code lives here
- [swift-sdk](https://github.com/modelcontextprotocol/swift-sdk) - MCP Swift SDK (fork, 0.11.x — 2025-11-25 spec)
- [swift-numerics](https://github.com/apple/swift-numerics) - Advanced numerical types
- [swift-docc-plugin](https://github.com/apple/swift-docc-plugin) - Documentation

## Contributing

See [CONTRIBUTING.md](.github/CONTRIBUTING.md) for development guidelines and CI/CD information.

## License

See LICENSE file for details.
