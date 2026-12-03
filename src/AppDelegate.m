#import "AppDelegate.h"
#import "CaptureController.h"
#import "Devices.h"
#import "SystemLogStreamer.h"
#import "USBMonitor.h"
#include <math.h>

static const NSUInteger kMaxLogPanelLines = 5000;
static const NSUInteger kLogPanelTrimTo = 4000;     // trim in big chunks: each trim relayouts
static const NSUInteger kMaxLogPanelLineChars = 2000; // longer lines are truncated in the panel only (file/stderr keep them)
static const double kShutdownTimeout = 4.0;

#pragma mark - Level meter

@interface SCLevelMeterView : NSView
- (void)setRMS:(double)rmsDB peak:(double)peakDB;
@end

@implementation SCLevelMeterView {
    double _rms, _peakHold, _peakHoldTime;
}
- (instancetype)initWithFrame:(NSRect)r {
    if ((self = [super initWithFrame:r])) { _rms = _peakHold = -INFINITY; }
    return self;
}
- (NSSize)intrinsicContentSize { return NSMakeSize(160, 12); }
static double SCMeterNorm(double db) { return isfinite(db) ? fmax(0, fmin(1, (db + 60.0) / 60.0)) : 0; }
- (void)setRMS:(double)rmsDB peak:(double)peakDB {
    double now = SCNow();
    _rms = rmsDB;
    if (peakDB >= _peakHold || now - _peakHoldTime > 1.5) { _peakHold = peakDB; _peakHoldTime = now; }
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    [[NSColor colorWithWhite:0.15 alpha:1] setFill];
    NSRectFill(b);
    double v = SCMeterNorm(_rms);
    NSColor *c = _rms > -6 ? NSColor.systemRedColor : (_rms > -18 ? NSColor.systemYellowColor : NSColor.systemGreenColor);
    [c setFill];
    NSRectFill(NSMakeRect(0, 0, b.size.width * v, b.size.height));
    if (isfinite(_peakHold)) {
        [NSColor.whiteColor setFill];
        NSRectFill(NSMakeRect(fmax(0, b.size.width * SCMeterNorm(_peakHold) - 2), 0, 2, b.size.height));
    }
}
@end

#pragma mark - Video view

/// Black view hosting the capture's display layer, plus a centred status overlay (shown while
/// there is no video). Clicking and dragging anywhere on it moves the window (Q25).
@interface SCVideoView : NSView
@property (nonatomic, strong) CALayer *videoLayer;
- (void)setOverlayText:(NSString *)text visible:(BOOL)visible;
@end
@implementation SCVideoView {
    NSView *_host;          // owns the display layer, below the overlay
    NSTextField *_overlay;
}
- (instancetype)initWithVideoLayer:(CALayer *)layer {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        _videoLayer = layer;
        _host = [[NSView alloc] initWithFrame:NSZeroRect];
        _host.wantsLayer = YES;
        [_host.layer addSublayer:layer];
        [self addSubview:_host];
        _overlay = [NSTextField wrappingLabelWithString:@""];
        _overlay.alignment = NSTextAlignmentCenter;
        _overlay.textColor = [NSColor colorWithWhite:0.85 alpha:1];
        _overlay.font = [NSFont systemFontOfSize:15];
        _overlay.hidden = YES;
        _overlay.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_overlay];
        [NSLayoutConstraint activateConstraints:@[
            [_overlay.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_overlay.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_overlay.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-32],
        ]];
        [_overlay setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    }
    return self;
}
- (void)layout {
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _host.frame = self.bounds;
    _videoLayer.frame = _host.bounds;
    [CATransaction commit];
    CGFloat wrap = fmax(0, NSWidth(self.bounds) - 32);
    if (_overlay.preferredMaxLayoutWidth != wrap) _overlay.preferredMaxLayoutWidth = wrap; // multi-line status
}
- (void)setOverlayText:(NSString *)text visible:(BOOL)visible {
    if (![_overlay.stringValue isEqualToString:text ?: @""]) _overlay.stringValue = text ?: @"";
    _overlay.hidden = !visible || !text.length;
}
// The whole view (overlay included) is a drag handle for the window.
- (NSView *)hitTest:(NSPoint)p { return [super hitTest:p] ? self : nil; }
- (BOOL)mouseDownCanMoveWindow { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e { [self.window performWindowDragWithEvent:e]; }
@end

#pragma mark - App delegate

// Q22-Q27: panel toggle, hidden-state sizing, title bar, full screen, menus, persistence.
static NSString *const kWindowAutosaveName = @"screencap.main";
static NSString *const kDefPanelHidden = @"PanelHidden";               // BOOL; absent (NO) on first launch
static NSString *const kDefPreHideFrame = @"PreHideFrame";             // NSStringFromRect: window frame before hiding
static NSString *const kDefPreHideDivider = @"PreHideDivider";         // split divider position before hiding
static NSString *const kDefFullScreenExitFrame = @"FrameBeforeFullScreen"; // set only if the app quit in full screen
static const CGSize kDefaultVideoSize = { 1170, 2532 };                // aspect used before the first frame (Q23)
static const NSSize kShownMinSize = { 560, 420 };
static const NSSize kHiddenMinSize = { 100, 100 };
static const CGFloat kMinLogPaneHeight = 60;                           // a restored divider leaves at least this much log
static const double kTrafficLightFade = 0.2;

static BOOL SCRectOnSomeScreen(NSRect r) {
    for (NSScreen *s in NSScreen.screens) if (NSIntersectsRect(NSInsetRect(r, 40, 40), s.visibleFrame)) return YES;
    return NO;
}

@interface SCAppDelegate () <SCCaptureControllerDelegate, NSWindowDelegate, NSSplitViewDelegate, NSMenuItemValidation>
@end

@implementation SCAppDelegate {
    SCLogLevel _logLevel;
    NSWindow *_window;
    NSSplitView *_split;
    NSPopUpButton *_picker;
    NSSlider *_volume;
    NSButton *_mute;
    SCLevelMeterView *_meter;
    NSTextField *_levelLabel, *_statusLabel;
    NSTextView *_logView;
    NSUInteger _logLines;
    SCCaptureController *_capture;
    SCUSBMonitor *_usb;
    SCSystemLogStreamer *_syslog;
    SCCaptureStats _lastStats;
    NSString *_pickerSignature;
    BOOL _terminating, _shutdownReplied;
    // Q22-Q27 window state
    SCVideoView *_video;
    NSView *_top;
    NSStackView *_strip;
    NSScrollView *_logScroll;
    NSLayoutConstraint *_videoToStrip, *_videoToBottom;
    BOOL _panelHidden;            // controls + log hidden (persisted)
    BOOL _inFullScreen;           // between willEnter and didExit/didFailToEnter
    BOOL _hiddenAtFullScreenEntry;
    BOOL _hasVideo;               // a session is showing frames (else the status overlay is shown)
    NSRect _preHideFrame;         // window frame to restore on show (persisted)
    NSRect _preFullScreenFrame;
    CGFloat _preFullScreenVideoHeight; // video height (panel shown) when full screen was entered
    CGFloat _preHideDivider;      // top pane height before hiding (restored as an absolute height, clamped)
    NSArray<NSLayoutConstraint *> *_stripEdges; // strip leading/trailing/bottom: inactive while hidden (defects.4 M1)
}

- (instancetype)initWithLogLevel:(SCLogLevel)level {
    if ((self = [super init])) _logLevel = level;
    return self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    _capture = [SCCaptureController new];
    _capture.delegate = self;
    [self buildMenu];
    [self buildUI];
    __weak typeof(self) ws = self;
    [[SCLogger shared] setUISink:^(NSArray<NSString *> *lines) { [ws appendLogLines:lines]; }];

    SCLogAuthorizationStatus();
    [[SCLogger shared] resetTimelineOrigin];

    // USB watching and `log stream` start now, so diagnostics are captured while the opt-in
    // runs and while the permission prompts are open.
    _usb = [SCUSBMonitor new];
    _usb.arrivalHandler = ^(SCUSBDeviceInfo *info, BOOL initial) {
        typeof(self) s = ws; if (s) [s->_capture usbDeviceArrived:info initial:initial];
    };
    _usb.removalHandler = ^(SCUSBDeviceInfo *info) {
        typeof(self) s = ws; if (s) [s->_capture usbDeviceRemoved:info];
    };
    NSError *uerr = nil;
    if (![_usb start:&uerr]) {
        SCLogError(@"usb", @"USB monitor failed to start: %@", uerr);
        [_capture usbMonitoringUnavailable];
    }

    _syslog = [[SCSystemLogStreamer alloc] initWithDebugLevel:_logLevel == SCLogLevelDebug];
    [_syslog start:nil]; // failure is logged; app carries on

    // The CMIO opt-in waits for the iOS screen-capture DAL plug-in to load (~5 s on a cold
    // system), so it and the first CMIO / audio queries run off the main thread; device
    // watching starts when they are done. The capture session itself waits for camera access
    // (-setCameraAccessGranted:), which may arrive before or after this.
    SCLogInfo(@"app", @"CMIO screen-capture opt-in starting (off the main thread)");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int readBack = -1;
        double t0 = SCNow();
        OSStatus err = SCAllowScreenCaptureDevices(&readBack);
        if (err == noErr) SCLogInfo(@"app", @"CMIO opt-in (AllowScreenCaptureDevices=1) OK, read back %d (%.2fs)", readBack, SCNow() - t0);
        else SCLogError(@"app", @"CMIO opt-in failed: OSStatus %d (iOS devices will stay hidden)", (int)err);
        [[SCLogger shared] timeline:@"CMIO screen-capture opt-in" once:YES];
        OSStatus aerr = noErr;
        SCLogInfo(@"audio", @"system default output: %@ (renderer follows system default)",
                  SCDefaultAudioOutputDescription(&aerr) ?: [NSString stringWithFormat:@"<unavailable, OSStatus %d>", (int)aerr]);
        SCLogCMIODevices(@"at launch");
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = ws;
            if (!s || s->_terminating) return;
            [s->_capture start];
        });
    });

    NSNotificationCenter *wnc = NSWorkspace.sharedWorkspace.notificationCenter;
    [wnc addObserver:self selector:@selector(systemWillSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [wnc addObserver:self selector:@selector(systemDidWake:) name:NSWorkspaceDidWakeNotification object:nil];

    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL videoGranted) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL audioGranted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) s = ws;
                if (!s || s->_terminating) return;
                if (videoGranted) SCLogInfo(@"app", @"TCC: camera access granted");
                else SCLogError(@"app", @"TCC: camera access DENIED — System Settings > Privacy & Security > Camera; not opening any device");
                if (audioGranted) SCLogInfo(@"app", @"TCC: microphone access granted");
                else SCLogWarn(@"app", @"TCC: microphone access denied — iPhone audio may be unavailable");
                SCLogAuthorizationStatus();
                [s->_capture setCameraAccessGranted:videoGranted];
            });
        }];
    }];
}

- (void)systemWillSleep:(NSNotification *)n { (void)n; [_capture systemWillSleep]; }
- (void)systemDidWake:(NSNotification *)n { (void)n; [_capture systemDidWake]; }

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }

/// Shutdown can block (stopRunning during a slow startRunning, waiting for the `log` child),
/// so it runs off the main thread; the app terminates when it is done or after kShutdownTimeout.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    if (_terminating) return NSTerminateLater;
    _terminating = YES;
    SCLogInfo(@"app", @"terminating");
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [_usb stop];
    dispatch_group_t g = dispatch_group_create();
    dispatch_group_enter(g);
    [_capture stopWithCompletion:^{ dispatch_group_leave(g); }];
    dispatch_group_enter(g);
    [_syslog stopWithCompletion:^{ dispatch_group_leave(g); }];
    __weak typeof(self) ws = self;
    dispatch_group_notify(g, dispatch_get_main_queue(), ^{ [ws replyToTerminate:NO]; });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kShutdownTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [ws replyToTerminate:YES];
    });
    return NSTerminateLater;
}

- (void)replyToTerminate:(BOOL)timedOut {
    if (_shutdownReplied) return;
    _shutdownReplied = YES;
    if (timedOut) SCLogWarn(@"app", @"shutdown did not finish within %.0fs; exiting anyway", kShutdownTimeout);
    [NSApp replyToApplicationShouldTerminate:YES];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    // Quitting in full screen: next launch should open at the frame full screen would have
    // restored, not at the full-screen frame (frame autosave may have recorded either).
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (_inFullScreen) {
        // Same as windowDidExitFullScreen: would produce. Same panel state as at entry: the
        // pre-full-screen frame. Shown in full screen: the pre-hide frame. Hidden in full screen:
        // hide sizing from the video height at entry, at the pre-full-screen top-left (defects.4 MN3).
        NSRect exitFrame = _preFullScreenFrame;
        if (!_panelHidden && _hiddenAtFullScreenEntry) exitFrame = [self validPreHideFrame];
        else if (_panelHidden && !_hiddenAtFullScreenEntry)
            exitFrame = [self hiddenFrameForContentHeight:[self preFullScreenVideoHeight] anchor:_preFullScreenFrame];
        [ud setObject:NSStringFromRect(exitFrame) forKey:kDefFullScreenExitFrame];
    } else [ud removeObjectForKey:kDefFullScreenExitFrame];
    [self persistPanelState];
    SCLogInfo(@"app", @"exit");
    [[SCLogger shared] flush]; // bounded: never waits long on a blocked stderr
}

#pragma mark UI

- (void)buildMenu {
    NSMenu *bar = [NSMenu new];

    NSMenu *app = [[NSMenu alloc] initWithTitle:@"screencap"];
    [app addItemWithTitle:@"About screencap" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Hide screencap" action:@selector(hide:) keyEquivalent:@"h"];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Quit screencap" action:@selector(terminate:) keyEquivalent:@"q"];

    NSMenu *view = [[NSMenu alloc] initWithTitle:@"View"];
    // Bare "i" (Q22). Disabled while text is being typed (validateMenuItem:), so it never eats an "i".
    NSMenuItem *toggle = [view addItemWithTitle:@"Hide Controls & Log" action:@selector(togglePanel:) keyEquivalent:@"i"];
    toggle.keyEquivalentModifierMask = 0;
    toggle.target = self;
    NSMenuItem *mute = [view addItemWithTitle:@"Mute" action:@selector(toggleMute:) keyEquivalent:@"m"];
    mute.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    mute.target = self;
    [view addItem:NSMenuItem.separatorItem];
    NSMenuItem *fs = [view addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    fs.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl; // AppKit retitles it on exit

    NSMenu *window = [[NSMenu alloc] initWithTitle:@"Window"];
    [window addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [window addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];

    for (NSMenu *m in @[ app, view, window ]) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:m.title action:nil keyEquivalent:@""];
        item.submenu = m;
        [bar addItem:item];
    }
    NSApp.mainMenu = bar;
    NSApp.windowsMenu = window;
}

- (void)buildUI {
    NSWindow.allowsAutomaticWindowTabbing = NO;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 900, 820)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                    NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable |
                                                    NSWindowStyleMaskFullSizeContentView
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"screencap";
    _window.delegate = self;
    _window.minSize = kShownMinSize;
    // Q25: seamless title bar; the video reaches the top edge in both states.
    _window.titlebarAppearsTransparent = YES;
    _window.titleVisibility = NSWindowTitleHidden;
    _window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary; // Q26
    _window.tabbingMode = NSWindowTabbingModeDisallowed;

    // Top pane: video + control strip.
    _top = [NSView new];
    NSView *top = _top;
    SCVideoView *video = [[SCVideoView alloc] initWithVideoLayer:_capture.displayLayer];
    _video = video;

    _picker = [NSPopUpButton new];
    _picker.target = self;
    _picker.action = @selector(pickerChanged:);
    [_picker addItemWithTitle:@"Searching for iOS devices…"];

    NSTextField *volLabel = [NSTextField labelWithString:@"Volume"];
    _volume = [NSSlider sliderWithValue:1.0 minValue:0 maxValue:1 target:self action:@selector(volumeChanged:)];
    _volume.controlSize = NSControlSizeSmall;
    [_volume.widthAnchor constraintEqualToConstant:100].active = YES;
    _mute = [NSButton checkboxWithTitle:@"Mute" target:self action:@selector(muteChanged:)];

    _meter = [[SCLevelMeterView alloc] initWithFrame:NSZeroRect];
    [_meter.widthAnchor constraintEqualToConstant:140].active = YES;
    [_meter.heightAnchor constraintEqualToConstant:12].active = YES;
    _levelLabel = [NSTextField labelWithString:@"-∞ dB"];
    _levelLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    [_levelLabel.widthAnchor constraintEqualToConstant:120].active = YES;

    _statusLabel = [NSTextField labelWithString:@""];
    _statusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _statusLabel.textColor = NSColor.secondaryLabelColor;
    [_statusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_statusLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *strip = [NSStackView stackViewWithViews:@[ _picker, volLabel, _volume, _mute, _meter, _levelLabel, _statusLabel ]];
    strip.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    strip.spacing = 8;
    strip.edgeInsets = NSEdgeInsetsMake(6, 10, 6, 10);
    [_picker setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];

    _strip = strip;

    for (NSView *v in @[ video, strip ]) { v.translatesAutoresizingMaskIntoConstraints = NO; [top addSubview:v]; }
    // Hidden panel (Q22): the strip is hidden and the video is pinned to the bottom instead.
    // A hidden view still takes part in Auto Layout, so the strip's edge constraints are
    // deactivated while hidden; otherwise its fixed-width controls (~740 pt) would keep the
    // window from getting narrower than the strip (defects.4 M1).
    _videoToStrip = [video.bottomAnchor constraintEqualToAnchor:strip.topAnchor];
    _videoToBottom = [video.bottomAnchor constraintEqualToAnchor:top.bottomAnchor];
    _stripEdges = @[
        [strip.leadingAnchor constraintEqualToAnchor:top.leadingAnchor],
        [strip.trailingAnchor constraintEqualToAnchor:top.trailingAnchor],
        [strip.bottomAnchor constraintEqualToAnchor:top.bottomAnchor],
    ];
    [NSLayoutConstraint activateConstraints:@[
        [video.topAnchor constraintEqualToAnchor:top.topAnchor],
        [video.leadingAnchor constraintEqualToAnchor:top.leadingAnchor],
        [video.trailingAnchor constraintEqualToAnchor:top.trailingAnchor],
        _videoToStrip,
        [video.heightAnchor constraintGreaterThanOrEqualToConstant:80],
    ]];
    [NSLayoutConstraint activateConstraints:_stripEdges];

    // Bottom pane: log.
    NSScrollView *scroll = [NSScrollView new];
    _logScroll = scroll;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.borderType = NSNoBorder;
    _logView = [self makeLogView];
    scroll.documentView = _logView;

    _split = [[NSSplitView alloc] initWithFrame:_window.contentView.bounds];
    _split.vertical = NO; // stacked top/bottom
    _split.dividerStyle = NSSplitViewDividerStyleThin;
    _split.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_split addArrangedSubview:top];
    [_split addArrangedSubview:scroll];
    [_split setHoldingPriority:NSLayoutPriorityDefaultLow + 1 forSubviewAtIndex:0];
    _split.delegate = self;
    [_window.contentView addSubview:_split];

    // Q27 persistence: window frame (autosave), panel state and the pre-hide frame/divider.
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    _panelHidden = [ud boolForKey:kDefPanelHidden]; // NO on first launch: the panel is shown
    NSString *pre = [ud stringForKey:kDefPreHideFrame];
    _preHideFrame = pre ? NSRectFromString(pre) : NSZeroRect;
    _preHideDivider = [ud doubleForKey:kDefPreHideDivider];
    BOOL restored = [_window setFrameUsingName:kWindowAutosaveName];
    [_window setFrameAutosaveName:kWindowAutosaveName]; // after reading: it may save the current frame
    NSString *fsExit = [ud stringForKey:kDefFullScreenExitFrame];
    NSRect fsExitFrame = fsExit ? NSRectFromString(fsExit) : NSZeroRect;
    if (!NSIsEmptyRect(fsExitFrame) && SCRectOnSomeScreen(fsExitFrame)) { [_window setFrame:fsExitFrame display:NO]; restored = YES; }
    [ud removeObjectForKey:kDefFullScreenExitFrame];
    if (restored && !SCRectOnSomeScreen(_window.frame)) restored = NO;
    if (!restored) [_window center];

    if (_panelHidden) {
        // Launching hidden: the autosaved frame is normally already video-shaped; refit anyway
        // (default aspect until the first frame) so the window is always correctly sized.
        [self applyPanelViews];
        [_window setFrame:[self hiddenFrameForContentHeight:[self contentHeight]] display:NO];
        [self applyWindowConstraints];
    }
    [_window makeKeyAndOrderFront:nil];
    if (!_panelHidden) [_split setPosition:_window.contentView.bounds.size.height * 0.68 ofDividerAtIndex:0];

    // Q25: traffic lights fade with the mouse; no idle timer.
    NSView *cv = _window.contentView;
    [cv addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                     options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                       owner:self userInfo:nil]];
    [self syncTrafficLightsAnimated:NO];
    [self captureControllerStatusDidChange:_capture];
}

#pragma mark Panel toggle, hidden-state sizing, full screen (Q22-Q26)

- (CGFloat)contentHeight { return NSHeight([_window contentRectForFrameRect:_window.frame]); }

/// Video height when full screen was entered (what hiding there sizes the window from on exit).
- (CGFloat)preFullScreenVideoHeight {
    return _preFullScreenVideoHeight > 0 ? _preFullScreenVideoHeight : NSHeight([_window contentRectForFrameRect:_preFullScreenFrame]);
}

/// Captured video size, or 1170x2532 before the first frame (Q23).
- (CGSize)videoSize {
    CGSize d = _capture.videoDimensions;
    return d.width > 0 && d.height > 0 ? d : kDefaultVideoSize;
}

/// Window frame showing only video of content size `size`: top-left corner kept, shrunk (aspect
/// kept) to fit the screen's visible frame, and moved only as far as needed to stay on it.
- (NSRect)frameForContentSize:(NSSize)size { return [self frameForContentSize:size anchor:_window.frame]; }

/// Same, keeping the top-left corner of `cur` instead of the window's current frame.
- (NSRect)frameForContentSize:(NSSize)size anchor:(NSRect)cur {
    NSScreen *screen = _window.screen ?: NSScreen.mainScreen;
    NSRect vf = screen.visibleFrame;
    NSRect fr = [_window frameRectForContentRect:NSMakeRect(0, 0, size.width, size.height)];
    CGFloat chromeW = fr.size.width - size.width, chromeH = fr.size.height - size.height; // 0 with a full-size content view
    CGFloat scale = 1;
    if (!NSIsEmptyRect(vf)) scale = fmin(1, fmin((vf.size.width - chromeW) / size.width, (vf.size.height - chromeH) / size.height));
    size = NSMakeSize(floor(size.width * scale), floor(size.height * scale));
    fr.size = NSMakeSize(size.width + chromeW, size.height + chromeH);
    fr.origin = NSMakePoint(cur.origin.x, NSMaxY(cur) - fr.size.height);
    if (!NSIsEmptyRect(vf)) {
        if (NSMaxX(fr) > NSMaxX(vf)) fr.origin.x = NSMaxX(vf) - fr.size.width;
        if (fr.origin.x < vf.origin.x) fr.origin.x = vf.origin.x;
        if (NSMaxY(fr) > NSMaxY(vf)) fr.origin.y = NSMaxY(vf) - fr.size.height;
        if (fr.origin.y < vf.origin.y) fr.origin.y = vf.origin.y;
    }
    return fr;
}

/// Q23 on hide: the video keeps its height; the width follows the video aspect.
- (NSRect)hiddenFrameForContentHeight:(CGFloat)h { return [self hiddenFrameForContentHeight:h anchor:_window.frame]; }

- (NSRect)hiddenFrameForContentHeight:(CGFloat)h anchor:(NSRect)anchor {
    CGSize v = [self videoSize];
    h = fmax(h, kHiddenMinSize.height);
    return [self frameForContentSize:NSMakeSize(round(h * v.width / v.height), h) anchor:anchor];
}

/// Q23 when the video dimensions change while hidden: keep the long edge's length.
- (NSRect)hiddenFrameKeepingLongEdge {
    NSSize cur = [_window contentRectForFrameRect:_window.frame].size;
    CGFloat longEdge = fmax(cur.width, cur.height);
    CGSize v = [self videoSize];
    NSSize size = v.width >= v.height ? NSMakeSize(longEdge, round(longEdge * v.height / v.width))
                                      : NSMakeSize(round(longEdge * v.width / v.height), longEdge);
    return [self frameForContentSize:size];
}

/// Shows/hides the control strip and the log pane. Logging continues: the log view keeps
/// receiving lines while hidden.
- (void)applyPanelViews {
    _strip.hidden = _panelHidden;
    _logScroll.hidden = _panelHidden; // a hidden arranged subview is collapsed by the split view
    // Deactivate before activating, so the two "video bottom" constraints never coexist.
    if (_panelHidden) {
        _videoToStrip.active = NO;
        [NSLayoutConstraint deactivateConstraints:_stripEdges]; // M1: the hidden strip must not set a minimum width
        _videoToBottom.active = YES;
    } else {
        _videoToBottom.active = NO;
        [NSLayoutConstraint activateConstraints:_stripEdges];
        _videoToStrip.active = YES;
    }
    _top.wantsLayer = YES; // black (like the video) behind the video while hidden: see the hide animation (N2)
    _top.layer.backgroundColor = _panelHidden ? NSColor.blackColor.CGColor : nil;
    [_split adjustSubviews];
    if (_panelHidden) {
        // Hidden controls must not keep keyboard focus (e.g. space toggling the hidden Mute box).
        NSResponder *fr = _window.firstResponder;
        if ([fr isKindOfClass:NSView.class] && ([(NSView *)fr isDescendantOf:_strip] || [(NSView *)fr isDescendantOf:_logScroll]))
            [_window makeFirstResponder:nil];
    }
    [self updateOverlay];
}

/// Aspect lock and minimum size for the current state. Never in full screen (Q26).
- (void)applyWindowConstraints {
    if (_panelHidden && !_inFullScreen) {
        _window.minSize = kHiddenMinSize;
        _window.contentAspectRatio = [self videoSize]; // manual resizing keeps the aspect (Q23)
    } else {
        _window.contentAspectRatio = NSZeroSize;
        _window.resizeIncrements = NSMakeSize(1, 1);       // clears the aspect lock (Q24)
        _window.contentResizeIncrements = NSMakeSize(1, 1);
        if (!_inFullScreen) _window.minSize = kShownMinSize;
    }
}

/// The top pane's height from before hiding, as an absolute height (Q24). The top pane keeps its
/// height when the split is resized (full screen included: the log pane takes the difference),
/// so this is exact whether the panel was hidden in or out of full screen and shown in or out
/// of it (defects.4 MN2). Clamped so some log stays visible in a smaller window.
- (CGFloat)restoredDividerPosition {
    CGFloat h = NSHeight(_split.bounds);
    if (_preHideDivider <= 0) return round(h * 0.68);
    return fmin(_preHideDivider, fmax(h - kMinLogPaneHeight, round(h * 0.5)));
}

/// The pre-hide frame if it is still usable (on some screen), else a default-size frame at the
/// current top-left corner.
- (NSRect)validPreHideFrame {
    if (!NSIsEmptyRect(_preHideFrame) && SCRectOnSomeScreen(_preHideFrame)) return _preHideFrame;
    return [self frameForContentSize:NSMakeSize(900, 820)];
}

- (void)setPanelHidden:(BOOL)hidden {
    if (hidden == _panelHidden) return;
    if (hidden) {
        _preHideDivider = NSHeight(_top.frame);
        CGFloat videoHeight = NSHeight(_video.frame);
        if (!_inFullScreen) _preHideFrame = _window.frame;
        else if (!_hiddenAtFullScreenEntry) _preHideFrame = _preFullScreenFrame; // what leaving full screen would restore
        _panelHidden = YES;
        [self applyPanelViews];
        if (!_inFullScreen) {
            NSRect target = [self hiddenFrameForContentHeight:videoHeight];
            // N2: while the window shrinks around it, the video keeps its size and position
            // (black below it) instead of first jumping to fill the old frame letterboxed.
            // setFrame:display:animate: returns when the animation is done.
            NSLayoutConstraint *hold = [_video.heightAnchor constraintEqualToConstant:
                                        fmin(videoHeight, NSHeight([_window contentRectForFrameRect:target]))];
            hold.priority = NSLayoutPriorityRequired - 1;
            _videoToBottom.active = NO;
            hold.active = YES;
            [_window setFrame:target display:YES animate:YES];
            hold.active = NO;
            _videoToBottom.active = YES;
            [self applyWindowConstraints];
        }
    } else {
        _panelHidden = NO;
        [self applyWindowConstraints]; // aspect lock off, normal minimum size
        [self applyPanelViews];
        if (!_inFullScreen) [_window setFrame:[self validPreHideFrame] display:YES animate:YES];
        [_split layoutSubtreeIfNeeded];
        [_split setPosition:[self restoredDividerPosition] ofDividerAtIndex:0];
    }
    SCLogInfo(@"app", @"controls and log %@%@", _panelHidden ? @"hidden" : @"shown", _inFullScreen ? @" (full screen)" : @"");
    [self persistPanelState];
}

- (void)persistPanelState {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:_panelHidden forKey:kDefPanelHidden];
    if (!NSIsEmptyRect(_preHideFrame)) [ud setObject:NSStringFromRect(_preHideFrame) forKey:kDefPreHideFrame];
    [ud setDouble:_preHideDivider forKey:kDefPreHideDivider];
}

- (void)togglePanel:(id)sender { (void)sender; [self setPanelHidden:!_panelHidden]; }

- (void)toggleMute:(id)sender {
    (void)sender;
    _mute.state = _mute.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
    [self muteChanged:_mute];
}

/// YES while the user is typing into an editable text view or field (none exists today).
- (BOOL)isTyping {
    NSResponder *fr = NSApp.keyWindow.firstResponder;
    return [fr isKindOfClass:NSText.class] && ((NSText *)fr).isEditable;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(togglePanel:)) {
        item.title = _panelHidden ? @"Show Controls & Log" : @"Hide Controls & Log";
        return !self.isTyping; // a bare "i" then goes to the text instead
    }
    if (item.action == @selector(toggleMute:)) {
        item.state = _mute.state; // in sync with the checkbox
        return YES;
    }
    return [self respondsToSelector:item.action];
}

- (void)updateOverlay {
    // Status centred over black whenever no video is shown (Q23: e.g. disconnected while hidden).
    [_video setOverlayText:_capture.status visible:!_hasVideo];
}

#pragma mark NSSplitViewDelegate

- (BOOL)splitView:(NSSplitView *)sv shouldHideDividerAtIndex:(NSInteger)i { (void)sv; (void)i; return _panelHidden; }
- (NSRect)splitView:(NSSplitView *)sv effectiveRect:(NSRect)proposed forDrawnRect:(NSRect)drawn ofDividerAtIndex:(NSInteger)i {
    (void)sv; (void)drawn; (void)i;
    return _panelHidden ? NSZeroRect : proposed;
}

#pragma mark NSWindowDelegate

- (void)windowWillEnterFullScreen:(NSNotification *)n {
    (void)n;
    _preFullScreenFrame = _window.frame;
    _preFullScreenVideoHeight = NSHeight(_video.frame);
    _hiddenAtFullScreenEntry = _panelHidden;
    _inFullScreen = YES;
    [self applyWindowConstraints]; // no aspect lock in full screen (Q26)
    [self setTrafficLightsVisible:YES animated:NO];
}

- (void)windowDidFailToEnterFullScreen:(NSWindow *)w {
    (void)w;
    _inFullScreen = NO;
    [self applyWindowConstraints];
    [self syncTrafficLightsAnimated:NO];
}

/// AppKit has restored the pre-full-screen frame. Only when the panel state changed while in
/// full screen does the frame need fixing (Q26 + Q23/Q24).
- (void)windowDidExitFullScreen:(NSNotification *)n {
    (void)n;
    _inFullScreen = NO;
    if (_panelHidden && !_hiddenAtFullScreenEntry) {
        // Hidden while in full screen: hide-sizing as if it had happened before (Q23), from the
        // video height the window had when full screen was entered.
        [_window setFrame:[self hiddenFrameForContentHeight:[self preFullScreenVideoHeight]] display:YES animate:YES];
    } else if (_panelHidden) {
        // Same state as at entry; refit only if the video aspect changed meanwhile.
        NSRect want = [self hiddenFrameKeepingLongEdge];
        if (!NSEqualRects(NSIntegralRect(want), NSIntegralRect(_window.frame))) [_window setFrame:want display:YES animate:YES];
    } else if (_hiddenAtFullScreenEntry) {
        [_window setFrame:[self validPreHideFrame] display:YES animate:YES];
        [_split layoutSubtreeIfNeeded];
        [_split setPosition:[self restoredDividerPosition] ofDividerAtIndex:0];
    }
    [self applyWindowConstraints];
    [self syncTrafficLightsAnimated:NO];
}

/// Zoom while hidden: the largest video-shaped frame within the default (screen) frame.
- (NSRect)windowWillUseStandardFrame:(NSWindow *)w defaultFrame:(NSRect)def {
    (void)w;
    if (!_panelHidden || _inFullScreen) return def;
    CGSize v = [self videoSize];
    CGFloat scale = fmin(def.size.width / v.width, def.size.height / v.height);
    NSSize size = NSMakeSize(floor(v.width * scale), floor(v.height * scale));
    return NSMakeRect(NSMidX(def) - size.width / 2, NSMaxY(def) - size.height, size.width, size.height);
}

#pragma mark Traffic lights (Q25)

- (void)setTrafficLightsVisible:(BOOL)visible animated:(BOOL)animated {
    CGFloat alpha = visible ? 1 : 0;
    NSArray *buttons = @[ [_window standardWindowButton:NSWindowCloseButton] ?: NSNull.null,
                          [_window standardWindowButton:NSWindowMiniaturizeButton] ?: NSNull.null,
                          [_window standardWindowButton:NSWindowZoomButton] ?: NSNull.null ];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = animated ? kTrafficLightFade : 0;
        for (NSButton *b in buttons) {
            if ((id)b == NSNull.null) continue;
            if (animated) b.animator.alphaValue = alpha; else b.alphaValue = alpha;
        }
    } completionHandler:nil];
}

- (void)syncTrafficLightsAnimated:(BOOL)animated {
    NSPoint p = _window.mouseLocationOutsideOfEventStream;
    BOOL inside = NSPointInRect(p, [_window.contentView convertRect:_window.contentView.bounds toView:nil]);
    [self setTrafficLightsVisible:inside || _inFullScreen animated:animated];
}

- (void)mouseEntered:(NSEvent *)e { (void)e; [self setTrafficLightsVisible:YES animated:YES]; }
- (void)mouseExited:(NSEvent *)e { (void)e; if (!_inFullScreen) [self setTrafficLightsVisible:NO animated:YES]; }


- (NSTextView *)makeLogView {
    NSTextView *v = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 900, 200)];
    v.editable = NO;
    v.selectable = YES;
    v.richText = NO;
    v.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    v.autoresizingMask = NSViewWidthSizable;
    v.textContainer.widthTracksTextView = YES;
    v.verticallyResizable = YES;
    v.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    // Only lay out what is visible: trimming the front of a 5000-line view otherwise
    // relayouts everything.
    v.layoutManager.allowsNonContiguousLayout = YES;
    return v;
}

- (void)appendLogLines:(NSArray<NSString *> *)lines {
    NSTextStorage *ts = _logView.textStorage;
    NSClipView *clip = (NSClipView *)_logView.superview;
    BOOL atBottom = NSMaxY(clip.bounds) >= NSMaxY(_logView.frame) - 30;
    NSFont *font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    NSMutableAttributedString *chunk = [NSMutableAttributedString new];
    for (NSString *full in lines) {
        NSString *line = full;
        if (line.length > kMaxLogPanelLineChars)
            line = [NSString stringWithFormat:@"%@… [%lu more characters; full line in the log file]",
                    [line substringToIndex:[line rangeOfComposedCharacterSequenceAtIndex:kMaxLogPanelLineChars].location],
                    (unsigned long)(full.length - kMaxLogPanelLineChars)];
        NSColor *color = NSColor.labelColor;
        if ([line containsString:@" ERROR ["]) color = NSColor.systemRedColor;
        else if ([line containsString:@" WARN  ["]) color = NSColor.systemOrangeColor;
        else if ([line containsString:@"[sys"]) color = NSColor.secondaryLabelColor;
        [chunk appendAttributedString:[[NSAttributedString alloc] initWithString:[line stringByAppendingString:@"\n"]
                                                                      attributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: color }]];
    }
    [ts beginEditing];
    [ts appendAttributedString:chunk];
    _logLines += lines.count;
    if (_logLines > kMaxLogPanelLines) {
        NSUInteger remove = _logLines - kLogPanelTrimTo, idx = 0, removed = 0;
        NSString *s = ts.string;
        while (removed < remove) {
            NSRange r = [s rangeOfString:@"\n" options:NSLiteralSearch range:NSMakeRange(idx, s.length - idx)];
            if (r.location == NSNotFound) break;
            idx = NSMaxRange(r);
            removed++;
        }
        [ts deleteCharactersInRange:NSMakeRange(0, idx)];
        _logLines -= removed;
    }
    [ts endEditing];
    if (atBottom) [_logView scrollRangeToVisible:NSMakeRange(ts.length, 0)];
}

- (void)pickerChanged:(id)sender {
    NSString *uid = _picker.selectedItem.representedObject;
    if (uid) [_capture selectDeviceWithUniqueID:uid];
}

- (void)volumeChanged:(id)sender {
    _capture.volume = (float)_volume.doubleValue;
}

- (void)muteChanged:(id)sender {
    _capture.muted = _mute.state == NSControlStateValueOn;
}

#pragma mark SCCaptureControllerDelegate

- (void)updatePicker:(SCCaptureController *)c {
    // Rebuild only when what the picker shows changes, so an open menu isn't replaced under the user.
    NSMutableString *sig = [NSMutableString stringWithFormat:@"%@|%@|%d|%d", c.targetUID, c.targetName, c.targetPresent, c.deviceListReady];
    for (AVCaptureDevice *d in c.iosDevices) [sig appendFormat:@"|%@=%@", d.uniqueID, d.localizedName];
    if ([sig isEqualToString:_pickerSignature]) return;
    _pickerSignature = sig;
    [_picker removeAllItems];
    NSMenuItem *selected = nil;
    for (AVCaptureDevice *d in c.iosDevices) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:d.localizedName action:nil keyEquivalent:@""];
        item.representedObject = d.uniqueID;
        item.toolTip = d.uniqueID;
        [_picker.menu addItem:item];
        if ([d.uniqueID isEqualToString:c.targetUID]) selected = item;
    }
    if (c.targetUID && !selected) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ (disconnected)", c.targetName ?: c.targetUID]
                                                      action:nil keyEquivalent:@""];
        item.representedObject = c.targetUID;
        [_picker.menu addItem:item];
        selected = item;
    }
    if (_picker.numberOfItems == 0) [_picker addItemWithTitle:c.deviceListReady ? @"No iOS devices" : @"Searching for iOS devices…"];
    if (selected) [_picker selectItem:selected];
}

- (void)captureControllerStatusDidChange:(SCCaptureController *)c {
    [self updatePicker:c];
    [self renderStatus];
    [self updateOverlay];
}

/// Q23: while hidden (not in full screen) the window follows the video's aspect, keeping the
/// long edge's length; the aspect lock follows too. Shown or in full screen nothing is resized
/// (full-screen exit refits if needed).
- (void)captureControllerVideoDimensionsDidChange:(SCCaptureController *)c {
    CGSize d = c.videoDimensions;
    SCLogInfo(@"app", @"video dimensions now %.0fx%.0f", d.width, d.height);
    if (!_panelHidden || _inFullScreen) return;
    [_window setFrame:[self hiddenFrameKeepingLongEdge] display:YES animate:YES];
    [self applyWindowConstraints];
}

- (void)captureController:(SCCaptureController *)c didUpdateStats:(SCCaptureStats)stats {
    _lastStats = stats;
    BOOL hasVideo = stats.active && stats.videoFrames > 0;
    if (hasVideo != _hasVideo) { _hasVideo = hasVideo; [self updateOverlay]; }
    [_meter setRMS:stats.rmsDB peak:stats.peakDB];
    _levelLabel.stringValue = isfinite(stats.rmsDB)
        ? [NSString stringWithFormat:@"%5.1f / %5.1f dB", stats.rmsDB, stats.peakDB]
        : @"-∞ dB";
    [self renderStatus];
}

- (void)renderStatus {
    NSMutableString *s = [NSMutableString stringWithString:_capture.status ?: @""];
    if (_lastStats.active) {
        [s appendFormat:@" · %.1f fps", _lastStats.fps];
        if (isfinite(_lastStats.shownFps)) [s appendFormat:@" (%.1f shown)", _lastStats.shownFps];
        if (_lastStats.dropFps >= 0.5) [s appendFormat:@" · %.0f dropped/s", _lastStats.dropFps];
        if (_lastStats.videoStalled) [s appendString:@" · no frames for 3s (static screen or stall)"];
        if (_lastStats.audioStalled) [s appendString:@" · no audio for 3s"];
    }
    if (![_statusLabel.stringValue isEqualToString:s]) _statusLabel.stringValue = s;
}

@end
