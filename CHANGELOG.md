# Release notes

## 0.1.2 — Unreleased

### Fixed

- Refreshing or reconnecting during a confirmed outage keeps the Mac on UPS power until the UPS reports that mains power has returned.
- Missing power status or battery charge no longer appears to macOS as mains power with a full battery.
- The setup assistant waits for local network access and displays new servers as it finds them.
- Monitoring starts even when sharing with macOS is off or unavailable. Adding another UPS leaves the existing power source in place.
- Pausing monitoring clears live readings from the dashboard, menu bar, Shortcuts and squirrelctl.
- Changing the server address or port clears the previous sign-in. Squirrel reports Keychain errors and preserves the existing connection if saving fails.
- Slow or oversized server responses time out or stop at a size limit so monitoring can reconnect.

## 0.1.1 — 20 November 2026

### Improved

- UPS readings and events are preserved when you remove a saved UPS and add the same NUT endpoint again.
- A Reconnect to UPS action is available when a connection fails.

### Fixed

- Settings opens correctly from the menu bar.
- Malformed or out-of-range NUT telemetry is handled safely.

## 0.1.0 — 8 November 2026

### First release

- Monitor network UPS devices through a NUT server and share one with macOS, so the Mac can use its own UPS shutdown settings.
- Find and configure UPS devices with the setup assistant, and view battery charge, runtime, load and power in the menu bar or dashboard.
- Review power history, temperatures and events, and receive optional notifications during power and connection changes.
- Manage multiple UPS devices, configure macOS power schedules, and automate tasks with Shortcuts or squirrelctl.
- Check for updates from within Squirrel.
