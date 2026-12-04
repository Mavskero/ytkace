// iPhone Duo, unfolded and held sideways: YouTube treats the inner screen like
// an iPad in landscape and puts the watch page in two columns (the video and its
// details on one side, comments and up next on the other). Upright it already
// stacks them: the video, then comments, then up next. With the setting on, the
// sideways screen keeps that stacked layout too.
//
// YouTube asks one question for this. YTWatchView lays out with
// layoutSubviews_regular on the inner screen either way; that layout, and the
// watch next list, ask the watch layout controller whether the layout is "large
// wide" (YTWatchViewController -isWideLayoutForWatchView: forwards to it), and
// the controller tells its observers when that changes. Answering "not wide"
// gives the upright layout.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "DuoKit.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

NSString * const YTKACEDuoStackedWatchKey = @"YTKACE.Preference.Player.DuoStackedWatch";

static BOOL YTKACEDuoStackedWatch(void) {
    return YTKACEMasterEnabled() && YTKACEFeatureEnabled(YTKACEDuoStackedWatchKey);
}

static IMP YTKACEOrigIsLargeWideLayout;
static IMP YTKACEOrigDidUpdateLargeWideLayout;

static BOOL YTKACEIsLargeWideLayout(id receiver, SEL selector) {
    BOOL wide = YTKACEOrigIsLargeWideLayout != NULL &&
        ((BOOL (*)(id, SEL))YTKACEOrigIsLargeWideLayout)(receiver, selector);
    return wide && !YTKACEDuoStackedWatch();
}

static void YTKACEDidUpdateLargeWideLayout(id receiver, SEL selector, id controller, BOOL wide) {
    if (wide && YTKACEDuoStackedWatch()) wide = NO;
    ((void (*)(id, SEL, id, BOOL))YTKACEOrigDidUpdateLargeWideLayout)(receiver, selector, controller, wide);
}

static NSString *YTKACEWatchLayoutControllerClassName(void) {
    NSString *known = @"_TtC103googlemac_iPhone_YouTube_YouTube_Features_Watch_Layout_Implementation_"
                      @"WatchLayoutControllerImpl_ImplLib25WatchLayoutControllerImpl";
    if (NSClassFromString(known) != Nil) return known;
    // the Swift module path changes now and then; the type name has stayed
    for (NSString *name in YTKACEAppClassNames()) {
        if ([name hasSuffix:@"WatchLayoutControllerImpl"] &&
            [NSClassFromString(name) instancesRespondToSelector:NSSelectorFromString(@"isLargeWideLayout")]) {
            return name;
        }
    }
    return nil;
}

void YTKACEInstallDuoWatchLayoutHooks(void) {
    if (!DUOIsDuo()) return;
    NSString *controller = YTKACEWatchLayoutControllerClassName();
    BOOL hooked = controller != nil &&
        YTKACEInstallInstanceHook(controller, @"isLargeWideLayout", (IMP)YTKACEIsLargeWideLayout,
                                  &YTKACEOrigIsLargeWideLayout);
    if (hooked) {
        YTKACEInstallInstanceHook(@"YTWatchNextResponseViewController",
                                  @"watchLayoutController:didUpdateLargeWideLayout:",
                                  (IMP)YTKACEDidUpdateLargeWideLayout, &YTKACEOrigDidUpdateLargeWideLayout);
    }
    YTKACEDebugLog(@"duo-watch", @"stacked watch layout hook %@ (%@)", hooked ? @"on" : @"missing",
                   controller ?: @"-");
}
