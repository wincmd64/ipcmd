#Requires AutoHotkey v2.0
#SingleInstance Force
#NoTrayIcon

; IP Commander - ping and mass admin commands for computers from a CSV list
; (an ESET PROTECT computer report as is, or any CSV with an IP column).
; https://github.com/wincmd64/ipcmd

; ---------- CONFIGURATION ----------
; Settings file: same name as the script / exe, next to it (created on the first start).
; [Settings]   CsvFile = the default list (relative to the script folder or a full path);
;              the filter, its history and the Copy / Delete fields are saved on exit.
; [CustomMenu] right-click commands, PingInfoView style (see INI_CUSTOM_DEFAULT).
SplitPath(A_ScriptFullPath, , , , &scriptBase)
INI_FILE     := A_ScriptDir "\" scriptBase ".ini"
INI_CUSTOM_DEFAULT := '
(
[CustomMenu]
; Right-click menu commands, shown after Open C$ and Check WU.
; CaptionN / CommandN, N = 0, 1, 2...; Caption - (minus) = separator.
; The command is started as written, after the placeholders are filled in:
;   %HostName% - computer name (the real one for blue rows)
;   %IP%       - IP address
;   %PsExec%   - full path to PsExec64.exe + -accepteula -nobanner -r IPCmdSvr
;                (if PsExec64.exe is not found, offers to download it)
; Note: Windows strips quotes that enclose the WHOLE value.
Caption0=RDP
Command0=mstsc.exe /v:%HostName%
Caption1=Computer Management
Command1=cmd.exe /c "compmgmt.msc /computer:%HostName%"
Caption2=Edit hosts
Command2=cmd.exe /c where /q edit.exe && edit.exe "\\%HostName%\C$\Windows\System32\drivers\etc\hosts" || notepad.exe "\\%HostName%\C$\Windows\System32\drivers\etc\hosts"
Caption3=Run CMD
Command3=cmd.exe /k %PsExec% -s \\%HostName% cmd
)'
firstRun := !FileExist(INI_FILE)        ; shows the disclaimer once, see after g.Show
if firstRun                             ; UTF-16 file, so IniWrite keeps any characters
    FileAppend("[Settings]`r`n; CsvFile: relative to the script folder or a full path`r`n"
        . "CsvFile=report.csv`r`n`r`n" StrReplace(INI_CUSTOM_DEFAULT, "`n", "`r`n") "`r`n"
        , INI_FILE, "UTF-16")
CSV_DEFAULT  := FullPath(IniRead(INI_FILE, "Settings", "CsvFile", "report.csv"))
PING_TIMEOUT := 1000        ; ms to wait for a ping reply
PORT_TIMEOUT := 1000        ; ms to wait for TCP 445 before any work on a computer
NB_WAIT      := 1000        ; ms to wait for NetBIOS name answers after the last request
MAX_PARALLEL := 64          ; ping processes running at the same time
WORK_PARALLEL := 16         ; mass command processes running at the same time
WORK_TIMEOUT := 300000      ; ms: a mass command process still running after that is stopped
COLOR_OK     := 0xC8F0C8    ; pale green (COLORREF is 0xBBGGRR)
COLOR_FAIL   := 0xCDCDFA    ; pale red
COLOR_OTHER  := 0xC04000    ; text color of rows where another computer answered (blue)
PSEXEC_EXE   := A_Is64bitOS ? "PsExec64.exe" : "PsExec.exe"   ; PsExec64 runs only on 64-bit Windows
PSEXEC_SVC   := "IPCmdSvr"      ; own PsExec service name on the remote side (-r), so a
                                ; PSEXESVC left there by another PsExec version does not conflict

; Custom right-click commands from [CustomMenu] of the ini: [caption, command] / ["-"]
CUSTOM_COMMANDS := LoadCustomCommands()

; ---------- STATE ----------
hosts    := []              ; array of {fqdn, ip}
shown    := []              ; hosts currently in the list, row N = shown[N]
state    := Map()           ; ip -> true (green) / false (red)
resMap   := Map()           ; ip -> text of the "Mass Result" column
nbName   := Map()           ; ip -> real computer name (NetBIOS, max 15 chars, upper case)
nbMac    := Map()           ; ip -> MAC of the adapter that answered (from the same NetBIOS answer)
fullName := Map()           ; first 15 chars of a short name -> full short name from the CSV
csvPath  := ""
job      := 0               ; current ping/free job object, 0 when idle
lastMode := "ping"          ; mode of the last job, decides the wording of the status line
; Copy / Delete dialog fields: from the ini, saved back on exit
copySrc  := IniRead(INI_FILE, "Settings", "CopySrc", "")
copyDst  := IniRead(INI_FILE, "Settings", "CopyDst", "")
copySelf := IniRead(INI_FILE, "Settings", "CopySelf", "0") = "1"   ; copy the folder itself
delHist  := LoadHistory("DeletePath")        ; last 5 Delete paths, newest first
delPath  := delHist.Length ? delHist[1] : ""
delOlder := IniRead(INI_FILE, "Settings", "DeleteOlder", "0") = "1"     ; only files older than delDays
delDays  := Integer(IniRead(INI_FILE, "Settings", "DeleteDays", "3"))
delRec   := IniRead(INI_FILE, "Settings", "DeleteSubfolders", "1") = "1" ; ... also in subfolders
delSelf  := IniRead(INI_FILE, "Settings", "DeleteFolderItself", "0") = "1"  ; else only its content
delTest  := IniRead(INI_FILE, "Settings", "DeleteTestRun", "0") = "1"      ; only count, delete nothing
chkHist  := LoadHistory("CheckPath")         ; last 5 Check path / Execute, newest first
chkPath  := chkHist.Length ? chkHist[1] : ""
msgText  := StrReplace(IniRead(INI_FILE, "Settings", "MessageText", ""), "\n", "`n")   ; "\n" = new line
runHist  := LoadHistory("RunCommand")
runCmd   := runHist.Length ? runHist[1] : ""
psexecPath := ""            ; PsExec path, set by EnsurePsExec
; Last 5 filters (drop-down list of the filter field), newest first
filterHist := []
Loop 5
    if (v := IniRead(INI_FILE, "Settings", "Filter" A_Index, "")) != ""
        filterHist.Push(v)
COLS     := ["Name", "IP", "Mass Result"]
sortCol  := 0               ; 0 = CSV order
sortDesc := false
lastTime := 0               ; duration (ms) of the last mass command, 0 for Ping
altUser  := ""              ; Account > Other user: login ("" = the current user)
altPass   := ""              ; ... and password; both only in memory, never saved
altConns  := Map()           ; IPs with an open \\ip\IPC$ connection made with these credentials
massTime := ""              ; "09:40:52" - when the last mass command finished (column header)
progWins := Map()           ; Installed programs windows: hwnd -> their ListView (Ctrl+A / Ctrl+C)
colsFitted := false         ; true after "Size ... to fit": window resize keeps column widths

; Mass commands: what each one does on a computer (after the ping, the TCP 445 check and
; the Other user logon). direct: (ip, &txt) -> ok, right here; run: (ip) -> handle of a
; hidden process, then result: (exitCode, ip, &txt) -> ok; psexec: needs PsExec.
CMDS := Map(
    "ping",    {},
    "mac",     {},          ; no work step: the MAC comes with the NetBIOS answer to the ping
    "free",    {direct: FreeAt},
    "check",   {direct: CheckPathAt},
    "tasks",   {direct: TasksAt},
    "copy",    {run: RunCopy,    result: CopyResult},
    "delete",  {run: RunDelete,  result: DeleteResult},
    "user",    {run: RunUser,    result: UserResult,    psexec: true},
    "office",  {run: RunOffice,  result: OfficeResult,  psexec: true},
    "uptime",  {run: RunUptime,  result: UptimeResult,  psexec: true},
    "build",   {run: RunBuild,   result: BuildResult,   psexec: true},
    "message", {run: RunMessage, result: MessageResult, psexec: true},
    "run",     {run: RunCommand, result: CommandResult, psexec: true})

; ---------- GUI ----------
g := Gui("+Resize +MinSize520x300", "IP Commander")
g.SetFont("s10", "Segoe UI")

; Filter field with a drop-down list of the last filters
edFilter := g.Add("ComboBox", "x10 y10 w510", filterHist)
; Ping button right of the filter, same height as the combo box
edFilter.GetPos(, , , &fh)
btnPing := g.Add("Button", "x+10 yp-1 w80 h" (fh + 2), "Ping")
btnPing.OnEvent("Click", (*) => StartJob("ping"))
; Cue banner (placeholder text) - CB_SETCUEBANNER
SendMessage(0x1703, 0, StrPtr("Filter: part of name or IP, * = wildcard, comma = OR"), edFilter)
; Small delay so the list is not rebuilt on every keystroke while typing fast
edFilter.OnEvent("Change", (*) => SetTimer(ApplyFilter, -150))

prog := g.Add("Progress", "x10 y+6 w600 h14")

; NoSort: built-in sorting is off, we sort ourselves (correct IP order, sort survives filtering)
lv := g.Add("ListView", "x10 y+6 w600 h400 Grid NoSort", COLS)
lv.ModifyCol(2, 130)
lv.ModifyCol(3, "110 Right")
lv.OnNotify(-12, LV_CustomDraw)   ; NM_CUSTOMDRAW -> row colors
lv.OnNotify(-3, LV_DblClick)      ; NM_DBLCLK -> copy the clicked cell
lv.OnEvent("ColClick", LV_ColClick)
lv.OnEvent("ContextMenu", LV_ContextMenu)
lv.OnEvent("ItemSelect", (*) => SetTimer(UpdateStatus, -50))   ; once after a whole selection
g.OnEvent("ContextMenu", (*) => HeaderMenu())      ; right click on the column headers
SetHeaderBold(lv)

; Classic menu bar: File submenu, the other top-level items act as commands
fm := Menu()
fm.Add("&Open`tCtrl+O", (*) => OpenCsv())
fm.Add("&Refresh`tCtrl+R", (*) => ReloadCsv())
fm.Add("&Export...", (*) => ExportRtf())
fm.Add()
fm.Add("E&xit", (*) => ExitApp())
; Mass get / Mass commands work on all VISIBLE rows; the result goes to "Mass Result"
mg := Menu()
mg.Add("Get &logged-on user", (*) => StartJob("user"))
mg.Add("Get &Office logged-on", (*) => StartJob("office"))
mg.Add("Get &free space", (*) => StartJob("free"))
mg.Add("Get &uptime", (*) => StartJob("uptime"))
mg.Add("Get &build", (*) => StartJob("build"))
mg.Add("Get &tasks", (*) => StartJob("tasks"))
mg.Add("Get &MAC address", (*) => StartJob("mac"))
mg.Add("Check &path...", (*) => CheckPathDialog())
cmm := Menu()
cmm.Add("&Execute...", (*) => CommandDialog())
cmm.Add("&Copy...", (*) => CopyDialog())
cmm.Add("&Delete...", (*) => DeleteDialog())
cmm.Add("Send &message...", (*) => MessageDialog())
; Account: the current user (default on every start) or another login / password
am := Menu()
am.Add("&Current user", (*) => SetCurrentUser())
am.Add("&Other user...", (*) => OtherUserDialog())
am.Check("&Current user")
mb := MenuBar()
; Selection: copy the selected rows, whole or one column (one value per line);
; the items are gray while nothing is selected (see MenuPopup)
cpm := Menu()
cpm.Add("Copy &line(s)`tCtrl+C", (*) => CopySelected())
cpm.Add()
cpm.Add("Copy &name", (*) => CopySelected(1))
cpm.Add("Copy &IP", (*) => CopySelected(2))
cpm.Add("Copy &Mass Result", (*) => CopySelected(3))
mb.Add("&File", fm)
mb.Add("&Selection", cpm)
mb.Add("&Account", am)
mb.Add("Mass &get", mg)
mb.Add("&Mass commands", cmm)
mb.Add("&Help", (*) => Run("https://github.com/wincmd64/ipcmd"))
g.MenuBar := mb
MenuRightJustify(mb, 6)                 ; "Help" goes to the right edge

; Status bar parts: rows shown | ping/free result | other host
sb := g.Add("StatusBar")
sb.SetParts(230, 280, 110)
g.OnEvent("Size", Gui_Size)
g.OnEvent("Close", (*) => ExitApp())
OnExit(SaveSettings)
OnExit((*) => AltDisconnectAll())

DllCall("ws2_32\WSAStartup", "ushort", 0x0202, "ptr", Buffer(512, 0))   ; Winsock: 445 check, NetBIOS

; Command line: ipcmd.ahk "D:\lists\office.csv" - that list instead of the default one
; (a relative path counts from the current folder of the command line)
argCsv := ""
if A_Args.Length {
    DllCall("GetFullPathNameW", "str", A_Args[1], "uint", 1024, "ptr", buf := Buffer(2048), "ptr", 0)
    argCsv := StrGet(buf)
    if (err := LoadCsv(argCsv)) != "" {
        g.Title := "Cannot load " argCsv ", use Open..."
        MsgBox("Cannot load " argCsv "`n`n" err, "IP Commander", "Icon!")
    }
} else if (err := LoadCsv(CSV_DEFAULT)) != "" {
    g.Title := "Default file " (err = "file not found" ? "not found" : "cannot be read") ", use Open..."
    if err != "file not found"
        MsgBox("Cannot load " CSV_DEFAULT "`n`n" err, "IP Commander", "Icon!")
}
SetButtons()
MarkPsExecItems()
OnMessage(0x117, MenuPopup)             ; WM_INITMENUPOPUP: a menu is about to open
if argCsv = ""                          ; the filter of the last session fits only its own list
    edFilter.Text := IniRead(INI_FILE, "Settings", "Filter", "")
ApplyFilter()
g.Show("w700 h600")
if firstRun
    MsgBox("IP Commander runs commands on many computers at once.`n`n"
        . "You alone are responsible for what you run with it: check the command and the list "
        . "of computers before you press OK. Use it at your own risk.`n`n"
        . "This message will not be shown again.", "IP Commander", "Icon! Owner" g.Hwnd)
edFilter.Focus()
return

; ---------- HOTKEYS (window active) ----------
#HotIf WinActive("ahk_id " g.Hwnd)
F5::StartJob("ping")
F6::FocusFilter()
^r::ReloadCsv()
Esc::CancelJob()
^o::OpenCsv()
#HotIf

; ---------- HOTKEYS (filter has focus): Enter = Ping ----------
#HotIf WinActive("ahk_id " g.Hwnd) && FilterFocused()
Enter::StartJob("ping")
NumpadEnter::StartJob("ping")
#HotIf

; ---------- HOTKEYS (filter drop-down list is open): Del removes the highlighted entry ----------
#HotIf WinActive("ahk_id " g.Hwnd) && SendMessage(0x157, 0, 0, edFilter)   ; CB_GETDROPPEDSTATE
Del::DeleteFilterHistoryItem()
#HotIf

; ---------- HOTKEYS (Installed programs window, its list has focus) ----------
#HotIf ProgList()
^a::ProgList().Modify(0, "Select")
^c::CopyProgs(ProgList())
#HotIf

; ---------- HOTKEYS (only when the list has focus) ----------
#HotIf WinActive("ahk_id " g.Hwnd) && ControlGetFocus("A") = lv.Hwnd
^c::CopySelected()
^a::lv.Modify(0, "Select")
Enter::RowDefaultAction()
NumpadEnter::RowDefaultAction()
#HotIf

; ===== CSV =====
; Reads the CSV and finds the needed columns by header names, so column order does not matter.
; Returns an error text, or "" on success. On error the currently loaded data is kept.
LoadCsv(path) {
    global hosts, csvPath, fullName
    if !FileExist(path)
        return "file not found"
    lines := StrSplit(Trim(FileRead(path, "UTF-8"), "`r`n"), "`n", "`r")
    if !lines.Length || lines[1] = ""
        return "file is empty"
    hdr := lines[1]

    ; Delimiter = the most frequent of ; , TAB in the header row
    delim := ";", best := -1
    for d in [";", ",", "`t"] {
        StrReplace(hdr, d, "", , &cnt)
        if cnt > best
            best := cnt, delim := d
    }

    ; Name column: "fqdn" anywhere in the header, else one of NAME_HEADERS exactly;
    ; IP column: "ip" as a separate word ("IP-адреса", "IP address" - not "Description").
    ; One of them is enough: without IP the name is resolved by the ping (DNS),
    ; without a name it comes from the ping (NetBIOS).
    static NAME_HEADERS := "i)^(name|computer|computer ?name|host|host ?name|dns ?name|имя|компьютер|имя компьютера)$"
    colF := 0, colN := 0, colI := 0
    for i, name in StrSplit(hdr, delim, ' "`t') {
        if !colF && InStr(name, "fqdn")
            colF := i
        if !colN && name ~= NAME_HEADERS
            colN := i
        if !colI && RegExMatch(name, "i)(^|[^a-z])ip([^a-z]|$)")
            colI := i
    }
    colF := colF || colN
    if !colI && !colF
        return "no IP or name column in the header:`n" StrReplace(hdr, delim, "  |  ")

    list := []
    Loop lines.Length - 1 {
        f := StrSplit(lines[A_Index + 1], delim, ' "`t')
        fq := colF && colF <= f.Length ? f[colF] : ""
        ip := colI && colI <= f.Length ? f[colI] : ""
        if fq != "" || ip != ""
            list.Push({fqdn: fq, ip: ip})
    }

    ; Lookup to turn a 15-char NetBIOS name back into the full name from the CSV
    names := Map(), names.CaseSense := "Off"
    for h in list
        if h.fqdn != "" && !names.Has(k := ShortName(h.fqdn))
            names[k] := StrSplit(h.fqdn, ".")[1]

    hosts := list
    fullName := names
    state.Clear()
    resMap.Clear()
    nbName.Clear()
    nbMac.Clear()
    SetMassTime("")
    csvPath := path
    SplitPath(path, &name)
    ; Title: just the name for the default file, the full path for a file opened via Open
    g.Title := (path = CSV_DEFAULT ? name : path) " (" FormatTime(FileGetTime(path, "M"), "dd.MM.yyyy HH:mm") ")"
    return ""
}

; Ctrl+R: re-read the currently loaded file and [CustomMenu] of the ini.
; Filter and sort are kept, colors, names and Free values are reset.
ReloadCsv() {
    global CUSTOM_COMMANDS
    if job || csvPath = ""
        return
    CUSTOM_COMMANDS := LoadCustomCommands()     ; [CustomMenu] of the ini may have been edited
    path := csvPath
    if (err := LoadCsv(path)) != "" {   ; the file became unreadable - tell; old data stays
        MsgBox("Cannot reload " path "`n`n" err, "IP Commander", "Icon!")
        return
    }
    SetButtons()
    ApplyFilter()
}

OpenCsv(*) {
    if job
        return
    path := FileSelect(1, csvPath != "" ? csvPath : A_ScriptDir, "Open computer list", "CSV (*.csv;*.txt)")
    if path = ""
        return
    if (err := LoadCsv(path)) != "" {
        MsgBox("Cannot load " path "`n`n" err, "IP Commander", "Icon!")
        return
    }
    SetButtons()
    ApplyFilter()
}

; ===== HOST HELPERS =====
; Short name from the FQDN, cut to 15 chars like a NetBIOS name
ShortName(fqdn) => SubStr(StrSplit(fqdn, ".")[1], 1, 15)

; True if the computer answering on this IP has another name than in the report
; (AHK "!=" is case-insensitive)
OtherHost(h) {
    real := nbName.Get(h.ip, "")
    return real != "" && h.fqdn != "" && ShortName(h.fqdn) != real
}

; Real name of the answering computer: full name from the CSV if known
; (NetBIOS cuts names to 15 chars), otherwise the NetBIOS name as is
RealName(h) {
    nb := nbName.Get(h.ip, "")
    return nb = "" ? "" : fullName.Get(nb, nb)
}

; Text of the Name column: FQDN from the CSV (+ the real name for blue rows);
; without an FQDN in the CSV - the name the computer told on ping
FqdnText(h) => (h.fqdn = "" ? RealName(h) : OtherHost(h) ? h.fqdn " (" RealName(h) ")" : h.fqdn)
    . (IsMe(h.ip) ? " (this PC)" : "")

; True for an IP of this computer: such rows are skipped by Ping and all mass commands
IsMe(ip) {
    static ips := Map(), checked := 0
    if A_TickCount - checked > 60000 {          ; the addresses can change (VPN, Wi-Fi)
        ips := Map("127.0.0.1", true), checked := A_TickCount
        for a in SysGetIPAddresses()
            ips[a] := true
    }
    return ip != "" && ips.Has(ip)
}

; Name to show / copy / connect to: the real one for blue rows and rows without FQDN
ShownName(h) => (OtherHost(h) || h.fqdn = "") ? RealName(h) : h.fqdn

ResText(h) => resMap.Get(Key(h), "")

; What a row is processed / colored by: its IP, or "@name" while the IP is not known yet
; (a list without IPs: the ping resolves the name and fills h.ip in)
Key(h) => h.ip != "" ? h.ip : h.fqdn != "" ? "@" StrLower(h.fqdn) : ""

; ===== FILTER =====
ApplyFilter(*) {
    global shown
    tokens := ParseFilter(edFilter.Text)
    list := []
    for h in hosts
        if MatchHost(h, tokens)
            list.Push(h)
    shown := SortHosts(list)
    lv.Opt("-Redraw")
    lv.Delete()
    for h in shown
        lv.Add(, FqdnText(h), h.ip, ResText(h))
    lv.Opt("+Redraw")
    UpdateStatus()
}

; Updates all cells of the visible rows (after names / free results arrive)
RefreshRows() {
    lv.Opt("-Redraw")
    for i, h in shown
        lv.Modify(i, "", FqdnText(h), h.ip, ResText(h))
    lv.Opt("+Redraw")
}

; Splits the filter by commas. Token without * = substring search,
; token with * = whole-value wildcard pattern. Case-insensitive.
ParseFilter(text) {
    tokens := []
    for part in StrSplit(text, ",") {
        part := Trim(part)
        if part = ""
            continue
        if InStr(part, "*") {
            rx := RegExReplace(part, "[\\.^$|?+()\[\]{}]", "\$0")   ; escape regex specials
            tokens.Push({rx: "i)^" StrReplace(rx, "*", ".*") "$"})
        } else
            tokens.Push({sub: part})
    }
    return tokens
}

; ListView of the active Installed programs window if it has focus, else ""
ProgList() {
    if !progWins.Has(h := WinExist("A"))
        return ""
    try return ControlGetFocus(h) = progWins[h].Hwnd ? progWins[h] : ""
    return ""
}

; Selected rows of an Installed programs list: "Name<TAB>Version" per line
CopyProgs(l) {
    out := "", row := 0
    while row := l.GetNext(row)
        out .= l.GetText(row, 1) "`t" l.GetText(row, 2) "`r`n"
    if out != ""
        A_Clipboard := out
}

; Text matches the filter tokens (ParseFilter): any substring token or wildcard pattern
MatchText(v, tokens) {
    if !tokens.Length
        return true
    for tk in tokens
        if tk.HasOwnProp("sub") ? InStr(v, tk.sub) : v ~= tk.rx
            return true
    return false
}

MatchHost(h, tokens) {
    if !tokens.Length
        return true
    ; blue rows and rows without FQDN are found by the real name too
    real := (OtherHost(h) || h.fqdn = "") ? RealName(h) : ""
    for t in tokens {
        if t.HasOwnProp("rx") {
            if (h.fqdn ~= t.rx) || (h.ip ~= t.rx) || (real != "" && real ~= t.rx)
                return true
        } else if InStr(h.fqdn, t.sub) || InStr(h.ip, t.sub) || (real != "" && InStr(real, t.sub))
            return true
    }
    return false
}

; ===== SORT =====
LV_ColClick(ctrl, col) {
    global sortCol, sortDesc
    sortDesc := (col = sortCol) ? !sortDesc : false
    sortCol := col
    RefreshHeaders()
    ApplyFilter()
}

; Column header: name, "(time)" of the last mass command for Mass Result,
; sort arrow on the active column (withArrow := false for the export)
ColHeader(i, withArrow := true) => COLS[i] (i = 3 && massTime != "" ? " (" massTime ")" : "")
    . (withArrow && i = sortCol ? (sortDesc ? " ↓" : " ↑") : "")

RefreshHeaders() {
    Loop COLS.Length
        lv.ModifyCol(A_Index, , ColHeader(A_Index))
}

SetMassTime(t) {
    global massTime := t
    RefreshHeaders()
    ; widen Mass Result if the header with the time does not fit
    need := Round(SendMessage(0x1057, 0, StrPtr(ColHeader(3)), lv) * 1.15) + 24   ; LVM_GETSTRINGWIDTH, bold
    if SendMessage(0x101D, 2, 0, lv) < need                                        ; LVM_GETCOLUMNWIDTH
        lv.ModifyCol(3, need)
    FitFirstColumn()
}

; Until "Size ... to fit" was used, the Name column takes the width left by the others
FitFirstColumn() {
    if colsFitted
        return
    lv.GetPos(, , &w)
    lv.ModifyCol(1, w - SendMessage(0x101D, 1, 0, lv) - SendMessage(0x101D, 2, 0, lv) - 25)
}

SortHosts(list) {
    if !sortCol || list.Length < 2
        return list
    ; Build "key<TAB>index" lines, sort them, rebuild the array in that order.
    ; Mass Result: rows with a value (number / size / date) first, sorted by it; then the
    ; other successful rows (e-mails, names...) by the text - both in the chosen direction;
    ; failed rows (red: offline, denied...) always at the end, grouped by the reason
    ; (not after Ping: there online / offline is all there is, so it flips like any text).
    vals := "", texts := "", fails := ""
    for i, h in list {
        k := SortKey(h)
        if sortCol = 3 && lastMode != "ping" && state.Has(sk := Key(h)) && !state[sk]
            fails .= (SubStr(k, 1, 1) = "~" ? SubStr(k, 2) : k) "`t" i "`n"
        else if sortCol = 3 && SubStr(k, 1, 1) = "~"
            texts .= SubStr(k, 2) "`t" i "`n"
        else
            vals .= k "`t" i "`n"
    }
    dir := sortDesc ? "R" : ""
    out := []
    for part in [Sort(RTrim(vals, "`n"), dir), Sort(RTrim(texts, "`n"), dir), Sort(RTrim(fails, "`n"))]
        Loop Parse part, "`n"
            if A_LoopField != ""
                out.Push(list[Integer(StrSplit(A_LoopField, "`t")[2])])
    return out
}

SortKey(h) {
    switch sortCol {
        case 1: return StrLower(h.fqdn != "" ? h.fqdn : RealName(h))
        case 2: return IpKey(h.ip)
        case 3: return ResultKey(ResText(h))
    }
}

; Sort key of a Mass Result text, zero-padded so that a text sort gives the real order:
;   "would delete 1013 (230 MB)", "deleted 5 (1.2 GB)" -> the size in bytes
;   "24.11.2026 10:35", "12 files, 24.11.2026 10:35"   -> the date
;   "75.8 GB" (free space)                              -> the size in bytes
;   anything else (offline, missing, copied...)         -> "~" + text (goes to the end)
ResultKey(v) {
    static units := Map("KB", 1024, "MB", 1048576, "GB", 1073741824)
    ; uptime: "5 d 3 h" / "on 33 min, restart 19 d 0 h ago" -> minutes since the restart
    if RegExMatch(v, "^(?:on .*, restart )?((\d+ d \d+ h|\d+ h \d+ min|\d+ min))(?: ago)?$", &m)
        return Format("{:020}", UptimeMinutes(m[1]))
    if RegExMatch(v, "^(\d+): ", &m)                                ; tasks "5: name, name"
        return Format("{:020}", m[1])
    if RegExMatch(v, "\b(\d{5})\.(\d+)\b", &m)                   ; build "Win10 22H2 19045.5247"
        return Format("{:06}{:010}", m[1], m[2])
    if RegExMatch(v, "([\d.]+) (KB|MB|GB)(\)|$)", &m)       ; "(1.2 GB)" or free "75.8 GB"
        return Format("{:020}", Round(m[1] * units[m[2]]))
    if RegExMatch(v, "(\d\d)\.(\d\d)\.(\d{4}) (\d\d):(\d\d)", &m)     ; dd.MM.yyyy HH:mm
        return m[3] m[2] m[1] m[4] m[5]
    if IsNumber(v)
        return Format("{:020.1f}", v)
    return "~" v
}

; 192.168.2.13 -> 192.168.002.013, so IPs sort numerically
IpKey(ip) {
    p := StrSplit(ip, ".")
    if p.Length != 4
        return ip
    for v in p
        if !IsInteger(v)
            return ip
    return Format("{:03}.{:03}.{:03}.{:03}", p*)
}

; ===== JOBS =====
; Ping and the mass commands, non-blocking, driven by a timer. Each visible IP (once)
; is pinged by a hidden ping.exe (MAX_PARALLEL at once); the ones that reply are asked
; for their NetBIOS name (UDP 137, one socket for all). For a mass command they then
; go to the work queue: TCP 445 check, Other user logon, then the command
; from CMDS - right here (direct) or as a hidden process (run), WORK_PARALLEL at once.
CanStart() => !job && csvPath != "" && shown.Length

StartJob(mode) {
    global job, lastMode, lastTime
    if !CanStart() || CMDS[mode].HasOwnProp("psexec") && !EnsurePsExec()
        return
    seen := Map(), queue := []
    for h in TargetRows()
        if (k := Key(h)) != "" && !seen.Has(k) && !IsMe(h.ip)
            seen[k] := true, queue.Push(k)
    if !queue.Length
        return
    AddFilterHistory()          ; the filter was really used - keep it in the list
    state.Clear()
    nbName.Clear()
    nbMac.Clear()
    resMap.Clear()
    SetMassTime("")
    if mode != "ping"
        TaskbarProgress(0, queue.Length)
    lastMode := mode, lastTime := 0
    job := {mode: mode, cmd: CMDS[mode], queue: queue, next: 1, pings: Map()
          , workQueue: [], workRunning: Map(), done: 0, changed: false, cancel: false
          , nbSock: NbOpen(), nbLast: 0, start: A_TickCount, ips: seen}
    prog.Opt("Range0-" queue.Length)
    prog.Value := 0
    RefreshRows()
    RedrawList()
    SetButtons()
    SetTimer(JobTick, 30)
    JobTick()
}

JobTick() {
    global job, lastTime
    if !job
        return

    ; Finished pings: exit code 0 = a reply with TTL; "@name": see PingName
    for hProc, key in job.pings.Clone() {
        if (code := ProcDone(hProc)) = ""
            continue
        job.pings.Delete(hProc)
        ip := key
        if SubStr(key, 1, 1) = "@" && !PingName(key, &ip, &code)
            continue
        if code != 0 {
            FinishIp(ip, false, "offline")
            continue
        }
        if job.nbSock && NbSend(job.nbSock, ip)     ; online -> ask its real name
            job.nbLast := A_TickCount
        if job.mode = "ping"
            FinishIp(ip, true, "online")
        else if job.mode = "mac"                    ; replaced by NbReceive when the answer comes
            FinishIp(ip, true, "no NetBIOS answer")
        else if !job.cancel
            job.workQueue.Push(ip)
    }
    ; New pings up to the limit
    while !job.cancel && job.pings.Count < MAX_PARALLEL && job.next <= job.queue.Length {
        key := job.queue[job.next++]
        if hProc := PingStart(key)
            job.pings[hProc] := key
        else
            FinishIp(key, false, SubStr(key, 1, 1) = "@" ? "bad name" : "bad IP")
    }

    ; Finished command processes
    for hProc, w in job.workRunning.Clone() {
        if (code := ProcDone(hProc)) = "" {
            if A_TickCount - w.start < WORK_TIMEOUT
                continue
            ; too long: stop the whole local process tree (cmd > PsExec); what PsExec
            ; started on the computer may still finish there
            RunWait('taskkill /T /F /PID ' DllCall("GetProcessId", "ptr", hProc), , "Hide")
            DllCall("CloseHandle", "ptr", hProc)
            job.workRunning.Delete(hProc)
            FinishIp(w.ip, false, "timeout")
            continue
        }
        job.workRunning.Delete(hProc)
        FinishIp(w.ip, job.cmd.result.Call(code, w.ip, &txt), txt)
    }

    ; Next computer of the work queue (one per tick)
    if job.workQueue.Length && job.workRunning.Count < WORK_PARALLEL {
        ip := job.workQueue.RemoveAt(1)
        if (e := Reach(ip)) != ""
            FinishIp(ip, false, e)
        else if job.cmd.HasOwnProp("direct")        ; short, so right here (blocking)
            FinishIp(ip, job.cmd.direct.Call(ip, &txt), txt)
        else if hProc := job.cmd.run.Call(ip)
            job.workRunning[hProc] := {ip: ip, start: A_TickCount}
        else
            FinishIp(ip, false, "error")
    }

    ; NetBIOS answers that have arrived
    if job.nbSock && NbReceive(job.nbSock)
        job.changed := true

    prog.Value := job.done
    if job.mode != "ping"
        TaskbarProgress(job.done, job.queue.Length)
    if job.changed {
        job.changed := false
        RefreshRows()
        RedrawList()
    }
    UpdateStatus()

    ; Finished: all hosts processed and the NetBIOS answers had time to arrive
    ; (or stopped by Esc: the hosts already in work are finished, the rest stay unchecked)
    allDone := job.done >= job.queue.Length
        || (job.cancel && !job.pings.Count && !job.workRunning.Count)
    if allDone && (!job.nbLast || A_TickCount - job.nbLast >= NB_WAIT) {
        SetTimer(JobTick, 0)
        if job.nbSock
            DllCall("ws2_32\closesocket", "ptr", job.nbSock)
        if job.mode != "ping" {
            TaskbarProgress()               ; remove the taskbar progress
            lastTime := A_TickCount - job.start
        }
        SetMassTime(FormatTime(, "HH:mm:ss"))
        job := 0
        SetButtons()
        UpdateStatus()
    }
}

; Hidden "ping | find TTL=": exit code 0 only for a real reply ("Destination host
; unreachable" from a router has no TTL). Returns the process handle, 0 for a bad IP.
; "@name": the name is pinged with the output kept, so that PingName gets its IP.
PingStart(key) {
    if SubStr(key, 1, 1) = "@" {
        if !(key ~= "^@[a-z0-9][a-z0-9._-]*$")
            return 0
        return StartToFile("ping -4 -n 1 -w " PING_TIMEOUT " " SubStr(key, 2), OutFile("ping", SubStr(key, 2)))
    }
    if !(key ~= "^\d{1,3}(\.\d{1,3}){3}$")
        return 0
    return StartHidden('"' A_ComSpec '" /c ping -n 1 -w ' PING_TIMEOUT ' ' key ' | find "TTL=" >nul')
}

; Ping of a name done: "[1.2.3.4]" in the output = its IP (from DNS), "TTL=" = a reply.
; The IP goes into the rows with this name, and the rest goes on as for an IP (code 0 =
; online). False if there is nothing more to do: no DNS record, or the IP is already
; in this job from another row.
PingName(key, &ip, &code) {
    out := TakeOut("ping", SubStr(key, 2))
    if !RegExMatch(out, "\[(\d{1,3}(?:\.\d{1,3}){3})\]", &m) {
        FinishIp(key, false, "no DNS")
        return false
    }
    ip := m[1], code := InStr(out, "TTL=") ? 0 : 1
    for h in hosts
        if h.ip = "" && "@" StrLower(h.fqdn) = key
            h.ip := ip
    job.changed := true
    if job.ips.Has(ip) || IsMe(ip) {    ; two names of one computer: done once; this PC: skipped
        job.done++
        return false
    }
    job.ips[ip] := true
    return true
}

; Before any work on a computer: TCP 445 must answer (else the SMB timeout is long),
; then the Other user logon. Returns "" or a short error text.
Reach(ip) => !PortOpen(ip, 445, PORT_TIMEOUT) ? "no 445" : AltConnect(ip)

; Exit code of a finished process (handle is closed), or "" while it is still running
ProcDone(hProc) {
    if DllCall("WaitForSingleObject", "ptr", hProc, "uint", 0) != 0
        return ""
    code := 1
    DllCall("GetExitCodeProcess", "ptr", hProc, "uint*", &code)
    DllCall("CloseHandle", "ptr", hProc)
    return code
}

; Esc: no new computers; the command processes already running are stopped right away
; (local process tree; what PsExec started on a computer may still go on there)
CancelJob() {
    if !job || job.cancel
        return
    job.cancel := true
    job.workQueue := []
    for hProc, w in job.workRunning.Clone() {
        RunWait('taskkill /T /F /PID ' DllCall("GetProcessId", "ptr", hProc), , "Hide")
        DllCall("CloseHandle", "ptr", hProc)
        job.workRunning.Delete(hProc)
        FinishIp(w.ip, false, "stopped")
    }
    UpdateStatus()
}

FinishIp(ip, ok, text) {
    state[ip] := ok
    resMap[ip] := text          ; Ping too: "online" / "offline", so the column can be sorted
    job.done++
    job.changed := true
}

; Windows error code -> short text for Mass Result
ErrText(err) => err = 5 || err = 1326 ? "denied" : err = 53 || err = 67 ? "no share" : "err " err

; Path on a target computer (C:\Folder) -> \\ip\C$\Folder
AdminPath(ip, p) => "\\" ip "\" SubStr(p, 1, 1) "$" RTrim(SubStr(p, 3), "\")

; Output of a command run on a computer: file name, start with output there, read + remove
OutFile(kind, ip) => A_Temp "\ipcmd_" kind "_" ip ".txt"

StartToFile(cmd, out) {
    try FileDelete(out)
    return StartHidden('"' A_ComSpec '" /d /c "' cmd ' > "' out '" 2>nul"')
}

TakeOut(kind, ip, enc := "") {
    f := OutFile(kind, ip), t := ""
    try t := FileRead(f, enc)
    try FileDelete(f)
    return t
}

; Starts a process without a window, returns its process handle (0 on failure)
StartHidden(cmd) {
    si := Buffer(A_PtrSize = 8 ? 104 : 68, 0)       ; STARTUPINFOW
    NumPut("uint", si.Size, si, 0)
    pi := Buffer(A_PtrSize * 2 + 8, 0)              ; PROCESS_INFORMATION
    cmdBuf := Buffer(StrLen(cmd) * 2 + 2, 0)        ; CreateProcessW needs a writable buffer
    StrPut(cmd, cmdBuf)
    if !DllCall("CreateProcessW", "ptr", 0, "ptr", cmdBuf, "ptr", 0, "ptr", 0, "int", 0
        , "uint", 0x08000000                        ; CREATE_NO_WINDOW
        , "ptr", 0, "ptr", 0, "ptr", si, "ptr", pi)
        return 0
    DllCall("CloseHandle", "ptr", NumGet(pi, A_PtrSize, "ptr"))   ; thread handle not needed
    return NumGet(pi, 0, "ptr")
}

; ===== DIALOGS: modal, owned by the main window =====
NewDialog(title, warn := false) {
    d := Gui("+Owner" g.Hwnd " -MinimizeBox", title)
    d.SetFont("s10", "Segoe UI")
    if warn                                 ; yellow triangle instead of the script icon
        for big, sm in Map(0, 49, 1, 11)    ; ICON_SMALL: SM_CXSMICON, ICON_BIG: SM_CXICON
            SendMessage(0x80, big, DllCall("LoadImage", "Ptr", 0, "Ptr", 32515, "UInt", 1    ; WM_SETICON, IDI_WARNING
                , "Int", SysGet(sm), "Int", SysGet(sm), "UInt", 0x8000, "Ptr"), d)           ; LR_SHARED
    return d
}

; OK / Cancel (Esc and the close box = Cancel). With redRows: the red confirmation text
; under the buttons is added and returned (so the second OK is at the same place).
DialogButtons(d, onOk, onCancel, redRows := 0, x := "x350") {
    d.Add("Button", x " y+16 w80 Default vOK", "OK").OnEvent("Click", onOk)
    d.Add("Button", "x+10 yp w80", "Cancel").OnEvent("Click", onCancel)
    d.OnEvent("Escape", onCancel)
    d.OnEvent("Close", onCancel)
    return redRows ? d.Add("Text", "xm y+12 w520 r" redRows " cC00000 Hidden") : 0
}

; Shows the dialog and waits until it is closed
RunDialog(d) {
    d.Show("AutoSize")
    g.Opt("+Disabled")
    WinWaitClose(d)
}

; The owner must be enabled BEFORE the dialog is destroyed, otherwise Windows
; activates some other application's window first (visible flicker)
CloseDialog(d) {
    g.Opt("-Disabled")
    d.Destroy()
}

; Double OK: the first one shows the red text and returns false, the second returns true
Confirmed(red, text) {
    if red.Visible
        return true
    red.Value := text "`nPress OK again to start (double check)."
    red.Visible := true
    red.Gui.Show("AutoSize")
    return false
}

; Any change in the dialog drops the confirmation
Disarm(red, *) {
    if red.Visible {
        red.Visible := false
        red.Gui.Show("AutoSize")
    }
}

; Path on the target computer: "C:\..." with wildcards only in the last part; "" if OK
LocalPathError(p) {
    if !RegExMatch(p, '^[A-Za-z]:\\[^"]*$')
        return "The path must be a local path on the target computer, e.g. C:\Folder"
    if RegExMatch(SubStr(p, 1, InStr(p, "\", , -1)), "[*?]")
        return "Wildcards (* ?) are allowed only in the last part of the path."
    return ""
}

; ===== COPY =====
; First OK checks and shows what will be done, the second one starts.
; Cancel keeps the values of the last run (what was typed is dropped).
CopyDialog() {
    if !CanStart()
        return
    d := NewDialog("Copy")
    d.Add("Text", , "From: a folder (its content with subfolders), a file or a mask like *.7z")
    eSrc := d.Add("Edit", "w520", copySrc)
    chkSelf := d.Add("CheckBox", "y+6 " (copySelf ? "Checked" : ""), "Copy the folder itself, not only its content")
    d.Add("Text", "y+12", "To (folder on each target computer, e.g. C:\Folder):")
    eDst := d.Add("Edit", "w520", copyDst)
    red := DialogButtons(d, Ok, Close, 3)
    eSrc.OnEvent("Change", Changed)
    eDst.OnEvent("Change", Changed)
    chkSelf.OnEvent("Click", Changed)
    Changed()
    RunDialog(d)

    Changed(*) {                            ; OK is gray until both paths are typed
        d["OK"].Enabled := Trim(eSrc.Value) != "" && Trim(eDst.Value) != ""
        Disarm(red)
    }

    Save() {
        global copySrc := Trim(eSrc.Value), copyDst := Trim(eDst.Value), copySelf := chkSelf.Value
    }

    Close(*) => CloseDialog(d)

    Ok(*) {
        Save()
        if !FileExist(copySrc)              ; also works for masks: true if anything matches
            return MsgBox("Source not found or not reachable:`n" copySrc, "Copy", "Icon! Owner" d.Hwnd)
        if !RegExMatch(copyDst, '^[A-Za-z]:\\[^"*?]*$')
            return MsgBox("Target must be a local path on the target computer, e.g. C:\Folder", "Copy", "Icon! Owner" d.Hwnd)
        if !Confirmed(red, "Copy to " CountText() "?`nExisting files will be REPLACED.")
            return
        CloseDialog(d)
        StartJob("copy")
    }
}

; robocopy From -> \\ip\<drive>$\<path>, 1 retry, no output.
; From = folder: its content with subfolders (/E), or the folder itself if copySelf
; (target gets \<folder name> added); file or mask (*.7z): only those files.
; Files that differ are replaced, identical ones are skipped.
RunCopy(ip) {
    src := RTrim(copySrc, "\"), files := ""
    if src ~= "[*?]" || !InStr(FileExist(src), "D") {   ; a file or a mask -> folder + file name
        SplitPath(src, &files, &src)
        src := RTrim(src, "\")
    }
    folder := ""
    if files = "" && copySelf && !(src ~= "^[A-Za-z]:$")   ; folder itself (not a drive root)
        SplitPath(src, &folder)
    if src ~= "^[A-Za-z]:$"                         ; drive root: "D:" -> "D:\."
        src .= "\."
    dst := AdminPath(ip, copyDst) (folder != "" ? "\" folder : "")
    return StartHidden('"' A_WinDir '\System32\robocopy.exe" "' src '" "' dst '"'
        . (files != "" ? ' "' files '"' : " /E") ' /R:1 /W:1 /NP /NJH /NJS /NFL /NDL')
}

; robocopy exit code: bit 1 = files copied, 8 and above = failure
CopyResult(code, ip, &txt) {
    txt := code >= 8 ? "failed (" code ")" : code & 1 ? "copied" : "up to date"
    return code < 8
}

; ===== CHECK PATH ===== (read only, so no confirmation)
CheckPathDialog() {
    if !CanStart()
        return
    d := NewDialog("Check path")
    d.Add("Text", , "Path on each target computer: a folder, a file or a mask like C:\Folder\*.cer")
    ePath := d.Add("ComboBox", "w520", chkHist)     ; the last 5 paths
    ePath.Text := chkPath
    DialogButtons(d, Ok, Close)
    ePath.OnEvent("Change", Changed)
    Changed()
    RunDialog(d)

    Changed(*) => d["OK"].Enabled := Trim(ePath.Text) != ""   ; gray while empty

    Close(*) => CloseDialog(d)

    Ok(*) {
        global chkPath := Trim(ePath.Text)
        if (err := LocalPathError(chkPath)) != ""
            return MsgBox(err, "Check path", "Icon! Owner" d.Hwnd)
        PushHistory(chkHist, chkPath)
        CloseDialog(d)
        StartJob("check")
    }
}

; chkPath on \\ip\<drive>$:
;   file              -> its date; .exe/.dll/... with a version -> "version · date"
;   folder            -> "N files, <date of the newest file>" (with subfolders)
;   mask (*.cer)      -> "N files, <date of the newest file>" (that folder only)
;   nothing found     -> "missing" (red)
CheckPathAt(ip, &txt) {
    static MAX_FILES := 20000                   ; stop counting in huge folders
    p := AdminPath(ip, chkPath)
    if p ~= "[*?]" || InStr(FileExist(p), "D") {
        n := 0, newest := 0          ; a number: comparing with "" fails in v2
        Loop Files (p ~= "[*?]" ? p : p "\*"), (p ~= "[*?]" ? "F" : "FR") {
            n++
            if A_LoopFileTimeModified > newest
                newest := A_LoopFileTimeModified
            if n >= MAX_FILES
                break
        }
        txt := n ? n (n >= MAX_FILES ? "+" : "") " files, " FmtTime(newest)
            : p ~= "[*?]" ? "missing" : "empty folder"
        return txt != "missing"
    }
    if !FileExist(p) {
        txt := "missing"
        return false
    }
    txt := FmtTime(FileGetTime(p, "M"))
    if p ~= "i)\.(exe|dll|sys|ocx|msi|cpl)$" {
        try v := FileGetVersion(p)
        if IsSet(v) && v != ""
            txt := v " · " txt
    }
    return true
}

FmtTime(ts) => FormatTime(FixDst(ts), "dd.MM.yyyy HH:mm")

; AHK file times (FileGetTime, Loop Files) are converted from UTC with the CURRENT
; offset (FileTimeToLocalFileTime), so in winter a summer file time is 1 hour off.
; Back to UTC with the current offset, then to local time with the offset that was
; in effect on that date - the same as Explorer / Total Commander show.
FixDst(ts) {
    off := Round(DateDiff(A_Now, A_NowUTC, "Seconds") / 60)    ; current offset, minutes
    utc := DateAdd(ts, -off, "Minutes")
    st := Buffer(16, 0), lt := Buffer(16, 0)                    ; SYSTEMTIME
    for i, v in [SubStr(utc, 1, 4), SubStr(utc, 5, 2), 0, SubStr(utc, 7, 2)
               , SubStr(utc, 9, 2), SubStr(utc, 11, 2), SubStr(utc, 13, 2)]
        NumPut("ushort", Integer(v), st, (i - 1) * 2)
    if !DllCall("SystemTimeToTzSpecificLocalTime", "ptr", 0, "ptr", st, "ptr", lt)
        return ts
    return Format("{:04}{:02}{:02}{:02}{:02}{:02}", NumGet(lt, 0, "ushort"), NumGet(lt, 2, "ushort")
        , NumGet(lt, 6, "ushort"), NumGet(lt, 8, "ushort"), NumGet(lt, 10, "ushort"), NumGet(lt, 12, "ushort"))
}

; F6: focus to the filter field, its text selected
FocusFilter() {
    edFilter.Focus()
    SendMessage(0x142, 0, 0xFFFF0000, edFilter)         ; CB_SETEDITSEL: select all
}

; ===== DELETE =====
; Same double OK as Copy; a test run deletes nothing, so it starts at the first OK
DeleteDialog() {
    if !CanStart()
        return
    d := NewDialog("Delete", true)
    d.Add("Link", , "Path on each target computer: a folder (everything inside it is deleted),`n"
        . "a file or a mask like C:\Folder\*.tmp (only that folder, no subfolders) - "
        . "<a>except protected</a>").OnEvent("Click", (*) => ShowProtected(d))
    ePath := d.Add("ComboBox", "w520", delHist)     ; the last 5 paths
    ePath.Text := delPath
    chkSelf := d.Add("CheckBox", "y+10 " (delSelf ? "Checked" : ""), "Delete the folder itself, not only its content")
    chkOlder := d.Add("CheckBox", "y+10 " (delOlder ? "Checked" : ""), "Only files older than")
    eDays := d.Add("Edit", "x+6 yp-3 w55 Number", delDays)
    d.Add("UpDown", "Range0-3650", delDays)
    d.Add("Text", "x+6 yp+3", "days (by modified date; the folders stay)")
    chkRec := d.Add("CheckBox", "xm+20 y+8 " (delRec ? "Checked" : ""), "Include subfolders")
    chkTest := d.Add("CheckBox", "xm y+10 " (delTest ? "Checked" : ""), "Test run: only count what would be deleted")
    red := DialogButtons(d, Ok, Close, 3)
    for c in [ePath, eDays]
        c.OnEvent("Change", Changed)
    for c in [chkSelf, chkOlder, chkRec, chkTest]
        c.OnEvent("Click", Changed)
    Changed()
    RunDialog(d)

    ; Days and subfolders make sense only with "older than"; with it the folder always stays
    Changed(*) {
        eDays.Enabled := chkOlder.Value
        chkRec.Enabled := chkOlder.Value
        chkSelf.Enabled := !chkOlder.Value
        d["OK"].Enabled := Trim(ePath.Text) != ""    ; gray while the path is empty
        Disarm(red)
    }

    Save() {
        global delPath := Trim(ePath.Text), delOlder := chkOlder.Value
        global delDays := IsInteger(eDays.Value) ? Integer(eDays.Value) : 0
        global delRec := chkRec.Value, delTest := chkTest.Value, delSelf := chkSelf.Value
    }

    Close(*) => CloseDialog(d)

    Ok(*) {
        Save()
        if (err := CheckDeletePath(delPath)) != ""
            return MsgBox(err, "Delete", "Icon! Owner" d.Hwnd)
        if !delTest && !Confirmed(red, (delOlder ? "DELETE files older than " delDays " days in it"
                : delSelf ? "DELETE it (a folder: together with the folder itself)"
                : "DELETE it (a folder: everything inside, the folder stays)")
                . " on " CountText() "?`nThis cannot be undone.")
            return
        PushHistory(delHist, delPath)
        CloseDialog(d)
        StartJob("delete")
    }
}

; Safety checks for the Delete path; returns an error text or ""
CheckDeletePath(p) {
    ; Checked on the path without the drive letter (e.g. "\Windows\Temp").
    ; Keep ShowProtected() in sync.
    static PROTECTED_RX := [
        "^\\(Windows|Program Files|Program Files \(x86\)|ProgramData|Users|Boot|Recovery|System Volume Information)$",
        "^\\Windows\\(System32|SysWOW64|WinSxS)(\\|$)",     ; these and everything inside
        "^\\Users\\[^\\]+$"                                 ; a user profile folder itself
    ]
    if (err := LocalPathError(p)) != ""
        return err
    rest := RTrim(SubStr(p, 3), "\")
    if rest = "" || rest ~= "^\\[*?.]+$"
        return "Refusing to delete the whole drive or everything in its root."
    for rx in PROTECTED_RX
        if rest ~= "i)" rx
            return "Protected path: " p "`n`nSee 'except protected' in the Delete window."
    return ""
}

; The "except protected" link of the Delete window
ShowProtected(owner) {
    MsgBox("
    (
    Delete refuses these paths (on any drive):

    - the drive root and everything right in it (C:\, C:\*)
    - the system folders themselves: Windows, Program Files, Program Files (x86), ProgramData, Users, Boot, Recovery, System Volume Information
    - Windows\System32, Windows\SysWOW64, Windows\WinSxS and everything inside them
    - a user profile folder itself (C:\Users\name)

    Folders inside are allowed, e.g. C:\Windows\Temp or C:\Users\name\AppData\Local\Temp.
    Wildcards (* ?) are allowed only in the last part of the path.
    )", "Delete - protected paths", "Iconi Owner" owner.Hwnd)
}

; "197 computers (221 visible rows, 24 duplicate IPs)" or "5 computers (visible rows)"
CountText() {
    n := UniqueIps(TargetRows()), rows := 0, what := lv.GetCount("S") > 1 ? "selected rows" : "visible rows"
    for h in TargetRows()
        rows += Key(h) != "" && !IsMe(h.ip)
    return n " computers " (rows > n ? "(" rows " " what ", " rows - n " duplicates)" : "(" what ")")
}

; What Ping and the mass commands work on: the selected rows if 2+ are selected,
; else all visible rows
TargetRows() {
    if lv.GetCount("S") < 2
        return shown
    rows := [], r := 0
    while r := lv.GetNext(r)
        rows.Push(shown[r])
    return rows
}

; Number of different IPs (or names without IP) among the visible rows - each is processed once
UniqueIps(rows?) {
    seen := Map()
    for h in rows ?? shown
        if (k := Key(h)) != "" && !IsMe(h.ip)
            seen[k] := true
    return seen.Count
}

; Deletes delPath on \\ip\<drive>$ with a hidden PowerShell (-EncodedCommand): deletes
; (or, in a test run, counts) the files one by one, locked ones are skipped. Without
; "older than" also the subfolders of a folder and, with "the folder itself", the folder;
; with "older than" all folders stay. Writes "deleted locked bytes" to OutFile("del", ip);
; exit code 2 = path not found.
RunDelete(ip) {
    p := AdminPath(ip, delPath)
    ps := "
    (
    $p = '@P@'; $days = @DAYS@; $rec = $@REC@; $test = $@TEST@; $out = '@OUT@'; $subdirs = $@SUBDIRS@; $self = $@SELF@
    $ErrorActionPreference = 'SilentlyContinue'
    if (-not (Test-Path -Path $p)) { exit 2 }
    if ($p -match '[*?]') {
        $files = Get-ChildItem -Path (Split-Path $p) -Filter (Split-Path $p -Leaf) -File -Force -Recurse:$rec
    } elseif (Test-Path -LiteralPath $p -PathType Container) {
        $folder = $true
        $files = Get-ChildItem -LiteralPath $p -File -Force -Recurse:$rec
    } else {
        $files = @(Get-Item -LiteralPath $p -Force)
    }
    if ($days -ge 0) {
        $limit = (Get-Date).AddDays(-$days)
        $files = @($files | Where-Object { $_.LastWriteTime -lt $limit })
    }
    $d = 0; $l = 0; $b = 0
    foreach ($f in $files) {
        if ($test) { $d++; $b += $f.Length; continue }
        try { $len = $f.Length; Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $d++; $b += $len }
        catch { $l++ }
    }
    # whole content of a folder: the (now empty) subfolders go too; locked files keep theirs
    if ($folder -and $subdirs -and -not $test) {
        Get-ChildItem -LiteralPath $p -Directory -Force | Remove-Item -Recurse -Force
        if ($self) { Remove-Item -LiteralPath $p -Force }     # stays if something was locked
    }
    Set-Content -LiteralPath $out -Value ('{0} {1} {2}' -f $d, $l, $b) -Encoding Ascii
    exit 0
    )"
    ; -1 days = no age condition (a test run of a plain delete counts all files, with subfolders)
    try FileDelete(OutFile("del", ip))
    for k, v in Map("@P@", StrReplace(p, "'", "''"), "@OUT@", StrReplace(OutFile("del", ip), "'", "''")
            , "@DAYS@", delOlder ? delDays : -1
            , "@REC@", !delOlder || delRec ? "true" : "false", "@TEST@", delTest ? "true" : "false"
            , "@SUBDIRS@", !delOlder ? "true" : "false", "@SELF@", delSelf && !delOlder ? "true" : "false")
        ps := StrReplace(ps, k, v)
    return StartHidden('powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '
        . Base64Utf16(ps))
}

DeleteResult(code, ip, &txt) {
    r := TakeOut("del", ip)
    if code = 2 {
        txt := "not found"
        return true
    }
    ; "deleted locked bytes"; take only the digits, whatever encoding / line ends the file has
    if code != 0 || !RegExMatch(r, "(\d+)\D+(\d+)\D+(\d+)", &m) {
        txt := "failed"
        return false
    }
    del := Integer(m[1]), locked := Integer(m[2]), size := " (" FmtSize(m[3]) ")"
    txt := !del && !locked ? "nothing to delete"
        : delTest ? "would delete " del size
        : "deleted " del (del ? size : "") (locked ? ", locked " locked : "")
    return true                             ; locked files (in use) are normal for Temp
}

; 123456789 -> "118 MB"
FmtSize(bytes) {
    bytes := Integer(bytes)
    return bytes >= 1073741824 ? Format("{:.1f} GB", bytes / 1073741824)
         : bytes >= 1048576    ? Round(bytes / 1048576) " MB"
         : Round(bytes / 1024) " KB"
}

; ===== PSEXEC COMMANDS =====
; Run on each computer as SYSTEM via PsExec (so no "AllowRemoteRPC" setting is needed)
; Send message: msg.exe shows a window on top of all windows to every logged-on user
MessageDialog() {
    if !CanStart() || !EnsurePsExec()
        return
    d := NewDialog("Send message")
    d.Add("Text", , "Message to all users logged on to each computer (Enter = new line):")
    eText := d.Add("Edit", "w520 r5 WantReturn", StrReplace(msgText, "`n", "`r`n"))
    red := DialogButtons(d, Ok, Close, 2)
    eText.OnEvent("Change", Changed)
    Changed()
    RunDialog(d)

    Changed(*) {                            ; OK is gray while the text is empty
        d["OK"].Enabled := Trim(eText.Value, " `t`r`n") != ""
        Disarm(red)
    }

    ; lines kept, extra spaces and empty lines at the ends removed;
    ; no double quotes (the text goes into a command line)
    Save() {
        t := StrReplace(StrReplace(eText.Value, "`r`n", "`n"), '"', "'")
        t := RegExReplace(RegExReplace(t, "[ \t]+", " "), "m)^ +| +$")
        global msgText := Trim(t, " `n")
    }

    Close(*) => CloseDialog(d)

    Ok(*) {
        Save()
        if !Confirmed(red, "Send it to " CountText() "?")
            return
        CloseDialog(d)
        StartJob("message")
    }
}

; msg * = all sessions; /time = how long it waits to be closed (6 hours). Several lines
; cannot go through a command line, so then PowerShell passes them to msg.exe.
RunMessage(ip) {
    if !InStr(msgText, "`n")
        return StartHidden(PsExecCmd() ' \\' ip ' -s msg.exe * /time:21600 "' msgText '"')
    return StartHidden(PsExecPS(ip, "$m = '" StrReplace(msgText, "'", "''") "'`n"
        . "msg.exe * /time:21600 $m`nexit $LASTEXITCODE"))
}

; exit code of msg.exe: 0 = shown, 1 = no user session; other = PsExec could not run it
MessageResult(code, ip, &txt) {
    txt := code = 0 ? "sent" : code = 1 ? "nobody logged on" : "failed (" code ")"
    return code = 0
}

; Execute: any cmd.exe command on each computer as SYSTEM (like "Run CMD" by right
; click), e.g. start /wait \\server\share\setup.exe /S. Result: its exit code;
; stopped after WORK_TIMEOUT.
CommandDialog() {
    if !CanStart() || !EnsurePsExec()
        return
    d := NewDialog("Execute", true)
    d.Add("Text", , "Command for cmd.exe on each computer (as SYSTEM, up to " WORK_TIMEOUT // 60000 " min):")
    eCmd := d.Add("ComboBox", "w520", runHist)      ; the last 5 commands
    eCmd.Text := runCmd
    red := DialogButtons(d, Ok, Close, 2)
    eCmd.OnEvent("Change", Changed)
    Changed()
    RunDialog(d)

    Changed(*) {                            ; OK is gray while the field is empty
        d["OK"].Enabled := Trim(eCmd.Text) != ""
        Disarm(red)
    }

    Close(*) => CloseDialog(d)

    Ok(*) {
        global runCmd := Trim(eCmd.Text)
        if !Confirmed(red, "Run it on " CountText() "?")
            return
        PushHistory(runHist, runCmd)
        CloseDialog(d)
        StartJob("run")
    }
}

; As by hand: PsExec \\ip -s cmd /c <command> (no local cmd in between, so & | " reach
; the remote cmd as typed); PsExec returns the exit code of the command. An installer
; needs its silent switch (e.g. /S), else it waits on an invisible window till the timeout.
RunCommand(ip) => StartHidden(PsExecCmd() ' \\' ip ' -s cmd /c ' runCmd)

; "exit 0" is green, any other code red
CommandResult(code, ip, &txt) {
    txt := "exit " code
    return code = 0
}

; Uptime: the last real restart (LastBootUpTime) and the last power-on (Kernel-Boot
; event 27). With Fast Startup a shutdown + power-on is not a restart.
RunUptime(ip) {
    static ps := "
    (
    $ProgressPreference = 'SilentlyContinue'; $ErrorActionPreference = 'SilentlyContinue'
    $os = Get-CimInstance Win32_OperatingSystem
    $kb = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Boot'; Id=27} -MaxEvents 1
    '{0:yyyyMMddHHmmss} {1:yyyyMMddHHmmss}' -f $os.LastBootUpTime, $kb.TimeCreated
    )"
    return StartToFile(PsExecPS(ip, ps), OutFile("uptime", ip))
}

; "5 d 3 h" since the last restart; if it was powered on later (Fast Startup):
; "on 33 min, restart 19 d 0 h ago". The times are compared with this computer's clock.
UptimeResult(code, ip, &txt) {
    if !RegExMatch(TakeOut("uptime", ip), "(\d{14})(?: (\d{14}))?", &m) {
        txt := "failed (" code ")"
        return false
    }
    txt := FmtUptime(DateDiff(A_Now, m[1], "Minutes"))
    if m[2] != "" && DateDiff(m[2], m[1], "Minutes") > 10        ; powered on after the restart
        txt := "on " FmtUptime(DateDiff(A_Now, m[2], "Minutes")) ", restart " txt " ago"
    return true
}

; "5 d 3 h" / "3 h 12 min" / "12 min" -> minutes (back from FmtUptime)
UptimeMinutes(t) {
    n := 0
    for unit, k in Map("d", 1440, "h", 60, "min", 1)
        if RegExMatch(t, "(\d+) " unit "\b", &m)
            n += m[1] * k
    return n
}

; 7385 -> "5 d 3 h", 192 -> "3 h 12 min", 12 -> "12 min"
FmtUptime(min) {
    min := Max(min, 0)
    return min >= 1440 ? (min // 1440) " d " Mod(min // 60, 24) " h"
         : min >= 60   ? (min // 60) " h " Mod(min, 60) " min"
         : min " min"
}

; Windows build: "Win11 x64 23H2 22631.4602" - the revision (UBR) grows with each monthly
; cumulative update and changes only after the restart; "reboot pending" = an update
; is installed and waits for it (Windows Update or component servicing flag)
RunBuild(ip) {
    static ps := "
    (
    $ErrorActionPreference = 'SilentlyContinue'
    $k = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $os = if ($k.InstallationType -eq 'Server') { 'Server' } elseif ([int]$k.CurrentBuild -ge 22000) { 'Win11' } else { 'Win10' }
    $ver = if ($k.DisplayVersion) { $k.DisplayVersion } else { $k.ReleaseId }
    $rb = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
          (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
    $arch = switch ($env:PROCESSOR_ARCHITECTURE) { 'AMD64' { 'x64' } 'ARM64' { 'ARM64' } default { 'x86' } }
    'BUILD|{0} {1}|{2}|{3}|{4}|{5}' -f $os, $arch, $ver, $k.CurrentBuild, $k.UBR, $rb
    )"
    return StartToFile(PsExecPS(ip, ps), OutFile("build", ip))
}

BuildResult(code, ip, &txt) {
    if !RegExMatch(TakeOut("build", ip), "BUILD\|([\w ]*)\|(\w*)\|(\d+)\|(\d*)\|(\w+)", &m) {
        txt := "failed (" code ")"
        return false
    }
    txt := (m[5] = "True" ? "reboot pending, " : "") Trim(m[1] " " m[2]) " " m[3] (m[4] != "" ? "." m[4] : "")
    return true
}

; Office accounts of the users logged on now: the e-mails Office keeps in each
; loaded profile (HKU\<SID>\...\Office\16.0\Common\Identity\Identities)
RunOffice(ip) {
    static ps := "
    (
    $ErrorActionPreference = 'SilentlyContinue'
    $m = Get-ChildItem Registry::HKEY_USERS | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } | ForEach-Object {
        Get-ChildItem ('Registry::' + $_.Name + '\Software\Microsoft\Office\16.0\Common\Identity\Identities') |
            ForEach-Object { (Get-ItemProperty $_.PSPath).EmailAddress } }
    'OFFICE|' + (($m | Where-Object { $_ } | Sort-Object -Unique) -join ', ')
    )"
    return StartToFile(PsExecPS(ip, ps), OutFile("office", ip))
}

OfficeResult(code, ip, &txt) {
    if !RegExMatch(TakeOut("office", ip), "OFFICE\|([^\r\n]*)", &m) {
        txt := "failed (" code ")"
        return false
    }
    txt := m[1] != "" ? m[1] : "no Office account"
    return true
}

; Logged-on user: "query user" for the sessions, plus the Security log for the last time
; each user typed the password: event 4624, logon type 2 = logon, 7 = unlock (after
; Win+L), 10 = RDP logon / reconnect, 11 = cached (e.g. an unlock without the domain). Logon auditing is on by
; default. Up to 300 newest such events are read; DWM-* / UMFD-* are system logons.
RunUser(ip) {
    static ps := "
    (
    $ErrorActionPreference = 'SilentlyContinue'
    query.exe user
    Get-Process LogonUI | ForEach-Object { 'LOCK|' + $_.SessionId }      # lock screen is shown there
    'BOOT|{0:yyyyMMddHHmmss}' -f (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    $x = '*[System[EventID=4624] and EventData[Data[@Name=''LogonType'']=''2'' or Data[@Name=''LogonType'']=''7'' or Data[@Name=''LogonType'']=''10'' or Data[@Name=''LogonType'']=''11'']]'
    $seen = @{}
    Get-WinEvent -LogName Security -FilterXPath $x -MaxEvents 300 | ForEach-Object {
        $u = $_.Properties[5].Value; $t = $_.Properties[8].Value      # TargetUserName, LogonType
        if ($u -and $u -notmatch '^(DWM|UMFD)-' -and -not $seen[$u]) {
            $seen[$u] = 1
            'LAST|{0}|{1}|{2:yyyyMMddHHmmss}' -f $u, $t, $_.TimeCreated
        }
    }
    )"
    return StartToFile(PsExecPS(ip, ps), OutFile("user", ip))
}

; "query user" output: a header line (in the Windows language), then one line per
; session, the user name is the first word (">" marks the current session), the last
; column is the logon time. "LAST|user|type|time" lines: the last password entry.
; "LOCK|id": sessions where the lock screen is up. Result: "ivanov (locked, unlock
; 23.12.2026 10:05)" - state now (active / locked / disconnected) and the last password
; entry; without a log entry - the session logon time as that Windows writes it.
UserResult(code, ip, &txt) {
    text := TakeOut("user", ip, "CP" DllCall("GetOEMCP", "uint"))   ; console code page
    ; a log entry older than the last boot is stale (e.g. logon auditing was turned off)
    last := Map(), last.CaseSense := "Off"
    boot := RegExMatch(text, "BOOT\|(\d{14})", &b) ? b[1] : ""
    Loop Parse text, "`n", "`r"
        if RegExMatch(A_LoopField, "^LAST\|([^|]+)\|(\d+)\|(\d{14})", &m) && (boot = "" || m[3] >= boot)
            last[m[1]] := (m[2] = 2 ? "logon " : m[2] = 10 ? "RDP " : "unlock ") FormatTime(m[3], "dd.MM.yyyy HH:mm")
    locks := Map()                          ; sessions with the lock screen (LogonUI.exe) up
    Loop Parse text, "`n", "`r"
        if RegExMatch(A_LoopField, "^LOCK\|(\d+)", &m)
            locks[m[1]] := true
    txt := "", seen := Map(), first := true
    Loop Parse text, "`n", "`r" {
        if (line := Trim(A_LoopField, " >`t")) = "" || line ~= "^(LAST|BOOT|LOCK)\|"
            continue
        if first {                          ; the header
            first := false
            continue
        }
        tok := StrSplit(RegExReplace(line, "\s+", " "), " ")
        name := tok[1]
        ; a session without a SESSIONNAME (the ID right after the user name) is disconnected
        disc := tok.Length > 1 && IsInteger(tok[2])
        id := disc ? tok[2] : tok.Length > 2 ? tok[3] : ""
        st := disc ? "disconnected" : locks.Has(id) ? "locked" : "active"
        if last.Has(name)
            t := " (" st ", " last[name] ")"
        else
            t := RegExMatch(line, "(\d{1,4}[./-]\d{1,2}[./-]\d{1,4}\s+\d{1,2}:\d{2}(?:\s*[AP]M)?)\s*$", &m)
                ? " (" st ", logon " m[1] ")" : " (" st ")"
        if !seen.Has(name)
            seen[name] := true, txt .= (txt = "" ? "" : ", ") name t
    }
    if txt != ""
        return true
    txt := code <= 1 ? "nobody logged on" : "failed (" code ")"
    return code <= 1
}

; Only IPv4/IPv6 characters are allowed - protects the command line from junk in the CSV
IsSafeIp(ip) => RegExMatch(ip, "^[0-9A-Fa-f.:]+$")

; ===== NETBIOS NAME (node status request, same as "nbtstat -A ip") =====
; Non-blocking UDP socket for all requests of one job (0 on failure)
NbOpen() {
    s := DllCall("ws2_32\socket", "int", 2, "int", 2, "int", 17, "ptr")   ; AF_INET, DGRAM, UDP
    if s = -1
        return 0
    mode := 1
    DllCall("ws2_32\ioctlsocket", "ptr", s, "int", 0x8004667E, "uint*", &mode)   ; FIONBIO
    return s
}

NbSend(s, ip) {
    static pkt := 0
    if !pkt {                                       ; 50-byte NBSTAT query for name "*"
        pkt := Buffer(50, 0)
        NumPut("uchar", 0x13, pkt, 0), NumPut("uchar", 0x37, pkt, 1)   ; transaction id
        NumPut("uchar", 1, pkt, 5)                  ; QDCOUNT = 1 (big-endian)
        NumPut("uchar", 0x20, pkt, 12)              ; name length 32
        enc := "CK" . StrReplace(Format("{:30}", ""), " ", "A")      ; "*" + 15 zero bytes, encoded
        Loop 32
            NumPut("uchar", Ord(SubStr(enc, A_Index, 1)), pkt, 12 + A_Index)
        NumPut("uchar", 0x21, pkt, 47)              ; type NBSTAT
        NumPut("uchar", 0x01, pkt, 49)              ; class IN
    }
    addr := DllCall("ws2_32\inet_addr", "astr", ip, "uint")
    if addr = 0xFFFFFFFF
        return false
    sa := Buffer(16, 0)                             ; sockaddr_in
    NumPut("ushort", 2, sa, 0)
    NumPut("ushort", DllCall("ws2_32\htons", "ushort", 137, "ushort"), sa, 2)
    NumPut("uint", addr, sa, 4)
    return DllCall("ws2_32\sendto", "ptr", s, "ptr", pkt, "int", 50, "int", 0, "ptr", sa, "int", 16) = 50
}

; Reads all answers waiting on the socket into nbName. Returns true if any name arrived.
NbReceive(s) {
    static buf := Buffer(1024), from := Buffer(16)
    got := false
    Loop 1000 {
        fromLen := 16
        n := DllCall("ws2_32\recvfrom", "ptr", s, "ptr", buf, "int", buf.Size, "int", 0
            , "ptr", from, "int*", &fromLen)
        if n < 0 {
            ; 10054 = ICMP "port unreachable" from some host - skip it and keep reading
            if DllCall("ws2_32\WSAGetLastError") = 10054
                continue
            break                                   ; 10035 = nothing more to read
        }
        if n < 57
            continue
        ip := NumGet(from, 4, "uchar") "." NumGet(from, 5, "uchar") "."
            . NumGet(from, 6, "uchar") "." NumGet(from, 7, "uchar")
        ; Answer: 56-byte header, name count, then 18-byte entries (15 name + suffix + 2 flags),
        ; then the statistics starting with the MAC (unit ID) of the adapter that answered.
        ; The computer name is the unique (non-group) entry with suffix 0x00.
        cnt := NumGet(buf, 56, "uchar"), mo := 57 + cnt * 18
        if mo + 6 <= n {
            mac := ""
            Loop 6
                mac .= (A_Index > 1 ? "-" : "") Format("{:02X}", NumGet(buf, mo + A_Index - 1, "uchar"))
            if mac != "00-00-00-00-00-00" {
                nbMac[ip] := mac
                if job && job.mode = "mac" && resMap.Has(ip)
                    resMap[ip] := mac, got := true
            }
        }
        Loop cnt {
            off := 57 + (A_Index - 1) * 18
            if off + 18 > n
                break
            if NumGet(buf, off + 15, "uchar") = 0 && !(NumGet(buf, off + 16, "uchar") & 0x80) {
                nbName[ip] := RTrim(StrGet(buf.Ptr + off, 15, "CP0"), " ")   ; names are padded with spaces
                got := true
                break
            }
        }
    }
    return got
}

; ===== TASKS =====
; Tasks in the root of the Task Scheduler library = the files right in
; \Windows\System32\Tasks (the Microsoft\... subfolders are not counted):
; "5: name, name, ..."; read only
TasksAt(ip, &txt) {
    dir := "\\" ip "\C$\Windows\System32\Tasks"
    if !DirExist(dir) {
        txt := "no access"
        return false
    }
    n := 0, names := ""
    Loop Files dir "\*", "F"
        n++, names .= (n > 1 ? ", " : "") A_LoopFileName
    txt := n ? n ": " names : "0"
    return true
}

; ===== FREE SPACE ===== on \\ip\c$ ("75.8 GB"); read only
FreeAt(ip, &txt) {
    free := 0
    if !DllCall("GetDiskFreeSpaceExW", "str", "\\" ip "\c$\", "int64*", &free, "ptr", 0, "ptr", 0) {
        txt := ErrText(A_LastError)
        return false
    }
    txt := Format("{:.1f} GB", free / 1073741824)
    return true
}

; Non-blocking TCP connect with a timeout (IPv4). True if the port accepts connections.
PortOpen(ip, port, timeoutMs) {
    addr := DllCall("ws2_32\inet_addr", "astr", ip, "uint")
    if addr = 0xFFFFFFFF                                    ; INADDR_NONE
        return false
    s := DllCall("ws2_32\socket", "int", 2, "int", 1, "int", 6, "ptr")   ; AF_INET, STREAM, TCP
    if s = -1                                               ; INVALID_SOCKET
        return false
    mode := 1
    DllCall("ws2_32\ioctlsocket", "ptr", s, "int", 0x8004667E, "uint*", &mode)   ; FIONBIO
    sa := Buffer(16, 0)                                     ; sockaddr_in
    NumPut("ushort", 2, sa, 0)                              ; AF_INET
    NumPut("ushort", DllCall("ws2_32\htons", "ushort", port, "ushort"), sa, 2)
    NumPut("uint", addr, sa, 4)
    DllCall("ws2_32\connect", "ptr", s, "ptr", sa, "int", 16)

    fdW := Buffer(A_PtrSize * 65, 0)                        ; fd_set for "connected"
    fdE := Buffer(A_PtrSize * 65, 0)                        ; fd_set for "failed"
    for fd in [fdW, fdE] {
        NumPut("uint", 1, fd, 0)                            ; fd_count
        NumPut("ptr", s, fd, A_PtrSize)                     ; fd_array[0]
    }
    tv := Buffer(8, 0)                                      ; timeval
    NumPut("int", timeoutMs // 1000, tv, 0)
    NumPut("int", Mod(timeoutMs, 1000) * 1000, tv, 4)
    n := DllCall("ws2_32\select", "int", 0, "ptr", 0, "ptr", fdW, "ptr", fdE, "ptr", tv)
    ok := n > 0 && NumGet(fdW, 0, "uint") = 1
    DllCall("ws2_32\closesocket", "ptr", s)
    return ok
}

; ===== LIST: COLORS / STATUS / COPY =====
; Background = ping/free result, blue text = another computer answers on this IP
LV_CustomDraw(ctrl, lParam) {
    static offStage := A_PtrSize * 3                 ; NMCUSTOMDRAW.dwDrawStage
    static offItem  := A_PtrSize = 8 ? 56 : 36       ; NMCUSTOMDRAW.dwItemSpec
    static offText  := A_PtrSize = 8 ? 80 : 48       ; NMLVCUSTOMDRAW.clrText (+4 = clrTextBk)
    stage := NumGet(lParam, offStage, "uint")
    if stage = 0x1                                   ; CDDS_PREPAINT
        return 0x20                                  ; CDRF_NOTIFYITEMDRAW
    if stage != 0x10001                              ; not CDDS_ITEMPREPAINT
        return 0
    row := NumGet(lParam, offItem, "uptr") + 1
    if row > shown.Length
        return 0
    h := shown[row], res := 0
    if state.Has(k := Key(h)) {
        NumPut("uint", state[k] ? COLOR_OK : COLOR_FAIL, lParam, offText + 4)
        res := 0x2                                   ; CDRF_NEWFONT
    }
    if OtherHost(h) {
        NumPut("uint", COLOR_OTHER, lParam, offText)
        res := 0x2
    }
    return res
}

; Double click copies the clicked cell as is.
; For blue rows the real name is copied.
LV_DblClick(ctrl, lParam) {
    row := NumGet(lParam, A_PtrSize * 3, "int") + 1       ; NMITEMACTIVATE.iItem
    col := NumGet(lParam, A_PtrSize * 3 + 4, "int") + 1   ; NMITEMACTIVATE.iSubItem
    if row < 1 || row > shown.Length || col < 1
        return
    h := shown[row]
    v := col = 1 ? ShownName(h) : col = 2 ? h.ip : ResText(h)
    if v = ""
        return
    A_Clipboard := v
    ToolTip("Copied!")                      ; short confirmation at the cursor
    SetTimer(() => ToolTip(), -500)
}

; Makes the ListView header font bold (same face and size as the list)
SetHeaderBold(ctrl) {
    static hBold := 0
    hHdr  := SendMessage(0x101F, 0, 0, ctrl)          ; LVM_GETHEADER
    hFont := SendMessage(0x31, 0, 0, ctrl)            ; WM_GETFONT
    lf := Buffer(92, 0)                               ; LOGFONTW
    DllCall("GetObjectW", "ptr", hFont, "int", lf.Size, "ptr", lf)
    NumPut("int", 700, lf, 16)                        ; lfWeight = FW_BOLD
    hBold := DllCall("CreateFontIndirectW", "ptr", lf, "ptr")
    SendMessage(0x30, hBold, 1, hHdr)                 ; WM_SETFONT
}

RedrawList() {
    DllCall("InvalidateRect", "ptr", lv.Hwnd, "ptr", 0, "int", 1)
}

; Menus are enabled only when a file is loaded and no job is running
SetButtons() {
    idle := !job, loaded := idle && csvPath != ""
    for name, on in Map("&Account", idle, "Mass &get", loaded, "&Mass commands", loaded)
        on ? mb.Enable(name) : mb.Disable(name)
    for name, on in Map("&Open`tCtrl+O", idle, "&Refresh`tCtrl+R", loaded, "&Export...", loaded)
        on ? fm.Enable(name) : fm.Disable(name)
    DllCall("DrawMenuBar", "ptr", g.Hwnd)
    btnPing.Enabled := loaded
}

UpdateStatus() {
    if csvPath = "" {
        Loop 4
            sb.SetText("", A_Index)
        return
    }
    r := RowSummary()
    sb.SetText(" Shown " lv.GetCount() " of " hosts.Length " (" UniqueIps() " unique IPs)", 1)
    sb.SetText(" " (!job ? r.main : job.cancel ? "stopping..." : job.mode " " job.done " / " job.queue.Length
        . "  (" FormatTime(DateAdd(20000101, (A_TickCount - job.start) // 1000, "Seconds"), "m:ss") ")"), 2)
    sb.SetText(r.other ? " other host " r.other : "", 3)
    sb.SetText(SelectedText(), 4)
}

; "Selected 3 (15.6 GB)": 2+ selected rows; the sizes in their Mass Result (Delete,
; free space) are summed, each IP once
SelectedText() {
    static UNIT := Map("KB", 1024, "MB", 1048576, "GB", 1073741824)
    n := 0, bytes := 0, sized := false, seen := Map(), row := 0
    while row := lv.GetNext(row) {
        n++
        h := shown[row]
        if !seen.Has(k := Key(h)) && RegExMatch(ResText(h), "([\d.]+) (KB|MB|GB)\b", &m) {
            seen[k] := true, sized := true
            bytes += m[1] * UNIT[m[2]]
        }
    }
    return n < 2 ? "" : " Selected " n (sized ? " (" FmtSize(bytes) ")" : "")
}

; Counts the VISIBLE rows by their current state, so the numbers always add up to "Shown"
; (each row counted, even if several rows share one IP)
RowSummary() {
    good := 0, bad := 0, unchecked := 0, other := 0
    for h in shown {
        if IsMe(h.ip)                       ; this PC is never checked - not counted
            continue
        if !state.Has(k := Key(h))
            unchecked++
        else if state[k]
            good++
        else
            bad++
        if OtherHost(h)
            other++
    }
    if !good && !bad                        ; nothing checked yet
        return {main: "", other: other}
    s := (lastMode = "ping" ? "online " good ", offline " bad : lastMode " OK " good ", failed " bad)
    if unchecked
        s .= ", not checked " unchecked
    if lastMode != "ping" && lastTime
        s .= "  (" FmtDuration(lastTime) ")"
    return {main: s, other: other}
}

; 134000 -> "2 min 14 s"
FmtDuration(ms) {
    sec := Round(ms / 1000)
    return sec < 60 ? sec " s"
         : sec < 3600 ? (sec // 60) " min " Mod(sec, 60) " s"
         : (sec // 3600) " h " Mod(sec // 60, 60) " min"
}

; Progress on the taskbar button (ITaskbarList3), like Explorer when copying.
; TaskbarProgress(done, total) shows it, TaskbarProgress() removes it.
TaskbarProgress(done := -1, total := 0) {
    static tbl := 0
    try {
        if !tbl {
            tbl := ComObject("{56FDF344-FD6D-11d0-958A-006097C9A090}"     ; CLSID_TaskbarList
                           , "{EA1AFB91-9E28-4B86-90E9-9E9F8A5EEFAF}")    ; IID_ITaskbarList3
            ComCall(3, tbl)                                               ; HrInit
        }
        if done < 0 {
            ComCall(10, tbl, "ptr", g.Hwnd, "int", 0)                     ; SetProgressState: TBPF_NOPROGRESS
            return
        }
        ComCall(10, tbl, "ptr", g.Hwnd, "int", 2)                         ; TBPF_NORMAL
        ComCall(9, tbl, "ptr", g.Hwnd, "uint64", done, "uint64", Max(total, 1))   ; SetProgressValue
    }
}

; ===== CONTEXT MENU (right click on a row) =====
; Right click on the column headers: size the column / all columns to fit (like Explorer).
; Returns false if the mouse is not over the headers.
HeaderMenu() {
    ; The header click can reach both the ListView and the window ContextMenu handlers,
    ; one right after the other: ignore a call that comes just after the menu closed
    static closedAt := 0
    hHdr := SendMessage(0x101F, 0, 0, lv)           ; LVM_GETHEADER
    pt := Buffer(8), rc := Buffer(16)
    DllCall("GetCursorPos", "ptr", pt)
    DllCall("ScreenToClient", "ptr", hHdr, "ptr", pt)
    DllCall("GetClientRect", "ptr", hHdr, "ptr", rc)
    x := NumGet(pt, 0, "int"), y := NumGet(pt, 4, "int")
    if x < 0 || y < 0 || x >= NumGet(rc, 8, "int") || y >= NumGet(rc, 12, "int")
        return false
    if A_TickCount - closedAt < 300                 ; the same click, second handler
        return true
    hti := Buffer(16, 0)                            ; HDHITTESTINFO
    NumPut("int", x, hti, 0), NumPut("int", y, hti, 4)
    col := SendMessage(0x1206, 0, hti, hHdr) + 1    ; HDM_HITTEST, 0 = no column
    m := Menu()
    m.Add("Size column to fit", (*) => FitCols(col))
    m.Add("Size all columns to fit", (*) => FitCols(1, 2, 3))
    if col < 1 || col > COLS.Length
        m.Disable("Size column to fit")
    m.Show()
    closedAt := A_TickCount
    return true

    ; Width = content or header text, whichever is wider. ("AutoHdr" is not used: for
    ; the last column it fills all the remaining width.)
    ; (parameter is not named "cols": AHK names ignore case, it would hide the global COLS)
    FitCols(nums*) {
        global colsFitted := true                   ; window resize keeps these widths
        for c in nums {
            lv.ModifyCol(c, "Auto")
            w := SendMessage(0x101D, c - 1, 0, lv)  ; LVM_GETCOLUMNWIDTH
            hdr := ColHeader(c)
            hw := Round(SendMessage(0x1057, 0, StrPtr(hdr), lv) * 1.15) + 24   ; LVM_GETSTRINGWIDTH, bold
            lv.ModifyCol(c, Max(w, hw))
        }
    }
}

; Built on every right click, so changes of [CustomMenu] (Ctrl+R) apply at once
LV_ContextMenu(ctrl, row, isRightClick, x, y) {
    if isRightClick && HeaderMenu()                 ; the click was on the column headers
        return
    if row < 1 || row > shown.Length
        return
    cur := shown[row]
    cm := Menu()
    cm.Add("Open C$`tEnter", (*) => OpenAdminShare(cur))
    cm.Default := "Open C$`tEnter"                     ; bold, also on Enter (RowDefaultAction)
    cm.Add("Check WU", (*) => CheckWsus(cur))
    cm.Add("Installed programs", (*) => ShowPrograms(cur))
    dot := PsExecDot()                          ; blue / red: PsExec found or not
    cm.SetIcon("Check WU", dot)
    cm.SetIcon("Installed programs", dot)
    for c in CUSTOM_COMMANDS {
        if c[1] = "-"
            cm.Add()
        else                                    ; Bind: each item keeps its own command
            cm.Add(c[1], ((cmd, *) => RunCustom(cur, cmd)).Bind(c[2]))
        if c[1] != "-" && InStr(c[2], "%PsExec%")
            cm.SetIcon(c[1], dot)
    }
    cm.Show(x, y)
}

; Enter in the list: the default (bold) item of the right-click menu for the focused row
RowDefaultAction() {
    if (row := lv.GetNext(0, "F")) && row <= shown.Length
        OpenAdminShare(shown[row])
}

; Name to connect to: the real name for blue rows, else the FQDN from the list, else the IP
Target(h) {
    ; Other user: always the IP - the logon is made to \\IP, names would need their own
    if altUser != "" {
        if h.ip = "" {
            MsgBox("The IP of " h.fqdn " is not known yet - ping it first.", "IP Commander", "Icon!")
            return ""
        }
        if (e := AltConnect(h.ip)) != "" {
            MsgBox("Cannot log on to " h.ip " as " altUser ": " e, "IP Commander", "Icon!")
            return ""
        }
        return h.ip
    }
    t := ShownName(h) != "" ? ShownName(h) : h.ip
    ; Only name/IP characters - the value goes into a command line
    if !RegExMatch(t, "^[A-Za-z0-9._:-]+$") {
        MsgBox("Unusable computer name: " t, "IP Commander", "Icon!")
        return ""
    }
    return t
}

; Opens \\host\C$ in a new tab of the active panel of a running Total Commander,
; otherwise in Explorer
OpenAdminShare(h) {
    if (t := Target(h)) = ""
        return
    if hwnd := WinExist("ahk_class TTOTAL_CMD ahk_exe TOTALCMD64.EXE") {
        ; /O = running instance, /T = new tab, /S + /L = source (active) panel
        Run('"' WinGetProcessPath(hwnd) '" /O /T /S /L="\\' t '\C$"')
        WinActivate(hwnd)
    } else
        Run('explorer.exe "\\' t '\C$\"')
}

; Offers to download PsExec into the program folder; returns its path ("" = not done)
AskDownloadPsExec() {
    url := "https://live.sysinternals.com/" PSEXEC_EXE
    dst := A_ScriptDir "\" PSEXEC_EXE
    if MsgBox(PSEXEC_EXE " was not found next to the script or in PATH.`n`n"
        . "Download it into the program folder?`n" url, "IP Commander", "YesNo Icon?") != "Yes"
        return ""
    tmp := dst ".tmp"
    try {
        Download(url, tmp)
        f := FileOpen(tmp, "r"), mz := f.Read(2) = "MZ", f.Close()  ; a real .exe, not an error page
        if !mz
            throw Error("the downloaded file is not a program")
        FileMove(tmp, dst, true)
    } catch as e {
        try FileDelete(tmp)
        MsgBox("Could not download " PSEXEC_EXE ":`n" e.Message, "IP Commander", "Icon!")
        return ""
    }
    MarkPsExecItems()                       ; dots in Mass commands turn blue
    return dst
}

; Finds PsExec (psexecPath); offers the download if missing. False = not available.
EnsurePsExec() {
    global psexecPath
    return (psexecPath := FindPsExec()) != "" || (psexecPath := AskDownloadPsExec()) != ""
}

; PsExec with the common options; -r = own service name on the remote side.
; The path is quoted only if it has spaces (extra quotes confuse "cmd /k").
PsExecCmd() => (InStr(psexecPath, " ") ? '"' psexecPath '"' : psexecPath) ' -accepteula -nobanner -r ' PSEXEC_SVC

; PsExec command line that runs a PowerShell script as SYSTEM on \\target
; (-EncodedCommand: no quoting problems; -InputFormat None: else it waits for stdin)
PsExecPS(target, ps) => PsExecCmd() ' \\' target ' -s powershell.exe -NoProfile -NonInteractive'
    . ' -InputFormat None -EncodedCommand ' Base64Utf16(ps)

; Custom command from CUSTOM_COMMANDS: placeholders filled in, then started as written
RunCustom(h, cmd) {
    if altUser != "" && Target(h) = ""           ; Other user: log on first
        return
    cmd := RegExReplace(cmd, "i)^ShellExecute:")
    if InStr(cmd, "%HostName%") {
        if (t := Target(h)) = ""
            return
        cmd := StrReplace(cmd, "%HostName%", t)
    }
    if InStr(cmd, "%IP%") {
        if !IsSafeIp(h.ip) {
            MsgBox("Unusable IP: " h.ip, "IP Commander", "Icon!")
            return
        }
        cmd := StrReplace(cmd, "%IP%", h.ip)
    }
    if InStr(cmd, "%PsExec%") {
        if !EnsurePsExec()
            return
        cmd := StrReplace(cmd, "%PsExec%", PsExecCmd())
    }
    try Run(cmd)
    catch as e
        MsgBox("Cannot run:`n" cmd "`n`n" e.Message, "IP Commander", "Icon!")
}

; Installed programs of the remote computer (what "Programs and Features" shows: 64- and
; 32-bit, plus the ones installed per user; system components and updates left out),
; in a window: Name | Version. Read in the background - the window opens when done.
ShowPrograms(h) {
    static ps := "
    (
    $ErrorActionPreference = 'SilentlyContinue'
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $k = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
           'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $k += Get-ChildItem Registry::HKEY_USERS | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' } |
        ForEach-Object { 'Registry::' + $_.Name + '\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' }
    Get-ItemProperty $k | Where-Object { $_.DisplayName -and $_.SystemComponent -ne 1 -and -not $_.ParentKeyName } |
        ForEach-Object { 'APP|' + $_.DisplayName.Trim() + '|' + $_.DisplayVersion } | Sort-Object -Unique
    )"
    if (t := Target(h)) = "" || !EnsurePsExec()
        return
    name := ShownName(h) != "" ? ShownName(h) : h.ip
    if !hProc := StartToFile(PsExecPS(t, ps), OutFile("apps", t))
        return MsgBox("Cannot start PsExec.", "IP Commander", "Icon!")
    ToolTip("Reading the installed programs of " name "...")
    SetTimer(Done, 300)

    Done() {
        if (code := ProcDone(hProc)) = ""
            return
        SetTimer(Done, 0)
        ToolTip()
        apps := []
        Loop Parse TakeOut("apps", t, "UTF-8"), "`n", "`r"
            if RegExMatch(A_LoopField, "^APP\|([^|]*)\|(.*)$", &m)
                apps.Push([m[1], m[2]])
        if !apps.Length
            return MsgBox("Could not read the programs of " name " (" code ").", "IP Commander", "Icon!")
        pg := Gui("+Resize", "Installed programs - " name)
        pg.SetFont("s10", "Segoe UI")
        ef := pg.Add("Edit", "w640")                ; filter, same rules as the main one
        SendMessage(0x1501, true, StrPtr("Filter: part of the name or version, * = wildcard, comma = OR"), ef)   ; EM_SETCUEBANNER
        lv2 := pg.Add("ListView", "w640 h520", ["Name", "Version"])
        ef.OnEvent("Change", Fill)
        Fill()
        lv2.ModifyCol(2, "Auto")                    ; Version: by its content (not AutoHdr:
        w2 := Min(Max(SendMessage(0x101D, 1, 0, lv2), 80), 160)   ; fills the rest); a very long
                                                ; version is cut, the name matters more
        lv2.ModifyCol(2, w2)
        FitName()
        pg.OnEvent("Escape", Close)
        pg.OnEvent("Close", Close)
        pg.OnEvent("Size", Resize)
        pg.Show()
        progWins[pg.Hwnd] := lv2

        Close(*) {
            progWins.Delete(pg.Hwnd)
            pg.Destroy()
        }

        Fill(*) {
            tokens := ParseFilter(ef.Value)
            lv2.Opt("-Redraw")
            lv2.Delete()
            for a in apps
                if MatchText(a[1] " " a[2], tokens)
                    lv2.Add(, a[1], a[2])
            lv2.Opt("+Redraw")
            pg.Title := "Installed programs - " name " (" (lv2.GetCount() < apps.Length ? lv2.GetCount() " of " : "") apps.Length ")"
        }

        Resize(gg, mm, w, hh) {
            if mm = -1
                return
            ef.Move(, , w - 20)
            lv2.GetPos(, &y)
            lv2.Move(, , w - 20, hh - y - 10)
            FitName()
        }

        FitName() {                             ; Name = client width minus Version
            rc := Buffer(16)
            DllCall("GetClientRect", "ptr", lv2.Hwnd, "ptr", rc)
            lv2.ModifyCol(1, NumGet(rc, 8, "int") - w2)
        }
    }
}

; Windows Update / WSUS state of the remote computer, printed as text in a console
; (PowerShell via PsExec; read only)
CheckWsus(h) {
    if (t := Target(h)) = "" || !EnsurePsExec()
        return
    ps := "
    (
    $ErrorActionPreference = 'SilentlyContinue'
    $ProgressPreference = 'SilentlyContinue'
    function D($d) { if ($d -and $d.Year -gt 2000) { '{0:dd.MM.yyyy HH:mm}' -f $d.ToLocalTime() } else { '-' } }
    $p  = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    $wu = Get-ItemProperty $p
    $au = Get-ItemProperty ($p + '\AU')
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $os = Get-CimInstance Win32_OperatingSystem
    $r  = (New-Object -ComObject Microsoft.Update.AutoUpdate).Results
    $sv = Get-Service wuauserv
    $kb = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Boot'; Id=27} -MaxEvents 1
    $hb = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power').HiberbootEnabled
    $se = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $hi = @($se.QueryHistory(0, [Math]::Min(300, $se.GetTotalHistoryCount())) | Where-Object { $_.Title -match 'KB\d+' -and $_.Title -notmatch 'Security Intelligence|Definition Update' } | Select-Object -First 5)
    $rb = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
    $o = [ordered]@{}
    $o['Computer']       = $env:COMPUTERNAME
    $o['OS']             = '{0} {1} (build {2}.{3})' -f $os.Caption, $cv.DisplayVersion, $cv.CurrentBuild, $cv.UBR
    $o['Last power on']  = D $kb.TimeCreated
    $o['Last restart']   = D $os.LastBootUpTime
    $o['Fast startup']   = @('off', 'on')[[int]($hb -eq 1)]
    $o['WSUS server']    = $wu.WUServer
    $o['Target group']   = @('not set (assigned on the WSUS server)', $wu.TargetGroup)[[int][bool]$wu.TargetGroup]
    $o['Use WSUS']       = @('no', 'yes')[[int]($au.UseWUServer -eq 1)]
    $o['Last search']    = D $r.LastSearchSuccessDate
    $o['Last install']   = D $r.LastInstallationSuccessDate
    $o['Reboot pending'] = @('no', 'YES')[[int]$rb]
    $o['WU service']     = '{0} ({1})' -f $sv.Status, $sv.StartType
    ''
    $o.GetEnumerator() | ForEach-Object { '{0,-16}{1}' -f ($_.Key + ':'), $_.Value }
    ''
    'Last KB updates (Store apps and Defender definitions skipped):'
    $rc = @{0='-'; 1='running'; 2='OK'; 3='ERRORS'; 4='FAILED'; 5='aborted'}
    foreach ($u in $hi) {
        $t = $u.Title
        if ($t.Length -gt 75) { $t = $t.Substring(0, 72) + '...' }
        if ($u.ResultCode -ge 3) { $t += ' [0x{0:X8}]' -f $u.HResult }
        '  {0}  {1,-7} {2}' -f (D $u.Date), $rc[[int]$u.ResultCode], $t
    }
    if (-not $hi) { '  -' }
    ''
    )"
    Run('"' A_ComSpec '" /k "title WU - ' t ' & ' PsExecPS(t, ps) '"')
}

; Base64 of the UTF-16LE bytes of a string (format of PowerShell -EncodedCommand)
Base64Utf16(str) {
    bytes := StrLen(str) * 2
    buf := Buffer(bytes + 2, 0)
    StrPut(str, buf, "UTF-16")
    flags := 0x40000001                     ; CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF
    n := 0
    DllCall("crypt32\CryptBinaryToStringW", "ptr", buf, "uint", bytes, "uint", flags, "ptr", 0, "uint*", &n)
    out := Buffer(n * 2, 0)
    DllCall("crypt32\CryptBinaryToStringW", "ptr", buf, "uint", bytes, "uint", flags, "ptr", out, "uint*", &n)
    return StrGet(out, n, "UTF-16")
}

; PsExec items get a dot: blue = PsExec64.exe found, red = not found (offers download).
; (Standard menus cannot color the item text; a colored icon keeps the native look.)
; Right before a menu opens: PsExec dots up to date; Selection items only with a selection
MenuPopup(wp, *) {
    if wp = mg.Handle || wp = cmm.Handle
        MarkPsExecItems()
    else if wp = cpm.Handle {
        any := lv.GetCount("S") > 0
        for name in ["Copy &line(s)`tCtrl+C", "Copy &name", "Copy &IP", "Copy &Mass Result"]
            any ? cpm.Enable(name) : cpm.Disable(name)
    }
}

MarkPsExecItems() {
    dot := PsExecDot()
    for name in ["Get &logged-on user", "Get &Office logged-on", "Get &uptime", "Get &build"]
        mg.SetIcon(name, dot)
    cmm.SetIcon("Send &message...", dot)
    cmm.SetIcon("&Execute...", dot)
}

PsExecDot() {
    static blue := "", red := ""
    if blue = ""
        blue := "HICON:*" DotIcon(0x1E6FD9), red := "HICON:*" DotIcon(0xD93025)
    return FindPsExec() != "" ? blue : red
}

; Round anti-aliased dot icon (rgb = 0xRRGGBB), menu icon size for the screen DPI
DotIcon(rgb) {
    n := Round(16 * A_ScreenDPI / 96)
    bi := Buffer(40, 0)                                 ; BITMAPINFOHEADER, top-down 32 bpp
    NumPut("uint", 40, "int", n, "int", -n, "ushort", 1, "ushort", 32, bi)
    hbm := DllCall("CreateDIBSection", "ptr", 0, "ptr", bi, "uint", 0, "ptr*", &bits := 0, "ptr", 0, "uint", 0, "ptr")
    c := n / 2, r := n * 0.3
    loop n {
        y := A_Index - 1
        loop n {
            x := A_Index - 1
            d := Sqrt((x + 0.5 - c) ** 2 + (y + 0.5 - c) ** 2)
            a := Max(0, Min(1, r + 0.5 - d))
            NumPut("uint", (Round(a * 255) << 24) | rgb, bits, (y * n + x) * 4)
        }
    }
    hMask := DllCall("CreateBitmap", "int", n, "int", n, "uint", 1, "uint", 1, "ptr", 0, "ptr")
    ii := Buffer(8 + 3 * A_PtrSize, 0)                  ; ICONINFO
    NumPut("int", 1, ii)                                ; fIcon
    NumPut("ptr", hMask, "ptr", hbm, ii, 8 + A_PtrSize)
    hIcon := DllCall("CreateIconIndirect", "ptr", ii, "ptr")
    DllCall("DeleteObject", "ptr", hbm), DllCall("DeleteObject", "ptr", hMask)
    return hIcon
}

FindPsExec() => FileExist(A_ScriptDir "\" PSEXEC_EXE) ? A_ScriptDir "\" PSEXEC_EXE : FindInPath(PSEXEC_EXE)

; Full path of a file in one of the PATH folders, or ""
FindInPath(file) {
    for dir in StrSplit(EnvGet("PATH"), ";") {
        dir := Trim(dir, ' "')
        if dir != "" && FileExist(path := RTrim(dir, "\") "\" file)
            return path
    }
    return ""
}

; Ctrl+C: copies the selected rows as shown, columns separated by TAB, one row per line
; Selected rows to the clipboard: col 0 = whole rows, cells as shown, TAB-separated
; (pastes into Excel); 1 / 2 / 3 = only the name (real one for a blue row), IP, Mass Result
CopySelected(col := 0) {
    out := "", row := 0
    while row := lv.GetNext(row) {
        h := shown[row]
        out .= (col = 1 ? ShownName(h) : col = 2 ? h.ip : col = 3 ? ResText(h)
            : FqdnText(h) "`t" h.ip "`t" ResText(h)) "`r`n"
    }
    if out != ""
        A_Clipboard := RTrim(out, "`r`n")
}

; Moves a menu bar item (1-based position) and everything after it to the right edge
MenuRightJustify(menuBar, pos) {
    mii := Buffer(A_PtrSize = 8 ? 80 : 48, 0)       ; MENUITEMINFOW
    NumPut("uint", mii.Size, mii, 0)
    NumPut("uint", 0x100, mii, 4)                    ; fMask = MIIM_FTYPE
    DllCall("GetMenuItemInfoW", "ptr", menuBar.Handle, "uint", pos - 1, "int", true, "ptr", mii)
    NumPut("uint", NumGet(mii, 8, "uint") | 0x4000, mii, 8)   ; fType |= MFT_RIGHTJUSTIFY
    DllCall("SetMenuItemInfoW", "ptr", menuBar.Handle, "uint", pos - 1, "int", true, "ptr", mii)
}

; ===== EXPORT ===== the current view (visible rows, their order and colors) to an RTF table
ExportRtf() {
    if job || csvPath = "" || !shown.Length
        return
    SplitPath(csvPath, , &dir, , &base)
    path := FileSelect("S16", dir "\" base "_" FormatTime(, "yyyyMMdd_HHmm") ".rtf"
        , "Export current view", "RTF (*.rtf)")
    if path = ""
        return
    if !(path ~= "i)\.rtf$")
        path .= ".rtf"

    ; Color table: 1 black, 2 blue (other host), 3 green, 4 red, 5 header gray
    rtf := "{\rtf1\ansi\deff0{\fonttbl{\f0 Segoe UI;}}"
        . "{\colortbl;" RtfColor(0) RtfColor(COLOR_OTHER) RtfColor(COLOR_OK) RtfColor(COLOR_FAIL)
        . RtfColor(0xE8E8E8) "}"
        . "\f0\fs20`r`n"
    rtf .= "{\b\fs24 " RtfEsc(g.Title) "}\par`r`n"
    if edFilter.Text != ""
        rtf .= "Filter: " RtfEsc(edFilter.Text) "\par`r`n"
    rtf .= "\par`r`n"

    rtf .= RtfRow([ColHeader(1, false), ColHeader(2, false), ColHeader(3, false)], 5, 1, true)
    for h in shown {
        bg := state.Has(k := Key(h)) ? (state[k] ? 3 : 4) : 0
        rtf .= RtfRow([FqdnText(h), h.ip, ResText(h)], bg, OtherHost(h) ? 2 : 1, false)
    }

    r := RowSummary()
    rtf .= "\pard\par " RtfEsc("Shown " shown.Length " of " hosts.Length
        . (r.main != "" ? ", " r.main : "") (r.other ? ", other host " r.other : "")) "\par}"

    try {
        try FileDelete(path)
        FileAppend(rtf, path, "CP0")        ; pure ASCII: everything else is \u-escaped
    } catch as e
        MsgBox("Cannot save " path "`n`n" e.Message, "IP Commander", "Icon!")
}

; One table row; bg/fg = color table indexes (bg 0 = no shading)
RtfRow(cells, bg, fg, bold) {
    static widths := [5600, 7600, 8900]     ; right cell edges, twips
    static border := "\clbrdrt\brdrs\brdrw10\brdrcf5\clbrdrl\brdrs\brdrw10\brdrcf5"
                   . "\clbrdrb\brdrs\brdrw10\brdrcf5\clbrdrr\brdrs\brdrw10\brdrcf5"
    r := "\trowd\trgaph80\trleft0"
    for x in widths
        r .= (bg ? "\clcbpat" bg : "") border "\cellx" x
    for i, c in cells
        r .= "\pard\intbl" (i = 3 ? "\qr" : "") "{\cf" fg (bold ? "\b" : "") " " RtfEsc(c) "}\cell"
    return r "\row`r`n"
}

; COLORREF (0xBBGGRR) -> RTF color table entry
RtfColor(c) => Format("\red{}\green{}\blue{};", c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF)

; Escapes RTF special chars; non-ASCII chars (Cyrillic etc.) as \uN?
RtfEsc(str) {
    out := ""
    Loop Parse str {
        c := Ord(A_LoopField)
        if A_LoopField = "\" || A_LoopField = "{" || A_LoopField = "}"
            out .= "\" A_LoopField
        else if c > 127
            out .= "\u" (c > 32767 ? c - 65536 : c) "?"
        else
            out .= A_LoopField
    }
    return out
}

; Saves the filter and the Copy / Delete fields to the ini (on any exit)
SaveSettings(*) {
    try {
        if argCsv = ""                  ; a list from the command line keeps the saved filter
            IniWrite(edFilter.Text, INI_FILE, "Settings", "Filter")
        Loop 5
            IniWrite(filterHist.Length >= A_Index ? filterHist[A_Index] : "", INI_FILE, "Settings", "Filter" A_Index)
        IniWrite(copySrc, INI_FILE, "Settings", "CopySrc")
        IniWrite(copyDst, INI_FILE, "Settings", "CopyDst")
        IniWrite(copySelf ? 1 : 0, INI_FILE, "Settings", "CopySelf")
        SaveHistory(delHist, "DeletePath")
        IniWrite(delOlder ? 1 : 0, INI_FILE, "Settings", "DeleteOlder")
        IniWrite(delDays, INI_FILE, "Settings", "DeleteDays")
        IniWrite(delRec ? 1 : 0, INI_FILE, "Settings", "DeleteSubfolders")
        IniWrite(delSelf ? 1 : 0, INI_FILE, "Settings", "DeleteFolderItself")
        IniWrite(delTest ? 1 : 0, INI_FILE, "Settings", "DeleteTestRun")
        SaveHistory(chkHist, "CheckPath")
        IniWrite(StrReplace(msgText, "`n", "\n"), INI_FILE, "Settings", "MessageText")
        SaveHistory(runHist, "RunCommand")
    }
}

; Reads [CustomMenu] of the ini: CaptionN / CommandN, N = 0, 1, 2... (gaps allowed)
LoadCustomCommands() {
    list := [], missing := 0
    Loop {
        n := A_Index - 1
        cap := IniRead(INI_FILE, "CustomMenu", "Caption" n, "")
        if cap = "" {
            if ++missing > 20               ; stop after 20 numbers in a row without items
                break
            continue
        }
        missing := 0
        if cap = "-"
            list.Push(["-"])
        else if (cmd := IniRead(INI_FILE, "CustomMenu", "Command" n, "")) != ""
            list.Push([cap, cmd])
    }
    return list
}

; Puts the current filter on top of the drop-down list (max 5, no duplicates)
; History lists (filter, Check path, Delete, Execute): the last 5, newest first, in the ini
; as <Key>1..<Key>5
LoadHistory(key) {
    h := []
    Loop 5
        if (v := IniRead(INI_FILE, "Settings", key A_Index, "")) != ""
            h.Push(v)
    return h
}

SaveHistory(h, key) {
    Loop 5
        IniWrite(h.Length >= A_Index ? h[A_Index] : "", INI_FILE, "Settings", key A_Index)
}

; Moves t to the top of the list h (max 5); false if it was already there
PushHistory(h, t) {
    if t = "" || (h.Length && h[1] = t)
        return false
    for i, v in h
        if v = t {
            h.RemoveAt(i)
            break
        }
    h.InsertAt(1, t)
    while h.Length > 5
        h.Pop()
    return true
}

AddFilterHistory() {
    if !PushHistory(filterHist, Trim(edFilter.Text))
        return
    cur := edFilter.Text                    ; Delete() also clears the edit part
    edFilter.Delete()
    edFilter.Add(filterHist)
    edFilter.Text := cur
}

; Del in the open drop-down list: removes the highlighted entry from the history
DeleteFilterHistoryItem() {
    cbi := Buffer(A_PtrSize = 8 ? 64 : 52, 0)          ; COMBOBOXINFO
    NumPut("uint", cbi.Size, cbi, 0)
    if !DllCall("GetComboBoxInfo", "ptr", edFilter.Hwnd, "ptr", cbi)
        return
    hList := NumGet(cbi, A_PtrSize = 8 ? 56 : 48, "ptr")  ; hwndList
    idx := SendMessage(0x188, 0, 0, hList)              ; LB_GETCURSEL (highlighted item)
    if idx < 0 || idx >= filterHist.Length
        return
    filterHist.RemoveAt(idx + 1)
    SendMessage(0x144, idx, 0, edFilter)                ; CB_DELETESTRING (edit text stays)
}

; True if the filter field (the edit part inside the combo box) has the focus
; and its drop-down list is closed (then Enter belongs to the list)
FilterFocused() {
    f := ControlGetFocus("A")
    if f != edFilter.Hwnd && DllCall("GetParent", "ptr", f, "ptr") != edFilter.Hwnd
        return false
    return !SendMessage(0x157, 0, 0, edFilter)  ; CB_GETDROPPEDSTATE
}

; ===== ACCOUNT > OTHER USER =====
; Before the first access to a computer, a connection to \\IP\IPC$ is made with the
; login / password (like "net use"). Windows then uses it for everything that goes to
; \\IP - C$, PsExec, robocopy, Explorer, Total Commander - so the password never
; appears in a command line. The connections are closed on Current user / new login / exit.
; Login "admin" means IP\admin (the local account of each computer); "NAME\user" is used as is.
OtherUserDialog() {
    if job
        return
    d := NewDialog("Other user")
    d.Add("Text", "w70", "Login:")
    eUser := d.Add("Edit", "x+6 yp-3 w220", altUser)
    d.SetFont("s9 c808080")
    d.Add("Text", "xp y+3 w220", "admin - local account on each computer`nDOMAIN\user - domain account")
    d.SetFont("s10 cDefault")
    d.Add("Text", "xm y+10 w70", "Password:")
    ePass := d.Add("Edit", "x+6 yp-3 w220 Password", altPass)
    DialogButtons(d, Ok, (*) => CloseDialog(d), 0, "xm+126")   ; buttons under the right edge of the fields
    RunDialog(d)

    Ok(*) {
        global altUser, altPass
        u := Trim(eUser.Value)
        if !RegExMatch(u, '^[^\\/"]+(\\[^\\/"]+)?$')
            return MsgBox("Type the login, e.g. admin or DOMAIN\user.", "Other user", "Icon! Owner" d.Hwnd)
        AltDisconnectAll()
        altUser := u, altPass := ePass.Value
        am.Uncheck("&Current user")
        am.Check("&Other user...")
        CloseDialog(d)
    }
}

SetCurrentUser() {
    global altUser := "", altPass := ""
    AltDisconnectAll()
    am.Uncheck("&Other user...")
    am.Check("&Current user")
}

; Logs on to \\ip with the Other user login (once per computer).
; Returns "" if OK (or for the current user), else a short error text for Mass Result.
AltConnect(ip) {
    if altUser = "" || altConns.Has(ip)
        return ""
    remote := "\\" ip "\IPC$"
    u := RegExReplace(altUser, "^\.\\")              ; ".\admin" = "admin" (local account)
    user := InStr(u, "\") ? u : ip "\" u
    nr := Buffer(16 + 4 * A_PtrSize, 0)                     ; NETRESOURCEW
    NumPut("ptr", StrPtr(remote), nr, 16 + A_PtrSize)       ; lpRemoteName
    err := DllCall("mpr\WNetAddConnection2W", "ptr", nr, "str", altPass, "str", user, "uint", 0, "uint")
    if err = 1219 {     ; already connected to this computer with other credentials: replace
        DllCall("mpr\WNetCancelConnection2W", "str", remote, "uint", 0, "int", true)
        err := DllCall("mpr\WNetAddConnection2W", "ptr", nr, "str", altPass, "str", user, "uint", 0, "uint")
    }
    if err = 0 {
        altConns[ip] := true
        return ""
    }
    return ErrText(err)
}

AltDisconnectAll() {
    for ip in altConns
        DllCall("mpr\WNetCancelConnection2W", "str", "\\" ip "\IPC$", "uint", 0, "int", true)
    altConns.Clear()
}

; Relative path -> full path from the script folder
FullPath(p) => p ~= "^([A-Za-z]:\\|\\\\)" ? p : A_ScriptDir "\" p

; ---------- LAYOUT ----------
Gui_Size(gui, minMax, w, h) {
    if minMax = -1
        return
    edFilter.Move(, , w - 20 - 90)
    btnPing.Move(w - 90)
    prog.Move(, , w - 20)
    lv.GetPos(, &ly)
    sb.GetPos(, , , &sh)                             ; the status bar sizes itself
    lv.Move(, , w - 20, h - ly - sh - 8)
    FitFirstColumn()
}
