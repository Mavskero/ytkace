#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// The chips at the top of Home ("All", "New to you", topics...):
//   - Pin: the chip row stays on screen while the feed scrolls.
//   - Swipe: swiping left or right on the feed moves to the next or previous chip.
//   - Keep on refresh: pulling to refresh on a chip refreshes that chip
//     instead of dropping back to "All".
// YouTube keeps no public record of which chip is selected, so it is tracked
// here from the chip bar YouTube loads, from taps on the chips and from swipes.

static NSString *const YTKACEChipPinKey = @"YTKACE.Preference.Feed.HomeChipsPinned";
static NSString *const YTKACEChipSwipeKey = @"YTKACE.Preference.Feed.HomeChipSwipe";
static NSString *const YTKACEChipKeepKey = @"YTKACE.Preference.Feed.HomeChipKeepOnRefresh";
static NSString *const YTKACEHomeBrowseID = @"FEwhat_to_watch";

static const void *YTKACEChipSwipeAttachedKey = &YTKACEChipSwipeAttachedKey;
static const void *YTKACEChipTapAttachedKey = &YTKACEChipTapAttachedKey;
static const void *YTKACEChipHomeComboKey = &YTKACEChipHomeComboKey;

BOOL YTKACEEdgeBackClaimsPoint(UIView *view, CGPoint point);

static BOOL YTKACEChipTopicsHidden(void) {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.TopicsHidden");
}

static BOOL YTKACEChipFeature(NSString *key) {
    return YTKACEMasterEnabled() && !YTKACEChipTopicsHidden() && YTKACEFeatureEnabled(key);
}

#pragma mark - State

@interface YTKACEHomeChipState : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, copy) NSArray<NSString *> *titles;      // titled chips, in order
@property(nonatomic, copy) NSString *loadedSelection;        // selected in the last chip bar YouTube loaded
@property(nonatomic, strong) NSDate *loadedSelectionAt;
@property(nonatomic, strong) NSDate *restoreStartedAt;
@property(nonatomic, copy) NSString *current;                // what the feed shows now, as far as we know
@property(nonatomic, copy) NSString *restoreTitle;           // chip to go back to after a refresh
@property(nonatomic, strong) NSDate *restoreDeadline;
@property(nonatomic, strong) NSDate *lastChipChange;
@property(nonatomic, weak) UIViewController *feedController;
@property(nonatomic, weak) UIView *chipBar;
+ (instancetype)shared;
@end

@implementation YTKACEHomeChipState
+ (instancetype)shared {
    static YTKACEHomeChipState *state;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ state = [YTKACEHomeChipState new]; });
    return state;
}
@end

static NSString *YTKACEChipNormalize(NSString *text) {
    if (![text isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trimmed.length != 0 ? trimmed.lowercaseString : nil;
}

static NSInteger YTKACEChipIndex(NSString *title) {
    NSString *wanted = YTKACEChipNormalize(title);
    if (wanted == nil) return NSNotFound;
    NSArray<NSString *> *titles = YTKACEHomeChipState.shared.titles;
    for (NSUInteger index = 0; index < titles.count; index++) {
        if ([YTKACEChipNormalize(titles[index]) isEqualToString:wanted]) return (NSInteger)index;
    }
    return NSNotFound;
}

static BOOL YTKACEChipRestorePending(void) {
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    if (state.restoreTitle == nil) return NO;
    if (state.restoreDeadline != nil && state.restoreDeadline.timeIntervalSinceNow < 0) {
        state.restoreTitle = nil;
        state.restoreDeadline = nil;
        return NO;
    }
    return YES;
}

// "All" is the first chip with a title. With nothing known yet, Home is on it.
BOOL YTKACEHomeAllChipActive(void) {
    if (YTKACEChipRestorePending()) return NO;
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    if (state.titles.count == 0 || state.current == nil) return YES;
    return YTKACEChipIndex(state.current) == 0;
}

#pragma mark - Reading the chip bar renderer

static id YTKACEChipSend(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL YTKACEChipBool(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static id YTKACEChipExtension(NSString *className, NSInteger field) {
    Class registryClass = NSClassFromString(@"GoogleGlobalExtensionRegistry");
    Class target = NSClassFromString(className);
    SEL registrySel = NSSelectorFromString(@"extensionRegistry");
    SEL lookup = NSSelectorFromString(@"extensionForDescriptor:fieldNumber:");
    if (registryClass == Nil || target == Nil || ![registryClass respondsToSelector:registrySel] ||
        ![target respondsToSelector:@selector(descriptor)]) {
        return nil;
    }
    id registry = ((id (*)(id, SEL))objc_msgSend)(registryClass, registrySel);
    id descriptor = ((id (*)(id, SEL))objc_msgSend)(target, @selector(descriptor));
    if (![registry respondsToSelector:lookup]) return nil;
    return ((id (*)(id, SEL, id, NSInteger))objc_msgSend)(registry, lookup, descriptor, field);
}

static id YTKACEChipRenderer(id entry) {
    Class chipClass = NSClassFromString(@"YTIChipCloudChipRenderer");
    if (chipClass != Nil && [entry isKindOfClass:chipClass]) return entry;
    id direct = YTKACEChipSend(entry, @"chipCloudChipRenderer");
    if (direct != nil) return direct;
    static id extension;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ extension = YTKACEChipExtension(@"YTIRenderer", 91394224); });
    SEL has = NSSelectorFromString(@"hasExtension:");
    SEL get = NSSelectorFromString(@"getExtension:");
    if (extension == nil || ![entry respondsToSelector:has] || ![entry respondsToSelector:get]) return nil;
    if (!((BOOL (*)(id, SEL, id))objc_msgSend)(entry, has, extension)) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(entry, get, extension);
}

static NSString *YTKACEChipText(id formatted) {
    if ([formatted isKindOfClass:NSString.class]) return formatted;
    if ([formatted isKindOfClass:NSAttributedString.class]) return [(NSAttributedString *)formatted string];
    id plain = YTKACEChipSend(formatted, @"stringWithFormattingRemoved");
    if ([plain isKindOfClass:NSString.class] && [plain length] != 0) return plain;
    NSMutableString *joined = [NSMutableString string];
    for (id run in YTKACEChipSend(formatted, @"runsArray")) {
        id text = YTKACEChipSend(run, @"text");
        if ([text isKindOfClass:NSString.class]) [joined appendString:text];
    }
    if (joined.length != 0) return joined;
    id simple = YTKACEChipSend(formatted, @"simpleText");
    return [simple isKindOfClass:NSString.class] ? simple : nil;
}

#pragma mark - Finding and pressing chips on screen

static NSString *YTKACEChipViewText(UIView *view) {
    if ([view isKindOfClass:UILabel.class]) return ((UILabel *)view).text;
    return view.accessibilityLabel;
}

static BOOL YTKACEChipTextMatches(NSString *text, NSString *title) {
    NSString *a = YTKACEChipNormalize(text);
    NSString *b = YTKACEChipNormalize(title);
    if (a == nil || b == nil) return NO;
    return [a isEqualToString:b] || ([a hasPrefix:b] && a.length <= b.length + 12);
}

static BOOL YTKACEChipBarLike(UIView *view) {
    NSString *name = NSStringFromClass(view.class);
    return [name containsString:@"ChipCloud"] || [name containsString:@"FeedFilterChip"] ||
        [name containsString:@"ChipBar"];
}

static UIView *YTKACEChipFindBar(UIView *root, NSUInteger depth) {
    if (root == nil || depth > 50 || root.hidden || root.alpha < 0.01) return nil;
    if (YTKACEChipBarLike(root)) return root;
    for (UIView *subview in root.subviews) {
        UIView *found = YTKACEChipFindBar(subview, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static UIView *YTKACEChipBarView(void) {
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    UIView *bar = state.chipBar;
    if (bar.window != nil) {
        // a chip bar can sit inside a bigger chip cloud; take the outermost
        for (UIView *walk = bar.superview; walk != nil; walk = walk.superview) {
            if (YTKACEChipBarLike(walk)) bar = walk;
        }
        return bar;
    }
    UIViewController *feed = state.feedController;
    UIView *root = feed.isViewLoaded ? feed.view : nil;
    // the chips live in the header above the feed, so search from the page
    for (UIResponder *r = root; r != nil; r = r.nextResponder) {
        if ([NSStringFromClass(r.class) isEqualToString:@"YTBrowseViewController"]) {
            root = ((UIViewController *)r).view;
            break;
        }
    }
    bar = YTKACEChipFindBar(root, 0);
    state.chipBar = bar;
    return bar;
}

static UIView *YTKACEChipViewForTitle(UIView *root, NSString *title, NSUInteger depth) {
    if (root == nil || depth > 40) return nil;
    if (YTKACEChipTextMatches(YTKACEChipViewText(root), title)) return root;
    for (UIView *subview in root.subviews) {
        UIView *found = YTKACEChipViewForTitle(subview, title, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static BOOL YTKACEChipPress(UIView *chip, UIView *bar) {
    // a real button
    for (UIView *walk = chip; walk != nil && walk != bar.superview; walk = walk.superview) {
        if ([walk isKindOfClass:UIControl.class] && ((UIControl *)walk).enabled) {
            [(UIControl *)walk sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
    }
    // a cell in a collection of chips
    for (UIView *walk = chip; walk != nil && walk != bar.superview; walk = walk.superview) {
        if (![walk isKindOfClass:UICollectionViewCell.class]) continue;
        UICollectionView *collection = nil;
        for (UIView *up = walk.superview; up != nil; up = up.superview) {
            if ([up isKindOfClass:UICollectionView.class]) {
                collection = (UICollectionView *)up;
                break;
            }
        }
        NSIndexPath *path = [collection indexPathForCell:(UICollectionViewCell *)walk];
        id<UICollectionViewDelegate> delegate = collection.delegate;
        if (path != nil && [delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
            [collection selectItemAtIndexPath:path animated:NO scrollPosition:UICollectionViewScrollPositionNone];
            [delegate collectionView:collection didSelectItemAtIndexPath:path];
            return YES;
        }
    }
    // Texture nodes (most of YouTube's chips) and anything else accessible
    for (UIView *walk = chip; walk != nil && walk != bar.superview; walk = walk.superview) {
        id node = YTKACEChipSend(walk, @"asyncdisplaykit_node");
        SEL send = NSSelectorFromString(@"sendActionsForControlEvents:withEvent:");
        if (node != nil && [node respondsToSelector:send]) {
            const NSUInteger touchUpInside = 1 << 4;  // ASControlNodeEventTouchUpInside
            ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(node, send, touchUpInside, nil);
            return YES;
        }
        if (walk.isAccessibilityElement && [walk accessibilityActivate]) return YES;
    }
    return NO;
}

static void YTKACEChipSelect(NSString *title, NSUInteger attempt);

static void YTKACEChipScrollBarToward(UIView *bar, NSInteger index) {
    UIScrollView *scroll = nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:bar];
    while (queue.count != 0 && scroll == nil) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([view isKindOfClass:UIScrollView.class] &&
            ((UIScrollView *)view).contentSize.width > CGRectGetWidth(view.bounds) + 1.0) {
            scroll = (UIScrollView *)view;
        }
        [queue addObjectsFromArray:view.subviews];
    }
    if (scroll == nil) return;
    NSUInteger count = MAX((NSUInteger)1, YTKACEHomeChipState.shared.titles.count);
    CGFloat maxX = MAX(0.0, scroll.contentSize.width - CGRectGetWidth(scroll.bounds));
    CGFloat x = maxX * (CGFloat)index / (CGFloat)MAX((NSUInteger)1, count - 1);
    [scroll setContentOffset:CGPointMake(x, scroll.contentOffset.y) animated:NO];
}

static void YTKACEChipSelect(NSString *title, NSUInteger attempt) {
    if (title == nil) return;
    UIView *bar = YTKACEChipBarView();
    UIView *chip = YTKACEChipViewForTitle(bar, title, 0);
    if (chip == nil && attempt < 2 && bar != nil) {
        // the chip may be scrolled out of the row and not laid out yet
        YTKACEChipScrollBarToward(bar, YTKACEChipIndex(title));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ YTKACEChipSelect(title, attempt + 1); });
        return;
    }
    BOOL pressed = chip != nil && YTKACEChipPress(chip, bar);
    YTKACEDebugLog(@"home-chips", @"select %@ bar=%@ chip=%@ pressed=%d", title,
                   NSStringFromClass(bar.class), NSStringFromClass(chip.class), pressed);
    if (pressed) {
        YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
        state.current = title;
        state.lastChipChange = [NSDate date];
    }
}

#pragma mark - Refresh

static void YTKACEChipRestoreIfNeeded(void) {
    if (!YTKACEChipRestorePending()) return;
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    NSString *title = state.restoreTitle;
    if (YTKACEChipIndex(title) == NSNotFound) return;  // wait for a chip bar that has it
    BOOL freshBar = state.loadedSelectionAt != nil && state.restoreStartedAt != nil &&
        [state.loadedSelectionAt compare:state.restoreStartedAt] == NSOrderedDescending;
    if (freshBar && YTKACEChipTextMatches(state.loadedSelection, title)) {
        state.restoreTitle = nil;
        state.current = title;
        return;
    }
    state.restoreTitle = nil;
    state.restoreDeadline = nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ YTKACEChipSelect(title, 0); });
}

static void YTKACEChipRefreshStarted(void) {
    if (!YTKACEChipFeature(YTKACEChipKeepKey)) return;
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    NSInteger index = YTKACEChipIndex(state.current);
    if (index == NSNotFound || index == 0) return;
    state.restoreTitle = state.titles[(NSUInteger)index];
    state.restoreDeadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
    state.restoreStartedAt = [NSDate date];
    YTKACEDebugLog(@"home-chips", @"refresh on %@", state.restoreTitle);
}

// Called when Home's feed is replaced (first load, refresh, chip change).
void YTKACEHomeFeedReloaded(void) {
    if (!YTKACEChipRestorePending()) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ YTKACEChipRestoreIfNeeded(); });
}

#pragma mark - Gestures

@implementation YTKACEHomeChipState (Gestures)

- (void)chipBarTapped:(UITapGestureRecognizer *)tap {
    if (tap.state != UIGestureRecognizerStateEnded) return;
    UIView *bar = tap.view;
    UIView *hit = [bar hitTest:[tap locationInView:bar] withEvent:nil];
    for (UIView *walk = hit; walk != nil && walk != bar.superview; walk = walk.superview) {
        for (NSString *title in self.titles) {
            if (YTKACEChipTextMatches(YTKACEChipViewText(walk), title)) {
                self.current = title;
                self.lastChipChange = [NSDate date];
                self.restoreTitle = nil;
                return;
            }
        }
    }
}

- (void)feedSwiped:(UISwipeGestureRecognizer *)swipe {
    if (swipe.state != UIGestureRecognizerStateEnded) return;
    if (!YTKACEChipFeature(YTKACEChipSwipeKey) || self.titles.count < 2) return;
    NSInteger index = YTKACEChipIndex(self.current);
    if (index == NSNotFound) index = YTKACEChipIndex(self.loadedSelection);
    if (index == NSNotFound) index = 0;
    NSInteger next = swipe.direction == UISwipeGestureRecognizerDirectionLeft ? index + 1 : index - 1;
    if (next < 0 || next >= (NSInteger)self.titles.count) return;
    self.restoreTitle = nil;
    YTKACEChipSelect(self.titles[(NSUInteger)next], 0);
}

- (void)feedPanned:(UIPanGestureRecognizer *)pan {
    if (pan.state != UIGestureRecognizerStateEnded) return;
    UIScrollView *scroll = (UIScrollView *)pan.view;
    if (![scroll isKindOfClass:UIScrollView.class]) return;
    // released while pulled down past the top: YouTube refreshes
    if (scroll.contentOffset.y < -scroll.adjustedContentInset.top - 60.0) YTKACEChipRefreshStarted();
}

- (void)refreshControlFired:(__unused id)sender {
    YTKACEChipRefreshStarted();
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    if (![recognizer isKindOfClass:UISwipeGestureRecognizer.class]) return YES;
    UIView *feed = recognizer.view;
    if (YTKACEEdgeBackClaimsPoint(feed, [touch locationInView:feed])) return NO;
    // leave sideways carousels (Shorts shelves and the like) and the chip row alone
    for (UIView *walk = touch.view; walk != nil && walk != feed; walk = walk.superview) {
        if (YTKACEChipBarLike(walk)) return NO;
        if ([walk isKindOfClass:UIScrollView.class] &&
            ((UIScrollView *)walk).contentSize.width > CGRectGetWidth(walk.bounds) + 1.0) {
            return NO;
        }
    }
    return YES;
}

@end

static UIScrollView *YTKACEChipFeedScrollView(UIViewController *controller) {
    id collection = YTKACEChipSend(controller, @"collectionView");
    if ([collection isKindOfClass:UIScrollView.class]) return collection;
    UIView *view = controller.isViewLoaded ? controller.view : nil;
    if ([view isKindOfClass:UIScrollView.class]) return (UIScrollView *)view;
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:UICollectionView.class]) return (UIScrollView *)subview;
    }
    return nil;
}

static void YTKACEChipAttachFeed(UIViewController *controller) {
    UIScrollView *feed = YTKACEChipFeedScrollView(controller);
    if (feed == nil || objc_getAssociatedObject(feed, YTKACEChipSwipeAttachedKey) != nil) return;
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    for (NSNumber *direction in @[@(UISwipeGestureRecognizerDirectionLeft),
                                  @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *swipe =
            [[UISwipeGestureRecognizer alloc] initWithTarget:state action:@selector(feedSwiped:)];
        swipe.direction = (UISwipeGestureRecognizerDirection)direction.unsignedIntegerValue;
        swipe.cancelsTouchesInView = NO;
        swipe.delaysTouchesBegan = NO;
        swipe.delegate = state;
        [feed addGestureRecognizer:swipe];
    }
    [feed.panGestureRecognizer addTarget:state action:@selector(feedPanned:)];
    if (feed.refreshControl != nil) {
        [feed.refreshControl addTarget:state action:@selector(refreshControlFired:)
                      forControlEvents:UIControlEventValueChanged];
    }
    objc_setAssociatedObject(feed, YTKACEChipSwipeAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void YTKACEChipAttachBar(void) {
    UIView *bar = YTKACEChipBarView();
    if (bar == nil || objc_getAssociatedObject(bar, YTKACEChipTapAttachedKey) != nil) return;
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:state action:@selector(chipBarTapped:)];
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    tap.delegate = state;
    [bar addGestureRecognizer:tap];
    objc_setAssociatedObject(bar, YTKACEChipTapAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Entry points from the chip bar and header hooks

void YTKACEHomeChipBarUpdated(id collectionViewController, id renderer, id browseIdentifier) {
    if (![browseIdentifier isKindOfClass:NSString.class] ||
        ![browseIdentifier isEqualToString:YTKACEHomeBrowseID]) {
        return;
    }
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSString *selected = nil;
    for (id entry in YTKACEChipSend(renderer, @"contentsArray")) {
        id chip = YTKACEChipRenderer(entry);
        NSString *title = YTKACEChipText(YTKACEChipSend(chip, @"text"));
        if (title.length == 0) continue;  // icon-only chips (Explore and such)
        [titles addObject:title];
        if (YTKACEChipBool(chip, @"isSelected")) selected = title;
    }
    if (titles.count != 0) state.titles = titles;
    if (selected != nil) {
        state.loadedSelection = selected;
        state.loadedSelectionAt = [NSDate date];
        // A fresh chip bar is the best word on what's selected, unless a tap
        // or swipe just changed it or a refresh is about to switch back.
        BOOL recentChange = state.lastChipChange != nil && state.lastChipChange.timeIntervalSinceNow > -2.0;
        if (!YTKACEChipRestorePending() && !recentChange) state.current = selected;
    } else if (state.current == nil && titles.count != 0) {
        state.current = titles.firstObject;
    }
    if ([collectionViewController isKindOfClass:UIViewController.class]) {
        state.feedController = collectionViewController;
    }
    YTKACEDebugLog(@"home-chips", @"bar chips=%lu selected=%@ current=%@", (unsigned long)titles.count,
                   selected ?: @"-", state.current ?: @"-");
    dispatch_async(dispatch_get_main_queue(), ^{
        state.chipBar = nil;
        if (state.feedController != nil) YTKACEChipAttachFeed(state.feedController);
        YTKACEChipAttachBar();
        YTKACEChipRestoreIfNeeded();
    });
}

static BOOL YTKACEChipComboIsHome(id combo) {
    NSNumber *memo = objc_getAssociatedObject(combo, YTKACEChipHomeComboKey);
    if (memo != nil) return memo.boolValue;
    if (![combo isKindOfClass:UIView.class] || ((UIView *)combo).window == nil) return NO;
    BOOL home = NO;
    BOOL decided = NO;
    for (UIResponder *r = combo; r != nil; r = r.nextResponder) {
        if (![NSStringFromClass(r.class) isEqualToString:@"YTBrowseViewController"]) continue;
        id browseID = YTKACEChipSend(r, @"browseID") ?: YTKACEChipSend(r, @"browseIdentifier");
        if ([browseID isKindOfClass:NSString.class]) {
            home = [browseID isEqualToString:YTKACEHomeBrowseID];
            decided = YES;
        }
        break;
    }
    if (decided) {
        objc_setAssociatedObject(combo, YTKACEChipHomeComboKey, @(home), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return home;
}

BOOL YTKACEHomeChipsPinned(id combo) {
    return YTKACEChipFeature(YTKACEChipPinKey) && YTKACEChipComboIsHome(combo);
}

// The header slides away as the feed scrolls. Let the top bar go, but never
// slide further than its own height so the chip row under it stays put.
double YTKACEHomeChipsPinnedOffset(id combo, double headerHeight, double topOffset) {
    if (!YTKACEHomeChipsPinned(combo) || headerHeight <= 0.0) return topOffset;
    if (topOffset < -headerHeight) return -headerHeight;
    if (topOffset > headerHeight) return headerHeight;
    return topOffset;
}

// For the edge swipe back: on a chip other than "All", back goes to "All".
BOOL YTKACEHomeChipCanReturnToAll(UIWindow *window) {
    if (!YTKACEMasterEnabled() || YTKACEChipTopicsHidden()) return NO;
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    UIViewController *feed = state.feedController;
    if (state.titles.count < 2 || !feed.isViewLoaded || feed.view.window != window) return NO;
    for (UIView *walk = feed.view; walk != nil; walk = walk.superview) {
        if (walk.hidden || walk.alpha < 0.01) return NO;
    }
    NSInteger index = YTKACEChipIndex(state.current);
    return index != NSNotFound && index > 0;
}

void YTKACEHomeChipReturnToAll(void) {
    YTKACEHomeChipState *state = YTKACEHomeChipState.shared;
    if (state.titles.count == 0) return;
    state.restoreTitle = nil;
    YTKACEChipSelect(state.titles.firstObject, 0);
}
