# Changelog

## 4.2.1

- `spotlight update` shows "Up to date" with a green check, and "Updated to" is green.
- `spotlight mode` and `spotlight update` show the current setting in cyan, like the link to what's new.
- In `spotlight help`, the commands, options and examples you type are in cyan; headings have no color.

## 4.2.0

First public release.

- One-line install: `irm https://github.com/nebu0/SpotlightSync/releases/latest/download/install.ps1 | iex`
- Automatic updates: once a week, a newer release is installed in the background. `spotlight update`
  installs it now; `spotlight update manual` turns automatic updates off.
- The `enforce` mode is now `daily`: a picture picked in Settings stays until the next day's photo,
  instead of being replaced at the next sign-in or unlock. `spotlight status` shows it on that screen.
- `spotlight status` shows the update setting and the last check.
- Upgrades copy the new files to a staging folder first, so a failed upgrade leaves the installed version intact.
- Success and failure marks use text symbols, so they render in the terminal's own font and color.
- Definitive HTTP errors such as 404 are no longer retried, and network errors read as the server's message.
- The guide follows the Windows 11 design system (Fluent 2), with a copy button on each command.
