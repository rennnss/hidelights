#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import "ZKSwizzle.h"
#import <objc/runtime.h>

/**
 * Traffic Light Hider - Hides macOS window traffic lights until titlebar is hovered
 * 
 * This implementation swizzles NSWindow to:
 * 1. Hide traffic light buttons (close, minimize, zoom) by default using alpha only
 * 2. Show them only when mouse hovers over the titlebar area
 * 3. Properly track mouse enter/exit events using NSTrackingArea
 * 4. Avoid all layer manipulation and hidden property changes to prevent flickering
 *
 * API References:
 * - NSWindow.standardWindowButton(_:) - Gets window button controls
 * - NSView.alphaValue - Controls opacity (0.0 = transparent, 1.0 = opaque)
 * - NSTrackingArea - Defines mouse tracking regions
 * - NSResponder.mouseEntered(with:)/mouseExited(with:) - Mouse tracking callbacks
 */

#pragma mark - Constants and Keys

// Associated object keys for runtime state storage
static const void *kASTrafficLightVisibilityKey = &kASTrafficLightVisibilityKey;
static const void *kASSetupCompleteKey = &kASSetupCompleteKey;
static const void *kASVisibilityControllerKey = &kASVisibilityControllerKey;


// Forward declaration for use inside helper objects
static void ASSetupWindowTrafficLightHiding(NSWindow *window);

#pragma mark - Process Guards

/**
 * Determines whether the current process resembles an Electron host
 * Checks process name, bundle identifier, and known framework markers
 */
static BOOL ASProcessIsElectronLike(void) {
    static dispatch_once_t onceToken;
    static BOOL isElectron = NO;

    dispatch_once(&onceToken, ^{
        @try {
            NSProcessInfo *processInfo = [NSProcessInfo processInfo];
            NSString *processName = processInfo.processName ?: @"";

            if ([processName rangeOfString:@"electron" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                isElectron = YES;
                return;
            }

            NSBundle *mainBundle = [NSBundle mainBundle];
            if (!mainBundle) {
                return;
            }

            NSString *bundleIdentifier = mainBundle.bundleIdentifier ?: @"";
            if ([bundleIdentifier rangeOfString:@"electron" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                isElectron = YES;
                return;
            }

            NSString *bundlePath = mainBundle.bundlePath ?: @"";
            if (bundlePath.length == 0) {
                return;
            }

            NSFileManager *fileManager = [NSFileManager defaultManager];
            NSArray<NSString *> *electronMarkers = @[
                @"Contents/Frameworks/Electron Framework.framework",
                @"Contents/Frameworks/Atom Framework.framework",
                @"Contents/Frameworks/Chromium Embedded Framework.framework"
            ];

            for (NSString *relativePath in electronMarkers) {
                NSString *fullPath = [bundlePath stringByAppendingPathComponent:relativePath];
                if ([fileManager fileExistsAtPath:fullPath]) {
                    isElectron = YES;
                    return;
                }
            }

            NSString *bundleName = [[bundlePath lastPathComponent] stringByDeletingPathExtension] ?: @"";
            if (bundleName.length == 0) {
                return;
            }

            NSArray<NSString *> *helperSuffixes = @[@" Helper", @" Helper (Renderer)", @" Helper (GPU)", @" Helper (Plugin)"];
            for (NSString *suffix in helperSuffixes) {
                NSString *helperName = [bundleName stringByAppendingString:suffix];
                NSString *helperRelativePath = [NSString stringWithFormat:@"Contents/Frameworks/%@.app", helperName];
                NSString *helperPath = [bundlePath stringByAppendingPathComponent:helperRelativePath];
                if ([fileManager fileExistsAtPath:helperPath]) {
                    isElectron = YES;
                    return;
                }
            }
        } @catch (NSException *exception) {
            NSLog(@"[TrafficLightHider] Electron detection failed: %@", exception);
        }
    });

    return isElectron;
}

#pragma mark - Helper Functions

/**
 * Determines if a window should have its traffic lights managed
 * Only manages standard titled windows, excluding HUD and utility windows
 */
static BOOL ASShouldManageWindow(NSWindow *window) {
    if (!window) return NO;

    @try {
        // Verify window is fully initialized
        if (![window isKindOfClass:[NSWindow class]]) return NO;
        if (!window.contentView) return NO;
        
        NSWindowStyleMask mask = window.styleMask;
        // Must have a title bar
        if (!(mask & NSWindowStyleMaskTitled)) return NO;
        // Exclude special window types
        if (mask & NSWindowStyleMaskHUDWindow) return NO;
        if (mask & NSWindowStyleMaskUtilityWindow) return NO;
        if (mask & NSWindowStyleMaskFullScreen) return NO;
        
        // Verify we can access standard window buttons
        NSButton *closeButton = [window standardWindowButton:NSWindowCloseButton];
        if (!closeButton) return NO;
        
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

/**
 * Retrieves all three traffic light buttons from a window
 * Uses standardWindowButton(_:) API to get NSButton instances
 * Returns: Array of NSButton objects (close, minimize, zoom)
 */
static NSArray<NSButton *> *ASGetTrafficLightButtons(NSWindow *window) {
    if (!window) return @[];
    
    @try {
        NSMutableArray<NSButton *> *buttons = [NSMutableArray arrayWithCapacity:3];
        
        // Get standard window buttons using AppKit API
        NSButton *closeButton = [window standardWindowButton:NSWindowCloseButton];
        NSButton *miniButton = [window standardWindowButton:NSWindowMiniaturizeButton];
        NSButton *zoomButton = [window standardWindowButton:NSWindowZoomButton];
        
        if (closeButton && [closeButton isKindOfClass:[NSButton class]]) [buttons addObject:closeButton];
        if (miniButton && [miniButton isKindOfClass:[NSButton class]]) [buttons addObject:miniButton];
        if (zoomButton && [zoomButton isKindOfClass:[NSButton class]]) [buttons addObject:zoomButton];
        
        return [buttons copy];
    } @catch (NSException *exception) {
        return @[];
    }
}

/**
 * Sets visibility of traffic light buttons using ONLY alphaValue
 * Never touches hidden property or layer properties to avoid flickering
 * 
 * @param window The window whose buttons to modify
 * @param visible YES to show buttons, NO to hide them
 * @param animated YES to animate the transition, NO for instant change
 */
static void ASSetTrafficLightsVisible(NSWindow *window, BOOL visible, BOOL animated) {
    if (!window || !ASShouldManageWindow(window)) return;
    
    @try {
        BOOL electronLike = ASProcessIsElectronLike();
        if (electronLike && animated) {
            animated = NO; // Electron titlebars dislike implicit animations
        }

        // Get current state
        NSNumber *currentState = objc_getAssociatedObject(window, kASTrafficLightVisibilityKey);
        BOOL currentlyVisible = currentState ? currentState.boolValue : NO;
        
        // Avoid redundant updates
        if (currentlyVisible == visible) return;
        
        NSArray<NSButton *> *buttons = ASGetTrafficLightButtons(window);
        if (buttons.count == 0) return;
        
        // Target alpha value
        CGFloat targetAlpha = visible ? 1.0 : 0.0;
        
        // Update buttons - ONLY use alphaValue, never hidden or layer properties
        for (NSButton *button in buttons) {
            if (!button || ![button isKindOfClass:[NSButton class]]) continue;
            
            @try {
                if (animated) {
                    // Smooth animation using NSAnimationContext
                    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
                        context.duration = 0.15;
                        context.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                        context.allowsImplicitAnimation = YES;
                        [[button animator] setAlphaValue:targetAlpha];
                    } completionHandler:nil];
                } else {
                    // Instant change - disable implicit animations
                    [NSAnimationContext beginGrouping];
                    [[NSAnimationContext currentContext] setDuration:0];
                    button.alphaValue = targetAlpha;
                    [NSAnimationContext endGrouping];
                }
            } @catch (NSException *ex) {
                // Skip this button if update fails
            }
        }
        
        // Store new state
        objc_setAssociatedObject(window, kASTrafficLightVisibilityKey, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *exception) {
        // Silently fail to avoid crashing the host app
    }
}

/**
 * Finds the titlebar container view that should receive mouse tracking
 * This is typically the theme frame's titlebar container
 */
static NSView *ASGetTitlebarContainerView(NSWindow *window) {
    if (!window) return nil;
    
    @try {
        NSView *contentView = window.contentView;
        if (!contentView) return nil;
        
        NSView *themeFrame = [contentView superview];
        if (!themeFrame) return nil;
        
        // Look for titlebar container in subviews
        for (NSView *subview in themeFrame.subviews) {
            if (!subview) continue;
            @try {
                NSString *className = NSStringFromClass([subview class]);
                // Common titlebar-related view class names
                if ([className containsString:@"Titlebar"] || 
                    [className containsString:@"NSTitlebarContainerView"]) {
                    return subview;
                }
            } @catch (NSException *ex) {
                continue;
            }
        }
        
        // Fallback: return the theme frame itself
        return themeFrame;
    } @catch (NSException *exception) {
        return nil;
    }
}

#pragma mark - Hover Controller

static const NSTimeInterval kASVisibilityHideDelay = 0.25;

/**
 * Controls hover-driven visibility without mutating the host view hierarchy.
 * Uses NSEvent monitors so every window, including Electron-based ones,
 * benefits without extra overlay views or tracking subviews.
 */
@interface ASWindowVisibilityController : NSObject
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, weak) NSView *titlebarView;
@property (nonatomic, assign) NSRect hoverRect;
@property (nonatomic, assign) BOOL electronLike;
@property (nonatomic, assign) BOOL currentVisible;
@property (nonatomic, strong) id localMonitor;
@property (nonatomic, strong) id globalMonitor;
@property (nonatomic, strong) NSTimer *hideTimer;
- (instancetype)initWithWindow:(NSWindow *)window
                        titlebar:(NSView *)titlebar
                       hoverRect:(NSRect)hoverRect
                    electronLike:(BOOL)electronLike
                     mouseInside:(BOOL)mouseInside;
- (void)updateWithTitlebar:(NSView *)titlebar
                  hoverRect:(NSRect)hoverRect
               electronLike:(BOOL)electronLike
                 mouseInside:(BOOL)mouseInside;
- (void)invalidate;
@end

@implementation ASWindowVisibilityController

- (instancetype)initWithWindow:(NSWindow *)window
                        titlebar:(NSView *)titlebar
                       hoverRect:(NSRect)hoverRect
                    electronLike:(BOOL)electronLike
                     mouseInside:(BOOL)mouseInside {
    if (!window || !titlebar) return nil;
    if (self = [super init]) {
        _window = window;
        _titlebarView = titlebar;
        _hoverRect = hoverRect;
        _electronLike = electronLike;
        _currentVisible = !mouseInside;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(windowDidBecomeKey:)
                                                     name:NSWindowDidBecomeKeyNotification
                                                   object:window];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(windowDidResignKey:)
                                                     name:NSWindowDidResignKeyNotification
                                                   object:window];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(windowDidMiniaturize:)
                                                     name:NSWindowDidMiniaturizeNotification
                                                   object:window];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(windowWillClose:)
                                                     name:NSWindowWillCloseNotification
                                                   object:window];
                [[NSNotificationCenter defaultCenter] addObserver:self
                                                                                                 selector:@selector(windowGeometryDidChange:)
                                                                                                         name:NSWindowDidResizeNotification
                                                                                                     object:window];
                [[NSNotificationCenter defaultCenter] addObserver:self
                                                                                                 selector:@selector(windowGeometryDidChange:)
                                                                                                         name:NSWindowDidMoveNotification
                                                                                                     object:window];

        [self setupEventMonitorsIfNeeded];
        [self refreshWithMouseInside:mouseInside animate:NO];
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (void)invalidate {
    [[NSNotificationCenter defaultCenter] removeObserver:self];

    if (self.localMonitor) {
        [NSEvent removeMonitor:self.localMonitor];
        self.localMonitor = nil;
    }
    if (self.globalMonitor) {
        [NSEvent removeMonitor:self.globalMonitor];
        self.globalMonitor = nil;
    }

    [self cancelHideTimer];
    self.window = nil;
    self.titlebarView = nil;
}

- (void)updateWithTitlebar:(NSView *)titlebar
                  hoverRect:(NSRect)hoverRect
               electronLike:(BOOL)electronLike
                 mouseInside:(BOOL)mouseInside {
    self.titlebarView = titlebar;
    self.hoverRect = hoverRect;
    self.electronLike = electronLike;
    [self setupEventMonitorsIfNeeded];
    [self refreshWithMouseInside:mouseInside animate:NO];
}

- (void)setupEventMonitorsIfNeeded {
    if (!self.window || !self.titlebarView) return;
    if (!self.localMonitor) {
        __weak typeof(self) weakSelf = self;
        self.localMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskMouseMoved |
                                                                         NSEventMaskLeftMouseDown |
                                                                         NSEventMaskRightMouseDown |
                                                                         NSEventMaskOtherMouseDown)
                                                                handler:^NSEvent * _Nullable(NSEvent * _Nonnull event) {
            return [weakSelf handleLocalEvent:event];
        }];
    }
    if (!self.globalMonitor) {
        __weak typeof(self) weakSelf = self;
        self.globalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved
                                                                     handler:^(NSEvent * _Nonnull event) {
            [weakSelf handleGlobalEvent:event];
        }];
    }
}

- (void)cancelHideTimer {
    if (self.hideTimer) {
        [self.hideTimer invalidate];
        self.hideTimer = nil;
    }
}

- (void)scheduleHideWithDelay:(NSTimeInterval)delay {
    [self cancelHideTimer];
    if (delay < 0) delay = 0;

        self.hideTimer = [NSTimer timerWithTimeInterval:delay
                                                                                         target:self
                                                                                     selector:@selector(handleHideTimer:)
                                                                                     userInfo:nil
                                                                                        repeats:NO];
    [[NSRunLoop mainRunLoop] addTimer:self.hideTimer forMode:NSRunLoopCommonModes];
}

- (void)handleHideTimer:(NSTimer *)timer {
    [self cancelHideTimer];
    [self refreshWithMouseInside:NO animate:YES];
}

- (void)refreshWithMouseInside:(BOOL)inside animate:(BOOL)animate {
    if (!self.window) return;
    if (self.currentVisible == inside) return;

    self.currentVisible = inside;
    ASSetTrafficLightsVisible(self.window, inside, animate);
}

- (BOOL)isTitlebarPointInsideForWindowPoint:(NSPoint)windowPoint {
    if (!self.titlebarView) return NO;
    NSPoint titlebarPoint = [self.titlebarView convertPoint:windowPoint fromView:nil];
    return NSPointInRect(titlebarPoint, self.hoverRect);
}

- (NSEvent *)handleLocalEvent:(NSEvent *)event {
    if (!self.window) return event;

    switch (event.type) {
        case NSEventTypeMouseMoved:
        case NSEventTypeLeftMouseDown:
        case NSEventTypeRightMouseDown:
        case NSEventTypeOtherMouseDown: {
            if (event.window == self.window) {
                NSPoint windowPoint = event.locationInWindow;
                BOOL inside = [self isTitlebarPointInsideForWindowPoint:windowPoint];
                [self cancelHideTimer];
                [self refreshWithMouseInside:inside animate:YES];
            } else {
                [self scheduleHideWithDelay:kASVisibilityHideDelay];
            }
            break;
        }
        default:
            break;
    }
    return event;
}

- (void)handleGlobalEvent:(NSEvent *)event {
    if (!self.window) return;

    NSPoint screenPoint = [NSEvent mouseLocation];
    if (!NSPointInRect(screenPoint, self.window.frame)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self scheduleHideWithDelay:kASVisibilityHideDelay];
        });
        return;
    }

    if (!self.titlebarView) return;

    NSRect screenRect = NSMakeRect(screenPoint.x, screenPoint.y, 0, 0);
    NSRect windowRect = [self.window convertRectFromScreen:screenRect];
    NSPoint windowPoint = windowRect.origin;
    BOOL inside = [self isTitlebarPointInsideForWindowPoint:windowPoint];
    if (inside) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self cancelHideTimer];
            [self refreshWithMouseInside:YES animate:YES];
        });
    }
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    if (!self.window) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPoint windowPoint = [self.window mouseLocationOutsideOfEventStream];
        BOOL inside = [self isTitlebarPointInsideForWindowPoint:windowPoint];
        [self refreshWithMouseInside:inside animate:NO];
    });
}

- (void)windowDidResignKey:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self scheduleHideWithDelay:0];
    });
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self scheduleHideWithDelay:0];
    });
}

- (void)windowWillClose:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self invalidate];
    });
}

- (void)windowGeometryDidChange:(NSNotification *)notification {
    if (!self.window) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ASSetupWindowTrafficLightHiding(self.window);
    });
}

@end

#pragma mark - Window Management

/**
 * Sets up traffic light hiding for a single window
 * Installs hover tracking view and sets initial hidden state
 * Designed to be idempotent and safe to call multiple times
 */
static void ASSetupWindowTrafficLightHiding(NSWindow *window) {
    if (!window || !ASShouldManageWindow(window)) return;
    
    // Must be on main thread
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ASSetupWindowTrafficLightHiding(window);
        });
        return;
    }
    
    @try {
    NSNumber *setupComplete = objc_getAssociatedObject(window, kASSetupCompleteKey);
    ASWindowVisibilityController *visibilityController = objc_getAssociatedObject(window, kASVisibilityControllerKey);
        BOOL electronLike = ASProcessIsElectronLike();

    if (!window.contentView) return;
    if (!window.isVisible && !visibilityController) return;

        NSView *titlebarContainer = ASGetTitlebarContainerView(window);
        if (!titlebarContainer) return;
        if (titlebarContainer.bounds.size.width <= 0 || titlebarContainer.bounds.size.height <= 0) return;

        NSArray<NSButton *> *buttons = ASGetTrafficLightButtons(window);
        if (buttons.count == 0) return;

        for (NSButton *btn in buttons) {
            if (!btn || ![btn isKindOfClass:[NSButton class]]) return;
            if (!btn.superview) return;
        }

        NSRect hoverRect = NSZeroRect;
        BOOL hasValidRect = NO;

        if (!electronLike) {
            for (NSButton *btn in buttons) {
                if (!btn || ![btn isKindOfClass:[NSButton class]] || !btn.superview) continue;

                @try {
                    NSRect btnBounds = btn.bounds;
                    NSRect btnRectInTitlebar = [btn convertRect:btnBounds toView:titlebarContainer];

                    if (btnRectInTitlebar.size.width <= 0 || btnRectInTitlebar.size.height <= 0) continue;

                    if (!hasValidRect) {
                        hoverRect = btnRectInTitlebar;
                        hasValidRect = YES;
                    } else {
                        hoverRect = NSUnionRect(hoverRect, btnRectInTitlebar);
                    }
                } @catch (NSException *ex) {
                    continue;
                }
            }
        }

        if (!hasValidRect) {
            NSRect tbBounds = titlebarContainer.bounds;
            if (tbBounds.size.width <= 0 || tbBounds.size.height <= 0) return;
            hoverRect = electronLike ? tbBounds : NSMakeRect(0, tbBounds.size.height - 40, 80, 40);
        }

        if (!electronLike) {
            CGFloat padding = 10.0;
            hoverRect = NSInsetRect(hoverRect, -padding, -padding);
            NSRect tbBounds = titlebarContainer.bounds;
            hoverRect = NSIntersectionRect(hoverRect, tbBounds);
        }

        if (hoverRect.size.width <= 0 || hoverRect.size.height <= 0) return;

        NSRect trackingRect = electronLike ? titlebarContainer.bounds : hoverRect;

        NSPoint mouseLocation = [window mouseLocationOutsideOfEventStream];
        NSPoint mouseInTitlebar = [titlebarContainer convertPoint:mouseLocation fromView:nil];
        BOOL mouseInside = NSPointInRect(mouseInTitlebar, trackingRect);

        if (visibilityController) {
            [visibilityController updateWithTitlebar:titlebarContainer
                                           hoverRect:trackingRect
                                        electronLike:electronLike
                                          mouseInside:mouseInside];
        } else {
            visibilityController = [[ASWindowVisibilityController alloc] initWithWindow:window
                                                                                titlebar:titlebarContainer
                                                                               hoverRect:trackingRect
                                                                            electronLike:electronLike
                                                                             mouseInside:mouseInside];
            if (!visibilityController) return;
            objc_setAssociatedObject(window, kASVisibilityControllerKey, visibilityController, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        objc_setAssociatedObject(window, kASSetupCompleteKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        if (!setupComplete || !setupComplete.boolValue) {
            NSLog(@"[TrafficLightHider] Successfully set up window: %@", window.title ?: @"<untitled>");
        }

    } @catch (NSException *exception) {
        NSLog(@"[TrafficLightHider] Setup failed for window: %@", exception);
        // Silently fail to avoid crashing
    }
}

#pragma mark - NSWindow Swizzling

/**
 * Swizzle NSWindow to automatically set up traffic light hiding on new windows
 */
ZKSwizzleInterface(AS_NSWindow, NSWindow, NSWindow)
@implementation AS_NSWindow

/**
 * Swizzle init to apply traffic light hiding to new windows
 * Apply settings after a short delay to ensure window is fully initialized
 */
- (id)init {
    id result = ZKOrig(id);
    if (result) {
        // Use weak reference to avoid retaining the window
        __weak NSWindow *weakWindow = (NSWindow *)result;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSWindow *strongWindow = weakWindow;
            if (strongWindow && [strongWindow isKindOfClass:[NSWindow class]] && ASShouldManageWindow(strongWindow)) {
                ASSetupWindowTrafficLightHiding(strongWindow);
            }
        });
    }
    return result;
}

/**
 * Handle window frame changes
 * Reapply settings when window geometry changes
 */
- (void)setFrame:(NSRect)frameRect display:(BOOL)flag {
    ZKOrig(void, frameRect, flag);
    
    if (ASShouldManageWindow(self)) {
        @try {
            NSNumber *setupComplete = objc_getAssociatedObject(self, kASSetupCompleteKey);
            if (setupComplete && setupComplete.boolValue) {
                // Window already set up, just update the hover rect
                ASSetupWindowTrafficLightHiding(self);
            }
        } @catch (NSException *ex) {
            // Ignore
        }
    }
}

/**
 * Handle window becoming visible
 * This ensures traffic light hiding is applied when windows become visible
 */
- (void)makeKeyAndOrderFront:(id)sender {
    ZKOrig(void, sender);
    
    if (ASShouldManageWindow(self)) {
        @try {
            dispatch_async(dispatch_get_main_queue(), ^{
                ASSetupWindowTrafficLightHiding(self);
            });
        } @catch (NSException *ex) {
            // Ignore
        }
    }
}

/**
 * Handle window ordering in
 */
- (void)orderFront:(id)sender {
    ZKOrig(void, sender);
    
    if (ASShouldManageWindow(self)) {
        @try {
            dispatch_async(dispatch_get_main_queue(), ^{
                ASSetupWindowTrafficLightHiding(self);
            });
        } @catch (NSException *ex) {
            // Ignore
        }
    }
}

/**
 * Handle fullscreen toggle
 * Traffic lights should be hidden in fullscreen
 */
- (void)toggleFullScreen:(id)sender {
    ZKOrig(void, sender);
    
    // Let the setFrame:display: update handle the reapplication
}

@end

#pragma mark - Initialization

/**
 * Constructor function called when dylib is loaded
 * Does NOT touch NSApplication to avoid crashes in helper processes
 * Window setup happens lazily via swizzled methods
 */
__attribute__((constructor))
static void ASInitializeTrafficLightHider(void) {
    @try {
        // Just log that we're loaded - don't touch NSApplication
        // This avoids crashes in Electron helper processes and other non-GUI processes
        NSLog(@"[TrafficLightHider] Loaded");
        
        if (ASProcessIsElectronLike()) {
            NSLog(@"[TrafficLightHider] Electron-like process detected");
        }
        
        // Window setup will happen automatically via swizzled init/makeKeyAndOrderFront/orderFront
        // This is safer and works for all process types
    } @catch (NSException *exception) {
        NSLog(@"[TrafficLightHider] Constructor failed: %@", exception);
    }
}