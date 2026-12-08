<p align="center">
  <img src="docs/images/app-icon.png" width="128" alt="Slurm Monitor icon">
</p>

<h1 align="center">Slurm Monitor</h1>

<p align="center">
  Monitor Slurm jobs across your Compute Canada / Digital Research Alliance
  clusters from macOS or Ubuntu Desktop.
</p>

---

## Usage

See the [Slurm Monitor Usage Guide](docs/usage.md) for installation, first-time setup,
module instructions, and troubleshooting.

## Development

```bash
swift build                     # debug build
./scripts/build-app.sh          # release .app bundle in build/
swift scripts/make-icon.swift   # regenerate Resources/AppIcon.icns
```

Tests use Swift Testing. With full Xcode, run `swift test`. With only the Command Line Tools:

```bash
swift test --enable-swift-testing --disable-xctest \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
```

Project layout:

- `Sources/SlurmMonitorCore`: models, Slurm parsing, SSH config/ControlPath resolution, transports, refresh logic, login session (UI-free, unit-tested)
- `Sources/CPTYHelper`: small C helper that spawns `ssh` with a controlling terminal
- `Sources/SlurmMonitorApp`: macOS SwiftUI menu-bar app and Ubuntu GTK dashboard
- `docs/superpowers/`: design spec and implementation plan

### Releasing

Push a version tag to run both platform builds. The release workflow publishes
the macOS `.dmg`, Ubuntu amd64 `.deb` and their shared `SHA256SUMS.txt`
after both builds pass. Debian orders a prerelease such as `0.2.0~beta.1-1`
before its final version `0.2.0-1`. See [the release workflow](.github/workflows/release.yml).

```bash
git tag v0.1.0 && git push origin v0.1.0     # tags with a hyphen (v0.2.0-beta.1) become pre-releases
```

## Roadmap

- **Robot (automation) node connections:** MFA-free access via Alliance automation nodes, using a restricted CCDB key tied to a fixed source IP. The settings and UI already reserve a slot for it.
- Developer ID signing and notarization, so downloads open without the quarantine step.
