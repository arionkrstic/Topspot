# Topspot · start here

Read and follow [AGENTS.md](AGENTS.md) in full before making changes. Read [current claims](agents/BOARD.md), [recent work](agents/WORKLOG.md), [map](agents/MAP.md), the [live checklist](README.md) and [execution plan](ROADMAP.md). Use [design](docs/DESIGN.md), [upstream review](docs/UPSTREAM.md) and [trial protocol](evidence/README.md) before coding.

Claim first. Update README progress and the board and append a structured engineering record for every work commit, including failed and blocked work. Enable the hook and run the checks in AGENTS.md. Keep sensitive information out of this public fork.

BLE control is mandatory for every mode. Peer Wi-Fi targeting AWDL is the default data link; BLE forwarding is the fallback and low-demand path. USB is selected, not automatic. Never use Personal Hotspot. Inherited Passthrough instructions do not override Topspot policy.
