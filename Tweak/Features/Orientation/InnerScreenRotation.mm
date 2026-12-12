// 内屏旋转限制 (sidestore-source docs/inner-screen-rotation.md; first made for LiLite in Swift).
//
// The unfolded iPhone Duo's inner screen (like an iPad) runs apps in a resizable scene. Such a
// scene ignores the supported directions and refuses requestGeometryUpdate (UISceneErrorDomain
// 101); only -prefersInterfaceOrientationLocked (iOS 26) holds it still, and the system honours
// that only while the scene fills the screen. The getter is asked of the window's view
// controllers, so their classes get it patched, answering for the person's choice. The outer
// screen is left to the app.
//
// iOS 26 API is reached by selector, so the tweak still builds against older SDKs.

#import "InnerScreenRotation.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static InnerScreenRotationLimitProvider ISRProvider;
static BOOL ISRInstalled;
static NSInteger ISRLastChoice = -1;
static NSMutableSet<NSValue *> *ISRLockPatched;
static NSMutableSet<NSValue *> *ISRTransitionPatched;
// Per scene, weakly held.
static NSMapTable<UIWindowScene *, NSNumber *> *ISRWishes;
static NSMapTable<UIWindowScene *, NSNumber *> *ISRTurning;
static NSMapTable<UIWindowScene *, NSNumber *> *ISRFacingBefore;
static NSMapTable<UIWindowScene *, NSNumber *> *ISRSpins;
static NSHashTable<UIWindowScene *> *ISRReturning;
static NSHashTable<UIWindowScene *> *ISRForcing;
// Quarter turns between how the device is held and how a scene on that screen faces, outer [0]
// and inner [1]: the Duo's inner screen sits a quarter turn off the body the device reports
// for. -1 until learned, only while the scene is free to follow the device.
static NSInteger ISROffsets[2] = {-1, -1};
static BOOL ISRWatching;
static NSInteger ISRLastDevice = -1;

static void ISRUpdateLock(UIWindowScene *scene);

// Debugging only: launch with the environment ISR_TRACE=1 (devicectl process launch --console)
// to print what the lock answers and why.
static BOOL ISRTracing;
#define ISRTrace(...) do { if (ISRTracing) { fprintf(stderr, "[ISR] %s\n", [NSString stringWithFormat:__VA_ARGS__].UTF8String); } } while (0)

#pragma mark - Scenes

static NSArray<UIWindowScene *> *ISRScenes(void) {
    NSMutableArray<UIWindowScene *> *scenes = [NSMutableArray array];
    UIApplication *app = UIApplication.sharedApplication;
    if (app == nil) return scenes;
    for (UIScene *scene in app.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) [scenes addObject:(UIWindowScene *)scene];
    }
    return scenes;
}

static BOOL ISRIsInner(UIWindowScene *scene) {
    CGSize size = scene.screen.bounds.size;
    return MIN(size.width, size.height) >= 600.0;
}

static UIWindow *ISRKeyWindow(UIWindowScene *scene) {
    if (scene == nil) return nil;
    for (UIWindow *window in scene.windows) {
        if (window.isKeyWindow) return window;
    }
    return scene.windows.firstObject;
}

static UIWindow *ISRActiveWindow(void) {
    NSArray<UIWindowScene *> *scenes = ISRScenes();
    for (UIWindowScene *scene in scenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive) return ISRKeyWindow(scene);
    }
    return ISRKeyWindow(scenes.firstObject);
}

static UIInterfaceOrientation ISRFacing(UIWindowScene *scene) {
    if (@available(iOS 16.0, *)) return scene.effectiveGeometry.interfaceOrientation;
    return UIInterfaceOrientationUnknown;
}

static UIInterfaceOrientationMask ISRMask(UIInterfaceOrientation orientation) {
    if (orientation == UIInterfaceOrientationUnknown) return 0;
    return (UIInterfaceOrientationMask)(1 << orientation);
}

static NSInteger ISRChoice(void) {
    return ISRProvider != nil ? ISRProvider() : 2;
}

/// The directions kept for the screen this window is on; 0 leaves the app alone.
static UIInterfaceOrientationMask ISRLimit(UIWindow *window) {
    UIWindowScene *scene = window.windowScene;
    if (scene == nil || !ISRIsInner(scene)) return 0;
    switch (ISRChoice()) {
        case 1: return UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown;
        case 2: return UIInterfaceOrientationMaskLandscape;
        default: return 0;
    }
}

/// The window a view controller answers for. A cover, sheet or pushed page is asked while its
/// view is still out of the window; without one it would answer "unlocked".
static UIWindow *ISRWindowFor(UIViewController *controller) {
    UIViewController *current = controller;
    while (current != nil) {
        UIWindow *window = current.viewIfLoaded.window;
        if (window != nil) return window;
        current = current.presentingViewController ?: current.parentViewController;
    }
    return ISRActiveWindow();
}

/// Lock the scene where it faces now, when that is a kept direction (a lock keeps the current
/// direction). -1 leaves the view controller's own answer.
static NSInteger ISRLockWish(UIWindow *window) {
    UIWindowScene *scene = window.windowScene;
    UIInterfaceOrientationMask limit = ISRLimit(window);
    if (scene == nil || limit == 0) return -1;
    if ([ISRTurning objectForKey:scene] != nil) return 0;
    NSNumber *last = [ISRWishes objectForKey:scene];
    UIInterfaceOrientation facing = ISRFacing(scene);
    // Between states (launch, back from the background) the scene faces no direction yet.
    if (facing == UIInterfaceOrientationUnknown) return last != nil ? last.boolValue : 0;
    // In the background or the app switcher the system lays the scene out upright for its
    // snapshot; that is not where the person holds it.
    if (scene.activationState != UISceneActivationStateForegroundActive && last != nil) return last.boolValue;
    BOOL wish = (limit & ISRMask(facing)) != 0;
    [ISRWishes setObject:@(wish) forKey:scene];
    return wish;
}

#pragma mark - Hooks

static NSValue *ISRClassKey(Class cls) {
    return [NSValue valueWithPointer:(__bridge const void *)cls];
}

static void ISRPatchLock(Class cls) {
    if (cls == Nil || [ISRLockPatched containsObject:ISRClassKey(cls)]) return;
    [ISRLockPatched addObject:ISRClassKey(cls)];
    SEL selector = NSSelectorFromString(@"prefersInterfaceOrientationLocked");
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) return;
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^BOOL(UIViewController *controller) {
        UIWindow *window = ISRWindowFor(controller);
        NSInteger wish = ISRLockWish(window);
        BOOL answer = wish >= 0 ? (BOOL)wish : original(controller, selector);
        ISRTrace(@"asked %@ window %p facing %ld active %d wish %ld -> %d", NSStringFromClass(object_getClass(controller)),
                 window, (long)ISRFacing(window.windowScene), window.windowScene.activationState == UISceneActivationStateForegroundActive,
                 (long)wish, answer);
        return answer;
    });
    class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
}

static void ISRWillTransition(UIWindow *window);
static void ISRSceneTurned(UIWindowScene *scene);

/// The root view controller hears of a turn or resize first, and its coordinator says when the
/// scene has landed.
static void ISRPatchTransition(Class cls) {
    if (cls == Nil || [ISRTransitionPatched containsObject:ISRClassKey(cls)]) return;
    [ISRTransitionPatched addObject:ISRClassKey(cls)];
    SEL selector = @selector(viewWillTransitionToSize:withTransitionCoordinator:);
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) return;
    void (*original)(id, SEL, CGSize, id) = (void (*)(id, SEL, CGSize, id))method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^(UIViewController *controller, CGSize size,
                                                    id<UIViewControllerTransitionCoordinator> coordinator) {
        UIWindow *window = controller.viewIfLoaded.window;
        if (window != nil && window.rootViewController == controller) {
            ISRWillTransition(window);
            __weak UIWindowScene *weakScene = window.windowScene;
            [coordinator animateAlongsideTransition:nil
                                         completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> context) {
                                             UIWindowScene *scene = weakScene;
                                             if (scene != nil) ISRSceneTurned(scene);
                                         }];
        }
        original(controller, selector, size, coordinator);
    });
    class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
}

/// Presented and child controllers (covers, sheets, pushed pages) of classes not seen yet are
/// asked during their transition, before any lock update reaches them: patch them as they join.
static void ISRPatchJoins(void) {
    Class base = UIViewController.class;
    SEL present = @selector(presentViewController:animated:completion:);
    Method presentMethod = class_getInstanceMethod(base, present);
    if (presentMethod != NULL) {
        void (*original)(id, SEL, UIViewController *, BOOL, id) =
            (void (*)(id, SEL, UIViewController *, BOOL, id))method_getImplementation(presentMethod);
        IMP replacement = imp_implementationWithBlock(^(UIViewController *controller, UIViewController *presented,
                                                        BOOL animated, id completion) {
            if (presented != nil) ISRPatchLock(presented.class);
            original(controller, present, presented, animated, completion);
        });
        class_replaceMethod(base, present, replacement, method_getTypeEncoding(presentMethod));
    }
    SEL addChild = @selector(addChildViewController:);
    Method addChildMethod = class_getInstanceMethod(base, addChild);
    if (addChildMethod != NULL) {
        void (*original)(id, SEL, UIViewController *) =
            (void (*)(id, SEL, UIViewController *))method_getImplementation(addChildMethod);
        IMP replacement = imp_implementationWithBlock(^(UIViewController *controller, UIViewController *child) {
            if (child != nil) ISRPatchLock(child.class);
            original(controller, addChild, child);
        });
        class_replaceMethod(base, addChild, replacement, method_getTypeEncoding(addChildMethod));
    }
}

static void ISRRefreshLock(UIViewController *controller) {
    if (controller == nil) return;
    ISRPatchLock(controller.class);
    ISRPatchTransition(controller.class);
    SEL update = NSSelectorFromString(@"setNeedsUpdateOfPrefersInterfaceOrientationLocked");
    if ([controller respondsToSelector:update]) {
        ((void (*)(id, SEL))objc_msgSend)(controller, update);
    }
    for (UIViewController *child in controller.childViewControllers) ISRRefreshLock(child);
    ISRRefreshLock(controller.presentedViewController);
}

#pragma mark - Turning with the device

// Clockwise quarter turns from portrait.
static NSInteger ISRDeviceTurns(UIDeviceOrientation device) {
    switch (device) {
        case UIDeviceOrientationPortrait: return 0;
        case UIDeviceOrientationLandscapeRight: return 1;
        case UIDeviceOrientationPortraitUpsideDown: return 2;
        case UIDeviceOrientationLandscapeLeft: return 3;
        default: return -1;
    }
}

static const UIInterfaceOrientation ISRInterfaceTurns[4] = {
    UIInterfaceOrientationPortrait, UIInterfaceOrientationLandscapeLeft,
    UIInterfaceOrientationPortraitUpsideDown, UIInterfaceOrientationLandscapeRight,
};

static NSInteger ISRInterfaceTurnsOf(UIInterfaceOrientation orientation) {
    for (NSInteger i = 0; i < 4; i++) {
        if (ISRInterfaceTurns[i] == orientation) return i;
    }
    return -1;
}

static void ISRLearn(UIWindowScene *scene) {
    NSInteger device = ISRDeviceTurns(UIDevice.currentDevice.orientation);
    NSInteger facing = ISRInterfaceTurnsOf(ISRFacing(scene));
    if (device < 0 || facing < 0) return;
    ISROffsets[ISRIsInner(scene) ? 1 : 0] = (facing - device + 4) % 4;
}

static void ISRDip(UIWindowScene *scene) {
    for (UIWindow *window in scene.windows) {
        if (window.isHidden) continue;
        CABasicAnimation *dim = [CABasicAnimation animationWithKeyPath:@"opacity"];
        dim.fromValue = @(window.layer.presentationLayer != nil ? window.layer.presentationLayer.opacity : 1.0f);
        dim.toValue = @0;
        dim.duration = 0.08;
        dim.fillMode = kCAFillModeForwards;
        dim.removedOnCompletion = NO;
        [window.layer addAnimation:dim forKey:@"innerRotation.dip"];
    }
}

/// `animate` NO only brings the windows back (no jump came).
static void ISRReveal(UIWindowScene *scene, BOOL animate, double angle) {
    BOOL motion = !UIAccessibilityIsReduceMotionEnabled();
    for (UIWindow *window in scene.windows) {
        BOOL dimmed = [window.layer animationForKey:@"innerRotation.dip"] != nil;
        float shown = window.layer.presentationLayer != nil ? window.layer.presentationLayer.opacity : 1.0f;
        [window.layer removeAnimationForKey:@"innerRotation.dip"];
        if (window.isHidden) continue;
        if (dimmed) {
            CABasicAnimation *light = [CABasicAnimation animationWithKeyPath:@"opacity"];
            light.fromValue = @(shown);
            light.toValue = @1;
            light.duration = 0.25;
            light.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [window.layer addAnimation:light forKey:@"innerRotation.light"];
        }
        if (motion && animate) {
            CABasicAnimation *turn = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            turn.fromValue = @(angle);
            turn.toValue = @0;
            turn.duration = 0.5;
            turn.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.3f :0.0f :0.2f :1.0f];
            [window.layer addAnimation:turn forKey:@"innerRotation.halfTurn"];
        }
    }
}

/// A lock holds the one direction the scene faces, so landscape left could not turn to
/// landscape right. When the device itself turns toward another kept direction, the scene is
/// let go until it has followed (ISRSceneTurned), then locked again. Between the two directions
/// of one kind the scene jumps with no turn of the system's: the windows dim first, the jump
/// lands while they are dark, and they come back turned to where they were and brought round.
static void ISRDeviceTurned(void) {
    if (@available(iOS 26.0, *)) {} else { return; }
    NSInteger device = ISRDeviceTurns(UIDevice.currentDevice.orientation);
    ISRTrace(@"device %ld (was %ld) offsets %ld/%ld", (long)device, (long)ISRLastDevice, (long)ISROffsets[0], (long)ISROffsets[1]);
    if (device < 0) return;
    NSInteger step = ISRLastDevice >= 0 ? (device - ISRLastDevice + 4) % 4 : -1;
    ISRLastDevice = device;
    for (UIWindowScene *scene in ISRScenes()) {
        // Away or just back: the report says where the device went meanwhile, not a turn.
        if (scene.activationState != UISceneActivationStateForegroundActive || [ISRReturning containsObject:scene]) continue;
        NSInteger offset = ISROffsets[ISRIsInner(scene) ? 1 : 0];
        if (offset < 0) {
            // A locked scene faces where it was held, not where the device is.
            if (ISRLockWish(ISRKeyWindow(scene)) != 1) ISRLearn(scene);
            continue;
        }
        UIInterfaceOrientationMask limit = ISRLimit(ISRKeyWindow(scene));
        if (limit == 0) continue;
        UIInterfaceOrientation next = ISRInterfaceTurns[(device + offset) % 4];
        UIInterfaceOrientationMask target = ISRMask(next);
        UIInterfaceOrientation facing = ISRFacing(scene);
        if (next == facing || (limit & target) == 0) continue;
        [ISRTurning setObject:@(target) forKey:scene];
        NSInteger from = ISRInterfaceTurnsOf(facing), to = ISRInterfaceTurnsOf(next);
        // Only a half turn keeps the size, so only then can the windows be turned back and round.
        if (from >= 0 && to >= 0 && (from - to + 4) % 4 == 2) {
            [ISRSpins setObject:@(step == 3 ? -1.0 : 1.0) forKey:scene];
            ISRDip(scene);
        }
        ISRUpdateLock(scene);
        __weak UIWindowScene *weakScene = scene;
        // The jump comes about a tenth of a second later; if it does not, show the scene again.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIWindowScene *strong = weakScene;
            if (strong == nil || [ISRSpins objectForKey:strong] == nil) return;
            [ISRSpins removeObjectForKey:strong];
            ISRReveal(strong, NO, 0);
        });
        // In case the turn never comes (the system's rotation lock): hold still again.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIWindowScene *strong = weakScene;
            if (strong == nil || [[ISRTurning objectForKey:strong] unsignedIntegerValue] != target) return;
            [ISRTurning removeObjectForKey:strong];
            [ISRSpins removeObjectForKey:strong];
            ISRUpdateLock(strong);
        });
    }
}

static void ISRWatchDevice(void) {
    if (ISRWatching) return;
    ISRWatching = YES;
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    [NSNotificationCenter.defaultCenter addObserverForName:UIDeviceOrientationDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) { ISRDeviceTurned(); }];
    // A scene opens facing where the device is held, so this is the one chance to learn how the
    // two line up when the lock holds from launch on (it never follows the device after that).
    // The first orientation report usually lands before this block and sets ISRLastDevice; that
    // must not skip the learning, or left and right landscape never turn into each other.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSInteger device = ISRDeviceTurns(UIDevice.currentDevice.orientation);
        if (device < 0) return;
        if (ISRLastDevice < 0) ISRLastDevice = device;
        for (UIWindowScene *scene in ISRScenes()) {
            if (ISROffsets[ISRIsInner(scene) ? 1 : 0] < 0 && ![ISRForcing containsObject:scene]) ISRLearn(scene);
        }
    });
}

/// The root view controller is about to turn or resize: the first the app hears of a jump.
static void ISRWillTransition(UIWindow *window) {
    UIWindowScene *scene = window.windowScene;
    NSNumber *spin = scene != nil ? [ISRSpins objectForKey:scene] : nil;
    if (spin == nil) return;
    [ISRSpins removeObjectForKey:scene];
    ISRReveal(scene, YES, M_PI * spin.doubleValue);
}

/// The scene changed direction or size: locks again once it faces where the device turned.
static void ISRSceneTurned(UIWindowScene *scene) {
    UIInterfaceOrientation facing = ISRFacing(scene);
    NSNumber *previous = [ISRFacingBefore objectForKey:scene];
    ISRTrace(@"scene turned %ld -> %ld turning %@", (long)previous.integerValue, (long)facing, [ISRTurning objectForKey:scene]);
    [ISRFacingBefore setObject:@(facing) forKey:scene];
    // Turned with the device (not by request, not in the background): how the two line up.
    if (previous != nil && previous.integerValue != facing && ![ISRForcing containsObject:scene]
        && scene.activationState == UISceneActivationStateForegroundActive) {
        ISRLearn(scene);
    }
    NSNumber *target = [ISRTurning objectForKey:scene];
    if (target != nil && (target.unsignedIntegerValue & ISRMask(facing)) != 0) {
        [ISRTurning removeObjectForKey:scene];
        NSNumber *spin = [ISRSpins objectForKey:scene];
        if (spin != nil) {
            [ISRSpins removeObjectForKey:scene];
            ISRReveal(scene, YES, M_PI * spin.doubleValue);
        }
    }
    ISRUpdateLock(scene);
}

#pragma mark - Locking

static void ISRUpdateLock(UIWindowScene *scene) {
    if (@available(iOS 26.0, *)) {} else { return; }
    if (scene == nil) return;
    ISRWatchDevice();
    ISRTrace(@"update scene %p inner %d facing %ld choice %ld windows %lu", scene, ISRIsInner(scene), (long)ISRFacing(scene),
             (long)ISRChoice(), (unsigned long)scene.windows.count);
    for (UIWindow *window in scene.windows) {
        ISRTrace(@"  window %p %@ key %d hidden %d root %@", window, NSStringFromClass(window.class), window.isKeyWindow,
                 window.isHidden, NSStringFromClass(window.rootViewController.class));
        ISRRefreshLock(window.rootViewController);
    }
}

static void ISRRefreshScene(UIWindowScene *scene) {
    UIInterfaceOrientationMask limit = ISRLimit(ISRKeyWindow(scene));
    if (limit != 0 && (limit & ISRMask(ISRFacing(scene))) == 0) {
        // Refused on the Duo's resizable inner scene; an iPad in full screen may follow.
        [ISRForcing addObject:scene];
        __weak UIWindowScene *weakScene = scene;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIWindowScene *strong = weakScene;
            if (strong != nil) [ISRForcing removeObject:strong];
        });
        if (@available(iOS 16.0, *)) {
            UIWindowSceneGeometryPreferencesIOS *preferences =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:limit];
            [scene requestGeometryUpdateWithPreferences:preferences
                                           errorHandler:^(__unused NSError *error) {
                                               dispatch_async(dispatch_get_main_queue(), ^{
                                                   UIWindowScene *strong = weakScene;
                                                   if (strong != nil) ISRUpdateLock(strong);
                                               });
                                           }];
        }
    }
    ISRUpdateLock(scene);
}

static void ISRReturned(UIWindowScene *scene) {
    [ISRReturning addObject:scene];
    __weak UIWindowScene *weakScene = scene;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindowScene *strong = weakScene;
        if (strong != nil) [ISRReturning removeObject:strong];
    });
    ISRRefreshScene(scene);
}

void InnerScreenRotationRefresh(void) {
    for (UIWindowScene *scene in ISRScenes()) ISRRefreshScene(scene);
}

void InnerScreenRotationInstall(InnerScreenRotationLimitProvider provider) {
    if (ISRInstalled) return;
    ISRInstalled = YES;
    const char *trace = getenv("ISR_TRACE");
    ISRTracing = trace != NULL && trace[0] == '1';
    ISRTrace(@"install choice %ld", (long)(provider != nil ? provider() : -1));
    ISRProvider = [provider copy];
    if (@available(iOS 26.0, *)) {} else { return; }
    ISRLockPatched = [NSMutableSet set];
    ISRTransitionPatched = [NSMutableSet set];
    ISRWishes = [NSMapTable weakToStrongObjectsMapTable];
    ISRTurning = [NSMapTable weakToStrongObjectsMapTable];
    ISRFacingBefore = [NSMapTable weakToStrongObjectsMapTable];
    ISRSpins = [NSMapTable weakToStrongObjectsMapTable];
    ISRReturning = [NSHashTable weakObjectsHashTable];
    ISRForcing = [NSHashTable weakObjectsHashTable];
    // The base class too, for covers and sheets presented later with classes not seen yet.
    ISRPatchLock(UIViewController.class);
    ISRPatchJoins();
    ISRLastChoice = ISRChoice();

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UISceneWillEnterForegroundNotification, UISceneDidActivateNotification]) {
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            for (UIWindowScene *scene in ISRScenes()) ISRReturned(scene);
        }];
    }
    for (NSNotificationName name in @[UIWindowDidBecomeKeyNotification, UIApplicationDidFinishLaunchingNotification]) {
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            for (UIWindowScene *scene in ISRScenes()) ISRUpdateLock(scene);
        }];
    }
    // The setting changed (any defaults write lands here; only a new choice refreshes). Apps
    // write defaults from background threads, often inside their own locks, and a post waits
    // for observers on a queue: delivered to the main queue, a write on a thread holding a lock
    // the main thread wants deadlocks the app at launch (X, YouTube). So hear it where it is
    // posted and only hand the check to the main thread, never waiting on it.
    [center addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            NSInteger choice = ISRChoice();
                            if (choice == ISRLastChoice) return;
                            ISRLastChoice = choice;
                            InnerScreenRotationRefresh();
                        });
                    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindowScene *scene in ISRScenes()) ISRUpdateLock(scene);
    });
}
