#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class UIView;

FOUNDATION_EXPORT void YTKACEShowNotice(NSString *message);
/// Takes the notice on screen away at once (what it announced no longer holds).
FOUNDATION_EXPORT void YTKACEHideNotice(void);
FOUNDATION_EXPORT BOOL YTKACEApplyGlassBackground(UIView *view, BOOL dark);
FOUNDATION_EXPORT BOOL YTKACEShowYouTubeDialog(NSString *title,
                                                NSString *message);
FOUNDATION_EXPORT BOOL YTKACEShowYouTubeConfirmation(
    NSString *title,
    NSString *message,
    NSString *actionTitle,
    dispatch_block_t action
);

NS_ASSUME_NONNULL_END
