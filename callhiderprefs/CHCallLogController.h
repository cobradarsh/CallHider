#import <Preferences/PSViewController.h>
#import <UIKit/UIKit.h>

// Lists every hidden call and hidden text CallHider recorded, newest first.
// Tapping a hidden text opens that conversation in Messages.
@interface CHCallLogController : PSViewController <UITableViewDataSource, UITableViewDelegate>
@end
