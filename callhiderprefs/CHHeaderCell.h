#import <Preferences/PSTableCell.h>
#import <Preferences/PSSpecifier.h>

// Logo header shown at the top of CallHider's settings page: the tweak icon,
// its name, a one-line description and the installed version. Used from
// Root.plist as the first group's `headerCellClass`.
@interface CHHeaderCell : PSTableCell
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier;
- (CGFloat)preferredHeightForWidth:(CGFloat)width;
@end
