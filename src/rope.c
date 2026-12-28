#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winhttp.h>

#define LINE_MAX (1 << 20)      // longest message, in bytes
#define TYPED_MAX 65536         // longest message that is typed, in characters
#define BODY_MAX (16 << 20)     // longest request or reply, in bytes. More than any model takes, so the service refuses first.
#define SETTING_MAX 4096        // longest setting, in characters
#define COMMAND_MAX 32767       // longest value of an environment variable in Windows
#define OUTPUT_MAX 20000        // bytes of output the AI gets from one command: half from the start, half from the end
#define CUT "\n[output cut]\n"
#define ONCE __forceinline      // for a function with one or two callers that is smaller as a part of them. Measure it.
#define COMMAND_WAITS 40000     // longest time for a command, in waits of about 15 ms: 10 minutes
#define RETRY_WAITS 100         // time until the first new try after an error, about 1.5 s. Each next one is twice as long.
#define HEADERS L"Content-Type: application/json\r\nAuthorization: Bearer "
#define HEADERS_LENGTH (sizeof HEADERS / sizeof(WCHAR) - 1)

// The command comes in an environment variable, so it needs no quoting.
// Without the encoding, Windows PowerShell reads UTF-8 files as ANSI and damages other letters.
// $OutputEncoding does the same for text that goes to another program. Progress bars would be drawn over the screen of rope.
// PowerShell exits with 0 when one of its own commands fails, so $? is checked too.
// shortcut: only when no program ran, because a program that prints a warning can also make $? false.
#define SHELL "%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command " \
    "$PSDefaultParameterValues['Get-Content:Encoding']='utf8';$OutputEncoding=[Text.UTF8Encoding]::new();$ProgressPreference='SilentlyContinue';iex($env:ROPE_COMMAND+[char]10+'$ok=$?');" \
    "if(!$ok -and $LASTEXITCODE -eq $null){exit 1}exit $LASTEXITCODE"

#define REMOVE_LINE "\r\x1b[J\x1b[A"    // removes the line that says working and everything below it, and goes back to the empty line above it

#define ROPE_COLOR "\x1b[38;5;67m"      // grayer blue
#define NAME_COLOR "\x1b[38;5;117m"     // lighter blue
#define TAG ROPE_COLOR "~~~~~~~~~~~~~~~~~~~~~~\n" \
    " ~~~~ " NAME_COLOR "rope " ROPE_COLOR "~ " NAME_COLOR "agent " ROPE_COLOR "~~~~\n" \
    "  ~~~~~~~~~~~~~~~~~~~~~~\x1b[0m\n\n"

#define SYSTEM "{\"role\":\"system\",\"content\":\"You answer in a terminal: short, in plain text, no Markdown.\"}"

#define TOOLS "],\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"run\",\"description\":" \
    "\"Runs a Windows PowerShell 5.1 command in the current folder. Returns exit code and output. " \
    "Use it for everything, also to read and edit files. Write files with [IO.File]::WriteAllText to keep UTF-8.\"," \
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}}}]"

#define HELP "\n/help\n" \
    "/new           empty conversation\n" \
    "/compact       go on with a summary\n" \
    "/context 100k  most tokens to use, or max. Compacts at 90%\n" \
    "/model name    without a name: list\n" \
    "/effort high   how much the AI thinks, or list\n" \
    "!dir           run a command\n" \
    "Esc interrupts, Ctrl+C quits\n"

#define OK ",{\"role\":\"assistant\",\"content\":\"OK\"}"

#define COMPACT "Summarize this conversation, so you can go on with only that: what the user wants, decisions, " \
    "changed files, needed facts, open work. Run no command."

static char line[LINE_MAX];
static char body[BODY_MAX];     // the request, which holds the whole conversation
static char answer[BODY_MAX];
static WCHAR wide[BODY_MAX];
static WCHAR headers[HEADERS_LENGTH + SETTING_MAX], url[SETTING_MAX + 32], model[SETTING_MAX];
static WCHAR file[SETTING_MAX]; // path of the settings file
static DWORD used;              // bytes in body
static DWORD empty;             // bytes in body when the conversation is empty
static BOOL gap;                // the next command needs an empty line before it
static BOOL stopped;            // the user pressed Esc
static CONSOLE_SCREEN_BUFFER_INFO screen;       // what window_size saw last
static int drawn;               // size of the window when the statistics were shown
static BOOL typing;             // the user can type messages
static BOOL terminal;           // the output is a terminal, not a file
static WCHAR printed[BODY_MAX]; // what is on the screen and above it, without the statistics, to print it again in a higher window
static DWORD kept;              // characters in printed
static BOOL quiet;              // say only keeps the text, because Windows printed it already
static WCHAR queued[TYPED_MAX]; // what the user typed while rope works: messages that end with a line break, then text without Enter. Line breaks in a message are \r.
static DWORD filled, messages;  // characters and messages in queued
static const char *doing;       // the text of the last show_status
static BOOL raw;                // say prints control codes as they are
static DWORD tokens, limit;     // tokens in the conversation, and the most that the model takes. 0 when not known.
static DWORD context;           // the most tokens that the user wants, or 0
static char context_text[SETTING_MAX];  // the same as the user typed it, like 100k
static char name[SETTING_MAX];  // the model
static char effort[SETTING_MAX];        // how much the model thinks, or empty
static BOOL asked;              // for the models of the service

// Puts UTF-8 in wide, or all of it when length is -1. Returns the number of characters.
static int to_wide(const char *from, int length) {
    return MultiByteToWideChar(CP_UTF8, 0, from, length, wide, BODY_MAX);
}

static void say(const char *s) {
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    DWORD n = to_wide(s, -1);
    // Text of the AI must not be able to control the terminal, for example to hide a command.
    if (!raw) for (DWORD i = 0; i < n; i++)
        if ((wide[i] < ' ' && wide[i] && wide[i] != '\n' && wide[i] != '\t') || (wide[i] >= 0x7F && wide[i] < 0xA0)) wide[i] = ' ';
    // shortcut: forgets everything when it is full. Forget only the oldest part if somebody notices.
    if (kept + n > BODY_MAX) kept = 0;
    for (DWORD i = 0; i + 1 < n; i++) printed[kept++] = wide[i];
    if (quiet) return;
    // Fails when the output is not a console: then it gets the UTF-8 as it is.
    if (n && !WriteConsoleW(out, wide, n - 1, &n, 0))
        WriteFile(out, s, lstrlenA(s), &n, 0);
}

// Prints a color code, or something else that only makes sense in a terminal.
static void style(const char *s) {
    raw = TRUE;
    if (terminal) say(s);
    raw = FALSE;
}

static void remove_line(void) {
    DWORD before = kept;
    style(REMOVE_LINE);
    kept = before ? before - 1 : 0;     // without the line break before the line that says working
}

// Prints the color, then mark, then goes back to the normal color.
static void sign(const char *color, const char *mark) {
    style(color);
    say(mark);
    style("\x1b[0m");
}

static void report(const char *a, const char *b) {
    say(a);
    say(b);
    say("\n");
}

// Removes the statistics. Windows calls it too, for Ctrl+C and when the window closes.
static BOOL WINAPI leave(DWORD event) {
    DWORD n;
    (void)event;
    if (terminal) WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), "\x1b[J", 3, &n, 0);
    terminal = FALSE;
    return FALSE;       // Windows goes on and ends rope
}

static __declspec(noreturn) void quit(UINT code) {
    leave(0);
    ExitProcess(code);
}

static void show_error(const char *a, const char *b) {
    style("\x1b[91m");
    say("! ");
    report(a, b);
    style("\x1b[0m");
}

// An error below an empty line.
static void problem(const char *a, const char *b) {
    say("\n");
    show_error(a, b);
}

// Tells what a command of rope did.
static void notice(const char *a, const char *b) {
    sign("\x1b[94m", "\n* ");
    report(a, b);
}

static __declspec(noreturn) void fail(const char *a, const char *b) {
    show_error(a, b);
    quit(1);
}

static void add_char(char c) {
    if (used >= BODY_MAX - 1) fail("Message too long.", "");
    body[used++] = c;
    body[used] = 0;
}

static void add(const char *s) {
    while (*s) add_char(*s++);
}

static void add_number(DWORD n) {
    if (n > 9) add_number(n / 10);
    add_char((char)('0' + n % 10));
}

// Returns the most tokens that the conversation may have, or 0 when not known.
static DWORD most(void) {
    return context && (!limit || context < limit) ? context : limit;
}

// Returns the width and height of the window in one number, or 0 when the output is not a terminal.
static int window_size(void) {
    GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &screen);
    return *(int *)&screen.srWindow.Right - *(int *)&screen.srWindow.Left;      // Right and Bottom, minus Left and Top
}

static void to_utf8(const WCHAR *from, int length, char *to, int size) {
    int n = WideCharToMultiByte(CP_UTF8, 0, from, length, to, size - 1, 0, 0);
    if (!n && length) fail("Message too long.", "");
    to[n] = 0;
}

// Adds the text from first to end in queued, in one line.
static void add_typed(DWORD first, DWORD end) {
    to_utf8(queued + first, end - first, body + used, BODY_MAX - used);
    for (; body[used]; used++) if ((unsigned char)body[used] < ' ') body[used] = ' ';
}

// Returns where the text without Enter starts, behind the messages in the queue.
static DWORD draft(void) {
    DWORD i = filled;
    while (i && queued[i - 1] != '\n') i--;
    return i;
}

static void up(int lines) {
    add("\x1b[");
    add_number(lines);
    add_char('F');
}

// Prints the end of the conversation again when a part of it is not in the window any more, so that it fills this many free rows too.
// Windows Terminal does not bring back lines that a lower window moved away. Other text in the window is only removed when it is not there any more.
// shortcut: a command of several lines can lose its gray when only its end fits. Print the last color before it if that matters.
static ONCE void print_again(int rows) {
    int above = screen.dwCursorPosition.Y - screen.srWindow.Top, width = screen.srWindow.Right - screen.srWindow.Left + 1, found = 0;
    DWORD first = kept, i, n;
    while (first && found < above + rows) {
        int column = 0;
        for (i = first - 1; i && printed[i - 1] != '\n'; i--);
        n = first;
        first = i;
        for (; i < n; i++) {
            if (printed[i] == 27) while (printed[i] < 'A' || printed[i] == '[') i++;
            else if (printed[i] == '\t') column += 8 - column % 8;
            else if (printed[i] >= ' ') column += 1 + (printed[i] - 0x2E80u < 0xD800 - 0x2E80);     // Chinese and similar letters are wide
        }
        found += column ? (column + width - 1) / width : 1;
    }
    if (found <= above) return;
    WriteConsoleW(GetStdHandle(STD_OUTPUT_HANDLE), L"\x1b[H\x1b[J", 6, &n, 0);
    WriteConsoleW(GetStdHandle(STD_OUTPUT_HANDLE), printed + first, kept - first, &n, 0);
}

// Shows the statistics in the last line of the window, and goes to the place for the input three lines above it.
// With text, which says what rope does, the place for the input stays empty and text comes two lines above it.
// The cursor must be at the start of a line. Everything is normal text, so the terminal moves it along when the window changes its size.
// Between the two come the messages that wait, and what the user types now is behind the >.
// "\x1b[J" removes it. Going to the last line also makes Windows Terminal and Windows agree on the line of the cursor again after a new size.
static void show_status(const char *text) {
    DWORD end = used, before = kept, i, from = 0;
    int rows, below = 3, lines = 0;
    if (!terminal) return;
    doing = text;
    window_size();
    if (text && typing) {
        lines = screen.srWindow.Bottom - screen.srWindow.Top - 5;       // a low window has no place for all of them
        if (lines > 5) lines = 5;
        if (lines > (int)messages) lines = messages;
        if (lines < 0) lines = 0;
        below = 5 + lines;
    }
    rows = screen.srWindow.Bottom - screen.dwCursorPosition.Y - below;
    if (rows > 0) print_again(rows);
    drawn = window_size();
    rows = screen.srWindow.Bottom - screen.dwCursorPosition.Y - below;
    add("\r\x1b[J");
    for (i = below; i--;) add_char('\n');
    if (rows > 0) {     // free lines, for example in a higher window: they go above the conversation, which stays above the input
        add("\x1b[H\x1b[");
        add_number(rows);
        add_char('L');
    }
    add("\x1b[999B\x1b[?7l\x1b[90m");      // cut off at the edge of the window: a second line would move the cursor too far up
    add_number(tokens / 1000);
    add_char('.');
    add_number(tokens / 100 % 10);
    add_char('K');
    if (most()) {
        add(" (");
        add_number(tokens * 100 / most());
        add("%)");
    }
    add("  ");
    add(name);
    add("  ");
    add(effort);
    add("\x1b[3F");
    if (text && typing) {
        add("\x1b[36m>\x1b[0m ");
        i = draft();
        // shortcut: counts wide letters as one column, so the end of a long line of them is cut off. Measure them like print_again if that matters.
        rows = screen.srWindow.Right - screen.srWindow.Left - 3;
        if (i < filled) {
            add_typed((int)(filled - i) > rows ? filled - rows : i, filled);
            add_char('_');
        }
        up(lines + 1);
        add("\x1b[90m");
        for (rows = 0; rows < lines; rows++) {
            for (i = from; queued[i] != '\n'; i++);
            if (rows == lines - 1 && lines < (int)messages) {
                add("  and ");
                add_number(messages - rows);
                add(" more");
            } else {
                add("  queued: ");
                add_typed(from, i);
            }
            add_char('\n');
            from = i + 1;
        }
        up(lines + 1);
    }
    add("\x1b[?7h");
    if (text) add(text);
    style(body + end);
    kept = before;
    used = end;
    body[used] = 0;
}

// Adds s with the characters escaped that JSON does not allow in a string.
static void add_escaped(const char *s) {
    for (; *s; s++) {
        unsigned char c = *s;
        if (c < ' ') {
            add("\\u00");
            add_char('0' + (c >> 4));
            add_char("0123456789abcdef"[c & 15]);
        } else {
            if (c == '"' || c == '\\') add_char('\\');
            add_char(c);
        }
    }
}

// Lets Ctrl+C close rope, also when another program that uses this console switched that off.
static void allow_ctrl_c(HANDLE in) {
    DWORD mode;
    if (GetConsoleMode(in, &mode) && !(mode & ENABLE_PROCESSED_INPUT)) SetConsoleMode(in, mode | ENABLE_PROCESSED_INPUT);
}

// Waits a moment. Tells whether the user pressed this key, with 0 any key that types something, or with 1 also a key that moves the cursor, and rope did not read it yet.
static BOOL waiting(WORD key) {
    static INPUT_RECORD keys[16384];    // looks past what the user typed for the next message, and leaves it there
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    DWORD n = 0;
    Sleep(10);
    allow_ctrl_c(in);
    if (!PeekConsoleInputW(in, keys, 16384, &n)) return key == 1;
    while (n--) if (keys[n].EventType == KEY_EVENT && keys[n].Event.KeyEvent.bKeyDown
        && (key > 1 ? keys[n].Event.KeyEvent.wVirtualKeyCode == key
            : keys[n].Event.KeyEvent.uChar.UnicodeChar || (key && keys[n].Event.KeyEvent.wVirtualKeyCode - 33u < 14))) return TRUE;
    return FALSE;
}

// Reads one line into line, without its line break. Pasted lines come together. Returns FALSE when there is nothing more to read.
static BOOL read_line(void) {
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    DWORD n, got;
    allow_ctrl_c(in);
    if (ReadConsoleW(in, wide, TYPED_MAX, &n, 0)) {
        if (n && *wide == 26) return FALSE;     // Ctrl+Z
        // More text right after Enter is pasted. In the setup each line is an answer of its own; body is still empty then.
        // An empty first line, which is 2 characters, is not: otherwise two times Enter would take two rows.
        while (used && n - 3 < LINE_MAX / 4 && waiting(0) && ReadConsoleW(in, wide + n, TYPED_MAX, &got, 0)) n += got;
    } else {
        for (n = 0; ReadFile(in, line + n, 1, &got, 0) && got && line[n] != '\n'; n++)
            if (n == LINE_MAX - 2) fail("Message too long.", "");
        if (!n && !got) return FALSE;
        // There and back replaces bytes that are not UTF-8, which JSON does not allow.
        n = to_wide(line, n);
    }
    to_utf8(wide, n, line, LINE_MAX);
    n = lstrlenA(line);
    while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
    line[n] = 0;
    return TRUE;
}

static void load(const WCHAR *key, const WCHAR *fallback, WCHAR *value) {
    GetPrivateProfileStringW(L"rope", key, fallback, value, SETTING_MAX, file);
}

// Asks for one setting. An empty answer keeps the value it has.
static void ask(const char *question, WCHAR *value, BOOL secret) {
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    DWORD mode;
    BOOL ended;
    say(question);
    if (*value) {
        to_utf8(value, lstrlenW(value), line, LINE_MAX);
        say(" [");
        say(secret ? "saved" : line);
        say("]");
    }
    say(secret ? " (stays hidden): " : ": ");
    if (!secret || !GetConsoleMode(in, &mode)) mode = 0;
    if (mode) SetConsoleMode(in, mode & ~ENABLE_ECHO_INPUT);
    ended = !read_line();
    if (mode) {
        SetConsoleMode(in, mode);
        say("\n");
    }
    if (ended) fail("Setup stopped. Nothing is saved.", "");
    if (*line) {
        if (!MultiByteToWideChar(CP_UTF8, 0, line, -1, value, SETTING_MAX)) fail(question, " is too long.");
    } else if (!*value) fail(question, " is needed.");
}

static char *skip_space(char *p) {
    while (*p > 0 && *p <= ' ') p++;       // also skips control characters, which JSON does not have here
    return p;
}

// p is at an opening quote. Returns the closing quote, or the end of a cut-off text.
static char *string_end(char *p) {
    for (p++; *p && *p != '"'; p++)
        if (*p == '\\' && p[1]) p++;
    return p;
}

// Returns what follows the JSON value at p.
static char *skip_value(char *p) {
    int depth = 0;
    do {
        p = skip_space(p);
        if (*p == '"') p = string_end(p);
        else if (*p == '{' || *p == '[') depth++;
        else if (*p == '}' || *p == ']') depth--;
        if (!*p) return p;
        p = skip_space(p + 1);
    } while (depth > 0 || (*p && *p != ',' && *p != '}' && *p != ']'));
    return p;
}

// Returns the value of key in the JSON object at p, or 0.
static char *get(char *p, const char *key) {
    if (!p || *(p = skip_space(p)) != '{') return 0;
    do {
        char *start = skip_space(p + 1), *end;
        const char *n = key;
        if (*start != '"') return 0;
        end = string_end(start++);
        if (!*end) return 0;
        while (*n && *start == *n) start++, n++;
        p = skip_space(end + 1);
        if (*p != ':') return 0;
        p = skip_space(p + 1);
        if (!*n && start == end) return p;
        p = skip_value(p);
    } while (*p == ',');
    return 0;
}

// Returns the character of the four hex digits at p. A broken one, or a zero that would end the text, becomes U+FFFD.
static ONCE WCHAR hex4(const char *p) {
    unsigned value = 0;
    for (int i = 0; i < 4; i++) {
        unsigned c = p[i], digit = c - '0';
        if (digit > 9) digit = (c | 32) - 'a' + 10;
        if (digit > 15) return 0xFFFD;
        value = value << 4 | digit;
    }
    return (WCHAR)(value ? value : 0xFFFD);
}

// Decodes the JSON string at p in place, which never makes it longer. Returns 0 if p is not a whole string.
static char *decode(char *p) {
    char *start, *to, *end;
    if (!p || *p != '"' || !*(end = string_end(p))) return 0;
    *end = 0;
    for (start = to = ++p; *p; p++) {
        char c = *p;
        if (c == '\\') {
            const char *e = "n\nt\tr\rb\bf\f";
            int n = 0;
            if (!(c = *++p)) break;     // a damaged escape used up the character before
            if (c == 'u') {
                // All escapes in a row go to Windows together, because an emoji is two of them.
                for (;; p += 6) {
                    if (end - p < 5) return 0;
                    wide[n++] = hex4(p + 1);
                    if (p[5] != '\\' || p[6] != 'u') break;
                }
                p += 4;
                to += WideCharToMultiByte(CP_UTF8, 0, wide, n, to, n * 3, 0, 0);
                continue;
            }
            while (*e && *e != c) e += 2;
            if (*e) c = e[1];
        }
        *to++ = c;
    }
    *to = 0;
    return start;
}

// Reads what the user typed while rope works. Esc also removes the text without Enter, like Windows does.
static void read_keys(void) {
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    INPUT_RECORD key;
    DWORD n;
    BOOL changed = FALSE;
    while (PeekConsoleInputW(in, &key, 1, &n) && n && ReadConsoleInputW(in, &key, 1, &n)) {
        WCHAR c = key.Event.KeyEvent.uChar.UnicodeChar;
        // Letters typed as a number with Alt come when Alt goes up.
        if (key.EventType != KEY_EVENT || !c || !(key.Event.KeyEvent.bKeyDown || key.Event.KeyEvent.wVirtualKeyCode == VK_MENU)) continue;
        changed = TRUE;
        if (c == 27) {
            stopped = TRUE;
            filled = draft();
        } else if (c == '\b') {
            if (draft() < filled && (queued[--filled] & 0xFC00) == 0xDC00) filled--;     // the second half of a letter like an emoji
        } else if (c == '\r' && !waiting(0)) {   // more text right after Enter is pasted
            if (draft() < filled) {
                queued[filled++] = '\n';
                messages++;
            }
        } else if (filled < TYPED_MAX - 1 && (c == '\r' || c == '\n' || c == '\t' || (c >= ' ' && (c < 0x7F || c >= 0xA0)))) queued[filled++] = c == '\n' ? '\r' : c;
    }
    if (changed) show_status(doing);
}

// Moves the first message of the queue to line. With talk only one that is for the AI. Returns FALSE when there is none.
static BOOL next(BOOL talk) {
    DWORD n = 0;
    char *p;
    if (!messages || (talk && (*queued == '/' || *queued == '!'))) return FALSE;
    while (queued[n] != '\n') n++;
    to_utf8(queued, n, line, LINE_MAX);
    if (talk && !lstrcmpA(line, "exit")) return FALSE;
    for (p = line; *p; p++) if (*p == '\r') *p = '\n';
    messages--;
    filled -= ++n;
    __movsb((BYTE *)queued, (BYTE *)(queued + n), filled * sizeof *queued);
    if (talk) say("\n");
    sign("\x1b[36m", "> ");
    report(line, "");
    return TRUE;
}

// Gives the text without Enter back to Windows, which edits the next message.
static ONCE void give_back(void) {
    INPUT_RECORD key = { KEY_EVENT };
    DWORD first = draft(), i, n;
    key.Event.KeyEvent.bKeyDown = TRUE;
    key.Event.KeyEvent.wRepeatCount = 1;
    for (i = first; i < filled; i++) {
        key.Event.KeyEvent.uChar.UnicodeChar = queued[i];
        key.Event.KeyEvent.wVirtualKeyCode = queued[i] == '\r' ? VK_RETURN : 0;
        WriteConsoleInputW(GetStdHandle(STD_INPUT_HANDLE), &key, 1, &n);
    }
    filled = first;
}

// Waits a moment. Returns TRUE when the user pressed Esc since the last message.
static BOOL interrupted(void) {
    if (waiting(VK_ESCAPE)) {
        stopped = TRUE;
        if (!typing || !terminal) FlushConsoleInputBuffer(GetStdHandle(STD_INPUT_HANDLE));
    }
    if (typing && terminal) read_keys();
    return stopped;
}

static BOOL report_network(void) {
    DWORD error = GetLastError();
    // The mask replaces line breaks with spaces.
    DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_HMODULE | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS | FORMAT_MESSAGE_MAX_WIDTH_MASK,
                             GetModuleHandleW(L"winhttp.dll"), error, 0, wide, 16384, 0);
    to_utf8(wide, n, line, LINE_MAX);
    problem("Cannot reach the service: ", line);
    return FALSE;
}

// WinHTTP works in the background and tells here what it finished, because a request that blocks cannot be stopped safely.
static volatile DWORD step, step_result;

static void CALLBACK on_step(HINTERNET handle, DWORD_PTR given, DWORD status, void *info, DWORD length) {
    (void)handle, (void)given;
    step_result = status == WINHTTP_CALLBACK_STATUS_REQUEST_ERROR ? ((WINHTTP_ASYNC_RESULT *)info)->dwError : length;
    step = status;
}

// Waits until a step of the request is finished. started tells whether it began. Returns FALSE when it failed or the user pressed Esc.
static BOOL finish(BOOL started) {
    if (!started) return FALSE;
    while (!step) if (interrupted()) return FALSE;
    if (step == WINHTTP_CALLBACK_STATUS_REQUEST_ERROR) {
        SetLastError(step_result);
        return FALSE;
    }
    step = 0;
    return TRUE;
}

// Tells whether s contains word, which is in small letters. Capital letters in s count as small ones.
static BOOL contains(const char *s, const char *word) {
    int i;
    for (; *s; s++) {
        for (i = 0; word[i] && s[i] && (s[i] | 32) == word[i]; i++);
        if (!word[i]) return TRUE;
    }
    return FALSE;
}

// Tells whether the message of an error says that the conversation is too long.
// shortcut: each service words this differently, so these words can miss one. Add its word then.
static ONCE BOOL too_long(const char *message) {
    const char *word = "context length\0context window\0context size\0max length\0prompt length\0reduce the length\0number of tokens\0too long\0input limit\0";
    if (contains(message, "rate limit")) return FALSE;
    for (; *word; word += lstrlenA(word) + 1) if (contains(message, word)) return TRUE;
    return FALSE;
}

// Returns the number at p, or 0.
static DWORD number(const char *p) {
    DWORD n = 0;
    while (p && *p >= '0' && *p <= '9') n = n * 10 + *p++ - '0';
    return n;
}

// Sends size bytes of body to path at the service. Puts what comes back in answer, and its status in status.
static BOOL send(const WCHAR *verb, const WCHAR *path, DWORD size, DWORD *status) {
    static WCHAR host[256];
    static URL_COMPONENTSW parts;   // static, because clearing a local one needs the C runtime
    static HINTERNET connection;    // stays open for the whole conversation
    static int base;                // length of the address without path
    HINTERNET session, request;
    DWORD never = WINHTTP_OPTION_REDIRECT_POLICY_NEVER, length = 0, error, wait = 30 * 60 * 1000;   // the answer comes only when the AI has finished
    BOOL ok;

    if (!base) base = lstrlenW(url);
    url[base] = 0;
    lstrcatW(url, path);
    if (!connection) {
        parts.dwStructSize = sizeof parts;
        parts.lpszHostName = host;
        parts.dwHostNameLength = 256;
        parts.dwUrlPathLength = 1;
        if (!WinHttpCrackUrl(url, 0, 0, &parts)
            || !(session = WinHttpOpen(L"rope", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, 0, 0, WINHTTP_FLAG_ASYNC))
            || !WinHttpSetTimeouts(session, 0, 60000, 60000, wait)
            || !WinHttpSetOption(session, WINHTTP_OPTION_RECEIVE_RESPONSE_TIMEOUT, &wait, sizeof wait)
            // WinHTTP would send the API key to the new address too.
            || !WinHttpSetOption(session, WINHTTP_OPTION_REDIRECT_POLICY, &never, sizeof never)
            // Before the connection is made, because that takes over the callback of the session.
            || WinHttpSetStatusCallback(session, on_step, WINHTTP_CALLBACK_FLAG_ALL_COMPLETIONS | WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING, 0)
                == WINHTTP_INVALID_STATUS_CALLBACK
            || !(connection = WinHttpConnect(session, host, parts.nPort, 0)))
            return FALSE;
    }
    style("\n");
    show_status("\x1b[94m* working...\x1b[0m");
    request = WinHttpOpenRequest(connection, verb, parts.lpszUrlPath, 0, 0, 0,
                                 parts.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0);
    ok = request
        && finish(WinHttpSendRequest(request, headers, (DWORD)-1, body, size, size, 1))      // Windows promises the last call of on_step only when this is not 0
        && finish(WinHttpReceiveResponse(request, 0));
    size = sizeof *status;
    ok = ok && WinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, 0, status, &size, 0);
    while (ok && (ok = finish(WinHttpReadData(request, answer + length, BODY_MAX - 1 - length, 0))) != 0 && step_result)
        length += step_result;
    error = GetLastError();
    // Until the request is closed, WinHTTP can still use body and answer.
    if (request) for (WinHttpCloseHandle(request); step != WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING;) Sleep(1);
    step = 0;
    answer[length] = 0;
    remove_line();
    SetLastError(error);
    return ok;
}

// Tells whether the JSON text at p is word. Does not change it.
static BOOL same(const char *p, const char *word) {
    if (!p || *p++ != '"') return FALSE;
    while (*word && *p == *word) p++, word++;
    return !*word && *p == '"';
}

// Returns the model with this id in the list at p, or the text that is word, or 0.
static char *find(char *p, const char *word) {
    if (p && *p) do {
        char *item = skip_space(p + 1);
        if (same(item, word) || same(get(item, "id"), word)) return item;
        p = skip_value(item);
    } while (*p == ',');
    return 0;
}

// Tells whether rope can use this model. OpenCode names the kinds of requests that each model takes.
static ONCE BOOL usable(char *item) {
    char *api = get(item, "api");
    return !api || get(api, "chat-completions");
}

// Returns the list of efforts that a model has, or 0.
static char *levels(char *item) {
    char *p = get(get(get(item, "capabilities"), "reasoning"), "effort");
    return p && *p == '[' ? p : 0;
}

// shortcut: only OpenCode is known to tell the limit like this. Add the names that another service uses then.
static void set_limit(char *item) {
    limit = number(get(get(item, "limit"), "context"));
}

// Asks the service for its models. Returns the list, an empty text when the service has none, or 0 after an error or Esc.
static char *models(void) {
    DWORD status;
    char *p;
    if (!send(L"GET", L"/models", 0, &status)) {
        if (!stopped) report_network();
        return 0;
    }
    p = get(answer, "data");
    if (!p || *p != '[') p = "";
    if (status < 500 && status != 429) {        // else the next message asks again
        asked = TRUE;
        set_limit(find(p, name));
    }
    return p;
}

// Sends the conversation to the service and puts what comes back in answer. Tries again when the service has a problem. Reports an error and returns FALSE if that fails.
// Empties the conversation when it is too long for the model.
static BOOL post(void) {
    char *reply, *message, *title;
    DWORD status = 0, wait = RETRY_WAITS, i;
    BOOL ok;

    if (terminal && !asked && !models()) return FALSE;
    // What comes behind the messages, so the user can change it at any time.
    add(TOOLS ",\"model\":\"");
    add_escaped(name);
    if (*effort) add("\",\"reasoning_effort\":\"");
    add_escaped(effort);
    add("\"}");
    for (;; wait *= 2) {
        ok = send(L"POST", L"/chat/completions", used, &status);
        if (stopped) return FALSE;
        if (wait == RETRY_WAITS * 8 || (ok && status != 429 && status < 500)) break;
        style("\n");
        show_status("\x1b[94m* trying again...\x1b[0m");
        for (i = 0; i < wait && !interrupted(); i++);
        remove_line();
        if (stopped) return FALSE;
    }
    if (!ok) return report_network();

    // Services send an error as {"error":{"message":""}}, in a list, as {"error":""}, as {"message":""} or as plain text. Some do it with status 200.
    reply = skip_space(answer);
    if (*reply == '[') reply++;
    message = get(reply, "error");
    if (message && *message == '{') message = get(message, "message");
    message = decode(message);
    if (status == 200 && (!message || !*message)) return TRUE;
    if (!message) message = decode(get(reply, "message"));
    if (!message && *reply != '{' && *reply != '<') message = answer;
    title = body + used;        // behind the request, which is not needed any more
    add("HTTP ");
    add_number(status);
    add(": ");
    problem(title, status / 100 == 3 ? "New address. Enter it with: rope setup" : message ? message : answer);
    if (status == 413 || ((status == 400 || status == 200) && message && too_long(message))) {
        show_error("Conversation too long. Starting a new one.", "");
        used = empty;
        tokens = 0;
    }
    return FALSE;
}

// Runs a command and adds its exit code and output to the conversation.
static void run(const char *command) {
    static STARTUPINFOA startup;
    SECURITY_ATTRIBUTES inherit = { sizeof inherit, 0, TRUE };
    PROCESS_INFORMATION process;
    WCHAR path[MAX_PATH];
    HANDLE output, job;
    UINT codepage = GetConsoleOutputCP();
    static OVERLAPPED start;    // reads from the start, at a place of its own: a program in the background can still write
    HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
    DWORD code, n = 0, i, mode = 0, waits = 0;

    if (stopped) {
        add("Not run: interrupted.");
        return;
    }
    if (!command || !*command) {
        add("Command missing or cut off. Resend it.");
        return;
    }
    style("\x1b[90m");
    if (gap) say("\n");
    gap = FALSE;
    report("$ ", command);
    style("\x1b[0m");
    show_status("\x1b[0m");
    n = to_wide(command, -1);
    if (n > COMMAND_MAX || !SetEnvironmentVariableW(L"ROPE_COMMAND", wide)) {
        add("The command is too long.");
        return;
    }
    // A file and not a pipe: a pipe stays open as long as a program that the command left in the background.
    GetTempPathW(MAX_PATH, path);
    GetTempFileNameW(path, L"rop", 0, path);
    output = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                         &inherit, CREATE_ALWAYS, FILE_FLAG_DELETE_ON_CLOSE, 0);
    startup.cb = sizeof startup;
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = CreateFileW(L"NUL", GENERIC_READ, 0, &inherit, OPEN_EXISTING, 0, 0);
    startup.hStdOutput = startup.hStdError = output;
    ExpandEnvironmentStringsA(SHELL, line, LINE_MAX);
    SetConsoleOutputCP(CP_UTF8);    // PowerShell writes its output in the code page of the console
    GetConsoleMode(in, &mode);
    // It starts suspended, so the job holds every program that the command starts, and Esc can stop them all.
    if (CreateProcessA(0, line, 0, 0, TRUE, CREATE_SUSPENDED, 0, 0, &startup, &process)) {
        job = CreateJobObjectW(0, 0);
        AssignProcessToJobObject(job, process.hProcess);
        ResumeThread(process.hThread);
        while (WaitForSingleObject(process.hProcess, 0)) if (interrupted() || ++waits > COMMAND_WAITS) TerminateJobObject(job, 1);
        CloseHandle(job);
        style("\x1b[J");
        GetExitCodeProcess(process.hProcess, &code);
        CloseHandle(process.hThread);
        CloseHandle(process.hProcess);
        add("exit code ");
        add_number(code);
        if (code && !stopped) {
            sign("\x1b[91m", "  failed\n");
        }
        add("\\n");
        // shortcut: the end of more than 32 MB is not the real end. Look at the size of the file if that matters.
        ReadFile(output, wide, sizeof wide, &n, &start);
        __movsb((BYTE *)line, (BYTE *)wide, OUTPUT_MAX);
        if (n > OUTPUT_MAX) {
            __movsb((BYTE *)line + OUTPUT_MAX / 2, (BYTE *)CUT, sizeof CUT - 1);
            __movsb((BYTE *)line + OUTPUT_MAX / 2 + sizeof CUT - 1, (BYTE *)wide + n - OUTPUT_MAX / 2, OUTPUT_MAX / 2);
            n = OUTPUT_MAX + sizeof CUT - 1;
        }
        // There and back replaces bytes that are not UTF-8, which JSON does not allow.
        n = to_wide(line, n);
        for (i = 0; i < n; i++) if (!wide[i]) wide[i] = ' ';
        to_utf8(wide, n, line, LINE_MAX);
        add_escaped(line);
        if (output == INVALID_HANDLE_VALUE) add("[output lost: no temporary file]");
        if (stopped) add("\\n[interrupted by the user]");
        if (waits > COMMAND_WAITS) add("\\n[stopped after 10 minutes]");
    } else add("PowerShell does not start.");
    SetConsoleOutputCP(codepage);
    if (mode) SetConsoleMode(in, mode);     // a program that was stopped cannot do this itself
    CloseHandle(startup.hStdInput);
    CloseHandle(output);
}

// Runs each command in the list of tool calls at p. The copy of the list in body is shift bytes further than p.
static ONCE void run_all(char *p, INT_PTR shift) {
    do {
        char *call = skip_space(p + 1), *id = get(call, "id"), *given = get(get(call, "function"), "arguments"), *text = given, *end;
        p = skip_value(call);
        // Decoding changes the text, so everything is looked up first.
        id = decode(id);
        if (given && *given == '"') {
            char *after = skip_value(given) + shift;
            text = decode(given);
            for (end = text ? text + lstrlenA(text) : 0; end > text && end[-1] <= ' '; end--);
            if (end == text || end[-1] != '}') {
                // Cut off. A strict service would refuse the whole conversation from now on, so the copy gets an empty object.
                text = 0;
                add("    ");
                for (end = body + used - 5; end >= given + shift; end--) end[4] = *end;
                __stosb((BYTE *)given + shift, ' ', after + 4 - (given + shift));     // a loop would become a call of the C runtime
                for (int i = 0; i < 4; i++) given[shift + i] = "\"{}\""[i];
                shift += 4;
            }
        }
        add(",{\"role\":\"tool\",\"tool_call_id\":\"");
        if (id) add_escaped(id);
        add("\",\"content\":\"");
        run(decode(get(text, "command")));
        add("\"}");
    } while (*p == ',');
}

// Prints an answer of the AI, which is a text or a list of parts. Returns FALSE when there is nothing to print.
static BOOL show(char *text) {
    BOOL shown = FALSE;
    if (text && *text == '[') {
        do {
            char *part = skip_space(text + 1);
            if (*part != '{') break;
            text = skip_value(part);
            if (show(get(part, "text"))) shown = TRUE;
        } while (*text == ',');
        return shown;
    }
    text = decode(text);
    if (!text || !*text) return FALSE;
    sign("\x1b[94m", "\n~ ");
    report(text, "");
    gap = TRUE;     // the first command brings its own empty line
    return TRUE;
}

// Returns the message of the AI in answer, or 0.
static char *reply_message(void) {
    char *p = get(answer, "choices");
    p = p && *p == '[' ? get(p + 1, "message") : 0;
    return p && *p == '{' ? p : 0;
}

static void add_user(const char *before, const char *text) {
    add(",{\"role\":\"user\",\"content\":\"");
    add_escaped(before);
    add_escaped(text);
    add("\"}");
}

static void show_interrupted(void) {
    sign("\x1b[93m", "\n? interrupted\n");
}

// Replaces the conversation with a summary from the AI. Returns FALSE when that fails: then the conversation stays as it is.
static BOOL compact(void) {
    DWORD end = used, length;
    char *text;
    add_user(COMPACT, "");
    if (!post()) {
        if (used != empty) used = end;      // it was not too long
        return FALSE;
    }
    length = number(get(get(answer, "usage"), "completion_tokens"));
    text = get(reply_message(), "content");
    // shortcut: takes only the first part of an answer in parts. Join them when a service sends summaries like that.
    if (text && *text == '[') text = get(text + 1, "text");
    text = decode(text);
    if (!text || !*text) {
        used = end;
        problem("The AI sent no summary.", "");
        return FALSE;
    }
    used = empty;
    add_user("Summary of the conversation so far:\n", text);
    add(OK);
    tokens = length;
    notice("compacted", "");
    return TRUE;
}

// Compacts the conversation when it takes 90% of the limit. Returns FALSE when that fails.
static BOOL make_room(void) {
    return used == empty || !most() || tokens < most() / 10 * 9 || compact();
}

// Sends line as the next message of the conversation, does what the AI asks for and prints its replies. Returns FALSE when that fails.
static BOOL chat(void) {
    DWORD before, after;
    char *message, *end, *text, *calls;
    INT_PTR shift;
    BOOL shown, user, ok = make_room();

    gap = TRUE;
    before = used;
    add_user(line, "");
    after = used;
    while (ok) {
        after = used;
        if (!post()) {
            if (used == empty) before = empty;
            break;
        }
        message = reply_message();
        text = get(message, "content");
        calls = get(message, "tool_calls");
        if (calls && (*calls != '[' || *skip_space(calls + 1) != '{')) calls = 0;
        if (!message || !*(end = skip_value(message))) {
            problem("Unexpected reply: ", answer);
            break;
        }
        tokens = number(get(get(answer, "usage"), "total_tokens"));
        // The service gets its message back exactly as it was. Copied first, because decode changes it.
        used = after;
        add_char(',');
        shift = body + used - message;
        while (message < end) add_char(*message++);
        shown = show(text);
        if (!calls && !shown) {
            problem("The AI sent an empty answer.", "");
            break;
        }
        if (!calls) {
            say("\n");
            return TRUE;
        }
        run_all(calls, shift);
        before = after = used;      // what the commands did stays in the conversation
        if (stopped) break;
        user = FALSE;
        if (tokens && !(ok = make_room())) {
            if (used == empty) before = empty;
            continue;
        }
        if (used != after) {
            before = used;
            add_user("Continue.", "");
            user = TRUE;
        }
        for (; next(TRUE); user = TRUE) {
            if (user) add(OK);  // some services refuse two messages of the user in a row
            add_user(line, "");
            gap = TRUE;
        }
    }
    if (stopped) {
        // The message stays too, so the user can say what to do instead.
        used = after;
        add(",{\"role\":\"assistant\",\"content\":\"[interrupted by the user]\"}");
        show_interrupted();
    } else used = before;   // forget the message that got no reply
    say("\n");
    return FALSE;
}

// Reads a setting as UTF-8.
static void load_text(const WCHAR *key, char *value) {
    load(key, L"", wide);
    to_utf8(wide, lstrlenW(wide), value, SETTING_MAX);
}

// Saves a setting, and reads it back into value.
static void save(const WCHAR *key, const char *text, char *value) {
    if (!MultiByteToWideChar(CP_UTF8, 0, text, -1, wide, SETTING_MAX) || !WritePrivateProfileStringW(L"rope", key, wide, file))
        problem("Cannot save the settings.", "");
    load_text(key, value);
}

// Returns the number of tokens that a text like 100k means, or 0.
static DWORD count(const char *s) {
    DWORD n = number(s);
    while (*s >= '0' && *s <= '9') s++;
    if ((*s | 32) == 'k') s++, n *= 1000;
    return *s ? 0 : n;
}

// Prints the texts in the list at p, or the models that rope can use.
static void list(char *p) {
    if (p && *p) do {
        char *item = skip_space(p + 1);
        p = skip_value(item);
        if (*item == '{') item = usable(item) ? get(item, "id") : 0;
        item = decode(item);
        if (item) report("  ", item);
    } while (*p == ',');
}

// Does what line says when it is a command of rope itself, or runs it when it starts with an exclamation mark. Returns FALSE when it is a message for the AI.
static BOOL command(void) {
    const char *names = "help\0new\0compact\0context\0model\0effort\0";
    char *word = line + lstrlenA(line), *p, *item;
    int which = 0;

    if (*line == '!' && line[1]) {
        add_user("$ ", line + 1);
        used -= 2;          // goes on in the same message
        add("\\n");
        gap = TRUE;
        run(line + 1);
        add("\"}");
        add(OK);            // some services refuse two messages of the user in a row
        say(line);          // run leaves the output there
        if (stopped) show_interrupted();
        say("\n");
        return TRUE;
    }
    if (*line != '/') return FALSE;
    while (word[-1] == ' ') *--word = 0;
    for (word = line; *word && *word != ' '; word++);
    for (p = word; *p == ' '; p++);
    for (item = p; *item; item++) if (*item == ' ') return FALSE;      // more than one word is a message, like: /model is slow
    item = word;
    word = p;
    if (*word) *item = 0;
    for (; *names && lstrcmpA(line + 1, names); names += lstrlenA(names) + 1) which++;
    if (!*names || (*word && which < 3)) {
        if (*word) *item = ' ';
        return FALSE;
    }

    if (which == 0) say(HELP);
    if (which == 1) {
        used = empty;
        tokens = 0;
        notice("new conversation", "");
    }
    if (which == 2) {
        if (used == empty) problem("Nothing to compact.", "");
        else compact();
    }
    if (which == 3) {
        DWORD n = count(word);
        if (*word && n < 10000 && lstrcmpA(word, "max")) problem("Use a number from 10k, or max.", "");
        else {
            if (*word) {
                context = n;
                save(L"context", word, context_text);
            }
            notice("context: ", *context_text ? context_text : "max");
        }
    }
    if (which == 4 && (p = models()) != 0) {
        item = find(p, *word ? word : name);
        if (*word && *p && !(item && usable(item))) problem("rope cannot use this model: ", word);
        else {
            if (*word) {
                save(L"model", word, name);
                set_limit(item);
            }
            notice("model: ", name);
            if (!*word) list(p);
            else if (*effort && !find(levels(item), effort)) {
                save(L"effort", "", effort);
                notice("effort: default", "");
            }
        }
    }
    if (which == 5 && (p = models()) != 0) {
        item = levels(find(p, name));
        if (!lstrcmpA(word, "default")) save(L"effort", "", effort);
        else if (*word && *p && !find(item, word)) {
            problem("This model has no such effort: ", word);
            item = 0;
        } else if (*word) save(L"effort", word, effort);
        notice("effort: ", *effort ? effort : "default");
        if (!*word) list(item);
    }
    if (stopped) show_interrupted();
    say("\n");
    return TRUE;
}

// Returns what the user typed after the program name, without spaces and quotes around it.
static ONCE WCHAR *arguments(void) {
    WCHAR *p = GetCommandLineW(), *last = p + lstrlenW(p), end = L' ';
    while (last > p && last[-1] == ' ') *--last = 0;
    if (*p == '"') end = *p++;
    while (*p && *p != end) p++;
    if (*p) p++;
    while (*p == ' ') p++;
    if (*p == '"' && last[-1] == '"') {
        *--last = 0;
        if (*p) p++;
    }
    return p;
}

void start(void) {
    int waits;
    DWORD before;
    BOOL hold = FALSE;  // the messages in the queue wait for Enter
    WCHAR *argument = arguments(), *key = headers + HEADERS_LENGTH;
    BOOL setup;
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    DWORD mode;

    SetConsoleCtrlHandler(leave, TRUE);
    SetConsoleCtrlHandler(0, FALSE);    // rope inherits from the program that starts it whether Ctrl+C is ignored
    terminal = GetConsoleMode(out, &mode) && SetConsoleMode(out, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    to_utf8(argument, lstrlenW(argument), line, LINE_MAX);
    setup = !lstrcmpA(line, "setup");
    if (*argument == '-') fail("Usage: rope [setup | task]", "");
    style("\x1b[999B");
    kept = 0;
    style(TAG);
    ExpandEnvironmentStringsW(L"%APPDATA%\\rope.ini", file, SETTING_MAX);
    lstrcatW(headers, HEADERS);     // headers is still empty; this saves the import of lstrcpyW
    load(L"key", L"", key);
    load(L"url", L"https://opencode.ai/inference/openai/v1", url);
    load(L"model", L"", model);
    if (setup || !*key || !*model) {
        ask("API key", key, TRUE);
        ask("Service address", url, FALSE);
        ask("Model name", model, FALSE);
        // Windows keeps letters of every language only in a file that starts with this mark. A file that is there already stays, with the effort and the limit.
        out = CreateFileW(file, GENERIC_WRITE, 0, 0, CREATE_NEW, 0, 0);
        WriteFile(out, "\xFF\xFE", 2, &mode, 0);
        CloseHandle(out);
        if (!WritePrivateProfileStringW(L"rope", L"key", key, file) || !WritePrivateProfileStringW(L"rope", L"url", url, file)
            || !WritePrivateProfileStringW(L"rope", L"model", model, file)) fail("Cannot save the settings.", "");
        to_utf8(file, lstrlenW(file), line, LINE_MAX);
        report("Saved in ", line);
        if (setup) quit(0);
        kept = 0;       // the answers are not in it
    }

    to_utf8(model, lstrlenW(model), name, SETTING_MAX);
    load_text(L"effort", effort);
    load_text(L"context", context_text);
    context = count(context_text);
    add("{\"messages\":[" SYSTEM);
    empty = used;
    if (*argument) {
        to_utf8(argument, lstrlenW(argument), line, LINE_MAX);
        quit(!command() && !chat());
    }
    typing = TRUE;
    for (;;) {
        if (hold || !next(FALSE)) {
            // shortcut: Windows edits the message, so a message of more than 3 rows covers the statistics until Enter. That needs an editor of our own.
            give_back();
            show_status(0);
            before = kept;
            sign("\x1b[36m", "> ");
            // Windows does not tell about a new size while it reads a line, so rope looks at it until the user types.
            for (waits = 0; waits < 16 && !waiting(1);) waits = window_size() != drawn ? waits + 1 : 0;
            if (waits == 16) {
                kept = before;
                continue;
            }
            if (!read_line() || !lstrcmpA(line, "exit")) quit(0);
            if (window_size() == drawn) style(*line ? "\x1b[J" : "\x1b[A");     // without a message, the next > comes in the place of this one
            quiet = TRUE;
            report(line, "");
            quiet = FALSE;
            if (!*line) kept = before;
        } else if (!lstrcmpA(line, "exit")) quit(0);
        stopped = FALSE;
        hold = *line && !command() && !chat() && !stopped && messages;
        if (hold) {
            sign("\x1b[94m", "* ");
            report("Enter sends the queued messages\n", "");
        }
    }
}
