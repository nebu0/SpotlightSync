# SpotlightSync

[![Latest release](https://img.shields.io/github/v/release/nebu0/SpotlightSync)](https://github.com/nebu0/SpotlightSync/releases/latest)
[![License](https://img.shields.io/github/license/nebu0/SpotlightSync)](LICENSE)

Windows Spotlight stuck on the same wallpaper, or lock screen pictures no longer changing (for example
after running Win11Debloat)? SpotlightSync puts a new Spotlight photo on your lock screen and your
desktop every day, from the same Microsoft feeds Windows uses.

Windows 10 (1809 or later) and Windows 11. No administrator rights.

## Install

Open PowerShell and paste:

```powershell
irm https://github.com/nebu0/SpotlightSync/releases/latest/download/install.ps1 | iex
```

Today's photos are applied right away, then a new one comes every day. The command runs
[install.ps1](install.ps1), which downloads `SpotlightSync.zip` from the latest release and installs it.

<details>
<summary>Install without the command</summary>

Download `SpotlightSync.zip` from [Releases](https://github.com/nebu0/SpotlightSync/releases/latest),
extract it and double-click `Install.cmd`. Windows may warn that the file is not signed.

</details>

## Usage

| Command | Effect |
|---|---|
| `spotlight next` | New photo now, on both screens |
| `spotlight next --surface desktop` | New photo on the desktop only (`--surface lock` for the lock screen) |
| `spotlight status` | Mode and current photos. If a screen stops changing, it says why (group policy, energy saver, a picture you chose in Settings) |
| `spotlight mode respect` | Keep a picture you pick in Settings until you run `spotlight next`, instead of until the next day |
| `spotlight update` | Install the latest release now |
| `spotlight help` | All commands |

Photos are saved in `Pictures\Spotlight`. The [user guide](https://nebu0.github.io/SpotlightSync/guide.html)
has the details; `spotlight guide` opens it offline.

## What it changes on your PC

- Copies itself to `%LOCALAPPDATA%\SpotlightSync`
- Adds the `spotlight` command to your user `PATH`
- Creates a scheduled task that runs at sign-in, at unlock and at 00:05

It contacts the Microsoft servers Windows Spotlight uses, with the same information Windows sends,
and once a week github.com to look for a new release. Turn updates off with `spotlight update manual`.

## Uninstall

To remove the scheduled task and the command:

```powershell
spotlight uninstall
```

To also delete `%LOCALAPPDATA%\SpotlightSync` with its settings, state and log:

```powershell
spotlight uninstall --purge
```

Either way, photos stay in `Pictures\Spotlight`.

## License

[MIT](LICENSE). Not affiliated with Microsoft. Windows and Windows Spotlight are trademarks of Microsoft.
