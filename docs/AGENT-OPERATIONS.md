# gPTP Studio agent operations

Generated from `racket/support/operations.rkt` — edit the table, not this file.

Entry: `racket cli/main.rkt <command>`. One-shot only: no MCP server, no local API. Every command prints one JSON object; `ok` is the first field to check. Exit codes: 0 success · 1 failure · 2 usage error · 3 not supported on this host. Ethernet MAC addresses never appear in the output; clock identities are kept, as in the desktop engineering report.

| Use case | Command | Permission | Inputs | Output | Exit codes |
|---|---|---|---|---|---|
| `capture-to-file` | `capture` | bus-capture | --interface <iface> [--seconds N] [--output <file>] (BPF fixed: ether proto 0x88f7, PTP only) | {ok, command, interface, seconds, frames, ptpFrames, path, timestampSource, timestampPrecision} | 0 · 3 libpcap missing on this host · 1 interface cannot be opened (permissions, name) · 2 usage |
| `parse-capture` | `parse` | read | <file.pcap|file.pcapng> | {ok, command, summary: {file, format, linktype, frames, ptpFrames, firstTs, lastTs, timestampPrecisions, messageCounts, domains}} | 0 · 1 file missing, unreadable or not pcap/pcapng · 2 usage |
| `engineering-report` | `report` | read | <file.pcap|file.pcapng> [--output <file.json>] | {ok, command, report: {schema_version, app, privacy, accuracy_claim, source, packet_observations, synchronization}} | 0 · 1 file unusable · 2 usage |
| `operation-table` | `operations` | read | none | the table itself as JSON | 0 |
