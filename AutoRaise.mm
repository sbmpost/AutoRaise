/*
 * AutoRaise - Copyright (C) 2026 sbmpost
 * Some pieces of the code are based on
 * metamove by jmgao as part of XFree86
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License along
 * with this program; if not, write to the Free Software Foundation, Inc.,
 * 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
 */

// g++ -O2 -Wall -fobjc-arc -D"NS_FORMAT_ARGUMENT(A)=" -o AutoRaise AutoRaise.mm \
//   -framework AppKit && ./AutoRaise

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Foundation/Foundation.h>
#include <AppKit/AppKit.h>
#include <Carbon/Carbon.h>
#include <libproc.h>
#include <sys/sysctl.h>

#define AUTORAISE_VERSION "5.8"
#define STACK_THRESHOLD 20

#ifdef EXPERIMENTAL_FOCUS_FIRST
#if SKYLIGHT_AVAILABLE
// Focus first is an experimental feature that can break easily across different OSX
// versions. It relies on the private Skylight api. As such, there are absolutely no
// guarantees that this feature will keep on working in future versions of AutoRaise.
#define FOCUS_FIRST
#else
#pragma message "Skylight api is unavailable, Focus First is disabled"
#endif
#endif

// It seems OSX Monterey introduced a transparent 3 pixel border around each window. This
// means that when two windows are visually precisely connected and not overlapping, in
// reality they are. Consequently one has to move the mouse 3 pixels further out of the
// visual area to make the connected window raise. This new OSX 'feature' also introduces
// unwanted raising of windows when visually connected to the top menu bar. To solve this
// we correct the mouse position before determining which window is underneath the mouse.
#define WINDOW_CORRECTION 3
#define MENUBAR_CORRECTION 8
#define SCREEN_EDGE_CORRECTION 1 // 1 <= value <= WINDOW_CORRECTION
// If the mouse position is within WINDOW_CORRECTION pixels of a screen edge,
// treat it as if it is SCREEN_EDGE_CORRECTION pixels removed from that edge.
static CGPoint oldCorrectedPoint = {0, 0};

// An activate delay of about 10 microseconds is just high enough to ensure we always
// find the latest focused (main)window. This value should be kept as low as possible.
#define ACTIVATE_DELAY_MS 10
// An activation needs time to complete. One that is followed within a few milliseconds
// by another is dropped, and focusing a window within about 20 milliseconds is undone.
#define REFOCUS_DELAY_MS 50

#define SCALE_DELAY_MS 400 // The moment the mouse scaling should start, feel free to modify.
#define SCALE_DURATION_MS (SCALE_DELAY_MS+600) // Mouse scale duration, feel free to modify.
#define TASK_SWITCHER_MODIFIER_KEY kCGEventFlagMaskCommand // kCGEventFlagMaskControl, ...

#ifdef FOCUS_FIRST
#define kCPSUserGenerated 0x200
extern "C" CGError SLPSPostEventRecordTo(ProcessSerialNumber *psn, uint8_t *bytes);
extern "C" CGError _SLPSSetFrontProcessWithOptions(
  ProcessSerialNumber *psn, uint32_t wid, uint32_t mode);

/* -----------Could these be a replacement for GetProcessForPID?-----------
extern "C" int SLSMainConnectionID(void);
extern "C" CGError SLSGetWindowOwner(int cid, uint32_t wid, int *wcid);
extern "C" CGError SLSGetConnectionPSN(int cid, ProcessSerialNumber *psn);
int element_connection;
SLSGetWindowOwner(SLSMainConnectionID(), window_id, &element_connection);
SLSGetConnectionPSN(element_connection, &window_psn);
-------------------------------------------------------------------------*/
#endif

typedef int CGSConnectionID;
extern "C" CGSConnectionID CGSMainConnectionID(void);
extern "C" CGError CGSSetCursorScale(CGSConnectionID connectionId, float scale);
extern "C" CGError CGSGetCursorScale(CGSConnectionID connectionId, float *scale);
extern "C" AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *out);
// Above methods are undocumented and subjective to incompatible changes

#ifdef FOCUS_FIRST
static int raiseDelayCount = 0;
static pid_t lastFocusedWindow_pid;
static AXUIElementRef _lastFocusedWindow = NULL;
#endif

static AXObserverRef axObserver = NULL;
static uint64_t lastDestroyedMouseWindow_id = kCGNullWindowID;

static CFMachPortRef eventTap = NULL;
static char pathBuffer[PROC_PIDPATHINFO_MAXSIZE];
static bool activated_by_task_switcher = false;
static AXUIElementRef _accessibility_object = AXUIElementCreateSystemWide();
static AXUIElementRef _previousFinderWindow = NULL;
static AXUIElementRef _dock_app = NULL;
static NSArray * ignoreApps = NULL;
static NSArray * ignoreTitles = NULL;
static NSArray * stayFocusedBundleIds = NULL;
static NSArray * const mainWindowAppsWithoutTitle =@[
    @"System Settings",
    @"System Information",
    @"Photos",
    @"Calculator",
    @"Podcasts",
    @"Stickies Pro",
    @"Reeder",
    @"PDFgear",
    @"Yab",
    @"Perplexity"
];
static NSArray * pwas = @[
    @"Chrome",
    @"Chromium",
    @"Vivaldi",
    @"Brave",
    @"Opera",
    @"edgemac",
    @"helium"
];
static NSArray * AppsRaisingOnFocus = @[@"IntelliJ IDEA", @"PyCharm", @"WebStorm", @"Arc", @"Dia"];
static NSString * const DockBundleId = @"com.apple.dock";
static NSString * const FinderBundleId = @"com.apple.finder";
static NSString * const LittleSnitchBundleId = @"at.obdev.littlesnitch";
static NSString * const AssistiveControl = @"AssistiveControl";
static NSString * const MissionControl = @"Mission Control";
static NSString * const BartenderBar = @"Bartender Bar";
static NSString * const AppStoreSearchResults = @"Search results";
static NSString * const Untitled = @"Untitled"; // OSX Email search
static NSString * const Zim = @"Zim";
static NSString * const XQuartz = @"XQuartz";
static NSString * const Finder = @"Finder";
static NSString * const Pake = @"pake";
static NSString * const NoTitle = @"";
static CGPoint desktopOrigin = {0, 0};
static CGPoint oldPoint = {0, 0};
static bool propagateMouseMoved = false;
static bool requireMouseStop = true;
static bool requireMultipleScreens = false;
static bool requireScreenChange = false;
static bool ignoreSpaceChanged = false;
static bool invertDisableKey = false;
static bool invertIgnoreApps = false;
static bool spaceHasChanged = false;
static bool appWasActivated = false;
static bool altTaskSwitcher = false;
static bool warpMouse = false;
static bool warpOnlyAcrossScreens = false;
static bool verbose = false;
static float warpX = 0.5;
static float warpY = 0.5;
static float oldScale = 1;
static float cursorScale = 2;
static float mouseDelta = 0;
static int ignoreTimes = 0;
static int raiseTimes = 0;
static int delayTicks = 0;
static int delayCount = 0;
static int pollMillis = 0;
static int disableKey = 0;

//----------------------------------------yabai focus only methods------------------------------------------

#ifdef FOCUS_FIRST
// The two methods below, starting with "window_manager" were copied from
// https://github.com/koekeishiya/yabai and slightly modified. See also:
// https://github.com/Hammerspoon/hammerspoon/issues/370#issuecomment-545545468
void window_manager_make_key_window(ProcessSerialNumber * _window_psn, uint32_t window_id) {
    uint8_t * bytes = (uint8_t *) malloc(0xf8);
    memset(bytes, 0, 0xf8);

    bytes[0x04] = 0xf8;
    bytes[0x3a] = 0x10;

    memcpy(bytes + 0x3c, &window_id, sizeof(uint32_t));
    memset(bytes + 0x20, 0xFF, 0x10);

    bytes[0x08] = 0x01;
    SLPSPostEventRecordTo(_window_psn, bytes);

    bytes[0x08] = 0x02;
    SLPSPostEventRecordTo(_window_psn, bytes);
    free(bytes);
}

void window_manager_focus_window_without_raise(
    ProcessSerialNumber * _window_psn, uint32_t window_id,
    ProcessSerialNumber * _focused_window_psn, uint32_t focused_window_id
) {
    if (verbose) { NSLog(@"Focus"); }
    if (_focused_window_psn) {
        Boolean same_process;
        SameProcess(_window_psn, _focused_window_psn, &same_process);
        if (same_process) {
            if (verbose) { NSLog(@"Same process"); }
            uint8_t * bytes = (uint8_t *) malloc(0xf8);
            memset(bytes, 0, 0xf8);
            bytes[0x04] = 0xf8;
            bytes[0x08] = 0x0d;

            bytes[0x8a] = 0x02;
            memcpy(bytes + 0x3c, &focused_window_id, sizeof(uint32_t));
            SLPSPostEventRecordTo(_focused_window_psn, bytes);

            // @hack
            // Artificially delay the activation by 1ms. This is necessary
            // because some applications appear to be confused if both of
            // the events appear instantaneously.
            usleep(10000);

            bytes[0x8a] = 0x01;
            memcpy(bytes + 0x3c, &window_id, sizeof(uint32_t));
            SLPSPostEventRecordTo(_window_psn, bytes);
            free(bytes);
        }
    }

    _SLPSSetFrontProcessWithOptions(_window_psn, window_id, kCPSUserGenerated);
    window_manager_make_key_window(_window_psn, window_id);
}
#endif

//---------------------------------------------helper methods-----------------------------------------------

inline void activate(pid_t pid) {
    if (verbose) { NSLog(@"Activate"); }
#ifdef OLD_ACTIVATION_METHOD
    ProcessSerialNumber process;
    OSStatus error = GetProcessForPID(pid, &process);
    if (!error) { SetFrontProcessWithOptions(&process, kSetFrontProcessFrontWindowOnly); }
#else
    // Note activateWithOptions does not work properly on OSX 11.1
    [[NSRunningApplication runningApplicationWithProcessIdentifier: pid]
        activateWithOptions: 0];
#endif
}

inline void raiseAndActivate(AXUIElementRef _window, pid_t window_pid) {
    if (verbose) { NSLog(@"Raise"); }
    if (AXUIElementPerformAction(_window, kAXRaiseAction) == kAXErrorSuccess) {
        activate(window_pid);
    }
}

inline void logWindowTitle(NSString * prefix, AXUIElementRef _window) {
    CFStringRef _windowTitle = NULL;
    AXUIElementCopyAttributeValue(_window, kAXTitleAttribute, (CFTypeRef *) &_windowTitle);
    if (_windowTitle) {
        NSLog(@"%@: `%@`", prefix, _windowTitle);
        CFRelease(_windowTitle);
    } else {
        pid_t pid;
        NSString * _appName = NULL;
        if (AXUIElementGetPid(_window, &pid) == kAXErrorSuccess) {
            _appName = [NSRunningApplication runningApplicationWithProcessIdentifier: pid].localizedName;
        }
        if (_appName) { NSLog(@"%@ (app name): `%@`", prefix, _appName); }
        else { NSLog(@"%@: null", prefix); }
    }
}

// TODO: does not take into account different languages
inline bool titleEquals(AXUIElementRef _element, NSArray * _titles, NSArray * _patterns = NULL, bool logTitle = false) {
    bool equal = false;
    CFStringRef _elementTitle = NULL;
    AXUIElementCopyAttributeValue(_element, kAXTitleAttribute, (CFTypeRef *) &_elementTitle);
    if (logTitle) { NSLog(@"element title: `%@`", _elementTitle); }
    if (_elementTitle) {
        NSString * _title = (__bridge NSString *) _elementTitle;
        equal = [_titles containsObject: _title];
        if (!equal && _patterns) {
            for (NSString * _pattern in _patterns) {
                equal = [_title rangeOfString: _pattern options: NSRegularExpressionSearch].location != NSNotFound;
                if (equal) { break; }
            }
        }
        CFRelease(_elementTitle);
    } else { equal = [_titles containsObject: NoTitle]; }
    return equal;
}

inline bool dock_active() {
    bool active = false;
    AXUIElementRef _focusedUIElement = NULL;
    AXUIElementCopyAttributeValue(_dock_app, kAXFocusedUIElementAttribute, (CFTypeRef *) &_focusedUIElement);
    if (_focusedUIElement) {
        active = true;
        if (verbose) { NSLog(@"Dock is active"); }
        CFRelease(_focusedUIElement);
    }
    return active;
}

inline bool mc_active() {
    bool active = false;
    CFArrayRef _children = NULL;
    AXUIElementCopyAttributeValue(_dock_app, kAXChildrenAttribute, (CFTypeRef *) &_children);
    if (_children) {
        CFIndex count = CFArrayGetCount(_children);
        for (CFIndex i=0;!active && i != count;i++) {
            CFStringRef _element_role = NULL;
            AXUIElementRef _element = (AXUIElementRef) CFArrayGetValueAtIndex(_children, i);
            AXUIElementCopyAttributeValue(_element, kAXRoleAttribute, (CFTypeRef *) &_element_role);
            if (_element_role) {
                active = CFEqual(_element_role, kAXGroupRole) && titleEquals(_element, @[MissionControl]);
                CFRelease(_element_role);
            }
        }
        CFRelease(_children);
    }

    if (verbose && active) { NSLog(@"Mission Control is active"); }
    return active;
}

// A screen capture uses the mouse to select a region, so raising or focusing
// while one is in progress changes what gets captured. The capture UI is an
// LSUIElement and never becomes frontmost, so stayFocusedBundleIds cannot match
// it, but the screencapture process exists only while a capture is running.
inline bool capture_active() {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0)) { return false; }

    bool active = false;
    size += size / 8; // slack, a process may start while we allocate
    struct kinfo_proc * procs = (struct kinfo_proc *) malloc(size);
    if (procs) {
        if (!sysctl(mib, 4, procs, &size, NULL, 0)) {
            size_t count = size / sizeof(struct kinfo_proc);
            for (size_t i=0;!active && i != count;i++) {
                active = !strcmp(procs[i].kp_proc.p_comm, "screencapture");
            }
        }
        free(procs);
    }
    return active;
}

// The windows that overlap with the given rectangle, front to back
NSArray * topwindows(CGRect rect) {
    NSMutableArray * top_windows = [[NSMutableArray alloc] init];
    NSArray * window_list = (NSArray *) CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID));

    for (NSDictionary * window in window_list) {
        NSDictionary * window_bounds_dict = window[(NSString *) CFBridgingRelease(kCGWindowBounds)];

        if (![window[(__bridge id) kCGWindowLayer] isEqual: @0]) { continue; }

        NSRect window_bounds = NSMakeRect(
            [window_bounds_dict[@"X"] intValue],
            [window_bounds_dict[@"Y"] intValue],
            [window_bounds_dict[@"Width"] intValue],
            [window_bounds_dict[@"Height"] intValue]);

        if (NSIntersectsRect(NSRectFromCGRect(rect), window_bounds)) {
            [top_windows addObject: window];
        }
    }

    return top_windows;
}

AXUIElementRef find_window(NSArray * application_windows, CGWindowID window_id) {
    for (id application_window in application_windows) {
        CGWindowID application_window_id;
        AXUIElementRef application_window_ax =
            (__bridge AXUIElementRef) application_window;
        if (_AXUIElementGetWindow(
            application_window_ax,
            &application_window_id) == kAXErrorSuccess) {
            if (application_window_id == window_id) {
                CFRetain(application_window_ax);
                return application_window_ax;
            }
        }
    }

    return NULL;
}

AXUIElementRef fallback(CGPoint point) {
    if (verbose) { NSLog(@"Fallback"); }
    AXUIElementRef _window = NULL;
    NSDictionary * top_window = [topwindows(CGRectMake(point.x, point.y, 1, 1)) firstObject];
    if (top_window) {
        CFTypeRef _windows_cf = NULL;
        pid_t pid = [top_window[(__bridge id) kCGWindowOwnerPID] intValue];
        AXUIElementRef _window_owner = AXUIElementCreateApplication(pid);
        AXUIElementCopyAttributeValue(_window_owner, kAXWindowsAttribute, &_windows_cf);
        CFRelease(_window_owner);
        if (_windows_cf) {
            NSArray * application_windows = (NSArray *) CFBridgingRelease(_windows_cf);
            CGWindowID top_window_id = [top_window[(__bridge id) kCGWindowNumber] intValue];
            if (top_window_id) { _window = find_window(application_windows, top_window_id); }
        } else {
            pid_t frontmost_pid = [[[NSWorkspace sharedWorkspace]
                frontmostApplication] processIdentifier];
            if (pid != frontmost_pid) { activate(pid); }
        }
    }

    return _window;
}

AXUIElementRef get_raisable_window(AXUIElementRef _element, CGPoint point, int count) {
    AXUIElementRef _window = NULL;
    if (_element) {
        if (count >= STACK_THRESHOLD) {
            if (verbose) {
                NSLog(@"Stack threshold reached");
                pid_t application_pid;
                if (AXUIElementGetPid(_element, &application_pid) == kAXErrorSuccess) {
                    proc_pidpath(application_pid, pathBuffer, sizeof(pathBuffer));
                    NSLog(@"Application path: %s", pathBuffer);
                }
            }
            CFRelease(_element);
        } else {
            CFStringRef _element_role = NULL;
            AXUIElementCopyAttributeValue(_element, kAXRoleAttribute, (CFTypeRef *) &_element_role);
            bool check_attributes = !_element_role;
            if (_element_role) {
                pid_t element_pid;
                if (CFEqual(_element_role, kAXMenuBarRole) &&
                    AXUIElementGetPid(_element, &element_pid) == kAXErrorSuccess &&
                    [[NSRunningApplication runningApplicationWithProcessIdentifier:
                    element_pid].localizedName isEqual: XQuartz]) {
                    // XQuartz reports its menu bar for any point in an X11 window. The
                    // parent is the application, which is handled further below.
                    CFRelease(_element_role);
                    check_attributes = true;
                } else if (CFEqual(_element_role, kAXDockItemRole) ||
                    CFEqual(_element_role, kAXMenuItemRole) ||
                    CFEqual(_element_role, kAXMenuRole) ||
                    CFEqual(_element_role, kAXMenuBarRole) ||
                    CFEqual(_element_role, kAXMenuBarItemRole)) {
                    CFRelease(_element_role);
                    CFRelease(_element);
                } else if (
                    CFEqual(_element_role, kAXWindowRole) ||
                    CFEqual(_element_role, kAXSheetRole) ||
                    CFEqual(_element_role, kAXDrawerRole)) {
                    CFRelease(_element_role);
                    _window = _element;
                } else if (CFEqual(_element_role, kAXApplicationRole)) {
                    CFRelease(_element_role);
                    if (titleEquals(_element, @[XQuartz])) {
                        pid_t application_pid;
                        if (AXUIElementGetPid(_element, &application_pid) == kAXErrorSuccess) {
                            pid_t frontmost_pid = [[[NSWorkspace sharedWorkspace]
                                frontmostApplication] processIdentifier];
                            if (application_pid != frontmost_pid) {
                                // Focus and/or raising is the responsibility of XQuartz.
                                // As such AutoRaise features (delay/warp) do not apply.
                                activate(application_pid);
                            }
                        }
                        CFRelease(_element);
                    } else { check_attributes = true; }
                } else {
                    CFRelease(_element_role);
                    check_attributes = true;
                }
            }

            if (check_attributes) {
                AXUIElementCopyAttributeValue(_element, kAXParentAttribute, (CFTypeRef *) &_window);
                bool no_parent = !_window;
                _window = get_raisable_window(_window, point, ++count);
                if (!_window) {
                    AXUIElementCopyAttributeValue(_element, kAXWindowAttribute, (CFTypeRef *) &_window);
                    if (!_window && no_parent) { _window = fallback(point); }
                }
                CFRelease(_element);
            }
        }
    }

    return _window;
}

AXUIElementRef get_mousewindow(CGPoint point) {
    AXUIElementRef _element = NULL;
    AXError error = AXUIElementCopyElementAtPosition(_accessibility_object, point.x, point.y, &_element);

    AXUIElementRef _window = NULL;
    if (_element) {
        _window = get_raisable_window(_element, point, 0);
    } else if (error == kAXErrorCannotComplete || error == kAXErrorNotImplemented) {
        // fallback, happens for apps that do not support the Accessibility API
        if (verbose) { NSLog(@"Copy element: no accessibility support"); }
        _window = fallback(point);
    } else if (error == kAXErrorIllegalArgument) {
        // fallback, happens for Progressive Web Apps (PWAs)
        if (verbose) { NSLog(@"Copy element: illegal argument"); }
        _window = fallback(point);
    } else if (error == kAXErrorNoValue) {
        // fallback, happens sometimes when switching to another app (with cmd-tab)
        if (verbose) { NSLog(@"Copy element: no value"); }
        _window = fallback(point);
    } else if (error == kAXErrorAttributeUnsupported) {
        // no fallback, happens when hovering into volume/WiFi menubar window
        if (verbose) { NSLog(@"Copy element: attribute unsupported"); }
    } else if (error == kAXErrorFailure) {
        // no fallback, happens when hovering over the menubar itself
        if (verbose) { NSLog(@"Copy element: failure"); }
    } else if (error == kAXErrorAPIDisabled) {
        // No fallback, and reported even when not verbose: every accessibility call
        // fails from here on, so AutoRaise does nothing at all. Rebuilding changes the
        // ad hoc signature, which can leave a stale Accessibility entry behind.
        static bool reported = false;
        if (!reported) {
            reported = true;
            NSLog(@"Accessibility permission is not working, AutoRaise can not do anything. "
                "If you rebuilt AutoRaise, remove it under System Settings > Privacy & "
                "Security > Accessibility and add it again.");
        }
    } else if (verbose) {
        NSLog(@"Copy element: AXError %d", error);
    }

    if (verbose) {
        if (_window) { logWindowTitle(@"Mouse window", _window); }
        else { NSLog(@"No raisable window"); }
    }

    return _window;
}

inline bool windowPosition(AXUIElementRef _window, CGPoint * position) {
    bool found = false;
    AXValueRef _pos = NULL;
    AXUIElementCopyAttributeValue(_window, kAXPositionAttribute, (CFTypeRef *) &_pos);
    if (_pos) {
        found = AXValueGetValue(_pos, kAXValueTypeCGPoint, position);
        CFRelease(_pos);
    }

    return found;
}

inline bool windowSize(AXUIElementRef _window, CGSize * size) {
    bool found = false;
    AXValueRef _size = NULL;
    AXUIElementCopyAttributeValue(_window, kAXSizeAttribute, (CFTypeRef *) &_size);
    if (_size) {
        found = AXValueGetValue(_size, kAXValueTypeCGSize, size);
        CFRelease(_size);
    }

    return found;
}

CGPoint get_mousepoint(AXUIElementRef _window) {
    CGPoint mousepoint = {0, 0};
    CGSize cg_size;
    CGPoint cg_pos;
    if (windowSize(_window, &cg_size) && windowPosition(_window, &cg_pos)) {
        mousepoint.x = cg_pos.x + (cg_size.width * warpX);
        mousepoint.y = cg_pos.y + (cg_size.height * warpY);
    }

    return mousepoint;
}

bool contained_within(AXUIElementRef _window1, AXUIElementRef _window2) {
    bool contained = false;
    CGSize cg_size1;
    CGSize cg_size2;
    CGPoint cg_pos1;
    CGPoint cg_pos2;

    if (windowSize(_window1, &cg_size1) && windowPosition(_window1, &cg_pos1) &&
        windowSize(_window2, &cg_size2) && windowPosition(_window2, &cg_pos2)) {
        contained = cg_pos1.x > cg_pos2.x && cg_pos1.y > cg_pos2.y &&
            cg_pos1.x + cg_size1.width < cg_pos2.x + cg_size2.width &&
            cg_pos1.y + cg_size1.height < cg_pos2.y + cg_size2.height;
    }

    return contained;
}

void findDockApplication() {
    NSArray * _apps = [[NSWorkspace sharedWorkspace] runningApplications];
    for (NSRunningApplication * app in _apps) {
        if ([app.bundleIdentifier isEqual: DockBundleId]) {
            _dock_app = AXUIElementCreateApplication(app.processIdentifier);
            break;
        }
    }

    if (verbose && !_dock_app) { NSLog(@"Dock application isn't running"); }
}

// The accessibility API reports positions from the top left of the main screen with
// y growing downward, NSScreen frames start at their own bottom left with y growing
// upward. This is the top left corner of a screen in accessibility coordinates.
inline CGPoint screen_origin(NSScreen * screen) {
    return CGPointMake(NSMinX(screen.frame),
        NSMaxY(NSScreen.screens[0].frame) - NSMaxY(screen.frame));
}

void findDesktopOrigin() {
    for (NSScreen * screen in [NSScreen screens]) {
        CGPoint origin = screen_origin(screen);
        if (origin.y < desktopOrigin.y) { desktopOrigin.y = origin.y; }
        if (origin.x < desktopOrigin.x) { desktopOrigin.x = origin.x; }
    }

    if (verbose) { NSLog(@"Desktop origin (%f, %f)", desktopOrigin.x, desktopOrigin.y); }
}

inline NSScreen * findScreen(CGPoint point) {
    for (NSScreen * screen in [NSScreen screens]) {
        CGPoint origin = screen_origin(screen);
        NSRect screen_bounds = NSMakeRect(
            origin.x,
            origin.y,
            NSWidth(screen.frame),
            NSHeight(screen.frame)
        );
        if (NSPointInRect(NSPointFromCGPoint(point), screen_bounds)) {
            return screen;
        }
    }
    return NULL;
}

// Take the centre rather than the top left corner: a window straddling two screens
// belongs to the one it is mostly on, not the one its corner happens to land in.
inline NSScreen * findScreenByWindow(AXUIElementRef _window) {
    CGPoint cg_pos;
    CGSize cg_size;
    if (windowPosition(_window, &cg_pos) && windowSize(_window, &cg_size)) {
        return findScreen(CGPointMake(cg_pos.x + cg_size.width / 2,
                                      cg_pos.y + cg_size.height / 2));
    }

    return NULL;
}

// Tiling window managers park windows of inactive workspaces almost fully
// offscreen, leaving only the few pixels macOS insists on. Raising such a sliver
// switches workspace and parks the previous window in its place, which without
// this check makes the two raise each other indefinitely.
#define MIN_VISIBLE 4
inline bool is_offscreen_window(AXUIElementRef _window, CGPoint point) {
    bool offscreen = false;
    NSScreen * screen = findScreen(point);
    CGSize cg_size;
    CGPoint cg_pos;
    if (screen && windowSize(_window, &cg_size) && windowPosition(_window, &cg_pos)) {
        CGPoint origin = screen_origin(screen);
        NSRect visible = NSIntersectionRect(
            NSMakeRect(origin.x, origin.y,
                NSWidth(screen.frame), NSHeight(screen.frame)),
            NSMakeRect(cg_pos.x, cg_pos.y, cg_size.width, cg_size.height));
        offscreen = NSWidth(visible) < MIN_VISIBLE || NSHeight(visible) < MIN_VISIBLE;
    }

    if (verbose && offscreen) { NSLog(@"Offscreen window"); }
    return offscreen;
}

inline bool is_desktop_window(AXUIElementRef _window) {
    CGPoint cg_pos;
    bool desktop_window = windowPosition(_window, &cg_pos) &&
        NSEqualPoints(NSPointFromCGPoint(cg_pos), NSPointFromCGPoint(desktopOrigin));

    if (verbose && desktop_window) { NSLog(@"Desktop window"); }
    return desktop_window;
}

inline bool is_full_screen(AXUIElementRef _window) {
    bool full_screen = false;
    CGPoint cg_pos;
    CGSize cg_size;
    if (windowPosition(_window, &cg_pos)) {
        NSScreen * screen = findScreen(cg_pos);
        if (screen && windowSize(_window, &cg_size)) {
            float menuBarHeight =
                fmax(0, NSMaxY(screen.frame) - NSMaxY(screen.visibleFrame) - 1);
            CGPoint origin = screen_origin(screen);
            full_screen = cg_pos.x == origin.x &&
                          cg_pos.y == origin.y + menuBarHeight &&
                          cg_size.width == NSWidth(screen.frame) &&
                          cg_size.height == NSHeight(screen.frame) - menuBarHeight;
        }
    }

    if (verbose && full_screen) { NSLog(@"Full screen window"); }
    return full_screen;
}

inline bool is_main_window(AXUIElementRef _app, AXUIElementRef _window, bool chrome_app) {
    bool main_window = false;
    CFBooleanRef _result = NULL;
    AXUIElementCopyAttributeValue(_window, kAXMainAttribute, (CFTypeRef *) &_result);
    if (_result) {
        main_window = CFEqual(_result, kCFBooleanTrue);
        if (main_window) {
            CFStringRef _element_sub_role = NULL;
            AXUIElementCopyAttributeValue(_window, kAXSubroleAttribute, (CFTypeRef *) &_element_sub_role);
            if (_element_sub_role) {
                main_window = !CFEqual(_element_sub_role, kAXDialogSubrole);
                if (verbose && !main_window) { NSLog(@"Dialog window"); }
                CFRelease(_element_sub_role);
            }
        }
        CFRelease(_result);
    }

    bool finder_app = titleEquals(_app, @[Finder]);
    main_window = main_window && (chrome_app || finder_app ||
        !titleEquals(_window, @[NoTitle]) ||
        titleEquals(_app, mainWindowAppsWithoutTitle));

    main_window = main_window || (!finder_app && is_full_screen(_window));

    if (verbose && !main_window) { NSLog(@"Not a main window"); }
    return main_window;
}

inline bool is_pwa(NSString * bundleIdentifier) {
    NSArray * components = [bundleIdentifier componentsSeparatedByString: @"."];
    bool pake = components.count == 3 && [components[1] isEqual: Pake];
    // browser channels (canary, beta, dev) insert one component before "app"
    bool pwa = pake || (components.count > 4 && [pwas containsObject: components[2]] &&
        ([components[3] isEqual: @"app"] ||
        (components.count > 5 && [components[4] isEqual: @"app"])));
    if (verbose && pwa) { NSLog(@"PWA: %@", components[2]); }
    return pwa;
}

//-----------------------------------------------notifications----------------------------------------------

void spaceChanged();
bool appActivated();
void onTick();

@interface MDWorkspaceWatcher:NSObject {
    AXObserverRef _focusedWindowObserver;
    AXUIElementRef _observedApplication;
    pid_t _observedPid;
}
- (id)init;
- (void)observeFrontmostApplication;
- (void)stopObservingFocusedWindow;
- (void)focusedWindowChanged:(AXObserverRef)observer;
@end

static void focusedWindowCallback(AXObserverRef observer, AXUIElementRef element,
    CFStringRef notification, void * context) {
    if (CFEqual(notification, kAXFocusedWindowChangedNotification)) {
        [(__bridge MDWorkspaceWatcher *) context focusedWindowChanged: observer];
    }
}

static MDWorkspaceWatcher * workspaceWatcher = NULL;

@implementation MDWorkspaceWatcher
- (id)init {
    if ((self = [super init])) {
        NSNotificationCenter * center =
            [[NSWorkspace sharedWorkspace] notificationCenter];
        [center
            addObserver: self
            selector: @selector(spaceChanged:)
            name: NSWorkspaceActiveSpaceDidChangeNotification
            object: nil];
        if (warpMouse) {
            [center
                addObserver: self
                selector: @selector(appActivated:)
                name: NSWorkspaceDidActivateApplicationNotification
                object: nil];
            if (verbose) { NSLog(@"Registered app activated selector"); }
            [self observeFrontmostApplication];
        }
    }
    return self;
}

- (void)dealloc {
    [self stopObservingFocusedWindow];
    [NSObject cancelPreviousPerformRequestsWithTarget: self];
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver: self];
}

- (void)stopObservingFocusedWindow {
    if (_focusedWindowObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(_focusedWindowObserver), kCFRunLoopCommonModes);
        CFRelease(_focusedWindowObserver);
        _focusedWindowObserver = NULL;
    }
    if (_observedApplication) {
        CFRelease(_observedApplication);
        _observedApplication = NULL;
    }
    _observedPid = 0;
}

- (void)observeFrontmostApplication {
    [NSObject cancelPreviousPerformRequestsWithTarget: self
        selector: @selector(observeFrontmostApplication) object: nil];
    if (!warpMouse || !altTaskSwitcher) {
        [self stopObservingFocusedWindow];
        return;
    }
    pid_t pid = [NSWorkspace sharedWorkspace].frontmostApplication.processIdentifier;
    if (_focusedWindowObserver && _observedPid == pid) { return; }
    [self stopObservingFocusedWindow];
    if (pid <= 0) { return; }

    AXObserverRef observer = NULL;
    AXError error = AXObserverCreate(pid, focusedWindowCallback, &observer);
    AXUIElementRef application = NULL;
    if (error == kAXErrorSuccess) {
        application = AXUIElementCreateApplication(pid);
        error = AXObserverAddNotification(observer, application,
            kAXFocusedWindowChangedNotification, (__bridge void *) self);
    }
    if (error != kAXErrorSuccess) {
        NSLog(@"Unable to observe focused-window changes for pid %d: %d", pid, error);
        if (application) { CFRelease(application); }
        if (observer) { CFRelease(observer); }
        if (error == kAXErrorCannotComplete) {
            [self performSelector: @selector(observeFrontmostApplication) withObject: nil
                afterDelay: MAX(pollMillis, 100)/1000.0];
        }
        return;
    }
    _focusedWindowObserver = observer;
    _observedApplication = application;
    _observedPid = pid;
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer),
        kCFRunLoopCommonModes);
}

- (void)focusedWindowChanged:(AXObserverRef)observer {
    if (!warpMouse || !altTaskSwitcher || observer != _focusedWindowObserver ||
        _observedPid != [NSWorkspace sharedWorkspace].frontmostApplication.processIdentifier) {
        return;
    }
    if (verbose) { NSLog(@"Focused window changed for pid %d", _observedPid); }
    [self appActivated: nil];
}

- (void)spaceChanged:(NSNotification *)notification {
    if (verbose) { NSLog(@"Space changed"); }
    spaceChanged();
}

- (void)appActivated:(NSNotification *)notification {
    [self observeFrontmostApplication];
    if (verbose) { NSLog(@"App activated, waiting %0.3fs", ACTIVATE_DELAY_MS/1000.0); }
    [NSObject cancelPreviousPerformRequestsWithTarget: self selector: @selector(onAppActivated) object: nil];
    [self performSelector: @selector(onAppActivated) withObject: nil afterDelay: ACTIVATE_DELAY_MS/1000.0];
}

- (void)onAppActivated {
    if (appActivated() && cursorScale != oldScale) {
        if (verbose) { NSLog(@"Set cursor scale after %0.3fs", SCALE_DELAY_MS/1000.0); }
        [self performSelector: @selector(onSetCursorScale:)
            withObject: [NSNumber numberWithFloat: cursorScale]
            afterDelay: SCALE_DELAY_MS/1000.0];

        [self performSelector: @selector(onSetCursorScale:)
            withObject: [NSNumber numberWithFloat: oldScale]
            afterDelay: SCALE_DURATION_MS/1000.0];
    }
}

- (void)onSetCursorScale:(NSNumber *)scale {
    if (verbose) { NSLog(@"Set cursor scale: %@", scale); }
    CGSSetCursorScale(CGSMainConnectionID(), scale.floatValue);
}

- (void)onTick:(NSNumber *)timerInterval {
    [self performSelector: @selector(onTick:)
        withObject: timerInterval
        afterDelay: timerInterval.floatValue];
    onTick();
}

#ifdef FOCUS_FIRST
- (void)windowFocused:(AXUIElementRef)_window {
    if (verbose) { NSLog(@"Window focused, waiting %0.3fs", raiseDelayCount*pollMillis/1000.0); }
    [self performSelector: @selector(onWindowFocused:)
        withObject: [NSNumber numberWithUnsignedLong: (uint64_t) _window]
        afterDelay: raiseDelayCount*pollMillis/1000.0];
}

- (void)onWindowFocused:(NSNumber *)_window {
    if (_window.unsignedLongValue == (uint64_t) _lastFocusedWindow) {
        raiseAndActivate(_lastFocusedWindow, lastFocusedWindow_pid);
    } else if (verbose) { NSLog(@"Ignoring window focused event"); }
}
#endif
@end // MDWorkspaceWatcher

//----------------------------------------------configuration-----------------------------------------------

const NSString *kDelay = @"delay";
const NSString *kWarpX = @"warpX";
const NSString *kWarpY = @"warpY";
const NSString *kScale = @"scale";
const NSString *kVerbose = @"verbose";
const NSString *kAltTaskSwitcher = @"altTaskSwitcher";
const NSString *kRequireMouseStop = @"requireMouseStop";
const NSString *kRequireMultipleScreens = @"requireMultipleScreens";
const NSString *kRequireScreenChange = @"requireScreenChange";
const NSString *kWarpOnlyAcrossScreens = @"warpOnlyAcrossScreens";
const NSString *kIgnoreSpaceChanged = @"ignoreSpaceChanged";
const NSString *kStayFocusedBundleIds = @"stayFocusedBundleIds";
const NSString *kInvertDisableKey = @"invertDisableKey";
const NSString *kInvertIgnoreApps = @"invertIgnoreApps";
const NSString *kIgnoreApps = @"ignoreApps";
const NSString *kIgnoreTitles = @"ignoreTitles";
const NSString *kMouseDelta = @"mouseDelta";
const NSString *kPollMillis = @"pollMillis";
const NSString *kDisableKey = @"disableKey";
#ifdef FOCUS_FIRST
const NSString *kFocusDelay = @"focusDelay";
NSArray *parametersDictionary = @[kDelay, kWarpX, kWarpY, kScale, kWarpOnlyAcrossScreens,
    kVerbose, kAltTaskSwitcher, kFocusDelay, kRequireMouseStop, kRequireMultipleScreens, kRequireScreenChange,
    kIgnoreSpaceChanged, kInvertDisableKey, kInvertIgnoreApps, kIgnoreApps, kIgnoreTitles,
    kStayFocusedBundleIds, kDisableKey, kMouseDelta, kPollMillis];
#else
NSArray *parametersDictionary = @[kDelay, kWarpX, kWarpY, kScale, kWarpOnlyAcrossScreens,
    kVerbose, kAltTaskSwitcher, kRequireMouseStop, kRequireMultipleScreens, kRequireScreenChange, kIgnoreSpaceChanged,
    kInvertDisableKey, kInvertIgnoreApps, kIgnoreApps, kIgnoreTitles, kStayFocusedBundleIds,
    kDisableKey, kMouseDelta, kPollMillis];
#endif
NSMutableDictionary *parameters = [[NSMutableDictionary alloc] init];

@interface ConfigClass:NSObject
- (NSString *) getFilePath:(NSString *) filename;
- (void) readConfig:(int) argc;
- (void) readHiddenConfig;
- (void) validateParameters;
@end

@implementation ConfigClass
- (NSString *) getFilePath:(NSString *) filename {
    filename = [NSString stringWithFormat: @"%@/%@", NSHomeDirectory(), filename];
    if (not [[NSFileManager defaultManager] fileExistsAtPath: filename]) { filename = NULL; }
    return filename;
}

- (void) readConfig:(int) argc {
    if (argc > 1) {
        // read NSArgumentDomain
        NSUserDefaults *arguments = [NSUserDefaults standardUserDefaults];

        for (id key in parametersDictionary) {
            id arg = [arguments objectForKey: key];
            if (arg != NULL) { parameters[key] = arg; }
        }
    } else {
        [self readHiddenConfig];
    }
    return;
}

- (void) readHiddenConfig {
    // search for dotfiles
    NSString * hiddenConfigFilePath = [self getFilePath: @".AutoRaise"];
    if (!hiddenConfigFilePath) { hiddenConfigFilePath = [self getFilePath: @".config/AutoRaise/config"]; }

    if (hiddenConfigFilePath) {
        NSError * error;
        NSString * configContent = [[NSString alloc]
            initWithContentsOfFile: hiddenConfigFilePath
            encoding: NSUTF8StringEncoding error: &error];

        NSArray * configLines = [configContent componentsSeparatedByString: @"\n"];
        NSString * trimmedLine, * trimmedKey, * trimmedValue, * noQuotesValue;
        NSArray * components;
        for (NSString * line in configLines) {
            trimmedLine = [line stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
            if (not [trimmedLine hasPrefix: @"#"]) {
                components = [trimmedLine componentsSeparatedByString: @"="];
                if ([components count] == 2) {
                    for (id key in parametersDictionary) {
                       trimmedKey = [components[0] stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
                       trimmedValue = [components[1] stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
                       noQuotesValue = [trimmedValue stringByReplacingOccurrencesOfString: @"\"" withString: @""];
                       if ([trimmedKey isEqual: key]) { parameters[key] = noQuotesValue; }
                    }
                }
            }
        }
    }
    return;
}

- (void) validateParameters {
    // validate and fix wrong/absent parameters
#ifdef FOCUS_FIRST
    if (!parameters[kFocusDelay] && !parameters[kDelay]) {
#else
    if (!parameters[kDelay]) {
#endif
        parameters[kDelay] = @"1";
    }
    if (!parameters[kRequireMouseStop]) { parameters[kRequireMouseStop] = @"true"; }
    if ([parameters[kPollMillis] intValue] < 20) { parameters[kPollMillis] = @"50"; }
    if ([parameters[kMouseDelta] floatValue] < 0) { parameters[kMouseDelta] = @"0"; }
    if ([parameters[kScale] floatValue] < 1) { parameters[kScale] = @"2.0"; }
    if (!parameters[kDisableKey]) { parameters[kDisableKey] = @"control"; }
    warpMouse =
        parameters[kWarpX] && [parameters[kWarpX] floatValue] >= 0 && [parameters[kWarpX] floatValue] <= 1 &&
        parameters[kWarpY] && [parameters[kWarpY] floatValue] >= 0 && [parameters[kWarpY] floatValue] <= 1;
#ifdef ALTERNATIVE_TASK_SWITCHER
    if (!parameters[kAltTaskSwitcher]) { parameters[kAltTaskSwitcher] = @"true"; }
#endif
#ifdef FOCUS_FIRST
    if (![parameters[kDelay] intValue] && !parameters[kFocusDelay]) { parameters[kFocusDelay] = @"1"; }
    if (!parameters[kDelay] && ![parameters[kFocusDelay] intValue]) { parameters[kDelay] = @"1"; }
#endif
    return;
}
@end // ConfigClass

//------------------------------------------where it all happens--------------------------------------------

#ifdef FOCUS_FIRST
// When a space becomes the current one, macOS raises the window that had the focus on
// it. A window that was focused without being raised then ends up in front of the
// windows it was behind. At the time the space change is reported the windows are
// still stacked as they were, so the ones in front of it are raised again and the
// focus is given back afterwards.
void restoreWindowStack() {
    AXUIElementRef _focusedWindow = NULL;
    pid_t focusedWindow_pid = [[[NSWorkspace sharedWorkspace] frontmostApplication] processIdentifier];
    AXUIElementRef _frontmostApp = AXUIElementCreateApplication(focusedWindow_pid);
    AXUIElementCopyAttributeValue(_frontmostApp,
        kAXFocusedWindowAttribute, (CFTypeRef *) &_focusedWindow);
    CFRelease(_frontmostApp);
    if (!_focusedWindow) { return; }

    CGSize cg_size;
    CGPoint cg_pos;
    NSArray * top_windows = NULL;
    CGWindowID focusedWindow_id = kCGNullWindowID;
    _AXUIElementGetWindow(_focusedWindow, &focusedWindow_id);
    if (windowSize(_focusedWindow, &cg_size) && windowPosition(_focusedWindow, &cg_pos)) {
        top_windows = topwindows(CGRectMake(cg_pos.x, cg_pos.y, cg_size.width, cg_size.height));
    }
    CFRelease(_focusedWindow);

    // the number of windows in front of the focused window
    NSUInteger count = [top_windows indexOfObjectPassingTest:
        ^BOOL(NSDictionary * window, NSUInteger index, BOOL * stop) {
        return [window[(__bridge id) kCGWindowNumber] unsignedIntValue] == focusedWindow_id; }];
    if (!count || count == NSNotFound) { return; }

    // Raise them back to front, so the last one raised is the one that was on top. An
    // activation that is followed too quickly by the next one is dropped, so they are
    // spaced out.
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary * window = top_windows[count - 1 - i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, i * REFOCUS_DELAY_MS * NSEC_PER_MSEC),
            dispatch_get_main_queue(), ^{
            CFTypeRef _windows_cf = NULL;
            pid_t pid = [window[(__bridge id) kCGWindowOwnerPID] intValue];
            AXUIElementRef _window_owner = AXUIElementCreateApplication(pid);
            AXUIElementCopyAttributeValue(_window_owner, kAXWindowsAttribute, &_windows_cf);
            CFRelease(_window_owner);
            AXUIElementRef _window = find_window((NSArray *) CFBridgingRelease(_windows_cf),
                [window[(__bridge id) kCGWindowNumber] intValue]);
            if (_window) {
                if (verbose) { logWindowTitle(@"Restoring window", _window); }
                raiseAndActivate(_window, pid);
                CFRelease(_window);
            }
        });
    }

    pid_t topWindow_pid = [top_windows[0][(__bridge id) kCGWindowOwnerPID] intValue];
    CGWindowID topWindow_id = [top_windows[0][(__bridge id) kCGWindowNumber] intValue];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, count * REFOCUS_DELAY_MS * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{
        ProcessSerialNumber focusedWindow_psn;
        ProcessSerialNumber topWindow_psn;
        if (!GetProcessForPID(focusedWindow_pid, &focusedWindow_psn) &&
            !GetProcessForPID(topWindow_pid, &topWindow_psn)) {
            window_manager_focus_window_without_raise(&focusedWindow_psn,
                focusedWindow_id, &topWindow_psn, topWindow_id);
        }
    });
}
#endif

void spaceChanged() {
    spaceHasChanged = true;
    oldPoint.x = oldPoint.y = 0;
#ifdef FOCUS_FIRST
    // delayCount && !raiseDelayCount -> focus only (no raise)
    if (delayCount && !raiseDelayCount) { restoreWindowStack(); }
#endif
}

bool appActivated() {
    if (verbose) { NSLog(@"App activated"); }
    if (!altTaskSwitcher) {
        if (!activated_by_task_switcher) { return false; }
        activated_by_task_switcher = false;
    }
    appWasActivated = true;

    NSRunningApplication *frontmostApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t frontmost_pid = frontmostApp.processIdentifier;

    AXUIElementRef _activatedWindow = NULL;
    AXUIElementRef _frontmostApp = AXUIElementCreateApplication(frontmost_pid);
    if (altTaskSwitcher) {
        AXUIElementCopyAttributeValue(_frontmostApp,
            kAXFocusedWindowAttribute, (CFTypeRef *) &_activatedWindow);
        if (!_activatedWindow) {
            AXUIElementCopyAttributeValue(_frontmostApp,
                kAXMainWindowAttribute, (CFTypeRef *) &_activatedWindow);
        }
    } else {
        AXUIElementCopyAttributeValue(_frontmostApp,
            kAXMainWindowAttribute, (CFTypeRef *) &_activatedWindow);
        if (!_activatedWindow) {
            if (verbose) { NSLog(@"No main window, trying focused window"); }
            AXUIElementCopyAttributeValue(_frontmostApp,
                kAXFocusedWindowAttribute, (CFTypeRef *) &_activatedWindow);
        }
    }
    CFRelease(_frontmostApp);

    if (verbose) { NSLog(@"BundleIdentifier: %@", frontmostApp.bundleIdentifier); }
    bool finder_app = [frontmostApp.bundleIdentifier isEqual: FinderBundleId];
    if (finder_app) {
        if (_activatedWindow) {
            if (is_desktop_window(_activatedWindow)) {
                CFRelease(_activatedWindow);
                _activatedWindow = _previousFinderWindow;
            } else {
                if (_previousFinderWindow) { CFRelease(_previousFinderWindow); }
                _previousFinderWindow = _activatedWindow;
            }
        } else { _activatedWindow = _previousFinderWindow; }
    }

    if (altTaskSwitcher) {
        CGEventRef _event = CGEventCreate(NULL);
        CGPoint mousePoint = CGEventGetLocation(_event);
        if (_event) { CFRelease(_event); }

        bool ignoreActivated = false;
        // TODO: is the uncorrected mousePoint good enough?
        AXUIElementRef _mouseWindow = get_mousewindow(mousePoint);
        if (_mouseWindow) {
            if (!activated_by_task_switcher) {
                // Checking for mouse movement reduces the problem of the mouse being warped
                // when changing spaces and simultaneously moving the mouse to another screen
                ignoreActivated = fabs(mousePoint.x-oldPoint.x) > 0;
                ignoreActivated = ignoreActivated || fabs(mousePoint.y-oldPoint.y) > 0;
                // Check if the mouse is already hovering above the frontmost app. If
                // for example we only change spaces, we don't want the mouse to warp
                pid_t mouseWindow_pid;
                if (AXUIElementGetPid(_mouseWindow, &mouseWindow_pid) == kAXErrorSuccess &&
                    mouseWindow_pid == frontmost_pid) {
                    CGWindowID activatedWindow_id = kCGNullWindowID;
                    CGWindowID mouseWindow_id = kCGNullWindowID;
                    ignoreActivated = ignoreActivated ||
                        (_activatedWindow &&
                        _AXUIElementGetWindow(_activatedWindow, &activatedWindow_id) == kAXErrorSuccess &&
                        _AXUIElementGetWindow(_mouseWindow, &mouseWindow_id) == kAXErrorSuccess &&
                        activatedWindow_id != kCGNullWindowID && activatedWindow_id == mouseWindow_id);
                }
            }
            CFRelease(_mouseWindow);
        } else { // dock or top menu
            // Comment the line below if clicking the dock icons should also
            // warp the mouse. Note this may introduce some unexpected warps
            ignoreActivated = true;
        }

        activated_by_task_switcher = false; // used in the previous code block

        if (ignoreActivated) {
            if (verbose) { NSLog(@"Ignoring app activated"); }
            if (!finder_app && _activatedWindow) { CFRelease(_activatedWindow); }
            return false;
        }
    }

    // The caller enlarges the cursor. That still happens when there was no window to
    // warp to, so you can find the pointer after a switch that did not move it, but
    // not when the warp was skipped on purpose: nothing moved and nothing is lost.
    bool scaleCursor = true;
    if (_activatedWindow) {
        bool sameScreen = false;
        if (warpOnlyAcrossScreens) {
            CGEventRef _event = CGEventCreate(NULL);
            CGPoint mousePoint = CGEventGetLocation(_event);
            if (_event) { CFRelease(_event); }
            sameScreen = findScreen(mousePoint) == findScreenByWindow(_activatedWindow);
        }

        if (sameScreen) {
            if (verbose) { NSLog(@"Not warping within the same screen"); }
            scaleCursor = false;
        } else {
            if (verbose) { NSLog(@"Warp mouse"); logWindowTitle(@"Warp target", _activatedWindow); }
            CGWarpMouseCursorPosition(get_mousepoint(_activatedWindow));
        }
        if (!finder_app) { CFRelease(_activatedWindow); }
    }

    return scaleCursor;
}

void AXCallback(AXObserverRef observer, AXUIElementRef _element, CFStringRef notification, void * destroyedMouseWindow_id) {
    if (CFEqual(notification, kAXUIElementDestroyedNotification)) {
        lastDestroyedMouseWindow_id = (uint64_t) destroyedMouseWindow_id;
    }
}

void onTick() {
    // determine if mouseMoved
    CGEventRef _event = CGEventCreate(NULL);
    CGPoint mousePoint = CGEventGetLocation(_event);
    if (_event) { CFRelease(_event); }

    float mouse_x_diff = mousePoint.x-oldPoint.x;
    float mouse_y_diff = mousePoint.y-oldPoint.y;
    oldPoint = mousePoint;

    bool mouseMoved = fabs(mouse_x_diff) > mouseDelta;
    mouseMoved = mouseMoved || fabs(mouse_y_diff) > mouseDelta;
    bool mouseStopped = !mouseMoved;
    mouseMoved = mouseMoved || propagateMouseMoved;
    propagateMouseMoved = false;

#ifdef FOCUS_FIRST
    // !delayCount && !raiseDelayCount -> warp only (no focus, no raise)
    if (altTaskSwitcher && !delayCount && !raiseDelayCount) { return; }
    bool focus_first = delayCount && raiseDelayCount != 1;
#else
    // !delayCount -> warp only (no raise)
    if (altTaskSwitcher && !delayCount) { return; }
#endif

    // delayTicks = 0 -> delay disabled
    // delayTicks = 1 -> delay finished
    // delayTicks = n -> delay started
    if (delayTicks > 1) { delayTicks--; }

    if (@available(macOS 12.00, *)) {
        // the correction should be applied before we return
        // under certain conditions in the code after it. This
        // ensures oldCorrectedPoint always has a recent value.
        if (mouseMoved) {
            NSScreen * screen = findScreen(mousePoint);
            if (verbose) {
                // a screen keeps its display id across a reconfiguration, its NSScreen
                // does not necessarily keep its address
                static CGDirectDisplayID loggedDisplay = kCGNullDirectDisplay;
                CGDirectDisplayID display = screen ? [screen.deviceDescription[
                    @"NSScreenNumber"] unsignedIntValue] : kCGNullDirectDisplay;
                if (display != loggedDisplay) {
                    loggedDisplay = display;
                    if (screen) {
                        CGPoint origin = screen_origin(screen);
                        NSLog(@"Mouse screen: %@, origin (%.0f, %.0f), mouse (%.1f, %.1f)",
                            screen.localizedName, origin.x, origin.y, mousePoint.x, mousePoint.y);
                    } else {
                        NSLog(@"Mouse screen: none, mouse (%.1f, %.1f)", mousePoint.x, mousePoint.y);
                    }
                }
            }
            mousePoint.x += mouse_x_diff > 0 ? WINDOW_CORRECTION : -WINDOW_CORRECTION;
            mousePoint.y += mouse_y_diff > 0 ? WINDOW_CORRECTION : -WINDOW_CORRECTION;
            if (screen) {
                CGPoint origin = screen_origin(screen);

                if (oldPoint.x > origin.x + NSWidth(screen.frame) - WINDOW_CORRECTION) {
                    if (verbose) { NSLog(@"Screen edge correction"); }
                    mousePoint.x = origin.x + NSWidth(screen.frame) - SCREEN_EDGE_CORRECTION;
                } else if (oldPoint.x < origin.x + WINDOW_CORRECTION - 1) {
                    if (verbose) { NSLog(@"Screen edge correction"); }
                    mousePoint.x = origin.x + SCREEN_EDGE_CORRECTION;
                }

                if (oldPoint.y > origin.y + NSHeight(screen.frame) - WINDOW_CORRECTION) {
                    if (verbose) { NSLog(@"Screen edge correction"); }
                    mousePoint.y = origin.y + NSHeight(screen.frame) - SCREEN_EDGE_CORRECTION;
                } else {
                    float menuBarHeight = fmax(0, NSMaxY(screen.frame) - NSMaxY(screen.visibleFrame) - 1);
                    if (mousePoint.y < origin.y + menuBarHeight + MENUBAR_CORRECTION) {
                        if (verbose) { NSLog(@"Menu bar correction"); }
                        mousePoint.y = origin.y;
                    }
                }
            }
            oldCorrectedPoint = mousePoint;
        } else {
            mousePoint = oldCorrectedPoint;
        }
    }

    if (ignoreTimes) {
        ignoreTimes--;
        return;
    } else if (appWasActivated) {
        appWasActivated = false;
        return;
    } else if (spaceHasChanged) {
        // spaceHasChanged has priority
        // over waiting for the delay
        if (mouseMoved) { return; }
        else if (!ignoreSpaceChanged) {
            raiseTimes = 3;
            delayTicks = 0;
        }
        spaceHasChanged = false;
    } else if (requireMouseStop && !mouseStopped && mouseMoved) {
        delayTicks = 0;
        // propagate the mouseMoved event
        // to restart the delay if needed
        propagateMouseMoved = true;
        return;
    }

    // mouseMoved: we have to decide if the window needs raising
    // delayTicks: count down as long as the mouse doesn't move
    // raiseTimes: the window needs raising a couple of times.
    if (mouseMoved || delayTicks || raiseTimes) {
        // don't raise for as long as something is being dragged (resizing a window for instance)
        bool abort = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
            CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight) ||
            dock_active() || mc_active() ||
            (requireMultipleScreens && NSScreen.screens.count < 2);

        if (!abort && disableKey) {
            CGEventRef _keyDownEvent = CGEventCreateKeyboardEvent(NULL, 0, true);
            CGEventFlags flags = CGEventGetFlags(_keyDownEvent);
            if (_keyDownEvent) { CFRelease(_keyDownEvent); }
            abort = (flags & disableKey) == disableKey;
            abort = abort != invertDisableKey;
        }

        NSRunningApplication *frontmostApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
        abort = abort || [stayFocusedBundleIds containsObject: frontmostApp.bundleIdentifier];

        if (abort) {
            if (verbose) { NSLog(@"Abort focus/raise"); }
            raiseTimes = 0;
            delayTicks = 0;
            return;
        }

        AXUIElementRef _mouseWindow = get_mousewindow(mousePoint);
        if (_mouseWindow) {
            pid_t mouseWindow_pid;
            if (AXUIElementGetPid(_mouseWindow, &mouseWindow_pid) == kAXErrorSuccess) {
                CGWindowID mouseWindow_id;
                _AXUIElementGetWindow(_mouseWindow, &mouseWindow_id);
                bool mouseWindowPresent = mouseWindow_id != lastDestroyedMouseWindow_id;
                if (mouseWindowPresent) {
                    static CGWindowID previous_id = kCGNullWindowID;
                    if (mouseWindow_id != previous_id) {
                        previous_id = mouseWindow_id;

                        lastDestroyedMouseWindow_id = kCGNullWindowID;
                        raiseTimes = 0;
                        delayTicks = 0;

                        if (axObserver) {
                            CFRelease(axObserver);
                            axObserver = NULL;
                        }

                        AXObserverCreate(
                            mouseWindow_pid,
                            AXCallback,
                            &axObserver
                        );

                        AXObserverAddNotification(
                            axObserver,
                            _mouseWindow,
                            kAXUIElementDestroyedNotification,
                            (void *) ((uint64_t) mouseWindow_id)
                        );

                        CFRunLoopAddSource(
                            CFRunLoopGetCurrent(),
                            AXObserverGetRunLoopSource(axObserver),
                            kCFRunLoopCommonModes
                        );
                    }
                } else if (verbose) { NSLog(@"Mouse window not present"); }

#ifdef FOCUS_FIRST
                bool workaround_for_apps_raising_on_focus = false;
#endif
                bool needs_raise = !invertIgnoreApps && mouseWindowPresent;
                AXUIElementRef _mouseWindowApp = AXUIElementCreateApplication(mouseWindow_pid);
                if (needs_raise && titleEquals(_mouseWindow, @[NoTitle, Untitled])) {
                    needs_raise = is_main_window(_mouseWindowApp, _mouseWindow, is_pwa(
                        [NSRunningApplication runningApplicationWithProcessIdentifier:
                        mouseWindow_pid].bundleIdentifier));
                    if (verbose && !needs_raise) { NSLog(@"Excluding window"); }
                } else if (needs_raise &&
                    titleEquals(_mouseWindow, @[BartenderBar, Zim, AppStoreSearchResults], ignoreTitles)) {
                    needs_raise = false;
                    if (verbose) { NSLog(@"Excluding window"); }
                } else if (mouseWindowPresent) {
                    if (titleEquals(_mouseWindowApp, ignoreApps)) {
                        needs_raise = invertIgnoreApps;
                        if (verbose) {
                            if (invertIgnoreApps) {
                                NSLog(@"Including app");
                            } else {
                                NSLog(@"Excluding app");
                            }
                        }
                    }
#ifdef FOCUS_FIRST
                    workaround_for_apps_raising_on_focus = titleEquals(_mouseWindowApp, AppsRaisingOnFocus);
#endif
                }
                CFRelease(_mouseWindowApp);
                if (needs_raise && is_offscreen_window(_mouseWindow, mousePoint)) {
                    needs_raise = false;
                    if (verbose) { NSLog(@"Excluding offscreen window"); }
                }
                CGWindowID focusedWindow_id;
#ifdef FOCUS_FIRST
                ProcessSerialNumber mouseWindow_psn;
                ProcessSerialNumber focusedWindow_psn;
                ProcessSerialNumber * _focusedWindow_psn = NULL;
#endif
                bool needs_raise_and_not_contained_within = false;
                if (needs_raise) {
                    pid_t frontmost_pid = frontmostApp.processIdentifier;
                    AXUIElementRef _frontmostApp = AXUIElementCreateApplication(frontmost_pid);
                    AXUIElementRef _focusedWindow = NULL;
                    AXUIElementCopyAttributeValue(
                        _frontmostApp,
                        kAXFocusedWindowAttribute,
                        (CFTypeRef *) &_focusedWindow);
                    if (_focusedWindow) {
                        if (verbose) { logWindowTitle(@"Focused window", _focusedWindow); }
                        _AXUIElementGetWindow(_focusedWindow, &focusedWindow_id);
                        needs_raise = mouseWindow_id != focusedWindow_id;
                        if (needs_raise && requireScreenChange &&
                            findScreenByWindow(_focusedWindow) == findScreen(mousePoint)) {
                            needs_raise = false;
                            if (verbose) { NSLog(@"Excluding same screen"); }
                        }
                        needs_raise_and_not_contained_within = needs_raise &&
                            !contained_within(_focusedWindow, _mouseWindow);
#ifdef FOCUS_FIRST
                        if (!focus_first) {
#endif
                            needs_raise = needs_raise_and_not_contained_within;
#ifdef FOCUS_FIRST
                        } else {
                            needs_raise = needs_raise && is_main_window(_frontmostApp, _focusedWindow,
                                is_pwa(frontmostApp.bundleIdentifier)) && ((mouseWindow_pid != frontmost_pid &&
                                !workaround_for_apps_raising_on_focus) || needs_raise_and_not_contained_within);
                            if (needs_raise) {
                                OSStatus error = GetProcessForPID(frontmost_pid, &focusedWindow_psn);
                                if (!error) { _focusedWindow_psn = &focusedWindow_psn; }
                            }
                        }
#endif
                        CFRelease(_focusedWindow);
                    } else {
                        if (verbose) { NSLog(@"No focused window"); }
                        AXUIElementRef _activatedWindow = NULL;
                        AXUIElementCopyAttributeValue(_frontmostApp,
                            kAXMainWindowAttribute, (CFTypeRef *) &_activatedWindow);
                        if (_activatedWindow) {
                          needs_raise = false;
                          CFRelease(_activatedWindow);
                        }
                    }
                    CFRelease(_frontmostApp);
                }

                if (needs_raise && capture_active()) {
                    needs_raise = false;
                    if (verbose) { NSLog(@"Excluding screen capture"); }
                }

                if (needs_raise) {
                    if (!delayTicks) {
                        // start the delay
                        delayTicks = delayCount;
                    }
                    if (raiseTimes || delayTicks == 1) {
                        delayTicks = 0; // disable delay

                        if (raiseTimes) { raiseTimes--; }
                        else { raiseTimes = 3; }
#ifdef FOCUS_FIRST
                        if (focus_first) {
                            OSStatus error = GetProcessForPID(mouseWindow_pid, &mouseWindow_psn);
                            if (!error) {
                                bool floating_window = false;
                                CFStringRef _element_sub_role = NULL;
                                AXUIElementCopyAttributeValue(
                                    _mouseWindow,
                                    kAXSubroleAttribute,
                                    (CFTypeRef *) &_element_sub_role);
                                if (_element_sub_role) {
                                    floating_window =
                                        CFEqual(_element_sub_role, kAXFloatingWindowSubrole) ||
                                        CFEqual(_element_sub_role, kAXSystemFloatingWindowSubrole) ||
                                        CFEqual(_element_sub_role, kAXUnknownSubrole);
                                    CFRelease(_element_sub_role);
                                }
                                if (!floating_window) {
                                    if (!workaround_for_apps_raising_on_focus || raiseDelayCount == 0) {
                                        // TODO: method below seems unable to focus floating windows
                                        window_manager_focus_window_without_raise(&mouseWindow_psn,
                                            mouseWindow_id, _focusedWindow_psn, focusedWindow_id);
                                    }
                                } else if (verbose) { NSLog(@"Unable to focus floating window"); }
                                if (_lastFocusedWindow) { CFRelease(_lastFocusedWindow); }
                                _lastFocusedWindow = _mouseWindow;
                                lastFocusedWindow_pid = mouseWindow_pid;
                                if (raiseDelayCount && needs_raise_and_not_contained_within) {
                                    [workspaceWatcher windowFocused: _lastFocusedWindow];
                                }
                            }
                        } else {
#endif
                        raiseAndActivate(_mouseWindow, mouseWindow_pid);
#ifdef FOCUS_FIRST
                        }
#endif
                    }
                } else {
                    raiseTimes = 0;
                    delayTicks = 0;
                }
            }
#ifdef FOCUS_FIRST
            if (_mouseWindow != _lastFocusedWindow) {
#endif
                CFRelease(_mouseWindow);
#ifdef FOCUS_FIRST
            }
#endif
        }
    }
}

CGEventRef eventTapHandler(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *userInfo) {
    CGEventFlags flags = CGEventGetFlags(event);
    bool commandPressed = (flags & TASK_SWITCHER_MODIFIER_KEY) == TASK_SWITCHER_MODIFIER_KEY;

    static bool commandTabPressed = false;
    if (!commandPressed && commandTabPressed) {
        commandTabPressed = false;
        activated_by_task_switcher = true;
        ignoreTimes = 3;
    }

    static bool commandGravePressed = false;
    if (!commandPressed && commandGravePressed) {
        commandGravePressed = false;
        activated_by_task_switcher = true;
        ignoreTimes = 3;
        [workspaceWatcher onAppActivated];
    }

    if (type == kCGEventKeyDown) {
        CGKeyCode keycode = (CGKeyCode) CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (keycode == kVK_Tab) {
            commandTabPressed = commandTabPressed || commandPressed;
        } else if (warpMouse && keycode == kVK_ANSI_Grave) {
            commandGravePressed = commandGravePressed || commandPressed;
        }
    } else if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (verbose) { NSLog(@"Got event tap disabled event, re-enabling..."); }
        CGEventTapEnable(eventTap, true);
    }

    return event;
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        ConfigClass * config = [[ConfigClass alloc] init];
        [config readConfig: argc];
        [config validateParameters];

        delayCount         = [parameters[kDelay] intValue];
        warpX              = [parameters[kWarpX] floatValue];
        warpY              = [parameters[kWarpY] floatValue];
        cursorScale        = [parameters[kScale] floatValue];
        verbose            = [parameters[kVerbose] boolValue];
        altTaskSwitcher    = [parameters[kAltTaskSwitcher] boolValue];
        mouseDelta         = [parameters[kMouseDelta] floatValue];
        pollMillis         = [parameters[kPollMillis] intValue];
        requireMouseStop   = [parameters[kRequireMouseStop] boolValue];
        requireMultipleScreens = [parameters[kRequireMultipleScreens] boolValue];
        requireScreenChange = [parameters[kRequireScreenChange] boolValue];
        warpOnlyAcrossScreens = [parameters[kWarpOnlyAcrossScreens] boolValue];
        ignoreSpaceChanged = [parameters[kIgnoreSpaceChanged] boolValue];
        invertIgnoreApps   = [parameters[kInvertIgnoreApps] boolValue];
        invertDisableKey   = [parameters[kInvertDisableKey] boolValue];

        printf("\nv%s by sbmpost(c) 2026, usage:\n\nAutoRaise\n", AUTORAISE_VERSION);
        printf("  -pollMillis <20, 30, 40, 50, ...>\n");
        printf("  -delay <0=no-raise, 1=no-delay, 2=%dms, 3=%dms, ...>\n", pollMillis, pollMillis*2);
#ifdef FOCUS_FIRST
        printf("  -focusDelay <0=no-focus, 1=no-delay, 2=%dms, 3=%dms, ...>\n", pollMillis, pollMillis*2);
#endif
        printf("  -warpX <0.5> -warpY <0.5> -scale <2.0>\n");
        printf("  -warpOnlyAcrossScreens <true|false>\n");
        printf("  -altTaskSwitcher <true|false>\n");
        printf("  -requireMouseStop <true|false>\n");
        printf("  -requireMultipleScreens <true|false>\n");
        printf("  -requireScreenChange <true|false>\n");
        printf("  -ignoreSpaceChanged <true|false>\n");
        printf("  -invertDisableKey <true|false>\n");
        printf("  -invertIgnoreApps <true|false>\n");
        printf("  -ignoreApps \"<App1,App2,...>\"\n");
        printf("  -ignoreTitles \"<Regex1,Regex2,...>\"\n");
        printf("  -stayFocusedBundleIds \"<Id1,Id2,...>\"\n");
        printf("  -disableKey <control|option|disabled>\n");
        printf("  -mouseDelta <0.1>\n");
        printf("  -verbose <true|false>\n\n");

        printf("Started with:\n");
        printf("  * pollMillis: %dms\n", pollMillis);
        if (delayCount) {
            printf("  * delay: %dms\n", (delayCount-1)*pollMillis);
        } else {
            printf("  * delay: disabled\n");
        }
#ifdef FOCUS_FIRST
        if ([parameters[kFocusDelay] intValue]) {
            raiseDelayCount = delayCount;
            delayCount = [parameters[kFocusDelay] intValue];
            printf("  * focusDelay: %dms\n", (delayCount-1)*pollMillis);
        } else {
            raiseDelayCount = 1;
            printf("  * focusDelay: disabled\n");
        }
#endif

        if (warpMouse) {
            printf("  * warpX: %.1f, warpY: %.1f, scale: %.1f\n", warpX, warpY, cursorScale);
            printf("  * altTaskSwitcher: %s\n", altTaskSwitcher ? "true" : "false");
            printf("  * warpOnlyAcrossScreens: %s\n", warpOnlyAcrossScreens ? "true" : "false");
        }

        printf("  * requireMouseStop: %s\n", requireMouseStop ? "true" : "false");
        printf("  * requireMultipleScreens: %s\n", requireMultipleScreens ? "true" : "false");
        printf("  * requireScreenChange: %s\n", requireScreenChange ? "true" : "false");
        printf("  * ignoreSpaceChanged: %s\n", ignoreSpaceChanged ? "true" : "false");
        printf("  * invertDisableKey: %s\n", invertDisableKey ? "true" : "false");
        printf("  * invertIgnoreApps: %s\n", invertIgnoreApps ? "true" : "false");

        NSMutableArray * ignoreA;
        if (parameters[kIgnoreApps]) {
            ignoreA = [[NSMutableArray alloc] initWithArray:
                [parameters[kIgnoreApps] componentsSeparatedByString:@","]];
        } else { ignoreA = [[NSMutableArray alloc] init]; }

        for (id ignoreApp in ignoreA) {
            printf("  * ignoreApp: %s\n", [ignoreApp UTF8String]);
        }
        [ignoreA addObject: AssistiveControl];
        ignoreApps = [ignoreA copy];

        NSMutableArray * ignoreT;
        if (parameters[kIgnoreTitles]) {
            ignoreT = [[NSMutableArray alloc] initWithArray:
                [parameters[kIgnoreTitles] componentsSeparatedByString: @","]];
        } else { ignoreT = [[NSMutableArray alloc] init]; }

        for (id ignoreTitle in ignoreT) {
            printf("  * ignoreTitle: %s\n", [ignoreTitle UTF8String]);
        }
        ignoreTitles = [ignoreT copy];

        NSMutableArray * stayFocused;
        if (parameters[kStayFocusedBundleIds]) {
            stayFocused = [[NSMutableArray alloc] initWithArray:
                [parameters[kStayFocusedBundleIds] componentsSeparatedByString: @","]];
        } else { stayFocused = [[NSMutableArray alloc] init]; }

        for (id stayFocusedBundleId in stayFocused) {
            printf("  * stayFocusedBundleId: %s\n", [stayFocusedBundleId UTF8String]);
        }
        stayFocusedBundleIds = [stayFocused copy];

        if ([parameters[kDisableKey] isEqualToString: @"control"]) {
            printf("  * disableKey: control\n");
            disableKey = kCGEventFlagMaskControl;
        } else if ([parameters[kDisableKey] isEqualToString: @"option"]) {
            printf("  * disableKey: option\n");
            disableKey = kCGEventFlagMaskAlternate;
        } else { printf("  * disableKey: disabled\n"); }

        if (mouseDelta) { printf("  * mouseDelta: %.1f\n", mouseDelta); }

        printf("  * verbose: %s\n", verbose ? "true" : "false");
#if defined OLD_ACTIVATION_METHOD or defined FOCUS_FIRST or defined ALTERNATIVE_TASK_SWITCHER
        printf("\nCompiled with:\n");
#ifdef OLD_ACTIVATION_METHOD
        printf("  * OLD_ACTIVATION_METHOD\n");
#endif
#ifdef FOCUS_FIRST
        printf("  * EXPERIMENTAL_FOCUS_FIRST\n");
#endif
#ifdef ALTERNATIVE_TASK_SWITCHER
        printf("  * ALTERNATIVE_TASK_SWITCHER\n");
#endif
#endif
        printf("\n");

        NSDictionary * options = @{(id) CFBridgingRelease(kAXTrustedCheckOptionPrompt): @YES};
        bool trusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) options);
        if (verbose) { NSLog(@"AXIsProcessTrusted: %s", trusted ? "YES" : "NO"); }

        CGSGetCursorScale(CGSMainConnectionID(), &oldScale);
        if (verbose) { NSLog(@"System cursor scale: %f", oldScale); }

        CFRunLoopSourceRef runLoopSource = NULL;
        eventTap = CGEventTapCreate(
            kCGSessionEventTap,
            kCGHeadInsertEventTap,
            kCGEventTapOptionListenOnly,
            CGEventMaskBit(kCGEventKeyDown) |
            CGEventMaskBit(kCGEventFlagsChanged),
            eventTapHandler,
            NULL
        );
        if (eventTap) {
            runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0);
            if (runLoopSource) {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, kCFRunLoopCommonModes);
                CGEventTapEnable(eventTap, true);
            }
        }
        if (verbose) { NSLog(@"Got run loop source: %s", runLoopSource ? "YES" : "NO"); }

        workspaceWatcher = [[MDWorkspaceWatcher alloc] init];
#ifdef FOCUS_FIRST
        if (altTaskSwitcher || raiseDelayCount || delayCount) {
#else
        if (altTaskSwitcher || delayCount) {
#endif
            [workspaceWatcher onTick: [NSNumber numberWithFloat: pollMillis/1000.0]];
        }

        findDockApplication();
        findDesktopOrigin();
        [[NSApplication sharedApplication] run];
    }
    return 0;
}
