# VaultKeep Agent Notes

- **Design system:** `design/DESIGN-SYSTEM.md`. Use tokens from `Sources/VaultKeepUI/DesignSystem/`; never hard-code raw colors, corner radii, or animation durations in views.
- **Tests:** Run Swift tests with `sh scripts/test.sh` (works with Command Line Tools without Xcode) and Chrome extension tests with `cd Extensions/Chrome && node --test tests/*.test.js`.
- **Dev bundle:** Build and launch the macOS dev bundle with `sh scripts/dev-bundle.sh <path>/VaultKeep.app`.
