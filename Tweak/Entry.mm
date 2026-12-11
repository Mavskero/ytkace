#import "YTKACE.h"
#import "Features/Downloads/SABRDownloader.h"
#import "Features/Downloads/DownloadLog.h"
#import "Features/SponsorBlock/DeArrow.h"
#import "Runtime/Preferences.h"

#import <UIKit/UIKit.h>

#ifndef YTKACE_COMBINED_SABR
#define YTKACE_COMBINED_SABR 0
#endif

NSString * const YTKACEVersion = @YTKACE_VERSION_STRING;

static void YTKACEInstallModules(void) {
    YTKACEInstallSideloadCompatibilityHooks();
    YTKACEInstallCastCompatibilityHooks();
    YTKACEInstallAdsHooks();
    YTKACEInstallPromoHooks();
    YTKACEInstallSponsorBlockHooks();
    YTKACEInstallDeArrow();
    YTKACEInstallOLEDHooks();
    YTKACEInstallStartupHooks();
    YTKACEInstallPremiumLogoHooks();
    YTKACEInstallBackgroundPlaybackHooks();
    YTKACEInstallSpeedHooks();
    YTKACEInstallLoopHooks();
    YTKACEInstallQualityButtonHooks();
    YTKACEInstallFullscreenHooks();
    YTKACEInstallInnerRotation();
    YTKACEInstallPreviousNextSeekHooks();
    YTKACEInstallSponsorMenu();
    YTKACEInstallLinkCleaningHooks();
    YTKACEInstallHapticHooks();
    YTKACEInstallAutoplayHooks();
    YTKACEInstallCaptionHooks();
    YTKACEInstallAirPlayCaptionHooks();
    YTKACEInstallTranscriptHooks();
    YTKACEInstallSleepTimerHooks();
    YTKACEInstallPiPHooks();
    YTKACEInstallPlaybackFixHooks();
    YTKACEInstallDownloadHooks();
    YTKACESABRRestoreSeed();
    YTKACERestorePlayerRequest();
    YTKACEInstallPlaylistDownloaderHooks();
    YTKACEInstallFeedDownloadHooks();
    YTKACEInstallQueueHooks();
    YTKACEInstallGlobalDownloadMiniPlayer();
    YTKACEInstallDoubleTapHooks();
    YTKACEInstallVideoZoomHooks();
    YTKACEInstallShortsLimitHooks();
    YTKACEInstallShortsStartupHooks();
    YTKACEInstallShortsPinchHooks();
    YTKACEInstallShortsPiPHooks();
    YTKACEInstallProgressBarHooks();
    YTKACEInstallStreamingHooks();
    YTKACEInstallHLSPlaybackHooks();
    YTKACEInstallShortsHooks();
    YTKACEInstallShortsFeedFilterHooks();
    YTKACEInstallTabBarHooks();
    YTKACEInstallDuoTabBarHooks();
    YTKACEInstallDuoDeskPlayerHooks();
    YTKACEInstallDuoStatusBarHooks();
    YTKACEInstallDuoWatchLayoutHooks();
    YTKACEInstallNavigationBehaviorHooks();
    YTKACEInstallPlayerGestureHooks();
    YTKACEInstallEdgeBackHooks();
    YTKACEInstallOverlayVisibilityHooks();
    YTKACEInstallContentVisibilityHooks();
    YTKACEInstallNavigationVisibilityHooks();
    YTKACEInstallMiscellaneousHooks();
    YTKACEInstallCopyCommentHooks();
    YTKACEInstallProfilePictureHooks();
    YTKACEInstallPostImageSaverHooks();
    YTKACEInstallNativeShareHooks();
    YTKACEInstallReturnDislikeHooks();
    YTKACEInstallSettingsEntryHooks();
    YTKACEInstallNativeSettingsHooks();
}

// Fork IPAs stamp their own version into CFBundleShortVersionString ("21.47.6.3") and
// CFBundleVersion ("1.2.0-mav.3") so SideStore offers tweak-only updates, and keep YouTube's
// real version under YTKACEYouTubeVersion. YouTube reads both keys as its own app version and
// sends them to its servers (with a fork version there every video fails to load), so put
// YouTube's version back in the in-memory Info.plist before any YouTube code runs (this image
// initializes before the app's own).
__attribute__((constructor(101)))
static void YTKACERestoreAppVersion(void) {
    CFBundleRef bundle = CFBundleGetMainBundle();
    if (bundle == NULL) return;
    CFDictionaryRef info = CFBundleGetInfoDictionary(bundle);
    if (info == NULL) return;
    CFTypeRef youtube = CFDictionaryGetValue(info, CFSTR("YTKACEYouTubeVersion"));
    if (youtube == NULL || CFGetTypeID(youtube) != CFStringGetTypeID() ||
        CFStringGetLength((CFStringRef)youtube) == 0) {
        // older fork IPAs only stamped CFBundleVersion
        CFTypeRef shortVersion = CFDictionaryGetValue(info, CFSTR("CFBundleShortVersionString"));
        CFTypeRef bundleVersion = CFDictionaryGetValue(info, kCFBundleVersionKey);
        if (shortVersion == NULL || CFGetTypeID(shortVersion) != CFStringGetTypeID()) return;
        if (bundleVersion == NULL || CFGetTypeID(bundleVersion) != CFStringGetTypeID()) return;
        if (CFStringFind((CFStringRef)bundleVersion, CFSTR("-mav."), 0).location == kCFNotFound) return;
        youtube = shortVersion;
    }
    @try {
        CFMutableDictionaryRef mutableInfo = (CFMutableDictionaryRef)info;
        CFDictionarySetValue(mutableInfo, CFSTR("CFBundleShortVersionString"), youtube);
        CFDictionarySetValue(mutableInfo, kCFBundleVersionKey, youtube);
    } @catch (__unused NSException *exception) {
    }
}

__attribute__((constructor))
static void YTKACEEntryPoint(void) {
    @autoreleasepool {
        YTKACEClearDownloadLog();
        YTKACERegisterDefaults();
        YTKACEScheduleFirstLaunch();
        YTKACEInstallModules();
    }
}
