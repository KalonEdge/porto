# Changelog

What changed in each version of Porto. The section for a version is what
Settings → About shows before that update is installed, and the text of its
GitHub release (`scripts/update-notes.py`). Write for the person using Porto:
a `###` heading or two, and one `- ` line per change.

## 1.2.0

### New
- Stop servers that macOS services keep restarting, such as LaunchAgents and Homebrew services
- Choose to stop a service until you next log in, or keep it from starting at login
- Start again any service Porto stopped, from Settings → Ports & processes

### Improved
- Porto confirms a port stays free before it reports a server as stopped
- Autopilot and Clean up leave servers that restart automatically alone

## 1.1.0

### New
- Porto updates itself with its own small updater, so the app is lighter
- See what's new in Settings → About before you install an update
- Skip a version you don't want; Porto offers the next one as usual

### Improved
- A download that is interrupted picks up where it stopped
- Every update is checked against Porto's Developer ID before and after it is unpacked
- An update goes in with one atomic swap, so Porto always opens, even if the Mac loses power mid-update

## 1.0.0

- First release: every dev server on your Mac, in the menu bar
