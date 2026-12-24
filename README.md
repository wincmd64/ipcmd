**<b>English</b> | <a href="README.ru.md">Русский</a>**

<img width="2073" height="758" alt="Many computers. One command." src="https://github.com/user-attachments/assets/209b47d7-dce3-4d40-b180-0de003c95286" />

**IP Commander** is an [AHK script](https://github.com/wincmd64/ipcmd/blob/main/ipcmd.ahk) that makes everyday sysadmin work easier. Load a list of computers, narrow it down with a filter and run a [command](#mass-commands) on all of them at once. Results land in a sortable, color-coded table.

Requires Windows 10/11, [AutoHotkey v2](https://www.autohotkey.com/) (or a compiled [.exe](https://github.com/wincmd64/scripts/blob/main/menu/ahk2exe.bat)), admin rights on the target computers and SMB (TCP 445) access to them. No installation: settings are kept in an `.ini` next to the script (created on the first run).

## List

On start, `report.csv` from the script folder is loaded (the name can be changed in the `.ini`), or a file from the command line: `ipcmd.ahk "X:\path\to\office.csv"` (then with an empty filter).

Any CSV with an IP column and/or a name column will do; the column order, extra columns and the delimiter (`;` `,` TAB) don't matter. The `report.csv` export from _ESET PROTECT_ is read as is.

- **IP** — the header contains the word `IP` (`IP address`, `IP-адреса`).
- **Name** — the header contains `FQDN`, or is exactly `Name`, `Computer`, `Computer name`, `Host`, `Hostname`, `DNS name`, `Имя`, `Компьютер`, `Имя компьютера`.

IP present — it is used. Name only — the ping finds the IP via DNS (no record — "no DNS"). IP only — the name comes from the ping (NetBIOS).

## Filter

Part of a name or IP; `*` — any characters, comma — OR (`pc*, 10.0.5.`). Everything works only with the visible rows. The drop-down keeps the last 5 filters (Del removes the highlighted one).

## Ping

**Ping** button, F5 or Enter in the filter: green — replied, red — no reply (**Mass Result** shows online / offline, so it can be sorted). The ones that reply are asked for their real name (NetBIOS). A **blue** row means another computer answers on that IP (its name is in brackets), so the IP in the list is stale.

## Mass commands

The **Mass get** menu collects information, **Mass commands** has Run command, Copy, Delete and Send message. If several rows are selected, the commands (and Ping) work only on them. All of them start with a ping, each IP is processed once, the result goes to the **Mass Result** column (its header shows the finish time). Esc stops. Your own computer (marked "this PC") is skipped.

| Command | What it does | How |
|---|---|---|
| Get logged-on user | Who is logged on (console / RDP), whether it is locked now (Win+L) and when they last typed the password: logon or unlock | `query user` and the Security log via PsExec |
| Get Office logged-on | Office accounts (e-mail) of the users logged on now | PowerShell via PsExec |
| Get free space | Free space on C: | `\\host\C$` |
| Get uptime | Time since the last restart (Fast Startup aware) | PowerShell via PsExec |
| Get build | Windows version, bitness and build (`Win11 x64 25H2 26200.7462`), "reboot pending" — an update waits for a restart | PowerShell via PsExec |
| Get tasks | Tasks in the root of the Task Scheduler library (not the Microsoft folder): count and names | `\\host\C$` |
| Get MAC address | MAC of the network adapter the computer answers on this IP with | NetBIOS answer to the ping |
| Check path | Whether a folder, a file or a mask (`C:\Folder\*.cer`) exists | `\\host\C$` |
| Copy | A folder, its content, a file or a mask — to a folder on each computer | robocopy |
| Delete | A folder's content, the folder itself, a file or a mask; optionally only older than N days. Has a test run, system folders are protected | PowerShell over `\\host\C$` |
| Run command | Any `cmd` command on each computer as SYSTEM (e.g. `start /wait \\server\share\setup.exe /S`); the result is the exit code, 5 minute timeout | PsExec |
| Send message | A message to all users of the computer, shown for 6 hours | `msg.exe` via PsExec |

## Right-click menu

- **Open C$** (or Enter) — in Total Commander if it is running, else in Explorer.
- **Installed programs** — the installed programs: name and version (via PsExec).
- **Check WU** — Windows Update / WSUS settings and the latest updates (via PsExec).
- **Your own commands** from the `[CustomMenu]` section of the `.ini`, [PingInfoView](https://www.nirsoft.net/utils/multiple_ping_tool.html) style:

```ini
[CustomMenu]
Caption0=RDP
Command0=mstsc.exe /v:%HostName%
Caption1=Run CMD
Command1=cmd.exe /k %PsExec% -s \\%HostName% cmd
```

Placeholders: `%HostName%`, `%IP%`, `%PsExec%`. `Caption=-` — a separator.

## PsExec

Commands that use [PsExec](https://learn.microsoft.com/sysinternals/downloads/psexec) have a dot in the menu: **blue** — found, **red** — not found. It is looked for next to the script and in `%PATH%`; if missing, you are offered to download it. It runs as SYSTEM (`-s`) with its own service name (`-r IPCmdSvr`).

## Account

To work in a **workgroup**: **Account → Other user...** and enter the login and password of a local administrator that is the same on all computers (`admin` = `<IP>\admin`). The password is kept only while the program runs.

Each target computer needs:

1. The **Private** network profile.
2. "File and Printer Sharing" enabled in the firewall.
3. `LocalAccountTokenFilterPolicy = 1` — otherwise a local admin gets reduced rights over the network.

The [ipcmd-target.ps1](https://github.com/wincmd64/ipcmd/blob/main/ipcmd-target.ps1) script does all of this (and, optionally, creates a separate hidden `IPadmin` account) — run it on the target computer.

In a domain, as a domain admin, nothing needs to be set up (**Current user**); with a separate admin account — **Other user**, `CORP\adm_name`.

## Keys and mouse

| | |
|---|---|
| F5 / Enter in the filter | Ping |
| F6 | Go to the filter |
| Double click | Copy the cell |
| Right click on the headers | Fit the column widths |
| Esc | Stop the command |
