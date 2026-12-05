#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Android-style back gesture, everywhere in the app.
//
// Put a finger on the left or right edge of the screen and drag inward. An
// arrow follows the finger; once it has been dragged far enough the arrow
// fills in with a light tap. Let go then to go back, or drag back to the edge
// to cancel. The gesture wins over every other gesture that starts at the
// edge (player swipes, carousels, Shorts, the Home chip swipe, UIKit's own
// swipe back).
//
// "Back" does the first of these that applies, like Android's back stack:
//    1. hide the keyboard
//    2. leave full-screen video
//    3. cancel an alert, or go back in / close a sheet, menu or page shown on top
//    4. watch page: close the comments or description panel, else shrink the
//       video to the miniplayer
//    5. go back to the previous page
//    6. on another tab: go to the start tab (Home)
//    7. Home on a chip other than "All": go to "All"
//    8. at the very start: swipe again within 2 seconds to leave the app

static NSString *const YTKACEEdgeBackKey = @"YTKACE.Preference.Gestures.EdgeBack";
static NSString *const YTKACEEdgeBackSidesKey = @"YTKACE.Preference.Gestures.EdgeBackSides";
static NSString *const YTKACEEdgeBackExitKey = @"YTKACE.Preference.Gestures.EdgeBackExit";
static const CGFloat YTKACEEdgeBackFling = 900.0;     // or a quick flick...
static const CGFloat YTKACEEdgeBackFlingMin = 24.0;   // ...of at least this much
// as long as the "swipe back again" notice stays on screen (YTKACEShowNotice: 3 s)
static const NSTimeInterval YTKACEEdgeBackExitWindow = 3.0;
static const void *YTKACEEdgeBackAttachedKey = &YTKACEEdgeBackAttachedKey;

typedef NS_ENUM(NSInteger, YTKACEEdgeBackAction) {
    YTKACEEdgeBackActionNone = 0,
    YTKACEEdgeBackActionKeyboard,
    YTKACEEdgeBackActionExitFullscreen,
    YTKACEEdgeBackActionCancelAlert,
    YTKACEEdgeBackActionPopPresented,
    YTKACEEdgeBackActionDismissPresented,
    YTKACEEdgeBackActionClosePanel,
    YTKACEEdgeBackActionCollapseWatch,
    YTKACEEdgeBackActionPop,
    YTKACEEdgeBackActionBackButton,
    YTKACEEdgeBackActionStartTab,
    YTKACEEdgeBackActionAllChip,
    YTKACEEdgeBackActionExitApp,
};

NSString *YTKACESelectedPivotIdentifierInWindow(UIWindow *window);
NSString *YTKACEStartPivotIdentifier(void);
BOOL YTKACESelectStartPivotInWindow(UIWindow *window);
BOOL YTKACEHomeChipCanReturnToAll(UIWindow *window);
void YTKACEHomeChipReturnToAll(void);

static BOOL YTKACEEdgeBackEnabled(void) {
    return YTKACEMasterEnabled() && YTKACEFeatureEnabled(YTKACEEdgeBackKey);
}

// 0 both edges, 1 left only, 2 right only
static NSInteger YTKACEEdgeBackSides(void) {
    return [YTKACEPreferenceObject(YTKACEEdgeBackSidesKey) integerValue];
}

// Each edge of each screen has its own width (EdgeBackWidth.mm).
static CGFloat YTKACEEdgeBackZone(UIWindow *window, BOOL left) {
    double width = YTKACEEdgeBackWidth(YTKACEWindowOnInnerScreen(window), left);
    // in landscape the notch side has a wide inset; start the zone where
    // content starts so the edge stays easy to reach
    CGFloat inset = left ? window.safeAreaInsets.left : window.safeAreaInsets.right;
    return MAX((CGFloat)width, inset > 0.0 ? inset + 8.0 : 0.0);
}

#pragma mark - Looking around the screen

static id YTKACEEdgeSend(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL YTKACEEdgeBool(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL YTKACEEdgeViewVisible(UIView *view) {
    if (view.window == nil) return NO;
    for (UIView *walk = view; walk != nil; walk = walk.superview) {
        if (walk.hidden || walk.alpha < 0.01) return NO;
    }
    return !CGRectIsEmpty(view.bounds);
}

static UIViewController *YTKACEEdgeOwner(UIView *view, NSString *className) {
    Class cls = NSClassFromString(className);
    for (UIResponder *r = view; r != nil; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class] && (cls == Nil || [r isKindOfClass:cls])) {
            return (UIViewController *)r;
        }
    }
    return nil;
}

static void YTKACEEdgeCollect(UIView *root, BOOL (^match)(UIView *view), NSMutableArray<UIView *> *found,
                              NSUInteger depth) {
    if (root == nil || depth > 60 || root.hidden) return;
    if (match(root)) [found addObject:root];
    for (UIView *subview in root.subviews) YTKACEEdgeCollect(subview, match, found, depth + 1);
}

static NSArray<UIView *> *YTKACEEdgeViewsOfClass(UIView *root, NSString *className) {
    Class cls = NSClassFromString(className);
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    if (cls == Nil) return found;
    YTKACEEdgeCollect(root, ^BOOL(UIView *view) { return [view isKindOfClass:cls]; }, found, 0);
    return found;
}

static UIControl *YTKACEEdgeFindControl(UIView *root, BOOL (^match)(UIControl *control), NSUInteger depth) {
    if (root == nil || depth > 40 || root.hidden) return nil;
    if ([root isKindOfClass:UIControl.class] && match((UIControl *)root)) return (UIControl *)root;
    for (UIView *subview in root.subviews) {
        UIControl *found = YTKACEEdgeFindControl(subview, match, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static BOOL YTKACEEdgeLabelIn(NSString *text, NSSet<NSString *> *labels) {
    return text.length != 0 && [labels containsObject:text.lowercaseString];
}

static NSSet<NSString *> *YTKACEEdgeBackLabels(void) {
    static NSSet<NSString *> *labels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        labels = [NSSet setWithArray:@[@"back", @"navigate up", @"返回", @"後退", @"上一頁",
                                       @"戻る", @"뒤로", @"zurück", @"retour", @"atrás", @"volver",
                                       @"indietro", @"voltar", @"назад", @"geri", @"wstecz",
                                       @"quay lại", @"رجوع", @"گەڕانەوە"]];
    });
    return labels;
}

static NSSet<NSString *> *YTKACEEdgeCloseLabels(void) {
    static NSSet<NSString *> *labels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        labels = [NSSet setWithArray:@[@"close", @"dismiss", @"关闭", @"關閉", @"閉じる", @"닫기",
                                       @"schließen", @"fermer", @"cerrar", @"chiudi", @"fechar",
                                       @"закрыть", @"kapat", @"zamknij", @"đóng", @"إغلاق", @"داخستن"]];
    });
    return labels;
}

// The watch page player's overlay on screen, if any (the largest one).
static UIView *YTKACEEdgeVisiblePlayerOverlay(UIWindow *window) {
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    for (UIView *view in YTKACEEdgeViewsOfClass(window, @"YTMainAppVideoPlayerOverlayView")) {
        if (!YTKACEEdgeViewVisible(view)) continue;
        CGRect frame = [view convertRect:view.bounds toView:window];
        CGFloat area = CGRectGetWidth(frame) * CGRectGetHeight(frame);
        if (area > bestArea) {
            best = view;
            bestArea = area;
        }
    }
    return best;
}

static BOOL YTKACEEdgePlayerIsFullscreen(UIView *overlayView) {
    if (overlayView == nil) return NO;
    UIViewController *overlay = YTKACEEdgeOwner(overlayView, @"YTMainAppVideoPlayerOverlayViewController");
    if (YTKACEEdgeBool(overlay, @"isFullscreen")) return YES;
    UIViewController *watch = YTKACEEdgeOwner(overlayView, @"YTWatchViewController");
    if (YTKACEEdgeBool(watch, @"isWatchFullScreen")) return YES;
    UIWindow *window = overlayView.window;
    CGRect frame = [overlayView convertRect:overlayView.bounds toView:window];
    return CGRectGetWidth(window.bounds) > CGRectGetHeight(window.bounds) &&
        CGRectGetWidth(frame) >= CGRectGetWidth(window.bounds) * 0.9 &&
        CGRectGetHeight(frame) >= CGRectGetHeight(window.bounds) * 0.9;
}

// The watch page fills the screen (not the miniplayer).
static BOOL YTKACEEdgeWatchExpanded(UIView *overlayView) {
    if (overlayView == nil) return NO;
    UIWindow *window = overlayView.window;
    CGRect frame = [overlayView convertRect:overlayView.bounds toView:window];
    return CGRectGetWidth(frame) >= CGRectGetWidth(window.bounds) * 0.45 &&
        CGRectGetHeight(frame) >= 150.0 &&
        CGRectGetMinY(frame) <= CGRectGetHeight(window.bounds) * 0.3;
}

static UIControl *YTKACEEdgeCollapseButton(UIView *overlayView) {
    for (UIView *controls in YTKACEEdgeViewsOfClass(overlayView, @"YTMainAppControlsOverlayView")) {
        id button = YTKACEEdgeSend(controls, @"watchCollapseButton");
        if ([button isKindOfClass:UIControl.class]) return button;
    }
    return YTKACEEdgeFindControl(overlayView, ^BOOL(UIControl *control) {
        NSString *identifier = control.accessibilityIdentifier.lowercaseString ?: @"";
        NSString *label = control.accessibilityLabel.lowercaseString ?: @"";
        return [identifier containsString:@"collapse"] || [identifier containsString:@"minimi"] ||
            [label containsString:@"minimi"] || [label containsString:@"collapse"] ||
            [label containsString:@"最小化"] || [label containsString:@"收起"];
    }, 0);
}

// YouTube's watch page controller (the one that expands and collapses it).
static UIViewController *YTKACEEdgeFindWatchLayer(UIViewController *controller, Class cls, NSUInteger depth) {
    if (controller == nil || depth > 12) return nil;
    if ([controller isKindOfClass:cls]) return controller;
    for (UIViewController *child in controller.childViewControllers) {
        UIViewController *found = YTKACEEdgeFindWatchLayer(child, cls, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

// The watch page controller while the watch page is open full size. Right
// after a video is tapped the page is already up but its player controls (and
// so the collapse button) are not built yet; YouTube's own state says so earlier.
static UIViewController *YTKACEEdgeExpandedWatchLayer(UIWindow *window) {
    Class cls = NSClassFromString(@"YTWatchLayerViewController");
    if (cls == Nil) return nil;
    UIViewController *layer = YTKACEEdgeFindWatchLayer(window.rootViewController, cls, 0);
    if (layer == nil || !layer.isViewLoaded || layer.view.window != window) return nil;
    if (!YTKACEEdgeBool(layer, @"isWatchExpanded")) return nil;
    if (YTKACEEdgeBool(layer, @"isCollapsed") || YTKACEEdgeBool(layer, @"isWatchHidden")) return nil;
    if (![layer respondsToSelector:NSSelectorFromString(@"collapseWatchWithCompletion:")]) return nil;
    return layer;
}

// Comments, description, chapters and the like slide up over the watch page.
static UIControl *YTKACEEdgePanelCloseButton(UIWindow *window) {
    NSMutableArray<UIView *> *panels = [NSMutableArray array];
    YTKACEEdgeCollect(window, ^BOOL(UIView *view) {
        NSString *name = NSStringFromClass(view.class);
        return [name containsString:@"EngagementPanel"] && ![name containsString:@"Header"];
    }, panels, 0);
    for (UIView *panel in panels) {
        if (!YTKACEEdgeViewVisible(panel)) continue;
        CGRect frame = [panel convertRect:panel.bounds toView:window];
        if (CGRectGetHeight(frame) < 120.0 || CGRectGetMinY(frame) >= CGRectGetHeight(window.bounds) - 40.0) {
            continue;
        }
        UIControl *close = YTKACEEdgeFindControl(panel, ^BOOL(UIControl *control) {
            if (!YTKACEEdgeViewVisible(control)) return NO;
            NSString *identifier = control.accessibilityIdentifier.lowercaseString ?: @"";
            return YTKACEEdgeLabelIn(control.accessibilityLabel, YTKACEEdgeCloseLabels()) ||
                [identifier containsString:@"close"] || [identifier containsString:@"dismiss"];
        }, 0);
        if (close != nil) return close;
    }
    return nil;
}

// The topmost page shown over root that is really on screen. Rotating and
// switching to and from full screen can leave a presented controller behind
// with no visible view; treating that as "something on top" would make every
// back swipe try (and fail) to dismiss it.
static UIViewController *YTKACEEdgeTopPresented(UIViewController *root) {
    UIViewController *top = root;
    for (UIViewController *walk = root.presentedViewController; walk != nil;
         walk = walk.presentedViewController) {
        if (walk.isBeingDismissed) break;
        if (walk.isBeingPresented || !walk.isViewLoaded) continue;
        UIView *view = walk.view;
        if (!YTKACEEdgeViewVisible(view)) continue;
        CGRect frame = [view convertRect:view.bounds toView:nil];
        if (CGRectGetWidth(frame) < 40.0 || CGRectGetHeight(frame) < 40.0) continue;
        top = walk;
    }
    return top;
}

static void YTKACEEdgeFindNavigation(UIViewController *controller,
                                    UINavigationController * __strong *best,
                                    NSUInteger depth) {
    if (controller == nil || depth > 30 || !controller.isViewLoaded) return;
    UIView *view = controller.view;
    if (view.window == nil || view.hidden) return;
    if ([controller isKindOfClass:UINavigationController.class]) {
        UINavigationController *navigation = (UINavigationController *)controller;
        if (navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil) *best = navigation;
    }
    for (UIViewController *child in controller.childViewControllers) {
        YTKACEEdgeFindNavigation(child, best, depth + 1);
    }
}

static UIControl *YTKACEEdgeBackButton(UIView *root, UIWindow *window) {
    return YTKACEEdgeFindControl(root, ^BOOL(UIControl *control) {
        if (!YTKACEEdgeViewVisible(control) || !control.enabled) return NO;
        CGRect frame = [control convertRect:control.bounds toView:window];
        if (CGRectGetMinY(frame) > 160.0 || CGRectGetMinX(frame) > CGRectGetWidth(window.bounds) * 0.3) return NO;
        NSString *identifier = control.accessibilityIdentifier.lowercaseString ?: @"";
        return YTKACEEdgeLabelIn(control.accessibilityLabel, YTKACEEdgeBackLabels()) ||
            [identifier isEqualToString:@"back"] || [identifier hasSuffix:@"back_button"] ||
            [identifier hasSuffix:@"backbutton"];
    }, 0);
}

static UIAlertAction *YTKACEEdgeCancelAction(UIAlertController *alert) {
    for (UIAlertAction *action in alert.actions) {
        if (action.style == UIAlertActionStyleCancel && action.enabled) return action;
    }
    return nil;
}

#pragma mark - The arrow

@interface YTKACEBackArrowView : UIView
@property(nonatomic, strong) UIImageView *chevron;
@property(nonatomic, assign) BOOL armed;
@end

@implementation YTKACEBackArrowView

- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0.0, 0.0, 40.0, 64.0)];
    if (self) {
        self.userInteractionEnabled = NO;
        self.layer.cornerRadius = 20.0;
        self.layer.zPosition = 10000.0;
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.82];
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.25;
        self.layer.shadowRadius = 6.0;
        self.layer.shadowOffset = CGSizeZero;
        _chevron = [[UIImageView alloc] initWithFrame:CGRectInset(self.bounds, 9.0, 20.0)];
        _chevron.contentMode = UIViewContentModeScaleAspectFit;
        _chevron.tintColor = UIColor.whiteColor;
        [self addSubview:_chevron];
        self.alpha = 0.0;
    }
    return self;
}

- (void)pointLeft:(BOOL)left {
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightBold];
    self.chevron.image = [UIImage systemImageNamed:left ? @"chevron.left" : @"chevron.right"
                                 withConfiguration:config];
}

// progress 0...1 toward going back; y is the finger's height
- (void)updateWithProgress:(CGFloat)progress fromLeft:(BOOL)left y:(CGFloat)y inView:(UIView *)host {
    progress = MAX(0.0, MIN(1.0, progress));
    const CGFloat width = CGRectGetWidth(host.bounds);
    const CGFloat half = CGRectGetHeight(self.bounds) / 2.0;
    const CGFloat travel = -14.0 + 40.0 * progress;  // starts tucked under the edge
    const CGFloat x = left ? travel + 20.0 : width - travel - 20.0;
    y = MAX(half + 8.0, MIN(CGRectGetHeight(host.bounds) - half - 8.0, y));
    self.center = CGPointMake(x, y);
    const CGFloat scale = 0.75 + 0.25 * progress;
    self.transform = CGAffineTransformMakeScale(scale, scale);
    self.alpha = 0.35 + 0.65 * progress;
    self.chevron.alpha = self.armed ? 1.0 : 0.55;
}

@end

#pragma mark - The gesture

// Always wins against the gestures it overlaps with.
@interface YTKACEEdgeBackPanGestureRecognizer : UIPanGestureRecognizer
@property(nonatomic, assign) BOOL fromLeft;
@property(nonatomic, assign) CGFloat startY;
@end

@implementation YTKACEEdgeBackPanGestureRecognizer
- (BOOL)canPreventGestureRecognizer:(__unused UIGestureRecognizer *)prevented {
    return YES;
}
- (BOOL)canBePreventedByGestureRecognizer:(__unused UIGestureRecognizer *)preventing {
    return NO;
}
@end

#pragma mark - A swipe never becomes a tap

// A touch that moved like a swipe never ends as a tap: a back swipe that
// started outside the edge strip, or any other drag that nothing scrolled,
// must not open the video, channel or button the finger started on.
//
// Once one finger has moved past 14pt the touch is withdrawn from the views
// (buttons, cells, Texture nodes), and a scroll view's held-back "down" is
// dropped: a sideways swipe in a vertical feed never scrolls, so on lift the
// held "down" and "up" would otherwise reach the cell together, as a tap.
// Gesture recognizers keep their touches, so scrolling, Shorts, the player
// swipes, pinches and long presses work as before. Sliders, switches and
// other tracking controls, text, web views and the player's progress bar keep
// their drags. Off together with the back swipe.
static const CGFloat YTKACESwipeTapSlop = 14.0;
static const void *YTKACESwipeTapGuardKey = &YTKACESwipeTapGuardKey;

#pragma mark - Touch counter

// Counts touch sequences in the app's windows without taking part in them, so "swipe back
// again to exit" can tell whether anything (a tap, a scroll, opening a page) happened in
// between: only the very next touch after arming may be the leaving swipe.
static NSUInteger YTKACETouchCount = 0;
static void (^YTKACETouchCountChanged)(void);

@interface YTKACETouchCounter : UIGestureRecognizer <UIGestureRecognizerDelegate>
@end

@implementation YTKACETouchCounter

- (instancetype)init {
    if ((self = [super initWithTarget:nil action:nil])) {
        self.delegate = self;
        self.cancelsTouchesInView = NO;
        self.delaysTouchesBegan = NO;
        self.delaysTouchesEnded = NO;
    }
    return self;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    BOOL fresh = YES;
    for (UITouch *touch in (event.allTouches ?: touches)) {
        if (touch.phase != UITouchPhaseBegan) fresh = NO;
    }
    if (fresh) {
        YTKACETouchCount += 1;
        if (YTKACETouchCountChanged) YTKACETouchCountChanged();
    }
    self.state = UIGestureRecognizerStateFailed;
}

- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return YES;
}

- (BOOL)canPreventGestureRecognizer:(__unused UIGestureRecognizer *)prevented {
    return NO;
}

- (BOOL)canBePreventedByGestureRecognizer:(__unused UIGestureRecognizer *)preventing {
    return NO;
}

@end

@interface YTKACESwipeTapGuard : UIGestureRecognizer <UIGestureRecognizerDelegate>
@property (nonatomic) CGPoint start;
@property (nonatomic) BOOL tracking;
@end

@implementation YTKACESwipeTapGuard

- (instancetype)init {
    self = [super initWithTarget:nil action:NULL];
    if (self) {
        self.delegate = self;
        self.cancelsTouchesInView = YES;
        self.delaysTouchesBegan = NO;
        self.delaysTouchesEnded = NO;
    }
    return self;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.tracking || touches.count != 1 || event.allTouches.count > 1 || !YTKACEEdgeBackEnabled()) {
        if (self.state == UIGestureRecognizerStatePossible) self.state = UIGestureRecognizerStateFailed;
        return;
    }
    self.tracking = YES;
    self.start = [touches.anyObject locationInView:self.view];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.state != UIGestureRecognizerStatePossible || !self.tracking) return;
    if (event.allTouches.count > 1) {
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
    UITouch *touch = touches.anyObject;
    CGPoint point = [touch locationInView:self.view];
    if (hypot(point.x - self.start.x, point.y - self.start.y) <= YTKACESwipeTapSlop) return;
    if ([YTKACESwipeTapGuard keepsDrag:touch]) {
        self.state = UIGestureRecognizerStateFailed;
        return;
    }
    // UIScrollView's private recognizer that holds touches back from its content.
    for (UIGestureRecognizer *recognizer in touch.gestureRecognizers) {
        if (recognizer.delaysTouchesBegan && [recognizer.view isKindOfClass:UIScrollView.class]
            && ![recognizer isKindOfClass:UIPanGestureRecognizer.class]) {
            recognizer.enabled = NO;
            recognizer.enabled = YES;
        }
    }
    self.state = UIGestureRecognizerStateBegan;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    BOOL active = self.state == UIGestureRecognizerStateBegan || self.state == UIGestureRecognizerStateChanged;
    self.state = active ? UIGestureRecognizerStateEnded : UIGestureRecognizerStateFailed;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    BOOL active = self.state == UIGestureRecognizerStateBegan || self.state == UIGestureRecognizerStateChanged;
    self.state = active ? UIGestureRecognizerStateCancelled : UIGestureRecognizerStateFailed;
}

- (void)reset {
    [super reset];
    self.tracking = NO;
}

// Never in anyone's way: it only takes the touch away from views.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)prevented {
    return NO;
}

// Views whose own drag is the point of touching them.
+ (BOOL)keepsDrag:(UITouch *)touch {
    for (UIView *view = touch.view; view != nil; view = view.superview) {
        if ([view conformsToProtocol:@protocol(UITextInput)]) return YES;
        // Sliders, switches, scrubbers: controls that track the finger.
        if ([view isKindOfClass:UIControl.class] && ![view isKindOfClass:UIButton.class]) return YES;
        NSString *name = NSStringFromClass(view.class);
        if ([name hasPrefix:@"WK"] || [name containsString:@"PlayerBar"] || [name containsString:@"Scrubber"]
            || [name containsString:@"Seek"] || [name containsString:@"Slider"]) {
            return YES;
        }
    }
    return NO;
}

+ (void)installOnWindow:(UIWindow *)window {
    if (objc_getAssociatedObject(window, YTKACESwipeTapGuardKey) != nil) return;
    YTKACESwipeTapGuard *guard = [YTKACESwipeTapGuard new];
    [window addGestureRecognizer:guard];
    objc_setAssociatedObject(window, YTKACESwipeTapGuardKey, guard, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@end

@interface YTKACEEdgeBackCoordinator : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, assign) YTKACEEdgeBackAction plannedAction;
@property(nonatomic, weak) UIWindow *plannedWindow;
@property(nonatomic, strong) YTKACEBackArrowView *arrow;
@property(nonatomic, strong) UIImpactFeedbackGenerator *haptic;
@property(nonatomic, strong) NSDate *exitArmedAt;
// the touch that armed "swipe back again to exit" (see YTKACETouchCounter)
@property(nonatomic, assign) NSUInteger exitArmedTouch;
@property(nonatomic, assign) BOOL keyboardShown;
@property(nonatomic, strong) NSHashTable<UIGestureRecognizer *> *recognizers;
// the finger the back swipe is following (UIKit keeps it alive only while it is down)
@property(nonatomic, weak) UITouch *activeTouch;
+ (instancetype)shared;
@end

@implementation YTKACEEdgeBackCoordinator

+ (instancetype)shared {
    static YTKACEEdgeBackCoordinator *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [YTKACEEdgeBackCoordinator new];
        __weak YTKACEEdgeBackCoordinator *weakShared = shared;
        YTKACETouchCountChanged = ^{
            YTKACEEdgeBackCoordinator *coordinator = weakShared;
            // a second touch since arming: the offer is over, and its notice goes
            if (coordinator.exitArmedAt != nil && YTKACETouchCount > coordinator.exitArmedTouch + 1) {
                coordinator.exitArmedAt = nil;
                YTKACEHideNotice();
            }
        };
    });
    return shared;
}

// "Swipe back again to exit" holds only within the time window and only if this swipe is
// the very next touch after the one that armed it.
- (BOOL)exitArmedNow {
    return self.exitArmedAt != nil && -self.exitArmedAt.timeIntervalSinceNow < YTKACEEdgeBackExitWindow &&
           YTKACETouchCount == self.exitArmedTouch + 1;
}

#pragma mark Back stack

// Works out what back would do now. target receives what to act on.
- (YTKACEEdgeBackAction)actionForWindow:(UIWindow *)window target:(id __strong *)target {
    *target = nil;
    if (window == nil || !YTKACEEdgeBackEnabled()) return YTKACEEdgeBackActionNone;

    // 1. keyboard: only while a text field really is being edited (a
    // remembered "keyboard shown" flag can miss the hide notification during
    // rotation and then swallow every back swipe)
    if (self.keyboardShown) {
        UIResponder *responder = YTKACEEdgeSend(window, @"firstResponder");
        if (responder != nil && responder.isFirstResponder &&
            [responder conformsToProtocol:@protocol(UITextInput)]) {
            *target = responder;
            return YTKACEEdgeBackActionKeyboard;
        }
    }

    // 2. full screen
    UIView *overlayView = YTKACEEdgeVisiblePlayerOverlay(window);
    if (YTKACEEdgePlayerIsFullscreen(overlayView)) {
        *target = overlayView;
        return YTKACEEdgeBackActionExitFullscreen;
    }

    // 3. something shown on top
    UIViewController *root = window.rootViewController;
    UIViewController *top = YTKACEEdgeTopPresented(root);
    if (top != nil && top != root) {
        NSString *name = NSStringFromClass(top.class);
        BOOL system = [name containsString:@"Keyboard"] || [name containsString:@"PictureInPicture"] ||
            [name hasPrefix:@"_UI"];
        if ([top isKindOfClass:UIAlertController.class]) {
            UIAlertAction *cancel = YTKACEEdgeCancelAction((UIAlertController *)top);
            if (cancel == nil) return YTKACEEdgeBackActionNone;  // has to be answered
            *target = top;
            return YTKACEEdgeBackActionCancelAlert;
        }
        if (!system) {
            UINavigationController *navigation = nil;
            YTKACEEdgeFindNavigation(top, &navigation, 0);
            if (navigation != nil) {
                *target = navigation;
                return YTKACEEdgeBackActionPopPresented;
            }
            *target = top;
            return YTKACEEdgeBackActionDismissPresented;
        }
    }

    // 4. watch page
    UIViewController *watchLayer = YTKACEEdgeExpandedWatchLayer(window);
    if (YTKACEEdgeWatchExpanded(overlayView) || watchLayer != nil) {
        UIControl *close = YTKACEEdgePanelCloseButton(window);
        if (close != nil) {
            *target = close;
            return YTKACEEdgeBackActionClosePanel;
        }
        UIControl *collapse = overlayView != nil ? YTKACEEdgeCollapseButton(overlayView) : nil;
        if (collapse != nil) {
            *target = collapse;
            return YTKACEEdgeBackActionCollapseWatch;
        }
        // still loading: no controls yet, ask the watch page itself
        if (watchLayer != nil) {
            *target = watchLayer;
            return YTKACEEdgeBackActionCollapseWatch;
        }
        // The watch page covers everything; going back under it would
        // change something the user can't see.
        return YTKACEEdgeBackActionNone;
    }

    // 5. previous page
    UINavigationController *navigation = nil;
    YTKACEEdgeFindNavigation(root, &navigation, 0);
    if (navigation != nil) {
        *target = navigation;
        return YTKACEEdgeBackActionPop;
    }
    UIControl *back = YTKACEEdgeBackButton(window, window);
    if (back != nil) {
        *target = back;
        return YTKACEEdgeBackActionBackButton;
    }

    // 6. another tab
    NSString *selected = YTKACESelectedPivotIdentifierInWindow(window);
    NSString *start = YTKACEStartPivotIdentifier();
    if (selected.length != 0 && start.length != 0 &&
        [selected caseInsensitiveCompare:start] != NSOrderedSame) {
        *target = window;
        return YTKACEEdgeBackActionStartTab;
    }

    // 7. a chip on Home
    if (YTKACEHomeChipCanReturnToAll(window)) {
        *target = window;
        return YTKACEEdgeBackActionAllChip;
    }

    // 8. leave the app
    if (YTKACEFeatureEnabled(YTKACEEdgeBackExitKey) && window.isKeyWindow) {
        *target = window;
        return YTKACEEdgeBackActionExitApp;
    }
    return YTKACEEdgeBackActionNone;
}

- (void)performAction:(YTKACEEdgeBackAction)action target:(id)target {
    if (action != YTKACEEdgeBackActionExitApp && self.exitArmedAt != nil) {
        self.exitArmedAt = nil;
        YTKACEHideNotice();
    }
    switch (action) {
        case YTKACEEdgeBackActionKeyboard:
            if ([target isKindOfClass:UIResponder.class] && [target resignFirstResponder]) break;
            [UIApplication.sharedApplication sendAction:@selector(resignFirstResponder) to:nil from:nil forEvent:nil];
            break;
        case YTKACEEdgeBackActionExitFullscreen: {
            UIView *overlayView = target;
            SEL toggle = NSSelectorFromString(@"didPressToggleFullscreen");
            UIViewController *overlay =
                YTKACEEdgeOwner(overlayView, @"YTMainAppVideoPlayerOverlayViewController");
            UIViewController *player = YTKACEEdgeOwner(overlayView, @"YTPlayerViewController");
            if ([overlay respondsToSelector:toggle]) {
                ((void (*)(id, SEL))objc_msgSend)(overlay, toggle);
            } else if ([player respondsToSelector:toggle]) {
                ((void (*)(id, SEL))objc_msgSend)(player, toggle);
            } else {
                for (UIView *button in YTKACEEdgeViewsOfClass(overlayView.window, @"YTEnterExitFullscreenButtonView")) {
                    UIControl *control = YTKACEEdgeFindControl(button, ^BOOL(__unused UIControl *c) { return YES; }, 0);
                    [control sendActionsForControlEvents:UIControlEventTouchUpInside];
                    if (control != nil) break;
                }
            }
            break;
        }
        case YTKACEEdgeBackActionCancelAlert: {
            UIAlertController *alert = target;
            UIAlertAction *cancel = YTKACEEdgeCancelAction(alert);
            void (^handler)(UIAlertAction *) = nil;
            @try {
                handler = [cancel valueForKey:@"handler"];
            } @catch (__unused NSException *exception) {
            }
            [alert dismissViewControllerAnimated:YES completion:^{
                if (handler != nil) handler(cancel);
            }];
            break;
        }
        case YTKACEEdgeBackActionPopPresented:
        case YTKACEEdgeBackActionPop:
            [(UINavigationController *)target popViewControllerAnimated:YES];
            break;
        case YTKACEEdgeBackActionDismissPresented:
            [(UIViewController *)target dismissViewControllerAnimated:YES completion:nil];
            break;
        case YTKACEEdgeBackActionCollapseWatch:
            if (![target isKindOfClass:UIControl.class]) {
                SEL collapse = NSSelectorFromString(@"collapseWatchWithCompletion:");
                if ([target respondsToSelector:collapse]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(target, collapse, nil);
                }
                break;
            }
            [(UIControl *)target sendActionsForControlEvents:UIControlEventTouchUpInside];
            break;
        case YTKACEEdgeBackActionClosePanel:
        case YTKACEEdgeBackActionBackButton:
            [(UIControl *)target sendActionsForControlEvents:UIControlEventTouchUpInside];
            break;
        case YTKACEEdgeBackActionStartTab:
            YTKACESelectStartPivotInWindow(target);
            break;
        case YTKACEEdgeBackActionAllChip:
            YTKACEHomeChipReturnToAll();
            break;
        case YTKACEEdgeBackActionExitApp:
            if ([self exitArmedNow]) {
                self.exitArmedAt = nil;
                // same as pressing the home button: YouTube goes to the background.
                // Let the arrow finish and the finger lift first.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    SEL suspend = NSSelectorFromString(@"suspend");
                    UIApplication *application = UIApplication.sharedApplication;
                    BOOL can = [application respondsToSelector:suspend];
                    YTKACEDebugLog(@"edge-back", @"exit: suspend available=%d", can);
                    if (can) ((void (*)(id, SEL))objc_msgSend)(application, suspend);
                });
            } else {
                self.exitArmedAt = [NSDate date];
                self.exitArmedTouch = YTKACETouchCount;
                YTKACEShowNotice(YTKACELocalized(@"Swipe back again to exit"));
            }
            break;
        case YTKACEEdgeBackActionNone:
            break;
    }
    YTKACEDebugLog(@"edge-back", @"action=%ld target=%@", (long)action, NSStringFromClass([target class]));
}

#pragma mark Gesture recognizer delegate

- (BOOL)isOurs:(UIGestureRecognizer *)recognizer {
    return [recognizer isKindOfClass:YTKACEEdgeBackPanGestureRecognizer.class];
}

// Rotating the screen or switching to and from full screen while a finger is
// down can lose that finger's end: the recognizer then thinks the finger is
// still on the screen, refuses every new one, and the back swipe is dead until
// the app restarts. When a new touch starts and none of the touches the
// recognizer holds is still on the screen, reset it.
static BOOL YTKACEEdgeRecognizerBusy(UIGestureRecognizer *recognizer) {
    UIGestureRecognizerState state = recognizer.state;
    return recognizer.numberOfTouches > 0 || state == UIGestureRecognizerStateBegan ||
        state == UIGestureRecognizerStateChanged;
}

- (void)resetRecognizer:(UIGestureRecognizer *)recognizer why:(NSString *)why {
    YTKACEDebugLog(@"edge-back", @"reset (%@) state=%ld touches=%lu", why, (long)recognizer.state,
                   (unsigned long)recognizer.numberOfTouches);
    recognizer.enabled = NO;
    recognizer.enabled = YES;
    YTKACEEdgeBackPanGestureRecognizer *pan = (YTKACEEdgeBackPanGestureRecognizer *)recognizer;
    [self hideArrowCommitted:NO fromLeft:pan.fromLeft];
    self.plannedAction = YTKACEEdgeBackActionNone;
    self.activeTouch = nil;
}

- (void)resetIfStale:(UIGestureRecognizer *)recognizer event:(UIEvent *)event {
    if (!YTKACEEdgeRecognizerBusy(recognizer) || event.allTouches.count == 0) return;
    // The finger it followed has lifted or is gone, yet it still counts it.
    UITouch *active = self.activeTouch;
    if (active == nil || active.phase == UITouchPhaseEnded || active.phase == UITouchPhaseCancelled ||
        ![event.allTouches containsObject:active]) {
        [self resetRecognizer:recognizer why:@"finger gone"];
        return;
    }
    // Every finger on the screen has just come down: a finger the recognizer
    // really holds would show up here as moving, resting or lifting.
    for (UITouch *touch in event.allTouches) {
        if (touch.phase != UITouchPhaseBegan) return;
    }
    [self resetRecognizer:recognizer why:@"all new"];
}

// After a swipe ends the recognizer should be idle with no finger. If not,
// clear it now rather than wait for the next touch.
- (void)checkIdleSoon:(UIGestureRecognizer *)recognizer {
    __weak UIGestureRecognizer *weakRecognizer = recognizer;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIGestureRecognizer *strong = weakRecognizer;
        if (strong == nil || !YTKACEEdgeRecognizerBusy(strong)) return;
        UITouch *active = self.activeTouch;
        if (active != nil && active.phase != UITouchPhaseEnded && active.phase != UITouchPhaseCancelled) {
            return;  // a new swipe already started
        }
        [self resetRecognizer:strong why:@"not idle after end"];
    });
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveEvent:(UIEvent *)event {
    if ([self isOurs:recognizer] && event.type == UIEventTypeTouches) {
        [self resetIfStale:recognizer event:event];
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    UIWindow *window = (UIWindow *)recognizer.view;
    if (![window isKindOfClass:UIWindow.class] || !YTKACEEdgeBackEnabled()) return NO;
    CGPoint point = [touch locationInView:window];
    const CGFloat width = CGRectGetWidth(window.bounds);
    const BOOL nearEdge = point.x <= 80.0 || point.x >= width - 80.0;
    if (recognizer.numberOfTouches > 0) {
        if (nearEdge) {
            YTKACEDebugLog(@"edge-back", @"refuse x=%.0f: holding %lu touch(es) state=%ld", point.x,
                           (unsigned long)recognizer.numberOfTouches, (long)recognizer.state);
        }
        return NO;
    }
    const NSInteger sides = YTKACEEdgeBackSides();
    const CGFloat leftZone = YTKACEEdgeBackZone(window, YES);
    const CGFloat rightZone = YTKACEEdgeBackZone(window, NO);
    BOOL left = sides != 2 && point.x <= leftZone;
    BOOL right = sides != 1 && point.x >= width - rightZone;
    if (!left && !right) {
        if (nearEdge) {
            YTKACEDebugLog(@"edge-back", @"refuse x=%.0f: outside zone (width=%.0f zones=%.0f/%.0f sides=%ld)",
                           point.x, width, leftZone, rightZone, (long)sides);
        }
        return NO;
    }
    id target = nil;
    YTKACEEdgeBackAction action = [self actionForWindow:window target:&target];
    YTKACEDebugLog(@"edge-back", @"touch %@ action=%ld target=%@ window=%@ %@",
                   left ? @"left" : @"right", (long)action, NSStringFromClass([target class]),
                   NSStringFromClass(window.class), NSStringFromCGRect(window.bounds));
    if (action == YTKACEEdgeBackActionNone) return NO;
    YTKACEEdgeBackPanGestureRecognizer *pan = (YTKACEEdgeBackPanGestureRecognizer *)recognizer;
    pan.fromLeft = left;
    pan.startY = point.y;
    self.plannedAction = action;
    self.plannedWindow = window;
    self.activeTouch = touch;
    return YES;
}

// Only a sideways drag toward the middle of the screen; anything else (like
// the brightness and volume swipes along the edge) fails at once.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (![self isOurs:recognizer]) return NO;
    if (self.plannedWindow != recognizer.view) {
        YTKACEDebugLog(@"edge-back", @"no begin: planned window changed");
        return NO;
    }
    YTKACEEdgeBackPanGestureRecognizer *pan = (YTKACEEdgeBackPanGestureRecognizer *)recognizer;
    CGPoint translation = [pan translationInView:pan.view];
    CGPoint velocity = [pan velocityInView:pan.view];
    CGFloat inward = pan.fromLeft ? translation.x : -translation.x;
    CGFloat inwardVelocity = pan.fromLeft ? velocity.x : -velocity.x;
    BOOL begin = !(inward <= 0.0 && inwardVelocity <= 0.0) &&
        (fabs(translation.x) >= fabs(translation.y) * 0.8 || fabs(velocity.x) >= fabs(velocity.y));
    YTKACEDebugLog(@"edge-back", @"%@ %@ move=(%.0f,%.0f) speed=(%.0f,%.0f)", begin ? @"begin" : @"no begin",
                   pan.fromLeft ? @"left" : @"right", translation.x, translation.y, velocity.x, velocity.y);
    return begin;
}

- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)recognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return NO;
}

// Everything else that saw this touch waits until the back swipe has failed.
- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)recognizer
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return ![self isOurs:other];
}

- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)recognizer
    shouldRequireFailureOfGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return NO;
}

#pragma mark Following the finger

- (void)panned:(YTKACEEdgeBackPanGestureRecognizer *)pan {
    UIWindow *window = (UIWindow *)pan.view;
    CGPoint translation = [pan translationInView:window];
    CGFloat inward = pan.fromLeft ? translation.x : -translation.x;
    // Set in the back gesture settings (default 48 pt, 0.75 of the old 64 pt).
    const CGFloat commitDistance = YTKACEEdgeBackTriggerDistance();
    CGFloat y = [pan locationInView:window].y;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            if (self.arrow == nil) self.arrow = [YTKACEBackArrowView new];
            if (self.haptic == nil) {
                self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            }
            [self.haptic prepare];
            [self.arrow.layer removeAllAnimations];
            self.arrow.armed = NO;
            [self.arrow pointLeft:pan.fromLeft];
            [window addSubview:self.arrow];
            [self.arrow updateWithProgress:inward / commitDistance fromLeft:pan.fromLeft y:y inView:window];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            BOOL armed = inward >= commitDistance;
            if (armed != self.arrow.armed) {
                self.arrow.armed = armed;
                if (armed) [self.haptic impactOccurred];
            }
            [self.arrow updateWithProgress:inward / commitDistance fromLeft:pan.fromLeft y:y inView:window];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            CGFloat velocity = [pan velocityInView:window].x * (pan.fromLeft ? 1.0 : -1.0);
            BOOL commit = inward >= commitDistance ||
                (velocity >= YTKACEEdgeBackFling && inward >= MIN(YTKACEEdgeBackFlingMin, commitDistance));
            // drifted back toward the edge after arming: cancelled, like Android
            if (velocity < -300.0 && inward < commitDistance * 1.5) commit = NO;
            YTKACEDebugLog(@"edge-back", @"end %@ inward=%.0f speed=%.0f commit=%d",
                           pan.fromLeft ? @"left" : @"right", inward, velocity, commit);
            [self hideArrowCommitted:commit fromLeft:pan.fromLeft];
            if (commit) {
                // the screen may have changed since the finger went down
                id target = nil;
                YTKACEEdgeBackAction action = [self actionForWindow:window target:&target];
                [self performAction:action target:target];
            }
            self.plannedAction = YTKACEEdgeBackActionNone;
            [self checkIdleSoon:pan];
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            YTKACEDebugLog(@"edge-back", @"cancelled %@ state=%ld", pan.fromLeft ? @"left" : @"right",
                           (long)pan.state);
            [self hideArrowCommitted:NO fromLeft:pan.fromLeft];
            self.plannedAction = YTKACEEdgeBackActionNone;
            [self checkIdleSoon:pan];
            break;
        default:
            break;
    }
}

- (void)hideArrowCommitted:(BOOL)committed fromLeft:(BOOL)left {
    YTKACEBackArrowView *arrow = self.arrow;
    if (arrow.superview == nil) return;
    [UIView animateWithDuration:committed ? 0.18 : 0.22
                          delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        CGPoint center = arrow.center;
        center.x += (left ? -1.0 : 1.0) * (committed ? 0.0 : 40.0);
        arrow.center = center;
        arrow.transform = committed ? CGAffineTransformMakeScale(1.15, 1.15) : CGAffineTransformMakeScale(0.6, 0.6);
        arrow.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        if (arrow.alpha < 0.01) [arrow removeFromSuperview];
    }];
}

#pragma mark Windows and keyboard

- (void)attachToWindow:(UIWindow *)window {
    if (![window isKindOfClass:UIWindow.class]) return;
    if (objc_getAssociatedObject(window, YTKACEEdgeBackAttachedKey) != nil) return;
    NSString *name = NSStringFromClass(window.class);
    if ([name containsString:@"Keyboard"] || [name containsString:@"TextEffects"]) return;
    YTKACEEdgeBackPanGestureRecognizer *pan =
        [[YTKACEEdgeBackPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
    pan.maximumNumberOfTouches = 1;
    pan.delegate = self;
    pan.cancelsTouchesInView = YES;
    pan.delaysTouchesBegan = NO;
    [window addGestureRecognizer:pan];
    objc_setAssociatedObject(window, YTKACEEdgeBackAttachedKey, pan, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [YTKACESwipeTapGuard installOnWindow:window];
    [window addGestureRecognizer:[YTKACETouchCounter new]];
    if (self.recognizers == nil) self.recognizers = [NSHashTable weakObjectsHashTable];
    [self.recognizers addObject:pan];
}

// Leaving the app and coming back cancel touches; make sure no
// recognizer is left holding a finger that is gone.
- (void)resetAll:(NSNotification *)notification {
    for (UIGestureRecognizer *recognizer in self.recognizers.allObjects) {
        if (recognizer.state == UIGestureRecognizerStatePossible && recognizer.numberOfTouches == 0) continue;
        [self resetRecognizer:recognizer why:notification.name];
    }
    [self hideArrowCommitted:NO fromLeft:YES];
    self.plannedAction = YTKACEEdgeBackActionNone;
    self.activeTouch = nil;
}

- (void)windowChanged:(NSNotification *)notification {
    [self attachToWindow:notification.object];
}

- (void)keyboardShown:(__unused NSNotification *)notification {
    self.keyboardShown = YES;
}

- (void)keyboardHidden:(__unused NSNotification *)notification {
    self.keyboardShown = NO;
}

@end

BOOL YTKACEEdgeBackClaimsPoint(UIView *view, CGPoint point) {
    if (view == nil || !YTKACEEdgeBackEnabled()) return NO;
    UIWindow *window = view.window;
    if (window == nil || objc_getAssociatedObject(window, YTKACEEdgeBackAttachedKey) == nil) return NO;
    CGPoint inWindow = [view convertPoint:point toView:window];
    const NSInteger sides = YTKACEEdgeBackSides();
    BOOL left = sides != 2 && inWindow.x <= YTKACEEdgeBackZone(window, YES);
    BOOL right = sides != 1 && inWindow.x >= CGRectGetWidth(window.bounds) - YTKACEEdgeBackZone(window, NO);
    if (!left && !right) return NO;
    id target = nil;
    return [YTKACEEdgeBackCoordinator.shared actionForWindow:window target:&target] != YTKACEEdgeBackActionNone;
}

void YTKACEInstallEdgeBackHooks(void) {
    YTKACEEdgeBackCoordinator *coordinator = YTKACEEdgeBackCoordinator.shared;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIWindowDidBecomeKeyNotification, UIWindowDidBecomeVisibleNotification]) {
        [center addObserver:coordinator selector:@selector(windowChanged:) name:name object:nil];
    }
    // (rotation is covered by resetIfStale: tilting the phone mid-swipe must not cancel it)
    for (NSNotificationName name in @[UIApplicationWillResignActiveNotification,
                                      UIApplicationDidBecomeActiveNotification]) {
        [center addObserver:coordinator selector:@selector(resetAll:) name:name object:nil];
    }
    [center addObserver:coordinator selector:@selector(keyboardShown:)
                   name:UIKeyboardDidShowNotification object:nil];
    [center addObserver:coordinator selector:@selector(keyboardHidden:)
                   name:UIKeyboardWillHideNotification object:nil];
}
