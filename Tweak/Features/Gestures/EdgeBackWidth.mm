#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Assets.h"

#import <UIKit/UIKit.h>

// The back swipe's strip width, set per edge (left, right) and per screen: the
// iPhone Duo's outer screen (any iPhone) and its inner screen (an iPad too).
// Three edges start at the width the single "Back Gesture Sensitivity" setting
// had (24 pt unless it was changed); the inner screen's left edge starts 40%
// wider, because a case's raised rim runs along it.
//
// While a width slider moves, a see-through band as wide as the strip is laid
// along that edge of the window, so the width is judged on the screen itself.

static NSString *const YTKACEEdgeBackLegacyWidthKey = @"YTKACE.Preference.Gestures.EdgeBackWidth";
static const double YTKACEEdgeBackDefaultBase = 24.0;
static const double YTKACEEdgeBackInnerLeftFactor = 1.4;

double const YTKACEEdgeBackWidthMinimum = 8.0;
double const YTKACEEdgeBackWidthMaximum = 72.0;

static double YTKACEEdgeBackClamp(double value) {
    if (!isfinite(value) || value <= 0.0) return YTKACEEdgeBackDefaultBase;
    return MIN(YTKACEEdgeBackWidthMaximum, MAX(YTKACEEdgeBackWidthMinimum, value));
}

NSString *YTKACEEdgeBackWidthKeyFor(BOOL inner, BOOL left) {
    return [NSString stringWithFormat:@"YTKACE.Preference.Gestures.EdgeBackWidth.%@.%@",
            inner ? @"Inner" : @"Outer", left ? @"Left" : @"Right"];
}

double YTKACEEdgeBackDefaultWidth(BOOL inner, BOOL left) {
    double base = YTKACEEdgeBackClamp([YTKACEPreferenceObject(YTKACEEdgeBackLegacyWidthKey) doubleValue]);
    if (inner && left) return YTKACEEdgeBackClamp(round(base * YTKACEEdgeBackInnerLeftFactor));
    return base;
}

double YTKACEEdgeBackWidth(BOOL inner, BOOL left) {
    double stored = [YTKACEPreferenceObject(YTKACEEdgeBackWidthKeyFor(inner, left)) doubleValue];
    return stored > 0.0 ? YTKACEEdgeBackClamp(stored) : YTKACEEdgeBackDefaultWidth(inner, left);
}

void YTKACEEdgeBackResetWidths(void) {
    for (int inner = 0; inner < 2; inner++) {
        for (int left = 0; left < 2; left++) {
            YTKACESetPreferenceObject(YTKACEEdgeBackWidthKeyFor(inner, left), nil);
        }
    }
    YTKACESetPreferenceObject(YTKACEEdgeBackTriggerKey, nil);
}

// How far the finger travels inward before letting go goes back. 48 pt is
// 0.75 of the old fixed 64 pt.
NSString *const YTKACEEdgeBackTriggerKey = @"YTKACE.Preference.Gestures.EdgeBackTrigger";
double const YTKACEEdgeBackTriggerDefault = 48.0;
double const YTKACEEdgeBackTriggerMinimum = 20.0;
double const YTKACEEdgeBackTriggerMaximum = 160.0;

CGFloat YTKACEEdgeBackTriggerDistance(void) {
    double stored = [YTKACEPreferenceObject(YTKACEEdgeBackTriggerKey) doubleValue];
    if (!isfinite(stored) || stored <= 0.0) return YTKACEEdgeBackTriggerDefault;
    return MIN(YTKACEEdgeBackTriggerMaximum, MAX(YTKACEEdgeBackTriggerMinimum, stored));
}

// The inner screen (and an iPad) is at least 600 pt on its short side.
BOOL YTKACEWindowOnInnerScreen(UIWindow *window) {
    if (window == nil) return NO;
    CGSize size = window.windowScene != nil ? window.windowScene.screen.bounds.size : window.bounds.size;
    return MIN(size.width, size.height) >= 600.0;
}

#pragma mark - Live preview

@interface YTKACEEdgeWidthBand : UIView
@property (nonatomic) BOOL left;
@property (nonatomic) CGFloat stripWidth;
@property (nonatomic, strong) UIView *fill;
@property (nonatomic, strong) UIView *line;
@property (nonatomic, strong) UIView *pill;
@property (nonatomic, strong) UILabel *label;
@end

@implementation YTKACEEdgeWidthBand

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    _fill = [UIView new];
    _line = [UIView new];
    _pill = [UIView new];
    _pill.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.72];
    _pill.layer.cornerRadius = 10.0;
    _label = [UILabel new];
    _label.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
    _label.textColor = UIColor.whiteColor;
    [self addSubview:_fill];
    [self addSubview:_line];
    [self addSubview:_pill];
    [_pill addSubview:_label];
    [self tintColorDidChange];
    return self;
}

- (void)tintColorDidChange {
    [super tintColorDidChange];
    UIColor *tint = YTKACEAccentColor();
    self.fill.backgroundColor = [tint colorWithAlphaComponent:0.3];
    self.line.backgroundColor = [tint colorWithAlphaComponent:0.95];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat width = CGRectGetWidth(self.bounds);
    const CGFloat height = CGRectGetHeight(self.bounds);
    const CGFloat strip = MIN(MAX(0.0, self.stripWidth), width);
    self.fill.frame = CGRectMake(self.left ? 0.0 : width - strip, 0.0, strip, height);
    self.line.frame = CGRectMake(self.left ? strip - 1.0 : width - strip - 1.0, 0.0, 2.0, height);
    CGSize text = [self.label sizeThatFits:CGSizeMake(width, 40.0)];
    CGSize pill = CGSizeMake(text.width + 20.0, text.height + 10.0);
    CGFloat x = self.left ? strip + 10.0 : width - strip - 10.0 - pill.width;
    self.pill.frame = CGRectMake(x, (height - pill.height) / 2.0, pill.width, pill.height);
    self.label.frame = CGRectInset(self.pill.bounds, 10.0, 5.0);
}

@end

static __weak YTKACEEdgeWidthBand *YTKACEEdgeWidthCurrentBand;
static NSUInteger YTKACEEdgeWidthHideToken;

static UIWindow *YTKACEEdgeWidthKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
            if (fallback == nil && !window.hidden) fallback = window;
        }
    }
    return fallback;
}

BOOL YTKACEEdgeWidthOnInnerScreenNow(void) {
    return YTKACEWindowOnInnerScreen(YTKACEEdgeWidthKeyWindow());
}

void YTKACEEdgeWidthPreviewShow(BOOL left, CGFloat width, NSString *text) {
    YTKACEEdgeWidthHideToken++;
    UIWindow *window = YTKACEEdgeWidthKeyWindow();
    if (window == nil) return;
    YTKACEEdgeWidthBand *band = YTKACEEdgeWidthCurrentBand;
    if (band == nil || band.superview != window) {
        [band removeFromSuperview];
        band = [[YTKACEEdgeWidthBand alloc] initWithFrame:window.bounds];
        band.alpha = 0.0;
        [window addSubview:band];
        YTKACEEdgeWidthCurrentBand = band;
        [UIView animateWithDuration:0.15 animations:^{ band.alpha = 1.0; }];
    }
    [window bringSubviewToFront:band];
    band.left = left;
    band.stripWidth = width;
    band.label.text = text;
    [band setNeedsLayout];
    [band layoutIfNeeded];
}

void YTKACEEdgeWidthPreviewHide(NSTimeInterval delay) {
    const NSUInteger token = ++YTKACEEdgeWidthHideToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.0, delay) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != YTKACEEdgeWidthHideToken) return;
        YTKACEEdgeWidthBand *band = YTKACEEdgeWidthCurrentBand;
        if (band == nil) return;
        YTKACEEdgeWidthCurrentBand = nil;
        [UIView animateWithDuration:0.25
                         animations:^{ band.alpha = 0.0; }
                         completion:^(__unused BOOL finished) { [band removeFromSuperview]; }];
    });
}
