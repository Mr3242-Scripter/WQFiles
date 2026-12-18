//
//  WQUpdater.m
//  WQ Files
//
//  The Updater tab. It reads the newest release of
//  Mr3242-Scripter/WQFiles from the GitHub Releases API and compares it
//  with this install's version. The release tag is a rolling builds tag
//  ("wqfiles-builds"), not a version, so when the tag names no version
//  the newest entry of the repo's AltStore source (source.json) gives
//  the version, its date and its notes; the IPA itself always comes
//  from the release asset when the release has one.
//
//  Updating is handed to the tool that manages this install:
//  - SideStore:     sidestore://install?url=<ipa url>
//    (SideStore's documented install scheme; it downloads, signs and
//    installs over this app, keeping its data.)
//  - LiveContainer: livecontainer://install?url=<ipa url> only works
//    from OUTSIDE LiveContainer. Opened from inside a guest app,
//    LiveContainer's guest hooks intercept the install host, show a
//    "restart to install" alert and stop (UIKit+GuestHooks.m,
//    LCHandleControlAppURL) — nothing installs. So in LiveContainer
//    the button copies the IPA link and opens LiveContainer's own UI
//    (livecontainer://livecontainer-launch?bundle-name=ui), where
//    + > Install from URL + paste installs it over this guest app.
//  If an open fails (tool not installed), the release page opens in
//  the browser instead, so the IPA can still be fetched by hand.
//

#import "WQUpdater.h"
#import "WQTheme.h"
#import "WQLocalization.h"
#include <stdlib.h>

static NSString *const kWQUpdaterRepo = @"Mr3242-Scripter/WQFiles";
static NSString *const kWQUpdaterReleaseAPI =
    @"https://api.github.com/repos/Mr3242-Scripter/WQFiles/releases/latest";
static NSString *const kWQUpdaterSourceURL =
    @"https://raw.githubusercontent.com/Mr3242-Scripter/WQFiles/main/source.json";
static NSString *const kWQUpdaterReleasePage =
    @"https://github.com/Mr3242-Scripter/WQFiles/releases/latest";

BOOL WQRunningInLiveContainer(void)
{
    if (getenv("LC_HOME_PATH") != NULL) return YES;
    NSString *bundle = NSBundle.mainBundle.bundlePath ?: @"";
    if ([bundle containsString:@"/LiveContainer/"]) return YES;
    NSString *home = NSHomeDirectory() ?: @"";
    return [home containsString:@"/LiveContainer/"];
}

// "0.9.74" from a tag like "v0.9.74"; nil when the tag names no version
// (the rolling "wqfiles-builds" tag, for one).
static NSString *WQVersionFromTag(NSString *tag)
{
    if (![tag isKindOfClass:NSString.class] || !tag.length) return nil;
    NSString *version = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
    NSCharacterSet *digitsAndDots =
        [NSCharacterSet characterSetWithCharactersInString:@"0123456789."];
    if ([version rangeOfCharacterFromSet:digitsAndDots.invertedSet].location != NSNotFound)
        return nil;
    if (![version containsString:@"."]) return nil;
    return version;
}

// "0.9.74" is newer than "0.9.9": the parts compare as numbers.
static BOOL WQUpdaterVersionIsNewer(NSString *candidate, NSString *mine)
{
    return candidate.length && mine.length &&
        [candidate compare:mine options:NSNumericSearch] == NSOrderedDescending;
}

static NSString *WQUpdaterString(id value)
{
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

@interface WQUpdaterViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *notesLabel;
@property (nonatomic, strong) UIButton *updateButton;
@property (nonatomic, strong) UIButton *checkButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, copy, nullable) NSString *latestVersion;
@property (nonatomic, copy, nullable) NSString *downloadURL;
@property (nonatomic, copy, nullable) NSString *releasePageURL;
@property (nonatomic) BOOL checking;
@end

@implementation WQUpdaterViewController

- (NSString *)currentVersion
{
    return NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
}

- (NSString *)currentBuild
{
    return NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] ?: @"";
}

- (BOOL)inLiveContainer
{
    return WQRunningInLiveContainer();
}

- (NSString *)installerName
{
    return [self inLiveContainer] ? @"LiveContainer" : @"SideStore";
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = WQLocalized(@"Updater");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationController.navigationBar.prefersLargeTitles = YES;

    UILabel *title = [UILabel new];
    title.text = WQLocalized(@"WQ Files");
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle1];
    title.adjustsFontForContentSizeCategory = YES;

    UILabel *installed = [UILabel new];
    installed.text = WQLocalizedFormat(@"Installed: %@ (%@)%@",
                      [self currentVersion], [self currentBuild],
                      [self inLiveContainer]
                          ? WQLocalized(@" — running in LiveContainer") : @"");
    installed.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    installed.textColor = UIColor.secondaryLabelColor;
    installed.numberOfLines = 0;
    installed.adjustsFontForContentSizeCategory = YES;

    _statusLabel = [UILabel new];
    _statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    _statusLabel.numberOfLines = 0;
    _statusLabel.adjustsFontForContentSizeCategory = YES;

    _detailLabel = [UILabel new];
    _detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _detailLabel.textColor = UIColor.secondaryLabelColor;
    _detailLabel.numberOfLines = 0;
    _detailLabel.adjustsFontForContentSizeCategory = YES;

    _notesLabel = [UILabel new];
    _notesLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _notesLabel.textColor = UIColor.secondaryLabelColor;
    _notesLabel.numberOfLines = 0;
    _notesLabel.adjustsFontForContentSizeCategory = YES;

    _spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.hidesWhenStopped = YES;

    UIButtonConfiguration *updateCfg = [UIButtonConfiguration filledButtonConfiguration];
    updateCfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    updateCfg.image = [UIImage systemImageNamed:@"arrow.down.circle.fill"];
    updateCfg.imagePadding = 8;
    _updateButton = [UIButton buttonWithConfiguration:updateCfg primaryAction:nil];
    _updateButton.tintColor = wq_theme_accent();
    [_updateButton addTarget:self action:@selector(updateTapped)
            forControlEvents:UIControlEventTouchUpInside];
    [_updateButton.heightAnchor constraintEqualToConstant:50].active = YES;

    UIButtonConfiguration *checkCfg = [UIButtonConfiguration tintedButtonConfiguration];
    checkCfg.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    checkCfg.title = WQLocalized(@"Check Again");
    checkCfg.image = [UIImage systemImageNamed:@"arrow.clockwise"];
    checkCfg.imagePadding = 8;
    _checkButton = [UIButton buttonWithConfiguration:checkCfg primaryAction:nil];
    _checkButton.tintColor = wq_theme_accent();
    [_checkButton addTarget:self action:@selector(checkTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [_checkButton.heightAnchor constraintEqualToConstant:50].active = YES;

    UIButtonConfiguration *pageCfg = [UIButtonConfiguration plainButtonConfiguration];
    pageCfg.title = WQLocalized(@"View Release on GitHub");
    UIButton *pageButton = [UIButton buttonWithConfiguration:pageCfg primaryAction:nil];
    pageButton.tintColor = wq_theme_accent();
    [pageButton addTarget:self action:@selector(releasePageTapped)
         forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        title, installed, _spinner, _statusLabel, _detailLabel,
        _updateButton, _checkButton, pageButton, _notesLabel,
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [self.view addSubview:scroll];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
    ]];

    [self showChecking];
    [self checkForUpdate];
}

- (void)setUpdateButtonTitle:(NSString *)title enabled:(BOOL)enabled
{
    UIButtonConfiguration *cfg = _updateButton.configuration;
    cfg.title = title;
    _updateButton.configuration = cfg;
    _updateButton.enabled = enabled;
}

- (void)showChecking
{
    _statusLabel.text = WQLocalized(@"Checking for updates…");
    _detailLabel.text = WQLocalizedFormat(
        @"Asking GitHub for the newest %@ release.", kWQUpdaterRepo);
    _notesLabel.text = nil;
    [self setUpdateButtonTitle:
        WQLocalizedFormat(@"Update via %@", [self installerName]) enabled:NO];
    _checkButton.enabled = NO;
    [_spinner startAnimating];
}

- (void)showResultWithVersion:(nullable NSString *)version
                         date:(nullable NSString *)date
                        notes:(nullable NSString *)notes
{
    [_spinner stopAnimating];
    _checkButton.enabled = YES;
    _latestVersion = version;
    BOOL newer = WQUpdaterVersionIsNewer(version, [self currentVersion]);
    if (newer) {
        _statusLabel.text = WQLocalizedFormat(
            @"New release available: %@", version);
        self.tabBarItem.badgeValue = @"1";
    } else if (version.length) {
        _statusLabel.text = WQLocalizedFormat(
            @"You're up to date (%@).", [self currentVersion]);
        self.tabBarItem.badgeValue = nil;
    } else {
        // A release exists but nothing names its version, so no honest
        // comparison; the button still installs that release's IPA.
        _statusLabel.text = WQLocalized(@"A release is available on GitHub.");
        self.tabBarItem.badgeValue = nil;
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray new];
    if (version.length)
        [lines addObject:WQLocalizedFormat(@"Latest: %@", version)];
    if (date.length)
        [lines addObject:WQLocalizedFormat(@"Released: %@", date)];
    if ([self inLiveContainer]) {
        [lines addObject:WQLocalized(
            @"LiveContainer can't install from inside a guest app. The button copies the IPA link and opens LiveContainer: tap +, then Install from URL, paste the link, and it installs over this app. Your data stays.")];
    } else {
        [lines addObject:WQLocalizedFormat(
            @"The button hands the update to %@, which downloads, signs and installs it over this app. Your data stays.",
            [self installerName])];
    }
    _detailLabel.text = [lines componentsJoinedByString:@"\n"];
    _notesLabel.text = notes.length ? notes : nil;
    [self setUpdateButtonTitle:
        newer ? WQLocalizedFormat(@"Update via %@", [self installerName])
              : WQLocalizedFormat(@"Reinstall via %@", [self installerName])
                       enabled:_downloadURL.length > 0];
}

- (void)showError:(NSString *)message
{
    [_spinner stopAnimating];
    _checkButton.enabled = YES;
    _statusLabel.text = WQLocalized(@"Couldn't check for updates.");
    _detailLabel.text = message;
    _notesLabel.text = nil;
    [self setUpdateButtonTitle:
        WQLocalizedFormat(@"Update via %@", [self installerName]) enabled:NO];
}

- (void)checkTapped
{
    [self showChecking];
    [self checkForUpdate];
}

// One GET, JSON out. `done` runs on the main thread with the parsed
// object, or nil plus a short reason.
- (void)fetchJSON:(NSString *)urlString
             done:(void (^)(id _Nullable json, NSString *_Nullable error))done
{
    NSURLSessionConfiguration *config =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 15;
    config.HTTPCookieStorage = nil;
    config.URLCache = nil;
    config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"WQFiles-Updater" forHTTPHeaderField:@"User-Agent"];
    [[session dataTaskWithRequest:request
                completionHandler:^(NSData *data, NSURLResponse *response,
                                    NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = nil;
        NSString *problem = nil;
        if (error) {
            problem = error.localizedDescription;
        } else if (status != 200) {
            problem = WQLocalizedFormat(@"GitHub answered HTTP %ld.",
                       (long)status];
        } else if (data.length > 2 * 1024 * 1024) {
            problem = WQLocalized(@"GitHub's answer was unexpectedly large.");
        } else {
            json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (!json) problem = WQLocalized(@"GitHub's answer couldn't be read.");
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done(json, problem); });
    }] resume];
    [session finishTasksAndInvalidate];
}

- (void)checkForUpdate
{
    if (_checking) return;
    _checking = YES;
    __weak typeof(self) weakSelf = self;
    [self fetchJSON:kWQUpdaterReleaseAPI done:^(id json, NSString *error) {
        typeof(self) self = weakSelf;
        if (!self) return;
        if (![json isKindOfClass:NSDictionary.class]) {
            self->_checking = NO;
            [self showError:error ?: WQLocalized(@"No release was found on GitHub.")];
            return;
        }
        NSDictionary *release = json;
        self->_releasePageURL = WQUpdaterString(release[@"html_url"])
            ?: kWQUpdaterReleasePage;
        NSString *ipa = nil;
        for (id asset in [release[@"assets"] isKindOfClass:NSArray.class]
                 ? release[@"assets"] : @[]) {
            if (![asset isKindOfClass:NSDictionary.class]) continue;
            NSString *name = WQUpdaterString(asset[@"name"]);
            if ([name.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
                ipa = WQUpdaterString(asset[@"browser_download_url"]);
                if (ipa) break;
            }
        }
        self->_downloadURL = ipa;
        NSString *version = WQVersionFromTag(WQUpdaterString(release[@"tag_name"]));
        NSString *date = WQUpdaterString(release[@"published_at"]);
        if (date.length > 10) date = [date substringToIndex:10];
        NSString *notes = WQUpdaterString(release[@"body"]);
        if (version) {
            self->_checking = NO;
            [self showResultWithVersion:version date:date notes:notes];
            return;
        }
        // Rolling builds tag: the source names the version instead.
        [self fetchJSON:kWQUpdaterSourceURL done:^(id source, NSString *sourceError) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_checking = NO;
            NSString *sourceVersion = nil, *sourceDate = nil, *sourceNotes = nil;
            id apps = [source isKindOfClass:NSDictionary.class] ? source[@"apps"] : nil;
            id app = [apps isKindOfClass:NSArray.class] && [apps count]
                ? [apps firstObject] : nil;
            id versions = [app isKindOfClass:NSDictionary.class] ? app[@"versions"] : nil;
            id newest = [versions isKindOfClass:NSArray.class] && [versions count]
                ? [versions firstObject] : nil;
            if ([newest isKindOfClass:NSDictionary.class]) {
                sourceVersion = WQUpdaterString(newest[@"version"]);
                sourceDate = WQUpdaterString(newest[@"date"]);
                sourceNotes = WQUpdaterString(newest[@"localizedDescription"]);
                if (!strongSelf->_downloadURL)
                    strongSelf->_downloadURL = WQUpdaterString(newest[@"downloadURL"]);
            }
            if (!sourceVersion && !strongSelf->_downloadURL) {
                [strongSelf showError:sourceError
                    ?: WQLocalized(@"No release was found on GitHub.")];
                return;
            }
            [strongSelf showResultWithVersion:sourceVersion
                                         date:sourceDate ?: date
                                        notes:sourceNotes ?: notes];
        }];
    }];
}

- (void)updateTapped
{
    if (!_downloadURL.length) return;
    if ([self inLiveContainer]) {
        [self updateViaLiveContainer];
        return;
    }
    // The whole IPA URL rides in one query value, so encode everything
    // outside the unreserved set.
    NSCharacterSet *unreserved = [NSCharacterSet
        characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded =
        [_downloadURL stringByAddingPercentEncodingWithAllowedCharacters:unreserved];
    NSURL *url = [NSURL URLWithString:
        [NSString stringWithFormat:@"sidestore://install?url=%@", encoded]];
    __weak typeof(self) weakSelf = self;
    [UIApplication.sharedApplication openURL:url options:@{}
                           completionHandler:^(BOOL opened) {
        if (opened) return;
        typeof(self) self = weakSelf;
        if (!self) return;
        // The installer isn't there (or refused the link): fall back to
        // the release page so the IPA can still be fetched by hand.
        self->_detailLabel.text = WQLocalizedFormat(
            @"%@ didn't open. Opening the release page instead — download WQFiles.ipa there and install it with %@.",
            [self installerName], [self installerName]);
        [UIApplication.sharedApplication
            openURL:[NSURL URLWithString:self->_releasePageURL ?: kWQUpdaterReleasePage]
            options:@{} completionHandler:nil];
    }];
}

// LiveContainer blocks livecontainer://install from inside a guest
// app (its hooks show "restart to install" and stop), so hand the
// install to LiveContainer's UI instead: copy the raw IPA link —
// that's what its Install from URL field expects — explain the two
// taps, then open the UI with the documented launch-to-UI link.
- (void)updateViaLiveContainer
{
    UIPasteboard.generalPasteboard.string = _downloadURL;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:WQLocalizedFormat(@"Update via %@", @"LiveContainer")
        message:WQLocalized(@"The IPA link is copied.\n\n1. Tap Open LiveContainer (confirm the switch).\n2. In LiveContainer, tap + at the top left.\n3. Tap Install from URL and paste the link.\n\nIt installs over this app and your data stays.")
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:WQLocalized(@"Open LiveContainer")
        style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSURL *ui = [NSURL URLWithString:
            @"livecontainer://livecontainer-launch?bundle-name=ui"];
        [UIApplication.sharedApplication openURL:ui options:@{}
            completionHandler:^(BOOL opened) {
            if (opened) return;
            typeof(self) self = weakSelf;
            if (!self) return;
            self->_detailLabel.text = WQLocalized(
                @"LiveContainer didn't open. The IPA link is copied: open LiveContainer yourself, tap +, Install from URL, and paste it.");
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:WQLocalized(@"Cancel")
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)releasePageTapped
{
    [UIApplication.sharedApplication
        openURL:[NSURL URLWithString:_releasePageURL ?: kWQUpdaterReleasePage]
        options:@{} completionHandler:nil];
}

@end
