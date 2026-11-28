#import "CHHeaderCell.h"

static const CGFloat kCHHeaderLogoSize = 72.0;
static const CGFloat kCHHeaderHeight   = 168.0;

@implementation CHHeaderCell {
    UIImageView *_logo;
    UILabel *_title;
    UILabel *_subtitle;
    UILabel *_version;
}

- (instancetype)initWithSpecifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"CHHeaderCell" specifier:specifier];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.accessoryType = UITableViewCellAccessoryNone;

    NSBundle *bundle = [NSBundle bundleForClass:self.class];
    // "logo@2x/@3x.png" in the bundle's Resources; UIImage picks the scale.
    UIImage *img = [UIImage imageNamed:@"logo" inBundle:bundle compatibleWithTraitCollection:nil]
                ?: [UIImage imageNamed:@"icon" inBundle:bundle compatibleWithTraitCollection:nil];
    _logo = [[UIImageView alloc] initWithImage:img];
    _logo.contentMode = UIViewContentModeScaleAspectFit;
    _logo.layer.shadowColor = UIColor.blackColor.CGColor;
    _logo.layer.shadowOpacity = 0.18; _logo.layer.shadowRadius = 8; _logo.layer.shadowOffset = CGSizeMake(0, 4);
    [self.contentView addSubview:_logo];

    _title = [[UILabel alloc] init];
    _title.text = @"CallHider";
    _title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    _title.textColor = UIColor.labelColor;
    _title.textAlignment = NSTextAlignmentCenter;
    [self.contentView addSubview:_title];

    _subtitle = [[UILabel alloc] init];
    _subtitle.text = @"Calls from chosen contacts: no ring, no screen, no trace.";
    _subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _subtitle.textColor = UIColor.secondaryLabelColor;
    _subtitle.textAlignment = NSTextAlignmentCenter;
    _subtitle.numberOfLines = 2;
    [self.contentView addSubview:_subtitle];

    NSString *ver = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"";
    _version = [[UILabel alloc] init];
    _version.text = ver.length ? [NSString stringWithFormat:@"Version %@", ver] : @"";
    _version.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    _version.textColor = UIColor.tertiaryLabelColor;
    _version.textAlignment = NSTextAlignmentCenter;
    [self.contentView addSubview:_version];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width, y = 18;
    _logo.frame = CGRectMake((w - kCHHeaderLogoSize) / 2.0, y, kCHHeaderLogoSize, kCHHeaderLogoSize);
    y += kCHHeaderLogoSize + 12;
    _title.frame = CGRectMake(16, y, w - 32, 32);          y += 32;
    _subtitle.frame = CGRectMake(24, y, w - 48, 34);       y += 36;
    _version.frame = CGRectMake(16, y, w - 32, 16);
}

- (CGFloat)preferredHeightForWidth:(CGFloat)width { return kCHHeaderHeight; }
- (CGFloat)preferredHeightForWidth:(CGFloat)width inTableView:(id)tableView { return kCHHeaderHeight; }

// Header cells are decoration: never selectable, never editable.
- (void)setSelected:(BOOL)selected animated:(BOOL)animated { [super setSelected:NO animated:animated]; }
- (void)setHighlighted:(BOOL)highlighted animated:(BOOL)animated { [super setHighlighted:NO animated:animated]; }

@end
