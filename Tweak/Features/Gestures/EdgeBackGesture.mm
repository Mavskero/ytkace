#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Swiping in from the left or right edge of the screen goes back. It wins over
// every other gesture that starts at the edge (seek, brightness and volume
// swipes on the player, feed carousels, the Home chip swipe), in this order:
//   1. full-screen video: leave full screen
//   2. a sheet or page presented on top: go back inside it, or close it
//   3. the watch page: shrink it to the miniplayer
//   4. a pushed page: pop it
// When none of these apply the swipe isn't claimed and the touch goes on to
// whatever is under the finger.

static NSString *const YTKACEEdgeBackKey = @"YTKACE.Preference.Gestures.EdgeBack";
static const CGFloat YTKACEEdgeBackZone = 24.0;
static const CGFloat YTKACEEdgeBackDistance = 40.0;
static const CGFloat YTKACEEdgeBackVelocity = 350.0;
static const void *YTKACEEdgeBackAttachedKey = &YTKACEEdgeBackAttachedKey;

typedef NS_ENUM(NSInteger, YTKACEEdgeBackAction) {
    YTKACEEdgeBackActionNone = 0,
    YTKACEEdgeBackActionExitFullscreen,
    YTKACEEdgeBackActionPopPresented,
    YTKACEEdgeBackActionDismissPresented,
    YTKACEEdgeBackActionCollapseWatch,
    YTKACEEdgeBackActionPop,
    YTKACEEdgeBackActionBackButton,
};

static BOOL YTKACEEdgeBackEnabled(void) {
    return YTKACEMasterEnabled() && YTKACEFeatureEnabled(YTKACEEdgeBackKey);
}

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

static void YTKACEEdgeCollectViews(UIView *root, Class cls, NSMutableArray<UIView *> *found, NSUInteger depth) {
    if (root == nil || depth > 60 || root.hidden) return;
    if ([root isKindOfClass:cls]) [found addObject:root];
    for (UIView *subview in root.subviews) YTKACEEdgeCollectViews(subview, cls, found, depth + 1);
}

// The watch page player's overlay that is on screen, if any.
static UIView *YTKACEEdgeVisiblePlayerOverlay(UIWindow *window) {
    Class cls = NSClassFromString(@"YTMainAppVideoPlayerOverlayView");
    if (cls == Nil || window == nil) return nil;
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    YTKACEEdgeCollectViews(window, cls, found, 0);
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    for (UIView *view in found) {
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
    // older builds: the player fills the whole landscape window
    UIWindow *window = overlayView.window;
    CGRect frame = [overlayView convertRect:overlayView.bounds toView:window];
    return CGRectGetWidth(window.bounds) > CGRectGetHeight(window.bounds) &&
        CGRectGetWidth(frame) >= CGRectGetWidth(window.bounds) * 0.9 &&
        CGRectGetHeight(frame) >= CGRectGetHeight(window.bounds) * 0.9;
}

static UIControl *YTKACEEdgeFindControl(UIView *root, BOOL (^match)(UIControl *control), NSUInteger depth) {
    if (root == nil || depth > 40) return nil;
    if ([root isKindOfClass:UIControl.class] && match((UIControl *)root)) return (UIControl *)root;
    for (UIView *subview in root.subviews) {
        UIControl *found = YTKACEEdgeFindControl(subview, match, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static UIControl *YTKACEEdgeExitFullscreenButton(UIView *root) {
    Class cls = NSClassFromString(@"YTEnterExitFullscreenButtonView");
    if (cls == Nil) return nil;
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    YTKACEEdgeCollectViews(root, cls, found, 0);
    for (UIView *view in found) {
        UIControl *control = YTKACEEdgeFindControl(view, ^BOOL(__unused UIControl *c) { return YES; }, 0);
        if (control != nil) return control;
    }
    return nil;
}

static BOOL YTKACEEdgeTextMeansBack(NSString *text) {
    if (text.length == 0) return NO;
    static NSSet<NSString *> *labels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        labels = [NSSet setWithArray:@[@"back", @"navigate up", @"返回", @"後退", @"上一頁",
                                       @"戻る", @"뒤로", @"zurück", @"retour", @"atrás", @"volver",
                                       @"indietro", @"voltar", @"назад", @"geri", @"wstecz",
                                       @"quay lại", @"رجوع"]];
    });
    return [labels containsObject:text.lowercaseString];
}

static UIControl *YTKACEEdgeCollapseButton(UIView *overlayView) {
    // the chevron at the top left of the watch page player
    Class controlsClass = NSClassFromString(@"YTMainAppControlsOverlayView");
    if (controlsClass != Nil) {
        NSMutableArray<UIView *> *controls = [NSMutableArray array];
        YTKACEEdgeCollectViews(overlayView, controlsClass, controls, 0);
        for (UIView *view in controls) {
            id button = YTKACEEdgeSend(view, @"watchCollapseButton");
            if ([button isKindOfClass:UIControl.class]) return button;
        }
    }
    return YTKACEEdgeFindControl(overlayView, ^BOOL(UIControl *control) {
        NSString *identifier = control.accessibilityIdentifier.lowercaseString ?: @"";
        NSString *label = control.accessibilityLabel.lowercaseString ?: @"";
        return [identifier containsString:@"collapse"] || [identifier containsString:@"minimi"] ||
            [label containsString:@"minimi"] || [label containsString:@"collapse"] ||
            [label containsString:@"最小化"] || [label containsString:@"收起"];
    }, 0);
}

// The watch page fills the screen in portrait (not the miniplayer).
static BOOL YTKACEEdgeWatchExpanded(UIView *overlayView) {
    if (overlayView == nil) return NO;
    UIWindow *window = overlayView.window;
    CGRect frame = [overlayView convertRect:overlayView.bounds toView:window];
    return CGRectGetWidth(frame) >= CGRectGetWidth(window.bounds) * 0.9 &&
        CGRectGetMinY(frame) <= CGRectGetHeight(window.bounds) * 0.3;
}

static UIViewController *YTKACEEdgeTopPresented(UIViewController *root) {
    UIViewController *top = root;
    while (top.presentedViewController != nil && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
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
        if (navigation.viewControllers.count > 1) *best = navigation;
    }
    for (UIViewController *child in controller.childViewControllers) {
        YTKACEEdgeFindNavigation(child, best, depth + 1);
    }
}

static UIControl *YTKACEEdgeBackButton(UIWindow *window) {
    return YTKACEEdgeFindControl(window, ^BOOL(UIControl *control) {
        if (!YTKACEEdgeViewVisible(control) || !control.enabled) return NO;
        CGRect frame = [control convertRect:control.bounds toView:window];
        if (CGRectGetMinY(frame) > 160.0 || CGRectGetMinX(frame) > CGRectGetWidth(window.bounds) * 0.3) return NO;
        NSString *identifier = control.accessibilityIdentifier.lowercaseString ?: @"";
        return YTKACEEdgeTextMeansBack(control.accessibilityLabel) ||
            [identifier isEqualToString:@"back"] || [identifier hasSuffix:@"back_button"] ||
            [identifier hasSuffix:@"backbutton"];
    }, 0);
}

@interface YTKACEEdgeBackCoordinator : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, assign) YTKACEEdgeBackAction plannedAction;
@property(nonatomic, weak) id plannedTarget;
@property(nonatomic, weak) UIWindow *plannedWindow;
+ (instancetype)shared;
@end

@implementation YTKACEEdgeBackCoordinator

+ (instancetype)shared {
    static YTKACEEdgeBackCoordinator *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [YTKACEEdgeBackCoordinator new]; });
    return shared;
}

- (YTKACEEdgeBackAction)actionForWindow:(UIWindow *)window target:(id __strong *)target {
    *target = nil;
    if (window == nil || !YTKACEEdgeBackEnabled()) return YTKACEEdgeBackActionNone;

    UIView *overlayView = YTKACEEdgeVisiblePlayerOverlay(window);
    if (YTKACEEdgePlayerIsFullscreen(overlayView)) {
        *target = overlayView;
        return YTKACEEdgeBackActionExitFullscreen;
    }

    UIViewController *root = window.rootViewController;
    UIViewController *top = YTKACEEdgeTopPresented(root);
    if (top != nil && top != root && ![top isKindOfClass:UIAlertController.class]) {
        NSString *name = NSStringFromClass(top.class);
        BOOL skip = [name containsString:@"Keyboard"] || [name containsString:@"PictureInPicture"];
        if (!skip) {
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

    if (YTKACEEdgeWatchExpanded(overlayView)) {
        UIControl *collapse = YTKACEEdgeCollapseButton(overlayView);
        if (collapse != nil) {
            *target = collapse;
            return YTKACEEdgeBackActionCollapseWatch;
        }
        // The watch page covers everything; popping the page under it
        // would change something the user can't see.
        return YTKACEEdgeBackActionNone;
    }

    UINavigationController *navigation = nil;
    YTKACEEdgeFindNavigation(root, &navigation, 0);
    if (navigation != nil) {
        *target = navigation;
        return YTKACEEdgeBackActionPop;
    }
    UIControl *back = YTKACEEdgeBackButton(window);
    if (back != nil) {
        *target = back;
        return YTKACEEdgeBackActionBackButton;
    }
    return YTKACEEdgeBackActionNone;
}

static BOOL YTKACEEdgePointInZone(UIWindow *window, CGPoint point) {
    if (window == nil) return NO;
    const CGFloat width = CGRectGetWidth(window.bounds);
    return point.x <= YTKACEEdgeBackZone || point.x >= width - YTKACEEdgeBackZone;
}

- (BOOL)isOurs:(UIGestureRecognizer *)recognizer {
    return objc_getAssociatedObject(recognizer, YTKACEEdgeBackAttachedKey) != nil;
}

- (BOOL)isNativePop:(UIGestureRecognizer *)recognizer {
    NSString *name = NSStringFromClass(recognizer.class);
    NSString *delegate = NSStringFromClass([recognizer.delegate class]);
    return [name containsString:@"ParallaxTransition"] ||
        [delegate containsString:@"NavigationInteractiveTransition"];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    UIWindow *window = (UIWindow *)recognizer.view;
    if (![window isKindOfClass:UIWindow.class]) return NO;
    if (!YTKACEEdgePointInZone(window, [touch locationInView:window])) return NO;
    id target = nil;
    YTKACEEdgeBackAction action = [self actionForWindow:window target:&target];
    self.plannedAction = action;
    self.plannedTarget = target;
    self.plannedWindow = window;
    return action != YTKACEEdgeBackActionNone;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    return self.plannedAction != YTKACEEdgeBackActionNone && self.plannedWindow == recognizer.view;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return NO;
}

// Everything else that saw this touch waits until the edge swipe fails. The
// one exception is UIKit's own swipe-back on a navigation stack: when the
// planned action is a plain pop it is the same thing with a live animation.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    if ([self isOurs:other]) return NO;
    if ([self isNativePop:other] && self.plannedAction == YTKACEEdgeBackActionPop) return NO;
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer
    shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)other {
    return [self isNativePop:other] && self.plannedAction == YTKACEEdgeBackActionPop;
}

- (void)edgePanned:(UIScreenEdgePanGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateEnded) return;
    UIView *view = recognizer.view;
    CGPoint translation = [recognizer translationInView:view];
    CGPoint velocity = [recognizer velocityInView:view];
    const BOOL fromLeft = recognizer.edges & UIRectEdgeLeft;
    const CGFloat inward = fromLeft ? translation.x : -translation.x;
    const CGFloat inwardVelocity = fromLeft ? velocity.x : -velocity.x;
    if (inward < YTKACEEdgeBackDistance && inwardVelocity < YTKACEEdgeBackVelocity) return;
    if (fabs(translation.y) > fabs(translation.x) * 1.5) return;
    [self performPlannedAction];
}

- (void)performPlannedAction {
    YTKACEEdgeBackAction action = self.plannedAction;
    id target = self.plannedTarget;
    self.plannedAction = YTKACEEdgeBackActionNone;
    self.plannedTarget = nil;
    if (target == nil) return;
    switch (action) {
        case YTKACEEdgeBackActionExitFullscreen: {
            UIView *overlayView = target;
            UIViewController *overlay =
                YTKACEEdgeOwner(overlayView, @"YTMainAppVideoPlayerOverlayViewController");
            SEL toggle = NSSelectorFromString(@"didPressToggleFullscreen");
            if ([overlay respondsToSelector:toggle]) {
                ((void (*)(id, SEL))objc_msgSend)(overlay, toggle);
            } else {
                UIViewController *player = YTKACEEdgeOwner(overlayView, @"YTPlayerViewController");
                if ([player respondsToSelector:toggle]) {
                    ((void (*)(id, SEL))objc_msgSend)(player, toggle);
                } else {
                    [YTKACEEdgeExitFullscreenButton(overlayView.window)
                        sendActionsForControlEvents:UIControlEventTouchUpInside];
                }
            }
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
        case YTKACEEdgeBackActionBackButton:
            [(UIControl *)target sendActionsForControlEvents:UIControlEventTouchUpInside];
            break;
        case YTKACEEdgeBackActionNone:
            break;
    }
    YTKACEDebugLog(@"edge-back", @"action=%ld target=%@", (long)action, NSStringFromClass([target class]));
}

- (void)attachToWindow:(UIWindow *)window {
    if (![window isKindOfClass:UIWindow.class]) return;
    if (objc_getAssociatedObject(window, YTKACEEdgeBackAttachedKey) != nil) return;
    NSString *name = NSStringFromClass(window.class);
    if ([name containsString:@"Keyboard"] || [name containsString:@"TextEffects"]) return;
    NSMutableArray *recognizers = [NSMutableArray array];
    for (NSNumber *edge in @[@(UIRectEdgeLeft), @(UIRectEdgeRight)]) {
        UIScreenEdgePanGestureRecognizer *pan =
            [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(edgePanned:)];
        pan.edges = (UIRectEdge)edge.unsignedIntegerValue;
        pan.delegate = self;
        pan.cancelsTouchesInView = YES;
        objc_setAssociatedObject(pan, YTKACEEdgeBackAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
        [recognizers addObject:pan];
    }
    objc_setAssociatedObject(window, YTKACEEdgeBackAttachedKey, recognizers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)windowChanged:(NSNotification *)notification {
    [self attachToWindow:notification.object];
}

@end

BOOL YTKACEEdgeBackClaimsPoint(UIView *view, CGPoint point) {
    if (view == nil || !YTKACEEdgeBackEnabled()) return NO;
    UIWindow *window = view.window;
    if (window == nil || objc_getAssociatedObject(window, YTKACEEdgeBackAttachedKey) == nil) return NO;
    CGPoint inWindow = [view convertPoint:point toView:window];
    if (!YTKACEEdgePointInZone(window, inWindow)) return NO;
    id target = nil;
    return [YTKACEEdgeBackCoordinator.shared actionForWindow:window target:&target] != YTKACEEdgeBackActionNone;
}

void YTKACEInstallEdgeBackHooks(void) {
    YTKACEEdgeBackCoordinator *coordinator = YTKACEEdgeBackCoordinator.shared;
    for (NSNotificationName name in @[UIWindowDidBecomeKeyNotification, UIWindowDidBecomeVisibleNotification]) {
        [NSNotificationCenter.defaultCenter addObserver:coordinator
                                               selector:@selector(windowChanged:)
                                                   name:name
                                                 object:nil];
    }
}
