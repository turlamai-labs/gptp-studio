# gPTP Studio user guide

**English** · [简体中文](USER-GUIDE.zh-CN.md)

Inspect and debug gPTP / IEEE 802.1AS behavior on a Linux workstation.

## Availability

Engineering preview. An official professional edition is planned, but no purchase or hardware-accuracy guarantee is offered here.

## Platforms and installation

Linux only, with x64 and arm64 release assets. Windows and macOS are not product targets. Physical capture and PHC work require compatible hardware and appropriate privileges.

Download from the [product page](https://gptp-studio.jrtx.site/), which serves the files through `dl.jrtx.site`, or from [official Releases](https://github.com/turlamai-labs/gptp-studio/releases) when that host is unreachable; select an explicitly listed OS/architecture asset, read its release notes and check supplied checksums. An absent asset/platform is not a delivery promise. Preview builds may lack publisher signing or notarization; do not disable system-wide security protections to install them.

## Your first successful session

1. Start with the deterministic simulator and confirm the GTK window shows the sample clock/session.
2. Review the real-engine setup and hardware qualification before choosing a NIC or enabling capture.
3. Keep the interface, driver, clock source, tool version and capture settings with every result so another engineer can reproduce it.

## Command line (no desktop window)

The same engine answers one-shot commands through `racket cli/main.rkt` on a source checkout. Every command prints one JSON object with sorted keys; check `ok` first. Exit codes: 0 success · 1 failure · 2 usage error · 3 not supported on this host.

```bash
racket cli/main.rkt capture --interface eth0 --seconds 10 --output gptp.pcap  # PTP frames to a pcap file (needs libpcap + interface permission)
racket cli/main.rkt parse gptp.pcap          # frame count, per-message counts, domains, timestamp precision
racket cli/main.rkt report gptp.pcap         # capture-only engineering report JSON
racket cli/main.rkt operations               # the agent operation table
```

Ethernet MAC addresses never appear in the output; clock identities are kept, as in the desktop engineering report. The full table is in [Agent operations](AGENT-OPERATIONS.md).

## Data, backup and recovery

Preserve original capture/session inputs and exports separately from application binaries. Stop capture before copying active files. Packet captures and diagnostics can disclose MAC/IP addresses, topology and equipment identifiers; use synthetic samples for public reports.

## Network, keys and privacy

Capture interacts with the selected network interface. Update/download operations use external services. Do not grant capture or clock-control privileges merely to view a simulation.

## Known limits

Simulator/CI evidence does not qualify a NIC, hardware timestamps, linuxptp interoperability or timing accuracy. Raw capture export and Wireshark replay are free from 0.4.0; engineering reports remain gated. Older builds retain their own behavior.

## Updates and removal

Back up data and read the destination release notes first. An in-app update check does not necessarily install an update for your channel; follow the manual for portable, installer and source paths. Never bypass a failed signature check or replace the program with an untrusted artifact. On failure, preserve data and the error, then recover with a trusted release. Removing the program does not necessarily erase its separate data directory; verify your backup before deleting personal data.

Portable tarball updates recognize the current Rivet directory layout as well as older `bin/` installations. An incomplete or ambiguous payload is rejected before changing the current installation or its previous backup. A successful layout check alone does not prove that the restarted application is healthy.

## Get help

Report problems in [GitHub Issues](https://github.com/turlamai-labs/gptp-studio/issues), in English or Chinese. Include the version, OS/architecture, installation channel, steps, expected result and actual result. Reproduce with synthetic input first; do not attach keys, credentials, databases, private source documents or complete logs. Public support has no guaranteed response time.

## Further reading

- [Real-engine setup](../docs/linux-real-engine-setup.md)
- [Hardware qualification](../docs/hardware-qualification.md)
- [Diagnostics](../docs/support-doctor.md)
- [Update contract](../docs/update-contract.md)
- [Project overview and development](../README.md)
- [Current licence](../LICENSE)
