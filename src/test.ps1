# Builds rope and checks it against a fake AI service. Exit code 0 means every check passed.
$failed = 0
function Test-That($name, $ok) {
    if ($ok) { "ok    $name" } else { "FAIL  $name"; $script:failed++ }
}

$root = Split-Path $PSScriptRoot
$exe = "$root\dist\rope.exe"
$tmp = Join-Path ([IO.Path]::GetTempPath()) "rope-test-$PID"
New-Item -ItemType Directory $tmp | Out-Null
# rope runs here, so commands cannot touch the project.
$work = "$tmp\work"
New-Item -ItemType Directory $work | Out-Null
$utf8 = New-Object Text.UTF8Encoding $false
# How often ping runs in a check. Its own number, so that two runs of this script do not count the ping of each other.
$pings = 1000 + $PID % 9000

# Answers with $tmp\reply: the status on the first line, then the body. Replies divided by ==== are
# used one after the other. Drops the connection when a message says drop-me, waits first when one says be-slow.
# Saves the last request in $tmp\request, and one line for each request in $tmp\count. A question about the models has its own answer, and gets none while $tmp\drop is there.
$server = {
    param($tmp, $port)
    $ErrorActionPreference = 'Stop'
    $utf8 = New-Object Text.UTF8Encoding $false
    $listener = New-Object Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$port/")
    $listener.Start()
    while ($true) {
        $c = $listener.GetContext()
        if ($c.Request.HttpMethod -eq 'GET') {
            if (Test-Path "$tmp\drop") { Remove-Item "$tmp\drop"; $c.Response.Abort(); continue }
            $bytes = $utf8.GetBytes('{"data":[{"id":"other","limit":{"context":5},"api":{"responses":{}}},{"id":"m","name":"M","capabilities":{"reasoning":{"supported":true,"effort":["low","high"]}},"limit":{"context":200000,"output":32000},"api":{"chat-completions":{}}},{"id":"plain"}]}')
            if ($c.Request.RawUrl -ne '/v1/models') { $c.Response.StatusCode = 404 }
            $c.Response.OutputStream.Write($bytes, 0, $bytes.Length); $c.Response.Close()
            continue
        }
        $strict = New-Object Text.UTF8Encoding $false, $true
        try { $body = (New-Object IO.StreamReader $c.Request.InputStream, $strict).ReadToEnd() } catch { $body = 'not UTF-8' }
        [IO.File]::WriteAllText("$tmp\request", "$($c.Request.HttpMethod) $($c.Request.RawUrl)`n$($c.Request.Headers['Authorization'])`n$body", $utf8)
        [IO.File]::AppendAllText("$tmp\count", "1`n")
        if ($body -match 'drop-me') { $c.Response.Abort(); continue }
        if ($body -match 'be-slow') { Start-Sleep -Milliseconds 700 }
        if ($body -match 'wait-long"}\]') { Start-Sleep -Milliseconds 2500 }
        $now, $later = [IO.File]::ReadAllText("$tmp\reply", $utf8) -split "`n====`n", 2
        if ($later) { [IO.File]::WriteAllText("$tmp\reply", $later, $utf8) }
        $status, $reply = $now -split "`n", 2
        $bytes = $utf8.GetBytes($reply)
        $c.Response.StatusCode = [int]$status
        if ($status -like '3*') { $c.Response.RedirectLocation = '/elsewhere' }
        # Fails when rope was interrupted and does not listen any more.
        try { $c.Response.OutputStream.Write($bytes, 0, $bytes.Length); $c.Response.Close() } catch { }
    }
}

# The lines on the screen. Text that does not have the normal color gets the name of its color in front: [Red]failed
$reader = {
    $ui = $Host.UI.RawUI
    $normal = $ui.ForegroundColor
    function Read-Screen {
        $bottom = $ui.CursorPosition.Y
        $cells = $ui.GetBufferContents((New-Object Management.Automation.Host.Rectangle 0, 0, ($ui.BufferSize.Width - 1), $bottom))
        for ($y = 0; $y -le $bottom; $y++) {
            $text = ''; $color = $normal
            for ($x = 0; $x -lt $ui.BufferSize.Width; $x++) {
                $cell = $cells[$y, $x]
                if ($cell.Character -ne ' ' -and $cell.ForegroundColor -ne $color) { $color = $cell.ForegroundColor; $text += "[$(if ($color -eq $normal) { 'Normal' } else { $color })]" }
                $text += $cell.Character
            }
            $text.TrimEnd()
        }
    }
    # The last line of the window, or the one so many lines above it. This text goes through -replace, so it must not use the name of the pipeline variable.
    function Read-Status($above = 0, $last = $ui.WindowPosition.Y + $ui.WindowSize.Height - 1) {
        $y = $last - $above
        $cells = $ui.GetBufferContents((New-Object Management.Automation.Host.Rectangle 0, $y, ($ui.WindowSize.Width - 1), $y))
        (-join $(foreach ($cell in $cells) { $cell.Character })).Trim()
    }
}

# Presses keys in a terminal window.
$presser = {
    Add-Type -Namespace Win -Name Keys -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct Key { public short Type; public int Down; public short Repeat, Code, Scan; public char Char; public int State; }
[DllImport("kernel32")] static extern IntPtr GetStdHandle(int n);
[DllImport("kernel32")] static extern bool GetConsoleMode(IntPtr h, out int mode);
[DllImport("kernel32")] static extern bool SetConsoleMode(IntPtr h, int mode);
[DllImport("kernel32")] static extern bool SetConsoleCtrlHandler(IntPtr f, bool ignore);
[DllImport("kernel32")] static extern bool GenerateConsoleCtrlEvent(int e, int group);
public static bool HasCtrlC() { int mode; GetConsoleMode(GetStdHandle(-10), out mode); return (mode & 1) != 0; }
public static void IgnoreCtrlC() { int mode; GetConsoleMode(GetStdHandle(-10), out mode); SetConsoleMode(GetStdHandle(-10), mode & ~1); SetConsoleCtrlHandler(IntPtr.Zero, true); }
public static void SendCtrlC() { GenerateConsoleCtrlEvent(0, 0); }
[DllImport("kernel32", CharSet = CharSet.Unicode)] static extern bool WriteConsoleInputW(IntPtr h, Key[] k, int n, out int done);
public static void Press(string text) {
    foreach (char c in text) {
        Key k = new Key { Type = 1, Down = 1, Repeat = 1, Char = c, Code = (short)(c == 27 || c == 13 ? c : 0) };
        Key up = k; up.Down = 0; int done;
        WriteConsoleInputW(GetStdHandle(-10), new Key[] { k, up }, 2, out done);
    }
}
'@
    # Returns how many milliseconds it took until the text was on the screen $count times.
    function Wait-Text($text, $count = 1) {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ([regex]::Matches(((Read-Screen) -join "`n"), $text).Count -lt $count -and $watch.ElapsedMilliseconds -lt 10000) { Start-Sleep -Milliseconds 30 }
        $watch.ElapsedMilliseconds
    }
}

# Runs rope in a terminal window and presses keys: Esc while it waits for the AI, and Esc while a command runs.
# The window ignores Ctrl+C, and rope must switch it on again.
$keyboard = {
    param($exe, $tmp, $work)
    function Get-Ping { @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -match '-n 47 127' }) }
    [Win.Keys]::IgnoreCtrlC()
    $p = Start-Process $exe -NoNewWindow -PassThru -WorkingDirectory $work
    $null = Wait-Text '>'
    $prompt = [Win.Keys]::HasCtrlC()
    $status = @(Read-Status)
    $place = (Read-Status 5), (Read-Status 4), (Read-Status 3)
    # Enter without a message changes nothing on the screen, also when it comes twice at once.
    $empty = @((Read-Screen) -join "`n")
    foreach ($keys in "`r", "`r`r", "`r") { [Win.Keys]::Press($keys); Start-Sleep -Milliseconds 200 }
    $empty += (Read-Screen) -join "`n"
    [Win.Keys]::Press("wait-long`r")
    $null = Wait-Text 'working'
    $place += (Read-Status 5), (Read-Status 3), (Read-Status)
    # The question about the model comes before the message.
    for ($i = 0; $i -lt 100 -and -not (Test-Path "$tmp\count"); $i++) { Start-Sleep -Milliseconds 20 }
    [Win.Keys]::Press([string][char]27)
    $first = Wait-Text 'interrupted'
    [Win.Keys]::Press("go`r")
    $null = Wait-Text 'ping -n 47'
    for ($i = 0; $i -lt 100 -and -not (Get-Ping); $i++) { Start-Sleep -Milliseconds 50 }
    $place += (Read-Status 6), (Read-Status 3), (Read-Status)
    $before = @(Get-Ping).Count
    Start-Sleep -Milliseconds 100
    $running = [Win.Keys]::HasCtrlC()       # mode.ps1 switched it off
    # Esc must also work behind much text that was typed ahead.
    [Win.Keys]::Press(('x' * 700) + [char]27)
    $second = Wait-Text 'interrupted' 2
    $after = @(Get-Ping)
    $after | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    # Pasted text: more than one line at once, and no Enter at its end.
    [Win.Keys]::Press("after`rthat")
    Start-Sleep -Milliseconds 300
    [Win.Keys]::Press("`r")
    $null = Wait-Text 'pong'
    $lines = @(Read-Screen)
    Start-Sleep -Milliseconds 100
    $status += Read-Status
    $place += (Read-Status 5), (Read-Status 3)
    # An answer that is longer than the window scrolls, and the status stays.
    [Win.Keys]::Press("more`r")
    $null = Wait-Text 'row 99'
    Start-Sleep -Milliseconds 200
    [Win.Keys]::Press('long' * 80)
    Start-Sleep -Milliseconds 200
    $status += Read-Status
    [Win.Keys]::Press("`r")
    $null = Wait-Text 'end'
    Start-Sleep -Milliseconds 200
    $status += Read-Status
    $long = @(Read-Screen)
    # The window becomes narrower and lower, and then wider again. A script cannot make it scroll along like a real window, so this looks below the input.
    $size = $ui.BufferSize
    $ui.WindowSize = New-Object Management.Automation.Host.Size 50, 12
    $ui.BufferSize = New-Object Management.Automation.Host.Size 50, $size.Height
    Start-Sleep -Milliseconds 600
    $status += Read-Status 0 ($ui.CursorPosition.Y + 3)
    $ui.BufferSize = $size
    Start-Sleep -Milliseconds 600
    $status += Read-Status 0 ($ui.CursorPosition.Y + 3)
    # The window becomes higher, with the statistics in its last line before that.
    $ui.WindowPosition = New-Object Management.Automation.Host.Coordinates 0, ($ui.CursorPosition.Y + 4 - $ui.WindowSize.Height)
    $ui.WindowSize = New-Object Management.Automation.Host.Size 50, ($ui.WindowSize.Height + 6)
    Start-Sleep -Milliseconds 600
    $higher = (Read-Status 5), (Read-Status 3), (Read-Status)
    # The window becomes so low that only the input is left, and then higher. Like in Windows Terminal, the lines above it do not come back by themselves.
    $ui.WindowSize = New-Object Management.Automation.Host.Size 50, 4
    $ui.WindowPosition = New-Object Management.Automation.Host.Coordinates 0, $ui.CursorPosition.Y
    Start-Sleep -Milliseconds 600
    $ui.WindowSize = New-Object Management.Automation.Host.Size 50, 14
    Start-Sleep -Milliseconds 600
    $again = (Read-Status 7), (Read-Status 5), (Read-Status 3), (Read-Status)
    $left = @((Read-Screen) -match '^(\[\w+\])?\d.*K .*  m').Count
    [Win.Keys]::SendCtrlC()
    $closed = $p.WaitForExit(3000)
    if (-not $closed) { $p.Kill() }
    $status += Read-Status 0 ($ui.CursorPosition.Y + 3)
    ConvertTo-Json @{ Empty = $empty; Place = $place; Higher = $higher; Again = $again; Status = $status; Left = $left; Long = $long; Prompt = $prompt; Running = $running; Closed = $closed; First = $first; Second = $second; Before = $before; After = $after.Count; Lines = $lines } | Set-Content "$tmp\screen" -Encoding utf8
}

# Starts rope twice in a terminal window: the first question about the models fails, or a command of rope asks it before the first message.
$early = {
    param($exe, $tmp, $work)
    $status = foreach ($first in 'lost', '/effort') {
        $p = Start-Process $exe -NoNewWindow -PassThru -WorkingDirectory $work
        $n++
        Start-Sleep -Milliseconds 700
        [Win.Keys]::Press("$first`r")
        $null = Wait-Text $(if ($n -eq 1) { 'Cannot reach' } else { 'effort: default' })
        Start-Sleep -Milliseconds 300
        [Win.Keys]::Press("hi`r")
        $null = Wait-Text 'pong' $n
        Start-Sleep -Milliseconds 300
        Read-Status
        $p.Kill()
        $p.WaitForExit()
    }
    ConvertTo-Json @{ Status = $status } | Set-Content "$tmp\screen" -Encoding utf8
}

# Runs rope in a terminal window and types messages while it works.
$queue = {
    param($exe, $tmp, $work)
    function Send-Keys($text) { [Win.Keys]::Press($text); Start-Sleep -Milliseconds 250 }
    $p = Start-Process $exe -NoNewWindow -PassThru -WorkingDirectory $work
    $null = Wait-Text '>'
    Send-Keys "go`r"
    $null = Wait-Text 'sleep 4'
    foreach ($keys in "nxx`b`bow`r", "`r", "too`r", "!echo own`r", "late`r", 'half') { Send-Keys $keys }
    $block = 9..3 | ForEach-Object { Read-Status $_ }
    $null = Wait-Text 'pong' 2
    Start-Sleep -Milliseconds 500
    $draft = (Read-Status 3), (Read-Status)
    $lines = @(Read-Screen)
    Send-Keys "`r"
    $null = Wait-Text 'pong' 3
    Copy-Item "$tmp\request" "$tmp\first"
    Start-Sleep -Milliseconds 300
    # Esc sends the next message.
    foreach ($keys in "wait-long`r", "pasted`rlines`r", [string][char]27) { Send-Keys $keys }
    $null = Wait-Text 'pong' 4
    Start-Sleep -Milliseconds 300
    # After an error the messages wait.
    foreach ($keys in "be-slow`r", "kept`r") { Send-Keys $keys }
    $null = Wait-Text 'Enter sends'
    Start-Sleep -Milliseconds 500
    $count = @(Get-Content "$tmp\count").Count
    Send-Keys "`r"
    $null = Wait-Text 'pong' 5
    $p.Kill()
    ConvertTo-Json @{ Block = $block; Draft = $draft; Lines = $lines; Count = $count } | Set-Content "$tmp\screen" -Encoding utf8
}

# Runs rope in a terminal window and saves what is on the screen as JSON in $tmp\screen.
$terminal = {
    param($exe, $tmp, $work)
    $p = Start-Process $exe -NoNewWindow -PassThru -WorkingDirectory $work -RedirectStandardInput "$tmp\in"
    $waiting = $progress = $false
    for ($i = 0; $i -lt 200 -and -not $p.HasExited; $i++) {
        if (((Read-Screen) -join "`n") -match 'echo one *\n\n\[Blue\]\* working\.\.\.') { $waiting = $true }
        if ((Read-Screen) -match 'busybar') { $progress = $true }
        Start-Sleep -Milliseconds 50
    }
    if (-not $p.HasExited) { $p.Kill() }
    ConvertTo-Json @{ Waiting = $waiting; Progress = $progress; Lines = @(Read-Screen) } | Set-Content "$tmp\screen" -Encoding utf8
}

# Starts one of the scripts above in a hidden terminal window.
function Start-Window($script, $dir, $program = $exe) {
    [IO.File]::WriteAllText("$dir\window.ps1", ($script.ToString() -replace '(?m)^    param.*$', "`$0`n$reader`n$presser" -replace '-n 47', "-n $pings"))
    Start-Process powershell -WindowStyle Hidden -PassThru -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$dir\window.ps1`"", "`"$program`"", "`"$dir`"", "`"$work`""
}

# Starts a fake service that keeps its files in $dir. Returns its process and address.
function Start-Service($dir) {
    $free = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $free.Start(); $port = $free.LocalEndpoint.Port; $free.Stop()
    [IO.File]::WriteAllText("$dir\service.ps1", $server)
    $process = Start-Process powershell -NoNewWindow -PassThru -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$dir\service.ps1`"", "`"$dir`"", $port
    for ($i = 0; $i -lt 100; $i++) {
        try { (New-Object Net.Sockets.TcpClient 'localhost', $port).Close(); break } catch { Start-Sleep -Milliseconds 100 }
    }
    [pscustomobject]@{ Process = $process; Url = "http://localhost:$port/v1" }
}

# Reads a request without the instructions of rope, so the first message is the one of the user.
function Read-Json($text) {
    try {
        $json = ConvertFrom-Json $text -ErrorAction Stop
        $json.messages = @($json.messages | Where-Object { $_.role -ne 'system' })
        $json
    } catch { [pscustomobject]@{ messages = @(@{}) } }
}

function Set-Settings($key, $url, $model) {
    [IO.File]::WriteAllText("$env:APPDATA\rope.ini", "[rope]`r`nkey=$key`r`nurl=$url`r`nmodel=$model`r`n")
}

# A reply in which the AI asks to run each of these commands. Their IDs are id0, id1...
function New-Call($commands) {
    $i = 0
    $calls = foreach ($c in $commands) {
        $a = ConvertTo-Json (ConvertTo-Json @{ command = $c } -Compress)
        "{`"id`":`"id$i`",`"type`":`"function`",`"function`":{`"name`":`"run`",`"arguments`":$a}}"
        $i++
    }
    "{`"choices`":[{`"message`":{`"role`":`"assistant`",`"content`":null,`"reasoning_content`":`"hm`",`"tool_calls`":[$($calls -join ',')]}}]}"
}

# Runs rope while the AI asks for these commands and then says pong. Returns the results it was sent.
function Invoke-Commands($commands) {
    $script:r = Invoke-Rope 'go' 200 "$(New-Call $commands)`n====`n200`n$pong"
    (Read-Json $r.Body).messages | Where-Object { $_.role -eq 'tool' }
}

# Runs rope, or another $program, with $text typed in. Returns what it printed, its exit code and the request it sent.
function Invoke-Rope($text, $status = 200, $reply = '{}', $command, $program = $exe) {
    Remove-Item "$tmp\request", "$tmp\count" -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText("$tmp\reply", "$status`n$reply", $utf8)
    if ($text -is [byte[]]) { [IO.File]::WriteAllBytes("$tmp\in", $text) } else { [IO.File]::WriteAllText("$tmp\in", "$text`r`n", $utf8) }
    $more = @{}
    if ($command) { $more.ArgumentList = $command }
    $p = Start-Process $program @more -NoNewWindow -PassThru -WorkingDirectory $work -RedirectStandardInput "$tmp\in" -RedirectStandardOutput "$tmp\out"
    $null = $p.Handle
    $done = $p.WaitForExit(15000)
    if (-not $done) { $p.Kill(); $p.WaitForExit() }
    $head, $auth, $body = $null
    if (Test-Path "$tmp\request") { $head, $auth, $body = [IO.File]::ReadAllText("$tmp\request", $utf8) -split "`n", 3 }
    # A program left in the background may still have the file open.
    $file = New-Object IO.StreamReader ([IO.File]::Open("$tmp\out", 'Open', 'Read', 'ReadWrite')), $utf8
    $printed = $file.ReadToEnd()
    $file.Close()
    [pscustomobject]@{
        Out = $printed; Code = $(if ($done) { $p.ExitCode } else { 'timeout' })
        Count = $(if (Test-Path "$tmp\count") { @(Get-Content "$tmp\count").Count } else { 0 })
        Head = $head; Auth = $auth; Body = $body
    }
}

$service = $second = $third = $fourth = $typing = $queueing = $starting = $null
$watch = [Diagnostics.Stopwatch]::StartNew()
try {
    # A copy with a syntax error, built at the same time. The real source is never touched.
    New-Item -ItemType Directory "$tmp\broken\src" | Out-Null
    Copy-Item "$root\build.bat" "$tmp\broken"
    Copy-Item "$root\src\rope.c" "$tmp\broken\src"
    Add-Content "$tmp\broken\src\rope.c" 'this is not C'
    $broken = Start-Process "$tmp\broken\build.bat" -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\broken\out"
    $null = $broken.Handle
    # A copy that waits less before it tries again, and that lets a command run for about 3 seconds. Built at the same time too.
    New-Item -ItemType Directory "$tmp\fast\src" | Out-Null
    Copy-Item "$root\build.bat" "$tmp\fast"
    [IO.File]::WriteAllText("$tmp\fast\src\rope.c", ([IO.File]::ReadAllText("$root\src\rope.c") -replace '(?m)^(#define COMMAND_WAITS) \d+', '$1 200' -replace '(?m)^(#define RETRY_WAITS) \d+', '$1 1'))
    $quick = Start-Process "$tmp\fast\build.bat" -NoNewWindow -PassThru -RedirectStandardOutput "$tmp\fast\out"
    $fast = "$tmp\fast\dist\rope.exe"

    if (Test-Path $exe) { Remove-Item $exe }
    $out = & "$root\build.bat" | Out-String
    Test-That 'build exits with 0' ($LASTEXITCODE -eq 0)
    if (-not (Test-Path $exe)) { $out; Test-That 'build creates rope.exe' $false; return }
    $bytes = [IO.File]::ReadAllBytes($exe)
    Test-That "build prints the size ($($bytes.Length) bytes)" ($out -match "\b$($bytes.Length) bytes")
    $dlls = [regex]::Matches([Text.Encoding]::ASCII.GetString($bytes), '[\w.-]+\.dll', 'IgnoreCase').Value
    Test-That "rope imports no C runtime ($dlls)" ($dlls -and -not ($dlls -match 'vcruntime|ucrtbase|msvcrt|api-ms-win-crt'))

    $broken.WaitForExit()
    $quick.WaitForExit()
    Test-That 'a compile error fails the build' ($broken.ExitCode -ne 0)
    Test-That 'a compile error leaves no rope.exe' (-not (Test-Path "$tmp\broken\dist\rope.exe"))

    $service = Start-Service $tmp
    # Never the real settings of the person who runs this.
    New-Item -ItemType Directory "$tmp\appdata" | Out-Null
    $env:APPDATA = "$tmp\appdata"
    $ini = "$tmp\appdata\rope.ini"
    $url = $service.Url
    # rope tries a request 4 times before it gives up.
    function New-Failure($reply) { (@($reply) * 4) -join "`n====`n" }
    $pong = '{"choices":[{"message":{"role":"assistant","content":"pong"}}],"usage":{"prompt_tokens":12000,"completion_tokens":345,"total_tokens":12345}}'

    # The keyboard check has its own service and runs beside the other checks.
    $keys = "$tmp\keys"
    New-Item -ItemType Directory "$keys\appdata" | Out-Null
    $env:APPDATA = "$keys\appdata"
    $second = Start-Service $keys
    Set-Settings 'k' $second.Url 'm'
    # Switches the echo of typed text off, like a program that asks for a password.
    [IO.File]::WriteAllText("$work\mode.ps1", @'
Add-Type -Namespace W -Name M -MemberDefinition '[DllImport("kernel32",CharSet=CharSet.Unicode)] public static extern IntPtr CreateFileW(string n,uint a,int s,IntPtr p,int c,int f,IntPtr t); [DllImport("kernel32")] public static extern bool SetConsoleMode(IntPtr h,int m);'
$null = [W.M]::SetConsoleMode([W.M]::CreateFileW('CONIN$', 3221225472, 3, 0, 3, 0, 0), 0)
'@)
    [IO.File]::WriteAllText("$keys\reply", "200`n$pong`n====`n200`n$(New-Call "echo hi; .\mode.ps1; ping -n $pings 127.0.0.1", 'echo never > never.txt')`n====`n200`n$pong`n====`n200`n$($pong -replace 'pong', ((1..99 | ForEach-Object { "row $_" }) -join '\n'))`n====`n200`n$($pong -replace 'pong', 'end' -replace '12345', '999')", $utf8)
    $typing = Start-Window $keyboard $keys
    $later = "$tmp\later"
    New-Item -ItemType Directory "$later\appdata" | Out-Null
    $env:APPDATA = "$later\appdata"
    $third = Start-Service $later
    Set-Settings 'k' $third.Url 'm'
    [IO.File]::WriteAllText("$later\reply", (@("200`n$(New-Call 'sleep 4; echo one')") + @("200`n$pong") * 5 + "401`n{}" + "200`n$pong" -join "`n====`n"), $utf8)
    $queueing = Start-Window $queue $later
    $start = "$tmp\start"
    New-Item -ItemType Directory "$start\appdata" | Out-Null
    $env:APPDATA = "$start\appdata"
    $fourth = Start-Service $start
    Set-Settings 'k' $fourth.Url 'm'
    [IO.File]::WriteAllText("$start\reply", "200`n$pong", $utf8)
    [IO.File]::WriteAllText("$start\drop", '')
    $starting = Start-Window $early $start
    $env:APPDATA = "$tmp\appdata"

    $r = Invoke-Rope "first-key`r`n$url`r`nfirst-model" -command setup
    Test-That 'setup saves and exits' ($r.Code -eq 0 -and $r.Out -match 'rope\.ini' -and -not $r.Head)
    Test-That 'setup offers the OpenCode address' ($r.Out.Contains('[https://opencode.ai/inference/openai/v1]'))
    $r = Invoke-Rope 'ping' 200 $pong
    Test-That 'the next start uses the saved settings' ($r.Out -match 'pong' -and $r.Head -eq 'POST /v1/chat/completions' -and $r.Auth -eq 'Bearer first-key' -and (Read-Json $r.Body).model -eq 'first-model')
    [IO.File]::AppendAllText($ini, "effort=high`r`ncontext=100k`r`n", [Text.Encoding]::Unicode)
    $r = Invoke-Rope "`r`n`r`nsecond-model" -command setup
    Test-That 'setup keeps the effort and the limit' ([IO.File]::ReadAllText($ini) -match '(?s)model=second-model.*effort=high.*context=100k')
    Test-That 'setup never prints the key' ($r.Code -eq 0 -and $r.Out -notmatch 'first-key')
    $r = Invoke-Rope 'ping' 200 $pong
    Test-That 'Enter keeps a saved value' ($r.Head -eq 'POST /v1/chat/completions' -and $r.Auth -eq 'Bearer first-key' -and (Read-Json $r.Body).model -eq 'second-model')
    Remove-Item $ini -ErrorAction SilentlyContinue
    $r = Invoke-Rope "new-key`r`n$url`r`nnew-model`r`nping" 200 $pong
    Test-That 'without settings, asks and goes on' ($r.Out -match 'pong' -and $r.Auth -eq 'Bearer new-key' -and (Read-Json $r.Body).messages[0].content -ceq 'ping')
    Remove-Item $ini -ErrorAction SilentlyContinue
    $r = Invoke-Rope '' -command setup
    Test-That 'names a missing answer' ($r.Out -match '! API key is needed' -and $r.Code -eq 1 -and -not (Test-Path $ini))
    $r = Invoke-Rope 'only-key' -command setup
    Test-That 'setup saves nothing when the input ends early' ($r.Out -match 'Setup stopped' -and $r.Code -eq 1 -and -not (Test-Path $ini))
    $name = [regex]::Unescape('m-\u011f\u4f60')
    $r = Invoke-Rope "k`r`n$url`r`n$name" -command setup
    $r = Invoke-Rope 'ping' 200 $pong
    Test-That 'settings keep letters of every language' ((Read-Json $r.Body).model -ceq $name)
    foreach ($given in '--help', '-x y') {
        $r = Invoke-Rope 'x' -command $given
        Test-That "shows how to use it: rope $given" ($r.Out -match 'Usage: rope' -and $r.Code -eq 1 -and -not $r.Head)
    }
    $env:APPDATA = "$tmp\missing"
    $r = Invoke-Rope "k`r`n$url`r`nm" -command setup
    Test-That 'reports settings that cannot be saved' ($r.Out -match 'Cannot save' -and $r.Code -eq 1)
    $env:APPDATA = "$tmp\appdata"
    Set-Settings 'test-key' $url 'test-model'

    foreach ($given in '"say ping"', 'say ping', '"say" "ping"') {
        $r = Invoke-Rope 'not this' 200 $pong -command $given
        Test-That "does one task and quits: rope $given" ($r.Out -ceq "`n~ pong`n`n" -and $r.Code -eq 0 -and $r.Count -eq 1 -and ((Read-Json $r.Body).messages[0].content -replace '"') -ceq 'say ping')
    }
    Test-That 'leaves out the quotes around a task' ((Read-Json (Invoke-Rope 'x' 200 $pong -command '"say ping"').Body).messages[0].content -ceq 'say ping')
    $r = Invoke-Rope 'x' 401 '{"error":{"message":"Bad key"}}' -command '"say ping"'
    Test-That 'a task that fails ends with 1' ($r.Out -match 'Bad key' -and $r.Code -eq 1)

    $r = Invoke-Rope 'ping' 200 $pong
    Test-That 'prints the reply' ($r.Out -match 'pong' -and $r.Code -eq 0)
    Test-That 'posts to /chat/completions' ($r.Head -eq 'POST /v1/chat/completions')
    Test-That 'sends the API key' ($r.Auth -eq 'Bearer test-key')
    $json = Read-Json $r.Body
    Test-That 'sends the model and the message' ($json.model -eq 'test-model' -and $json.messages[0].role -eq 'user' -and $json.messages[0].content -ceq 'ping')

    $text = [regex]::Unescape('"\u011f\u00fc\u015f" \\ \u00e9 \u4f60\u597d \ud83d\ude00 a\tb')
    $r = Invoke-Rope $text 200 '{"choices":[{"message":{"content":"\"\u011f\u00FC\u015f\" \\ \u00e9 \u4f60\u597d \ud83d\ude00 a\tb\/c\nsecond"}}]}'
    $json = Read-Json $r.Body
    Test-That 'sends special characters unchanged' ($json.messages[0].content -ceq $text)
    Test-That 'prints escaped characters' ($r.Out.Contains("$text/c`nsecond"))
    $r = Invoke-Rope 'x' 200 '{"choices":[{"message":{"content":"a\ud83dx\ude00\u0000\u00zz\u00E9\ud83d\uDE00\b\f\r\/\\u0041z"}}]}'
    Test-That 'prints broken and unusual escapes' ($r.Out.Contains([regex]::Unescape('a\ufffdx\ufffd\ufffd\ufffd\u00e9\ud83d\ude00\x08\f\r/\\u0041z')))
    $r = Invoke-Rope 'x' 200 '{"choices":[{"message":{"content":"cut \u00"}}]}'
    Test-That 'does not print a cut-off escape' ($r.Out -notmatch 'cut' -and $r.Code -eq 0)
    $r = Invoke-Rope 'x' 200 "{`"choices`":[{`"message`":{`"content`":`"$([char]0x4f60)$([char]0x597d)`"}}]}"
    Test-That 'prints unescaped UTF-8' ($r.Out.Contains("$([char]0x4f60)$([char]0x597d)"))

    $r = Invoke-Rope 'x' 200 ' { "content" : "wrong1", "usage" : {"a":[1,{"content":"wrong2"}]}, "choices" : [ { "index" : 0, "message" : { "reasoning_content" : "\"content\":\"wrong3\"", "content" : "right" } }, {"message":{"content":"wrong4"}} ] } '
    Test-That 'picks the first choice only' ($r.Out -match 'right' -and $r.Out -notmatch 'wrong')

    $r = Invoke-Rope 'x' 401 '{"error":{"type":"auth","message":"Bad key"}}'
    Test-That 'shows the status and message of an error' ($r.Out -match '401' -and $r.Out -match 'Bad key' -and $r.Out -notmatch 'auth"')
    $r = Invoke-Rope 'x' 502 '<html>down</html>' -program $fast
    Test-That 'shows an error that is not JSON' ($r.Out -match '502' -and $r.Out -match 'down')
    foreach ($bad in '', '{"choices":[]}', '{"choices":[{"message":null}]}', '{"choices":[{"message":{"content":"cut', '{"choices":[{"mess') {
        $r = Invoke-Rope 'x' 200 $bad
        Test-That "reports a broken reply: $bad" ($r.Out -match 'unexpected')
    }

    foreach ($nothing in 'null', '""', '[]', '[{"type":"text"}]') {
        $r = Invoke-Rope "one`r`ntwo" 200 "{`"choices`":[{`"message`":{`"content`":$nothing}}]}`n====`n200`n$pong"
        Test-That "says that an answer is empty: $nothing" ($r.Out.Contains("`n! The AI sent an empty answer.`n") -and ((Read-Json $r.Body).messages.content -join ',') -eq 'two')
    }
    $r = Invoke-Rope 'x' 200 '{"choices":[{"message":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"hm"}]},{"type":"text","text":"part 1"},{"type":"text","text":"part 2"}]}}]}'
    Test-That 'prints an answer in parts' ($r.Out -ceq "> `n~ part 1`n`n~ part 2`n`n> ")
    $r = Invoke-Rope 'x' 200 '{"error":{"message":"No credit","code":402}}'
    Test-That 'shows an error that comes with status 200' ($r.Out.Contains("`n! HTTP 200: No credit`n"))
    $r = Invoke-Rope 'x' 302 'moved'
    Test-That 'does not follow the service to another address' ($r.Count -eq 1 -and $r.Head -eq 'POST /v1/chat/completions' -and $r.Out -match '! HTTP 302: .*rope setup')
    $r = Invoke-Rope ([byte[]](0x61, 0xE9, 0x62, 13, 10)) 200 $pong
    Test-That 'replaces typed bytes that are not UTF-8' ((Read-Json $r.Body).messages[0].content -ceq "a$([char]0xfffd)b")
    $r = Invoke-Rope ('y' * 70000) 200 $pong
    Test-That 'accepts a long message' ((Read-Json $r.Body).messages[0].content.Length -eq 70000)

    $first = '{"role":"assistant","reasoning_content":"a \"b\"","content":"Hi \u00e9\n"}'
    $two = "{`"choices`":[{`"message`":$first}]}`n====`n200`n$pong"
    $r = Invoke-Rope "My number is 42`r`nWhat is it?" 200 $two
    $m = (Read-Json $r.Body).messages
    Test-That 'remembers the conversation' ($r.Count -eq 2 -and @($m).Count -eq 3 -and $m[0].content -ceq 'My number is 42' -and $m[1].role -eq 'assistant' -and $m[2].role -eq 'user' -and $m[2].content -ceq 'What is it?')
    Test-That 'sends a reply back unchanged' ($r.Body -and $r.Body.Contains($first))
    Test-That 'prints every reply' ($r.Out -match 'Hi' -and $r.Out -match 'pong' -and $r.Code -eq 0)
    $r = Invoke-Rope "one`r`nexit`r`ntwo" 200 $pong
    Test-That 'exit ends rope' ($r.Count -eq 1 -and $r.Code -eq 0)
    $r = Invoke-Rope "`r`n`r`none" 200 $pong
    Test-That 'an empty line sends nothing' ($r.Count -eq 1 -and @((Read-Json $r.Body).messages).Count -eq 1 -and $r.Out -match '> > > ')
    foreach ($bad in "503`n{}", "429`n{`"error`":{`"message`":`"Slow down`"}}") {
        $r = Invoke-Rope "one`r`ntwo" 200 "$pong`n====`n$bad`n====`n$bad`n====`n$bad`n====`n200`n$pong" -program $fast
        Test-That "tries again after an error: $bad" ($r.Out -ceq "> `n~ pong`n`n> `n~ pong`n`n> " -and $r.Count -eq 5 -and ((Read-Json $r.Body).messages.content -join ',') -eq 'one,pong,two')
    }
    $r = Invoke-Rope 'x' 401 '{}' -program $fast
    Test-That 'does not try again with a wrong key' ($r.Count -eq 1 -and $r.Out -match 'HTTP 401')
    $r = Invoke-Rope "one`r`nbad`r`nthree" 200 "$pong`n====`n$(New-Failure "500`n{}")`n====`n200`n$pong" -program $fast
    Test-That 'goes on after a service error' ($r.Out.Contains("`n! HTTP 500: ") -and $r.Count -eq 6 -and ((Read-Json $r.Body).messages.content -join ',') -eq 'one,pong,three')
    $r = Invoke-Rope "one`r`ndrop-me`r`nthree" 200 $pong -program $fast
    Test-That 'goes on after a lost connection' ($r.Count -ge 6 -and $r.Out -match 'Cannot reach' -and ((Read-Json $r.Body).messages.content -join ',') -eq 'one,pong,three')

    $new = 'Conversation too long. Starting a new one.'
    foreach ($why in "Your request resulted in more tokens than this model's maximum context length allows.",
        'Your input exceeds the context window of this model.', 'prompt is too long: 210000 > 200000', 'Prompt exceeds max length', 'Context size exceeded') {
        $r = Invoke-Rope "one`r`nbig`r`nthree" 200 "$pong`n====`n400`n{`"error`":{`"message`":`"$why`"}}`n====`n200`n$pong"
        Test-That "starts a new conversation: $why" ($r.Out.Contains("`n! HTTP 400: $why`n! $new`n`n> ") -and $r.Count -eq 3 -and ((Read-Json $r.Body).messages.content -join ',') -eq 'three')
    }
    foreach ($why in 'Not enough tokens left in your plan.', 'Wrong length of the list.', 'Unknown context.') {
        $r = Invoke-Rope "one`r`nbad`r`nthree" 200 "$pong`n====`n400`n{`"error`":{`"message`":`"$why`"}}`n====`n200`n$pong"
        Test-That "keeps the conversation: $why" (-not $r.Out.Contains($new) -and ((Read-Json $r.Body).messages.content -join ',') -eq 'one,pong,three')
    }
    foreach ($why in '[{"error":{"message":"The input token count exceeds the maximum number of tokens"}}]', 'configured input limit exceeded', '{"error":"context length exceeded"}', '{"message":"This model''s maximum context length is 8192"}') {
        $r = Invoke-Rope "one`r`nbig`r`nthree" 200 "$pong`n====`n400`n$why`n====`n200`n$pong"
        Test-That "starts a new conversation: $why" ($r.Out.Contains($new) -and ((Read-Json $r.Body).messages.content -join ',') -eq 'three')
    }
    $r = Invoke-Rope "one`r`nbig`r`nthree" 200 "$pong`n====`n200`n{`"error`":{`"message`":`"prompt is too long`"}}`n====`n200`n$pong"
    Test-That 'starts a new conversation after an error with status 200' ($r.Out.Contains($new) -and ((Read-Json $r.Body).messages.content -join ',') -eq 'three')
    $r = Invoke-Rope "one`r`nbig`r`nthree" 200 "$pong`n====`n413`n<html>Too large</html>`n====`n200`n$pong"
    Test-That 'starts a new conversation when the request is too large' ($r.Out.Contains($new) -and ((Read-Json $r.Body).messages.content -join ',') -eq 'three')
    $r = Invoke-Rope "go`r`nagain" 200 "$(New-Call 'echo one')`n====`n400`n{`"error`":{`"message`":`"prompt is too long`"}}`n====`n200`n$pong"
    Test-That 'starts a new conversation halfway through commands' ($r.Out.Contains($new) -and ((Read-Json $r.Body).messages.content -join ',') -eq 'again')
    $r = Invoke-Rope "one`r`na`r`nb`r`nc`r`nd`r`ne`r`ntwo" 200 (@($pong, (New-Failure "429`n{`"error`":{`"message`":`"Rate limit: too many tokens per minute`"}}"), (New-Failure "500`n{`"error`":{`"message`":`"context deadline exceeded`"}}"),
        "400`n{`"error`":{`"message`":`"Unknown model`"}}", "400`n{`"detail`":`"wrong input: what is the length`"}", "200`n{`"error`":{`"message`":`"Rate limit: too many tokens`"}}", "200`n$pong") -join "`n====`n") -program $fast
    Test-That 'keeps the conversation after other errors' (-not $r.Out.Contains($new) -and $r.Count -eq 13 -and ((Read-Json $r.Body).messages.content -join ',') -eq 'one,pong,two')

    $t = Invoke-Commands "Set-Content a.txt goodbye; echo done"
    Test-That 'runs a command in the current folder' ((Get-Content "$work\a.txt" -ErrorAction SilentlyContinue) -eq 'goodbye')
    Test-That 'sends the result back' ($t.tool_call_id -eq 'id0' -and $t.content -match 'done' -and $t.content -match 'exit code 0\b')
    Test-That 'prints the command and the last reply' ($r.Out.Contains('$ Set-Content a.txt goodbye; echo done') -and $r.Out -match 'pong' -and $r.Count -eq 2)
    Test-That 'sends the request of the AI back unchanged' ($r.Body -and $r.Body.Contains('"reasoning_content":"hm","tool_calls":[{"id":"id0"'))
    Test-That 'offers one tool' (((Read-Json $r.Body).tools.function.parameters.required -join ',') -eq 'command')
    $t = Invoke-Commands 'cmd /c "echo oops 1>&2 & exit 3"'
    Test-That 'sends the exit code and the error output' ($t.content -match 'exit code 3\b' -and $t.content -match 'oops')
    $t = @(Invoke-Commands 'echo one', 'echo two')
    Test-That 'runs several commands' ($t.Count -eq 2 -and $t[0].tool_call_id -eq 'id0' -and $t[0].content -match 'one' -and $t[1].tool_call_id -eq 'id1' -and $t[1].content -match 'two')
    $t = @(Invoke-Commands 'cmd /c "set /p x="', 'cmd /c pause', 'Read-Host')
    Test-That 'a command that waits for input does not hang' ($t.Count -eq 3 -and $r.Out -match 'pong')
    [IO.File]::WriteAllText("$work\u.txt", $text, $utf8)
    $t = @(Invoke-Commands "`$x = '$text'`n`"<`$x>`"", 'Get-Content u.txt')
    Test-That 'keeps special characters in a command and its output' ($t.Count -eq 2 -and $t[0].content.Contains("<$text>") -and $t[1].content.Contains($text))
    $t = Invoke-Commands '[Console]::Out.Write("a" + [char]0 + "b"); 1..20000'
    Test-That 'keeps the start and the end of long output' ($t.content -match 'a b1' -and $t.content -match '\d\n\[output cut\]\n[\d\s]+\n20000\s*$' -and $t.content.Length -gt 19000 -and $t.content.Length -lt 21000)
    $r = Invoke-Rope 'go' 200 "$(New-Call 'echo hi; ping -n 48 127.0.0.1', 'echo next')`n====`n200`n$pong" -program $fast
    $t = @((Read-Json $r.Body).messages | Where-Object { $_.role -eq 'tool' })
    $left = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object { $_.CommandLine -match '-n 48 127' })
    Test-That 'stops a command that takes too long, and goes on' ($t[0].content -match '(?s)hi.*stopped after 10 minutes' -and $t[1].content -match 'exit code 0\nnext' -and $r.Out -match 'pong' -and -not $left)
    $left | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    $t = @(Invoke-Commands 'echo ran >> n.txt', ("echo ran >> n.txt #" + 'x' * 40000), '')
    Test-That 'answers a request it cannot run' ($t.Count -eq 3 -and $t[1].content -match 'too long' -and $t[2].content -match 'missing' -and @(Get-Content "$work\n.txt").Count -eq 1)
    $r = Invoke-Rope 'go' 200 "$('{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"id0","type":"function","function":{"name":"run","arguments":"{\"comm"}}]}}]}')`n====`n200`n$pong"
    Test-That 'answers a broken request' ((Read-Json $r.Body).messages[-1].content -match 'missing')
    foreach ($cut in '"{\"comm"', '"{\"command\":\"echo bad\""', '""', '"{"') {
        $two = (New-Call 'echo one', 'CUT') -replace '"arguments":"[^,]*CUT[^,]*"}', "`"arguments`":$($cut -replace '\$', '$$$$')}"
        $r = Invoke-Rope 'go' 200 "$two`n====`n200`n$pong"
        $m = (Read-Json $r.Body).messages
        Test-That "repairs a request that was cut off: $cut" ($m[1].tool_calls[0].function.arguments -eq '{"command":"echo one"}' -and $m[1].tool_calls[1].function.arguments -ceq '{}' -and $m[1].tool_calls[1].id -eq 'id1' -and $m[2].content -match 'one' -and $m[3].content -match 'cut off')
    }
    $r = Invoke-Rope 'go' 200 "$('{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"id0","type":"function","function":{"name":"run","arguments":{"command":"echo object"}}}]}}]}')`n====`n200`n$pong"
    Test-That 'runs a command that is not sent as text' ((Read-Json $r.Body).messages[-1].content -match 'exit code 0\nobject')
    $r = Invoke-Rope 'go' 200 "$((New-Call 'echo after') -replace '"content":null', '"content":"a\u123\\"')`n====`n200`n$pong"
    Test-That 'a damaged escape does not lose the command' ($r.Out.Contains('$ echo after'))
    $t = Invoke-Commands "'$([char]0xe9)$([char]0x11f)' | findstr ."
    Test-That 'keeps letters that go from one program to another' ($t.content.Contains("$([char]0xe9)$([char]0x11f)"))
    # Writes without a pause for a few seconds, one byte at a time.
    [IO.File]::WriteAllText("$work\bg.ps1", @'
Add-Type 'public class B { public static void Go() { var o = System.Console.OpenStandardOutput(); var b = new byte[] { 66 }; var w = System.Diagnostics.Stopwatch.StartNew(); while (w.ElapsedMilliseconds < 1500) o.Write(b, 0, 1); } }'
[IO.File]::WriteAllText('bg.txt', $pid)
[B]::Go()
'@)
    $t = Invoke-Commands 'echo first; $p = Start-Process powershell -NoNewWindow -PassThru -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File bg.ps1"; while (!(Test-Path bg.txt)) { sleep -m 20 }; sleep -m 200'
    # It holds the files of this test until it ends.
    $left = Get-Process -Id (Get-Content "$work\bg.txt") -ErrorAction SilentlyContinue
    if ($left) { $null = $left.WaitForExit(10000) }
    Test-That 'keeps the first lines while a background program writes' ($t.content -match 'exit code 0\nfirst\r?\nB')
    $old = $env:TMP, $env:TEMP
    $env:TMP = $env:TEMP = "$tmp\in\none"     # in is a file, so this folder cannot exist
    $t = Invoke-Commands 'echo lost; [IO.File]::WriteAllText("$pwd\\ran.txt", "x")'
    $env:TMP, $env:TEMP = $old
    Test-That 'says that the output is lost without a temporary file' ($t.content -match 'temporary file' -and (Test-Path "$work\ran.txt"))
    $r = Invoke-Rope "go`r`nagain" 200 "$(New-Call 'echo one')`n====`n$(New-Failure "500`n{}")`n====`n200`n$pong" -program $fast
    Test-That 'an error halfway keeps the work so far' ((((Read-Json $r.Body).messages.role) -join ',') -eq 'user,assistant,tool,user')
    $t = Invoke-Commands '(Start-Process ping -NoNewWindow -PassThru -ArgumentList "-n 60 127.0.0.1").Id > id.txt; echo started'
    $left = Get-Process -Id (Get-Content "$work\id.txt") -ErrorAction SilentlyContinue
    Test-That 'does not wait for a program left in the background' ($t.content -match 'started' -and $left.Name -eq 'ping')
    if ($left.Name -eq 'ping') { $left.Kill(); $left.WaitForExit() }

    $null = Invoke-Commands 'echo one', 'cmd /c "echo note 1>&2" 2>&1'
    Test-That 'a command that works is not marked' ($r.Out -match 'echo note' -and $r.Out -notmatch 'failed')
    $t = Invoke-Commands 'Get-Content missing.txt'
    Test-That 'marks a command that fails' ($r.Out.Contains("$ Get-Content missing.txt`n  failed`n") -and $t.content -match 'exit code 1\b')
    $r = Invoke-Rope 'x' 200 $pong
    Test-That 'puts ~ before an answer and empty lines around it' ($r.Out -ceq "> `n~ pong`n`n> ")
    $r = Invoke-Rope 'x' 200 "$((New-Call 'echo one', 'echo two') -replace '"content":null', '"content":"note"')`n====`n200`n$(New-Call 'echo three')`n====`n200`n$pong"
    Test-That 'keeps commands together, with an empty line around them' ($r.Out -ceq "> `n~ note`n`n$ echo one`n$ echo two`n$ echo three`n`n~ pong`n`n> ")
    $system = (ConvertFrom-Json $r.Body).messages[0]
    Test-That 'asks for short plain text' ($system.role -eq 'system' -and $system.content -match 'plain text')

    [IO.File]::WriteAllText("$tmp\in", "be-slow`r`ndrop-me`r`n", $utf8)
    [IO.File]::WriteAllText("$tmp\reply", "200`n$(New-Call 'cmd /c exit 3', 'Write-Progress (''busy'' + ''bar''); sleep 1; echo one')`n====`n200`n$($pong -replace 'pong', 'po\u001b[31mng\u0007')", $utf8)
    # The older console only knows 16 colors, so these are the ones nearest to the two blues.
    $gray = '[DarkCyan]'; $light = '[Cyan]'
    $tag = "$gray$('~' * 22)`n $gray~~~~ ${light}rope $gray~ ${light}agent $gray~~~~`n  $gray$('~' * 22)`n"
    $window = Start-Window $terminal $tmp $fast
    if (-not $window.WaitForExit(30000)) { $window.Kill() }
    $screen = ConvertFrom-Json ([IO.File]::ReadAllText("$tmp\screen", $utf8))
    $lines = $screen.Lines -join "`n"
    Test-That 'shows that it is working, in blue under an empty line' $screen.Waiting
    Test-That 'shows no progress bar of a command' ($screen.Progress -eq $false)
    Test-That 'removes the working line' ($lines -and $lines -notmatch 'working')
    $lines, $lost = $lines -split 'Cannot reach the service: ', 2
    Test-That 'a lost connection still shows its cause, then a colored prompt' ($lost -match '(?s)^\S.*\[DarkCyan\]>$')
    $want = "$tag`n[DarkCyan]>`n[DarkGray]$ cmd /c exit 3`n[Red]  failed`n[DarkGray]$ Write-Progress ('busy' + 'bar'); sleep 1; echo one`n`n[Blue]~ [Normal]po [31mng`n`n[DarkCyan]>`n[Red]! " -replace '\[Red\]  ', '  [Red]'
    Test-That 'starts with its name, colors the parts and shows no control codes' ($lines.TrimStart("`n") -ceq $want)
    if ($lines.TrimStart("`n") -cne $want) { $lines }

    if (-not $typing.WaitForExit(30000)) { $typing.Kill() }
    $screen = ConvertFrom-Json ([IO.File]::ReadAllText("$keys\screen", $utf8))
    $want = "$tag`n[DarkCyan]> [Normal]wait-long`n`n[Yellow]? interrupted`n`n[DarkCyan]> [Normal]go`n`n[DarkGray]$ echo hi; .\mode.ps1; ping -n $pings 127.0.0.1`n`n[Yellow]? interrupted`n`n[DarkCyan]> [Normal]after`nthat`n`n[Blue]~ [Normal]pong`n`n[DarkCyan]>"
    $screen.Lines = @(($screen.Lines -join "`n").TrimStart("`n") -split "`n")       # the first line is above the input, at the bottom of the window
    $screen.Long = @(($screen.Long -join "`n").TrimStart("`n") -split "`n")
    Test-That 'Enter without a message prints nothing' ($screen.Empty[0] -match '>' -and $screen.Empty[0] -ceq $screen.Empty[1])
    Test-That "the input stays at the bottom, also while rope works, and the chat is above it ($($screen.Place -join ' | '))" (($screen.Place -join '|') -ceq "$('~' * 22)||>|* working...|>|0.0K (0%)  m|`$ echo hi; .\mode.ps1; ping -n $pings 127.0.0.1|>|0.0K (0%)  m|~ pong|>")
    Test-That "Esc interrupts the AI and a command ($($screen.First) and $($screen.Second) ms)" (($screen.Lines -join "`n") -ceq $want -and $screen.First -lt 1500 -and $screen.Second -lt 1500)
    if (($screen.Lines -join "`n") -cne $want) { $screen.Lines }
    Test-That "the statistics stay in the last line of the window, also after a new window size ($($screen.Status -join ' | '))" (($screen.Status -join '|') -ceq '0.0K  m|12.3K (6%)  m|12.3K (6%)  m|0.9K (0%)  m|0.9K (0%)  m|0.9K (0%)  m|' -and $screen.Left -eq 0)
    $want = "$($want.Substring(0, $want.Length - 1))> [Normal]more`n`n[Blue]~ [Normal]$((1..99 | ForEach-Object { "row $_" }) -join "`n")`n`n[DarkCyan]> [Normal]$('long' * 80)`n`n[Blue]~ [Normal]end`n`n[DarkCyan]>"
    Test-That "the chat stays directly above the input in a higher window ($($screen.Higher -join ' | '))" (($screen.Higher -join '|') -ceq '~ end|>|0.9K (0%)  m')
    Test-That "the chat comes back after a very low window ($($screen.Again -join ' | '))" (($screen.Again -join '|') -match '^[long]+\|~ end\|>\|0\.9K \(0%\)  m$')
    Test-That 'a long answer scrolls and stays complete' ((($screen.Long -join "`n") -replace '(?<=[long])\n(?=[long])') -ceq $want)
    if ((($screen.Long -join "`n") -replace '(?<=[long])\n(?=[long])') -cne $want) { $screen.Long }
    Test-That "Ctrl+C closes rope, also when another program switched it off ($($screen.Prompt), $($screen.Running), $($screen.Closed))" ($screen.Prompt -and $screen.Running -and $screen.Closed)
    Test-That "Esc stops the programs of a command ($($screen.Before) to $($screen.After)), and the commands after it" ($screen.Before -eq 1 -and $screen.After -eq 0 -and -not (Test-Path "$work\never.txt"))
    $m = (Read-Json ([IO.File]::ReadAllText("$keys\request", $utf8) -split "`n", 3)[2]).messages
    Test-That 'the AI knows that it was interrupted' (($m.role -join ',') -eq 'user,assistant,user,assistant,tool,tool,assistant,user,assistant,user,assistant,user' -and $m[1].content -match 'interrupted' -and $m[4].content -match 'hi' -and $m[4].content -match 'interrupted' -and $m[5].content -match 'interrupted')
    Test-That 'pasted lines are one message' ($m[7].content -ceq "after`r`nthat")

    if (-not $starting.WaitForExit(30000)) { $starting.Kill() }
    $screen = ConvertFrom-Json ([IO.File]::ReadAllText("$start\screen", $utf8))
    Test-That "knows the limit after a failed start, and after a command before the first message ($($screen.Status -join ' | '))" (($screen.Status -join '|') -ceq '12.3K (6%)  m|12.3K (6%)  m')
    if (-not $queueing.WaitForExit(30000)) { $queueing.Kill() }
    $screen = ConvertFrom-Json ([IO.File]::ReadAllText("$later\screen", $utf8))
    Test-That "shows the queue and what the user types while a command runs ($($screen.Block -join ' | '))" (($screen.Block -join '|') -ceq '|queued: now|queued: too|queued: !echo own|queued: late||> half_')
    Test-That "text without Enter comes back when rope is ready ($($screen.Draft -join ' | '))" (($screen.Draft -join '|') -ceq '> half|12.3K (6%)  m')
    $want = "$tag`n[DarkCyan]> [Normal]go`n`n[DarkGray]$ sleep 4; echo one`n`n[DarkCyan]> [Normal]now`n`n[DarkCyan]> [Normal]too`n`n[Blue]~ [Normal]pong`n`n[DarkCyan]> [Normal]!echo own`n`n[DarkGray]$ echo own`nown`n`n[DarkCyan]> [Normal]late`n`n[Blue]~ [Normal]pong`n`n[DarkCyan]> [Normal]half"
    $got = (($screen.Lines -join "`n").TrimStart("`n") -replace "own`n`n`n", "own`n`n")
    Test-That 'queued messages appear in the conversation in their order' ($got -ceq $want)
    if ($got -cne $want) { $got }
    $talk = foreach ($name in 'first', 'request') { ((Read-Json ([IO.File]::ReadAllText("$later\$name", $utf8) -split "`n", 3)[2]).messages | ForEach-Object { "$($_.role):$($_.content)" -replace '(?s)^tool.*|\$ echo.*', 'ran' }) -join '|' }
    $want = 'user:go|assistant:|ran|user:now|assistant:OK|user:too|assistant:pong|user:ran|assistant:OK|user:late|assistant:pong|user:half'
    Test-That "the AI gets queued messages after the command, and rope runs commands after the task" ($talk[0] -ceq $want)
    if ($talk[0] -cne $want) { $talk[0] }
    $want += "|assistant:pong|user:wait-long|assistant:[interrupted by the user]|user:pasted`nlines|assistant:pong|user:kept"
    Test-That "Esc sends the next message, and after an error Enter does ($($screen.Count))" ($talk[1] -ceq $want -and $screen.Count -eq 7)
    if ($talk[1] -cne $want) { $talk[1] }

    $r = Invoke-Rope "!echo hi; cmd /c exit 3`r`nwhat was that`r`n!" 200 $pong
    $m = (Read-Json $r.Body).messages
    Test-That '! runs a command of the user and shows its output' ($r.Out.StartsWith("> `n$ echo hi; cmd /c exit 3`n  failed`nhi") -and $r.Out -match 'hi\s*\n\n> \n~ pong' -and $r.Count -eq 2)
    Test-That 'the AI knows what the user ran' (($m.role -join ',') -eq 'user,assistant,user,assistant,user' -and $m[0].content -match '^\$ echo hi; cmd /c exit 3\nexit code 3\nhi\s*$' -and $m[2].content -ceq 'what was that')
    Test-That '! alone goes to the AI' ($m[4].content -ceq '!')

    # The commands of rope itself.
    function Get-Talk { ((Read-Json $r.Body).messages | ForEach-Object { "$($_.role):$($_.content)" }) -join '|' }
    $r = Invoke-Rope '/help'
    Test-That '/help lists the commands' (@('new', 'compact', 'context', 'model', 'effort' | Where-Object { -not $r.Out.Contains("/$_") }).Count -eq 0 -and $r.Out -match '(?m)^!' -and $r.Count -eq 0)
    foreach ($text in './build.bat fails', '/new file please', '/model is slow', '/', '/help me', 'use /new') {
        $r = Invoke-Rope $text 200 $pong
        Test-That "goes to the AI: $text" ((Get-Talk) -ceq "user:$text")
    }
    $r = Invoke-Rope "one`r`n/new `r`ntwo" 200 $pong
    Test-That '/new forgets the conversation' ((Get-Talk) -ceq 'user:two' -and $r.Out.Contains("`n* new conversation`n`n> "))

    Set-Settings 'test-key' $url 'm'
    $r = Invoke-Rope '/model'
    Test-That '/model shows the model and those that rope can use' ($r.Out -ceq "> `n* model: m`n  m`n  plain`n`n> ")
    $r = Invoke-Rope "/model other`r`n/model nope`r`nhi" 200 $pong
    Test-That '/model refuses a model that does not work' ([regex]::Matches($r.Out, '! rope cannot use this model: (other|nope)\n').Count -eq 2 -and (Read-Json $r.Body).model -eq 'm')
    $r = Invoke-Rope "/effort`r`n/effort max`r`n/effort high`r`nhi" 200 $pong
    Test-That '/effort lists the levels and changes them' ($r.Out.Contains("* effort: default`n  low`n  high`n") -and $r.Out.Contains('! This model has no such effort: max') -and $r.Out.Contains('* effort: high') -and (Read-Json $r.Body).reasoning_effort -eq 'high')
    $r = Invoke-Rope 'hi' 200 $pong
    Test-That 'the next start keeps the effort' ((Read-Json $r.Body).reasoning_effort -eq 'high')
    $r = Invoke-Rope "one`r`n/model plain`r`ntwo" 200 $pong
    $json = Read-Json $r.Body
    Test-That '/model changes the model and keeps the conversation' ($json.model -eq 'plain' -and (Get-Talk) -ceq 'user:one|assistant:pong|user:two')
    Test-That 'an effort that the new model does not have is dropped' ($null -eq $json.reasoning_effort -and $r.Out.Contains('* effort: default'))
    $r = Invoke-Rope "/effort high`r`nhi" 200 $pong
    $json = Read-Json $r.Body
    Test-That 'the next start keeps the model' ($json.model -eq 'plain' -and $null -eq $json.reasoning_effort)
    Set-Settings 'test-key' $url 'm'
    $r = Invoke-Rope "/effort high`r`n/effort default`r`nhi" 200 $pong
    Test-That '/effort default goes back' ($null -eq (Read-Json $r.Body).reasoning_effort)

    $short = $pong -replace 'pong', 'the short \"story\"'
    $told = "user:Summary of the conversation so far:`nthe short `"story`"|assistant:OK"
    $r = Invoke-Rope "/compact`r`none`r`n/compact`r`ntwo" 200 "$pong`n====`n200`n$short`n====`n200`n$pong"
    Test-That '/compact goes on with a summary' ((Get-Talk) -ceq "$told|user:two" -and $r.Count -eq 3 -and $r.Out.Contains('! Nothing to compact.') -and $r.Out.Contains("`n* compacted`n"))
    foreach ($bad in (New-Failure "500`n{}"), "200`n$($pong -replace 'pong')") {
        $r = Invoke-Rope "one`r`n/compact`r`ntwo" 200 "$pong`n====`n$bad`n====`n200`n$pong" -program $fast
        Test-That "keeps the conversation when compacting fails: $(($bad -split "`n")[0])" ((Get-Talk) -ceq 'user:one|assistant:pong|user:two' -and $r.Out -notmatch 'compacted')
    }
    $r = Invoke-Rope "/context`r`n/context 5`r`n/context 100x`r`n/context 100k`r`n/context`r`none`r`ntwo" 200 $pong
    Test-That '/context sets a limit' ([regex]::Matches($r.Out, '! Use a number from 10k').Count -eq 2 -and [regex]::Matches($r.Out, '\* context: (max|100k)\n').Count -eq 3 -and (Get-Talk) -ceq 'user:one|assistant:pong|user:two')
    $r = Invoke-Rope "/context 13k`r`none`r`ntwo" 200 "$pong`n====`n200`n$short`n====`n200`n$pong"
    Test-That 'compacts at 90% of the limit' ((Get-Talk) -ceq "$told|user:two" -and $r.Count -eq 3)
    $r = Invoke-Rope "one`r`ntwo" 200 "$pong`n====`n$(New-Failure "500`n{}")`n====`n200`n$pong" -program $fast
    Test-That 'the next start keeps the limit, and a failed summary sends nothing more' ($r.Count -eq 5 -and (Get-Talk) -match '^user:one\|assistant:pong\|user:' -and $r.Out -notmatch 'compacted')
    $work2 = (New-Call 'echo one') -replace '\]\}\}\]\}$', ']}}],"usage":{"total_tokens":12000,"completion_tokens":5}}'
    $r = Invoke-Rope 'go' 200 "$work2`n====`n200`n$short`n====`n200`n$pong"
    Test-That 'compacts in the middle of a task and goes on' ((Get-Talk) -ceq "$told|user:Continue." -and $r.Out -match 'compacted(?s:.*)~ pong')
    $r = Invoke-Rope "/context max`r`none`r`ntwo" 200 $pong
    Test-That '/context max removes the limit' ($r.Count -eq 2 -and $r.Out.Contains('* context: max'))

    foreach ($bad in 'https://127.0.0.1:1', 'not a url') {
        Set-Settings 'test-key' $bad 'test-model'
        $r = Invoke-Rope 'x' -program $fast
        Test-That "reports an address that does not work: $bad" ($r.Out -match '(?s)^> \n! Cannot reach the service: [^\n]+\n\n> $')
    }
} catch {
    Test-That "the test itself stopped: $_" $false
} finally {
    # When a window had to be closed, its rope and the ping of the check can still run.
    if ($typing -and -not $typing.HasExited) {
        Get-CimInstance Win32_Process | Where-Object { ($_.Name -eq 'rope.exe' -and $_.ExecutablePath -eq $exe -and $_.ParentProcessId -eq $typing.Id) -or $_.CommandLine -match 'ping(\.exe)?"? -n $pings 127\.0\.0\.1$' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    }
    foreach ($p in $service.Process, $second.Process, $third.Process, $fourth.Process, $typing, $queueing, $starting) { if ($p -and -not $p.HasExited) { $p.Kill(); $p.WaitForExit() } }
    Remove-Item -Recurse -Force $tmp
    "$failed failed in $([int]$watch.Elapsed.TotalSeconds) s"
    exit [int]($failed -gt 0)
}
