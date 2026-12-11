/* linenoise.d -- guerrilla line editing library against the idea that a
 * line editing lib needs to be 20,000 lines of C code.
 *
 * Translated from:
 *
 *   http://github.com/antirez/linenoise
 *
 * Does a number of crazy assumptions that happen to be true in 99.9999% of
 * the 2010 UNIX computers around.
 *
 * ------------------------------------------------------------------------
 *
 * Copyright (c) 2010-2023, Salvatore Sanfilippo <antirez at gmail dot com>
 * Copyright (c) 2010-2013, Pieter Noordhuis <pcnoordhuis at gmail dot com>
 *
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are
 * met:
 *
 *  *  Redistributions of source code must retain the above copyright
 *     notice, this list of conditions and the following disclaimer.
 *
 *  *  Redistributions in binary form must reproduce the above copyright
 *     notice, this list of conditions and the following disclaimer in the
 *     documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 * "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 * LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 * A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
 * HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
 * SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
 * LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 * DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 * THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 *
 * ------------------------------------------------------------------------
 *
 * References:
 * - http://invisible-island.net/xterm/ctlseqs/ctlseqs.html
 * - http://www.3waylabs.com/nw/WWW/products/wizcon/vt220.html
 *
 * Todo list:
 * - Filter bogus Ctrl+<char> combinations.
 * - Win32 support
 *
 * Bloat:
 * - History search like Ctrl+r in readline?
 *
 * List of escape sequences used by this program, we do everything just
 * with three sequences. In order to be so cheap we may have some
 * flickering effect with some slow terminal, but the lesser sequences
 * the more compatible.
 *
 * EL (Erase Line)
 *    Sequence: ESC [ n K
 *    Effect: if n is 0 or missing, clear from cursor to end of line
 *    Effect: if n is 1, clear from beginning of line to cursor
 *    Effect: if n is 2, clear entire line
 *
 * CUF (CUrsor Forward)
 *    Sequence: ESC [ n C
 *    Effect: moves cursor forward n chars
 *
 * CUB (CUrsor Backward)
 *    Sequence: ESC [ n D
 *    Effect: moves cursor backward n chars
 *
 * The following is used to get the terminal width if getting
 * the width with the TIOCGWINSZ ioctl fails
 *
 * DSR (Device Status Report)
 *    Sequence: ESC [ 6 n
 *    Effect: reports the current cusor position as ESC [ n ; m R
 *            where n is the row and m is the column
 *
 * When multi line mode is enabled, we also use an additional escape
 * sequence. However multi line editing is disabled by default.
 *
 * CUU (Cursor Up)
 *    Sequence: ESC [ n A
 *    Effect: moves cursor up of n chars.
 *
 * CUD (Cursor Down)
 *    Sequence: ESC [ n B
 *    Effect: moves cursor down of n chars.
 *
 * When linenoiseClearScreen() is called, two additional escape sequences
 * are used in order to clear the screen and position the cursor at home
 * position.
 *
 * CUP (Cursor position)
 *    Sequence: ESC [ H
 *    Effect: moves the cursor to upper left corner
 *
 * ED (Erase display)
 *    Sequence: ESC [ 2 J
 *    Effect: clear the whole screen
 *
 */

module liblinenoise;

import core.sys.posix.sys.ioctl;
import core.sys.posix.sys.stat;
import core.sys.posix.termios;
import core.sys.posix.unistd;
import core.stdc.stdio;
import core.stdc.stdlib;
import core.stdc.errno;

import std.array : Appender;
import std.ascii : isPrintable;
import std.conv : to, ConvException;
import std.format : format;
import std.process : environment;
import std.string : icmp, replace, split;


struct linenoiseCompletions
{
    string[] items;
}

/* This function is part of the multiplexed API of Linenoise, that is used
 * in order to implement the blocking variant of the API but can also be
 * called by the user directly in an event driven program. It will:
 *
 * 1. Initialize the linenoise state passed by the user.
 * 2. Put the terminal in RAW mode.
 * 3. Show the prompt.
 * 4. Return control to the user, that will have to call linenoiseEditFeed()
 *    each time there is some data arriving in the standard input.
 *
 * The user can also call linenoiseEditHide() and linenoiseEditShow() if it
 * is required to show some input arriving asyncronously, without mixing
 * it with the currently edited line.
 *
 * When linenoiseEditFeed() returns non-NULL, the user finished with the
 * line editing session (pressed enter CTRL-D/C): in this case the caller
 * needs to call linenoiseEditStop() to put back the terminal in normal
 * mode. This will not destroy the buffer, as long as the linenoiseState
 * is still valid in the context of the caller.
 *
 * The function returns 0 on success, or -1 if writing to standard output
 * fails. If stdin_fd or stdout_fd are set to -1, the default is to use
 * STDIN_FILENO and STDOUT_FILENO.
 */
int linenoiseEditStart(ref linenoiseState l, int stdin_fd, int stdout_fd, char[] buf, string prompt)
{
    /* Populate the linenoise state that we pass to functions implementing
     * specific editing functionalities. */
    l.inCompletion = 0;
    l.ifd = stdin_fd != -1 ? stdin_fd : STDIN_FILENO;
    l.ofd = stdout_fd != -1 ? stdout_fd : STDOUT_FILENO;
    l.buf = buf;
    l.buflen = buf.length;
    l.buflenMax = 0;
    l.prompt = prompt;
    l.plen = prompt.length;
    l.oldpos = l.pos = 0;
    l.len = 0;
    linenoiseFoldClear(l);

    /* Enter raw mode. */
    rawModeOutput = l.ofd;
    if (enableRawMode(l.ifd) == -1)
        return -1;

    l.cols = getColumns(stdin_fd, stdout_fd);
    l.oldrows = 0;
    l.oldrpos = 1;  /* Cursor starts on row 1. */
    l.historyIndex = 0;

    /* Buffer starts empty. */
    l.buf[0] = '\0';
    l.buflen--; /* Make sure there is always space for the nulterm */

    /* If stdin is not a tty, stop here with the initialization. We
     * will actually just read a line from standard input in blocking
     * mode later, in linenoiseEditFeed(). */
    if (!isatty(l.ifd) && "LINENOISE_ASSUME_TTY" !in environment)
        return 0;

    /* The latest history entry is always our current buffer, that
     * initially is just an empty string. */
    linenoiseHistoryAdd("");

    if (write(l.ofd, prompt.ptr, l.plen) == -1)
        return -1;
    return 0;
}

/* This function is part of the multiplexed API of linenoise, see the top
 * comment on linenoiseEditStart() for more information. Call this function
 * each time there is some data to read from the standard input file
 * descriptor. In the case of blocking operations, this function can just be
 * called in a loop, and block.
 *
 * The function returns linenoiseEditMore to signal that line editing is still
 * in progress, that is, the user didn't yet pressed enter / CTRL-D. Otherwise
 * the function returns the pointer to the heap-allocated buffer with the
 * edited line, that the user should free with linenoiseFree().
 *
 * On special conditions, NULL is returned and errno is populated:
 *
 * EAGAIN if the user pressed Ctrl-C
 * ENOENT if the user pressed Ctrl-D
 *
 * Some other errno: I/O error.
 */
string linenoiseEditFeed(ref linenoiseState l)
{
    /* Not a TTY, pass control to line reading without character
     * count limits. */
    if (!isatty(l.ifd) && "LINENOISE_ASSUME_TTY" !in environment)
        return linenoiseNoTTY();

    char c;
    char[3] seq;

    auto nread = read(l.ifd, &c, 1);
    if (nread < 0)
    {
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? linenoiseEditMore : null;
    }
    else if (nread == 0)
    {
        return null;
    }

    /* Only autocomplete when the callback is set. completeLine()
     * returns the character to be handled next, or zero when the
     * key was consumed to navigate completions. */
    if ((l.inCompletion || c == 9 /* TAB */) && completionCallback !is null)
    {
        int retval = completeLine(l, c);
        /* Read next character when 0 */
        if (retval == 0)
            return linenoiseEditMore;
        c = cast(char)retval;
    }

    switch (c)
    {
        case ENTER:     /* enter */
            history = history[0 .. $-1];
            return l.buf[0 .. l.len].idup;
        case CTRL_C:     /* ctrl-c */
            errno = EAGAIN;
            return null;
        case BACKSPACE:   /* backspace */
        case 8:     /* ctrl-h */
            linenoiseEditBackspace(l);
            break;
        case CTRL_D:     /* ctrl-d, remove char at right of cursor, or if the
                            line is empty, act as end-of-file. */
            if (l.len > 0)
            {
                linenoiseEditDelete(l);
            }
            else
            {
                history = history[0 .. $-1];
                errno = ENOENT;
                return null;
            }
            break;
        case CTRL_T:    /* ctrl-t, swaps current character with previous. */
            /* Handle UTF-8: swap the two UTF-8 characters around cursor. */
            if (l.pos > 0 && l.pos < l.len)
            {
                char[32] tmp;
                size_t prevlen = linenoiseEditPrevLen(l, l.pos);
                size_t currlen = linenoiseEditNextLen(l, l.pos);
                size_t prevstart = l.pos - prevlen;
                if (prevlen > tmp.length || currlen > tmp.length)
                    break;
                if (linenoiseRangeOverlapsFold(l, prevstart, prevlen + currlen))
                {
                    linenoiseBeep();
                    break;
                }
                /* Copy current char to tmp, move previous char right, paste tmp. */
                tmp[0 .. currlen] = l.buf[l.pos .. l.pos + currlen];
                l.buf[prevstart + currlen .. prevstart + currlen + prevlen] =
                    l.buf[prevstart .. prevstart + prevlen].dup;
                l.buf[prevstart .. prevstart + currlen] = tmp[0 .. currlen];
                if (l.pos + currlen <= l.len)
                    l.pos += currlen;
                refreshLine(l);
            }
            break;
        case CTRL_B:     /* ctrl-b */
            linenoiseEditMoveLeft(l);
            break;
        case CTRL_F:     /* ctrl-f */
            linenoiseEditMoveRight(l);
            break;
        case CTRL_P:    /* ctrl-p */
            linenoiseEditHistoryNext(l, LINENOISE_HISTORY_PREV);
            break;
        case CTRL_N:    /* ctrl-n */
            linenoiseEditHistoryNext(l, LINENOISE_HISTORY_NEXT);
            break;
        case ESC:    /* escape sequence */
            /* Read the next two bytes representing the escape sequence.
             * Use two calls to handle slow terminals returning the two
             * chars at different times. */
            if (read(l.ifd, &seq[0], 1) != 1)
                break;
            if (read(l.ifd, &seq[1], 1) != 1)
                break;

            /* ESC [ sequences. */
            if (seq[0] == '[')
            {
                if (seq[1] >= '0' && seq[1] <= '9') 
                {
                    char[8] param;
                    size_t plen = 1;
                    char final_ = 0;

                    param[0] = seq[1];
                    while (plen < param.length) 
                    {
                        char p;
                        if (read(l.ifd, &p, 1) != 1)
                            break;
                        if (p >= '0' && p <= '9') 
                        {
                            param[plen++] = p;
                        }
                        else 
                        {
                            final_ = p;
                            break;
                        }
                    }
                    if (final_ == '~') 
                    {
                        if (plen == 1 && param[0] == '3') 
                        {
                            linenoiseEditDelete(l);
                        }
                        else if (plen == 3 && param[0 .. 3] == "200") 
                        {
                            linenoiseEditPaste(l);
                        }
                    }
                }
                else
                {
                    switch(seq[1])
                    {
                        case 'A': /* Up */
                            linenoiseEditHistoryNext(l, LINENOISE_HISTORY_PREV);
                            break;
                        case 'B': /* Down */
                            linenoiseEditHistoryNext(l, LINENOISE_HISTORY_NEXT);
                            break;
                        case 'C': /* Right */
                            linenoiseEditMoveRight(l);
                            break;
                        case 'D': /* Left */
                            linenoiseEditMoveLeft(l);
                            break;
                        case 'H': /* Home */
                            linenoiseEditMoveHome(l);
                            break;
                        case 'F': /* End*/
                            linenoiseEditMoveEnd(l);
                            break;
                        default:
                            break;
                    }
                }
            }

            /* ESC O sequences. */
            else if (seq[0] == 'O') 
            {
                switch(seq[1])
                {
                    case 'H': /* Home */
                        linenoiseEditMoveHome(l);
                        break;
                    case 'F': /* End*/
                        linenoiseEditMoveEnd(l);
                        break;
                    default:
                        break;
                }
            }
            break;
        default:
            /* Handle UTF-8 multi-byte sequences. When we receive the first byte
             * of a multi-byte UTF-8 character, read the remaining bytes to
             * complete the sequence before inserting. */
            {
                char[4] utf8;
                uint utf8len = utf8ByteLen(c);
                utf8[0] = c;
                if (utf8len > 1)
                {
                    /* Read remaining bytes of the UTF-8 sequence. */
                    for (int i = 1; i < utf8len; i++)
                    {
                        if (read(l.ifd, &utf8[i], 1) != 1)
                            break;
                    }
                }
                if (linenoiseEditInsert(l, utf8[0 .. utf8len]))
                    return null;
            }
            break;
        case CTRL_U: /* Ctrl+u, delete the whole line. */
            l.buf[0] = '\0';
            l.pos = l.len = 0;
            linenoiseFoldClear(l);
            refreshLine(l);
            break;
        case CTRL_K: /* Ctrl+k, delete from current to end of line. */
            linenoiseAdjustFoldsAfterDelete(l, l.pos, l.len - l.pos);
            l.buf[l.pos] = '\0';
            l.len = l.pos;
            refreshLine(l);
            break;
        case CTRL_A: /* Ctrl+a, go to the start of the line */
            linenoiseEditMoveHome(l);
            break;
        case CTRL_E: /* ctrl+e, go to the end of the line */
            linenoiseEditMoveEnd(l);
            break;
        case CTRL_L: /* ctrl+l, clear screen */
            linenoiseClearScreen();
            refreshLine(l);
            break;
        case CTRL_W: /* ctrl+w, delete previous word */
            linenoiseEditDeletePrevWord(l);
            break;
    }
    return linenoiseEditMore;
}

/* This is part of the multiplexed linenoise API. See linenoiseEditStart()
 * for more information. This function is called when linenoiseEditFeed()
 * returns something different than NULL. At this point the user input
 * is in the buffer, and we can restore the terminal in normal mode. */
void linenoiseEditStop(ref linenoiseState l)
{
    if (!isatty(l.ifd) && "LINENOISE_ASSUME_TTY" !in environment)
        return;
    disableRawMode(l.ifd);
    printf("\n");
}

/* Show the current line, when using the multiplexing API. */
void linenoiseShow(ref linenoiseState l)
{
    if (l.inCompletion)
        refreshLineWithCompletion(l, null, REFRESH_WRITE);
    else
        refreshLineWithFlags(l, REFRESH_WRITE);
}

/* The high level function that is the main API of the linenoise library.
 * This function checks if the terminal has basic capabilities, just checking
 * for a blacklist of stupid terminals, and later either calls the line
 * editing function or uses a simple line reader so that you will be able
 * to type something even in the most desperate of the conditions. */
string linenoise(string prompt)
{
    if (!isatty(STDIN_FILENO) && "LINENOISE_ASSUME_TTY" !in environment)
    {
        /* Not a tty: read from file / pipe. In this mode we don't want any
         * limit to the line size, so we call a function to handle that. */
        return linenoiseNoTTY();
    }

    if (isUnsupportedTerm())
    {
        printf("%.*s", cast(int)prompt.length, prompt.ptr);
        fflush(stdout);
        string retval = linenoiseNoTTY();
        if (retval is null)
            return null;
        while (retval.length > 0 && retval[$ - 1] == '\r')
            retval = retval[0 .. $ - 1];
        return retval;
    }
    return linenoiseBlockingEdit(STDIN_FILENO, STDOUT_FILENO, prompt);
}

alias linenoiseCompletionCallback = void function(string, ref linenoiseCompletions);

/* Register a callback function to be called for tab-completion. */
void linenoiseSetCompletionCallback(linenoiseCompletionCallback fn)
{
    completionCallback = fn;
}

/* This function is used by the callback function registered by the user
 * in order to add completion options given the input string when the
 * user typed <tab>. See the example.c source code for a very easy to
 * understand example. */
void linenoiseAddCompletion(ref linenoiseCompletions lc, string str)
{
    lc.items ~= str;
}

/* This is the API call to add a new entry in the linenoise history.
 * It uses a fixed array of char pointers that are shifted (memmoved)
 * when the history max length is reached in order to remove the older
 * entry and make room for the new one, so it is not exactly suitable for huge
 * histories, but will work well for a few hundred of entries.
 *
 * Using a circular buffer is smarter, but a bit more complex to handle. */
int linenoiseHistoryAdd(string line)
{
    if (historyMaxLen == 0)
        return 0;

    /* Don't add duplicated lines. */
    if (history.length > 0 && history[$ - 1] == line)
        return 0;

    /* Add an heap allocated copy of the line in the history.
     * If we reached the max length, remove the older line. */
    if (history.length >= historyMaxLen)
        history = history[1 .. $];
    history ~= line.idup;
    return 1;
}

/* Set the maximum length for the history. This function can be called even
 * if there is already some history, the function will make sure to retain
 * just the latest 'len' elements if the new history length value is smaller
 * than the amount of items already inside the history. */
int linenoiseHistorySetMaxLen(int len)
{
    if (len < 1)
        return 0;
    if (history.length > len)
        history = history[$ - len .. $];
    historyMaxLen = len;
    return 1;
}

/* Save the history in the specified file. On success 0 is returned
 * otherwise -1 is returned. */
int linenoiseHistorySave(string filename)
{
    auto oldUmask = umask(S_IXUSR | S_IRWXG | S_IRWXO);

    auto fp = fopen(filename.ptr, "w");
    umask(oldUmask);
    if (fp is null)
        return -1;
    fchmod(fileno(fp), S_IRUSR | S_IWUSR);
    foreach (entry; history)
    {
        /* Keep the history file newline-separated: embedded newlines in an
         * entry are stored as CR and converted back by linenoiseHistoryLoad(). */
        foreach (c; entry)
            fputc(c == '\n' ? '\r' : c, fp);
        fputc('\n', fp);
    }
    fclose(fp);
    return 0;
}

/* Load the history from the specified file. If the file does not exist
 * zero is returned and no operation is performed.
 *
 * If the file exists and the operation succeeded 0 is returned, otherwise
 * on error -1 is returned. */
int linenoiseHistoryLoad(string filename)
{
    auto fp = fopen(filename.ptr, "r");
    string buf;
    int err = 0;

    if (fp is null)
        return -1;

    while ((buf = linenoiseReadLine(fp, &err)) !is null)
    {
        /* Rebuild embedded newlines that were saved as CR. */
        buf = buf.replace("\r", "\n");
        linenoiseHistoryAdd(buf);
    }
    if (err || ferror(fp))
    {
        fclose(fp);
        return -1;
    }
    fclose(fp);
    return 0;
}

/* Clear the screen. Used to handle ctrl+l */
void linenoiseClearScreen()
{
    write(STDOUT_FILENO, "\x1b[H\x1b[2J".ptr, 7);
}

///////////////////////////////////////////////////////////////////////////////
private:

enum LINENOISE_MAX_FOLDS = 16;

struct linenoiseState
{
    bool inCompletion;  /* The user pressed TAB and we are now in completion
                         * mode, so input is handled by completeLine(). */
    size_t completionIdx; /* Index of next completion to propose. */
    int ifd;            /* Terminal stdin file descriptor. */
    int ofd;            /* Terminal stdout file descriptor. */
    char[] buf;         /* Edited line buffer. */
    size_t buflen;      /* Edited line buffer size. */
    size_t buflenMax;   /* Max buffer size, or 0 if fixed. */
    string prompt;       /* Prompt to display. */
    size_t plen;        /* Prompt length. */
    size_t pos;         /* Current cursor position. */
    size_t oldpos;      /* Previous refresh cursor position. */
    size_t len;         /* Current edited line length. */
    size_t cols;        /* Number of columns in terminal. */
    size_t oldrows;     /* Rows used by last refrehsed line (multiline mode) */
    int oldrpos;        /* Cursor row from last refresh (for multiline clearing). */
    int historyIndex;   /* The history index we are currently editing. */
    int foldCount;      /* Number of folded ranges. */
    size_t[LINENOISE_MAX_FOLDS] foldStart; /* Folded range start offsets. */
    size_t[LINENOISE_MAX_FOLDS] foldEnd;   /* Folded range end offsets. */
}

enum LINENOISE_DEFAULT_HISTORY_MAX_LEN = 100;
enum LINENOISE_MAX_LINE = 1024 * 1024;        // That will get dynamicall allocated
enum LINENOISE_INITIAL_BUFLEN = 4096;
enum PASTE_FOLD_THRESHOLD = 200;    // Min bytes to fold a single-line paste.
enum PASTE_FOLD_CONTEXT = 8;        // Context chars kept around generic folds.
enum PASTE_MAX_BYTES = LINENOISE_MAX_LINE;

immutable string[] unsupportedTerm = [
    "dumb",
    "cons25",
    "emacs"
];

__gshared linenoiseCompletionCallback completionCallback;

__gshared termios origTermios; /* In order to restore at exit.*/
__gshared bool rawMode; /* For atexit() function to check if restore is needed*/
__gshared int rawModeOutput = STDOUT_FILENO; /* fd used for terminal escapes. */
__gshared bool atexitRegistered; /* Register atexit just 1 time. */
__gshared size_t historyMaxLen = LINENOISE_DEFAULT_HISTORY_MAX_LEN;
__gshared string[] history;

/* =========================== UTF-8 support ================================ */

/* Return the number of bytes that compose the UTF-8 character starting at
 * 'c'. This function assumes a valid UTF-8 encoding and handles the four
 * standard byte patterns:
 *   0xxxxxxx -> 1 byte (ASCII)
 *   110xxxxx -> 2 bytes
 *   1110xxxx -> 3 bytes
 *   11110xxx -> 4 bytes */
uint utf8ByteLen(char c)
{
    auto uc = cast(ubyte)c;

    if ((uc & 0x80) == 0) return 1;     /* 0xxxxxxx: ASCII */
    if ((uc & 0xE0) == 0xC0) return 2;  /* 110xxxxx: 2-byte seq */
    if ((uc & 0xF0) == 0xE0) return 3;  /* 1110xxxx: 3-byte seq */
    if ((uc & 0xF8) == 0xF0) return 4;  /* 11110xxx: 4-byte seq */

    return 1; /* Fallback for invalid encoding, treat as single byte. */
}

/* Decode a UTF-8 sequence starting at 's' into a Unicode codepoint.
 * Returns the codepoint value. Assumes valid UTF-8 encoding. */
dchar utf8DecodeChar(const(char)[] s, out size_t len)
{
    auto p = cast(const(ubyte)[]) s;

    uint cp;

    if ((p[0] & 0x80) == 0)
    {
        len = 1;
        return cast(dchar)p[0];
    }
    else if ((p[0] & 0xE0) == 0xC0)
    {
        len = 2;
        cp = (p[0] & 0x1F) << 6;
        cp |= p[1] & 0x3F;
    }
    else if ((p[0] & 0xF0) == 0xE0)
    {
        len = 3;
        cp = (p[0] & 0x0F) << 12;
        cp |= (p[1] & 0x3F) << 6;
        cp |= p[2] & 0x3F;
    }
    else if ((p[0] & 0xF8) == 0xF0)
    {
        len = 4;
        cp = (p[0] & 0x07) << 18;
        cp |= (p[1] & 0x3F) << 12;
        cp |= (p[2] & 0x3F) << 6;
        cp |= p[3] & 0x3F;
    }
    else
    {
        len = 1;
        return cast(dchar)p[0]; /* Fallback for invalid sequences. */
    }

    return cast(dchar)cp;
}

/* Check if codepoint is a variation selector (emoji style modifiers). */
bool isVariationSelector(dchar cp)
{
    return cp == 0xFE0E || cp == 0xFE0F;  /* Text/emoji style */
}

/* Check if codepoint is a skin tone modifier. */
bool isSkinToneModifier(dchar cp)
{
    return cp >= 0x1F3FB && cp <= 0x1F3FF;
}

/* Check if codepoint is Zero Width Joiner. */
bool isZWJ(dchar cp)
{
    return cp == 0x200D;
}

/* Check if codepoint is a Regional Indicator (for flag emoji). */
bool isRegionalIndicator(dchar cp)
{
    return cp >= 0x1F1E6 && cp <= 0x1F1FF;
}

/* Check if codepoint is a combining mark or other zero-width character. */
bool isCombiningMark(dchar cp)
{
    return (cp >= 0x0300 && cp <= 0x036F) ||   /* Combining Diacriticals */
        (cp >= 0x1AB0 && cp <= 0x1AFF) ||   /* Combining Diacriticals Extended */
        (cp >= 0x1DC0 && cp <= 0x1DFF) ||   /* Combining Diacriticals Supplement */
        (cp >= 0x20D0 && cp <= 0x20FF) ||   /* Combining Diacriticals for Symbols */
        (cp >= 0xFE20 && cp <= 0xFE2F);     /* Combining Half Marks */
}

/* Check if codepoint extends the previous character (doesn't start a new grapheme). */
bool isGraphemeExtend(dchar cp)
{
    return isVariationSelector(cp) ||
        isSkinToneModifier(cp) ||
        isZWJ(cp) ||
        isCombiningMark(cp);
}

/* Decode the UTF-8 codepoint ending at position 'pos' (exclusive) and
 * return its value. Also sets *cplen to the byte length of the codepoint. */
dchar utf8DecodePrev(const(char)[] buf, size_t pos, out size_t cplen)
{
    if (pos == 0)
    {
        cplen = 0;
        return '\0';
    }
    /* Scan backwards to find the start byte. */
    auto i = pos;
    do
    {
        --i;
    }
    while (i > 0 &&
           (pos - i) < 4 &&
           (cast(ubyte)buf[i] & 0xC0) == 0x80);
    cplen = pos - i;
    size_t dummy;
    return utf8DecodeChar(buf[i .. pos], dummy);
}

/* Given a buffer and a position, return the byte length of the grapheme
 * cluster before that position. A grapheme cluster includes:
 * - The base character
 * - Any following variation selectors, skin tone modifiers
 * - ZWJ sequences (emoji joined by Zero Width Joiner)
 * - Regional indicator pairs (flag emoji) */
size_t utf8PrevCharLen(const(char)[] buf, size_t pos)
{
    if (pos == 0)
        return 0;

    size_t total;
    size_t curpos = pos;

    /* First, get the last codepoint. */
    size_t cplen;
    dchar cp = utf8DecodePrev(buf, curpos, cplen);
    if (cplen == 0)
        return 0;
    total += cplen;
    curpos -= cplen;

    /* If we're at an extending character, we need to find what it extends.
     * Keep going back through the grapheme cluster. */
    while (curpos > 0)
    {
        size_t prevlen;
        dchar prevcp = utf8DecodePrev(buf, curpos, prevlen);
        if (prevlen == 0)
            break;

        if (isZWJ(prevcp))
        {
            /* ZWJ joins two emoji. Include the ZWJ and continue to get
             * the preceding character. */
            total += prevlen;
            curpos -= prevlen;
            /* Now get the character before ZWJ. */
            prevcp = utf8DecodePrev(buf, curpos, prevlen);
            if (prevlen == 0)
                break;
            total += prevlen;
            curpos -= prevlen;
            cp = prevcp;
            continue;  /* Check if there's more extending before this. */
        }
        else if (isGraphemeExtend(cp))
        {
            /* Current cp is an extending character; include previous. */
            total += prevlen;
            curpos -= prevlen;
            cp = prevcp;
            continue;
        }
        else if (isRegionalIndicator(cp) && isRegionalIndicator(prevcp))
        {
            /* Two regional indicators form a flag. But we need to be careful:
             * flags are always pairs, so only join if we're at an even boundary.
             * For simplicity, just join one pair. */
            total += prevlen;
            curpos -= prevlen;
            break;
        }
        else
        {
            /* No more extending; we've found the start of the cluster. */
            break;
        }
    }

    return total;
}

/* Given a buffer, position and total length, return the byte length of the
 * grapheme cluster at the current position. */
size_t utf8NextCharLen(const(char)[] buf, size_t pos)
{
    if (pos >= buf.length)
        return 0;

    size_t total;
    size_t curpos = pos;

    /* Get the first codepoint. */
    size_t cplen;
    dchar cp = utf8DecodeChar(buf[curpos .. $], cplen);
    total += cplen;
    curpos += cplen;

    bool isRI = isRegionalIndicator(cp);

    /* Consume any extending characters that follow. */
    while (curpos < buf.length)
    {
        size_t nextlen;
        dchar nextcp = utf8DecodeChar(buf[curpos .. $], nextlen);

        if (isZWJ(nextcp) && curpos + nextlen < buf.length)
        {
            /* ZWJ: include it and the following character. */
            total += nextlen;
            curpos += nextlen;
            /* Get the character after ZWJ. */
            nextcp = utf8DecodeChar(buf[curpos .. $], nextlen);
            total += nextlen;
            curpos += nextlen;
            continue;  /* Check for more extending after the joined char. */
        }
        else if (isGraphemeExtend(nextcp))
        {
            /* Variation selector, skin tone, combining mark, etc. */
            total += nextlen;
            curpos += nextlen;
            continue;
        }
        else if (isRI && isRegionalIndicator(nextcp))
        {
            /* Second regional indicator for a flag pair. */
            total += nextlen;
            curpos += nextlen;
            isRI = false;  /* Only pair once. */
            continue;
        }
        else
        {
            break;
        }
    }

    return total;
}

/* Return the display width of a Unicode codepoint. This is a heuristic
 * that works for most common cases:
 * - Control chars and zero-width: 0 columns
 * - Grapheme-extending chars (VS, skin tone, ZWJ): 0 columns
 * - ASCII printable: 1 column
 * - Wide chars (CJK, emoji, fullwidth): 2 columns
 * - Everything else: 1 column
 *
 * This is not a full wcwidth() implementation, but a minimal heuristic
 * that handles emoji and CJK characters reasonably well. */
int utf8CharWidth(dchar cp)
{
    /* Control characters and combining marks: zero width. */
    if (cp < 32 || (cp >= 0x7F && cp < 0xA0))
        return 0;
    if (isCombiningMark(cp))
        return 0;

    /* Grapheme-extending characters: zero width.
     * These modify the preceding character rather than taking space. */
    if (isVariationSelector(cp) ||
        isSkinToneModifier(cp) ||
        isZWJ(cp))
        return 0;

    /* Wide character ranges - these display as 2 columns:
     * - CJK Unified Ideographs and Extensions
     * - Fullwidth forms
     * - Various emoji ranges */
    if (cp >= 0x1100 &&
        (cp <= 0x115F ||                      /* Hangul Jamo */
         cp == 0x2329 || cp == 0x232A ||      /* Angle brackets */
         (cp >= 0x231A && cp <= 0x231B) ||    /* Watch, Hourglass */
         (cp >= 0x23E9 && cp <= 0x23F3) ||    /* Various symbols */
         (cp >= 0x23F8 && cp <= 0x23FA) ||    /* Various symbols */
         (cp >= 0x25AA && cp <= 0x25AB) ||    /* Small squares */
         (cp >= 0x25B6 && cp <= 0x25C0) ||    /* Play/reverse buttons */
         (cp >= 0x25FB && cp <= 0x25FE) ||    /* Squares */
         (cp >= 0x2600 && cp <= 0x26FF) ||    /* Misc Symbols (sun, cloud, etc) */
         (cp >= 0x2700 && cp <= 0x27BF) ||    /* Dingbats (❤, ✂, etc) */
         (cp >= 0x2934 && cp <= 0x2935) ||    /* Arrows */
         (cp >= 0x2B05 && cp <= 0x2B07) ||    /* Arrows */
         (cp >= 0x2B1B && cp <= 0x2B1C) ||    /* Squares */
         cp == 0x2B50 || cp == 0x2B55 ||      /* Star, circle */
         (cp >= 0x2E80 && cp <= 0xA4CF &&
          cp != 0x303F) ||                    /* CJK ... Yi */
         (cp >= 0xAC00 && cp <= 0xD7A3) ||    /* Hangul Syllables */
         (cp >= 0xF900 && cp <= 0xFAFF) ||    /* CJK Compatibility Ideographs */
         (cp >= 0xFE10 && cp <= 0xFE1F) ||    /* Vertical forms */
         (cp >= 0xFE30 && cp <= 0xFE6F) ||    /* CJK Compatibility Forms */
         (cp >= 0xFF00 && cp <= 0xFF60) ||    /* Fullwidth Forms */
         (cp >= 0xFFE0 && cp <= 0xFFE6) ||    /* Fullwidth Signs */
         (cp >= 0x1F1E6 && cp <= 0x1F1FF) ||  /* Regional Indicators (flags) */
         (cp >= 0x1F300 && cp <= 0x1F64F) ||  /* Misc Symbols and Emoticons */
         (cp >= 0x1F680 && cp <= 0x1F6FF) ||  /* Transport and Map Symbols */
         (cp >= 0x1F900 && cp <= 0x1F9FF) ||  /* Supplemental Symbols */
         (cp >= 0x1FA00 && cp <= 0x1FAFF) ||  /* Chess, Extended-A */
         (cp >= 0x20000 && cp <= 0x2FFFF)))   /* CJK Extension B and beyond */
         {
             return 2;
         }

    return 1; /* Default: single width */
}

/* If s[] points at an ANSI CSI escape sequence (e.g. a color change like
 * ESC [ 1 ; 32 m), return its length in bytes. Otherwise return 0.
 *
 * The caller must have already verified that s[0] == ESC (0x1b). The
 * sequence layout follows ECMA-48: ESC '[' , parameter bytes (0x30-0x3f),
 * intermediate bytes (0x20-0x2f), and a final byte (0x40-0x7e). */
size_t ansiEscapeLen(const(char)[] s)
{
    if (s.length < 2 || s[1] != '[')
        return 0;
    size_t i = 2;
    while (i < s.length && cast(ubyte)s[i] >= 0x30 && cast(ubyte)s[i] <= 0x3F)
        ++i;
    while (i < s.length && cast(ubyte)s[i] >= 0x20 && cast(ubyte)s[i] <= 0x2F)
        ++i;
    if (i >= s.length || cast(ubyte)s[i] < 0x40 || cast(ubyte)s[i] > 0x7E)
        return 0;
    return i + 1;
}

/* Calculate the display width of a UTF-8 string of 'len' bytes.
 * This is used for cursor positioning in the terminal.
 * Handles grapheme clusters: characters joined by ZWJ contribute 0 width
 * after the first character in the sequence.
 * ANSI CSI escape sequences (e.g. color codes in the prompt) are treated
 * as zero-width. */
size_t utf8StrWidth(const(char)[] s)
{
    size_t width;
    size_t i;
    bool afterZwj;  /* Track if previous char was ZWJ */

    while (i < s.length)
    {
        size_t clen;
        dchar cp = utf8DecodeChar(s[i .. $], clen);

        /* Skip ANSI CSI escape sequences entirely: they produce no
         * glyph, so they must not contribute to the display width.
         * Checked before the ZWJ state so a stray ZWJ immediately
         * followed by ESC cannot swallow the ESC byte. */
        if (cp == 0x1B)
        {
            size_t skip = ansiEscapeLen(s[i .. $]);
            if (skip > 0)
            {
                i += skip;
                continue;
            }
        }

        if (afterZwj)
        {
            /* Character after ZWJ: don't add width, it's joined.
             * But do check for extending chars after it. */
            afterZwj = false;
        }
        else
        {
            width += utf8CharWidth(cp);
        }

        /* Check if this is a ZWJ - next char will be joined. */
        if (isZWJ(cp))
            afterZwj = true;

        i += clen;
    }
    return width;
}

/* Return the display width of a single UTF-8 character at position 's'. */
int utf8SingleCharWidth(const(char)[] s)
{
    if (s.length == 0)
        return 0;
    size_t clen;
    dchar cp = utf8DecodeChar(s, clen);
    return utf8CharWidth(cp);
}

enum
{
    KEY_NULL = 0,	    /* NULL */
    CTRL_A = 1,         /* Ctrl+a */
    CTRL_B = 2,         /* Ctrl-b */
    CTRL_C = 3,         /* Ctrl-c */
    CTRL_D = 4,         /* Ctrl-d */
    CTRL_E = 5,         /* Ctrl-e */
    CTRL_F = 6,         /* Ctrl-f */
    CTRL_H = 8,         /* Ctrl-h */
    TAB = 9,            /* Tab */
    CTRL_K = 11,        /* Ctrl+k */
    CTRL_L = 12,        /* Ctrl+l */
    ENTER = 13,         /* Enter */
    CTRL_N = 14,        /* Ctrl-n */
    CTRL_P = 16,        /* Ctrl-p */
    CTRL_T = 20,        /* Ctrl-t */
    CTRL_U = 21,        /* Ctrl+u */
    CTRL_W = 23,        /* Ctrl+w */
    ESC = 27,           /* Escape */
    BACKSPACE =  127    /* Backspace */
}

enum REFRESH_CLEAN = 1 << 0;    // Clean the old prompt from the screen
enum REFRESH_WRITE = 1 << 1;    // Rewrite the prompt on the screen.
enum REFRESH_ALL = REFRESH_CLEAN | REFRESH_WRITE; // Do both.

/* ======================= Low level terminal handling ====================== */

/* Return true if the terminal name is in the list of terminals we know are
 * not able to understand basic escape sequences. */
bool isUnsupportedTerm()
{
    auto term = environment.get("TERM", "");

    if (term.length == 0)
        return false;
    foreach (candidate; unsupportedTerm)
    {
        if (icmp(term, candidate) == 0)
            return true;
    }
    return false;
}

/* Raw mode: 1960 magic shit. */
int enableRawMode(int fd)
{
    termios raw;

    static int rawModeFailure()
    {
        errno = ENOTTY;
        return -1;
    }

    /* Test mode: when LINENOISE_ASSUME_TTY is set, skip terminal setup.
     * This allows testing via pipes without a real terminal. */
    if ("LINENOISE_ASSUME_TTY" in environment)
    {
        rawMode = true;
        return 0;
    }

    if (!isatty(STDIN_FILENO))
        return rawModeFailure();
    if (!atexitRegistered)
    {
        atexit(&linenoiseAtExit);
        atexitRegistered = true;
    }
    if (tcgetattr(fd, &origTermios) == -1)
        return rawModeFailure();

    raw = origTermios;  /* modify the original mode */
    /* input modes: no break, no CR to NL, no parity check, no strip char,
     * no start/stop output control. */
    raw.c_iflag &= ~(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    /* output modes - disable post processing */
    raw.c_oflag &= ~(OPOST);
    /* control modes - set 8 bit chars */
    raw.c_cflag |= (CS8);
    /* local modes - choing off, canonical off, no extended functions,
     * no signal chars (^Z,^C) */
    raw.c_lflag &= ~(ECHO | ICANON | IEXTEN | ISIG);
    /* control chars - set return condition: min number of bytes and timer.
     * We want read to return every single byte, without timeout. */
    raw.c_cc[VMIN] = 1;  /* 1 byte */
    raw.c_cc[VTIME] = 0; /* no timer */

    /* put terminal in raw mode after flushing */
    if (tcsetattr(fd, TCSAFLUSH, &raw) < 0)
        return rawModeFailure();
    rawMode = true;
    /* Ask the terminal to wrap paste input between ESC[200~ and ESC[201~. */
    write(rawModeOutput, "\x1b[?2004h".ptr, 8);
    return 0;
}

void disableRawMode(int fd)
{
    /* Test mode: nothing to restore. */
    if ("LINENOISE_ASSUME_TTY" in environment)
    {
        rawMode = false;
        return;
    }
    /* Don't even check the return value as it's too late. */
    if (rawMode && tcsetattr(fd, TCSAFLUSH, &origTermios) != -1)
    {
            /* Leave bracketed paste mode when leaving raw mode. */
            write(rawModeOutput, "\x1b[?2004l".ptr, 8);
            rawMode = false;
        }
    }

/* Use the ESC [6n escape sequence to query the horizontal cursor position
 * and return it. On error -1 is returned, on success the position of the
 * cursor. */
int getCursorPosition(int ifd, int ofd)
{
    char[32] buf = 0;
    size_t i;

    /* Report cursor location */
    if (write(ofd, "\x1b[6n".ptr, 4) != 4)
        return -1;

    /* Read the response: ESC [ rows ; cols R */
    while (i < buf.length - 1)
    {
        if (read(ifd, &buf[i], 1) != 1)
            break;
        if (buf[i] == 'R')
            break;
        ++i;
    }

    /* Parse it. */
    if (i < 2 || buf[0] != 0x1B || buf[1] != '[')
        return -1;
    auto response = buf[2 .. i];
    auto fields = response.split(";");
    if (fields.length != 2)
        return -1;
    try
    {
        return to!int(fields[1]);
    }
    catch (ConvException)
    {
        return -1;
    }
}

/* Try to get the number of columns in the current terminal, or assume 80
 * if it fails. */
int getColumns(int ifd, int ofd)
{
    /* Test mode: use LINENOISE_COLS env var for fixed width. */
    if (auto p = environment.get("LINENOISE_COLS", null))
    {
        try
        {
            return to!int(p);
        }
        catch (ConvException)
        {
            return 0;
        }
    }

    winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) != -1 && ws.ws_col != 0)
    {
        return ws.ws_col;
    }
    /* ioctl() failed. Try to query the terminal itself. */
    /* Get the initial position so we can restore it later. */
    int start = getCursorPosition(ifd, ofd);
    if (start == -1)
        return 80;

    /* Go to right margin and get position. */
    if (write(ofd, "\x1b[999C".ptr, 6) != 6)
        return 80;
    int cols = getCursorPosition(ifd, ofd);
    if (cols == -1)
        return 80;

    /* Restore position. */
    if (cols > start)
    {
        auto seq = format("\x1b[%dD", cols - start);
        write(ofd, seq.ptr, seq.length);
    }
    return cols;
}

/* Beep, used for completion when there is nothing to complete or when all
 * the choices were already shown. */
void linenoiseBeep()
{
    fprintf(stderr, "\a");
    fflush(stderr);
}

/* ============================== Completion ================================ */

/* Called by completeLine() and linenoiseShow() to render the current
 * edited line with the proposed completion. If the current completion table
 * is already available, it is passed as second argument, otherwise the
 * function will use the callback to obtain it.
 *
 * Flags are the same as refreshLine*(), that is REFRESH_* macros. */
void refreshLineWithCompletion(ref linenoiseState ls, linenoiseCompletions* lc, int flags)
{
    /* Obtain the table of completions if the caller didn't provide one. */
    linenoiseCompletions ctable;
    if (lc is null)
    {
        completionCallback(ls.buf[0 .. ls.len].idup, ctable);
        lc = &ctable;
    }

    /* Show the edited line with completion if possible, or just refresh. */
    if (ls.completionIdx < lc.items.length)
    {
        auto saved = ls;
        scope(exit)
        {
            ls.len = saved.len;
            ls.pos = saved.pos;
            ls.buf = saved.buf;
            ls.foldCount = saved.foldCount;
        }
        auto completion = lc.items[ls.completionIdx];
        ls.len = ls.pos = completion.length;
        ls.buf = completion.dup;
        ls.foldCount = 0;
        refreshLineWithFlags(ls, flags);
    }
    else
    {
        refreshLineWithFlags(ls, flags);
    }
}

/* This is an helper function for linenoiseEdit*() and is called when the
 * user types the <tab> key in order to complete the string currently in the
 * input.
 *
 * The state of the editing is encapsulated into the pointed linenoiseState
 * structure as described in the structure definition.
 *
 * If the function returns non-zero, the caller should handle the
 * returned value as a byte read from the standard input, and process
 * it as usually: this basically means that the function may return a byte
 * read from the termianl but not processed. Otherwise, if zero is returned,
 * the input was consumed by the completeLine() function to navigate the
 * possible completions, and the caller should read for the next characters
 * from stdin. */
int completeLine(ref linenoiseState ls, int keypressed)
{
    linenoiseCompletions lc;
    int c = keypressed;

    completionCallback(ls.buf[0 .. ls.len].idup, lc);
    if (lc.items.length == 0)
    {
        linenoiseBeep();
        ls.inCompletion = false;
        c = 0;
    }
    else
    {
        switch (c)
        {
            case 9: /* tab */
                if (!ls.inCompletion)
                {
                    ls.inCompletion = true;
                    ls.completionIdx = 0;
                }
                else
                {
                    ls.completionIdx = (ls.completionIdx + 1) % (lc.items.length + 1);
                    if (ls.completionIdx == lc.items.length)
                        linenoiseBeep();
                }
                c = 0;
                break;
            case 27: /* escape */
                /* Re-show original buffer */
                if (ls.completionIdx < lc.items.length)
                    refreshLine(ls);
                ls.inCompletion = false;
                c = 0;
                break;
            default:
                /* Update buffer and return */
                if (ls.completionIdx < lc.items.length)
                {
                    import std.algorithm : min;
                    auto completion = lc.items[ls.completionIdx];
                    auto n = min(completion.length, ls.buflen - 1);
                    ls.buf[0 .. n] = completion[0 .. n];
                    ls.buf[n] = '\0';
                    ls.len = ls.pos = n;
                    linenoiseFoldClear(ls);
                }
                ls.inCompletion = false;
                break;
        }

        /* Show completion or original buffer */
        if (ls.inCompletion && ls.completionIdx < lc.items.length)
        {
            refreshLineWithCompletion(ls, &lc, REFRESH_ALL);
        }
        else
        {
            refreshLine(ls);
        }
    }

    return c; /* Return last read character */
}

/* =========================== Line editing ================================= */

/* A fold is a display-only replacement for a range in l->buf. The edited
 * buffer always keeps the real bytes; refresh code asks linenoiseRenderBuffer()
 * for a temporary printable version plus the cursor position inside it. */
struct linenoiseFold
{
    size_t start;
    size_t end;
    char[64] display;
    size_t displayLen;
}

struct linenoiseFolds
{
    size_t count;
    linenoiseFold[LINENOISE_MAX_FOLDS] fold;
}

/* Return the number of logical lines in the range. */
size_t foldCountLines(const(char)[] buf)
{
    size_t lines = 1;
    foreach (c; buf)
        if (c == '\n')
            ++lines;
    return lines;
}

/* Return true if the text should be folded: if it contains newlines or is at
 * least PASTE_FOLD_THRESHOLD bytes long. */
bool shouldFoldText(const(char)[] buf)
{
    import std.algorithm.searching : canFind;
    return canFind(buf, '\n') || buf.length >= PASTE_FOLD_THRESHOLD;
}

/* Fill f->display with the text shown instead of the folded range. */
void foldSetRenderedText(ref linenoiseFold f, const(char)[] buf)
{
    auto hidden = f.end - f.start;
    auto lines = foldCountLines(buf[f.start .. f.end]);

    auto rendered = lines > 1
        ? format("[... %s pasted lines ...]", lines)
        : format("[... %s pasted chars ...]", hidden);
    f.display[0 .. rendered.length] = rendered;
    f.displayLen = rendered.length;
}

/* Populate f with one fold reconstructed from a history entry. History stores
 * the real text, but not the original paste boundaries, so we reconstruct
 * an approximation of text we want to hide on the fly: if it is long or
 * contains newlines. */
bool linenoiseBuildHistoryFold(ref linenoiseState l, ref linenoiseFold f)
{
    f.start = 0;
    f.end = 0;
    f.displayLen = 0;
    if (l.len == 0)
        return false;
    auto buf = l.buf[0 .. l.len];
    if (!shouldFoldText(buf))
        return false;

    f.start = 0;
    f.end = l.len;
    if (l.len > PASTE_FOLD_CONTEXT * 2)
    {
        size_t pos = 0;
        size_t chars = 0;
        bool nl = false;

        /* We leave (if possible) a few chars on
         * the start before the fold, to give context. */
        while (pos < l.len && chars < PASTE_FOLD_CONTEXT)
        {
            auto step = utf8NextCharLen(l.buf[0 .. l.len], pos);
            if (step == 0 || pos + step > l.len)
                break;
            if (l.buf[pos] == '\n')
                nl = true;
            pos += step;
            ++chars;
        }
        f.start = nl ? 0 : pos;

        /* And also on the end side. */
        pos = l.len;
        chars = 0;
        nl = false;
        while (pos > 0 && chars < PASTE_FOLD_CONTEXT)
        {
            auto step = utf8PrevCharLen(l.buf[0 .. l.len], pos);
            if (step == 0 || step > pos)
                break;
            pos -= step;
            if (l.buf[pos] == '\n')
                nl = true;
            ++chars;
        }
        f.end = nl ? l.len : pos;
        if (f.start >= f.end)
        {
            f.start = 0;
            f.end = l.len;
        }
    }
    foldSetRenderedText(f, buf);
    return true;
}

/* Populate fs with the folds to render for the current buffer. As a side
 * effect, the rendered text of each fold is updated. Return 1 if folding
 * should be used, or 0 if the buffer should be rendered as-is. */
bool linenoiseGetRenderFolds(ref linenoiseState l, ref linenoiseFolds fs)
{
    fs.count = 0;
    if (l.len == 0)
        return false;

    foreach (j; 0 .. l.foldCount)
    {
        auto start = l.foldStart[j];
        auto end = l.foldEnd[j];

        if (start >= end || end > l.len)
            continue;
        ref f = fs.fold[fs.count++];
        f.start = start;
        f.end = end;
        foldSetRenderedText(f, l.buf[0 .. l.len]);
    }
    return fs.count != 0;
}

struct RenderedBuffer
{
    char[] text;
    size_t cursorPos;
}

/* Return the freshly allocated string content that is actually displayed in
 * the user prompt. It can be the actual edited line, or a special version
 * where pasted or multiline history ranges are replaced by their folded
 * "[...]" style versions. outpos is l->pos translated into this rendered
 * buffer. */
RenderedBuffer linenoiseRenderBuffer(ref linenoiseState l)
{
    linenoiseFolds fs;
    auto buf = l.buf[0 .. l.len];

    if (!linenoiseGetRenderFolds(l, fs))
    {
        /* Keep the refresh code simple: it always owns a temporary render
         * buffer, even when the render is identical to the real edit buffer. */
        return RenderedBuffer(buf.dup, l.pos);
    }

    char[] rendered;
    size_t src = 0;
    size_t pos = 0;
    bool posSet = false;
    foreach (j; 0 .. fs.count)
    {
        auto f = &fs.fold[j];
        auto gap = f.start - src;

        if (!posSet && l.pos <= f.start)
        {
            pos = rendered.length + (l.pos - src);
            posSet = true;
        }
        rendered ~= buf[src .. f.start];

        if (!posSet && l.pos < f.end)
        {
            pos = rendered.length + f.displayLen;
            posSet = true;
        }
        rendered ~= f.display[0 .. f.displayLen];
        if (!posSet && l.pos == f.end)
        {
            pos = rendered.length;
            posSet = true;
        }
        src = f.end;
    }
    if (!posSet)
        pos = rendered.length + (l.pos - src);
    rendered ~= buf[src .. $];

    return RenderedBuffer(rendered, pos);
}

/* Return the number of bytes to move right from pos. If pos is at the start of
 * a folded range, the whole hidden range is skipped by one cursor movement. */
size_t linenoiseEditNextLen(ref linenoiseState l, size_t pos)
{
    linenoiseFolds fs;

    if (linenoiseGetRenderFolds(l, fs))
    {
        foreach (j; 0 .. fs.count)
        {
            if (pos == fs.fold[j].start)
                return fs.fold[j].end - fs.fold[j].start;
        }
    }
    return utf8NextCharLen(l.buf[0 .. l.len], pos);
}

/* Return the number of bytes to move left from pos. If pos is at the end of a
 * folded range, the whole hidden range is skipped by one cursor movement. */
size_t linenoiseEditPrevLen(ref linenoiseState l, size_t pos)
{
    linenoiseFolds fs;

    if (linenoiseGetRenderFolds(l, fs))
    {
        foreach (j; 0 .. fs.count)
        {
            if (pos == fs.fold[j].end)
                return fs.fold[j].end - fs.fold[j].start;
        }
    }
    return utf8PrevCharLen(l.buf[0 .. l.len], pos);
}

/* Add a fold range, keeping the array sorted by start offset. */
void linenoiseFoldAdd(ref linenoiseState l, size_t start, size_t end)
{
    if (start >= end || l.foldCount >= LINENOISE_MAX_FOLDS)
        return;
    size_t j = l.foldCount;
    while (j > 0 && start < l.foldStart[j - 1])
    {
        l.foldStart[j] = l.foldStart[j - 1];
        l.foldEnd[j] = l.foldEnd[j - 1];
        --j;
    }
    l.foldStart[j] = start;
    l.foldEnd[j] = end;
    ++l.foldCount;
}

/* Clear all remembered fold ranges. */
void linenoiseFoldClear(ref linenoiseState l)
{
    l.foldCount = 0;
}

/* Remove one remembered fold range. */
void linenoiseFoldRemove(ref linenoiseState l, size_t j)
{
    if (j >= l.foldCount)
        return;
    auto remaining = l.foldCount - j - 1;
    if (remaining > 0)
    {
        l.foldStart[j .. j + remaining] =
            l.foldStart[j + 1 .. j + 1 + remaining];

        l.foldEnd[j .. j + remaining] =
            l.foldEnd[j + 1 .. j + 1 + remaining];
    }
    --l.foldCount;
}

/* Return true if [pos,pos+len) overlaps any folded range. */
bool linenoiseRangeOverlapsFold(ref linenoiseState l, size_t pos, size_t len)
{
    auto end = pos + len;

    foreach (j; 0 .. l.foldCount)
    {
        if (end > l.foldStart[j] && pos < l.foldEnd[j])
            return true;
    }
    return false;
}

/* Adjust fold ranges after an insertion. If insertion somehow lands inside a
 * fold, remove that fold because it no longer maps to an unchanged range. */
void linenoiseAdjustFoldsAfterInsert(ref linenoiseState l, size_t pos, size_t len)
{
    size_t j = 0;

    while (j < l.foldCount)
    {
        if (pos <= l.foldStart[j])
        {
            l.foldStart[j] += len;
            l.foldEnd[j] += len;
            ++j;
        }
        else if (pos < l.foldEnd[j])
        {
            linenoiseFoldRemove(l, j);
        }
        else
        {
            ++j;
        }
    }
}

/* Adjust fold ranges after a deletion. If deletion overlaps a fold, remove
 * that fold because it no longer maps to an unchanged range. */
void linenoiseAdjustFoldsAfterDelete(ref linenoiseState l, size_t pos, size_t len)
{
    auto end = pos + len;
    size_t j = 0;

    while (j < l.foldCount)
    {
        if (end <= l.foldStart[j])
        {
            l.foldStart[j] -= len;
            l.foldEnd[j] -= len;
            ++j;
        }
        else if (pos >= l.foldEnd[j])
        {
            ++j;
        }
        else
        {
            linenoiseFoldRemove(l, j);
        }
    }
}

/* Single line low level line refresh.
 *
 * Rewrite the currently edited line accordingly to the buffer content,
 * cursor position, and number of columns of the terminal.
 *
 * Flags is REFRESH_* macros. The function can just remove the old
 * prompt, just write it, or both.
 *
 * This function is UTF-8 aware and uses display widths (not byte counts)
 * for cursor positioning and horizontal scrolling. */
void refreshSingleLine(ref linenoiseState l, int flags)
{
    auto pwidth = utf8StrWidth(l.prompt[0 .. l.plen]);
    auto fd = l.ofd;

    auto rendered = linenoiseRenderBuffer(l);
    auto buf = rendered.text;
    auto pos = rendered.cursorPos;  /* Byte position of cursor in display buffer */

    /* Calculate the display width up to cursor and total display width. */
    auto poscol = utf8StrWidth(buf[0 .. pos]);  /* Display column of cursor */
    auto lencol = utf8StrWidth(buf);            /* Display width of buffer */
    auto fullwidth = lencol;    /* Display width before horizontal trimming. */

    /* Scroll the buffer horizontally if cursor is past the right edge.
     * We need to trim full UTF-8 characters from the left until the
     * cursor position fits within the terminal width. */
    while (pwidth + poscol >= l.cols && buf.length > 0)
    {
        auto clen = utf8NextCharLen(buf, 0);
        if (clen == 0 || clen > pos)
            break;
        auto cwidth = utf8SingleCharWidth(buf[0 .. clen]);
        buf = buf[clen .. $];
        pos -= clen;
        poscol -= cwidth;
        lencol -= cwidth;
    }

    /* Trim from the right if the line still doesn't fit. */
    while (pwidth + lencol > l.cols && buf.length > 0)
    {
        auto clen = utf8PrevCharLen(buf, buf.length);
        if (clen == 0 || clen > buf.length)
            break;
        auto cwidth = utf8SingleCharWidth(buf.ptr[buf.length - clen .. clen]);
        buf = buf[0 .. $ - clen];
        lencol -= cwidth;
    }

    Appender!(char[]) ab;
    /* Cursor to left edge */
    ab.put("\r");

    if (flags & REFRESH_WRITE)
    {
        /* Write the prompt and the current buffer content */
        ab.put(l.prompt[0 .. l.plen]);
        ab.put(buf);
    }

    /* Erase to right */
    ab.put("\x1b[0K");

    if (flags & REFRESH_WRITE)
    {
        /* Move cursor to original position (using display column, not byte). */
        ab.put(format("\r\x1b[%sC", poscol + pwidth));
    }

    write(fd, ab.data.ptr, ab.data.length);
}

/* Calls the two low level functions refreshSingleLine() */
void refreshLineWithFlags(ref linenoiseState l, int flags)
{
    refreshSingleLine(l, flags);
}

/* Utility function to avoid specifying REFRESH_ALL all the times. */
void refreshLine(ref linenoiseState l)
{
    refreshLineWithFlags(l, REFRESH_ALL);
}

/* Grow the editing buffer if this state owns a growable buffer. Only the
 * blocking linenoise() API sets buflen_max: the multiplexing API still uses
 * the caller-provided fixed buffer. */
int linenoiseEditGrow(ref linenoiseState l, size_t needed)
{
    import core.exception : OutOfMemoryError;
    if (needed <= l.buflen)
        return 0;

    /* buflen_max is zero when the caller provided a fixed buffer, as in the
     * multiplexing API: in that case there is nothing we can grow. */
    if (l.buflenMax == 0 || needed > l.buflenMax)
        return -1;

    /* Grow exponentially, but stop at the configured maximum before the
     * doubling would overflow or go past it. */
    size_t newlen = l.buflen ? l.buflen : 16;
    while (newlen < needed)
    {
        if (newlen > l.buflenMax / 2)
        {
            newlen = l.buflenMax;
            break;
        }
        newlen *= 2;
    }
    if (newlen < needed || newlen == size_t.max)
        return -1;

    /* Allocate one extra byte for the nul terminator. */
    try
    {
        auto newbuf = new char[newlen + 1];
        if (l.len > 0)
            newbuf[0 .. l.len] = l.buf[0 .. l.len];
        newbuf[l.len] = '\0';
        l.buf = newbuf;
        l.buflen = newlen;
    }
    catch (OutOfMemoryError)
    {
        return -1;
    }
    return 0;
}

/* Insert bytes into l->buf without repainting the prompt. The paste path uses
 * this to first store the real pasted bytes, then mark their range as folded,
 * and only then refresh so raw pasted newlines are never printed directly. */
int linenoiseEditInsertNoRefresh(ref linenoiseState l, const(char)[] c)
{
    auto clen = c.length;
    auto insertPos = l.pos;

    if (clen > size_t.max - l.len || linenoiseEditGrow(l, l.len + clen) == -1)
        return -1;

    if (l.len > l.pos)
    {
        l.buf[l.pos + clen .. l.len + clen] = l.buf[l.pos .. l.len];
    }
    l.buf[l.pos .. l.pos + clen] = c;
    l.pos += clen;
    l.len += clen;
    l.buf[l.len] = '\0';
    linenoiseAdjustFoldsAfterInsert(l, insertPos, clen);
    return 0;
}

/* Insert the character(s) 'c' of length 'clen' at cursor current position.
 * This handles both single-byte ASCII and multi-byte UTF-8 sequences.
 *
 * On error writing to the terminal -1 is returned, otherwise 0. */
int linenoiseEditInsert(ref linenoiseState l, const(char)[] c)
{
    import std.algorithm.searching : canFind;
    if (l.len == l.pos)
    {
        bool needsRefresh = canFind(c, '\n') || canFind(c, '\r');

        if (linenoiseEditInsertNoRefresh(l, c) == -1)
            return 0;
        if (!needsRefresh && l.foldCount == 0)
        {
            auto bufwidth = utf8StrWidth(l.buf[0 .. l.len]);
            if (utf8StrWidth(l.prompt[0 .. l.plen]) + bufwidth < l.cols)
            {
                /* Avoid a full update of the line in the trivial case:
                 * single-width char, no hints, fits in one line. */
                if (write(l.ofd, c.ptr, c.length) == -1)
                    return -1;
                return 0;
            }
        }
        refreshLine(l);
    }
    else
    {
        if (linenoiseEditInsertNoRefresh(l, c) == -1)
            return 0;
        refreshLine(l);
    }
    return 0;
}

/* Move cursor on the left. Moves by one UTF-8 character, not byte. */
void linenoiseEditMoveLeft(ref linenoiseState l)
{
    if (l.pos > 0)
    {
        l.pos -= linenoiseEditPrevLen(l, l.pos);
        refreshLine(l);
    }
}

/* Move cursor on the right. Moves by one UTF-8 character, not byte. */
void linenoiseEditMoveRight(ref linenoiseState l)
{
    if (l.pos != l.len)
    {
        l.pos += linenoiseEditNextLen(l, l.pos);
        refreshLine(l);
    }
}

/* Move cursor to the start of the line. */
void linenoiseEditMoveHome(ref linenoiseState l)
{
    if (l.pos != 0)
    {
        l.pos = 0;
        refreshLine(l);
    }
}

/* Move cursor to the end of the line. */
void linenoiseEditMoveEnd(ref linenoiseState l)
{
    if (l.pos != l.len)
    {
        l.pos = l.len;
        refreshLine(l);
    }
}

/* Substitute the currently edited line with the next or previous history
 * entry as specified by 'dir'. */
enum LINENOISE_HISTORY_NEXT = 0;
enum LINENOISE_HISTORY_PREV = 1;
void linenoiseEditHistoryNext(ref linenoiseState l, int dir)
{
    if (history.length > 1)
    {
        linenoiseFold f;

        /* Update the current history entry before to
         * overwrite it with the next one. */
        auto currentIndex = history.length - 1 - cast(size_t)l.historyIndex;
        history[currentIndex] = l.buf[0 .. l.len].idup;
        /* Show the new entry */
        l.historyIndex += (dir == LINENOISE_HISTORY_PREV) ? 1 : -1;
        if (l.historyIndex < 0)
        {
            l.historyIndex = 0;
            return;
        }
        else if (l.historyIndex >= history.length)
        {
            l.historyIndex = cast(int)(history.length - 1);
            return;
        }

        /* Copy the selected history entry into the edit buffer. With the
         * fixed-buffer API, truncate the entry if it does not fit. */
        auto src = history[history.length - 1 - cast(size_t)l.historyIndex];
        auto len = src.length;
        if (linenoiseEditGrow(l, len) == -1 && len > l.buflen)
            len = l.buflen;
        l.buf[0 .. len] = src[0 .. len];
        l.buf[len] = '\0';
        l.len = l.pos = len;
        linenoiseFoldClear(l);

        /* History stores the real text, but not the original paste ranges.
         * If the recalled entry needs folding, create one display fold now
         * so text typed after recall remains outside the folded range. */
        if (linenoiseBuildHistoryFold(l, f))
            linenoiseFoldAdd(l, f.start, f.end);
        refreshLine(l);
    }
}

/* Delete the character at the right of the cursor without altering the cursor
 * position. Basically this is what happens with the "Delete" keyboard key.
 * Now handles multi-byte UTF-8 characters. */
void linenoiseEditDelete(ref linenoiseState l)
{
    if (l.len > 0 && l.pos < l.len)
    {
        auto clen = linenoiseEditNextLen(l, l.pos);
        linenoiseAdjustFoldsAfterDelete(l, l.pos, clen);
        l.buf[l.pos .. l.len - clen] = l.buf[l.pos + clen .. l.len];
        l.len -= clen;
        l.buf[l.len] = '\0';
        refreshLine(l);
    }
}

/* Backspace implementation. Deletes the UTF-8 character before the cursor. */
void linenoiseEditBackspace(ref linenoiseState l)
{
    if (l.pos > 0 && l.len > 0)
    {
        auto clen = linenoiseEditPrevLen(l, l.pos);
        auto start = l.pos - clen;
        linenoiseAdjustFoldsAfterDelete(l, start, clen);
        l.buf[start .. l.len - clen] = l.buf[l.pos .. l.len];
        l.pos = start;
        l.len -= clen;
        l.buf[l.len] = '\0';
        refreshLine(l);
    }
}

/* Delete the previous word, maintaining the cursor at the start of the
 * current word. Handles UTF-8 by moving character-by-character. */
void linenoiseEditDeletePrevWord(ref linenoiseState l)
{
    auto oldPos = l.pos;

    /* Skip spaces before the word (move backwards by UTF-8 chars). */
    while (l.pos > 0 && l.buf[l.pos - 1] == ' ')
        l.pos -= linenoiseEditPrevLen(l, l.pos);
    /* Skip non-space characters (move backwards by UTF-8 chars). */
    while (l.pos > 0 && l.buf[l.pos - 1] != ' ')
        l.pos -= linenoiseEditPrevLen(l, l.pos);
    auto diff = oldPos - l.pos;
    if (diff == 0)
        return;
    linenoiseAdjustFoldsAfterDelete(l, l.pos, diff);
    l.buf[l.pos .. l.len - diff + 1] = l.buf[oldPos .. l.len + 1];
    l.len -= diff;
    refreshLine(l);
}

/* Append bytes to the temporary paste buffer, growing both it and l->buf as
 * needed. Return -1 if the paste is too large or allocation fails. */
int pasteBufferAppend(ref linenoiseState l, ref Appender!(char[]) buf,
                      size_t maxlen, const(char)[] s)
{
    size_t len = buf.data.length;

    if (len > maxlen || s.length > maxlen - len)
        return -1;
    if (l.len > size_t.max - (len + s.length))
        return -1;
    auto needed = len + s.length;
    if (linenoiseEditGrow(l, l.len + needed) == -1)
        return -1;
    buf.put(s);
    return 0;
}

/* Read a bracketed paste until ESC[201~ and insert the real bytes. If folding
 * is needed, remember the inserted range so only rendering is shortened. */
void linenoiseEditPaste(ref linenoiseState l)
{
    import std.algorithm : min;
    enum END = "\x1b[201~";
    Appender!(char[]) buf;
    size_t match = 0;
    size_t maxlen = l.buflenMax ? l.buflenMax : l.buflen;

    maxlen = maxlen > l.len ? maxlen - l.len : 0;
    maxlen = min(maxlen, PASTE_MAX_BYTES);
    /* Once all fold slots are used, consume later pastes without storing them. */
    if (l.foldCount == LINENOISE_MAX_FOLDS)
        maxlen = 0;

    bool overflowed = false;
    while (true)
    {
        char c;
        if (read(l.ifd, &c, 1) != 1)
            break;

        /* Track a possible ESC[201~ terminator without copying it into the
         * paste. If it turns out to be ordinary input, flush the partial
         * match below. */
        if (c == END[match])
        {
            match++;
            if (match == END.length)
                break;
            continue;
        }

        if (match > 0)
        {
            if (!overflowed &&
                pasteBufferAppend(l, buf, maxlen, END[0 .. match]) == -1)
                overflowed = true;
            match = 0;
            if (c == END[0])
            {
                match = 1;
                continue;
            }
        }

        if (!overflowed &&
            pasteBufferAppend(l, buf, maxlen, (&c)[0 .. 1]) == -1)
            overflowed = true;
    }

    if (overflowed)
    {
        linenoiseBeep();
        return;
    }
    auto pasted = buf.data;
    if (pasted.length == 0)
        return;

    /* Normalize pasted CR and CRLF to LF, so the edit buffer uses one
     * internal newline representation. */
    size_t r = 0, w = 0;
    while (r < pasted.length)
    {
        if (pasted[r] == '\r')
        {
            pasted[w++] = '\n';
            r += (r + 1 < pasted.length && pasted[r + 1] == '\n') ? 2 : 1;
        }
        else
        {
            pasted[w++] = pasted[r++];
        }
    }
    pasted = pasted[0 .. w];

    if (shouldFoldText(pasted))
    {
        size_t start = l.pos;
        if (linenoiseEditInsertNoRefresh(l, pasted) == -1)
        {
            linenoiseBeep();
            return;
        }
        linenoiseFoldAdd(l, start, start + pasted.length);
        refreshLine(l);
    }
    else
    {
        linenoiseEditInsert(l, pasted);
    }
}

immutable string linenoiseEditMore = "If you see this, you are misusing the API: when linenoiseEditFeed() is called, if it returns linenoiseEditMore the user is yet editing the line. See the README file for more information.";

/* This just implements a blocking loop for the multiplexed API.
 * In many applications that are not event-drivern, we can just call
 * the blocking linenoise API, wait for the user to complete the editing
 * and return the buffer. This wrapper owns l.buf, so it can let the edit
 * state grow it dynamically for large pasted input. */
string linenoiseBlockingEdit(int stdin_fd, int stdout_fd, string prompt)
{
    import core.exception : OutOfMemoryError;
    try
    {
        linenoiseState l;
        char[] buf = new char[LINENOISE_INITIAL_BUFLEN];

        if (linenoiseEditStart(l, stdin_fd, stdout_fd, buf, prompt) == -1)
        {
            return null;
        }
        l.buflenMax = LINENOISE_MAX_LINE;
        string res;
        do {
            res = linenoiseEditFeed(l);
        } while (res.ptr == linenoiseEditMore.ptr);
        linenoiseEditStop(l);
        return res;
    }
    catch (OutOfMemoryError)
    {
        errno = ENOMEM;
        return null;
    }
}

/* Read a newline-terminated record from fp with no fixed-size stack buffer.
 * Used for non-tty input, unsupported terminals, and history loading. */
string linenoiseReadLine(FILE* fp, int* err = null)
{
    char[] line;

    if (err)
        *err = 0;

    while (true)
    {
        int c = fgetc(fp);
        if (c == EOF || c == '\n')
        {
            if (c == EOF && line.length == 0)
                return null;
            return line.idup;
        }
        line ~= cast(char)c;
    }
}

/* This function is called when linenoise() is called with the standard
 * input file descriptor not attached to a TTY. So for example when the
 * program using linenoise is called in pipe or with a file redirected
 * to its standard input. In this case, we want to be able to return the
 * line regardless of its length. */
string linenoiseNoTTY()
{
    return linenoiseReadLine(stdin);
}

/* ================================ History ================================= */

/* At exit we'll try to fix the terminal to the initial conditions. */
extern(C) void linenoiseAtExit()
{
    disableRawMode(STDIN_FILENO);
}
