/*
 * brltty - macOS Accessibility screen driver: implementation of the AX bridge.
 *
 * This translation unit owns all Apple AX/AppKit imports so that screen.m
 * stays free of any header that transitively pulls in Quickdraw.
 */

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>  // UCKeyTranslate, TISCopyCurrentKeyboardLayoutInputSource

#include "ax_bridge.h"
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>

// brltty core: schedule a screen redraw on the main update loop. Declared
// here rather than via scr_main.h so this translation unit stays free of
// brltty headers (which collide with Quickdraw).
extern void mainScreenUpdated(void);

static NSString *
copyStringAttribute(AXUIElementRef element, CFStringRef attribute) {
    if (!element) return nil;
    CFTypeRef value = NULL;
    AXError err = AXUIElementCopyAttributeValue(element, attribute, &value);
    if (err != kAXErrorSuccess || !value) return nil;
    if (CFGetTypeID(value) != CFStringGetTypeID()) {
        CFRelease(value);
        return nil;
    }
    return [(NSString *)value autorelease];
}

static AXUIElementRef
copyElementAttribute(AXUIElementRef element, CFStringRef attribute) {
    if (!element) return NULL;
    CFTypeRef value = NULL;
    AXError err = AXUIElementCopyAttributeValue(element, attribute, &value);
    if (err != kAXErrorSuccess || !value) return NULL;
    return (AXUIElementRef)value;
}

static int
copyRangeAttribute(AXUIElementRef element, CFStringRef attribute, CFRange *out) {
    if (!element) return 0;
    CFTypeRef value = NULL;
    AXError err = AXUIElementCopyAttributeValue(element, attribute, &value);
    if (err != kAXErrorSuccess || !value) return 0;
    AXValueType type = AXValueGetType((AXValueRef)value);
    if (type != kAXValueCFRangeType) { CFRelease(value); return 0; }
    Boolean ok = AXValueGetValue((AXValueRef)value, kAXValueCFRangeType, out);
    CFRelease(value);
    return ok ? 1 : 0;
}

// Row and column of UTF-16 offset `offset` within `text`, counted the way
// screen.m renders it: a new row at every '\n' or '\r', columns in Unicode
// code points. Returns 0 if the offset falls outside the text.
static int
cursorInText(NSString *text, CFIndex offset, int *outRow, int *outCol) {
    NSUInteger length = text.length;
    if (offset < 0 || (NSUInteger)offset > length) return 0;

    int row = 0, col = 0;
    for (NSUInteger i = 0; i < (NSUInteger)offset; i += 1) {
        unichar c = [text characterAtIndex:i];
        if (c == '\n' || c == '\r') {
            row += 1;
            col = 0;
        } else if (!CFStringIsSurrogateLowCharacter(c)) {
            col += 1;
        }
    }
    *outRow = row;
    *outCol = col;
    return 1;
}

// Number of rows of the last visible slice Terminal gave us while
// frontmost; reused to size the fallback when it isn't.
static _Atomic int lastVisibleRows = 0;

static void
rememberVisibleRows(NSString *visible) {
    int rows = 1;
    NSUInteger length = visible.length;
    for (NSUInteger i = 0; i < length; i += 1) {
        if ([visible characterAtIndex:i] == '\n') rows += 1;
    }
    atomic_store(&lastVisibleRows, rows);
}

// How many rows of text the container shows: its scroll area's height over
// the height of one line, else the size of the last visible slice seen,
// else a classic 24.
static int
estimateVisibleRows(AXUIElementRef container) {
    int rows;
    double viewHeight = 0;
    AXUIElementRef parent = copyElementAttribute(container, kAXParentAttribute);
    AXUIElementRef sized = parent ? parent : container;
    CFTypeRef sizeCF = NULL;
    if (AXUIElementCopyAttributeValue(sized, kAXSizeAttribute, &sizeCF) == kAXErrorSuccess && sizeCF) {
        CGSize size;
        if (AXValueGetValue((AXValueRef)sizeCF, kAXValueCGSizeType, &size)) viewHeight = size.height;
        CFRelease(sizeCF);
    }
    if (parent) CFRelease(parent);

    double lineHeight = 0;
    CFRange first = {0, 1};
    AXValueRef rangeRef = AXValueCreate(kAXValueCFRangeType, &first);
    CFTypeRef boundsCF = NULL;
    if (AXUIElementCopyParameterizedAttributeValue(container, kAXBoundsForRangeParameterizedAttribute,
                                                   rangeRef, &boundsCF) == kAXErrorSuccess && boundsCF) {
        CGRect bounds;
        if (AXValueGetValue((AXValueRef)boundsCF, kAXValueCGRectType, &bounds)) lineHeight = bounds.size.height;
        CFRelease(boundsCF);
    }
    CFRelease(rangeRef);

    if (viewHeight > 0 && lineHeight > 0) {
        rows = (int)(viewHeight / lineHeight);
        if (rows > 0) return rows;
    }
    rows = atomic_load(&lastVisibleRows);
    return rows > 0 ? rows : 24;
}

static int
copyLineRange(AXUIElementRef element, int line, CFRange *range) {
    CFNumberRef lineNum = CFNumberCreate(NULL, kCFNumberIntType, &line);
    CFTypeRef value = NULL;
    AXError err = AXUIElementCopyParameterizedAttributeValue(
        element, kAXRangeForLineParameterizedAttribute, lineNum, &value);
    CFRelease(lineNum);
    if (err != kAXErrorSuccess || !value) return 0;
    int ok = AXValueGetValue((AXValueRef)value, kAXValueCFRangeType, range);
    CFRelease(value);
    return ok;
}

static int
isBlankLine(NSString *line) {
    return [line stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceCharacterSet]].length == 0;
}

// Drop the blank rows above and below the content (Terminal pads the screen
// with them), but never the row holding the caret. *caret is the caret's
// offset within text, or -1 if unknown; it is kept in step with the result.
static NSString *
trimBlankEdgeLines(NSString *text, CFIndex *caret) {
    for (;;) {
        NSRange nl = [text rangeOfString:@"\n"];
        if (nl.location == NSNotFound) break;
        if (*caret >= 0 && *caret <= (CFIndex)nl.location) break;
        if (!isBlankLine([text substringToIndex:nl.location])) break;
        text = [text substringFromIndex:nl.location + 1];
        if (*caret >= 0) *caret -= (CFIndex)(nl.location + 1);
    }
    for (;;) {
        NSRange nl = [text rangeOfString:@"\n" options:NSBackwardsSearch];
        if (nl.location == NSNotFound) break;
        if (*caret > (CFIndex)nl.location) break;
        if (!isBlankLine([text substringFromIndex:nl.location + 1])) break;
        text = [text substringToIndex:nl.location];
    }
    return text;
}

static int
copyLineForIndex(AXUIElementRef element, CFIndex index, int *line) {
    CFNumberRef indexNum = CFNumberCreate(NULL, kCFNumberCFIndexType, &index);
    CFTypeRef value = NULL;
    AXError err = AXUIElementCopyParameterizedAttributeValue(
        element, kAXLineForIndexParameterizedAttribute, indexNum, &value);
    CFRelease(indexNum);
    if (err != kAXErrorSuccess || !value) return 0;
    int ok = CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, line);
    CFRelease(value);
    return ok;
}

// Terminal.app strips trailing blanks from the text it exposes but places
// the caret at "line start + cursor column". With the cursor past the end
// of the visible text (just after typing a space, or after a "$ " prompt)
// the caret offset therefore spills onto the next line. When the reported
// insertion-point line says so, pull the caret back to the end of its real
// line and return the number of columns it actually sits beyond that.
static CFIndex
fixOverflowingCaret(AXUIElementRef container, NSString *fullText, CFIndex *caret) {
    CFTypeRef insCF = NULL;
    if (AXUIElementCopyAttributeValue(container, CFSTR("AXInsertionPointLineNumber"), &insCF)
        != kAXErrorSuccess || !insCF) return 0;
    int insLine = -1;
    if (CFGetTypeID(insCF) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)insCF, kCFNumberIntType, &insLine);
    CFRelease(insCF);

    int caretLine = -1;
    if (insLine < 0 || !copyLineForIndex(container, *caret, &caretLine)) return 0;
    if (caretLine == insLine) return 0;

    CFRange line;
    if (!copyLineRange(container, insLine, &line)) return 0;
    CFIndex end = line.location + line.length;
    if (end > (CFIndex)fullText.length) end = fullText.length;
    if (end > line.location && [fullText characterAtIndex:end - 1] == '\n') end -= 1;
    if (*caret <= end) return 0;

    CFIndex extra = *caret - end;
    *caret = end;
    return extra;
}

// Index where the last `rows` lines of `text` begin (ignoring one trailing
// newline, which doesn't open a row of its own on screen).
static NSUInteger
startOfLastLines(NSString *text, int rows) {
    NSUInteger i = text.length;
    if (i > 0 && [text characterAtIndex:i - 1] == '\n') i -= 1;
    while (i > 0) {
        if ([text characterAtIndex:i - 1] == '\n') {
            if (--rows <= 0) break;
        }
        i -= 1;
    }
    return i;
}

// Read kAXSize as area (w*h). Returns 0 if not available.
static double
elementArea(AXUIElementRef el) {
    if (!el) return 0;
    CFTypeRef sizeCF = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &sizeCF) != kAXErrorSuccess
        || !sizeCF) return 0;
    CGSize sz = {0, 0};
    if (AXValueGetType((AXValueRef)sizeCF) == kAXValueCGSizeType) {
        AXValueGetValue((AXValueRef)sizeCF, kAXValueCGSizeType, &sz);
    }
    CFRelease(sizeCF);
    return (double)sz.width * (double)sz.height;
}

// Recursive search for the largest TextArea/TextField in the subtree.
// Used after a tab switch: the first text-like element a naive DFS finds
// can be a small toolbar TextField (search bar). The shell text view
// occupies almost the whole window, so picking the largest gets it right.
// Updates *bestEl and *bestArea in-place. Caller must CFRelease *bestEl
// when done.
static void
findLargestTextLikeDescendant(AXUIElementRef root, int maxDepth,
                              int allowTextField,
                              AXUIElementRef *bestEl, double *bestArea) {
    if (!root || maxDepth < 0) return;

    NSString *role = copyStringAttribute(root, kAXRoleAttribute);
    int isTextArea  = [role isEqualToString:(NSString *)kAXTextAreaRole];
    int isTextField = [role isEqualToString:(NSString *)kAXTextFieldRole];
    if (isTextArea || (allowTextField && isTextField)) {
        double a = elementArea(root);
        if (a > *bestArea) {
            if (*bestEl) CFRelease(*bestEl);
            CFRetain(root);
            *bestEl = root;
            *bestArea = a;
        }
        /* Don't descend further inside text elements — their children are
         * usually layout/glyph nodes, not other widgets. */
        return;
    }

    CFTypeRef childrenCF = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &childrenCF) != kAXErrorSuccess
        || !childrenCF) {
        return;
    }
    if (CFGetTypeID(childrenCF) != CFArrayGetTypeID()) {
        CFRelease(childrenCF);
        return;
    }

    CFArrayRef children = (CFArrayRef)childrenCF;
    CFIndex n = CFArrayGetCount(children);
    if (n > 64) n = 64;
    for (CFIndex i = 0; i < n; i += 1) {
        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
        findLargestTextLikeDescendant(child, maxDepth - 1, allowTextField,
                                      bestEl, bestArea);
    }
    CFRelease(childrenCF);
}

// Convenience: find the most likely "main content" text view inside root.
// Prefers TextArea; falls back to TextField only if no TextArea exists.
static AXUIElementRef
findShellTextArea(AXUIElementRef root, int maxDepth) {
    AXUIElementRef best = NULL;
    double area = 0;
    findLargestTextLikeDescendant(root, maxDepth, /*allowTextField=*/0,
                                  &best, &area);
    if (best) return best;
    findLargestTextLikeDescendant(root, maxDepth, /*allowTextField=*/1,
                                  &best, &area);
    return best;
}

// Climb up from any node toward the nearest text container (TextArea,
// TextField, ScrollArea wrapping a TextArea). Returns a retained reference
// or NULL.
static AXUIElementRef
findTextContainer(AXUIElementRef element) {
    AXUIElementRef cur = element;
    if (cur) CFRetain(cur);

    for (int depth = 0; cur && depth < 6; depth += 1) {
        NSString *role = copyStringAttribute(cur, kAXRoleAttribute);
        if ([role isEqualToString:(NSString *)kAXTextAreaRole]
         || [role isEqualToString:(NSString *)kAXTextFieldRole]) {
            return cur;
        }
        AXUIElementRef parent = copyElementAttribute(cur, kAXParentAttribute);
        CFRelease(cur);
        cur = parent;
    }
    if (cur) CFRelease(cur);
    return NULL;
}

// ---------------------------------------------------------------------------
// Target application ("sticky terminal").
//
// The driver reads from, and types into, a *target* application rather than
// blindly following the frontmost one. While a supported terminal emulator is
// frontmost it is the target. When the user Cmd+Tabs to some other app, the
// last terminal stays the target (if sticky mode is on): the braille display
// keeps showing its content and braille-keyboard input keeps going to it
// (posted straight to its pid instead of through the HID event tap). Coming
// back to any terminal re-targets to that one.

static const char *const kTerminalBundleIds[] = {
    "com.apple.Terminal",          // Apple Terminal.app
    "com.googlecode.iterm2",       // iTerm2
    "co.zeit.hyper",               // Hyper
    "net.kovidgoyal.kitty",        // Kitty
    "io.alacritty",                // Alacritty
    "com.github.wez.wezterm",      // WezTerm
};

int
ax_is_terminal_bundle(const char *bundleId) {
    if (!bundleId || !*bundleId) return 0;
    for (size_t i = 0; i < sizeof(kTerminalBundleIds) / sizeof(kTerminalBundleIds[0]); i += 1) {
        if (strcmp(bundleId, kTerminalBundleIds[i]) == 0) return 1;
    }
    return 0;
}

static _Atomic int stickyEnabled = 1;
static _Atomic pid_t stickyPid = 0;

void
ax_set_sticky(int enabled) {
    atomic_store(&stickyEnabled, enabled ? 1 : 0);
    if (!enabled) atomic_store(&stickyPid, 0);
}

// The application that currently has keyboard focus. Asked of the
// accessibility system-wide element, which is always current: NSWorkspace's
// frontmostApplication is only refreshed by notifications delivered on the
// main run loop, which brltty (a plain C daemon) never runs, so it can keep
// naming an app long after the user Cmd+Tabbed away. Must be called inside
// an autorelease pool.
static NSRunningApplication *
frontmostApplication(void) {
    NSRunningApplication *app = nil;
    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    if (systemWide) {
        AXUIElementRef focusedApp = copyElementAttribute(systemWide, kAXFocusedApplicationAttribute);
        if (focusedApp) {
            pid_t pid = 0;
            if (AXUIElementGetPid(focusedApp, &pid) == kAXErrorSuccess && pid > 0) {
                app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            }
            CFRelease(focusedApp);
        }
        CFRelease(systemWide);
    }
    if (!app) {
        // Some apps (seen with WhatsApp) leave the system-wide element
        // without a focused application: ask the window server for the
        // owner of the frontmost normal window instead.
        CFArrayRef windows = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID);
        if (windows) {
            CFIndex count = CFArrayGetCount(windows);
            for (CFIndex i = 0; i < count && !app; i += 1) {
                CFDictionaryRef w = (CFDictionaryRef)CFArrayGetValueAtIndex(windows, i);
                CFNumberRef layerCF = (CFNumberRef)CFDictionaryGetValue(w, kCGWindowLayer);
                CFNumberRef pidCF = (CFNumberRef)CFDictionaryGetValue(w, kCGWindowOwnerPID);
                int layer = -1;
                pid_t pid = 0;
                if (!layerCF || !CFNumberGetValue(layerCF, kCFNumberIntType, &layer) || layer != 0) continue;
                if (!pidCF || !CFNumberGetValue(pidCF, kCFNumberSInt32Type, &pid) || pid <= 0) continue;
                app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            }
            CFRelease(windows);
        }
    }
    if (!app) app = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return app;
}

// A running terminal emulator to target when none is pinned: the owner of
// the frontmost on-screen terminal window (the one the user last had in
// front), else any running terminal (its windows may be minimised or on
// another Space). Looked up at most once a second, since it is called on
// every refresh while no terminal is running at all. Must be called inside
// an autorelease pool.
static void axDebugLog(const char *fmt, ...);

static NSRunningApplication *
findRunningTerminal(void) {
    static _Atomic long long lastSearch = 0;  // ms
    long long now = (long long)(CFAbsoluteTimeGetCurrent() * 1000.0);
    long long last = atomic_load(&lastSearch);
    if (last && now - last < 1000) return nil;
    atomic_store(&lastSearch, now);

    NSRunningApplication *found = nil;
    CFArrayRef windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (windows) {
        CFIndex count = CFArrayGetCount(windows);
        for (CFIndex i = 0; i < count && !found; i += 1) {
            CFDictionaryRef w = (CFDictionaryRef)CFArrayGetValueAtIndex(windows, i);
            CFNumberRef layerCF = (CFNumberRef)CFDictionaryGetValue(w, kCGWindowLayer);
            CFNumberRef pidCF = (CFNumberRef)CFDictionaryGetValue(w, kCGWindowOwnerPID);
            int layer = -1;
            pid_t pid = 0;
            if (!layerCF || !CFNumberGetValue(layerCF, kCFNumberIntType, &layer) || layer != 0) continue;
            if (!pidCF || !CFNumberGetValue(pidCF, kCFNumberSInt32Type, &pid) || pid <= 0) continue;
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            if (app && ax_is_terminal_bundle(app.bundleIdentifier.UTF8String)) found = app;
        }
        CFRelease(windows);
    }

    if (!found) {
        for (size_t i = 0; i < sizeof(kTerminalBundleIds) / sizeof(kTerminalBundleIds[0]); i += 1) {
            NSString *bundleId = [NSString stringWithUTF8String:kTerminalBundleIds[i]];
            NSArray<NSRunningApplication *> *apps =
                [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleId];
            for (NSRunningApplication *app in apps) {
                if (!app.terminated) { found = app; break; }
            }
            if (found) break;
        }
    }

    if (found) axDebugLog("adopted running terminal %s pid=%d\n",
                          found.bundleIdentifier.UTF8String, found.processIdentifier);
    return found;
}

// The application the driver reads from and types into. Must be called
// inside an autorelease pool. Thread-safe (the sticky pid is atomic).
static NSRunningApplication *
targetApplication(void) {
    NSRunningApplication *front = frontmostApplication();
    if (front && ax_is_terminal_bundle(front.bundleIdentifier.UTF8String)) {
        atomic_store(&stickyPid, front.processIdentifier);
        return front;
    }

    if (atomic_load(&stickyEnabled)) {
        pid_t pid = atomic_load(&stickyPid);
        if (pid > 0) {
            NSRunningApplication *app =
                [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            if (app && !app.terminated) return app;
            // The pinned terminal quit: forget it.
            atomic_compare_exchange_strong(&stickyPid, &pid, 0);
        }

        // No terminal pinned yet (brltty started while another app was in
        // front, or the pinned one quit): adopt a running terminal.
        NSRunningApplication *terminal = findRunningTerminal();
        if (terminal) {
            atomic_store(&stickyPid, terminal.processIdentifier);
            return terminal;
        }
    }
    return front;
}

// Pid that synthetic keyboard events must be posted to, or 0 to post them
// through the HID event tap (i.e. to whatever is frontmost). Non-zero only
// when the target is a pinned terminal sitting in the background.
static pid_t
backgroundTargetPid(void) {
    pid_t result = 0;
    @autoreleasepool {
        NSRunningApplication *front = frontmostApplication();
        NSRunningApplication *target = targetApplication();
        if (target && (!front || target.processIdentifier != front.processIdentifier)) {
            result = target.processIdentifier;
        }
    }
    return result;
}

static void
postKeyboardEvent(CGEventRef event, pid_t pid) {
    if (pid > 0) {
        CGEventPostToPid(pid, event);
    } else {
        CGEventPost(kCGHIDEventTap, event);
    }
}

// The window to look at in an application: the focused one, else the main
// one, else the first one listed. An application that is not frontmost
// usually still answers the first two. Caller owns +1 ref.
static AXUIElementRef
copyAppWindow(AXUIElementRef appEl) {
    AXUIElementRef window = copyElementAttribute(appEl, kAXFocusedWindowAttribute);
    if (!window) window = copyElementAttribute(appEl, kAXMainWindowAttribute);
    if (!window && appEl) {
        CFTypeRef windowsCF = NULL;
        if (AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &windowsCF) == kAXErrorSuccess
            && windowsCF) {
            if (CFGetTypeID(windowsCF) == CFArrayGetTypeID()
                && CFArrayGetCount((CFArrayRef)windowsCF) > 0) {
                window = (AXUIElementRef)CFArrayGetValueAtIndex((CFArrayRef)windowsCF, 0);
                CFRetain(window);
            }
            CFRelease(windowsCF);
        }
    }
    return window;
}

static AXUIElementRef findShellTextArea(AXUIElementRef root, int maxDepth);

// The text container to read in an application: the one holding its focused
// element, else the largest text area of its window (a background app may
// not report a focused element). Caller owns +1 ref.
static AXUIElementRef
copyAppTextContainer(AXUIElementRef appEl) {
    AXUIElementRef focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute);
    AXUIElementRef container = findTextContainer(focused);
    if (focused) CFRelease(focused);
    if (container) return container;

    AXUIElementRef window = copyAppWindow(appEl);
    if (window) {
        container = findShellTextArea(window, 6);
        CFRelease(window);
    }
    return container;
}

// ---------------------------------------------------------------------------
// AXObserver-backed change detection. macOS apps (Terminal.app in particular)
// publish AX state asynchronously: querying repeatedly returns the same
// snapshot until the source app actively pushes an update through its
// accessibility tree. To react to keystrokes we therefore register an
// AXObserver and let macOS notify us when the value, caret or focus moves.
//
// A dedicated thread runs a CFRunLoop on which the observer is scheduled,
// plus a periodic timer that re-attaches the observer when the frontmost
// application or its focused text container changes.

static _Atomic int observerDirty = 0;
static _Atomic int observerRunning = 0;
static pthread_t observerThread;
static CFRunLoopRef observerRunLoop = NULL;

// Self-pipe used to wake the brltty main thread when our AXObserver thread
// sees an event. brltty registers the read end with asyncMonitorFileInput.
static int wakePipeRead = -1;
static int wakePipeWrite = -1;

static pthread_mutex_t observerLock = PTHREAD_MUTEX_INITIALIZER;
static pid_t observedPid = 0;
static AXObserverRef observedObserver = NULL;
static AXUIElementRef observedAppElement = NULL;
static AXUIElementRef observedFocusedElement = NULL;

// ax_frontmost_bundle_id() asks the accessibility system for the focused
// application on each call (see the function definition further down).
// No cache, no observer-thread synchronisation needed.

static const CFStringRef kAppNotifications[] = {
    CFSTR("AXFocusedUIElementChanged"),
    CFSTR("AXFocusedWindowChanged"),
    CFSTR("AXMainWindowChanged"),
    CFSTR("AXWindowMiniaturized"),
    CFSTR("AXWindowDeminiaturized"),
};

static const CFStringRef kFocusedNotifications[] = {
    CFSTR("AXValueChanged"),
    CFSTR("AXSelectedTextChanged"),
    CFSTR("AXTitleChanged"),
    /* Fires after the text container's layout has settled — Terminal.app
     * sends this *after* AXSelectedTextChanged once the new prompt line
     * is actually visible in AXStringForRange. Without it we read a
     * transient state where the cursor row is empty. */
    CFSTR("AXLayoutChanged"),
    /* Fires when the visible character range itself moves (scrollback
     * advance, page-up/page-down inside Terminal). Without it we'd miss
     * scroll-only updates where the cursor doesn't move. */
    CFSTR("AXVisibleCharacterRangeChanged"),
    /* Some text views post this when content is appended/replaced. */
    CFSTR("AXRowCountChanged"),
};

// Diagnostic trace path. Enabled by setting BRLTTY_AX_DEBUG_LOG in the
// environment to a writable file path (typically /tmp/brltty-ax.log).
// Useful when investigating AX behaviour on a specific app; off by default.
static void
axDebugLog(const char *fmt, ...) {
    static FILE *f = NULL;
    static int initialized = 0;
    if (!initialized) {
        initialized = 1;
        const char *path = getenv("BRLTTY_AX_DEBUG_LOG");
        if (path && *path) {
            f = fopen(path, "a");
            if (f) setlinebuf(f);
        }
    }
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
}

static void
axCallback(AXObserverRef obs, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)obs;
    (void)element;
    (void)refcon;
    char name[64] = "?";
    CFStringGetCString(notification, name, sizeof(name), kCFStringEncodingUTF8);
    axDebugLog("notification: %s\n", name);
    atomic_store(&observerDirty, 1);
    // Wake the brltty main thread by writing one byte to the self-pipe.
    // brltty's async file-input monitor will run on its own thread and call
    // mainScreenUpdated() there, which is the only safe way to touch the
    // brltty async alarm queue.
    if (wakePipeWrite >= 0) {
        unsigned char b = 1;
        ssize_t r = write(wakePipeWrite, &b, 1);
        (void)r;
    }
}

static void
detachObservers_locked(void) {
    if (!observedObserver) {
        if (observedAppElement) { CFRelease(observedAppElement); observedAppElement = NULL; }
        if (observedFocusedElement) { CFRelease(observedFocusedElement); observedFocusedElement = NULL; }
        return;
    }

    if (observedAppElement) {
        for (size_t i = 0; i < sizeof(kAppNotifications) / sizeof(kAppNotifications[0]); i += 1) {
            AXObserverRemoveNotification(observedObserver, observedAppElement, kAppNotifications[i]);
        }
        CFRelease(observedAppElement);
        observedAppElement = NULL;
    }
    if (observedFocusedElement) {
        for (size_t i = 0; i < sizeof(kFocusedNotifications) / sizeof(kFocusedNotifications[0]); i += 1) {
            AXObserverRemoveNotification(observedObserver, observedFocusedElement, kFocusedNotifications[i]);
        }
        CFRelease(observedFocusedElement);
        observedFocusedElement = NULL;
    }

    if (observerRunLoop) {
        CFRunLoopRemoveSource(observerRunLoop, AXObserverGetRunLoopSource(observedObserver), kCFRunLoopDefaultMode);
    }
    CFRelease(observedObserver);
    observedObserver = NULL;
    observedPid = 0;
}

static void
attachObservers_locked(pid_t pid, AXUIElementRef appElement, AXUIElementRef focusedElement) {
    if (AXObserverCreate(pid, axCallback, &observedObserver) != kAXErrorSuccess
        || !observedObserver) {
        observedObserver = NULL;
        return;
    }
    for (size_t i = 0; i < sizeof(kAppNotifications) / sizeof(kAppNotifications[0]); i += 1) {
        AXObserverAddNotification(observedObserver, appElement, kAppNotifications[i], NULL);
    }
    if (focusedElement) {
        for (size_t i = 0; i < sizeof(kFocusedNotifications) / sizeof(kFocusedNotifications[0]); i += 1) {
            AXObserverAddNotification(observedObserver, focusedElement, kFocusedNotifications[i], NULL);
        }
    }

    CFRetain(appElement);
    observedAppElement = appElement;
    if (focusedElement) {
        CFRetain(focusedElement);
        observedFocusedElement = focusedElement;
    }
    observedPid = pid;

    CFRunLoopAddSource(observerRunLoop, AXObserverGetRunLoopSource(observedObserver), kCFRunLoopDefaultMode);
}

// Reattach the observer to the current frontmost app / focused element.
// Called from the observer thread on a timer.
static void
reattachIfNeeded(void) {
    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) return;
        pid_t pid = app.processIdentifier;

        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        AXUIElementRef focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute);
        AXUIElementRef textContainer = copyAppTextContainer(appEl);
        AXUIElementRef toWatch = textContainer ? textContainer : focused;

        pthread_mutex_lock(&observerLock);
        int needsReattach = 0;
        if (pid != observedPid) {
            needsReattach = 1;
        } else if ((toWatch == NULL) != (observedFocusedElement == NULL)) {
            needsReattach = 1;
        } else if (toWatch && observedFocusedElement
                   && !CFEqual(toWatch, observedFocusedElement)) {
            needsReattach = 1;
        }
        if (needsReattach) {
            detachObservers_locked();
            attachObservers_locked(pid, appEl, toWatch);
            NSString *role = toWatch ? copyStringAttribute(toWatch, kAXRoleAttribute) : @"(none)";
            axDebugLog("observer attached pid=%d role=%s\n",
                       pid, role.UTF8String ?: "(none)");
            atomic_store(&observerDirty, 1);
            if (wakePipeWrite >= 0) {
                unsigned char b = 1;
                ssize_t r = write(wakePipeWrite, &b, 1);
                (void)r;
            }
        }
        pthread_mutex_unlock(&observerLock);

        if (textContainer) CFRelease(textContainer);
        if (focused) CFRelease(focused);
        CFRelease(appEl);
    }
}

static void
reattachTimerCallback(CFRunLoopTimerRef timer, void *info) {
    (void)timer;
    (void)info;
    if (!atomic_load(&observerRunning)) {
        CFRunLoopStop(CFRunLoopGetCurrent());
        return;
    }
    reattachIfNeeded();
}

static id appActivatedObserver = nil;

static void *
observerLoop(void *unused) {
    (void)unused;
    observerRunLoop = CFRunLoopGetCurrent();

    CFRunLoopTimerContext ctx = {0};
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
        kCFAllocatorDefault,
        CFAbsoluteTimeGetCurrent(),
        0.1, /* backup fire every 100ms — catches intra-app focus changes */
        0, 0, reattachTimerCallback, &ctx);
    CFRunLoopAddTimer(observerRunLoop, timer, kCFRunLoopDefaultMode);

    /* NSWorkspace posts NSWorkspaceDidActivateApplicationNotification on
     * the main thread of the process running NSWorkspace's notification
     * center — that's the workspace notification center, which delivers
     * to whichever thread is observing. Register here so re-attach fires
     * immediately on app switch instead of waiting for the backup timer. */
    @autoreleasepool {
        NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
        appActivatedObserver = [nc addObserverForName:NSWorkspaceDidActivateApplicationNotification
                                               object:nil
                                                queue:nil
                                           usingBlock:^(NSNotification *note) {
            (void)note;
            reattachIfNeeded();
        }];
    }

    // Initial attach so the very first frame is reactive.
    reattachIfNeeded();

    CFRunLoopRun();

    if (appActivatedObserver) {
        NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
        [nc removeObserver:appActivatedObserver];
        appActivatedObserver = nil;
    }

    CFRunLoopRemoveTimer(observerRunLoop, timer, kCFRunLoopDefaultMode);
    CFRelease(timer);

    pthread_mutex_lock(&observerLock);
    detachObservers_locked();
    pthread_mutex_unlock(&observerLock);

    observerRunLoop = NULL;
    return NULL;
}

int
ax_observer_start(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong(&observerRunning, &expected, 1)) {
        return wakePipeRead;
    }
    int fds[2];
    if (pipe(fds) != 0) {
        atomic_store(&observerRunning, 0);
        return -1;
    }
    fcntl(fds[0], F_SETFL, O_NONBLOCK);
    fcntl(fds[1], F_SETFL, O_NONBLOCK);
    wakePipeRead = fds[0];
    wakePipeWrite = fds[1];

    if (pthread_create(&observerThread, NULL, observerLoop, NULL) != 0) {
        atomic_store(&observerRunning, 0);
        close(wakePipeRead);
        close(wakePipeWrite);
        wakePipeRead = wakePipeWrite = -1;
        return -1;
    }
    return wakePipeRead;
}

void
ax_observer_stop(void) {
    int expected = 1;
    if (!atomic_compare_exchange_strong(&observerRunning, &expected, 0)) return;
    if (observerRunLoop) CFRunLoopWakeUp(observerRunLoop);
    pthread_join(observerThread, NULL);
    if (wakePipeRead >= 0) close(wakePipeRead);
    if (wakePipeWrite >= 0) close(wakePipeWrite);
    wakePipeRead = wakePipeWrite = -1;
}

void
ax_observer_drain(int fd) {
    unsigned char buf[64];
    while (read(fd, buf, sizeof(buf)) > 0) { /* drain */ }
}

int
ax_consume_dirty(void) {
    return atomic_exchange(&observerDirty, 0);
}

// ---------------------------------------------------------------------------
// Key injection. brltty's ScreenKey is documented inside scr_types.h:
//   bits 0..19    Unicode codepoint, or a special-key code starting at 0xF800
//   bits 24..30   modifier flags
// macOS expects either a virtual keycode (kVK_*) or a Unicode string set
// via CGEventKeyboardSetUnicodeString. We use the virtual keycode path for
// non-printables (so they generate the same key-down/up sequence a physical
// keyboard would) and the Unicode path for everything else (avoids having
// to know the user's keyboard layout to find the right keycode).

#define BR_SHIFT     0x40000000U
#define BR_UPPER     0x20000000U
#define BR_CONTROL   0x10000000U
#define BR_ALT_LEFT  0x08000000U
#define BR_ALT_RIGHT 0x04000000U
#define BR_GUI       0x02000000U
#define BR_CAPSLOCK  0x01000000U
#define BR_CHAR_MASK 0x000FFFFFU
#define BR_UNICODE_ROW 0xF800U

// macOS virtual keycodes (HIToolbox/Events.h). Repeated here so we don't
// pull Carbon's umbrella header (which collides with brltty's headers
// similarly to Quickdraw — see screen.m for context).
enum {
    VK_Return        = 0x24, VK_Tab           = 0x30,
    VK_Delete        = 0x33, VK_Escape        = 0x35,
    VK_LeftArrow     = 0x7B, VK_RightArrow    = 0x7C,
    VK_DownArrow     = 0x7D, VK_UpArrow       = 0x7E,
    VK_PageUp        = 0x74, VK_PageDown      = 0x79,
    VK_Home          = 0x73, VK_End           = 0x77,
    VK_Help          = 0x72, // brltty INSERT -> macOS Help/Insert
    VK_ForwardDelete = 0x75,
    VK_F1 = 0x7A, VK_F2 = 0x78, VK_F3 = 0x63, VK_F4 = 0x76,
    VK_F5 = 0x60, VK_F6 = 0x61, VK_F7 = 0x62, VK_F8 = 0x64,
    VK_F9 = 0x65, VK_F10 = 0x6D, VK_F11 = 0x67, VK_F12 = 0x6F,
    VK_F13 = 0x69, VK_F14 = 0x6B, VK_F15 = 0x71, VK_F16 = 0x6A,
    VK_F17 = 0x40, VK_F18 = 0x4F, VK_F19 = 0x50, VK_F20 = 0x5A,
};

// brltty special-key codes that map to a macOS virtual keycode.
static const struct {
    uint16_t brltty;     // codepoint within BR_CHAR_MASK
    CGKeyCode vk;
} kSpecialMap[] = {
    {0xF800,      VK_Return},        // ENTER
    {0xF800 + 1,  VK_Tab},
    {0xF800 + 2,  VK_Delete},        // BACKSPACE
    {0xF800 + 3,  VK_Escape},
    {0xF800 + 4,  VK_LeftArrow},
    {0xF800 + 5,  VK_RightArrow},
    {0xF800 + 6,  VK_UpArrow},
    {0xF800 + 7,  VK_DownArrow},
    {0xF800 + 8,  VK_PageUp},
    {0xF800 + 9,  VK_PageDown},
    {0xF800 + 10, VK_Home},
    {0xF800 + 11, VK_End},
    {0xF800 + 12, VK_Help},          // INSERT
    {0xF800 + 13, VK_ForwardDelete}, // DELETE
    // 0xF800 + 14 = FUNCTION / F1, then F2 .. F20 sequentially.
    {0xF800 + 14, VK_F1},  {0xF800 + 15, VK_F2},  {0xF800 + 16, VK_F3},
    {0xF800 + 17, VK_F4},  {0xF800 + 18, VK_F5},  {0xF800 + 19, VK_F6},
    {0xF800 + 20, VK_F7},  {0xF800 + 21, VK_F8},  {0xF800 + 22, VK_F9},
    {0xF800 + 23, VK_F10}, {0xF800 + 24, VK_F11}, {0xF800 + 25, VK_F12},
    {0xF800 + 26, VK_F13}, {0xF800 + 27, VK_F14}, {0xF800 + 28, VK_F15},
    {0xF800 + 29, VK_F16}, {0xF800 + 30, VK_F17}, {0xF800 + 31, VK_F18},
    {0xF800 + 32, VK_F19}, {0xF800 + 33, VK_F20},
};

static int
specialKeyToVK(uint16_t codepoint, CGKeyCode *outVK) {
    for (size_t i = 0; i < sizeof(kSpecialMap) / sizeof(kSpecialMap[0]); i += 1) {
        if (kSpecialMap[i].brltty == codepoint) {
            *outVK = kSpecialMap[i].vk;
            return 1;
        }
    }
    return 0;
}

static CGEventFlags
modifierFlagsFromBrltty(uint32_t key) {
    CGEventFlags flags = 0;
    if (key & (BR_SHIFT | BR_UPPER)) flags |= kCGEventFlagMaskShift;
    if (key & BR_CONTROL) flags |= kCGEventFlagMaskControl;
    if (key & BR_ALT_LEFT) flags |= kCGEventFlagMaskAlternate;
    if (key & BR_ALT_RIGHT) flags |= kCGEventFlagMaskAlternate;
    if (key & BR_GUI) flags |= kCGEventFlagMaskCommand;
    if (key & BR_CAPSLOCK) flags |= kCGEventFlagMaskAlphaShift;
    return flags;
}

/* Mapping from CGEventFlags bits to the actual macOS virtual keycode of the
 * corresponding modifier key. Used to synthesize explicit modifier
 * down/up events around a key with a non-trivial main keycode (Unicode-
 * injection events carry keycode 0, so the host HID system doesn't see a
 * matching modifier release and treats the modifier as still held for
 * subsequent input). */
typedef struct {
    CGEventFlags flag;
    CGKeyCode vk;
} ModifierMapping;
static const ModifierMapping kModifierMappings[] = {
    { kCGEventFlagMaskCommand,   0x37 }, /* kVK_Command  */
    { kCGEventFlagMaskShift,     0x38 }, /* kVK_Shift    */
    { kCGEventFlagMaskAlternate, 0x3A }, /* kVK_Option   */
    { kCGEventFlagMaskControl,   0x3B }, /* kVK_Control  */
    /* CapsLock (0x39) intentionally omitted — toggling it via synthetic
     * events confuses the global lock state on macOS. brltty's UPPER
     * sticky already injects Shift instead. */
};

static void
postModifierKeys(CGEventSourceRef src, CGEventFlags flags, bool down, pid_t pid) {
    for (size_t i = 0; i < sizeof(kModifierMappings)/sizeof(kModifierMappings[0]); i += 1) {
        const ModifierMapping *m = &kModifierMappings[i];
        if (flags & m->flag) {
            CGEventRef ev = CGEventCreateKeyboardEvent(src, m->vk, down);
            if (ev) {
                postKeyboardEvent(ev, pid);
                CFRelease(ev);
            }
        }
    }
}

/* Look up the virtual keycode that produces a given Unicode codepoint on
 * the user's current keyboard layout. Needed because macOS matches
 * keyboard shortcuts on the (layout-translated) keycode, not on the
 * Unicode string attached via CGEventKeyboardSetUnicodeString — so a
 * Unicode-injected 'b' with Cmd flag is interpreted as Cmd+A (keycode 0
 * being kVK_ANSI_A by coincidence) regardless of the requested character.
 *
 * Returns 1 on success, writing the keycode into *outKeycode and a
 * shift-required flag into *outNeedsShift. Returns 0 if no mapping exists
 * for this character on the current layout (caller should fall back to
 * Unicode injection).
 *
 * Built lazily once: iterate every keycode 0..127 in both unshifted and
 * shifted state, ask UCKeyTranslate what each produces, and populate a
 * char -> (keycode, shift) reverse table. Covers BMP chars up to U+FFFF.
 */
static int
lookupVKForChar(UniChar ch, CGKeyCode *outKeycode, int *outNeedsShift) {
    static struct { CGKeyCode kc; uint8_t needsShift; uint8_t present; } table[0x10000];
    static int initialized = 0;
    if (!initialized) {
        initialized = 1;
        memset(table, 0, sizeof(table));

        TISInputSourceRef src = TISCopyCurrentKeyboardLayoutInputSource();
        if (!src) return 0;

        CFDataRef layoutData = (CFDataRef)TISGetInputSourceProperty(
            src, kTISPropertyUnicodeKeyLayoutData);
        if (!layoutData) { CFRelease(src); return 0; }

        const UCKeyboardLayout *layout =
            (const UCKeyboardLayout *)CFDataGetBytePtr(layoutData);
        if (!layout) { CFRelease(src); return 0; }

        UInt32 kbdType = LMGetKbdType();
        for (CGKeyCode kc = 0; kc < 128; kc += 1) {
            for (int shifted = 0; shifted <= 1; shifted += 1) {
                UInt32 modifierKeyState = shifted ? ((shiftKey >> 8) & 0xff) : 0;
                UInt32 deadKeyState = 0;
                UniChar buf[8];
                UniCharCount actualLen = 0;
                OSStatus s = UCKeyTranslate(
                    layout, kc, kUCKeyActionDown, modifierKeyState,
                    kbdType, kUCKeyTranslateNoDeadKeysBit,
                    &deadKeyState, 8, &actualLen, buf);
                if (s == noErr && actualLen == 1) {
                    UniChar c = buf[0];
                    if (!table[c].present) {
                        table[c].kc = kc;
                        table[c].needsShift = (uint8_t)shifted;
                        table[c].present = 1;
                    }
                }
            }
        }
        CFRelease(src);
    }

    if (table[ch].present) {
        if (outKeycode) *outKeycode = table[ch].kc;
        if (outNeedsShift) *outNeedsShift = table[ch].needsShift;
        return 1;
    }
    return 0;
}

/* Command shortcuts are menu key equivalents, and an application that isn't
 * active has no key window for them to act on: Cmd+T posted to a terminal
 * in the background makes Terminal.app open a new window (and come to the
 * front) instead of a tab. So bring the target to the front first, with
 * the window being shown on the braille display raised, and wait until it
 * is active. Returns 0 if it didn't get there in time (the caller then
 * posts to the pid, as before). */
#define BRING_TO_FRONT_TIMEOUT_MS 500
#define BRING_TO_FRONT_POLL_MS 10

static int
bringToFront(pid_t pid) {
    int ok = 0;
    @autoreleasepool {
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (!appEl) return 0;

        AXUIElementRef window = copyAppWindow(appEl);
        if (window) {
            AXUIElementPerformAction(window, kAXRaiseAction);
            AXUIElementSetAttributeValue(window, kAXMainAttribute, kCFBooleanTrue);
            CFRelease(window);
        }
        AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute, kCFBooleanTrue);
        CFRelease(appEl);

        for (int waited = 0; waited <= BRING_TO_FRONT_TIMEOUT_MS; waited += BRING_TO_FRONT_POLL_MS) {
            NSRunningApplication *front = frontmostApplication();
            if (front && front.processIdentifier == pid) {
                ok = 1;
                break;
            }
            usleep(BRING_TO_FRONT_POLL_MS * 1000);
        }
    }

    axDebugLog("bring to front pid=%d: %s\n", pid, ok ? "ok" : "timed out");
    return ok;
}

int
ax_post_key(uint32_t key) {
    uint32_t value = key & BR_CHAR_MASK;
    CGEventFlags flags = modifierFlagsFromBrltty(key);

    /* Cache the event source — CGEventSourceCreate isn't free, and we end
     * up calling ax_post_key on the hot path for every braille keystroke. */
    static CGEventSourceRef src = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        /* Private source state: our flag-bearing events don't pollute the
         * global session modifier state. Avoids "stuck Cmd/Ctrl" symptoms
         * after a synthetic shortcut where the modifier appeared held to
         * subsequent physical keystrokes. */
        src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    });
    if (!src) return 0;

    CGEventRef down = NULL, up = NULL;

    if (value >= BR_UNICODE_ROW) {
        CGKeyCode vk = 0;
        if (!specialKeyToVK((uint16_t)value, &vk)) {
            /* `src` is cached — do not release. */
            return 0;
        }
        down = CGEventCreateKeyboardEvent(src, vk, true);
        up   = CGEventCreateKeyboardEvent(src, vk, false);
    } else if (flags && value < 0x10000) {
        /* Modifier + printable character: resolve to a real virtual
         * keycode via the user's current keyboard layout. macOS matches
         * shortcuts on the (layout-translated) keycode, not on the
         * Unicode string we'd otherwise attach — so Cmd+(unicode-'b')
         * via keycode 0 is interpreted as Cmd+A (since keycode 0 happens
         * to be kVK_ANSI_A) regardless of the requested character.
         * Falls back to Unicode injection below if no keycode produces
         * this character on the current layout. */
        CGKeyCode kc = 0;
        int needsShift = 0;
        if (lookupVKForChar((UniChar)value, &kc, &needsShift)) {
            if (needsShift) flags |= kCGEventFlagMaskShift;
            down = CGEventCreateKeyboardEvent(src, kc, true);
            up   = CGEventCreateKeyboardEvent(src, kc, false);
        }
    }

    if (!down || !up) {
        if (down) { CFRelease(down); down = NULL; }
        if (up)   { CFRelease(up);   up   = NULL; }
        // Printable / control codepoint, no modifiers (or no layout
        // mapping): Unicode string injection. CGEventKeyboardSetUnicodeString
        // accepts UTF-16, so we surrogate-encode for chars >= U+10000.
        down = CGEventCreateKeyboardEvent(src, 0, true);
        up   = CGEventCreateKeyboardEvent(src, 0, false);
        if (down && up) {
            UniChar buf[2];
            UniCharCount len = 0;
            if (value < 0x10000) {
                buf[0] = (UniChar)value;
                len = 1;
            } else {
                uint32_t v = value - 0x10000;
                buf[0] = (UniChar)(0xD800 | (v >> 10));
                buf[1] = (UniChar)(0xDC00 | (v & 0x3FF));
                len = 2;
            }
            CGEventKeyboardSetUnicodeString(down, len, buf);
            CGEventKeyboardSetUnicodeString(up, len, buf);
        }
    }

    int ok = 0;
    if (down && up) {
        if (flags) {
            CGEventSetFlags(down, flags);
            CGEventSetFlags(up, flags);
        }
        /* When the main event uses Unicode injection (keycode 0), macOS
         * has no separate modifier release to balance the flagged event,
         * so the modifier appears "held" to subsequent physical or
         * synthetic keystrokes — sticky GUI/Cmd notably stays active
         * after a single chord application. Synthesize the missing
         * modifier-key transitions explicitly. We also do it for the
         * virtual-keycode path: harmless there, and uniform code.
         *
         * kCGHIDEventTap posts at the HIDSystem entry point — earlier in
         * the dispatch chain than kCGSessionEventTap, so the event
         * reaches the target app sooner.
         *
         * When the target is a pinned terminal in the background, the
         * events are posted straight to its pid instead, so they don't
         * land in whatever app is frontmost. */
        pid_t pid = backgroundTargetPid();
        if (pid > 0 && (flags & kCGEventFlagMaskCommand) && bringToFront(pid)) pid = 0;
        if (flags) postModifierKeys(src, flags, /*down=*/true, pid);
        postKeyboardEvent(down, pid);
        postKeyboardEvent(up, pid);
        if (flags) postModifierKeys(src, flags, /*down=*/false, pid);
        ok = 1;
    }

    if (down) CFRelease(down);
    if (up) CFRelease(up);
    /* Do not release `src` — it's cached. */
    return ok;
}

/* After a tab/window switch the new frontmost window's text area is
 * usually NOT the focused element (focus may sit on the tab bar). brltty
 * then sends synthetic keystrokes that hit a non-text element and macOS
 * beeps. We schedule a delayed AX call that finds the new window's text
 * area and explicitly sets kAXFocusedAttribute=true on it. */
static void
focusFrontmostTextAreaAfterDelay(double delaySeconds) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delaySeconds * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSRunningApplication *app = targetApplication();
            if (!app) return;
            pid_t pid = app.processIdentifier;
            AXUIElementRef appEl = AXUIElementCreateApplication(pid);
            AXUIElementRef window = copyAppWindow(appEl);

            /* Check if focus already landed on a text element naturally —
             * many apps re-focus the content on tab switch. If so, leave
             * it alone: setting AXFocused on a different element could
             * move focus to (e.g.) a search field. */
            AXUIElementRef focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute);
            int alreadyOnText = 0;
            if (focused) {
                AXUIElementRef container = findTextContainer(focused);
                if (container) {
                    alreadyOnText = 1;
                    CFRelease(container);
                }
                CFRelease(focused);
            }

            if (!alreadyOnText && window) {
                /* Pick the LARGEST TextArea — the shell occupies the bulk
                 * of the window, unlike a small toolbar search field. */
                AXUIElementRef textArea = findShellTextArea(window, 5);
                if (textArea) {
                    AXError err = AXUIElementSetAttributeValue(textArea,
                                                              kAXFocusedAttribute,
                                                              kCFBooleanTrue);
                    axDebugLog("focus-after-switch: set kAXFocused on largest text area, err=%d\n",
                               (int)err);
                    CFRelease(textArea);
                } else {
                    axDebugLog("focus-after-switch: no text area found in window\n");
                }
            } else if (alreadyOnText) {
                axDebugLog("focus-after-switch: already on text, no-op\n");
            }
            if (window) CFRelease(window);
            CFRelease(appEl);
        }
    });
}

/* Bounded DFS for the first AXTabGroup in a subtree. Caller owns +1 ref.
 * Most apps put the tab strip near the top of the window hierarchy, so
 * depth 6 with a 64-child cap covers Terminal, Safari, Chrome, iTerm,
 * VS Code without dragging through deep view trees. */
static AXUIElementRef
findTabGroup(AXUIElementRef root, int maxDepth) {
    if (!root || maxDepth < 0) return NULL;

    NSString *role = copyStringAttribute(root, kAXRoleAttribute);
    if ([role isEqualToString:(NSString *)kAXTabGroupRole]) {
        CFRetain(root);
        return root;
    }

    CFTypeRef childrenCF = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &childrenCF) != kAXErrorSuccess
        || !childrenCF) return NULL;
    if (CFGetTypeID(childrenCF) != CFArrayGetTypeID()) {
        CFRelease(childrenCF);
        return NULL;
    }

    CFArrayRef children = (CFArrayRef)childrenCF;
    CFIndex n = CFArrayGetCount(children);
    if (n > 64) n = 64;
    AXUIElementRef found = NULL;
    for (CFIndex i = 0; i < n && !found; i += 1) {
        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
        found = findTabGroup(child, maxDepth - 1);
    }
    CFRelease(childrenCF);
    return found;
}

static int
isTabButton(AXUIElementRef element) {
    NSString *role = copyStringAttribute(element, kAXRoleAttribute);
    return [role isEqualToString:(NSString *)kAXRadioButtonRole]
        || [role isEqualToString:@"AXTab"];
}

/* Look at an AXTabGroup's children, find the one that reports itself as
 * selected. Two shapes appear in practice:
 *
 *   - kAXValueAttribute = NSNumber(1)   (NSTabView-backed tabs, the most
 *                                       common case — Terminal.app,
 *                                       Safari, Chrome, iTerm all match)
 *   - kAXSelectedAttribute = true       (rarer, but seen in some custom
 *                                       AX bridges)
 *
 * Returns the 1-based selected index, or 0 if none. Also writes the total
 * tab count into *out_count regardless of whether a selected tab was
 * identified (callers may want the count even on failure to bound). */
static int
findSelectedTabIndex(AXUIElementRef tabGroup, int *out_count) {
    *out_count = 0;
    if (!tabGroup) return 0;

    CFTypeRef childrenCF = NULL;
    if (AXUIElementCopyAttributeValue(tabGroup, kAXChildrenAttribute, &childrenCF) != kAXErrorSuccess
        || !childrenCF) return 0;
    if (CFGetTypeID(childrenCF) != CFArrayGetTypeID()) {
        CFRelease(childrenCF);
        return 0;
    }

    CFArrayRef children = (CFArrayRef)childrenCF;
    CFIndex n = CFArrayGetCount(children);

    // Only the tabs themselves count: a tab bar also holds other controls
    // (Terminal.app's "new tab" button, for one).
    int tabs = 0;
    int selected = 0;
    for (CFIndex i = 0; i < n; i += 1) {
        AXUIElementRef tab = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
        if (!isTabButton(tab)) continue;
        tabs += 1;
        if (selected) continue;

        CFTypeRef valCF = NULL;
        if (AXUIElementCopyAttributeValue(tab, kAXValueAttribute, &valCF) == kAXErrorSuccess
            && valCF) {
            if (CFGetTypeID(valCF) == CFNumberGetTypeID()) {
                int v = 0;
                if (CFNumberGetValue((CFNumberRef)valCF, kCFNumberIntType, &v) && v != 0) {
                    selected = tabs;
                }
            } else if (CFGetTypeID(valCF) == CFBooleanGetTypeID()) {
                if (CFBooleanGetValue((CFBooleanRef)valCF)) selected = tabs;
            }
            CFRelease(valCF);
        }

        if (!selected) {
            CFTypeRef selCF = NULL;
            if (AXUIElementCopyAttributeValue(tab, kAXSelectedAttribute, &selCF) == kAXErrorSuccess
                && selCF) {
                if (CFGetTypeID(selCF) == CFBooleanGetTypeID()
                    && CFBooleanGetValue((CFBooleanRef)selCF)) {
                    selected = tabs;
                }
                CFRelease(selCF);
            }
        }
    }

    CFRelease(childrenCF);
    *out_count = tabs;
    return selected;
}

// The index-th (1-based) tab of a tab group, as findSelectedTabIndex counts
// them. Caller owns +1 ref.
static AXUIElementRef
copyTabButton(AXUIElementRef tabGroup, int index) {
    CFTypeRef childrenCF = NULL;
    if (AXUIElementCopyAttributeValue(tabGroup, kAXChildrenAttribute, &childrenCF) != kAXErrorSuccess
        || !childrenCF) return NULL;
    AXUIElementRef found = NULL;
    if (CFGetTypeID(childrenCF) == CFArrayGetTypeID()) {
        CFArrayRef children = (CFArrayRef)childrenCF;
        CFIndex n = CFArrayGetCount(children);
        int tabs = 0;
        for (CFIndex i = 0; i < n && !found; i += 1) {
            AXUIElementRef tab = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
            if (isTabButton(tab) && ++tabs == index) {
                CFRetain(tab);
                found = tab;
            }
        }
    }
    CFRelease(childrenCF);
    return found;
}

/* CGWindowID of the topmost on-screen window owned by `pid`, or 0 if no
 * such window is currently rendered. CGWindowList returns windows in
 * front-to-back order, so the first match is the frontmost. */
static CGWindowID
frontmostCgWindowIdForPid(pid_t pid) {
    CFArrayRef windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!windows) return 0;

    CGWindowID result = 0;
    CFIndex n = CFArrayGetCount(windows);
    for (CFIndex i = 0; i < n; i += 1) {
        CFDictionaryRef w = (CFDictionaryRef)CFArrayGetValueAtIndex(windows, i);
        CFNumberRef ownerPidCF = (CFNumberRef)CFDictionaryGetValue(w, kCGWindowOwnerPID);
        if (!ownerPidCF) continue;
        pid_t ownerPid = 0;
        if (!CFNumberGetValue(ownerPidCF, kCFNumberSInt32Type, &ownerPid)) continue;
        if (ownerPid != pid) continue;

        CFNumberRef numCF = (CFNumberRef)CFDictionaryGetValue(w, kCGWindowNumber);
        if (numCF && CFNumberGetValue(numCF, kCFNumberSInt32Type, &result) && result != 0) {
            break;
        }
    }
    CFRelease(windows);
    return result;
}

/* djb2 over a NUL-terminated string, masked to 16 bits. Folded into the
 * BrlAPI scope ID alongside the 15-bit windowSlot — see ax_bridge.h for
 * the bit layout and the client-side reproducibility contract. */
static uint32_t
scopeBundleHash(const char *s) {
    uint32_t h = 5381u;
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p += 1) {
            h = (h * 33u) ^ (uint32_t)*p;
        }
    }
    return h & 0xFFFFu;
}

/* Knuth multiplicative hash on the 32-bit CGWindowID, kept to 15 bits
 * (32 768 buckets). Deterministic from public input (CGWindowList) so
 * BrlAPI clients can reproduce; collision probability stays below 5 %
 * even at ~50 simultaneously-open windows of the same app. */
static uint16_t
scopeWindowSlot(uint32_t cgWindowId) {
    return (uint16_t)(((uint32_t)cgWindowId * 2654435769u) >> 17) & 0x7FFFu;
}

int
ax_get_frontmost_scope(uint32_t *out_scope) {
    if (!out_scope) return 0;
    int success = 0;
    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) return 0;
        const char *bid = app.bundleIdentifier.UTF8String;
        if (!bid || !*bid) return 0;

        CGWindowID winId = frontmostCgWindowIdForPid(app.processIdentifier);
        if (winId == 0) return 0;

        uint32_t bundleHash16 = scopeBundleHash(bid);
        uint32_t windowSlot15 = scopeWindowSlot((uint32_t)winId);
        *out_scope = (bundleHash16 << 15) | windowSlot15;
        success = 1;
    }
    return success;
}

// Select a tab of the target application's window by pressing its tab
// button through AX. Unlike a keyboard shortcut this works whether or not
// the target is frontmost, and doesn't depend on the app's key bindings.
// `index` is 1-based; with `relative` set it is an offset from the current
// tab instead. Returns 1 if a tab was pressed.
static int
selectTab(int index, int relative) {
    int ok = 0;
    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) return 0;
        AXUIElementRef appEl = AXUIElementCreateApplication(app.processIdentifier);
        AXUIElementRef window = copyAppWindow(appEl);
        AXUIElementRef tabGroup = window ? findTabGroup(window, 6) : NULL;

        if (tabGroup) {
            int count = 0;
            int current = findSelectedTabIndex(tabGroup, &count);
            int wanted = relative ? (current > 0 ? current + index : 0) : index;

            if (wanted >= 1 && wanted <= count && wanted != current) {
                AXUIElementRef tab = copyTabButton(tabGroup, wanted);
                if (tab) {
                    AXError err = AXUIElementPerformAction(tab, kAXPressAction);
                    axDebugLog("select tab %d of %d (from %d): err=%d\n", wanted, count, current, (int)err);
                    ok = err == kAXErrorSuccess;
                    CFRelease(tab);
                }
            }
            CFRelease(tabGroup);
        }

        if (window) CFRelease(window);
        CFRelease(appEl);
    }
    if (ok) focusFrontmostTextAreaAfterDelay(0.12);
    return ok;
}

int ax_select_tab(int index) { return selectTab(index, 0); }
int ax_select_relative_tab(int offset) { return selectTab(offset, 1); }

int
ax_get_active_tab(int *out_index, int *out_count) {
    if (!out_index || !out_count) return 0;
    int success = 0;
    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) return 0;
        pid_t pid = app.processIdentifier;
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        AXUIElementRef window = copyAppWindow(appEl);
        if (!window) {
            CFRelease(appEl);
            return 0;
        }

        AXUIElementRef tabGroup = findTabGroup(window, 6);
        if (tabGroup) {
            int count = 0;
            int idx = findSelectedTabIndex(tabGroup, &count);
            if (idx > 0 && count > 0) {
                *out_index = idx;
                *out_count = count;
                success = 1;
            }
            CFRelease(tabGroup);
        }

        CFRelease(window);
        CFRelease(appEl);
    }
    return success;
}

int
ax_request_trust(void) {
    NSDictionary *opts = @{
        (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
    };
    return AXIsProcessTrustedWithOptions((CFDictionaryRef)opts) ? 1 : 0;
}

size_t
ax_frontmost_bundle_id(char *out_buf, size_t out_len) {
    if (!out_buf || out_len == 0) return 0;
    out_buf[0] = '\0';

    // Asked of the accessibility system on each call: NSWorkspace's own
    // frontmostApplication goes stale in a daemon without a Cocoa run loop
    // (see frontmostApplication).
    size_t written = 0;
    @autoreleasepool {
        NSRunningApplication *app = frontmostApplication();
        const char *bid = app.bundleIdentifier.UTF8String;
        if (bid) {
            written = strnlen(bid, out_len - 1);
            memcpy(out_buf, bid, written);
            out_buf[written] = '\0';
        }
    }
    return written;
}

size_t
ax_target_bundle_id(char *out_buf, size_t out_len) {
    if (!out_buf || out_len == 0) return 0;
    out_buf[0] = '\0';

    size_t written = 0;
    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        const char *bid = app.bundleIdentifier.UTF8String;
        if (bid) {
            written = strnlen(bid, out_len - 1);
            memcpy(out_buf, bid, written);
            out_buf[written] = '\0';
        }
    }
    return written;
}

size_t
ax_fingerprint(char *out_buf, size_t out_len) {
    if (!out_buf || out_len == 0) return 0;
    size_t written = 0;

    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) {
            written = (size_t)snprintf(out_buf, out_len, "(no app)");
            return written;
        }
        pid_t pid = app.processIdentifier;
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        AXUIElementRef window = copyAppWindow(appEl);
        AXUIElementRef focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute);

        NSString *winTitle = copyStringAttribute(window, kAXTitleAttribute) ?: @"";
        NSString *focusedTitle = copyStringAttribute(focused, kAXTitleAttribute) ?: @"";
        NSString *focusedValue = copyStringAttribute(focused, kAXValueAttribute) ?: @"";

        // The selected range fingerprint catches caret moves within the same
        // text body; without it, brltty would not refresh when only the
        // cursor position changes (e.g. typing inside a Terminal tab).
        // The visible range catches scrolling. We also sample the start and
        // end of the visible text content, because some apps (Terminal.app)
        // expose a fixed-size visible buffer whose length is constant even
        // as the displayed characters change.
        NSString *rangeStr = @"";
        NSString *visibleStr = @"";
        NSString *contentHash = @"";
        {
            AXUIElementRef textContainer = copyAppTextContainer(appEl);
            CFRange r;
            if (copyRangeAttribute(textContainer ? textContainer : focused,
                                   kAXSelectedTextRangeAttribute, &r)) {
                rangeStr = [NSString stringWithFormat:@"%ld,%ld", (long)r.location, (long)r.length];
            }
            if (textContainer) {
                CFRange v;
                if (copyRangeAttribute(textContainer, kAXVisibleCharacterRangeAttribute, &v)
                    && v.length > 0) {
                    visibleStr = [NSString stringWithFormat:@"%ld,%ld", (long)v.location, (long)v.length];

                    AXValueRef rangeRef = AXValueCreate(kAXValueCFRangeType, &v);
                    CFTypeRef sliceCF = NULL;
                    if (AXUIElementCopyParameterizedAttributeValue(
                          textContainer, kAXStringForRangeParameterizedAttribute,
                          rangeRef, &sliceCF) == kAXErrorSuccess && sliceCF
                          && CFGetTypeID(sliceCF) == CFStringGetTypeID()) {
                        NSString *visible = [(NSString *)sliceCF autorelease];
                        // Sample 32 chars from the start and 32 from the end
                        // to keep the fingerprint cheap while still reacting
                        // to typing and scrollback updates.
                        NSUInteger len = visible.length;
                        NSUInteger headLen = len > 32 ? 32 : len;
                        NSString *head = [visible substringToIndex:headLen];
                        NSString *tail = len > 32
                            ? [visible substringFromIndex:len - 32]
                            : @"";
                        contentHash = [NSString stringWithFormat:@"%lu:%@:%@",
                                          (unsigned long)len, head, tail];
                    } else if (sliceCF) {
                        CFRelease(sliceCF);
                    }
                }
                CFRelease(textContainer);
            }
        }

        // Terminal.app reports no visible range: sample the end of the
        // whole text instead, where its live screen is.
        if (!contentHash.length && focusedValue.length) {
            NSUInteger len = focusedValue.length;
            contentHash = len > 256 ? [focusedValue substringFromIndex:len - 256] : focusedValue;
        }

        NSString *fp = [NSString stringWithFormat:@"%d|%@|%@|%lu|%@|%@|%@",
                          pid, winTitle, focusedTitle,
                          (unsigned long)focusedValue.length,
                          rangeStr, visibleStr, contentHash];
        const char *cstr = [fp UTF8String];
        if (cstr) {
            written = strlcpy(out_buf, cstr, out_len);
            if (written >= out_len) written = out_len - 1;
        }
        if (window) CFRelease(window);
        if (focused) CFRelease(focused);
        CFRelease(appEl);
    }
    return written;
}

// ---------------------------------------------------------------------------
// Terminal-style screen extraction, with history.
//
// Terminal.app reports no visible character range, but its text area is laid
// out line by line: the area is as tall as the whole scrollback plus the live
// screen, and its scroll area is one screenful high. So, with h the height of
// a line and t the text's top inset:
//     screen rows  = floor((scroll area height - t) / h)
//     total lines  = floor((text area height   - t) / h)
//     live top     = total lines - screen rows
// The rows are read with AXRangeForLine, i.e. as displayed (a long line the
// terminal wrapped is two rows), so row numbers match the terminal's own.
// `anchorTop` < 0 shows the live screen; otherwise it is the absolute line
// shown at the top, which lets brltty scroll back into the history.
// Returns 0 if the geometry isn't available (the caller falls back).

static int
copyPointAttribute(AXUIElementRef element, CFStringRef attribute, CGPoint *point) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, attribute, &value) != kAXErrorSuccess || !value) return 0;
    int ok = AXValueGetValue((AXValueRef)value, kAXValueCGPointType, point);
    CFRelease(value);
    return ok;
}

static int
copySizeAttribute(AXUIElementRef element, CGSize *size) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, kAXSizeAttribute, &value) != kAXErrorSuccess || !value) return 0;
    int ok = AXValueGetValue((AXValueRef)value, kAXValueCGSizeType, size);
    CFRelease(value);
    return ok;
}

#define AX_MAX_SCREEN_ROWS 256

static int
snapshotTerminalScreen(AXUIElementRef ta, int anchorTop, NSMutableString *out,
                       int *outRow, int *outCol, int *outTop, int *outLiveTop) {
    // Geometry.
    AXUIElementRef scrollArea = copyElementAttribute(ta, kAXParentAttribute);
    if (!scrollArea) return 0;
    NSString *role = copyStringAttribute(scrollArea, kAXRoleAttribute);
    CGSize viewSize, textSize;
    CGPoint textPos;
    int ok = [role isEqualToString:(NSString *)kAXScrollAreaRole]
          && copySizeAttribute(scrollArea, &viewSize)
          && copySizeAttribute(ta, &textSize)
          && copyPointAttribute(ta, kAXPositionAttribute, &textPos);
    CFRelease(scrollArea);
    if (!ok) return 0;

    CFRange firstChar = {0, 1};
    AXValueRef rangeRef = AXValueCreate(kAXValueCFRangeType, &firstChar);
    CFTypeRef boundsCF = NULL;
    CGRect bounds = CGRectZero;
    if (AXUIElementCopyParameterizedAttributeValue(ta, kAXBoundsForRangeParameterizedAttribute,
                                                   rangeRef, &boundsCF) == kAXErrorSuccess && boundsCF) {
        AXValueGetValue((AXValueRef)boundsCF, kAXValueCGRectType, &bounds);
        CFRelease(boundsCF);
    }
    CFRelease(rangeRef);
    double lineHeight = bounds.size.height;
    if (lineHeight <= 0) return 0;
    double inset = bounds.origin.y - textPos.y;
    if (inset < 0 || inset > lineHeight * 2) inset = 0;

    int rows = (int)((viewSize.height - inset) / lineHeight);
    int totalLines = (int)((textSize.height - inset) / lineHeight);
    if (rows <= 0) return 0;
    if (rows > AX_MAX_SCREEN_ROWS) rows = AX_MAX_SCREEN_ROWS;

    CFTypeRef countCF = NULL;
    CFIndex charCount = 0;
    if (AXUIElementCopyAttributeValue(ta, kAXNumberOfCharactersAttribute, &countCF) == kAXErrorSuccess && countCF) {
        CFNumberGetValue((CFNumberRef)countCF, kCFNumberCFIndexType, &charCount);
        CFRelease(countCF);
    }
    int lastTextLine = -1;
    if (charCount > 0 && !copyLineForIndex(ta, charCount - 1, &lastTextLine)) return 0;
    if (totalLines < lastTextLine + 1) totalLines = lastTextLine + 1;

    int liveTop = totalLines - rows;
    if (liveTop < 0) liveTop = 0;
    int top = anchorTop < 0 ? liveTop : anchorTop;
    if (top > liveTop) top = liveTop;
    if (top < 0) top = 0;

    // Rows, as the terminal lays them out.
    CFRange ranges[AX_MAX_SCREEN_ROWS];
    int textRows = 0;
    while (textRows < rows && top + textRows <= lastTextLine) {
        if (!copyLineRange(ta, top + textRows, &ranges[textRows])) break;
        textRows += 1;
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:rows];
    if (textRows > 0) {
        CFRange span = {ranges[0].location,
                        ranges[textRows - 1].location + ranges[textRows - 1].length - ranges[0].location};
        NSString *spanText = nil;
        AXValueRef spanRef = AXValueCreate(kAXValueCFRangeType, &span);
        CFTypeRef spanCF = NULL;
        if (AXUIElementCopyParameterizedAttributeValue(ta, kAXStringForRangeParameterizedAttribute,
                                                       spanRef, &spanCF) == kAXErrorSuccess && spanCF) {
            if (CFGetTypeID(spanCF) == CFStringGetTypeID()) spanText = [(NSString *)spanCF autorelease];
            else CFRelease(spanCF);
        }
        CFRelease(spanRef);
        if (!spanText) return 0;

        for (int i = 0; i < textRows; i += 1) {
            NSUInteger from = (NSUInteger)(ranges[i].location - span.location);
            NSUInteger length = (NSUInteger)ranges[i].length;
            if (from > spanText.length) from = spanText.length;
            if (from + length > spanText.length) length = spanText.length - from;
            NSString *line = [spanText substringWithRange:NSMakeRange(from, length)];
            while ([line hasSuffix:@"\n"] || [line hasSuffix:@"\r"]) {
                line = [line substringToIndex:line.length - 1];
            }
            [lines addObject:line];
        }
    }
    while ((int)lines.count < rows) [lines addObject:@""];

    // Cursor: the insertion-point line is the terminal's cursor row. Its
    // column is the caret's distance from that row's start, which can go
    // past the row's text (Terminal strips trailing blanks).
    int row = -1, col = 0;
    CFRange selected;
    if (copyRangeAttribute(ta, kAXSelectedTextRangeAttribute, &selected)) {
        int caretLine = -1;
        CFTypeRef insCF = NULL;
        if (AXUIElementCopyAttributeValue(ta, CFSTR("AXInsertionPointLineNumber"), &insCF) == kAXErrorSuccess
            && insCF) {
            if (CFGetTypeID(insCF) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)insCF, kCFNumberIntType, &caretLine);
            CFRelease(insCF);
        }
        if (caretLine < 0 && !copyLineForIndex(ta, selected.location, &caretLine)) caretLine = -1;

        if (caretLine >= top && caretLine < top + rows) {
            row = caretLine - top;
            if (row < textRows) {
                NSString *line = lines[row];
                CFIndex delta = selected.location - ranges[row].location;
                if (delta < 0) delta = 0;
                CFIndex within = delta < (CFIndex)line.length ? delta : (CFIndex)line.length;
                int ignored = 0;
                cursorInText(line, within, &ignored, &col);
                col += (int)(delta - within);
            }
        }
    }

    // Blank rows below the content (and below the cursor) aren't worth
    // showing; the rows above are kept so row numbers match the terminal.
    while ((int)lines.count > 1 && (int)lines.count - 1 > row && isBlankLine(lines.lastObject)) {
        [lines removeLastObject];
    }

    [out appendString:[lines componentsJoinedByString:@"\n"]];
    *outRow = row;
    *outCol = col;
    *outTop = top;
    *outLiveTop = liveTop;
    return 1;
}

// The text of one of a terminal-style text area's lines, without its
// trailing blanks; empty past the last line of text.
static NSString *
copyTrimmedLineText(AXUIElementRef ta, int line) {
    CFRange range;
    if (!copyLineRange(ta, line, &range)) return @"";

    NSString *text = nil;
    AXValueRef rangeRef = AXValueCreate(kAXValueCFRangeType, &range);
    CFTypeRef textCF = NULL;
    if (AXUIElementCopyParameterizedAttributeValue(ta, kAXStringForRangeParameterizedAttribute,
                                                   rangeRef, &textCF) == kAXErrorSuccess && textCF) {
        if (CFGetTypeID(textCF) == CFStringGetTypeID()) text = [(NSString *)textCF autorelease];
        else CFRelease(textCF);
    }
    CFRelease(rangeRef);
    if (!text) return @"";

    NSCharacterSet *blanks = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSUInteger end = text.length;
    while (end > 0 && [blanks characterIsMember:[text characterAtIndex:end - 1]]) end -= 1;
    return [text substringToIndex:end];
}

#define AX_MAX_IDENTICAL_LINES 5000

int
ax_find_different_line(int line, int direction, int limit) {
    int result = -1;
    if (direction == 0) return -1;

    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) return -1;

        AXUIElementRef appEl = AXUIElementCreateApplication(app.processIdentifier);
        AXUIElementRef ta = copyAppTextContainer(appEl);
        if (ta) {
            NSString *reference = copyTrimmedLineText(ta, line);
            int count = 0;

            for (int l = line + direction;
                 (direction < 0 ? l >= limit : l <= limit) && count < AX_MAX_IDENTICAL_LINES;
                 l += direction, count += 1) {
                if (![copyTrimmedLineText(ta, l) isEqualToString:reference]) {
                    result = l;
                    break;
                }
            }
            CFRelease(ta);
        }
        CFRelease(appEl);
    }
    return result;
}

size_t
ax_snapshot_lines(char *out_buf, size_t out_len,
                  int *out_row, int *out_col,
                  int anchor_top, int *out_top, int *out_live_top) {
    if (out_row) *out_row = 0;
    if (out_col) *out_col = 0;
    if (out_top) *out_top = -1;
    if (out_live_top) *out_live_top = -1;
    if (!out_buf || out_len == 0) return 0;
    out_buf[0] = '\0';

    NSMutableString *result = [NSMutableString stringWithCapacity:512];

    @autoreleasepool {
        NSRunningApplication *app = targetApplication();
        if (!app) {
            [result appendString:@"(no frontmost application)"];
        } else {
            pid_t pid = app.processIdentifier;
            AXUIElementRef appEl = AXUIElementCreateApplication(pid);

            NSString *appName = app.localizedName ?: @"(unknown)";
            AXUIElementRef window = copyAppWindow(appEl);
            AXUIElementRef focused = copyElementAttribute(appEl, kAXFocusedUIElementAttribute);

            // If the focused element (or a nearby ancestor) is a text
            // container, render its content directly — no app/window header
            // — so the cursor coordinates apply to what brltty displays.
            AXUIElementRef textContainer = copyAppTextContainer(appEl);
            CFRange probe;
            int terminalRow = 0, terminalCol = 0, terminalTop = -1, terminalLiveTop = -1;
            if (textContainer
                && !(copyRangeAttribute(textContainer, kAXVisibleCharacterRangeAttribute, &probe)
                     && probe.length > 0)
                && snapshotTerminalScreen(textContainer, anchor_top, result,
                                          &terminalRow, &terminalCol,
                                          &terminalTop, &terminalLiveTop)) {
                if (out_row) *out_row = terminalRow;
                if (out_col) *out_col = terminalCol;
                if (out_top) *out_top = terminalTop;
                if (out_live_top) *out_live_top = terminalLiveTop;
                CFRelease(textContainer);
            } else if (textContainer) {
                // Terminal.app and other text-area apps expose the full
                // scrollback through AXValue (potentially megabytes of text).
                // What we actually want is the currently-visible window, which
                // Terminal advertises via AXVisibleCharacterRange. We fetch
                // only that slice via the parameterized AXStringForRange.
                NSString *value = nil;
                CFIndex valueStart = 0;  // offset of `value` within the full text
                CFRange visibleRange = {0, 0};
                int haveVisible = copyRangeAttribute(
                    textContainer, kAXVisibleCharacterRangeAttribute, &visibleRange);

                if (haveVisible && visibleRange.length > 0) {
                    AXValueRef rangeRef = AXValueCreate(kAXValueCFRangeType, &visibleRange);
                    CFTypeRef sliceCF = NULL;
                    AXError err = AXUIElementCopyParameterizedAttributeValue(
                        textContainer, kAXStringForRangeParameterizedAttribute,
                        rangeRef, &sliceCF);
                    CFRelease(rangeRef);
                    if (err == kAXErrorSuccess && sliceCF
                        && CFGetTypeID(sliceCF) == CFStringGetTypeID()) {
                        value = [(NSString *)sliceCF autorelease];
                        valueStart = visibleRange.location;
                        // A slice ending with the newline of its last line
                        // would show one extra, empty row.
                        if ([value hasSuffix:@"\n"]) value = [value substringToIndex:value.length - 1];
                        rememberVisibleRows(value);
                    } else if (sliceCF) {
                        CFRelease(sliceCF);
                    }
                }

                // Fallback: full AXValue. Single-line text fields land here,
                // and so does Terminal.app, which reports an empty visible
                // range (frontmost or not). Its live screen is the bottom of
                // the scrollback, so keep the last screenful of lines rather
                // than the head of the scrollback. (The text area's position
                // inside its scroll area isn't usable to find a scrolled-back
                // view: Terminal reports it inconsistently while redrawing.)
                if (!value) {
                    NSString *full = copyStringAttribute(textContainer, kAXValueAttribute);
                    if (full) {
                        NSUInteger start = startOfLastLines(full, estimateVisibleRows(textContainer));
                        value = [full substringFromIndex:start];
                        valueStart = (CFIndex)start;
                    }
                }
                if (!value) value = @"";

                CFRange selected;
                int haveCaret = copyRangeAttribute(textContainer,
                                                   kAXSelectedTextRangeAttribute, &selected);
                CFIndex extraColumns = 0;
                if (haveCaret) {
                    NSString *fullText = copyStringAttribute(textContainer, kAXValueAttribute);
                    CFIndex absolute = selected.location;
                    if (fullText) extraColumns = fixOverflowingCaret(textContainer, fullText, &absolute);
                    selected.location = absolute;
                }
                CFIndex caret = haveCaret ? selected.location - valueStart : -1;
                value = trimBlankEdgeLines(value, &caret);
                [result appendString:value];

                if (out_row && out_col && haveCaret) {
                    // Derive the cursor from the very text handed to brltty
                    // (rows split on newlines, columns in code points), so it
                    // can't disagree with the rendering. AXLineForIndex is
                    // avoided: it fails when the caret sits at the very end
                    // of the text (a shell prompt on the last line).
                    int row = 0, col = 0;
                    if (cursorInText(value, caret, &row, &col)) {
                        *out_row = row;
                        *out_col = col + (int)extraColumns;
                    }
                }
                CFRelease(textContainer);
            } else {
                // Non-text focus: surface the app/window header + focused label.
                NSString *winTitle = copyStringAttribute(window, kAXTitleAttribute);
                if (winTitle.length) {
                    [result appendFormat:@"%@ | %@", appName, winTitle];
                } else {
                    [result appendString:appName];
                }
                if (focused) {
                    NSString *role = copyStringAttribute(focused, kAXRoleAttribute);
                    NSString *label = copyStringAttribute(focused, kAXTitleAttribute);
                    if (!label) label = copyStringAttribute(focused, kAXDescriptionAttribute);
                    if (role || label) {
                        [result appendFormat:@"\n[%@] %@", role ?: @"?", label ?: @""];
                    }
                    NSString *value = copyStringAttribute(focused, kAXValueAttribute);
                    if (value.length) {
                        [result appendFormat:@"\n%@", value];
                    }
                }
            }

            if (focused) CFRelease(focused);
            if (window) CFRelease(window);
            CFRelease(appEl);
        }

        const char *cstr = [result UTF8String];
        if (cstr) {
            size_t n = strlcpy(out_buf, cstr, out_len);
            if (n >= out_len) n = out_len - 1;
            // Sample the last 80 chars so we can see typed text appear.
            const char *tail = n > 80 ? out_buf + n - 80 : out_buf;
            axDebugLog("snapshot len=%zu row=%d col=%d tail='%s'\n",
                       n, out_row ? *out_row : -1, out_col ? *out_col : -1, tail);
            return n;
        }
    }
    return 0;
}
