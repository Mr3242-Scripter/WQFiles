//
//  WQUpdater.h
//  WQ Files
//
//  The Updater tab: asks GitHub for the newest WQFiles release, says
//  whether it is newer than this install, and hands the update to
//  SideStore — or to LiveContainer when WQ Files is running inside it.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface WQUpdaterViewController : UIViewController
@end

// YES when this process was launched by LiveContainer as a guest app.
// LiveContainer sets LC_HOME_PATH for its guests (the same signal the
// touch trace in main.m logs); the bundle and home paths are checked
// too, in case a LiveContainer version stops setting it.
BOOL WQRunningInLiveContainer(void);

NS_ASSUME_NONNULL_END
