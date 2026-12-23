# gPTP Studio agent operations

Generated from `racket/support/operations.rkt` — edit the table, not this file.

Entry: `gptp-studio-cli <operation> key=value ...` (the desktop package ships the same CLI; `racket cli/main.rkt` runs it from a checkout). One-shot only: no MCP server, no local API. Output is one JSON object on stdout: the result on success, or `{"error":{"code","message","data"}}` on failure. Exit codes: 0 success · 1 the operation failed · 2 the command line was wrong. `--help` lists the operations; `<operation> --help` shows one operation's typed parameters. Ethernet MAC addresses never appear in the output; clock identities are kept, as in the desktop engineering report.

| Operation | Description | Permission | Parameters | Error codes |
|---|---|---|---|---|
| `capture` | Capture PTP frames from a network interface into a pcap file (BPF fixed: ether proto 0x88f7, PTP only; needs libpcap and interface permission) | `sensitive` | `interface`: String, `seconds`: Float64?, `output`: String? | `invalid-seconds` · `capture-unsupported` · `capture-open-failed` · `capture-failed` |
| `parse` | Summarize a pcap or pcapng file: frame count, per-message counts, domains, timestamp precision | `read` | `file`: String | `capture-file-unusable` |
| `report` | Build the capture-only engineering report; optionally also write it to a JSON file | `write` | `file`: String, `output`: String? | `capture-file-unusable` |
