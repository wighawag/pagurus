# 9. MIT

Status: accepted (2026-12-15, the human: "make the tool MIT")

## Decision

The whole repository is MIT: the CLI, the runtime, the module SDK, the JS client and the first-party modules. The runtime and modules are compiled into every app pagurus builds, so a copyleft license there would bind every such app; MIT lets closed-source apps use it.

The evm-chain module's Rust node comes from conquest spike 11 (`conquest-bootstrap-spikes`, branch `spike/native-app`, `spikes/11-native-app/node`, AGPL-3.0-only there), written for the same author, who relicenses this copy as MIT here.
