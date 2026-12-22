#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const LGHiddenVisibilityChanged;

/// Whether the host-side grid settings UI is available in this process.
FOUNDATION_EXPORT BOOL LGPreferencesUIAvailable(void);

/// Creates the grid-settings page pushed from LCPlus settings.
FOUNDATION_EXPORT UIViewController *LGCreateGridSettingsViewController(void);

/// Grid groups for the sidebar settings. The caller supplies only unlocked hidden app keys.
FOUNDATION_EXPORT NSArray<NSDictionary *> *LGBlockingFolders(NSArray<NSString *> *hiddenKeys);

/// Main-thread entry. Disk removal follows queued icon and log writes.
FOUNDATION_EXPORT void LGClearPluginStorage(BOOL reset, void (^completion)(BOOL success));

NS_ASSUME_NONNULL_END
