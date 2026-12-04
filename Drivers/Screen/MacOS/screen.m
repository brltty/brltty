/*
 * BRLTTY - A background process providing access to the console screen (when in
 *          text mode) for a blind person using a refreshable braille display.
 *
 * Copyright (C) 1995-2026 by The BRLTTY Developers.
 *
 * BRLTTY comes with ABSOLUTELY NO WARRANTY.
 *
 * This is free software, placed under the terms of the
 * GNU Lesser General Public License, as published by the Free Software
 * Foundation; either version 2.1 of the License, or (at your option) any
 * later version. Please see the file LICENSE-LGPL for details.
 *
 * Web Page: http://brltty.app/
 *
 * This software is maintained by Dave Mielke <dave@mielke.cc>.
 */

#include "prologue.h"

#include <stdio.h>
#include <string.h>
#include <wchar.h>
#include <wctype.h>
#include <stdlib.h>

#include "log.h"
#include "parse.h"
#include "brl_cmds.h"
#include "core.h"
#include "alert.h"
#include "prefs.h"

typedef enum {
  PARM_STICKY,
} ScreenParameters;

#define SCRPARMS "sticky"
#include "scr_driver.h"
#include "async_handle.h"
#include "async_io.h"
#include "ax_bridge.h"

// Hard upper bounds to keep buffer sizes sane on rogue input.
#define SCREEN_MAX_COLUMNS 512
#define SCREEN_MAX_ROWS    256

// Minimum dimensions reported even when we have nothing to display, so
// brltty has a non-empty screen to draw to.
#define SCREEN_MIN_COLUMNS 40
#define SCREEN_MIN_ROWS    1

static wchar_t *screenBuffer = NULL;
static int screenRows = SCREEN_MIN_ROWS;
static int screenCols = SCREEN_MIN_COLUMNS;
static int screenCapacity = 0;

static int cursorRow = 0;  // -1 when the cursor isn't on the screen
static int cursorCol = 0;

/* The cursor position given to the core. While the history is shown it
 * stays where it was on the live screen: scrolling the view moves the
 * cursor's row (or takes it off the rows shown), and the core's cursor
 * tracking would take that for a motion and pull the braille window back
 * to it, e.g. right after clearing the screen, when the prompt is on the
 * first row. */
static int reportedCursorX = 0;
static int reportedCursorY = 0;

/* History (virtual scroll). The screen is normally the terminal's live
 * screen, row for row. Moving up past its first row scrolls back into the
 * terminal's history instead of bouncing: historyTop then holds the
 * absolute line shown at the top (-1 = live screen). viewTop / liveTop are
 * what the last refresh showed and where the live screen starts (-1 when
 * the target exposes no history). Typing, or asking for the cursor or the
 * bottom, returns to the live screen. */
static int historyTop = -1;
static int viewTop = -1;
static int liveTop = -1;

/* Set when FWINLT scrolled the history back by one line: once that line
 * has been read, the braille window goes to its end (as the core does when
 * FWINLT wraps up to the previous line). 1 = rightmost window, 2 = the
 * window holding the row's last non-blank character. */
static int placeWindowAtRowEnd = 0;

static char lastFingerprint[2048] = {0};
static AsyncHandle wakeMonitor = NULL;
static int wakeFd = -1;

static int
handleWakeFromObserver(const AsyncMonitorCallbackParameters *parameters) {
  ax_observer_drain(wakeFd);
  mainScreenUpdated();
  return 1; // keep monitoring
}

static void
ensureBufferCapacity(int rows, int cols) {
  int need = rows * cols;
  if (need <= screenCapacity) return;

  wchar_t *newBuffer = realloc(screenBuffer, need * sizeof(wchar_t));
  if (!newBuffer) {
    logMessage(LOG_WARNING, "mo: failed to grow screen buffer to %d cells", need);
    return;
  }
  screenBuffer = newBuffer;
  screenCapacity = need;
}

static void
fillScreenWithSpaces(void) {
  for (int i = 0; i < screenRows * screenCols; i += 1) {
    screenBuffer[i] = L' ';
  }
}

// Decode one UTF-8 sequence starting at *p (must point inside a buffer of at
// least `remaining` bytes). Returns the number of bytes consumed and writes
// the codepoint into *out. Invalid sequences yield U+FFFD and consume one
// byte so we always make progress.
static int
decodeUtf8(const unsigned char *p, size_t remaining, uint32_t *out) {
  if (remaining == 0) { *out = 0; return 0; }
  unsigned char c = p[0];
  if (c < 0x80) { *out = c; return 1; }
  if ((c & 0xE0) == 0xC0 && remaining >= 2
      && (p[1] & 0xC0) == 0x80) {
    *out = ((c & 0x1F) << 6) | (p[1] & 0x3F);
    return 2;
  }
  if ((c & 0xF0) == 0xE0 && remaining >= 3
      && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80) {
    *out = ((c & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F);
    return 3;
  }
  if ((c & 0xF8) == 0xF0 && remaining >= 4
      && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80
      && (p[3] & 0xC0) == 0x80) {
    *out = ((c & 0x07) << 18) | ((p[1] & 0x3F) << 12)
         | ((p[2] & 0x3F) << 6) |  (p[3] & 0x3F);
    return 4;
  }
  *out = 0xFFFD;
  return 1;
}

// First pass: scan the source text (UTF-8) to discover the actual grid
// geometry it needs (longest line in codepoints, line count). Returns rows
// and cols clamped to maxima.
static void
measureText(const char *text, int *outRows, int *outCols) {
  int rows = 1;
  int cols = 0;
  int curCol = 0;
  if (!text) { *outRows = SCREEN_MIN_ROWS; *outCols = SCREEN_MIN_COLUMNS; return; }

  size_t len = strlen(text);
  const unsigned char *p = (const unsigned char *)text;
  size_t i = 0;
  while (i < len) {
    uint32_t cp;
    int n = decodeUtf8(p + i, len - i, &cp);
    if (n <= 0) break;
    i += n;
    if (cp == '\n' || cp == '\r') {
      if (curCol > cols) cols = curCol;
      rows += 1;
      curCol = 0;
    } else {
      curCol += 1;
    }
  }
  if (curCol > cols) cols = curCol;

  if (cols < SCREEN_MIN_COLUMNS) cols = SCREEN_MIN_COLUMNS;
  if (rows < SCREEN_MIN_ROWS) rows = SCREEN_MIN_ROWS;
  if (cols > SCREEN_MAX_COLUMNS) cols = SCREEN_MAX_COLUMNS;
  if (rows > SCREEN_MAX_ROWS) rows = SCREEN_MAX_ROWS;

  *outRows = rows;
  *outCols = cols;
}

// Second pass: paint the source text (UTF-8) into the (already sized)
// buffer as Unicode codepoints, so brltty's text table can translate
// accented characters correctly.
static void
renderTextIntoGrid(const char *text) {
  fillScreenWithSpaces();
  if (!text || !*text) return;

  int row = 0;
  int col = 0;
  size_t len = strlen(text);
  const unsigned char *p = (const unsigned char *)text;
  size_t i = 0;
  while (i < len && row < screenRows) {
    uint32_t cp;
    int n = decodeUtf8(p + i, len - i, &cp);
    if (n <= 0) break;
    i += n;

    if (cp == '\n' || cp == '\r') {
      row += 1;
      col = 0;
      continue;
    }
    if (cp == '\t') cp = ' ';
    // Replace non-printable ASCII controls; keep all other codepoints (they
    // map to printable Unicode that the text table handles).
    if (cp < 0x20 || cp == 0x7f) cp = '?';

    if (col >= screenCols) {
      row += 1;
      col = 0;
      if (row >= screenRows) break;
    }
    screenBuffer[row * screenCols + col] = (wchar_t)cp;
    col += 1;
  }
}

// Keep following the last terminal when another app comes to the front
// (see ax_set_sticky in ax_bridge.h).
static unsigned int stickyTerminal = 1;

static int
processParameters_MacOSScreen(char **parameters) {
  stickyTerminal = 1;
  {
    const char *parameter = parameters[PARM_STICKY];

    if (parameter && *parameter) {
      if (!validateYesNo(&stickyTerminal, parameter)) {
        logMessage(LOG_WARNING, "%s: %s", "invalid sticky setting", parameter);
        stickyTerminal = 1;
      }
    }
  }

  ax_set_sticky(stickyTerminal);
  return 1;
}

static int
construct_MacOSScreen(void) {
  logMessage(LOG_DEBUG, "mo: construct: entered");
  int trusted = ax_request_trust();
  logMessage(LOG_DEBUG, "mo: construct: ax_request_trust=%d", trusted);
  if (!trusted) {
    logMessage(LOG_WARNING,
      "macOS Accessibility permission not granted. "
      "Approve brltty in System Settings -> Privacy & Security -> Accessibility, "
      "then restart brltty.");
  }
  cursorRow = 0;
  cursorCol = 0;
  reportedCursorX = 0;
  reportedCursorY = 0;
  lastFingerprint[0] = '\0';

  screenRows = SCREEN_MIN_ROWS;
  screenCols = SCREEN_MIN_COLUMNS;
  ensureBufferCapacity(screenRows, screenCols);
  if (screenBuffer) fillScreenWithSpaces();
  logMessage(LOG_DEBUG, "mo: construct: buffer ready");

  const char *initial = trusted
    ? "brltty: macOS Accessibility ready"
    : "brltty: waiting for Accessibility permission";
  renderTextIntoGrid(initial);
  logMessage(LOG_DEBUG, "mo: construct: rendered initial");

  wakeFd = ax_observer_start();
  logMessage(LOG_DEBUG, "mo: construct: ax_observer_start=%d", wakeFd);
  if (wakeFd >= 0) {
    if (!asyncMonitorFileInput(&wakeMonitor, wakeFd, handleWakeFromObserver, NULL)) {
      logMessage(LOG_WARNING, "mo: failed to register wake monitor");
      wakeMonitor = NULL;
    }
  }
  logMessage(LOG_DEBUG, "mo: construct: returning success");
  return 1;
}

static void
destruct_MacOSScreen(void) {
  if (wakeMonitor) {
    asyncCancelRequest(wakeMonitor);
    wakeMonitor = NULL;
  }
  ax_observer_stop();
  wakeFd = -1;
  free(screenBuffer);
  screenBuffer = NULL;
  screenCapacity = 0;
}

/* When Terminal.app fires AXSelectedTextChanged *before* the new prompt
 * is published in AXStringForRange (after Enter), we capture a transient
 * state where the cursor sits on an empty row beyond column 0. This flag
 * tells poll() to force one more refresh shortly after, up to a few
 * retries — cheap, targeted, and self-clearing when the state settles. */
static int pendingResettleRefreshes = 0;
#define AX_MAX_RESETTLE_RETRIES 3

static int
isCursorOnEmptyRow(void) {
  if (!screenBuffer || cursorRow < 0 || cursorRow >= screenRows) return 0;
  /* Only treat it as suspicious if cursorCol > 0 — a true empty row with
   * the cursor at column 0 is a legitimate "blank line" state (e.g. just
   * after pressing Enter on a blank prompt). The bad state is "cursor is
   * past column 0 but the row up to that point is whitespace". */
  if (cursorCol <= 0) return 0;
  int limit = cursorCol < screenCols ? cursorCol : screenCols;
  for (int c = 0; c < limit; c += 1) {
    wchar_t ch = screenBuffer[cursorRow * screenCols + c];
    if (ch != L' ' && ch != 0) return 0;
  }
  return 1;
}

static int
poll_MacOSScreen(void) {
  // The AXObserver thread sets a dirty flag whenever macOS pushes us a
  // notification. We trust that signal first because brltty's own update
  // cadence is too slow for typing.
  if (ax_consume_dirty()) {
    logMessage(LOG_DEBUG, "mo: poll: dirty (from AX observer)");
    pendingResettleRefreshes = 0;
    return 1;
  }

  if (pendingResettleRefreshes > 0) {
    pendingResettleRefreshes -= 1;
    logMessage(LOG_DEBUG, "mo: poll: resettle retry (remaining=%d)", pendingResettleRefreshes);
    return 1;
  }

  // Belt-and-braces: also recompute the fingerprint here in case the
  // observer missed a change.
  char fp[2048];
  ax_fingerprint(fp, sizeof(fp));
  if (strcmp(fp, lastFingerprint) != 0) {
    logMessage(LOG_DEBUG, "mo: poll: fp changed");
    strncpy(lastFingerprint, fp, sizeof(lastFingerprint) - 1);
    lastFingerprint[sizeof(lastFingerprint) - 1] = '\0';
    return 1;
  }
  return 0;
}

static int
refresh_MacOSScreen(void) {
  static char buf[131072];  // 128 KB; AX visible ranges fit here easily.
  int row = 0;
  int col = 0;
  ax_snapshot_lines(buf, sizeof(buf), &row, &col, historyTop, &viewTop, &liveTop);
  if (historyTop >= 0 && (liveTop < 0 || historyTop >= liveTop)) historyTop = -1;

  int newRows, newCols;
  measureText(buf, &newRows, &newCols);

  // The cursor may sit just past the end of the longest line (after the
  // last character typed, or after trailing blanks the terminal doesn't
  // report): widen the screen to include its cell, otherwise the clamp
  // below would put it on the line's last character.
  if (row >= 0 && col >= newCols) {
    newCols = col + 1;
    if (newCols > SCREEN_MAX_COLUMNS) newCols = SCREEN_MAX_COLUMNS;
  }

  // In the history, the cursor position given to the core doesn't move (see
  // reportedCursorX): keep its cell on the screen, which may have fewer
  // rows (the blank ones at the bottom aren't shown when the cursor isn't)
  // or columns, rather than move it, which the core would take for a
  // cursor motion and follow.
  if (historyTop >= 0) {
    if (reportedCursorY >= newRows) newRows = reportedCursorY + 1;
    if (reportedCursorX >= newCols) newCols = reportedCursorX + 1;
    if (newRows > SCREEN_MAX_ROWS) newRows = SCREEN_MAX_ROWS;
    if (newCols > SCREEN_MAX_COLUMNS) newCols = SCREEN_MAX_COLUMNS;
  }

  screenRows = newRows;
  screenCols = newCols;
  ensureBufferCapacity(newRows, newCols);
  if (!screenBuffer) return 0;

  renderTextIntoGrid(buf);

  if (row < 0) {
    // Scrolled back: the cursor is below the rows shown.
    row = -1;
    col = 0;
  } else {
    if (row >= screenRows) row = screenRows - 1;
    if (col < 0) col = 0;
    if (col >= screenCols) col = screenCols - 1;
  }
  cursorRow = row;
  cursorCol = col;

  if (historyTop < 0) {
    reportedCursorX = row >= 0 ? col : 0;
    reportedCursorY = row >= 0 ? row : 0;
  } else {
    // Only past the largest screen there is.
    if (reportedCursorY >= screenRows) reportedCursorY = screenRows - 1;
    if (reportedCursorX >= screenCols) reportedCursorX = screenCols - 1;
  }

  if (placeWindowAtRowEnd) {
    int y = ses->winy;
    int last = screenCols - 1;

    if (placeWindowAtRowEnd == 2 && y >= 0 && y < screenRows) {
      while (last > 0 && iswspace(screenBuffer[y * screenCols + last])) last -= 1;
    }

    placeRightEdge(last);
    placeWindowAtRowEnd = 0;
  }

  /* If the cursor landed on an empty row at column > 0, the app probably
   * hasn't finished publishing the new line content. Arm a few re-polls
   * so the next SCREEN_UPDATE_POLL_INTERVAL tick re-snapshots. */
  if (isCursorOnEmptyRow()) {
    if (pendingResettleRefreshes == 0) {
      pendingResettleRefreshes = AX_MAX_RESETTLE_RETRIES;
      logMessage(LOG_DEBUG, "mo: cursor on empty row — arming resettle (row=%d col=%d)",
                 cursorRow, cursorCol);
    }
  }
  return 1;
}

// Bundle ids we can read meaningfully through our AX heuristics live in
// ax_bridge.m (ax_is_terminal_bundle). Anything else falls through to the
// "screen not in a terminal app" message rather than getting a stale
// snapshot or a garbled GUI rendering.
static int
isSupportedBundle(const char *bundleId) {
  return ax_is_terminal_bundle(bundleId);
}

// Displayed on the braille line whenever the frontmost macOS app is
// not one we know how to read via AX. brltty's core takes
// description->unreadable as the source of truth and surfaces this
// string the same way the Linux driver surfaces "screen not in text
// mode" when /dev/vcsa is unreadable.
#define UNREADABLE_NOT_TERMINAL "screen not in a terminal app"


static void
describe_MacOSScreen(ScreenDescription *desc) {
  char bundle[256];
  size_t bn = ax_target_bundle_id(bundle, sizeof bundle);

  // The tab index goes to brltty as desc->number for human display; the
  // BrlAPI scope comes from currentVirtualTerminal().
  int axIndex = 0, axCount = 0;
  desc->number = ax_get_active_tab(&axIndex, &axCount) ? axIndex : 1;
  desc->hasSelection = 0;

  if (bn == 0 || !isSupportedBundle(bundle)) {
    // Frontmost is either unknown or not a terminal-like app whose
    // text we can faithfully extract. brltty's core renders
    // description->unreadable via setScreenMessage in our
    // readCharacters hook below — we just need to advertise the
    // message and its dimensions.
    desc->unreadable = UNREADABLE_NOT_TERMINAL;
    desc->cols = (int)strlen(UNREADABLE_NOT_TERMINAL);
    desc->rows = 1;
    desc->posx = 0;
    desc->posy = 0;
    desc->hasCursor = 0;
    desc->quality = SCQ_POOR;
    return;
  }

  desc->cols = screenCols;
  desc->rows = screenRows;
  desc->posx = reportedCursorX;
  desc->posy = reportedCursorY;
  desc->hasCursor = historyTop < 0 && cursorRow >= 0;
  desc->quality = SCQ_FAIR;
}

static int
readCharacters_MacOSScreen(const ScreenBox *box, ScreenCharacter *buffer) {
  // When the frontmost app isn't terminal-like, describe() flipped
  // us into single-line "unreadable" mode. Mirror that here so
  // brltty actually sees the message glyphs on the braille line
  // instead of stale terminal content.
  char bundle[256];
  size_t bn = ax_target_bundle_id(bundle, sizeof bundle);
  if (bn == 0 || !isSupportedBundle(bundle)) {
    setScreenMessage(box, buffer, UNREADABLE_NOT_TERMINAL);
    return 1;
  }

  if (!validateScreenBox(box, screenCols, screenRows)) return 0;
  if (!screenBuffer) return 0;
  for (int row = 0; row < box->height; row += 1) {
    for (int col = 0; col < box->width; col += 1) {
      ScreenCharacter *target = &buffer[(row * box->width) + col];
      target->text = screenBuffer[(box->top + row) * screenCols + (box->left + col)];
      target->color.vgaAttributes = 0x07;
      target->color.foreground = (RGBColor){255, 255, 255};
      target->color.background = (RGBColor){0, 0, 0};
    }
  }
  return 1;
}

/* macOS has no real virtual terminals; brltty's VT concept is split
 * into two distinct roles here:
 *
 *   currentVirtualTerminal() -> a per-(app, window) BrlAPI scope, with
 *                               *no* tab index folded in. Stable as long
 *                               as the user stays in the same window;
 *                               changes only when the frontmost app or
 *                               window changes. Computed by ax_bridge
 *                               from public information so BrlAPI
 *                               clients can independently reproduce it.
 *
 *   switchVirtualTerminal(vt) -> tab N for vt in 1..9;
 *   next/previousVirtualTerminal() -> the next / previous tab.
 *                               Tabs are selected by pressing their tab
 *                               button through AX (so it works with the
 *                               terminal in the background too); AX is
 *                               the source of truth for the current tab
 *                               and the total count, so next/prev clamp
 *                               at the edges and absolute jumps reject
 *                               out-of-range.
 *
 *   desc->number -> the human-meaningful tab index (1..N from AX), set
 *                  in describe(). Decoupled from the BrlAPI scope so
 *                  brltty's "current vt" announcements show "tab 3"
 *                  rather than a 31-bit hash.
 */

static int
currentVirtualTerminal_MacOSScreen(void) {
  uint32_t scope = 0;
  if (!ax_get_frontmost_scope(&scope)) {
    // No target app / window — let brlapi broadcast to every client.
    return SCR_NO_VT;
  }
  // High bit is guaranteed 0 by the encoding (see ax_bridge.h), so the
  // int cast can't collide with SCR_NO_VT = -1.
  return (int)scope;
}

static int
switchVirtualTerminal_MacOSScreen(int vt) {
  // SWITCHVT N: the user explicitly asked for a numbered tab. Scopes are
  // 31-bit hashes, so they never land in this range by accident.
  if (vt >= 1 && vt <= 9) return ax_select_tab(vt);
  return 0;
}

// SWITCHVT_NEXT / SWITCHVT_PREV. Overridden rather than left to the base
// screen, which would call switchVirtualTerminal(current scope +/- 1) and
// leave us guessing the intent from a hash.
static int
nextVirtualTerminal_MacOSScreen(void) {
  return ax_select_relative_tab(1);
}

static int
previousVirtualTerminal_MacOSScreen(void) {
  return ax_select_relative_tab(-1);
}

static void
leaveHistory(void) {
  if (historyTop >= 0) {
    historyTop = -1;
    mainScreenUpdated();
  }
}

// Move the view `lines` lines back into the history (or forward, if
// negative). Returns 0 when there's no further to go, so that the core
// handles the command as usual (and bounces).
static int
scrollHistory(int lines) {
  if (viewTop < 0 || liveTop < 0) return 0;  // no history for this target

  int newTop = viewTop - lines;
  if (newTop < 0) newTop = 0;
  if (newTop > liveTop) newTop = liveTop;
  if (newTop == viewTop) return 0;

  historyTop = (newTop >= liveTop) ? -1 : newTop;
  viewTop = newTop;
  mainScreenUpdated();
  return 1;
}

// Move the view back into the history (direction -1) or forward (+1) until
// the row the braille window is on shows a line that differs from the one
// it shows now, as the core does for PRDIFLN/NXDIFLN on the screen itself.
// Going forward with nothing different left in the history returns to the
// live screen (the core then goes on with the search there).
static int
scrollHistoryToDifferentLine(int direction) {
  if (viewTop < 0 || liveTop < 0) return 0;

  int line = viewTop + ses->winy;
  int limit = (direction < 0) ? ses->winy : (liveTop + ses->winy);
  int found = ax_find_different_line(line, direction, limit);

  if (found < 0) {
    if (direction > 0) return scrollHistory(viewTop - liveTop);
    return 0;
  }

  return scrollHistory(line - found);
}

// Whether the row the braille window is on holds only blanks in
// [from, to).
static int
isBlankRowSpan(int from, int to) {
  int y = ses->winy;
  if (!screenBuffer || y < 0 || y >= screenRows) return 1;
  if (from < 0) from = 0;
  if (to > screenCols) to = screenCols;

  for (int x = from; x < to; x += 1) {
    if (!iswspace(screenBuffer[y * screenCols + x])) return 0;
  }
  return 1;
}

static int
handleCommand_MacOSScreen(int command) {
  int textRows = brl.textRows > 0 ? brl.textRows : 1;
  int atTop = ses->winy == 0;
  int atBottom = ses->winy + textRows >= screenRows;
  int cmd = command & BRL_MSK_CMD;

  // FWINLT/FWINRT wrap to the previous/next line at the edge of a row. On
  // the first/last row they would bounce: scroll the history instead.
  // The skip-blank-windows preference swaps each with its SKIP variant
  // (as the core's toPreferredCommand does).
  int skipBlank = 0;
  switch (cmd) {
    case BRL_CMD_FWINLTSKIP:
    case BRL_CMD_FWINRTSKIP:
      skipBlank = 1;
      /* fall through */
    case BRL_CMD_FWINLT:
    case BRL_CMD_FWINRT:
      if (prefs.skipBlankBrailleWindows) skipBlank = !skipBlank;
      break;
  }

  switch (cmd) {
    case BRL_CMD_FWINRT:
    case BRL_CMD_FWINRTSKIP: {
      if (historyTop < 0 || !atBottom) break;

      int end = ses->winx + (int)textCount;
      int atRowEnd = skipBlank ? isBlankRowSpan(end, screenCols)
                               : (ses->winx + (int)fullWindowShift >= screenCols);
      if (!atRowEnd) break;

      if (scrollHistory(-1)) {
        alert(ALERT_WRAP_DOWN);
        ses->winx = 0;
        return 1;
      }
      break;
    }

    case BRL_CMD_FWINLT:
    case BRL_CMD_FWINLTSKIP: {
      if (!atTop) break;

      int atRowStart = skipBlank ? isBlankRowSpan(0, ses->winx)
                                 : (ses->winx == 0);
      if (!atRowStart) break;

      if (scrollHistory(1)) {
        alert(ALERT_WRAP_UP);
        placeWindowAtRowEnd = skipBlank ? 2 : 1;
        return 1;
      }
      break;
    }
  }

  // The skip-identical-lines preference swaps LNUP/LNDN with
  // PRDIFLN/NXDIFLN (as the core's toPreferredCommand does).
  int toDifferentLine = (cmd == BRL_CMD_PRDIFLN) || (cmd == BRL_CMD_NXDIFLN);
  if (prefs.skipIdenticalLines) toDifferentLine = !toDifferentLine;

  switch (cmd) {
    case BRL_CMD_LNUP:
    case BRL_CMD_PRDIFLN:
      if (atTop) return toDifferentLine ? scrollHistoryToDifferentLine(-1) : scrollHistory(1);
      break;

    case BRL_CMD_WINUP:
      if (atTop) return scrollHistory(textRows);
      break;

    case BRL_CMD_LNDN:
    case BRL_CMD_NXDIFLN:
      if (historyTop >= 0 && atBottom) {
        return toDifferentLine ? scrollHistoryToDifferentLine(1) : scrollHistory(-1);
      }
      break;

    case BRL_CMD_WINDN:
      if (historyTop >= 0 && atBottom) return scrollHistory(-textRows);
      break;

    case BRL_CMD_HOME:
    case BRL_CMD_RETURN:
    case BRL_CMD_BOT:
    case BRL_CMD_BOT_LEFT:
      // Back to the live screen; the core then does the move itself.
      leaveHistory();
      break;

    default:
      break;
  }

  return 0;
}

static int
insertKey_MacOSScreen(ScreenKey key) {
  leaveHistory();

  // brltty's ScreenKey is a uint32 the bridge already knows how to decode.
  if (!ax_post_key((uint32_t)key)) {
    logMessage(LOG_WARNING, "mo: failed to inject key 0x%08X", (unsigned)key);
    return 0;
  }
  return 1;
}

static void
scr_initialize(MainScreen *main) {
  initializeRealScreen(main);
  main->base.poll = poll_MacOSScreen;
  main->base.refresh = refresh_MacOSScreen;
  main->base.describe = describe_MacOSScreen;
  main->base.readCharacters = readCharacters_MacOSScreen;
  main->base.insertKey = insertKey_MacOSScreen;
  main->base.handleCommand = handleCommand_MacOSScreen;
  main->base.currentVirtualTerminal = currentVirtualTerminal_MacOSScreen;
  main->base.switchVirtualTerminal = switchVirtualTerminal_MacOSScreen;
  main->base.nextVirtualTerminal = nextVirtualTerminal_MacOSScreen;
  main->base.previousVirtualTerminal = previousVirtualTerminal_MacOSScreen;
  main->processParameters = processParameters_MacOSScreen;
  main->construct = construct_MacOSScreen;
  main->destruct = destruct_MacOSScreen;
}
