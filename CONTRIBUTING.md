# Contributing

## Development setup

- macOS 14.0 or later on Apple Silicon (`arm64`)
- Swift 6.0+ toolchain (Xcode or macOS Command Line Tools)
- Local `jj` preferred for version control

## Required checks

Run all unit tests, integration tests, bundle verification, and local size checks before submitting changes:

```sh
make check
```

To record a new local binary size baseline after intentional feature changes:

```sh
make record-size && make check
```

## Changes and review

- Keep zero third-party dependencies, zero `UserDefaults` writes, strict XDG directories, and zero symbolic links.
- Keep hand-written `.swift` files at 1,000 lines or fewer.
- Keep `README.md` and `README.zh-CN.md` synchronized 1:1, and maintain 1:1 key parity between `en.lproj/Localizable.strings` and `zh-Hans.lproj/Localizable.strings`.
- All contributions are licensed under [MITNC-1.0](LICENSE) (MIT + NO CLAUDE). Pull requests authored or assisted by Anthropic or Claude tools, or adding `CLAUDE.md` / `.claude*` / `.mcp.json`, are rejected by CI.
