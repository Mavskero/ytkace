// 内屏旋转限制 (InnerScreenRotation.mm): General → Inner Screen Rotation,
// 0 any direction, 1 portrait only, 2 landscape only (the default).

#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "InnerScreenRotation.h"

NSString *const YTKACEInnerRotationKey = @"YTKACE.Preference.App.InnerScreenRotation";

void YTKACEInstallInnerRotation(void) {
    InnerScreenRotationInstall(^NSInteger {
        id stored = YTKACEPreferenceObject(YTKACEInnerRotationKey);
        return stored != nil ? [stored integerValue] : 2;
    });
}
