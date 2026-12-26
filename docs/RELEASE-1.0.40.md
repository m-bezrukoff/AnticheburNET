# AnticheburNET 1.0.40

- Updates the optional Xray package to [26.12.22](https://github.com/XTLS/Xray-core/releases/tag/v26.12.22). Update the backend and the native Xray package together through Components.
- Imports both flat and legacy VLESS and SOCKS subscriptions. Native profiles translate single-endpoint VLESS, VMess, SOCKS, HTTP, Trojan and Shadowsocks configurations on a working copy, preserving the original settings for rollback.
- Migrates legacy Multiplex and Freedom firewall settings. Ambiguous accounts and incompatible UDP policies are reported instead of silently changing the traffic path.
- Fixes validation of temporary JSON files and restarts native profiles when the installed core changes. Unchanged profiles keep their process on subsequent applies.
- Rebuilds sing-box extended 1.14.3-r10 and AmneziaWG 3.1.20260828-r6 with Go 1.26.12. The sing-box build also updates golang.org/x/net to v0.64.0 for HTTP and IDNA security fixes.

See the [migration guide and compatibility tests](https://github.com/m-bezrukoff/AnticheburNET/blob/1.0.40/docs/XRAY-26.12.22-COMPATIBILITY.md) for limitations and test coverage.
