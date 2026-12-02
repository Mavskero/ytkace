#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Fresh "All" feed on Home. Every time the "All" feed is loaded from scratch
// (opening Home, pulling to refresh, going back to "All") starts a new round.
// A video shown in any of the last YTKACEFreshRounds rounds is taken out of
// the new one, and so is a repeat inside the same round, so every video on
// screen after a refresh is new. When a page has too few new videos left,
// YouTube's own "load more" at the end of the list brings the next page,
// which goes through the same filter, so the feed fills up with new ones.
//
// The history survives relaunches (a few hundred video IDs in the defaults).

static NSString *const YTKACEFreshKey = @"YTKACE.Preference.Feed.FreshHomeRefresh";
static NSString *const YTKACEFreshHistoryKey = @"YTKACE.State.Feed.FreshHomeRounds";
static const NSUInteger YTKACEFreshRounds = 5;
static const NSUInteger YTKACEFreshMinimumNew = 6;
static const NSUInteger YTKACEFreshRoundLimit = 400;  // IDs kept per round
static const void *YTKACEFreshDecisionKey = &YTKACEFreshDecisionKey;

BOOL YTKACEHomeAllChipActive(void);

static NSMutableArray<NSOrderedSet<NSString *> *> *YTKACEFreshPrevious;  // oldest first
static NSMutableOrderedSet<NSString *> *YTKACEFreshCurrent;
static NSUInteger YTKACEFreshCurrentNewInFirstPage;
static BOOL YTKACEFreshFirstPage;
static CFAbsoluteTime YTKACEFreshRoundStart;

static void YTKACEFreshSave(void) {
    NSMutableArray *rounds = [NSMutableArray array];
    for (NSOrderedSet *round in YTKACEFreshPrevious) [rounds addObject:round.array];
    if (YTKACEFreshCurrent.count != 0) [rounds addObject:YTKACEFreshCurrent.array];
    while (rounds.count > YTKACEFreshRounds + 1) [rounds removeObjectAtIndex:0];
    [NSUserDefaults.standardUserDefaults setObject:rounds forKey:YTKACEFreshHistoryKey];
}

static void YTKACEFreshLoad(void) {
    if (YTKACEFreshPrevious != nil) return;
    YTKACEFreshPrevious = [NSMutableArray array];
    YTKACEFreshCurrent = [NSMutableOrderedSet orderedSet];
    NSArray *stored = [NSUserDefaults.standardUserDefaults arrayForKey:YTKACEFreshHistoryKey];
    for (id round in stored) {
        if (![round isKindOfClass:NSArray.class]) continue;
        NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSet];
        for (id value in round) {
            if ([value isKindOfClass:NSString.class] && [value length] == 11) [ids addObject:value];
        }
        if (ids.count != 0) [YTKACEFreshPrevious addObject:ids];
    }
    while (YTKACEFreshPrevious.count > YTKACEFreshRounds) [YTKACEFreshPrevious removeObjectAtIndex:0];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        YTKACEFreshSave();
    }];
}

static void YTKACEFreshStartRound(void) {
    if (YTKACEFreshCurrent.count != 0) {
        [YTKACEFreshPrevious addObject:[YTKACEFreshCurrent copy]];
        while (YTKACEFreshPrevious.count > YTKACEFreshRounds) [YTKACEFreshPrevious removeObjectAtIndex:0];
    }
    YTKACEFreshCurrent = [NSMutableOrderedSet orderedSet];
    YTKACEFreshCurrentNewInFirstPage = 0;
    YTKACEFreshFirstPage = YES;
    YTKACEFreshRoundStart = CFAbsoluteTimeGetCurrent();
    YTKACEFreshSave();
}

static BOOL YTKACEFreshSeen(NSString *videoID) {
    if ([YTKACEFreshCurrent containsObject:videoID]) return YES;
    for (NSOrderedSet *round in YTKACEFreshPrevious) {
        if ([round containsObject:videoID]) return YES;
    }
    return NO;
}

static void YTKACEFreshRemember(NSString *videoID) {
    [YTKACEFreshCurrent addObject:videoID];
    if (YTKACEFreshCurrent.count > YTKACEFreshRoundLimit) [YTKACEFreshCurrent removeObjectAtIndex:0];
}

#pragma mark - Video IDs in a feed item

static id YTKACEFreshSend(id object, SEL selector) {
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL YTKACEFreshIDChar(uint8_t c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
}

// Thumbnails are the dependable part of a feed item's wire form:
// i.ytimg.com/vi/<id>/..., /vi_webp/<id>/... and animated /an_webp/<id>/...
static NSCountedSet<NSString *> *YTKACEFreshVideoIDs(NSData *data) {
    NSCountedSet *ids = [NSCountedSet set];
    if (data.length < 16) return ids;
    static const char *markers[] = {"/vi/", "/vi_webp/", "/an_webp/"};
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    const NSUInteger length = data.length;
    for (NSUInteger m = 0; m < sizeof(markers) / sizeof(markers[0]); m++) {
        NSData *needle = [NSData dataWithBytesNoCopy:(void *)markers[m]
                                              length:strlen(markers[m])
                                        freeWhenDone:NO];
        NSRange search = NSMakeRange(0, length);
        while (search.length != 0) {
            NSRange found = [data rangeOfData:needle options:0 range:search];
            if (found.location == NSNotFound) break;
            NSUInteger start = NSMaxRange(found);
            if (start + 12 <= length && bytes[start + 11] == '/') {
                BOOL valid = YES;
                for (NSUInteger i = 0; i < 11 && valid; i++) valid = YTKACEFreshIDChar(bytes[start + i]);
                if (valid) {
                    [ids addObject:[[NSString alloc] initWithBytes:bytes + start
                                                            length:11
                                                          encoding:NSASCIIStringEncoding]];
                }
            }
            search = NSMakeRange(start, length - start);
        }
    }
    return ids;
}

// The one video a feed item is about, or nil for shelves, carousels, posts and
// anything else that isn't a single video.
static NSString *YTKACEFreshItemVideoID(id item) {
    NSData *data = YTKACEFreshSend(item, @selector(data));
    if (![data isKindOfClass:NSData.class]) return nil;
    NSCountedSet<NSString *> *ids = YTKACEFreshVideoIDs(data);
    if (ids.count == 0 || ids.count > 3) return nil;
    NSString *best = nil;
    NSUInteger bestCount = 0;
    BOOL tie = NO;
    for (NSString *videoID in ids) {
        NSUInteger count = [ids countForObject:videoID];
        if (count > bestCount) {
            best = videoID;
            bestCount = count;
            tie = NO;
        } else if (count == bestCount) {
            tie = YES;
        }
    }
    return tie ? nil : best;
}

#pragma mark - Filtering

// Returns YES to keep the section. Items inside a section holding several
// videos are dropped one by one.
static BOOL YTKACEFreshKeepSection(id section, NSUInteger *added) {
    id itemSection = YTKACEFreshSend(section, NSSelectorFromString(@"itemSectionRenderer")) ?: section;
    id contents = YTKACEFreshSend(itemSection, @selector(contentsArray));
    if ([contents isKindOfClass:NSMutableArray.class] && [contents count] > 1) {
        NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
        NSUInteger index = 0;
        for (id item in (NSArray *)contents) {
            NSString *videoID = YTKACEFreshItemVideoID(item);
            if (videoID != nil) {
                if (YTKACEFreshSeen(videoID)) {
                    [drop addIndex:index];
                } else {
                    YTKACEFreshRemember(videoID);
                    (*added)++;
                }
            }
            index++;
        }
        if (drop.count == 0) return YES;
        if (drop.count == [contents count]) return NO;
        [(NSMutableArray *)contents removeObjectsAtIndexes:drop];
        return YES;
    }
    NSString *videoID = YTKACEFreshItemVideoID(section);
    if (videoID == nil) return YES;  // not a single video: leave it
    if (YTKACEFreshSeen(videoID)) return NO;
    YTKACEFreshRemember(videoID);
    (*added)++;
    return YES;
}

// A brand-new list only counts as a refresh when the feed sits at the top.
// YouTube can also build controllers for a page loaded at the end of the list;
// that page belongs to the round already running.
static BOOL YTKACEFreshFeedNearTop(id receiver) {
    id collection = YTKACEFreshSend(receiver, NSSelectorFromString(@"collectionView"));
    if (![collection isKindOfClass:UIScrollView.class]) return YES;
    UIScrollView *scroll = collection;
    CGFloat scrolled = scroll.contentOffset.y + scroll.adjustedContentInset.top;
    return scrolled <= CGRectGetHeight(scroll.bounds) * 0.5;
}

NSArray *YTKACEFreshHomeFeedSections(id receiver, NSArray *sections, BOOL fullReload) {
    if (![sections isKindOfClass:NSArray.class] || sections.count == 0) return sections;
    if (!YTKACEMasterEnabled() || !YTKACEFeatureEnabled(YTKACEFreshKey)) return sections;
    if (!YTKACEHomeAllChipActive()) return sections;
    YTKACEFreshLoad();

    BOOL anySeenBefore = NO;
    for (id section in sections) {
        if (objc_getAssociatedObject(section, YTKACEFreshDecisionKey) != nil) {
            anySeenBefore = YES;
            break;
        }
    }
    BOOL settled = YTKACEFreshRoundStart == 0 || CFAbsoluteTimeGetCurrent() - YTKACEFreshRoundStart > 1.5;
    if (fullReload && !anySeenBefore && settled && YTKACEFreshFeedNearTop(receiver)) {
        YTKACEFreshStartRound();
    } else {
        YTKACEFreshFirstPage = NO;
    }

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:sections.count];
    NSUInteger added = 0;
    NSUInteger dropped = 0;
    for (id section in sections) {
        NSNumber *decision = objc_getAssociatedObject(section, YTKACEFreshDecisionKey);
        if (decision == nil) {
            decision = @(YTKACEFreshKeepSection(section, &added));
            objc_setAssociatedObject(section, YTKACEFreshDecisionKey, decision, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (decision.boolValue) {
            [kept addObject:section];
        } else {
            dropped++;
        }
    }
    if (kept.count == 0 && fullReload) {
        // Never leave Home blank: show the page as it came.
        YTKACEDebugLog(@"fresh-home", @"every item was a repeat, page left as is");
        return sections;
    }
    if (YTKACEFreshFirstPage) YTKACEFreshCurrentNewInFirstPage += added;
    if (added != 0 || dropped != 0) {
        YTKACEDebugLog(@"fresh-home", @"%@ new=%lu repeats=%lu first-page-new=%lu rounds=%lu",
                       fullReload ? @"reload" : @"more", (unsigned long)added, (unsigned long)dropped,
                       (unsigned long)YTKACEFreshCurrentNewInFirstPage, (unsigned long)YTKACEFreshPrevious.count);
    }
    if (fullReload && YTKACEFreshFirstPage && YTKACEFreshCurrentNewInFirstPage < YTKACEFreshMinimumNew) {
        YTKACEDebugLog(@"fresh-home", @"first page has %lu new, the next page fills in",
                       (unsigned long)YTKACEFreshCurrentNewInFirstPage);
    }
    return kept;
}

// Number of new videos the current round has shown so far.
NSUInteger YTKACEFreshHomeNewCount(void) {
    return YTKACEFreshCurrent.count;
}
