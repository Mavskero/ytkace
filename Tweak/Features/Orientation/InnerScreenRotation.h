// 内屏旋转限制: the inner-screen rotation lock shared by the sidestore-source forks
// (sidestore-source docs/inner-screen-rotation.md). Keep the copies in NeoFreeBird and YTKACE
// identical; each tweak supplies where its setting is kept.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The stored choice: 0 不限制, 1 仅竖屏, 2 仅横屏（左右）.
typedef NSInteger (^InnerScreenRotationLimitProvider)(void);

/// Once, from the tweak's constructor. Changes of the setting are picked up by themselves.
__attribute__((visibility("hidden"))) void InnerScreenRotationInstall(InnerScreenRotationLimitProvider provider);
/// Lock again now (after the setting changed, for one).
__attribute__((visibility("hidden"))) void InnerScreenRotationRefresh(void);

NS_ASSUME_NONNULL_END
