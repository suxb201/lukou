# Contributing to Lukou

Thank you for your interest in contributing to **Lukou**.

## Development Requirements

- macOS 14.0+ (Sonoma or newer)
- Full Xcode installed at `/Applications/Xcode.app`
- Node.js 18+ (for extension tests and diagnostic tooling)

## Local Workflow

```bash
# 1. Run all unit tests (Swift LukouKit + Node.js browser extension)
./scripts/test.sh

# 2. Build the release macOS app bundle (build/Lukou.app)
./scripts/build-macos-app.sh

# 3. Verify installation health
./scripts/doctor.sh
```

## Engineering Guidelines

- **Respect the boundaries**: Never add features that mutate macOS system proxy, DNS, routing tables, or require root/TUN privileges.
- **Keep `LukouKit` clean**: Business logic, parsing, routing, and core drivers belong in `macos/Sources/LukouKit/`; keep SwiftUI views thin.
- **Neutral & unopinionated defaults**: Keep default groups and rules minimal and neutral (local/private CIDRs + `FINAL,DIRECT` + a single default group). Never hardcode third-party website lists or personal routing presets.
- **Zero personal data**: Use RFC 2606 (`example.com`, `example.org`, `example.net`) and RFC 5737 (`198.51.100.0/24`) placeholders in tests and docs. Never commit real server IPs, proxy URIs, passwords, or personal browsing domains.
- **Tests required**: Every bug fix or feature in `LukouKit` or `browser-extension/` should include regression tests in `macos/Tests/LukouKitTests/` or `scripts/test-extension.mjs`.

## Pull Requests

1. Keep PRs focused and well-scoped.
2. Ensure `./scripts/test.sh` and `./scripts/build-macos-app.sh` pass cleanly.
3. Describe the problem, root cause, and verification steps in the PR description.
