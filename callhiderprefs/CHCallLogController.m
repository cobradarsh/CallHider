#import "CHCallLogController.h"
#import <notify.h>
#import "../CHPrefs.h"

@implementation CHCallLogController {
    UITableView *_table;
    NSArray<NSDictionary *> *_entries;   // newest first
    NSDateFormatter *_fmt;
}

- (void)loadEntries {
    NSArray *a = (__bridge_transfer NSArray *)CFPreferencesCopyValue(
        (__bridge CFStringRef)kCHCallLog, (__bridge CFStringRef)kCHAppID,
        kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSArray *log = [a isKindOfClass:[NSArray class]] ? a : @[];
    _entries = [[log reverseObjectEnumerator] allObjects];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Hidden calls & messages";
    _fmt = [NSDateFormatter new];
    _fmt.dateStyle = NSDateFormatterMediumStyle;
    _fmt.timeStyle = NSDateFormatterShortStyle;

    _table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    _table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _table.dataSource = self;
    _table.delegate = self;
    [self.view addSubview:_table];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemTrash
                                                      target:self action:@selector(clearTapped)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self loadEntries];
    [_table reloadData];
}

- (void)clearTapped {
    UIAlertController *c = [UIAlertController alertControllerWithTitle:@"Clear the log?"
        message:@"This removes the recorded hidden calls and messages and the red indicator. The conversations themselves stay in Messages."
        preferredStyle:UIAlertControllerStyleAlert];
    [c addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [c addAction:[UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a){
        CFPreferencesSetValue((__bridge CFStringRef)kCHCallLog, (__bridge CFArrayRef)@[],
            (__bridge CFStringRef)kCHAppID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFPreferencesSetValue((__bridge CFStringRef)kCHMissedCount, (__bridge CFNumberRef)@(0),
            (__bridge CFStringRef)kCHAppID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kCHAppID);
        notify_post(kCHClearMissedNotify);
        [self loadEntries];
        [self->_table reloadData];
    }]];
    [self presentViewController:c animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return _entries.count; }

static BOOL CHIsMessage(NSDictionary *e) { return [e[kCHLogKind] isEqual:@"message"]; }

- (NSString *)tableView:(UITableView *)t titleForFooterInSection:(NSInteger)s {
    if (!_entries.count) return @"No hidden calls or messages recorded yet.";
    NSUInteger msgs = 0;
    for (NSDictionary *e in _entries) if (CHIsMessage(e)) msgs++;
    NSUInteger calls = _entries.count - msgs;
    return [NSString stringWithFormat:@"%lu hidden call%@ and %lu hidden message%@. Tap a message to open that conversation in Messages. A text that arrives while Messages is open on screen is not recorded here.",
            (unsigned long)calls, calls == 1 ? @"" : @"s", (unsigned long)msgs, msgs == 1 ? @"" : @"s"];
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [t dequeueReusableCellWithIdentifier:@"l"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"l"];
    NSDictionary *e = _entries[ip.row];
    BOOL msg = CHIsMessage(e);
    NSString *name = e[kCHLogName], *num = e[kCHLogNumber];
    NSDate *when = [NSDate dateWithTimeIntervalSince1970:[e[kCHLogDate] doubleValue]];
    c.textLabel.text = name.length ? name : (num.length ? num : @"Unknown");
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    c.imageView.image = [UIImage systemImageNamed:(msg ? @"message.fill" : @"phone.fill") withConfiguration:cfg];
    c.imageView.tintColor = msg ? UIColor.systemBlueColor : UIColor.systemRedColor;
    if (msg) {
        NSString *preview = e[kCHLogPreview];
        c.detailTextLabel.text = [NSString stringWithFormat:@"%@%@%@",
            preview.length ? preview : @"(no preview)", @"\n", [_fmt stringFromDate:when]];
        c.detailTextLabel.numberOfLines = 2;
    } else {
        c.detailTextLabel.text = [NSString stringWithFormat:@"%@%@%@",
            (name.length && num.length) ? num : @"",
            (name.length && num.length) ? @"  \u00b7  " : @"",
            [_fmt stringFromDate:when]];
        c.detailTextLabel.numberOfLines = 1;
    }
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    BOOL opens = msg && [e[kCHLogAddress] length] > 0;
    c.accessoryType = opens ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    c.selectionStyle = opens ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return c;
}

// Tapping a hidden text opens its conversation directly. CallHider only hides
// the thread from the Messages list, so it opens normally.
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [t deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *e = _entries[ip.row];
    NSString *addr = e[kCHLogAddress];
    if (!CHIsMessage(e) || ![addr isKindOfClass:[NSString class]] || !addr.length) return;
    NSString *clean = [[addr componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@" ()-."]] componentsJoinedByString:@""];
    NSString *enc = [clean stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSURL *url = [NSURL URLWithString:[@"sms:" stringByAppendingString:enc ?: clean]];
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

@end
