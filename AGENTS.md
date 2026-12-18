# Design

Read this before changing the macOS listener. Keep socket activation in
launchd and register only the `zed-remote-open` reverse forward with tunneld.
Sharing the host connection avoids duplicate supervisors. Never kill remote
sessions to reclaim a port: they can carry unrelated traffic.
