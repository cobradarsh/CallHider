// CallHider — hide incoming calls (cellular + VoIP) from selected contacts.
//
// v1.2.0 (all mechanisms confirmed firing on-device via diagnostics):
//   * Ringtone silenced via -shouldSuppressRingtone (safe getter/setter).
//   * Screen wake blocked via SBBacklightController while a hidden call rings.
//   * On-screen call UI suppressed by swallowing the SBInCallPresentationManager
//     presentation request (PRES-HOOK, proven to fire) — the request is answered
//     with an error (v1.7.2; it used to be answered "presented", which left
//     InCallService waiting for a scene that never came — see PRES-HOOK below).
//     Gated by "Hide on-screen call UI".
//   * Dynamic Island: SpringBoard's own "call ringing" pill (the phone glyph it
//     shows when a call rings with no call UI up) is held off with a pill
//     suppression assertion while a hidden call rings (v1.7.3).
//   * v1.7.4: the patterned-vibration hook takes its extra arguments as raw pointers (they are not always
//     objects; retaining them crashed SpringBoard on a system alert sound).
//   * Missed-call lockscreen notification dropped at BBServer for hidden callers
//     (matched by the bulletin's BBContact cnContactIdentifier / handle).
//   * Small red phone glyph indicator that PERSISTS after a missed hidden call
//     (with a count badge) until cleared; tap clears it (or answers while ringing).

#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <notify.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <signal.h>
#include <errno.h>
#import "CHPrefs.h"

#pragma mark - Private interfaces

@interface TUHandle : NSObject
@property (nonatomic, readonly, copy) NSString *value;
@end
@interface TUCall : NSObject
@property (nonatomic, readonly) int callStatus;
@property (getter=isIncoming, nonatomic, readonly) BOOL incoming;
@property (nonatomic, readonly) TUHandle *handle;
@property (nonatomic, readonly, copy) NSString *contactIdentifier;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy) NSString *callUUID;
- (void)setShouldSuppressRingtone:(BOOL)v;
- (void)setRingtoneSuppressedRemotely:(BOOL)v;   // Continuity "silenced from another device"; reaches the ringtone server
- (void)disconnectWithReason:(int)reason;
@property (nonatomic) int disconnectedReason;
@end
@interface TUCallCenter : NSObject
+ (instancetype)sharedInstance;
@property (nonatomic, readonly, copy) NSArray *currentCalls;
- (void)answerCall:(TUCall *)call;
- (void)disconnectCall:(TUCall *)call;
- (void)disconnectCall:(TUCall *)call withReason:(int)reason;
- (void)disconnectAllCalls;
@end

// callservicesd: every client's "end this call" (InCallService's Decline button,
// SpringBoard's side-button decline, other tweaks) arrives here over XPC and is
// carried out by -performDisconnectCall: (verified in the iOS 16.0 class dump).
@interface CSDCallStateController : NSObject
- (void)disconnectCallWithUniqueProxyIdentifier:(NSString *)identifier;
- (void)performDisconnectCall:(id)call;
- (void)performDisconnectAllCalls;
@end

// SpringBoard's handle on an app process, used to find InCallService's pid.
@interface SBApplicationProcessState : NSObject
@property (nonatomic, readonly) int pid;
@end
@interface SBApplication : NSObject
@property (nonatomic, readonly) SBApplicationProcessState *processState;
@end
@interface SBApplicationController : NSObject
+ (instancetype)sharedInstance;
- (SBApplication *)applicationWithBundleIdentifier:(NSString *)bundleIdentifier;
@end

// SpringBoard's in-call presentation session: on Dynamic Island devices it
// creates the call pill (internally a "Jindo" SBSystemApertureSceneElement).
// Suppressing that creation is what keeps a hidden call out of the Island.
@interface SBInCallPresentationSession : NSObject
@end
@interface SBBacklightController : NSObject
- (void)turnOnScreenFullyWithBacklightSource:(long long)source;
@end
// The Dynamic Island's controller. Besides hosting call scenes, the Island shows
// the old status-bar "pills" (SBSystemApertureStatusBarPillElement), and the
// controller hands out assertions that keep chosen pills away.
@interface SBSystemApertureController : NSObject
- (id)acquireSuppressionAssertionForStatusBarStyleOverrides:(unsigned long long)overrides reason:(NSString *)reason;
@end
@interface SpringBoard : UIApplication
- (void)_updateRingerState:(int)arg1 withVisuals:(BOOL)arg2 updatePreferenceRegister:(BOOL)arg3;
- (SBSystemApertureController *)systemApertureControllerForMainDisplay;
@end

// BacklightServices: the system's own way to disable Always-On (used face-down,
// in Sleep Focus, etc.). Holding an assertion with this attribute drops the
// display to fully black; invalidating it restores AOD.
@interface BLSAttribute : NSObject @end
@interface BLSDisableAlwaysOnAttribute : BLSAttribute
+ (id)disableAlwaysOn;
@end
@interface BLSAssertion : NSObject
+ (id)acquireWithExplanation:(NSString *)explanation observer:(id)observer attributes:(NSArray *)attributes;
- (void)invalidate;
- (BOOL)isAcquired;
- (BOOL)isActive;
@end
@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
@end

// ToneLibrary. The ringtone AND its vibration are played inside callservicesd by
// a TLAlert, which asks TLVibrationManager whether to vibrate and asks again
// whenever the ring-/silent-vibrate "changed" notifications fire (the ones the
// Sounds settings pane posts). We answer NO for a hidden ring and post those
// notifications so an alert that is already buzzing re-evaluates and stops.
@interface TLVibrationManager : NSObject
+ (instancetype)sharedVibrationManager;
- (BOOL)shouldVibrateOnRing;
- (BOOL)shouldVibrateOnSilent;
- (BOOL)shouldVibrateForCurrentRingerSwitchState;
@end
#define kVibRingChanged   "com.apple.springboard.ring-vibrate.changed"
#define kVibSilentChanged "com.apple.springboard.silent-vibrate.changed"

// Private AudioToolbox exports: patterned (call) vibration playback and the stop
// call. Neither is in the SDK link stubs, so both are bound with dlsym at load.
// Its 2nd and 3rd arguments are NOT always objects: SpringBoard's own alert sounds reach this export with a
// plain 0x1 in both. They are only passed through here, so they stay raw pointers that ARC never touches.
extern void AudioServicesPlaySystemSoundWithVibration(SystemSoundID inSystemSoundID, void *arg, void *vibratePattern);
// The incoming-call banner; on Dynamic Island devices this is what renders the
// call pill. We can't stop its creation, but we can keep its view off screen.
@interface SBInCallBannerPresentableViewController : UIViewController
@end

// BulletinBoard (for dropping the missed-call notification)
@interface BBContact : NSObject
@property (nonatomic, readonly, copy) NSString *cnContactIdentifier;
@property (nonatomic, readonly, copy) NSString *handle;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly, copy) NSString *cnContactFullname;
@property (nonatomic, readonly, copy) NSString *customDisplayName;
@property (nonatomic, readonly, copy) NSString *customHandle;
@property (nonatomic, readonly, copy) NSString *customIdentifier;
@end
@interface BBCommunicationContext : NSObject
@property (nonatomic, readonly, copy) BBContact *sender;
@property (nonatomic, readonly) unsigned long long recipientCount;
@end

// Messages app (ChatKit / IMCore): the conversation list and who is in each one.
@interface IMHandle : NSObject
- (NSString *)ID;                 // "+15551234567" or an email address
- (id)cnContact;                  // CNContact, may be nil
@end
@interface CKConversation : NSObject
@property (nonatomic, readonly) NSArray *handles;
@property (getter=isGroupConversation, nonatomic, readonly) BOOL groupConversation;
@end
@interface BBBulletinRequest : NSObject
@property (nonatomic, copy) NSString *sectionID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *message;
@property (nonatomic, retain) BBCommunicationContext *communicationContext;
@property (nonatomic, copy) NSString *threadID;
@property (nonatomic, retain) NSDictionary *context;
@end

// CallHistory (the Phone app's Recents). callservicesd writes entries via
// -addToCallHistory:; SpringBoard can read them back and delete.
@interface CHRecentCall : NSObject
@property (nonatomic, copy) NSString *callerId;
@property (nonatomic, retain) NSDate *date;
@end
@interface CHManager : NSObject
- (instancetype)init;
- (void)addToCallHistory:(id)call;
- (void)addMultipleCallsToCallHistory:(id)calls;
- (id)fetchRecentCallsSyncWithCoalescing:(BOOL)coalesce;
- (void)deleteCall:(id)call;
@end

#pragma mark - State

static BOOL gIsSpringBoard = NO;
static BOOL gIsMessages = NO;             // loaded inside the Messages app (MobileSMS)
static NSCache *gMsgHandleCache = nil;    // handle ID -> @(hidden), Messages app only
static int gPrefsSource = 0;              // 0 = preferences API, 1..3 = which file fallback supplied the list
static NSUInteger gMsgReportedMax = NSNotFound;   // most hidden conversations reported since the last (re)load
static NSString *gProc = nil;
static NSDictionary *gPrefs = nil;
static NSSet<NSString *> *gRevealed;
static NSString *gLoggedUUID = nil;       // last hidden call written to the log (once per call)
static volatile BOOL gHiddenRinging = NO;    // a hidden call is RINGING (ringer/vibration/wake scope)
static volatile BOOL gHiddenCallActive = NO; // a hidden call exists: ringing OR answered, until it ends (UI scope)
static id gHiddenCall = nil;                 // the live hidden TUCall, for answer/hang-up from the icon
static NSString *gHiddenCallUUID = nil;      // its UUID, so we still clean up after it is answered (revealed)
static NSInteger gMissedCount = 0;        // persistent "you had a hidden call" count
static BOOL gSystemRingerOn = YES;        // last ringer state the SYSTEM set
static BOOL gWeMutedRinger = NO;          // we lowered the ringer for a hidden call
static BOOL gInOurRinger = NO;            // guard so our own calls don't self-record
static volatile BOOL gBlockedPresentation = NO; // a presentation was swallowed below PRES-HOOK during this hidden call

static void CHMuteRinger(void);           // defined below; used from the icon tap handler
static void CHRestoreRinger(void);
static void CHRestoreDisplay(void);

// AudioServicesStopSystemSound, resolved at load (NULL if absent).
static void (*gStopSystemSound)(SystemSoundID) = NULL;
// Always-On-Display disable assertion held while a hidden call rings (locked only).
static id   gAODAssertion = nil;
// Dynamic Island "call ringing" pill suppression held while a hidden call rings.
static id   gRingPillAssertion = nil;

#pragma mark - Diagnostics

static void CHDiag(NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args]; va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@  [%@] %@\n",
        [NSDateFormatter localizedStringFromDate:[NSDate date] dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterMediumStyle],
        gProc ?: @"?", msg];
    NSLog(@"[CallHider] %@", msg);
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:kCHDiagDir]) [fm createDirectoryAtPath:kCHDiagDir withIntermediateDirectories:YES attributes:nil error:nil];
        if ([[fm attributesOfItemAtPath:kCHDiagPath error:nil] fileSize] > 64*1024) [fm removeItemAtPath:kCHDiagPath error:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kCHDiagPath];
        if (!fh) { [line writeToFile:kCHDiagPath atomically:YES encoding:NSUTF8StringEncoding error:nil]; return; }
        [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile];
    } @catch (__unused NSException *e) {}
}

#pragma mark - Preferences

static BOOL CHBool(NSString *k, BOOL d) { id v = gPrefs[k]; return (v==nil)?d:[v boolValue]; }
static CGFloat CHFloat(NSString *k, CGFloat d) { id v = gPrefs[k]; return (v==nil)?d:[v doubleValue]; }
#define CHEnabled()        CHBool(kCHEnabled, YES)
#define CHSilenceRinger()  CHBool(kCHSilenceRinger, YES)
#define CHSuppressWake()   CHBool(kCHSuppressWake, YES)
#define CHSuppressUI()     CHBool(kCHSuppressUI, YES)
#define CHTapToAnswer()    CHBool(kCHTapToAnswer, NO)
#define CHHideMissed()     CHBool(kCHHideMissedNotif, YES)
#define CHHideMessages()   CHBool(kCHHideMessages, YES)

static void CHPersistMissed(void) {
    CFPreferencesSetValue((__bridge CFStringRef)kCHMissedCount, (__bridge CFNumberRef)@(gMissedCount),
        (__bridge CFStringRef)kCHAppID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kCHAppID);
}

// --- callservicesd -> SpringBoard report ---------------------------------------
// callservicesd can't write our diagnostics file, so it publishes a status word
// over a Darwin notify state that SpringBoard logs. Bits: 0 = loaded,
// 8..23 = hidden-list count it could read, 24 = last incoming call matched a
// hidden caller, 25 = ring-suppression flags were applied to that call.
#define kCHReportNotify "com.cobradarsh.callhider/csreport"
static int gReportToken = -1;
static uint64_t gReport = 0;

static void CHReportPublish(void) {
    if (gIsSpringBoard) return;
    if (gReportToken == -1 && notify_register_check(kCHReportNotify, &gReportToken) != NOTIFY_STATUS_OK) return;
    notify_set_state(gReportToken, gReport);
    notify_post(kCHReportNotify);
}
static void CHReportLogFromSpringBoard(void) {
    if (!gIsSpringBoard) return;
    int t; uint64_t s = 0;
    if (notify_register_check(kCHReportNotify, &t) != NOTIFY_STATUS_OK) return;
    notify_get_state(t, &s); notify_cancel(t);
    CHDiag(@"callservicesd report: loaded=%llu hidden=%llu matched=%llu suppressed=%llu",
           s & 1ULL, (s >> 8) & 0xffffULL, (s >> 24) & 1ULL, (s >> 25) & 1ULL);
}

static void CHReload(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kCHAppID);
    NSArray *keys = @[kCHEnabled, kCHSilenceRinger, kCHSuppressWake, kCHSuppressUI, kCHTapToAnswer,
                      kCHHideMissedNotif, kCHHideFromRecents, kCHHideMessages, kCHIconX, kCHIconY, kCHIconSize,
                      kCHMissedCount, kCHHiddenContacts];
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *k in keys) {
        id v = (__bridge_transfer id)CFPreferencesCopyValue((__bridge CFStringRef)k, (__bridge CFStringRef)kCHAppID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (v) d[k] = v;
    }
    gPrefs = [d copy];
    // Outside SpringBoard the prefs API may be sandboxed off (the Messages app);
    // read the plist file directly so the hidden list is still available there.
    // On roothide the file is NOT at /var/mobile/Library/Preferences: tweak
    // preferences live inside the jailbreak root, so try that location first.
    gPrefsSource = 0;
    if (!gIsSpringBoard && [gPrefs[kCHHiddenContacts] count] == 0) {
        NSString *rel = @"/var/mobile/Library/Preferences/com.cobradarsh.callhider.plist";
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        @try {
            // 1) libroothide's own resolver, when it is loaded in this process
            const char *(*jb)(const char *) = (const char *(*)(const char *))dlsym(RTLD_DEFAULT, "jbroot");
            const char *r = jb ? jb(rel.UTF8String) : NULL;
            [paths addObject:(r ? @(r) : @"")];
            // 2) derive the jailbreak root from where this dylib was loaded from
            Dl_info info; NSString *me = (dladdr((const void *)&CHDiag, &info) && info.dli_fname) ? @(info.dli_fname) : nil;
            NSRange jr = me ? [me rangeOfString:@"/.jbroot-"] : NSMakeRange(NSNotFound, 0);
            NSString *derived = @"";
            if (jr.location != NSNotFound) {
                NSRange slash = [me rangeOfString:@"/" options:0 range:NSMakeRange(NSMaxRange(jr), me.length - NSMaxRange(jr))];
                if (slash.location != NSNotFound) derived = [[me substringToIndex:slash.location] stringByAppendingString:rel];
            }
            [paths addObject:derived];
        } @catch (__unused NSException *e) {}
        while (paths.count < 2) [paths addObject:@""];
        [paths addObject:rel];                                   // 3) the classic location (rootful / rootless)
        for (NSUInteger i = 0; i < paths.count; i++) {
            if (paths[i].length == 0) continue;
            NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:paths[i]];
            if ([file isKindOfClass:[NSDictionary class]] && [file[kCHHiddenContacts] isKindOfClass:[NSArray class]]) {
                NSMutableDictionary *m = [gPrefs mutableCopy];
                [m addEntriesFromDictionary:file];
                gPrefs = [m copy];
                gPrefsSource = (int)i + 1;
                break;
            }
        }
    }
    [gMsgHandleCache removeAllObjects];
    gMsgReportedMax = NSNotFound;
    if (!gIsSpringBoard && !gIsMessages) {      // the report channel belongs to callservicesd
        gReport = (gReport & ~0xffff00ULL) | ((uint64_t)MIN([gPrefs[kCHHiddenContacts] count], (NSUInteger)0xffff) << 8);
        CHReportPublish();
    }
    gMissedCount = [gPrefs[kCHMissedCount] integerValue];
    CHDiag(@"prefs reloaded: enabled=%d hidden=%lu missed=%ld", CHEnabled(), (unsigned long)[gPrefs[kCHHiddenContacts] count], (long)gMissedCount);
}

#pragma mark - Matching

// Two normalized numbers are the same caller if one is a suffix of the other,
// but only for real phone numbers. Short numbers (SMS short codes such as "55")
// must match exactly, or they would "match" every number that ends in them.
static BOOL CHNumEq(NSString *a, NSString *b) {
    if (!a.length || !b.length) return NO;
    if (a.length >= 7 && b.length >= 7) return [a hasSuffix:b] || [b hasSuffix:a];
    return [a isEqualToString:b];
}

static BOOL CHMatchNumbersOrId(NSString *cid, NSString *num) {
    NSArray *hidden = gPrefs[kCHHiddenContacts];
    if (![hidden isKindOfClass:[NSArray class]]) return NO;
    for (NSDictionary *e in hidden) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *eid = e[kCHEntryID];
        if (cid.length && [eid isKindOfClass:[NSString class]] && [eid isEqualToString:cid]) return YES;
        if (num.length) for (NSString *n in e[kCHEntryNumbers])
            if ([n isKindOfClass:[NSString class]] && n.length && CHNumEq(num, n)) return YES;
    }
    return NO;
}

static BOOL CHObjHidden(id call) {
    if (!CHEnabled() || !call) return NO;
    @try {
        NSString *uuid = nil, *cid = nil, *num = nil;
        if ([call respondsToSelector:@selector(callUUID)]) uuid = [call callUUID];
        if (uuid && [gRevealed containsObject:uuid]) return NO;
        if ([call respondsToSelector:@selector(contactIdentifier)]) cid = [call contactIdentifier];
        if ([call respondsToSelector:@selector(handle)]) {
            TUHandle *h = (TUHandle *)[call handle];
            if ([h respondsToSelector:@selector(value)]) num = CHNormalizeNumber(h.value);
        }
        return CHMatchNumbersOrId(cid, num);
    } @catch (__unused NSException *e) { return NO; }
}

// Name-string match for a bulletin whose fields are plain text.
static BOOL CHTextMatchesHidden(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return NO;
    NSArray *hidden = gPrefs[kCHHiddenContacts];
    if (![hidden isKindOfClass:[NSArray class]]) return NO;
    NSString *numInText = CHNormalizeNumber(text);
    for (NSDictionary *e in hidden) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = e[kCHEntryName];
        if ([name isKindOfClass:[NSString class]] && name.length &&
            [text rangeOfString:name options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
        if (numInText.length) for (NSString *n in e[kCHEntryNumbers])
            if ([n isKindOfClass:[NSString class]] && n.length && CHNumEq(numInText, n)) return YES;
    }
    return NO;
}

#pragma mark - Red indicator window (SpringBoard only)

@interface CHIndicatorWindow : UIWindow
@property (nonatomic, strong) UIButton *button;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, weak)   id call;
@property (nonatomic, assign) BOOL connected;   // NO = red (ringing, tap answers); YES = green (tap hangs up)
@end

@implementation CHIndicatorWindow
+ (instancetype)shared {
    static CHIndicatorWindow *w = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{ w = [[CHIndicatorWindow alloc] init]; });
    return w;
}
- (instancetype)init {
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene *)s; break; }
    if (scene) self = [super initWithWindowScene:scene]; else self = [super initWithFrame:UIScreen.mainScreen.bounds];
    if (!self) return nil;
    self.windowLevel = UIWindowLevelAlert + 2000;
    self.backgroundColor = UIColor.clearColor; self.hidden = YES;
    self.rootViewController = [UIViewController new];
    self.rootViewController.view.backgroundColor = UIColor.clearColor;

    _button = [UIButton buttonWithType:UIButtonTypeCustom];
    [_button addTarget:self action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    [_button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)]];
    [self.rootViewController.view addSubview:_button];

    _badge = [[UILabel alloc] init];
    _badge.backgroundColor = [UIColor colorWithRed:0.80 green:0.12 blue:0.12 alpha:1.0];
    _badge.textColor = UIColor.whiteColor;
    _badge.font = [UIFont boldSystemFontOfSize:11];
    _badge.textAlignment = NSTextAlignmentCenter;
    _badge.clipsToBounds = YES; _badge.hidden = YES;
    [_button addSubview:_badge];

    [self styleButton];
    [self restorePosition];
    return self;
}
- (void)styleButton {
    CGFloat size = CHFloat(kCHIconSize, 30);
    _button.bounds = CGRectMake(0,0,size,size);
    // A small white dot so the red glyph stays visible on any wallpaper.
    _button.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    _button.layer.cornerRadius = size/2.0;
    _button.layer.shadowColor = UIColor.blackColor.CGColor; _button.layer.shadowOpacity = 0.35;
    _button.layer.shadowRadius = 3; _button.layer.shadowOffset = CGSizeMake(0,1);
    // Connected (answered) -> green hang-up glyph; otherwise red phone glyph.
    _button.tintColor = _connected ? [UIColor colorWithRed:0.18 green:0.69 blue:0.28 alpha:1.0]
                                   : [UIColor colorWithRed:0.86 green:0.15 blue:0.15 alpha:1.0];
    UIImageConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:size*0.52 weight:UIImageSymbolWeightSemibold];
    NSString *glyph = _connected ? @"phone.down.fill" : @"phone.fill";
    [_button setImage:[UIImage systemImageNamed:glyph withConfiguration:cfg] forState:UIControlStateNormal];
    CGFloat b = 17;
    _badge.frame = CGRectMake(size-b+2, -4, b, b);
    _badge.layer.cornerRadius = b/2.0;
}
- (void)refreshBadge {
    // The count badge is for unseen misses only — hide it during a live hidden call.
    if (gMissedCount > 0 && !gHiddenCallActive) { _badge.text = (gMissedCount>99)?@"99+":[NSString stringWithFormat:@"%ld",(long)gMissedCount]; _badge.hidden = NO; }
    else _badge.hidden = YES;
}
- (void)restorePosition {
    CGRect scr = UIScreen.mainScreen.bounds; CGFloat size = _button.bounds.size.width;
    CGFloat x = CHFloat(kCHIconX, scr.size.width-size-14), y = CHFloat(kCHIconY, 72);
    x = MAX(0,MIN(x,scr.size.width-size)); y = MAX(0,MIN(y,scr.size.height-size));
    _button.frame = CGRectMake(x,y,size,size);
}
- (void)savePosition {
    CFPreferencesSetValue((__bridge CFStringRef)kCHIconX,(__bridge CFNumberRef)@(_button.frame.origin.x),(__bridge CFStringRef)kCHAppID,kCFPreferencesCurrentUser,kCFPreferencesAnyHost);
    CFPreferencesSetValue((__bridge CFStringRef)kCHIconY,(__bridge CFNumberRef)@(_button.frame.origin.y),(__bridge CFStringRef)kCHAppID,kCFPreferencesCurrentUser,kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kCHAppID);
}
- (void)panned:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self]; CGRect f = _button.frame; CGRect b = self.bounds;
    f.origin.x = MAX(0,MIN(f.origin.x+t.x,b.size.width-f.size.width));
    f.origin.y = MAX(0,MIN(f.origin.y+t.y,b.size.height-f.size.height));
    _button.frame = f; [g setTranslation:CGPointZero inView:self];
    if (g.state == UIGestureRecognizerStateEnded) [self savePosition];
}
- (void)tapped {
    @try {
        id call = self.call ?: gHiddenCall;
        // 1) GREEN (answered): tap hangs up the call.
        if (_connected) {
            CHDiag(@"green icon tapped -> hang up hidden call");
            @try {
                id cc = [objc_getClass("TUCallCenter") sharedInstance];
                if (call && [cc respondsToSelector:@selector(disconnectCall:)]) [cc disconnectCall:call];
                else if (call && [call respondsToSelector:@selector(disconnectWithReason:)]) [call disconnectWithReason:0];
                else if ([cc respondsToSelector:@selector(disconnectAllCalls)]) [(id)cc disconnectAllCalls];
            } @catch (__unused NSException *e) {}
            _connected = NO;                 // the status-change hook will do final cleanup
            [self refreshBadge]; self.hidden = YES;
            return;
        }
        // 2) RED while ringing + tap-to-answer on: answer, then turn green (stay on screen).
        if (gHiddenRinging && CHTapToAnswer() && call) {
            if ([call respondsToSelector:@selector(callUUID)]) {
                NSString *u = [call callUUID];
                if (u) { NSMutableSet *s = [gRevealed mutableCopy]; [s addObject:u]; gRevealed = s; }
            }
            id cc = [objc_getClass("TUCallCenter") sharedInstance];
            if ([cc respondsToSelector:@selector(answerCall:)]) [cc answerCall:call];
            gHiddenRinging = NO; CHRestoreRinger(); CHRestoreDisplay();   // stop ringer suppression; call stays hidden
            _connected = YES;                // green hang-up glyph; call remains active + UI hidden
            [self styleButton];
            CHDiag(@"red icon answered hidden call -> green (tap to hang up)");
            return;
        }
        // 3) Otherwise: clear the "you had a hidden call" indicator.
        gMissedCount = 0; CHPersistMissed();
        [self refreshBadge]; self.hidden = YES;
        CHDiag(@"missed indicator cleared by tap");
    } @catch (__unused NSException *e) {}
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden) return nil;
    return CGRectContainsPoint(_button.frame, point) ? [super hitTest:point withEvent:event] : nil;
}
- (void)showForCall:(id)call {
    if (call) self.call = call; [self styleButton]; [self restorePosition]; [self refreshBadge]; self.hidden = NO;
}
@end

// Central icon visibility: show during a live hidden call (red while ringing,
// green once answered) OR while there are unseen misses.
static void CHUpdateIcon(id activeCall) {
    if (!gIsSpringBoard) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            CHIndicatorWindow *w = [CHIndicatorWindow shared];
            if (gHiddenCallActive || gHiddenRinging || gMissedCount > 0) {
                // Green only during an answered call; ringing and missed show red.
                if (gHiddenRinging || !gHiddenCallActive) w.connected = NO;
                [w showForCall:activeCall];
            } else { w.connected = NO; w.hidden = YES; }
        } @catch (__unused NSException *e) {}
    });
}

// The call ringtone (and its vibration) is produced in callservicesd by a
// ToneLibrary alert. For a hidden call we (a) temporarily drop the system ringer
// (proven CallKiller technique; restored when the call ends), (b) answer NO from
// TLVibrationManager's should-vibrate getters in every process, and (c) post the
// vibrate-settings-changed notifications so an alert that is already buzzing
// re-evaluates against (b) and stops. Nothing in the user's settings is written.

static void CHNudgeVibrationManagers(void) {
    notify_post(kVibRingChanged);
    notify_post(kVibSilentChanged);
}
// Stop a vibration pattern that is already playing (the ring may have started
// a beat before our flag was raised).
static void CHStopVibrationNow(void) {
    if (!gStopSystemSound) return;
    @try { gStopSystemSound(kSystemSoundID_Vibrate); CHDiag(@"stopped in-progress vibration"); } @catch (__unused NSException *e) {}
}

static void CHMuteRinger(void) {
    // Always mute (the old "only if the ringer was observed on" gate skipped
    // itself after resprings); restore goes back to the last observed state.
    if (!gIsSpringBoard || gWeMutedRinger) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            SpringBoard *sb = (SpringBoard *)[UIApplication sharedApplication];
            if (![sb respondsToSelector:@selector(_updateRingerState:withVisuals:updatePreferenceRegister:)]) return;
            gInOurRinger = YES;
            [sb _updateRingerState:0 withVisuals:NO updatePreferenceRegister:NO];
            gInOurRinger = NO;
            gWeMutedRinger = YES;
            CHNudgeVibrationManagers();              // re-evaluate vibration against our NO
            CHDiag(@"ringer muted for hidden call");
        } @catch (__unused NSException *e) { gInOurRinger = NO; }
    });
}
static void CHRestoreRinger(void) {
    if (!gIsSpringBoard || !gWeMutedRinger) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            SpringBoard *sb = (SpringBoard *)[UIApplication sharedApplication];
            gInOurRinger = YES;
            [sb _updateRingerState:(gSystemRingerOn ? 1 : 0) withVisuals:NO updatePreferenceRegister:NO];
            gInOurRinger = NO;
            gWeMutedRinger = NO;
            CHNudgeVibrationManagers();              // back to the user's real settings
            CHDiag(@"ringer restored");
        } @catch (__unused NSException *e) { gInOurRinger = NO; }
    });
}

#pragma mark - Always-On Display

static BOOL CHLocked(void) {
    @try {
        Class c = objc_getClass("SBLockScreenManager");
        id m = [c respondsToSelector:@selector(sharedInstance)] ? [c sharedInstance] : nil;
        return [m respondsToSelector:@selector(isUILocked)] ? [m isUILocked] : NO;
    } @catch (__unused NSException *e) { return NO; }
}

// While a hidden call rings and the phone is LOCKED, hold the system's
// "disable Always-On" assertion so the display goes fully black (no AOD).
// Never touches the display while you're actively using the phone.
static void CHForceDisplayOff(void) {
    if (!gIsSpringBoard || !CHSuppressWake() || gAODAssertion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (!CHLocked()) { CHDiag(@"AOD: phone unlocked/in use; not blanking display"); return; }
            Class A = objc_getClass("BLSAssertion"), D = objc_getClass("BLSDisableAlwaysOnAttribute");
            if (!A || !D || ![D respondsToSelector:@selector(disableAlwaysOn)] ||
                ![A respondsToSelector:@selector(acquireWithExplanation:observer:attributes:)]) {
                CHDiag(@"AOD: BLS disable-always-on API unavailable"); return;
            }
            id attr = [D disableAlwaysOn];
            if (!attr) { CHDiag(@"AOD: no attribute"); return; }
            gAODAssertion = [A acquireWithExplanation:@"CallHider: hidden call" observer:nil attributes:@[attr]];
            CHDiag(@"AOD disable assertion %@", gAODAssertion ? @"requested (display -> off)" : @"FAILED");
            // Acquisition is asynchronous (XPC to the backlight host); report the outcome.
            id a = gAODAssertion;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @try {
                    if (!a || a != gAODAssertion) return;
                    CHDiag(@"AOD assertion state: acquired=%d active=%d",
                           [a respondsToSelector:@selector(isAcquired)] ? (int)[a isAcquired] : -1,
                           [a respondsToSelector:@selector(isActive)]   ? (int)[a isActive]   : -1);
                } @catch (__unused NSException *e) {}
            });
        } @catch (__unused NSException *e) { CHDiag(@"EXCEPTION forcing display off (caught)"); }
    });
}
static void CHRestoreDisplay(void) {
    if (!gIsSpringBoard || !gAODAssertion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            id a = gAODAssertion; gAODAssertion = nil;
            if ([a respondsToSelector:@selector(invalidate)]) [a invalidate];
            CHDiag(@"AOD disable assertion released");
        } @catch (__unused NSException *e) {}
    });
}

#pragma mark - Dynamic Island "call ringing" pill

// While a call rings with no call UI on screen, SpringBoard itself puts a small
// phone glyph in the Dynamic Island: the status-bar "call ringing" pill
// (UIStatusBarStyleOverrideCallRinging, drawn by SBSystemApertureStatusBarPillElement
// as phone.down.fill). A hidden call is exactly that case, and the pill is not
// part of the in-call presentation, so none of the presentation hooks see it.
// SpringBoard hides these pills through suppression assertions (it takes one
// itself while a call's own Island element is up); hold one for the two ringing
// overrides while a hidden call rings.
#define kCHRingingStyleOverrides 0x18000000ULL   // CallRinging (1<<27) | VideoConferenceRinging (1<<28)

static void CHSuppressIslandRingPill(void) {
    if (!gIsSpringBoard || !CHSuppressUI()) return;
    dispatch_async(dispatch_get_main_queue(), ^{      // the pill provider is main-thread only
        @try {
            if (gRingPillAssertion || !gHiddenRinging) return;
            SpringBoard *sb = (SpringBoard *)[UIApplication sharedApplication];
            SBSystemApertureController *island = [sb respondsToSelector:@selector(systemApertureControllerForMainDisplay)]
                                               ? [sb systemApertureControllerForMainDisplay] : nil;
            if (![island respondsToSelector:@selector(acquireSuppressionAssertionForStatusBarStyleOverrides:reason:)]) {
                CHDiag(@"Island: no pill suppression on this device/iOS; ringing pill not hidden");
                return;
            }
            gRingPillAssertion = [island acquireSuppressionAssertionForStatusBarStyleOverrides:kCHRingingStyleOverrides
                                                                                      reason:@"CallHider hidden call"];
            CHDiag(@"Island: ringing pill suppression %@", gRingPillAssertion ? @"acquired" : @"NOT acquired");
        } @catch (__unused NSException *e) { CHDiag(@"EXCEPTION suppressing the Island ringing pill (caught)"); }
    });
}
static void CHRestoreIslandRingPill(void) {
    if (!gIsSpringBoard) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (!gRingPillAssertion || gHiddenRinging) return;   // nothing held, or a hidden call is ringing (again)
            id a = gRingPillAssertion; gRingPillAssertion = nil;
            if ([a respondsToSelector:@selector(invalidate)]) [a invalidate];
            CHDiag(@"Island: ringing pill suppression released");
        } @catch (__unused NSException *e) {}
    });
}

#pragma mark - Phone Recents + hidden-call log

#define CHHideFromRecents() CHBool(kCHHideFromRecents, YES)

// Does a CallHistory entry belong to a hidden caller? (matched by number)
static BOOL CHRecentCallHidden(id rc) {
    @try {
        if (![rc respondsToSelector:@selector(callerId)]) return NO;
        NSString *num = CHNormalizeNumber([rc callerId]);
        return num.length > 0 && CHMatchNumbersOrId(nil, num);
    } @catch (__unused NSException *e) { return NO; }
}

// Append one entry to the persisted log shown in Settings (capped). Calls and
// hidden texts share the list; a text carries kind = "message".
static void CHAppendLog(NSDictionary *entry) {
    @synchronized ([NSUserDefaults class]) {
        @try {
            NSArray *cur = (__bridge_transfer NSArray *)CFPreferencesCopyValue((__bridge CFStringRef)kCHCallLog,
                (__bridge CFStringRef)kCHAppID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            NSMutableArray *log = [cur isKindOfClass:[NSArray class]] ? [cur mutableCopy] : [NSMutableArray array];
            [log addObject:entry];
            while (log.count > kCHCallLogMax) [log removeObjectAtIndex:0];
            CFPreferencesSetValue((__bridge CFStringRef)kCHCallLog, (__bridge CFArrayRef)log,
                (__bridge CFStringRef)kCHAppID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            CFPreferencesAppSynchronize((__bridge CFStringRef)kCHAppID);
        } @catch (__unused NSException *e) {}
    }
}

// Append a hidden call to the log.
static void CHRecordHiddenCall(NSString *name, NSString *number) {
    CHAppendLog(@{ kCHLogName: name ?: @"", kCHLogNumber: number ?: @"",
                   kCHLogDate: @([[NSDate date] timeIntervalSince1970]) });
    CHDiag(@"logged hidden call %@ %@", name ?: @"", number ?: @"");
}

// A hidden text: log it (sender, time, first line, the address that opens the
// conversation) and count it on the red icon, like a missed hidden call.
// Messages posts each text twice (request, then bulletin); the second is
// ignored. Never writes the text itself to the diagnostics log.
static void CHRecordHiddenMessage(NSString *name, NSString *address, NSString *body) {
    @try {
        NSString *preview = @"";
        if ([body isKindOfClass:[NSString class]] && body.length) {
            NSString *first = [[body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] firstObject] ?: @"";
            first = [first stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (first.length > 140) first = [[first substringToIndex:139] stringByAppendingString:@"\u2026"];
            preview = first;
        }
        NSString *key = [NSString stringWithFormat:@"%@|%@|%@", address ?: @"", name ?: @"", body ?: @""];
        static NSString *lastKey = nil; static NSTimeInterval lastAt = 0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        @synchronized ([CHIndicatorWindow class]) {
            if ([key isEqualToString:lastKey] && now - lastAt < 20) return;
            lastKey = key; lastAt = now;
        }
        CHAppendLog(@{ kCHLogKind: @"message", kCHLogName: name ?: @"", kCHLogNumber: address ?: @"",
                       kCHLogAddress: address ?: @"", kCHLogPreview: preview, kCHLogDate: @(now) });
        dispatch_async(dispatch_get_main_queue(), ^{
            gMissedCount++; CHPersistMissed();
            CHDiag(@"logged hidden message (preview %lu chars, opens=%d) -> count=%ld",
                   (unsigned long)preview.length, address.length > 0, (long)gMissedCount);
            CHUpdateIcon(nil);
        });
    } @catch (__unused NSException *e) { CHDiag(@"EXCEPTION logging hidden message (caught)"); }
}

// Belt-and-suspenders for Recents: a few seconds after a hidden call ends,
// delete any entry callservicesd wrote for it. SpringBoard reads our prefs
// reliably (callservicesd may be sandboxed from them), so this always runs.
static void CHPurgeFromRecents(NSString *number) {
    if (!gIsSpringBoard || !CHHideFromRecents()) return;
    NSString *want = CHNormalizeNumber(number);
    if (!want.length) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            Class M = objc_getClass("CHManager");
            if (!M) { CHDiag(@"CHManager not available; cannot purge Recents"); return; }
            CHManager *mgr = [[M alloc] init];
            NSArray *recent = [mgr fetchRecentCallsSyncWithCoalescing:NO];
            NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-180];
            int n = 0;
            for (CHRecentCall *rc in recent) {
                if (![rc respondsToSelector:@selector(callerId)]) continue;
                NSString *num = CHNormalizeNumber(rc.callerId);
                if (!CHNumEq(num, want)) continue;
                if (rc.date && [rc.date compare:since] == NSOrderedAscending) continue;   // only the recent one(s)
                [mgr deleteCall:rc]; n++;
            }
            CHDiag(@"purged %d Recents entr%@ for hidden caller", n, n == 1 ? @"y" : @"ies");
        } @catch (__unused NSException *e) { CHDiag(@"EXCEPTION purging Recents (caught)"); }
    });
}

#pragma mark - Notifications (calls + messages)

// A title that IS a hidden contact: their saved name exactly, or their number.
// (Deliberately not a substring match: a message from someone else that merely
// mentions the name must not be dropped.)
static BOOL CHTitleIsHidden(NSString *title) {
    if (![title isKindOfClass:[NSString class]] || title.length == 0) return NO;
    NSString *t = [title stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *num = CHNormalizeNumber(t);
    NSArray *hidden = gPrefs[kCHHiddenContacts];
    if (![hidden isKindOfClass:[NSArray class]]) return NO;
    for (NSDictionary *e in hidden) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = e[kCHEntryName];
        if ([name isKindOfClass:[NSString class]] && name.length && [t caseInsensitiveCompare:name] == NSOrderedSame) return YES;
        if (num.length >= 7) for (NSString *n in e[kCHEntryNumbers])
            if ([n isKindOfClass:[NSString class]] && CHNumEq(num, n)) return YES;
    }
    return NO;
}

static void CHRecordHiddenMessage(NSString *name, NSString *address, NSString *body);

// A non-empty string, or nil.
static NSString *CHNonEmpty(id v) { return ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) ? v : nil; }

// The normalized number when the whole string is a phone number ("+91 98...",
// "tel:+1555..."), else nil. An email, a "chat123..." group id or a name is not.
static NSString *CHPhoneOnly(id v) {
    NSString *t = CHNonEmpty(v);
    if (!t) return nil;
    if ([t hasPrefix:@"tel:"]) t = [t substringFromIndex:4];
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789+-(). "] invertedSet];
    if (t.length == 0 || [t rangeOfCharacterFromSet:bad].location != NSNotFound) return nil;
    NSString *n = CHNormalizeNumber(t);
    return n.length >= 7 ? n : nil;
}

// Should this bulletin (BBBulletin or BBBulletinRequest) never reach the lock
// screen / Notification Centre / banners?
static BOOL CHShouldDropBulletin(id b, const char *via) {
    @try {
        if (!CHEnabled() || ![b respondsToSelector:@selector(sectionID)]) return NO;
        BBBulletinRequest *req = (BBBulletinRequest *)b;
        NSString *sec = req.sectionID ?: @"";
        BOOL callSection = ([sec rangeOfString:@"mobilephone"].location != NSNotFound ||
                            [sec rangeOfString:@"facetime"].location   != NSNotFound ||
                            [sec rangeOfString:@"InCall"].location      != NSNotFound);
        BOOL msgSection  = ([sec rangeOfString:@"MobileSMS"].location != NSNotFound);
        if (!(callSection && CHHideMissed()) && !(msgSection && CHHideMessages())) return NO;

        BBCommunicationContext *ctx = [req respondsToSelector:@selector(communicationContext)] ? req.communicationContext : nil;
        BBContact *sender = [ctx respondsToSelector:@selector(sender)] ? ctx.sender : nil;
        BOOL senderHit = NO;
        if (sender) {
            NSString *cid = [sender respondsToSelector:@selector(cnContactIdentifier)] ? sender.cnContactIdentifier : nil;
            NSString *num = [sender respondsToSelector:@selector(handle)] ? CHNormalizeNumber(sender.handle) : nil;
            senderHit = CHMatchNumbersOrId(cid, num);
        }
        if (callSection && CHHideMissed()) {
            if (senderHit || CHTextMatchesHidden(req.title) || CHTextMatchesHidden(req.subtitle) || CHTextMatchesHidden(req.message)) {
                CHDiag(@"dropped call bulletin sec=%@ title=%@", sec, req.title ?: @"(nil)");
                return YES;
            }
            return NO;
        }
        // Messages: one-to-one conversations only (a group chat stays visible, so
        // its notifications stay too). Never match on the message body.
        //
        // On iOS 16.5 a Messages notification arrives with a sender record whose
        // contact id and handle are EMPTY (seen on-device in 1.8.3), so look at every
        // field the record has, and at the thread id, which for a one-to-one chat is
        // the other person's number.
        NSString *fCid = nil, *fHandle = nil, *fCHandle = nil, *fCIdent = nil, *fDisp = nil, *fFull = nil, *fCDisp = nil;
        if (sender) {
            if ([sender respondsToSelector:@selector(cnContactIdentifier)]) fCid     = CHNonEmpty(sender.cnContactIdentifier);
            if ([sender respondsToSelector:@selector(handle)])              fHandle  = CHNonEmpty(sender.handle);
            if ([sender respondsToSelector:@selector(customHandle)])        fCHandle = CHNonEmpty(sender.customHandle);
            if ([sender respondsToSelector:@selector(customIdentifier)])    fCIdent  = CHNonEmpty(sender.customIdentifier);
            if ([sender respondsToSelector:@selector(displayName)])         fDisp    = CHNonEmpty(sender.displayName);
            if ([sender respondsToSelector:@selector(cnContactFullname)])   fFull    = CHNonEmpty(sender.cnContactFullname);
            if ([sender respondsToSelector:@selector(customDisplayName)])   fCDisp   = CHNonEmpty(sender.customDisplayName);
        }
        unsigned long long recipients = [ctx respondsToSelector:@selector(recipientCount)] ? ctx.recipientCount : 0;
        NSString *tid = [req respondsToSelector:@selector(threadID)] ? CHNonEmpty(req.threadID) : nil;
        NSString *tidNum = CHPhoneOnly(tid);
        BOOL tidOne   = tid && [tid rangeOfString:@";-;"].location != NSNotFound;
        BOOL tidGroup = tid && ([tid rangeOfString:@";+;"].location != NSNotFound || [tid hasPrefix:@"chat"]);
        const char *thread = !tid ? "none" : tidOne ? "1:1-guid" : tidGroup ? "group" : tidNum ? "phone"
                           : ([tid rangeOfString:@"@"].location != NSNotFound ? "email" : "other");
        BOOL group = tidGroup || (!tidOne && !tidNum && recipients > 1);

        BOOL idHit = (fCid && CHMatchNumbersOrId(fCid, nil)) || (fCIdent && CHMatchNumbersOrId(fCIdent, nil));
        BOOL numHit = NO;
        for (NSString *v in @[ fHandle ?: @"", fCHandle ?: @"", fCIdent ?: @"" ]) {
            NSString *n = CHPhoneOnly(v);
            if (n && CHMatchNumbersOrId(nil, n)) { numHit = YES; break; }
        }
        BOOL threadHit = tidNum && CHMatchNumbersOrId(nil, tidNum);
        BOOL nameHit = CHTitleIsHidden(fDisp) || CHTitleIsHidden(fFull) || CHTitleIsHidden(fCDisp);
        BOOL titleHit = CHTitleIsHidden(req.title);
        senderHit = idHit || numHit || nameHit;

        if (!group && (senderHit || threadHit || titleHit)) {
            CHDiag(@"dropped message bulletin from hidden sender via %s (id=%d number=%d name=%d thread=%d title=%d threadKind=%s)",
                   via, idHit, numHit, nameHit, threadHit, titleHit, thread);
            // Who and where, for the log entry and the "open conversation" tap.
            NSString *who = CHNonEmpty(req.title) ?: fDisp ?: fFull ?: fCDisp;
            NSString *addr = nil;
            if (tidNum || (tid && [tid rangeOfString:@"@"].location != NSNotFound && !tidGroup)) addr = tid;
            for (NSString *v in @[ fHandle ?: @"", fCHandle ?: @"", fCIdent ?: @"" ]) {
                if (addr) break;
                if (CHPhoneOnly(v) || ([v rangeOfString:@"@"].location != NSNotFound && ![v hasPrefix:@"chat"])) addr = v;
            }
            if ([addr hasPrefix:@"tel:"]) addr = [addr substringFromIndex:4];
            if ([addr hasPrefix:@"mailto:"]) addr = [addr substringFromIndex:7];
            CHRecordHiddenMessage(who ?: addr, addr, CHNonEmpty(req.message));
            return YES;
        }
        // Not dropped: record which fields were present (never their values), so
        // the log shows what a Messages notification carries on this device.
        NSDictionary *cx = [req respondsToSelector:@selector(context)] ? req.context : nil;
        NSString *keys = [cx isKindOfClass:[NSDictionary class]]
            ? [[[cx allKeys] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id k, NSDictionary *bind) { return [k isKindOfClass:[NSString class]]; }]]
                componentsJoinedByString:@","] : @"-";
        if (keys.length > 160) keys = [[keys substringToIndex:160] stringByAppendingString:@"..."];
        CHDiag(@"message bulletin kept via %s (sender=%d cid=%d handle=%d cHandle=%d/%d cIdent=%d/%d disp=%d full=%d cDisp=%d thread=%s recipients=%llu title=%d group=%d contextKeys=%@)",
               via, sender != nil, fCid != nil, fHandle != nil, fCHandle != nil, CHPhoneOnly(fCHandle) != nil,
               fCIdent != nil, CHPhoneOnly(fCIdent) != nil, fDisp != nil, fFull != nil, fCDisp != nil,
               thread, recipients, CHNonEmpty(req.title) != nil, group, keys.length ? keys : @"-");
    } @catch (__unused NSException *e) { CHDiag(@"EXCEPTION in bulletin filter (caught)"); }
    return NO;
}

#pragma mark - Messages app conversation list

// Is this (one-to-one) conversation with a hidden contact?
static BOOL CHConversationHidden(id conv) {
    @try {
        if (![conv respondsToSelector:@selector(handles)]) return NO;
        if ([conv respondsToSelector:@selector(isGroupConversation)] && [(CKConversation *)conv isGroupConversation]) return NO;
        NSArray *handles = [(CKConversation *)conv handles];
        if (![handles isKindOfClass:[NSArray class]] || handles.count != 1) return NO;
        IMHandle *h = handles.firstObject;
        NSString *hid = [h respondsToSelector:@selector(ID)] ? [h ID] : nil;
        if (![hid isKindOfClass:[NSString class]] || hid.length == 0) return NO;
        NSNumber *cached = [gMsgHandleCache objectForKey:hid];
        if (cached) return cached.boolValue;
        BOOL hidden = NO;
        if ([hid rangeOfString:@"@"].location == NSNotFound) {
            hidden = CHMatchNumbersOrId(nil, CHNormalizeNumber(hid));          // phone number
        } else if ([h respondsToSelector:@selector(cnContact)]) {             // iMessage email: match the contact
            id contact = [h cnContact];
            NSString *cid = [contact respondsToSelector:@selector(identifier)] ? [contact identifier] : nil;
            hidden = cid.length ? CHMatchNumbersOrId(cid, nil) : NO;
        }
        [gMsgHandleCache setObject:@(hidden) forKey:hid];
        return hidden;
    } @catch (__unused NSException *e) { return NO; }
}

// --- Messages -> SpringBoard report ------------------------------------------
// The Messages app cannot write our diagnostics file from its sandbox, so it
// publishes a status word that SpringBoard logs. Bits: 0 = loaded, 1..3 = where
// the hidden list came from (0 = preferences API, 1..3 = file fallback),
// 8..23 = hidden contacts it can see, 24..39 = conversations it is hiding,
// 40..55 = conversations in the list it filtered.
#define kCHMsgReportNotify "com.cobradarsh.callhider/msgreport"
static void CHMsgReportPublish(NSUInteger hiding, NSUInteger listed) {
    if (!gIsMessages) return;
    static int token = -1;
    if (token == -1 && notify_register_check(kCHMsgReportNotify, &token) != NOTIFY_STATUS_OK) return;
    uint64_t s = 1ULL | ((uint64_t)(gPrefsSource & 7) << 1)
               | ((uint64_t)MIN([gPrefs[kCHHiddenContacts] count], (NSUInteger)0xffff) << 8)
               | ((uint64_t)MIN(hiding, (NSUInteger)0xffff) << 24)
               | ((uint64_t)MIN(listed, (NSUInteger)0xffff) << 40);
    notify_set_state(token, s);
    notify_post(kCHMsgReportNotify);
}

// Returns the list without hidden contacts' conversations (the same object when
// there is nothing to remove).
static id CHFilterConversations(id list) {
    @try {
        if (![list isKindOfClass:[NSArray class]]) return list;
        NSUInteger total = [(NSArray *)list count];
        NSMutableArray *keep = nil;
        if (CHEnabled() && CHHideMessages() && [gPrefs[kCHHiddenContacts] count] > 0) {
            NSUInteger i = 0;
            for (id conv in (NSArray *)list) {
                if (CHConversationHidden(conv)) {
                    if (!keep) keep = [[(NSArray *)list subarrayWithRange:NSMakeRange(0, i)] mutableCopy];
                } else if (keep) [keep addObject:conv];
                i++;
            }
        }
        NSUInteger nHidden = keep ? total - keep.count : 0;
        // Several list views pass through here with different counts (the full
        // list, an already-filtered one, the pinned row), so "report on change"
        // fired on every rebuild. Report the first result and new maximums only.
        if (total > 0 && (gMsgReportedMax == NSNotFound || nHidden > gMsgReportedMax)) {
            gMsgReportedMax = nHidden;
            CHDiag(@"Messages: hiding %lu of %lu conversation(s)", (unsigned long)nHidden, (unsigned long)total);
            CHMsgReportPublish(nHidden, total);
        }
        return keep ?: list;
    } @catch (__unused NSException *e) { return list; }
}

#pragma mark - Never decline a hidden call

// A hidden call must ring out on the caller's side. Declining it locally makes
// the network play a BUSY tone (no voicemail), which is exactly what callers
// reported. So a hidden, incoming, still-RINGING call is never ended from this
// phone. Hang-ups by the caller and the network's no-answer timeout do not come
// through these paths and still end the call normally; so does the green icon's
// hang-up, which only happens after the call was answered (not ringing).
static BOOL CHIsHiddenRingingIncoming(id call) {
    @try {
        if (!CHEnabled() || !call) return NO;
        if (![call respondsToSelector:@selector(isIncoming)] || ![(TUCall *)call isIncoming]) return NO;
        if (![call respondsToSelector:@selector(callStatus)] || [(TUCall *)call callStatus] != 4) return NO;
        return CHObjHidden(call);
    } @catch (__unused NSException *e) { return NO; }
}

// callservicesd -> SpringBoard: "I refused to end a hidden ringing call".
// State word: bits 0..15 = how many so far, 16..23 = call status,
// 24..55 = pid of the process that asked, 56..63 = 1 single call / 2 all calls.
#define kCHDeclineNotify "com.cobradarsh.callhider/declineblocked"
static pid_t gLastDisconnectPid = 0;
static void CHReportDeclineBlocked(int status, int kind) {
    static int token = -1; static uint64_t count = 0;
    count++;
    if (token == -1 && notify_register_check(kCHDeclineNotify, &token) != NOTIFY_STATUS_OK) return;
    uint64_t st = (count & 0xffffULL) | ((uint64_t)(status & 0xff) << 16)
                | ((uint64_t)(uint32_t)gLastDisconnectPid << 24) | ((uint64_t)(kind & 0xff) << 56);
    notify_set_state(token, st);
    notify_post(kCHDeclineNotify);
}

// A few caller frames, so the log shows WHAT in SpringBoard tried to decline.
static NSString *CHCallerFrames(void) {
    @try {
        NSArray *f = [NSThread callStackSymbols];
        NSMutableArray *out = [NSMutableArray array];
        for (NSUInteger i = 2; i < f.count && out.count < 5; i++) {
            NSString *l = [f[i] stringByReplacingOccurrencesOfString:@"  " withString:@" "];
            while ([l rangeOfString:@"  "].location != NSNotFound) l = [l stringByReplacingOccurrencesOfString:@"  " withString:@" "];
            [out addObject:(l.length > 90 ? [l substringToIndex:90] : l)];
        }
        return [out componentsJoinedByString:@" | "];
    } @catch (__unused NSException *e) { return @"?"; }
}

#pragma mark - Hooks

// The answer to a presentation request we swallow. It has to be an error, not
// nil: InCallService marks its call scene "pending" when it asks SpringBoard to
// present and clears that mark only when the scene connects or the answer
// carries an error ("Failed to get call scene with error: ... Invalidating").
// Answering nil ("presented") while creating no scene left the mark set for as
// long as that InCallService process lived, so it never asked again and every
// later call, hidden or not, rang with no call UI.
static NSError *CHPresentationDeclinedError(void) {
    return [NSError errorWithDomain:kCHAppID code:1
                           userInfo:@{ NSLocalizedDescriptionKey: @"CallHider: call UI suppressed for a hidden caller" }];
}

// --- InCallService reset (only for the one case we cannot answer honestly) ----
// The request above can be declined with an error. A presentation swallowed one
// level down, in SBInCallPresentationSession, cannot: if that presentation was
// the first one of a request that slipped past PRES-HOOK (InCallService asked
// before SpringBoard had seen the call, so the hidden flag was not up yet),
// SpringBoard still answers the request "presented" and InCallService is back
// to waiting for a scene that never connects. For that case only, restart
// InCallService once the hidden call is over and no call is live. It is just
// the call UI process and is relaunched for the next call.
static pid_t CHInCallServicePID(void) {
    @try {
        SBApplicationController *controller = [(id)objc_getClass("SBApplicationController") sharedInstance];
        if (![controller respondsToSelector:@selector(applicationWithBundleIdentifier:)]) return 0;
        SBApplication *app = [controller applicationWithBundleIdentifier:@"com.apple.InCallService"];
        SBApplicationProcessState *state = [app respondsToSelector:@selector(processState)] ? app.processState : nil;
        return [state respondsToSelector:@selector(pid)] ? state.pid : 0;
    } @catch (__unused NSException *e) { return 0; }
}

// YES unless we can positively see that no call is ringing or connected.
static BOOL CHAnyLiveCall(void) {
    @try {
        TUCallCenter *cc = [objc_getClass("TUCallCenter") sharedInstance];
        if (![cc respondsToSelector:@selector(currentCalls)]) return YES;
        for (TUCall *call in cc.currentCalls) {
            if (![call respondsToSelector:@selector(callStatus)]) return YES;
            int st = call.callStatus;
            if (st != 5 && st != 6) return YES;      // anything but disconnecting / disconnected
        }
        return NO;
    } @catch (__unused NSException *e) { return YES; }
}

static void CHResetInCallServiceWhenIdle(void) {
    if (!gIsSpringBoard) return;
    // Let the ended call finish tearing down, and never touch a call in progress.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            if (CHAnyLiveCall()) { CHDiag(@"InCallService reset skipped: a call is live"); return; }
            pid_t pid = CHInCallServicePID();
            if (pid <= 0) { CHDiag(@"InCallService reset not needed: it is not running"); return; }
            if (kill(pid, SIGKILL) == 0 || errno == ESRCH) CHDiag(@"InCallService restarted (pid %d) after a blocked presentation", pid);
            else CHDiag(@"InCallService reset FAILED: kill(%d) errno %d", pid, errno);
        } @catch (__unused NSException *e) {}
    });
}

%group SpringBoardGroup

%hook SBInCallPresentationManager
- (void)inCallPresentationRequestServer:(id)server clientWithIdentifier:(id)ident
       requestsPresentationWithConfiguration:(id)config completion:(void (^)(NSError *))completion {
    if (CHSuppressUI() && gHiddenCallActive) {
        CHDiag(@"PRES-HOOK suppressed (hidden call active) -> declined with an error");
        @try { if (completion) completion(CHPresentationDeclinedError()); } @catch (__unused NSException *e) {}
        return;                       // don't present the call UI
    }
    CHDiag(@"PRES-HOOK passthrough");
    %orig;
}
%end

%hook SBBacklightController
- (void)turnOnScreenFullyWithBacklightSource:(long long)source {
    if (CHSuppressWake() && gHiddenRinging) { CHDiag(@"wake blocked src=%lld", source); return; }
    %orig;
}
%end

%hook BBServer
// Two entry points: requests from in-process data providers, and finished
// bulletins from the UserNotifications path (which is how Messages posts).
- (void)publishBulletinRequest:(BBBulletinRequest *)req destinations:(unsigned long long)dest {
    if (CHShouldDropBulletin(req, "request")) return;
    %orig;
}
- (void)publishBulletin:(id)bulletin destinations:(unsigned long long)dest {
    if (CHShouldDropBulletin(bulletin, "bulletin")) return;
    %orig;
}
%end

%hook SpringBoard
// Track the ringer state the system sets, so CHMuteRinger only acts when the
// ringer was actually on (and knows what to restore to).
- (void)_updateRingerState:(int)state withVisuals:(BOOL)v updatePreferenceRegister:(BOOL)p {
    if (!gInOurRinger) gSystemRingerOn = (state != 0);
    %orig;
}
%end

%hook SBInCallBannerPresentableViewController
// The banner/pill view: keep it off screen for the whole hidden call (ringing
// and, if answered, connected). %orig runs first (safe), then we hide; re-applied
// on layout in case the system un-hides it.
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    @try {
        if (CHSuppressUI() && gHiddenCallActive) {
            CHDiag(@"hiding in-call banner VC for hidden call");
            self.view.hidden = YES; self.view.alpha = 0.0;
        }
    } @catch (__unused NSException *e) {}
}
- (void)viewWillLayoutSubviews {
    %orig;
    @try { if (CHSuppressUI() && gHiddenCallActive) { self.view.hidden = YES; self.view.alpha = 0.0; } } @catch (__unused NSException *e) {}
}
%end

// The Dynamic Island pill is a separate "Jindo" scene element the in-call
// session creates — the banner hook above never touches it. Skip its creation
// entirely while a hidden call is active, so nothing appears in the Island.
// If these private selectors differ on this iOS, the hooks simply never install
// (the diagnostics below say which one fired).
%hook SBInCallPresentationSession
// The central dispatcher for EVERY in-call presentation: mode 0 = banner (which
// the Dynamic Island hosts as an element), 1 = non-modal (the Island "Jindo"
// pill), 2/3 = full screen / transient overlay. It is reached from the request
// server (already covered by PRES-HOOK) AND from the InCallService scene action
// (-_handleRequestInCallPresentationModeAction:) that bypasses PRES-HOOK — the
// path that still put hidden calls in the Island. Present since iOS 15. The
// completion is (BOOL success); answering YES keeps the client from retrying
// with another mode.
- (void)_performPresentationWithRequestedPresentationMode:(long long)mode isUserInitiated:(BOOL)userInitiated
                                                  animated:(BOOL)animated analyticsSource:(id)source
                                                completion:(void (^)(BOOL))completion {
    if (CHSuppressUI() && gHiddenCallActive) {
        CHDiag(@"Island/UI: blocked in-call presentation mode=%lld (hidden call)", mode);
        gBlockedPresentation = YES;   // may leave InCallService waiting; see CHResetInCallServiceWhenIdle
        @try { if (completion) completion(YES); } @catch (__unused NSException *e) {}
        return;
    }
    %orig;
}
- (void)_createJindoElementIfNeeded {
    if (CHSuppressUI() && gHiddenCallActive) { CHDiag(@"Island: blocked Jindo element creation (hidden call)"); return; }
    %orig;
}
- (void)_createJindoElement {
    if (CHSuppressUI() && gHiddenCallActive) { CHDiag(@"Island: blocked Jindo element (direct, hidden call)"); return; }
    %orig;
}
- (void)_activeJindoElementIfNeeded {
    if (CHSuppressUI() && gHiddenCallActive) { CHDiag(@"Island: blocked Jindo activation (hidden call)"); return; }
    %orig;
}
%end

// SpringBoard's own decline paths (e.g. pressing the side button twice while a
// hidden call rings with nothing on screen). Blocked here too so the log can
// say which code asked.
%hook TUCallCenter
- (void)disconnectCall:(TUCall *)call {
    if (CHIsHiddenRingingIncoming(call)) {
        CHDiag(@"BLOCKED decline of a hidden ringing call in SpringBoard (disconnectCall:) from: %@", CHCallerFrames());
        return;
    }
    %orig;
}
- (void)disconnectCall:(TUCall *)call withReason:(int)reason {
    if (CHIsHiddenRingingIncoming(call)) {
        CHDiag(@"BLOCKED decline of a hidden ringing call in SpringBoard (reason=%d) from: %@", reason, CHCallerFrames());
        return;
    }
    %orig;
}
%end

%hook TUCall
- (void)disconnectWithReason:(int)reason {
    if (CHIsHiddenRingingIncoming(self)) {
        CHDiag(@"BLOCKED decline of a hidden ringing call in SpringBoard (TUCall reason=%d) from: %@", reason, CHCallerFrames());
        return;
    }
    %orig;
}
%end

%end // SpringBoardGroup

// callservicesd: the one place every decline is carried out, whichever app or
// tweak asked. Only initialised where the class exists.
%group CSDGroup
%hook CSDCallStateController
- (void)disconnectCallWithUniqueProxyIdentifier:(NSString *)identifier {
    @try { gLastDisconnectPid = [NSXPCConnection currentConnection].processIdentifier; } @catch (__unused NSException *e) { gLastDisconnectPid = 0; }
    %orig;
}
- (void)performDisconnectCall:(id)call {
    if (CHIsHiddenRingingIncoming(call)) {
        int st = [call respondsToSelector:@selector(callStatus)] ? [(TUCall *)call callStatus] : -1;
        NSLog(@"[CallHider] refused to end a hidden ringing call (requested by pid %d)", gLastDisconnectPid);
        CHReportDeclineBlocked(st, 1);
        gLastDisconnectPid = 0;
        return;                              // keep it ringing; the caller never hears busy
    }
    gLastDisconnectPid = 0;
    %orig;
}
- (void)performDisconnectAllCalls {
    if (gHiddenRinging) CHReportDeclineBlocked(4, 2);   // observed only: this also ends the caller's other calls
    %orig;
}
%end
%end

// Block system sounds / simple vibration while a hidden call rings — in EVERY
// process we load into (callservicesd is where the ring is produced). Scoped to
// the hidden ring only; these calls have no completion to leave hanging.
%hookf(void, AudioServicesPlaySystemSound, SystemSoundID sound) {
    if (gHiddenRinging && CHSilenceRinger()) { CHDiag(@"blocked system sound %u (hidden ring)", (unsigned)sound); return; }
    %orig;
}
%hookf(void, AudioServicesPlayAlertSound, SystemSoundID sound) {
    if (gHiddenRinging && CHSilenceRinger()) { CHDiag(@"blocked alert sound %u (hidden ring)", (unsigned)sound); return; }
    %orig;
}

// Patterned (call) vibration goes through this private AudioToolbox export, not
// the two public calls above. It is NOT in the SDK's link stubs, so it lives in
// its own group and is bound at runtime via dlsym in %ctor — never referenced
// at link time, and simply skipped if the symbol isn't present.
//
// v1.7.4: `arg` and `pattern` were typed `id` / `NSDictionary *`, so ARC retained both on entry. When SpringBoard
// played an ordinary alert sound (-[SBSoundController _playSystemSound:], here for the alert shown on plugging
// into a computer) they held 0x1, and objc_retain(0x1) crashed SpringBoard into safe mode. Raw pointers now:
// nothing here needs them as objects, they only go on to %orig.
%group VibHook
%hookf(void, AudioServicesPlaySystemSoundWithVibration, SystemSoundID sound, void *arg, void *pattern) {
    if (gHiddenRinging && CHSilenceRinger()) { CHDiag(@"blocked patterned vibration %u (hidden ring)", (unsigned)sound); return; }
    %orig;
}
%end

// The decision point itself: the ringtone alert asks these before (and while)
// vibrating. Installed wherever ToneLibrary is loaded (callservicesd + SpringBoard).
%group ToneGroup
%hook TLVibrationManager
- (BOOL)shouldVibrateOnRing {
    if (gHiddenRinging && CHSilenceRinger()) { CHDiag(@"vibration manager asked (ring) -> NO"); return NO; }
    return %orig;
}
- (BOOL)shouldVibrateOnSilent {
    if (gHiddenRinging && CHSilenceRinger()) { CHDiag(@"vibration manager asked (silent) -> NO"); return NO; }
    return %orig;
}
- (BOOL)shouldVibrateForCurrentRingerSwitchState {
    if (gHiddenRinging && CHSilenceRinger()) { CHDiag(@"vibration manager asked (switch) -> NO"); return NO; }
    return %orig;
}
%end
%end

%hook TUCall

- (BOOL)shouldSuppressRingtone {
    @try { if (CHSilenceRinger() && CHObjHidden(self)) return YES; } @catch (__unused NSException *e) {}
    return %orig;
}

- (void)_handleStatusChange {
    // Raise the flags BEFORE the system reacts to the change, so the first
    // "should we vibrate?" question — and the Island element creation — for a
    // hidden ring already see an active hidden call.
    @try {
        if ([self respondsToSelector:@selector(isIncoming)] && self.isIncoming &&
            [self respondsToSelector:@selector(callStatus)] && self.callStatus == 4 && CHObjHidden(self)) {
            gHiddenRinging = YES; gHiddenCallActive = YES; gHiddenCall = self;
            if ([self respondsToSelector:@selector(callUUID)]) gHiddenCallUUID = [self callUUID];
        }
    } @catch (__unused NSException *e) {}
    %orig;
    @try {
        if (![self respondsToSelector:@selector(isIncoming)] || !self.isIncoming) return;
        BOOL hidden = CHObjHidden(self);
        int st = [self respondsToSelector:@selector(callStatus)] ? self.callStatus : -1;
        NSString *uuid = [self respondsToSelector:@selector(callUUID)] ? self.callUUID : nil;
        // A call we flagged stays "tracked" even after it is answered (and thus
        // revealed / no longer "hidden"), so its disconnect still cleans up.
        BOOL tracked = (uuid && gHiddenCallUUID && [uuid isEqualToString:gHiddenCallUUID]);
        int endReason = (st == 5 || st == 6) && [self respondsToSelector:@selector(disconnectedReason)] ? self.disconnectedReason : -1;
        CHDiag(@"status=%d incoming=1 handle=%@ -> hidden=%d tracked=%d%@", st,
               ([self.handle respondsToSelector:@selector(value)]?self.handle.value:@"(nil)") ?: @"(nil)", hidden, tracked,
               endReason >= 0 ? [NSString stringWithFormat:@" endReason=%d", endReason] : @"");
        if (!gIsSpringBoard) {                    // tell SpringBoard what this process saw
            gReport = (gReport & ~(3ULL << 24)) | (hidden ? (1ULL << 24) : 0);
            CHReportPublish();
        }
        if (!hidden && !tracked) return;

        if (hidden && gIsSpringBoard) { gHiddenCallActive = YES; gHiddenCall = self; gHiddenCallUUID = uuid; }
        BOOL ringing = (st == 4);
        gHiddenRinging = ringing;
        if (CHSilenceRinger()) {
            // Flag the call itself (this runs in every process that holds the
            // call, including callservicesd, the source of truth) and raise the
            // Continuity "silenced remotely" flag, which reaches the ringtone server.
            BOOL applied = NO;
            if ([self respondsToSelector:@selector(setShouldSuppressRingtone:)])    { [(id)self setShouldSuppressRingtone:YES];    applied = YES; }
            if ([self respondsToSelector:@selector(setRingtoneSuppressedRemotely:)]) { [(id)self setRingtoneSuppressedRemotely:YES]; applied = YES; }
            if (!gIsSpringBoard) { if (applied) gReport |= (1ULL << 25); CHReportPublish(); }
            else CHDiag(@"ring-suppression flags set on call (remote=%d)", [self respondsToSelector:@selector(setRingtoneSuppressedRemotely:)]);
        }
        if (ringing) {
            if (CHSilenceRinger()) {
                CHMuteRinger();                        // SpringBoard: drop the ringer
                CHStopVibrationNow();                  // kill a pattern already buzzing
                CHNudgeVibrationManagers();            // make the alert re-ask (-> NO)
            }
            CHReportLogFromSpringBoard();              // what did callservicesd see/do?
            CHForceDisplayOff();                       // locked: fully black, no Always-On
            CHSuppressIslandRingPill();                // no "call ringing" glyph in the Dynamic Island
            CHUpdateIcon(self);
            // safety net: never leave the ringer muted beyond a normal ring
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ if (!gHiddenRinging) { CHRestoreRinger(); CHRestoreDisplay(); } });
        } else {
            CHRestoreIslandRingPill();                 // answered or over: nothing is ringing any more
        }

        if (st == 5 || st == 6) {                 // disconnecting / disconnected
            gHiddenRinging = NO;
            gHiddenCallActive = NO;               // hidden call is over: let the Island/UI behave normally again
            gHiddenCall = nil; gHiddenCallUUID = nil;
            CHRestoreRinger();
            CHRestoreDisplay();
            CHNudgeVibrationManagers();           // vibration decisions back to the user's settings
            if (gIsSpringBoard && gBlockedPresentation) {   // status 5 and 6 both arrive: schedule once
                gBlockedPresentation = NO;
                CHResetInCallServiceWhenIdle();
            }
            BOOL answered = (uuid && [gRevealed containsObject:uuid]);
            // Record once per call (status 5 and 6 both arrive): log it, purge it
            // from Phone Recents, and bump the red-glyph counter if it was missed.
            if (gIsSpringBoard && uuid && ![gLoggedUUID isEqualToString:uuid]) {
                gLoggedUUID = uuid;
                NSString *num  = [self.handle respondsToSelector:@selector(value)] ? self.handle.value : nil;
                NSString *name = [self respondsToSelector:@selector(displayName)] ? self.displayName : nil;
                CHRecordHiddenCall(name, num);
                CHPurgeFromRecents(num);
                if (!answered) {                  // a MISSED hidden call -> persistent indicator
                    gMissedCount++; CHPersistMissed();
                    CHDiag(@"missed hidden call -> count=%ld", (long)gMissedCount);
                }
            }
            CHUpdateIcon(nil);
        }
    } @catch (__unused NSException *e) { CHDiag(@"EXCEPTION in _handleStatusChange (caught)"); }
}

%end

// Phone-app Recents: stop hidden callers being written to the call history.
// callservicesd performs the write; this runs there if it can read our prefs.
// (SpringBoard's CHPurgeFromRecents covers the case where it can't.)
%hook CHManager
- (void)addToCallHistory:(id)call {
    @try {
        if (CHEnabled() && CHHideFromRecents() && CHRecentCallHidden(call)) {
            CHDiag(@"blocked Recents write for hidden caller"); return;
        }
    } @catch (__unused NSException *e) {}
    %orig;
}
- (void)addMultipleCallsToCallHistory:(id)calls {
    @try {
        if (CHEnabled() && CHHideFromRecents() && [calls isKindOfClass:[NSArray class]]) {
            NSMutableArray *keep = [NSMutableArray array];
            for (id c in calls) if (!CHRecentCallHidden(c)) [keep addObject:c];
            if (keep.count != [(NSArray *)calls count]) {
                CHDiag(@"filtered %lu hidden caller(s) from a Recents batch", (unsigned long)([(NSArray *)calls count] - keep.count));
                %orig(keep); return;
            }
        }
    } @catch (__unused NSException *e) {}
    %orig;
}
%end

// Messages app: hidden contacts' one-to-one conversations never appear in the
// list (all filters and the pinned row). Nothing is deleted: turn the switch
// off, or remove the contact, and they are back.
%group MessagesGroup
%hook CKConversationList
- (id)conversations                                        { return CHFilterConversations(%orig); }
- (id)conversationsForFilterMode:(unsigned long long)mode  { return CHFilterConversations(%orig); }
- (id)pinnedConversations                                  { return CHFilterConversations(%orig); }
%end
%end

#pragma mark - Init

%ctor {
    @autoreleasepool {
        gProc = NSProcessInfo.processInfo.processName;
        gIsSpringBoard = [gProc isEqualToString:@"SpringBoard"];
        gIsMessages = [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.MobileSMS"];
        gRevealed = [NSSet set];
        if (gIsMessages) {
            // Messages app: only the conversation-list filter lives here, none of
            // the call hooks, and no callservicesd report.
            gMsgHandleCache = [[NSCache alloc] init];
            CHReload();
            %init(MessagesGroup);
            int tm; notify_register_dispatch(kCHReloadNotify, &tm, dispatch_get_main_queue(), ^(int t){ CHReload(); CHMsgReportPublish(0, 0); });
            CHDiag(@"CallHider v1.8.6 loaded in Messages (hidden contacts=%lu, hideMessages=%d, source=%d)",
                   (unsigned long)[gPrefs[kCHHiddenContacts] count], CHHideMessages(), gPrefsSource);
            CHMsgReportPublish(0, 0);
            return;
        }
        CHReload();
        if (!gIsSpringBoard) { gReport |= 1ULL; CHReportPublish(); }   // "loaded" bit for the report
        CHDiag(@"CallHider v1.8.6 loaded in %@ (springboard=%d, missed=%ld)", gProc, gIsSpringBoard, (long)gMissedCount);

        %init(_ungrouped);
        if (gIsSpringBoard) %init(SpringBoardGroup);
        if (!gIsSpringBoard && objc_getClass("CSDCallStateController")) {
            %init(CSDGroup);
            NSLog(@"[CallHider] decline guard installed in %@", gProc);
        }
        // Vibration levers go wherever the ring can be produced (callservicesd first).
        if (objc_getClass("TLVibrationManager")) { %init(ToneGroup); CHDiag(@"ToneLibrary vibration hooks installed"); }
        else CHDiag(@"ToneLibrary not loaded here; vibration-manager hooks skipped");
        // Bind the private AudioToolbox exports at runtime (they can't be linked).
        void *vib = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithVibration");
        if (vib) { %init(VibHook, AudioServicesPlaySystemSoundWithVibration = vib); CHDiag(@"patterned-vibration hook installed"); }
        else CHDiag(@"patterned-vibration symbol not found; hook skipped");
        gStopSystemSound = (void (*)(SystemSoundID))dlsym(RTLD_DEFAULT, "AudioServicesStopSystemSound");

        int t1; notify_register_dispatch(kCHReloadNotify, &t1, dispatch_get_main_queue(), ^(int t){ CHReload(); CHUpdateIcon(nil); });
        if (gIsSpringBoard) {
            // log what callservicesd refused (it cannot write the log itself)
            int td; notify_register_dispatch(kCHDeclineNotify, &td, dispatch_get_main_queue(), ^(int t){
                uint64_t st = 0; notify_get_state(t, &st);
                pid_t pid = (pid_t)((st >> 24) & 0xffffffffULL);
                NSString *who = pid <= 0 ? @"unknown" : pid == getpid() ? @"SpringBoard"
                              : pid == CHInCallServicePID() ? @"InCallService (Phone call screen)"
                              : [NSString stringWithFormat:@"pid %d", pid];
                if (((st >> 56) & 0xff) == 2)
                    CHDiag(@"callservicesd: 'end all calls' requested while a hidden call rang (by %@)", who);
                else
                    CHDiag(@"callservicesd BLOCKED a decline of a hidden ringing call (#%llu, status=%llu) requested by %@ -> caller keeps hearing it ring",
                           st & 0xffffULL, (st >> 16) & 0xffULL, who);
            });
            // log what the Messages app reports (it cannot write the log itself)
            int tr; notify_register_dispatch(kCHMsgReportNotify, &tr, dispatch_get_main_queue(), ^(int t){
                uint64_t st = 0; notify_get_state(t, &st);
                CHDiag(@"Messages report: loaded=%llu listSource=%llu hiddenContacts=%llu hidingConversations=%llu ofListed=%llu",
                       st & 1ULL, (st >> 1) & 7ULL, (st >> 8) & 0xffffULL, (st >> 24) & 0xffffULL, (st >> 40) & 0xffffULL);
            });
            // restore persistent indicator after SpringBoard launch
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(3*NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ CHUpdateIcon(nil); });

            int t2; notify_register_dispatch(kCHTestIconNotify, &t2, dispatch_get_main_queue(), ^(int t){
                CHDiag(@"test icon requested");
                [[CHIndicatorWindow shared] showForCall:nil];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(5*NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!gHiddenRinging && gMissedCount == 0) [CHIndicatorWindow shared].hidden = YES;
                });
            });
            int t3; notify_register_dispatch(kCHClearLogNotify, &t3, dispatch_get_main_queue(), ^(int t){
                [[NSFileManager defaultManager] removeItemAtPath:kCHDiagPath error:nil]; CHDiag(@"log cleared");
            });
            int t4; notify_register_dispatch(kCHClearMissedNotify, &t4, dispatch_get_main_queue(), ^(int t){
                gMissedCount = 0; CHPersistMissed(); CHDiag(@"missed indicator cleared from settings"); CHUpdateIcon(nil);
            });
        }
    }
}
