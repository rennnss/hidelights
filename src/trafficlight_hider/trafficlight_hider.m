#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import "ZKSwizzle.h"
#import <objc/runtime.h>

/**
 * Traffic Light Hider - Hides macOS window traffic lights until titlebar is hovered
 * Uses NSTrackingArea for hover detection and alphaValue for visibility control
 */

#pragma mark - Constants

static const void *kASSetupCompleteKey = &kASSetupCompleteKey;
static const void *kASVisibilityControllerKey = &kASVisibilityControllerKey;
static volatile BOOL ASAppIsTerminating = NO;
static void ASSetupWindowTrafficLightHiding(NSWindow *window);

#pragma mark - Helpers
#pragma mark - Helpers

static BOOL ASProcessIsElectronLike(void) {
    static BOOL isElectron = NO, checked = NO;
    if (!checked) {
        NSString *name = [NSProcessInfo processInfo].processName ?: @"";
        NSString *id = [NSBundle mainBundle].bundleIdentifier ?: @"";
        isElectron = ([name rangeOfString:@"electron" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                     [id rangeOfString:@"electron" options:NSCaseInsensitiveSearch].location != NSNotFound);
        checked = YES;
    }
    return isElectron;
}

static BOOL ASShouldManageWindow(NSWindow *w) {
    if (!w || ![w isKindOfClass:[NSWindow class]] || !w.contentView) return NO;
    NSWindowStyleMask m = w.styleMask;
    return (m & NSWindowStyleMaskTitled) && !(m & (NSWindowStyleMaskHUDWindow | NSWindowStyleMaskUtilityWindow | NSWindowStyleMaskFullScreen)) && [w standardWindowButton:NSWindowCloseButton];
}

static NSArray<NSButton *> *ASGetButtons(NSWindow *w) {
    if (!w) return @[];
    NSMutableArray *b = [NSMutableArray new];
    NSButton *c = [w standardWindowButton:NSWindowCloseButton];
    NSButton *m = [w standardWindowButton:NSWindowMiniaturizeButton];
    NSButton *z = [w standardWindowButton:NSWindowZoomButton];
    if (c) [b addObject:c];
    if (m) [b addObject:m];
    if (z) [b addObject:z];
    return b;
}

static void ASSetVisible(NSWindow *w, BOOL visible, BOOL animated) {
    if (!w || ASAppIsTerminating) return;
    NSArray<NSButton *> *buttons = ASGetButtons(w);
    CGFloat alpha = visible ? 1.0 : 0.0;
    BOOL anim = animated && !ASProcessIsElectronLike();
    for (NSButton *btn in buttons) {
        if (anim) {
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
                c.duration = 0.15;
                [[btn animator] setAlphaValue:alpha];
            } completionHandler:nil];
        } else {
            btn.alphaValue = alpha;
        }
    }
}

static NSView *ASGetTitlebar(NSWindow *w) {
    NSView *frame = w.contentView.superview;
    if (!frame) return nil;
    for (NSView *v in frame.subviews) {
        if ([NSStringFromClass([v class]) containsString:@"Titlebar"]) return v;
    }
    return frame;
}

#pragma mark - Controller

@interface ASWindowVisibilityController : NSObject
@property (weak) NSWindow *window;
@property (weak) NSView *titlebarView;
@property NSRect hoverRect;
@property BOOL electronLike;
@property BOOL currentVisible;
@property (strong) NSTrackingArea *trackingArea;
@property BOOL isTerminating;
@end

@implementation ASWindowVisibilityController

- (instancetype)initWithWindow:(NSWindow *)w titlebar:(NSView *)tb hoverRect:(NSRect)rect electronLike:(BOOL)electron {
    if (!w || !tb || ASAppIsTerminating || !(self = [super init])) return nil;
    _window = w; _titlebarView = tb; _hoverRect = rect; _electronLike = electron; _currentVisible = NO; _isTerminating = NO;
    
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(windowDidBecomeKey:) name:NSWindowDidBecomeKeyNotification object:w];
    [nc addObserver:self selector:@selector(windowDidResignKey:) name:NSWindowDidResignKeyNotification object:w];
    [nc addObserver:self selector:@selector(windowDidMiniaturize:) name:NSWindowDidMiniaturizeNotification object:w];
    [nc addObserver:self selector:@selector(windowWillClose:) name:NSWindowWillCloseNotification object:w];
    [nc addObserver:self selector:@selector(windowGeometryDidChange:) name:NSWindowDidResizeNotification object:w];
    [nc addObserver:self selector:@selector(windowGeometryDidChange:) name:NSWindowDidMoveNotification object:w];
    [nc addObserver:self selector:@selector(appWillTerminate:) name:NSApplicationWillTerminateNotification object:nil];
    
    [self setupTracking];
    [self refresh:NO animate:NO];
    return self;
}

- (void)dealloc { [self invalidate]; }

- (void)invalidate {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_trackingArea && _titlebarView) [_titlebarView removeTrackingArea:_trackingArea];
    _trackingArea = nil; _window = nil; _titlebarView = nil;
}

- (void)updateWithTitlebar:(NSView *)tb hoverRect:(NSRect)rect electronLike:(BOOL)electron {
    if (ASAppIsTerminating) return;
    _titlebarView = tb; _hoverRect = rect; _electronLike = electron;
    [self setupTracking];
    [self refresh:NO animate:NO];
}

- (void)setupTracking {
    if (!_window || !_titlebarView || ASAppIsTerminating) return;
    if (_trackingArea) [_titlebarView removeTrackingArea:_trackingArea];
    NSRect r = NSIsEmptyRect(_hoverRect) ? _titlebarView.bounds : _hoverRect;
    _trackingArea = [[NSTrackingArea alloc] initWithRect:r options:NSTrackingMouseEnteredAndExited|NSTrackingMouseMoved|NSTrackingActiveAlways owner:self userInfo:nil];
    [_titlebarView addTrackingArea:_trackingArea];
}

- (void)refresh:(BOOL)inside animate:(BOOL)anim {
    if (!_window || ASAppIsTerminating || _isTerminating || _currentVisible == inside) return;
    _currentVisible = inside;
    ASSetVisible(_window, inside, anim);
}

- (BOOL)isInside:(NSPoint)pt {
    return _titlebarView && NSPointInRect([_titlebarView convertPoint:pt fromView:nil], _hoverRect);
}

- (void)mouseEntered:(NSEvent *)e { if (!ASAppIsTerminating && !_isTerminating) [self refresh:YES animate:YES]; }
- (void)mouseExited:(NSEvent *)e { if (!ASAppIsTerminating && !_isTerminating) [self refresh:NO animate:YES]; }
- (void)mouseMoved:(NSEvent *)e { if (!ASAppIsTerminating && !_isTerminating) [self refresh:[self isInside:e.locationInWindow] animate:YES]; }
- (void)appWillTerminate:(NSNotification *)n { ASAppIsTerminating = YES; _isTerminating = YES; }
- (void)windowDidBecomeKey:(NSNotification *)n { if (!ASAppIsTerminating) [self refresh:[self isInside:[_window mouseLocationOutsideOfEventStream]] animate:NO]; }
- (void)windowDidResignKey:(NSNotification *)n { if (!ASAppIsTerminating) [self refresh:NO animate:YES]; }
- (void)windowDidMiniaturize:(NSNotification *)n { if (!ASAppIsTerminating) [self refresh:NO animate:YES]; }
- (void)windowWillClose:(NSNotification *)n { _isTerminating = YES; [self invalidate]; }
- (void)windowGeometryDidChange:(NSNotification *)n { if (!ASAppIsTerminating) ASSetupWindowTrafficLightHiding(_window); }

@end

#pragma mark - Setup

static void ASSetupWindowTrafficLightHiding(NSWindow *w) {
    if (!w || !ASShouldManageWindow(w) || ASAppIsTerminating) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (!ASAppIsTerminating) ASSetupWindowTrafficLightHiding(w); });
        return;
    }

    NSView *tb = ASGetTitlebar(w);
    NSArray<NSButton *> *btns = ASGetButtons(w);
    if (!tb || !btns.count) return;

    BOOL electron = ASProcessIsElectronLike();
    NSRect rect = NSZeroRect;

    if (!electron) {
        for (NSButton *b in btns) {
            NSRect r = [b convertRect:b.bounds toView:tb];
            rect = NSIsEmptyRect(rect) ? r : NSUnionRect(rect, r);
        }
        rect = NSInsetRect(rect, -10, -10);
        rect = NSIntersectionRect(rect, tb.bounds);
    } else {
        rect = tb.bounds;
    }

    if (NSIsEmptyRect(rect)) return;

    for (NSButton *b in btns) b.alphaValue = 0.0;

    ASWindowVisibilityController *ctrl = objc_getAssociatedObject(w, kASVisibilityControllerKey);
    if (ctrl) {
        [ctrl updateWithTitlebar:tb hoverRect:rect electronLike:electron];
    } else {
        ctrl = [[ASWindowVisibilityController alloc] initWithWindow:w titlebar:tb hoverRect:rect electronLike:electron];
        if (ctrl) {
            objc_setAssociatedObject(w, kASVisibilityControllerKey, ctrl, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(w, kASSetupCompleteKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

#pragma mark - Swizzling

ZKSwizzleInterface(AS_NSWindow, NSWindow, NSWindow)
@implementation AS_NSWindow

- (id)init {
    id r = ZKOrig(id);
    if (r && !ASAppIsTerminating) {
        __weak NSWindow *w = r;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!ASAppIsTerminating && ASShouldManageWindow(w)) ASSetupWindowTrafficLightHiding(w);
        });
    }
    return r;
}

- (void)setFrame:(NSRect)f display:(BOOL)d {
    ZKOrig(void, f, d);
    if (!ASAppIsTerminating && ASShouldManageWindow(self) && objc_getAssociatedObject(self, kASSetupCompleteKey)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!ASAppIsTerminating) ASSetupWindowTrafficLightHiding(self);
        });
    }
}

- (void)makeKeyAndOrderFront:(id)s {
    ZKOrig(void, s);
    if (!ASAppIsTerminating && ASShouldManageWindow(self)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!ASAppIsTerminating) ASSetupWindowTrafficLightHiding(self);
        });
    }
}

- (void)orderFront:(id)s {
    ZKOrig(void, s);
    if (!ASAppIsTerminating && ASShouldManageWindow(self)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!ASAppIsTerminating) ASSetupWindowTrafficLightHiding(self);
        });
    }
}

- (void)toggleFullScreen:(id)s { ZKOrig(void, s); }

@end

__attribute__((constructor))
static void ASInitializeTrafficLightHider(void) {
    NSLog(@"[TrafficLightHider] Loaded%@", ASProcessIsElectronLike() ? @" (Electron)" : @"");
}